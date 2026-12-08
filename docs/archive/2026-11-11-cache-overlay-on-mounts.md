---
type: decision
title: Overlaying cache.nu on shared BuildKit mounts
description: File-granular bazel-remote caching over a shared BuildKit cache mount, projecting only the active closure so OCI layers stay zero-byte while cold builders and runtime containers warm from CAS.
status: implemented
---

# Overlaying `cache.nu` on shared BuildKit mounts

Tool caches (`GOCACHE`, Cargo's `target/`, Gradle's `GRADLE_USER_HOME`, `uv` / `pnpm` / `bun` stores) face a three-way tension between **BuildKit cache mounts** (`--mount=type=cache`), **OCI image layers** (`COPY` / `RUN` into the rootfs), and **`cache.nu`** (`bazel-remote` file-level CAS):

- **Mount-only (`--mount=type=cache`)** adds zero bytes to the OCI image layer and copies nothing on a warm builder, but:
  1. **Dies at the `RUN` $\to$ `CMD` boundary:** Two-phase CI (`phase: build` via `depot bake` $\to$ `phase: run` via `docker compose up` on a test runner) has no BuildKit mounts at `compose up` runtime. A cold `GOCACHE` during `go test` in `compose up` costs ~600s of serial compilation per shard.
  2. **Cannot warm across builders or onto the host.**
  3. **Accretes dead artifacts** across commits when scoped to `project` or `global`.
- **OCI layer materialization** (copying the closure into the image rootfs, as `GOMODCACHE` does via `.gomodcache` and `bakeBuildCache` does for `.gobuildcache`) makes the cache automatically present in every `FROM :build` child and `compose up` container, **but** an OCI layer is a single monolithic tar+zstd stream per `RUN`. A 1-line edit forces BuildKit to re-tar, compress, export (`cache-to`), push, and pull the entire 100–300 MB layer.
- **`cache.nu` (`bazel` backend) overlaid on top of a shared BuildKit mount** combines the strengths of both without paying the OCI layer tax:
  - In [cache.nu](../../runtime/cache.nu), `bazel-put` stores one `/cas/<sha256>` blob per file and a JSON manifest at `/ac/<key>`. `bazel-upload` deduplicates by `sha256`, runs a single multiplexed HTTP/2 `curl --parallel --parallel-max 64 --head` batch, and uploads **only the missing blobs**.
  - `bazel-get` hashes local files in parallel and fetches **only missing or changed files**.
  - When a directory is mounted via `--mount=type=cache` during `RUN` **and** tracked by `cache.nu`:
    1. **`RUN` time (`bake`):** `cache.nu` runs *inside* the `RUN` while the mount is attached. A 1-line edit reuses the warm mount locally, uploads only the ~5–20 new blobs to `bazel-remote`, and when `RUN` finishes BuildKit unmounts the directory — **0 bytes** land in the OCI image layer or `:target:outs`.
    2. **Cold builder (`bake`):** `bazel-get` restores the exact files into the empty mount before/instead of running the compiler.
    3. **`CMD` time (`docker compose up` on a test runner):** Where BuildKit mounts do not exist, `bazel-get` pulls the exact file closure over HTTP/2 from `bazel-remote` into the container filesystem before the runtime command starts.

---

## Current state in the working tree

An opt-in OCI-layer mode (`bakeBuildCache`) is currently implemented on the working tree as the baseline:
- **[gen_compose.cue](../../core/gen_compose.cue):** Deduplicates `_allMountStrs` and `_allMounts` via `_uniqStrings` so multi-cmd targets sharing a mount emit each `--mount` flag once on the combined `RUN`.
- **[go.cue](../../stacks/go/go.cue) & [sayt.cue](../../stacks/sayt/sayt.cue):** Adds `buildCacheDir: ".gobuildcache"`, `_goCacheProgSource` (a Go 1.24+ `GOCACHEPROG` binary that reads/writes `/root/.cache/go-build` while hardlinking/copying only active `get`-hits and `put`-writes into `$PWD/.gobuildcache`), `Go.bakeBuildCache`, `Go.#build: { bakeBuildCache: *false | bool }`, and `sayt.#go: { bakeBuildCache: *false | bool }`. When enabled, `build` also runs `go test -exec true ./...` so test/vet archives are pre-warmed.
- **[go_check.cue](../../stacks/go/go_check.cue) & [sayt_go_check.cue](../../stacks/sayt/sayt_go_check.cue):** Dogfood CUE assertions for `bakeBuildCache`.

The next step is evolving this from an OCI-layer copy into the general `cache.nu`-over-shared-mount mechanism below.

---

## Isolating the active closure inside a shared mount

A shared BuildKit mount accumulates files from prior commits plus lockfiles and temp directories. Naive directory-level globbing (`**/*`) over the mount would sweep accrued dead files into `/ac/<key>`. Each stack must expose a clean file/subdirectory glob representing **only the active closure** while keeping the shared pool on the **same mount** (so hardlinking is same-device, zero-copy).

### 1. `stacks/go` (`GOCACHE`) — Spiked & Measured

Go's native disk cache only inspects the 256 two-hex-digit subdirectories `[0-9a-f][0-9a-f]/*` (and `trim.txt`), ignoring dot-prefixed subdirectories.

By mounting `--mount=type=cache,target=.gobuildcache` (`scope: "global"` or `"project"`) and structuring it as:
- **`.gobuildcache/.shared/[0-9a-f][0-9a-f]/*`** — persistent shared pool across builds on the builder
- **`.gobuildcache/[0-9a-f][0-9a-f]/*`** — active closure of the current build, populated via `os.Link` from `.shared/` by `GOCACHEPROG` on every `get`-hit and `put`

Properties verified by spike:
1. **Guaranteed same-device `os.Link` (`nlink=2`, 0 bytes copied):** Both `.shared/` and `[0-9a-f][0-9a-f]/` reside inside the same `--mount=type=cache,target=.gobuildcache` mount.
2. **Zero accretion in `cache.nu`:** Globbing `.gobuildcache/[0-9a-f][0-9a-f]/*` and `.gobuildcache/trim.txt` matches only the active closure and excludes `.gobuildcache/.shared/**`.
3. **Native `GOCACHE` layout on restore:** At `compose up` runtime (or after `bazel-get` on a machine without `GOCACHEPROG`), `GOCACHE=$PWD/.gobuildcache` (from `/root/.config/go/env`) is read directly by `go test` with `GOCACHEPROG` unset.
4. **Measured timings (Go 1.24, `GODEBUG=gocacheverify=1`, Nushell):**
   - Build 1 (`pkg1` + `pkg2`, `go build ./... && go test -exec true ./...`): `active = 1056` files, `shared = 1056` files.
   - Build 2 (`pkg1` only, reusing `.shared` after wiping `[0-9a-f][0-9a-f]`): `active = 906` files, `shared = 1056` files (zero accretion from `pkg2`).
   - Runtime `go test ./pkg1` after `rm -rf .gobuildcache/.shared` (`GOCACHEPROG=""`, `GODEBUG=gocacheverify=1`): `exit = 0` in `3 ms` (100% cache hit).
   - Nushell `glob .gobuildcache/[0-9a-f][0-9a-f]/*` over 1,000 active files + 500 dead `.shared` files: **`6.2 ms`**.
   - Nushell `par-each` `ls -D` + `open --raw | hash sha256` over 1,000 files: **`57.1 ms`**.
   - *(Note: every `<outputID>-d` filename in `GOCACHE` already begins with its exact 64-hex-char SHA-256 content hash.)*

### 2. Other Stacks

| Stack | Shared Mount | Active Closure Glob / Subdirectory Isolation |
| :--- | :--- | :--- |
| **[gradle.cue](../../stacks/gradle/gradle.cue)** | `/root/.gradle` + `.gradle/configuration-cache` + `/root/.cache/bayt/gradle` | [generate.nu](../../core/generate.nu) already emits `.bayt/init.gradle.kts` pointing Gradle's per-task build cache at `$BAYT_CACHE_DIR/gradle` (content-addressed `<cacheKey>` blobs). `build/**/*` + `.gradle/configuration-cache/**/*` capture compiled classes and configuration cache. |
| **[cargo.cue](../../stacks/cargo/cargo.cue)** | `/root/.cargo/registry` + `target/` | Either:<br>1. `RUSTC_WRAPPER=sccache` with `SCCACHE_DIR=.sccache` (`[0-9a-f]/[0-9a-f]/*` content-addressed layout identical to `GOCACHE`), or<br>2. Mount `target/.shared` and use `cargo build --message-format=json` (`"compiler-artifact"` `"filenames"`) to hardlink active `.rlib`/`.rmeta`/test binaries into `target/debug/{deps,.fingerprint}/`, excluding `target/*/incremental/**`. |
| **[uv.cue](../../stacks/uv/uv.cue)** | `/root/.cache/uv` | `uv sync` already treats `/root/.cache/uv` as `.shared` and hardlinks/materializes the exact `uv.lock` closure into `$PWD/.venv`. |
| **[pnpm.cue](../../stacks/pnpm/pnpm.cue) / [bun.cue](../../stacks/bun/bun.cue)** | `/root/.local/share/pnpm/store` / `/root/.bun/install/cache` | Both already treat the global store mount as `.shared` and hardlink the exact lockfile closure into `$PWD/node_modules`. |
| **[deno.cue](../../stacks/deno/deno.cue)** | `/deno-cache` (`DENO_DIR`) | `deno install --node-modules-dir=auto` projects npm packages into `node_modules/`; `DENO_DIR/gen/` holds content-addressed compiled TS/JS outputs. |

---

## Four concrete gaps to close in `core/` and `runtime/`

### Gap 1: `state` vs. `outs` when files live on a BuildKit `--mount=type=cache`

- **Problem:**
  - In [gen_compose.cue](../../core/gen_compose.cue) (lines 500–516), every glob in `outs.globs` is copied into the synthetic `:target:outs` stage (`COPY --from=<stage> --parents <outs.globs> /`).
  - If a path (e.g. `.gobuildcache/[0-9a-f][0-9a-f]/*`) lives on a BuildKit `--mount=type=cache`, it is **unmounted** when `RUN` ends. Putting it in `outs.globs` breaks `Dockerfile.<target>`'s `COPY --from=<stage>` (`no source files were specified`) because the directory is empty in the rootfs layer.
  - Putting it in `state.globs` keeps it out of `:target:outs`, **but** [cache.nu](../../runtime/cache.nu) (lines 754–759) currently ignores `state.globs` during `backend-put` / `backend-get` (`outs: $m.outs.globs`).
  - Worse, in [cache.nu](../../runtime/cache.nu) `main check` (lines 864–882), `resolve-manifest` unions `state.globs` into `$resolved.outs` for `outs-present`. When `state` is missing on disk, `main check` calls `backend-get` (which only restores `outs`, not `state`) and then `outs-present` immediately fails again.
- **Implementation:**
  1. In [bayt.cue](../../core/bayt.cue) (line 1155), extend `state`:
     ```cue
     state: {
         globs:   *[] | [...string]
         exclude: *[] | [...string]
         cache:   *false | bool
     }
     ```
     (Or include `state.globs` / `state.exclude` in `cache.nu`'s `backend-put` / `backend-get` payload whenever `state.cache` is `true`.)
  2. Keep `gen_compose.cue` unchanged for `:target:outs` (it only copies `outs.globs`, never `state.globs`), so mounted `state` directories add **0 bytes** to OCI layers and never fail `COPY --from=<stage>`.
  3. Update [cache.nu](../../runtime/cache.nu) (`main run` and `main check`) so cached `state` globs (`$m.state.globs` when `$m.state.cache == true`) are archived by `backend-put` and restored by `backend-get`.

### Gap 2: Cross-stage (`build` $\to$ `integrate`) `state` restoration at `compose up` (`CMD`) time

- **Problem:**
  1. During `bake` (`phase: build`), `build` runs with `--mount=type=cache,target=.gobuildcache` and `bayt.incremental`.
  2. `cache.nu` uploads `.gobuildcache/[0-9a-f][0-9a-f]/*` to `bazel-remote` under **`build`'s key** (`<project>/build/<build_key>`), and writes `<build_key>` to **`.task/bayt/build.hash`** inside `:build`'s OCI image layer.
  3. During `compose up integrate` (`phase: run`), `integrate` (`FROM :build`) starts on the test runner with **no BuildKit mount**, so `.gobuildcache` is empty.
  4. If `integrate` only queries `bazel-remote` for **`integrate`'s own key** (`<project>/integrate/<integrate_key>`), that lookup **misses** on every new commit because `integrate` is a runtime `CMD` that hasn't run on this commit yet — even though `build` already uploaded the exact `.gobuildcache` closure under `.task/bayt/build.hash`!
- **Implementation:**
  - Because `:integrate` is `FROM :build`, both `.bayt/bayt.build.json` and `.task/bayt/build.hash` are already present on disk in the `:integrate` container.
  - In [cache.nu](../../runtime/cache.nu) (at the start of `main run`, or via a dedicated `bayt cache restore-deps --manifest <manifest>`), inspect same-project `chainedDeps` (e.g. `build`):
    - If `.bayt/bayt.<dep>.json` has `state.cache == true` (or non-empty `state.globs`), `.task/bayt/<dep>.hash` exists on disk, and `outs-present $dep.state.globs` is `false` (because the BuildKit mount from `build` is gone at runtime):
    - Read `$dep_key = (open $".task/bayt/($dep).hash" | str trim)` (64 bytes, zero source re-fingerprinting) and call `backend-get $project $dep $dep_key` to materialize `build`'s cached `state` from `bazel-remote` before running `integrate`!
  - Ensure `integrate` targets that run at `compose up` time invoke their command under `bayt cache run` (or `task bayt:integrate`) so the upstream `state` restore triggers before `go test` / `./gradlew` starts.

### Gap 3: Pre-seeding `.shared/` on a cold builder when `cache.nu --similar` restores into the mount

- **Problem:**
  - On a cold BuildKit builder where `.gobuildcache/.shared/` is empty, if `cache.nu --similar` restores a warm entry from `bazel-remote` before `cmd` runs, `bazel-get` writes those files into `.gobuildcache/[0-9a-f][0-9a-f]/*`.
  - If `gocacheprog` (or the shell preamble) naively runs `rm -rf .gobuildcache/[0-9a-f][0-9a-f]` before starting the build, it will delete the warm files `cache.nu --similar` just restored.
- **Implementation:**
  - On startup inside `_goCacheProgSource` (before serving Go's `get`/`put` loop):
    1. Walk existing `.gobuildcache/[0-9a-f][0-9a-f]/*` files and `os.Link` any file not already present in `.gobuildcache/.shared/[0-9a-f][0-9a-f]/` into `.shared/`.
    2. Remove `.gobuildcache/[0-9a-f][0-9a-f]` so the active projection starts empty for the current build while `.shared/` retains everything restored by `cache.nu --similar`.

### Gap 4: Multi-cmd targets (`--cmd <name>`) in `cache.nu`

- **Problem:**
  - In [gen_taskfile.cue](../../core/gen_taskfile.cue) (line 343), multi-cmd targets invoke `bayt cache run --manifest ... --cmd <name>` per cmd.
  - In [cache.nu](../../runtime/cache.nu) (lines 747–762), `--cmd <name>` computes a per-cmd key from `$c.srcs`, but still reads target-level `outs: $m.outs.globs` on every cmd.
- **Implementation:**
  - Keep `Go.#build` as a single `cmd: "builtin"` (already done in [go.cue](../../stacks/go/go.cue)), and in [cache.nu](../../runtime/cache.nu) only `backend-put` target-level `outs`/`state` on the final cmd (or when `--cmd` is empty).

---

## Downstream learnings to incorporate alongside this work

Field experience from downstream multi-shard Go services (`octopus/banking`, 6 `banking-integrate-*` compose shards) surfaced five directly related requirements that should land in the same pass:

### 1. Exclude `**/*_test.go` from `Go.#build` by default ([go.cue](../../stacks/go/go.cue))

- **Context:** [go.cue](../../stacks/go/go.cue) (lines 77–79) already carries the note:
  `// Test files live beside sources in go packages, so **/*.go includes them — a test edit invalidates build; acceptable until srcs excludes earn their keep.`
- **Why it is safe and high-leverage:** The Go language spec guarantees `go build` never compiles `*_test.go` files, while `Go.test` ([go.cue](../../stacks/go/go.cue)) already re-adds `"**/*_test.go"` on `:test`. Adding `defaultExclude: "go-tests": {glob: "**/*_test.go"}` (or `exclude: ["**/*_test.go"]`) on `Go.#build` (when `bakeBuildCache` is false) stops test-only PRs from invalidating `:build` $\to$ `:launch` / `:release` and every downstream e2e consumer.
- **Sharp edge — do NOT default-exclude `**/testdata/**` in `Go.#build`:** Go only ignores `testdata` directories during `./...` package-pattern walks, **not** when explicitly imported (`import ".../unico/testdata"` exists in production code). Excluding `**/testdata/**` breaks `COPY` for packages that import fixtures from `testdata`.

### 2. Decouple cache-mount `sharing` from `scope` for flock-safe toolchains ([gen_compose.cue](../../core/gen_compose.cue), [bayt.cue](../../core/bayt.cue))

- **Context:** [gen_compose.cue](../../core/gen_compose.cue) (lines 72–94) hardcodes `scope: "project" | "target"` $\to$ `sharing=locked` and `scope: "global"` $\to$ `sharing=shared` (`"only the diagonal is motivated, so there is no separate sharing knob"`).
- **Problem:** That assumption holds for `apt` / `uv`, but fails for Go's `GOCACHE` and `GOMODCACHE`, where `cmd/go/internal/lockedfile` uses per-entry `flock` specifically to support concurrent `go` processes. Project-scoping a Go cache with `sharing=locked` serialized `:test`, `:lint-swagger`, and `:lint-deadcode` for **+53s of pure mutex wait** on a 16-vCPU builder, forcing downstream targets to drop down to raw `epilogue: ["RUN --mount=..."]` escapes.
- **Implementation:** Add optional `sharing?: "locked" | "shared" | "private"` to `#dockerfile.#mount` in [bayt.cue](../../core/bayt.cue) (defaulting to the current `scope`-derived diagonal in [gen_compose.cue](../../core/gen_compose.cue) lines 86–93 when omitted) and set `sharing: "shared"` on Go's cache mounts.

### 3. Guard against naive `GOCACHE` layer copies and provide a first-class `compileTests` / host-shared `GOCACHE` companion ([go.cue](../../stacks/go/go.cue), [sayt.cue](../../stacks/sayt/sayt.cue))

- **Context:** `Go._twoPhase` ([go.cue](../../stacks/go/go.cue) lines 22–49) bounds `GOMODCACHE` layer materialization via `GOPROXY=file:///root/go/pkg/mod/cache/download`. Naive `cp -a` of a persistent `GOCACHE` mount into an image layer has no `file://` pruning equivalent — in production it accreted to **13.7 GB compressed / 82 GB unpacked** and blew runner disks. Conversely, letting $N$ parallel `phase: run` compose shards compile cold on the runner triples CPU contention and trips race/deadlock detectors (e.g. Temporal `[TMPRL1101]`).
- **Implementation:**
  1. Never copy an unpruned `GOCACHE` mount into a layer; when `bakeBuildCache` or `state.cache` is used, always project only the active closure via `GOCACHEPROG` (or `cache.nu` + `bazel-remote`).
  2. Provide a first-class `Go.compileTests` (`go test -exec true ./...`) companion fragment in [go.cue](../../stacks/go/go.cue) / [sayt.cue](../../stacks/sayt/sayt.cue) so multi-shard `integrate` topologies can run `integrate-compile` once (warming a shared host/runner `GOCACHE` bind-mount or `cache.nu` state) before $N$ shard services start in parallel.

### 4. Support build-less compose services (`dockerfile: from: null` + `compose.image`) so runtime `depends_on` does not create false Bake dependencies ([gen_compose.cue](../../core/gen_compose.cue))

- **Problem:**
  1. In [gen_compose.cue](../../core/gen_compose.cue) (lines 1356–1386), `compose.depends_on` is auto-mirrored into `build.additional_contexts: { <sibling>: "service:<sibling>" }` (which `docker compose config | buildx bake -f - --print` turns into `contexts: { <sibling>: "target:<sibling>" }`) whenever a service has a `build:` block, even when the Dockerfile never `COPY --from`s the sibling. Any topological Bake splitter then pushes the shard into a dependent Bake slice, rebuilding upstream stages when PR cache export is off (**+5.5 min**).
  2. Worse, setting `dockerfile: from: null` + `compose.image` in Bayt today still places the target in `_emit` ([gen_compose.cue](../../core/gen_compose.cue) lines 1240–1304), emitting a `FROM scratch` `Dockerfile.<n>` and a `build:` block tagged with `compose.image` — clobbering that image tag if someone runs `docker compose up` locally without `--no-build`.
- **Implementation:** When a target has `dockerfile.from == null` (and no Dockerfile body lines/copy/runs) and `compose.image` is set, omit `Dockerfile.<n>` and omit the `build:` block from `compose.<n>.yaml` in [gen_compose.cue](../../core/gen_compose.cue), emitting a pure `image:`-backed compose service.

### 5. Add a batch `bayt run-stamps` subcommand sharing `load-index` and `memo` ([bayt.nu](../../bayt.nu))

- **Context:** [bayt.nu](../../bayt.nu) has `depot-plan` (lines 72–115, which calls `load-index $root` once and threads `$memo` across all leaves via `closure-hash`) and single-target `run-stamp` (lines 126–149, which honors `srcs.exclude` + `transitiveCrossDeps`, but spawns a fresh `fingerprint.nu` subprocess per call). Downstream CI scripts that compute run-stamps across 30+ shard targets either spawn `fingerprint.nu` 30+ times (**67s**) or use custom hashing that ignores `srcs.exclude`.
- **Implementation:** Add a batch `bayt run-stamps` (or `bayt run-plan`) subcommand in [bayt.nu](../../bayt.nu) that loads the repo stat index once (`load-index $root`), hashes the shared pipeline files once, and loops over the requested manifests with a shared `$memo` table — cutting CI shard planning from ~67s to ~3s while honoring `srcs.exclude: ["**/*_test.go"]` so unit-test-only PRs skip downstream integration/e2e shards automatically.

