<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg">
    <img src="assets/logo-light.svg" alt="bayt" width="360">
  </picture>
</p>

# bayt

Bayt gives you cryptographic, content-addressed incremental invalidation on top of the build tools you already use — gradle, pnpm, go, cargo, make, whatever. One CUE declaration per target generates every file your existing tools expect: `Taskfile.yml`, per-target `Dockerfile`s, `compose.yaml`, `skaffold.yaml`, `docker-bake.hcl`, `.vscode/tasks.json`, plus a canonical per-target JSON manifest.

You don't migrate away from your build tool. You just stop hand-maintaining seven files that all describe the same target in slightly different ways.

Bayt is an opinionated build-config generator: you describe targets in CUE, it emits the toolchain-specific files. It pairs naturally with [sayt](https://github.com/bonisoft3/sayt) (sayt's `generate` verb invokes bayt as one of its rulemap steps) but bayt is standalone — you can run `bayt` directly from any project containing a `bayt.cue`. If you're happy with `.vscode/tasks.json` you don't need bayt. If you're tired of your build graph disagreeing with your compose graph which disagrees with your CI graph, bayt is the DSL that makes one source of truth for all of them.

Bayt also keeps operational concerns next to the asset that needs them: portable entrypoints, health checks, and configuration injection. The same declaration can drive local development, CI, and remote builders, making validation repeatable wherever code is produced.

## Why bayt?

- **One target, every format.** `srcs`, `deps`, `outs`, `cmd` — declared once in CUE, emitted into Taskfile, Dockerfile, compose, skaffold, bake, and vscode. No drift, no copy-paste.
- **Merkle-chain fingerprinting.** Every target hashes its own manifest + srcs + each direct dep's stamp file. A change anywhere in the DAG cascades exactly once per layer. Fast, cryptographic correctness without cumbersome rule DSLs or bespoke build wrappers.
- **Works with what you have.** Your gradle/pnpm/go commands keep running them. Bayt doesn't replace `./gradlew` or `pnpm install`; it just makes sure they run exactly when they need to.
- **Shared stack definitions.** Concept libraries (`gradle`, `pnpm`, `mise`) capture per-toolchain primitives. A new gradle service is five lines of CUE: `_proj: sayt.gradle & { dir: "..." }`.
- **Composed caching.** Bayt's content-addressed cache avoids unnecessary target work while Gradle, pnpm, Go, and other tools retain their native incremental caches. Use local disk by default, or attach a remote cache for ephemeral runners and remote builders.
- **Gradual adoption.** Start with one target. Add more when the hand-maintained files get painful. No all-in moment.

Every document about bayt, with its type and status, is listed in [docs/index.md](docs/index.md).

## Install

Pin the release in your project's `.mise.toml`:

```toml
[tools]
"github:bonisoft3/bayt" = "0.92.0"
```

`bayt` is then on PATH. Run from any directory containing a `bayt.cue` to get the `.bayt` generated dir with all configuration your build needs:

```bash
bayt generate --recursive
```

In a workspace with many projects, `bayt generate --all` regenerates every project in dependency order with maximum parallelism — much faster than per-project invocations. The CLI also exposes the supporting tools: `bayt fingerprint`, `bayt cache gc|status|clear` for the content-addressed cache, and `bayt where root|runtime` to print bayt's own install location.

**Sayt pairing (optional).** To regenerate Bayt outputs with `sayt generate`, pin Bayt in mise and register its Sayt stack.

```yaml
say:
  generate:
    rulemap:
      auto-bayt:
        cmds:
          - use: "mise:github:bonisoft3/bayt//stacks/sayt/auto-bayt.nu"
            do: auto-bayt
```

## Getting started

Start with one target. Here's a gradle service:

```cue
// services/my-service/bayt.cue
package my_service

import sayt "github.com/bonisoft3/bayt/stacks/sayt"

_proj: sayt.gradle & {
    dir: "services/my-service"
    targets: {
        "launch": dockerfile: from: ref: ":build"
        "release": bake: image: "gcr.io/proj/my-service"
    }
}

project: _proj
```

From the project dir:

```bash
bayt generate
```

This emits target-scoped files under `.bayt/`: `.bayt/bayt.<target>.json` (the manifest), `.bayt/Taskfile.<target>.yaml`, `.bayt/Dockerfile.<target>`, `.bayt/compose.<target>.yaml`, `.bayt/skaffold.<target>.yaml`, `.bayt/bake.<target>.hcl`, and `.bayt/vscode.<target>.json`. It also emits aggregate roots such as `Taskfile.yml`, `Taskfile.bayt.yml`, and `compose.yaml`. You hand-author the tool roots once; the generated `.bayt/` tree is committed and lint enforces that it is not edited by hand.

Now `task bayt:build` runs `./gradlew assemble` only when sources changed. `task bayt:test` runs only when build or test sources changed. Touching any upstream file cascades through the chain automatically. If you run the same target twice with no changes, nothing happens.

Adding a second service takes five more lines of CUE. Cross-project dependencies are first-class — `services/api` depending on `libraries/proto` gets proto's build stamp folded into api's fingerprint, so api rebuilds when proto's srcs change.

## The fields

Each directory with a `bayt.cue` is a project. A target is one buildable asset in that project: a setup layer, binary, test suite, runtime service, or release image. Declare its top-level fields once; Bayt derives the tool-specific nested configuration.

| Field            | Meaning                                                             |
|------------------|---------------------------------------------------------------------|
| `srcs`           | Files whose content change invalidates this target. `globs` and `exclude` refine the source walk. |
| `outs`           | Files this target exposes to consumers. `globs` and `exclude` define the artifact boundary. |
| `deps`           | Other targets to build first. Strings (same-project: `:target`, cross-project: `project:target`). |
| `visibility`     | `"internal"` (default) or `"public"`. Public targets are consumable cross-project. |
| `bake.image`     | Registry ref of a release image; its presence emits the bake build recipe. Push vs load is the `$PUSH_IMAGE` env at bake time. The `release` verb takes it. |
| `compose.up` / `compose.manual` | Runtime role: `up` is a load-by-name entry (launch, integrate); `manual` keeps a harness off the bare-`up` stack at `scale: 0` (reached by targeting it). |
| `cmd`            | The action to run. Shorthand `do: "cmd"` or the full rulemap.       |
| `env`            | Environment variables passed to cmd.                                |
| `activate`       | Toolchain prefix (usually `mise x --`). Defaults from `#project`.   |
| `dockerfile.from`| FROM source for this target's Dockerfile stage. Either a fresh image (`from: name: ...`, typically via an image preset like `bayt.nubox`) or a chain to another target (`from: ref: ":<target>"` for same-project, `"<project>:<target>"` for cross-project). Cross-project `from: ref:` automatically wires federation (compose include + additional_contexts + visibility check) — no separate `deps:` entry needed for the from-ref alone. Default: scratch (when no preset). |
| `cache.full`     | When true, on EXACT cache hit restore outs and skip cmd entirely. Default false (restore + run cmd, letting its own incremental engine no-op on warm outputs). Use `bayt.cache.full` capability to set. |
| `cache.similar`  | When true, on EXACT-match miss look for the closest cached entry (weighted intersection over inputs + user/branch/day) and restore as warm starting state. Default false. Use `bayt.cache.similar` capability to set. |
| `cache.remote`   | Remote backend policy (`"readwrite"` default, `"deps-only"`, or `"none"`), also overridable at runtime via `BAYT_CACHE_REMOTE`. Use `bayt.cache.restoreDeps` / `bayt.cache.noRemote` to set. |

### Where configuration belongs

Output blocks partition by an invariant, not by tool syntax:

| Block | Owns | Litmus test |
|---|---|---|
| `dockerfile` | Facts about the artifact: filesystem, entrypoint, baked `ENV` defaults, `expose`, the healthcheck *probe* | Changing it requires rebuilding the image |
| `bake` | How the artifact is produced and shipped: platforms, cache refs, registry identity, build args | Changing it never changes what runs — only build cost/location |
| `compose` | The target's role in one running stack: published ports, `depends_on`, network aliases, volumes, watch, `scale`/`up`, peer-URL environment | Meaningless without neighbors or a host |
| `skaffold` | The same role, for a cluster | — |

Fields that straddle the split get a target-level declaration that fans out,
so the author never picks the block: `bayt.healthcheck.*` templates take one
`healthcheck: {url: …}` and emit the probe into the Dockerfile (plain
`docker run` gets it) and the policy into compose (which carries
`start_interval`, a compose-only extension); target `env:` bakes `ENV`
defaults while `compose.environment` wires stack config over them.

`srcs` and `outs` are structured `{globs, exclude}`. The shorthand for the common case (no exclude) is one line:

```cue
srcs: globs: ["src/**/*.kt", "build.gradle.kts"]
outs: globs: ["build/libs/**/*.jar"]
```

A minimal target:

```cue
"build": bayt.build & {
    srcs: globs: ["src/**/*.go", "go.mod", "go.sum"]
    outs: globs: ["bin/app"]
    do: "go build -o bin/app"
}
```

For the 20% of targets that need OS variants (`windows`/`linux`/`darwin`, lowered into go-task `platforms:` so `task bayt:build` runs the right one per host), a container-only step (`dockerfile.do` — a Dockerfile RUN that emits no host task), dockerfile mounts, or compose decoration, the full `cmd: "builtin": { do, windows, dockerfile, compose }` rulemap is available alongside.

### Producer-controlled exposure: `outs` and `visibility`

Choose the producer's public surface deliberately:

- **`outs.globs/exclude`** — the producer's public interface. Cross-project consumers (`deps: ["foo:build"]`) get exactly these files via per-glob `COPY --from=<producer>` in the consumer's Dockerfile. Include a stamp only when the consumer needs to reuse it; otherwise omit it.
- **`visibility`** — `"internal"` (default) means same-project consumers only. `"public"` means cross-project consumers can `deps:` or `from:` reference this target. Generation fails at CUE-evaluation time if a cross-project dep targets an internal target.

Use `deps` when the consumer needs a producer's declared artifacts. Use `dockerfile.from.ref` when it extends the producer's image filesystem. Runtime services join a stack through `compose`; they do not become build dependencies merely because they run together.

```cue
_proto: sayt.gradle & {
    dir: "libraries/proto"
    targets: "build": visibility: "public" // api can deps: ["libraries_proto:build"]
}
```

### Synthetic views: `:srcs`, `:outs`, `:foo:bayt`

Every target with a Dockerfile auto-emits three sibling synthetics consumers can address with the `:view` suffix:

| Synthetic | Content |
|---|---|
| `:foo:srcs` | scratch image holding the target's `srcs.globs` — the input source closure |
| `:foo:outs` | scratch image holding the target's `outs.globs` — the artifact view. Declared even when `outs` is empty, where it emits no image: that is how a consumer deps an image-only target (launch/release), federating its compose fragments without copying its tree |
| `:foo:bayt` | scratch image holding the target's scaffolding fileset (fragment, Dockerfile, taskfile, manifest, the go-task roots, up closure) plus its deps' chained scaffolding — nothing from sibling targets, so a sibling's definition churn never invalidates a consumer layer |

Use `:srcs` when a consumer needs the source closure, `:outs` when it needs built artifacts, and `:foo:bayt` when it needs the target's generated build definition. Bayt resolves each view transitively, so consumers name the immediate dependency rather than its entire upstream chain.

### `dockerfile.from`: chain or fresh image

Each emitted Dockerfile stage's FROM is the producer's choice. Target refs: `:target` (same project) or `project:target` (cross):

```cue
// Leaf: FROM an image. Use a base preset (sets stage + preamble too).
"setup": dockerfile: bayt.nubox

// Chain: FROM another target in the same project. Inherits the upstream
// stage's filesystem (toolchain installs in /root/.local/, .task/ stamps,
// project tree). Stack defaults already do this for build/test/integrate.
"build": dockerfile: from: ref: ":setup"

// Cross-project chain — common pattern for stacks that want to inherit
// a shared base (workspace-root setup, JVM toolchain stage, etc.).
"setup": dockerfile: from: ref: "workspaceroot:setup"
```

The chain form means the build stage *is* the setup stage extended — no `mise install` re-run inside build, and `task bayt:build`'s `::bayt:setup` dep correctly short-circuits on the inherited stamp.

**Cross-project from-refs federate automatically.** A `from: ref: "X:Y"` is enough — bayt wires the compose include for X, the `additional_contexts` entry for the FROM alias, and the visibility check on Y in one go. You only add `deps: ["X:Y", ...]` when you also need the dep's `outs` COPY'd in (the explicit-data path), separate from the FROM-chain inheritance.

## Stacks and distros

Stacks and distros package repeatable toolchain and operating-system conventions as composable CUE fragments. They provide sensible defaults without hiding the generated Dockerfile, Taskfile, Compose, and Bake configuration; projects can inspect or override the emitted result when their environment differs.

A *stack* captures what a language toolchain needs. Bayt ships toolchain stacks for go, gradle, pnpm, bun, uv and mise, plus the `sayt` umbrella:

- **`stacks/go`** — go concept fragments: `modDownload` (the module closure as a `deps` layer), `build` (`#build`, excluding `**/*_test.go` by default while keeping `**/testdata/**` included), `bakeBuildCache` (opt-in OCI-layer `GOCACHE` materialization into `.gobuildcache` via `GOCACHEPROG` plus `go test -exec true ./...`), `cacheOverlay` (opt-in shared `/root/.cache/go-build` + target-locked `.gobuildcache` `cache.nu` overlay via `GOCACHEPROG -overlay` and `state.cache: true` so OCI layers stay zero-byte while CAS warms cold builders and runtime containers), `compileTests` (`go test -exec true ./...` companion), `test`, `integrationTest` (a nested `it/` module keeps daemon-needing testcontainers off the service graph), `vet`, `run`. Go cache mounts set `sharing: "shared"` for concurrent `flock`-safe access. A stage preamble points `GOMODCACHE` (and, under `bakeBuildCache` / `cacheOverlay`, `GOCACHE`) at a project-local closure in-container; the host keeps go's shared caches.
- **`stacks/gradle`** — kotlin/java/gradle concept fragments: `depsResolve` (the dependency closure as a read-only dep-cache layer), `assemble`, `test`, `integrationTest`, `jibBuildTar`, `check`, `run`. Default srcs scoped to `src/main/` for `assemble` (so test edits don't invalidate build); `bayt.cache.full` on `assemble` and `integrationTest` (gradle's daemon cold-start is too costly to pay on every cache hit). Emits `.bayt/init.gradle.kts` per project pointing gradle's local build cache at `$BAYT_CACHE_DIR/gradle` — gradle's per-task cache and bayt's per-target cache share the same on-disk store and complement each other (per-task hits when only some inputs changed, per-target full skips when nothing changed).
- **`stacks/pnpm`** — pnpm/node/vite/vitest concept fragments: `install` (the dependency closure as a layer), `build`, `test`, `dev`, `testInt`, `testE2E`, `lint`. Test srcs split between `srcsTest` (`*.test.ts(x)`) and `srcsIntegrate` (`*.spec.ts(x)`) matching the repo's vitest convention. pnpm store cache mount.
- **`stacks/bun`** — bun/Node.js concept fragments: `install` (the dependency closure as a layer), `build`, `test`, `testInt`, `testE2E`, `dev`, and the `srcsBuild`/`srcsTest`/`srcsIntegrate` source sets. `installFlags` pins `--frozen-lockfile --ignore-scripts`: the lockfile stays authoritative, and lifecycle scripts defer downstream because they need source the deps layer does not carry. bun store cache mount.
- **`stacks/npm`** — npm/Node.js concept fragments, shaped like `stacks/pnpm`: `install` (`npm ci` over the npm cache mount, keyed on `package.json`, an optional `.npmrc` and `package-lock.json`), `build`, `test`, `testInt`, `testE2E`, `dev` (its CMD a default, so a leaf can pass `-- --host 0.0.0.0` through), and the `srcsBuild`/`srcsTest`/`srcsIntegrate` source sets.
- **`stacks/composer`** — PHP/Composer concept fragments: `install` (`vendor/` as a layer, `--no-scripts --no-autoloader`, guarded so a respelled command keeps `--no-scripts`), and `dumpAutoload` (its own cmd at priority -1, so it composes with a target's builtin and runs first, writing `autoloadOuts` and re-firing the `post-autoload-dump` hooks install skipped; `post-install-cmd` never runs). Both carry `toolEnv` (`COMPOSER_ALLOW_SUPERUSER`). The cache is mounted at both dirs composer may pick, `~/.cache/composer` where XDG is in use (leap, so nubox) and `~/.composer/cache` elsewhere.
- **`stacks/uv`** — python/uv concept fragments: `sync` (the locked environment as a `deps` layer), `build` (`compileall`, python's nearest thing to a link step), `test`, `integrationTest`, and an opt-in `bytecode`. uv owns the environment and mise owns the interpreter, so every fragment carries `toolEnv`. The venv is presence-gated through `state` rather than declared as `outs` — it is not relocatable in either direction, and the host CAS drops the interpreter symlinks — so stages reach it by FROM-chaining the `deps` stage. Layout is a parameter, not a pair of overrides: `(sayt.#uv & {srcDir: "app", unitDir: "tests"}).out` reaches both the source globs and the commands that walk them, so a project on a different tree states each directory once. Source globs sit in the framework-side `defaultGlobs` and are `| null`, so a project with no such tree deletes the key outright.
- **`stacks/mise`** — toolchain installer. `install` (provisions the project's `.mise.toml`), `exec` (sets `activate: "mise x --"` so cmds resolve through mise's shim layer), `doctor`. Used as a building block by other stacks.
- **`stacks/sayt`** — umbrella that maps the 10 sayt verbs (setup/build/test/launch/integrate/release/verify/generate/lint/doctor) onto stack fragments. `sayt.go`, `sayt.gradle`, `sayt.pnpm`, `sayt.npm`, `sayt.pnpmWorkspace`, `sayt.uv` are the standard mappings projects compose against. `sayt.pnpmWorkspace`'s setup provisions the shared toolchain layer: it runs the workspace root's `mise install`, so consumer setups FROM-chaining it install only their project's tool delta. `sayt.inject` adds the docker bridge plumbing for bkid flows; `sayt.ci` is the bkid runner: inject plus a RUN that bakes a closure (`#closure`, default `integrate`) and brings it up as a stack of its own (`${BKID_PROJECT}_<#check>`), on bayt's `bkid` image preset.

A *distro* captures what a base image's package manager needs. The axes are different: you pick a stack from what the project is written in, a distro from what the base image is — and a package manager spans distros (`apk` covers Alpine and Wolfi, `apt` covers Debian and Ubuntu), so the libraries are named for the manager.

- **`distros/apt`**, **`distros/apk`**, **`distros/zypper`** — each exports one `#install` definition taking `pkgs` and producing an `out` that composes into either position a package install occupies: a `dockerfile.defaultPreamble` entry in-stage, or `cmd: "builtin": dockerfile:` on a shared target. Each owns its manager's cache mounts, and the layer keeps only what the image needs — apt mounts `/var/cache/apt` plus `/var/lib/apt/lists`, zypper mounts all of `/var/cache/zypp` (its metadata is build-time scratch), so no arm needs a `clean` tail. Mounts are project-scoped and locked: a package manager keeps a lock file and fails rather than waiting. Bayt also exports a universal `#users` palette (`root: 0:0`, `nobody: 65534:65534`, `nonroot: 65532:65532`, `vscode: 1000:1000`) providing numeric UID and GID allocations for BuildKit `--link` cache-independent `COPY --chown` and `USER` directives, satisfying `#userIdentity`.

The go and gradle stacks ship an opt-in non-verb `deps` target that bakes the dependency closure into an image layer: go downloads via the RUN-only `dockerfile.do` form (below) and downstream `build` COPYs it in via `:deps:outs`; gradle resolves a read-only dep cache that rides into `build` through the FROM chain (`GRADLE_RO_DEP_CACHE`). pnpm folds the same idea into its `setup` verb instead — `install` materializes the closure as a layer directly.

Using the umbrella collapses a typical service to a handful of lines:

```cue
_api: sayt.gradle & {
    dir: "services/api"
    targets: {
        // Cross-project deps: producer must mark visibility "public".
        // Same-project deps reachable via `dockerfile.from.ref` (here
        // sayt.gradle defaults build → FROM `:setup`) don't need to be
        // restated in `deps:` — chainedDeps walks both sources.
        "build": deps: [
            "libraries_proto:build",
            "plugins_jvm:build",
        ]
        "release": skaffold: image: "gcr.io/proj/api"
    }
}
```


## Healthcheck templates

`bayt.healthcheck.*` are composable fragments that wire a target's
Dockerfile HEALTHCHECK + compose healthcheck override + any required
tool COPY (`microcheck`'s `httpcheck` / `portcheck` static binaries) in
one declaration. Five templates ship today:

| Fragment | Probe | Tool source |
|----------|-------|-------------|
| `bayt.healthcheck.http200` | HTTP GET exactly 200 | native host probe; pinned curl + BusyBox in containers |
| `bayt.healthcheck.http`     | HTTP GET 2xx           | `httpcheck` from microcheck (auto COPY) |
| `bayt.healthcheck.tcp`      | TCP listener up        | `portcheck` from microcheck (auto COPY) |
| `bayt.healthcheck.postgres` | `pg_isready`           | bundled in postgres image |
| `bayt.healthcheck.redis`    | `redis-cli ping` PONG  | bundled in redis image |
| `bayt.healthcheck.ollama`   | model listed via `ollama list` | bundled in ollama image |


Defaults follow "probe aggressively, fail leniently" (1s interval,
30 retries, 200ms start interval, and a 30s start period. The templates carry
service-specific defaults where they are needed.

```cue
"release-proxy": sayt.release & bayt.healthcheck.http & {
    healthcheck: {
        url:           "http://127.0.0.1:8081/health"
        authorization: "Bearer secret-token"
    }
    dockerfile: from: name: "caddy:..."
}

"release-cdc": sayt.release & bayt.healthcheck.http & {
    healthcheck: {
        url:          "http://127.0.0.1:8080/healthz"
        start_period: "120s"   // conduit's slot-init dance
    }
    ...
}
```

For an exact status contract, use `bayt.healthcheck.http200` with
`healthcheck: {port: 8080, path: "/health"}`. See [[SPEC#HTTP 200 probes|HTTP 200 probes]]
for redirects, TLS, header restrictions and container size tradeoffs.

Beyond healthchecks, `compose` passes through `networks`, `env_file`,
`pull_policy`, and `extra_hosts` for targets that need compose-level
decoration.

## depot.dev builds

Set `depot: true` on a `#project` to emit `.bayt/depot.hcl`, whose group
selects the runtime-image closure. At build time, resolve the project's Compose
graph with `docker compose --profile '*' -f compose.yaml config`, feed its YAML
to `docker buildx bake -f - -f .bayt/depot.hcl --print depot-build`, then pass
the evaluated plan to `depot bake -f - depot-build`. YAML preserves `x-bake`.
The optional `sayt/depot` action orchestrates this with pinned Compose and Buildx. Required
`env_file` inputs must exist when planning a build; keep runtime-only env files in
a separate Compose overlay passed only to runtime commands. Generation
needs no Docker or Compose, and CI supplies image tags, cache settings, and outputs.

`bayt depot-plan` reads evaluated Bake JSON with `--plan <file>` and
fingerprints the `depot-build` group's leaves for `sayt/plan`.

## Merkle-chain invalidation, in one diagram

```
Edit a source in libraries/proto
        │
        ▼
proto.build.hash changes              (own srcs fingerprint flips)
        │
        ▼                              (consumer fingerprints proto's stamp)
services/api/build.hash changes
        │
        ▼
services/api/test.hash changes     (test fingerprints build's stamp)
```

Each task's stamp = `hash(platform-key + srcs + each direct-dep stamp file)`. Because go-task runs deps before evaluating the parent's `status:`, each dep's stamp on disk reflects its latest state by the time the parent reads it. Invalidation propagates one hop at a time through the real file system — no recursive walk, no dependency-graph library, just stamp files on disk acting as content-addressed identities for each subtree.

That's the same key recipe the remote cache (bazel-remote / ORAS) uses, so a L0 miss can become a L1/L2 fetch instead of a rebuild whenever someone else has already built the same content.

## Architectural comparison: Bazel and Bayt

Bazel is a foundational engineering achievement — much of Bayt's core model is directly inspired by it: content-addressed Merkle invalidation, declarative `srcs`/`deps`/`outs`, and remote cache federation. The difference lies in architectural strategy and trade-offs, not quality:

### 1. Toolchain subsumption vs. toolchain inversion
- **Bazel inverts the toolchain**: Bazel decomposes compilation into tens of thousands of fine-grained micro-actions, executing each within an ephemeral user-space sandbox. While principled, this bypasses the native in-memory caching and persistent daemons of modern language toolchains (`GOCACHE`, `pnpm`'s hardlink store, `vitest`'s module graph). Sandboxing every micro-action can generate thousands of short-lived processes and heavy VFS metadata contention on macOS and Linux filesystems.
- **Bayt subsumes the toolchain**: Bayt establishes boundaries at natural package and target nodes. It verifies inputs in milliseconds via cryptographic Merkle hashes memoized by `(mtime, size)`, skipping clean targets immediately (`exit 10`). When work is needed, it hands off directly to the native toolchain's multi-threaded compiler, preserving its internal caching and worker optimizations intact.

### 2. The isolation spectrum: host inner-loops and OCI containers
- **Bazel's sandbox**: Operates per action via macOS Seatbelt (`sandbox-exec`) or Linux user/mount namespaces. It carries process and VFS setup costs while still sharing the host OS kernel and potentially reading host-installed dependencies if toolchains are not fully static.
- **Bayt's two distinct tiers**:
  - *Native host execution*: Zero-overhead, sub-second turnaround for local inner-loop iteration. Developers get immediate feedback without fighting sandbox permissions or IDE wrappers.
  - *OCI container isolation (`bayt.nubox` / BuildKit)*: Full Linux kernel namespace, cgroup, network (`network: "none"`), and rootfs isolation for CI and integration testing. This provides strictly stronger isolation than user-space sandboxing, paired with BuildKit cache mounts (`/root/.cache/bayt`, `/root/.cache/go-build`, pnpm store) for fast warm builds.

### 3. Measured on a Bazel-native codebase
Sourcegraph's public snapshot was ported to Bayt the way Gazelle ports a repo to
Bazel: a generator reads `go list -deps -json` and emits one project per package
group. Consecutive upstream commits were then replayed through both tools on one
laptop, running the **whole Go unit-test suite** at each — the 286 packages whose
tests need neither postgres nor the network, chosen from Sourcegraph's own Bazel
tags so both tools run the same set. Bazel ran with Sourcegraph's CI remote-cache
settings and the host module cache; the shared remote cache is
[depot](https://depot.dev).

| | Bazel | Bayt (host) | Bayt (container) |
|---|---|---|---|
| cold — nothing cached anywhere | 776s | **161s** | 336s |
| fresh runner, warm remote cache — nothing to re-run | 227s | **2.2s** | — |
| fresh runner, warm remote cache — tests to re-run | 1651s | **159s** | — |
| incremental — nothing to re-run | **0.8s** | 1.1s | 27.5s |
| incremental — tests to re-run | 263s | **14.1s** | 22.2s |

Incremental rows are medians over 20 replayed commits (12 that change nothing for
the suite, 7 that re-run tests); remote rows over 5. Bazel's cold figure keeps its
repository cache, so dependency downloads are free and only actions are cold. The
container tier has no remote row: its remote story is a registry-backed BuildKit
cache, a different mechanism from Bayt's own, and a number from it would not
compare like with like.

Two shapes produce this. One `go test` invocation covering every package lets the
toolchain's own result cache supply per-package granularity, where Bazel drives a
sandboxed action per test target; and a target's inputs are proved unchanged by one
enumeration per directory against a stat memo, not by a graph held in a resident
daemon — which is why a no-op commit costs a stateless CLI about what it costs a
server. The fresh-runner rows are that argument carried over a network: with every
result already cached, Bazel still spends 227s reconstructing its graph and
materialising 322 test results and their inputs, while Bayt asks one question about
one target.

Bazel keeps the no-op commit on a warm machine, and it is unmatched where a build
really is a graph of a hundred thousand fine-grained actions. What the table shows
is that a test suite is not that graph, and paying per action to treat it as one
costs more than it returns.

The container tier is the same suite in a hermetic stage, ~1.5x the host tier on an
incremental commit. It is also the only tier that fails when a declaration is
incomplete: porting Sourcegraph it caught assembly and cgo sources missing from
`stacks/go`, fixtures the tests read, a package reached only from a test file, and
a `git` the suite shells out to — each of which the host tier built green with a
cache key that was quietly wrong.

### 4. Pragmatic fit
- **Where Bazel is unmatched**: Giant homogeneous monorepos (hundreds of thousands of targets), massive C++/Java codebases requiring cross-package action granularity, and organizations with dedicated build-infrastructure teams to maintain custom Starlark rules and remote execution farms.
- **Where Bayt fits best**: Teams maintaining mixed modern stacks (Go, TypeScript/pnpm, Kotlin/Gradle, Rust) who want instant single-afternoon onboarding, transparent IDE support, and sub-second developer inner loops without replacing their existing tools.

Worth noting: the two are not mutually exclusive. `.bayt/bayt.<verb>.json` is a machine-readable description of every target's action; a team that grows into needing Bazel can feed that into a rule-gen layer rather than starting from scratch. Bayt is useful scaffolding whether you stop there or eventually move beyond.

## Emitted files

Bayt emits target-scoped files as `<tool>.<target>.<ext>` under `.bayt/`.
There is no monolithic per-tool output: a project can materialize precisely the
subset of the graph its target needs, allowing generated definitions to take
part in dependency and cache boundaries. The tool roots (`Taskfile.yml`,
`compose.yaml`, `skaffold.yaml`)
are **user-authored**: you write them once and point their includes at the
`.bayt/` aggregates below.

### Additional generated files

Projects can emit structured files alongside Bayt's built-in outputs:

```cue
project: bayt.#project & {
    files: "settings.yaml": {enabled: true}
    targets: build: files: "settings.json": {enabled: true}
}
```

Project filenames are preserved (`.bayt/settings.yaml`); target filenames
include the target (`.bayt/settings.build.json`). The format, collision and
input contracts are specified in [[SPEC#Additional file emission]].

`stacks/sayt.gate` derives `.bayt/say.yaml` for the declared generate, build, lint and test
Task targets. Custom checks belong in those targets' command maps, where their
inputs, outputs and dependencies participate in the same graph. The project
owns the glue: after running Bayt generation, it can copy the gates into its
Sayt configuration:

```sh
cp .bayt/say.yaml .say.yaml
```

The configuration remains typed by Sayt's schema; conflicting values fail.
Pronto generates its own `.say.yaml` with these gates, so its bootstrap can run
before `.bayt/say.yaml` exists.

### Authored roots

User-authored roots (you write these; bayt never overwrites them):

| Path                        | Purpose                                                          |
|-----------------------------|------------------------------------------------------------------|
| `Taskfile.yml`              | root go-task; its `bayt:` include points at `./.bayt/Taskfile.bayt.yml` |
| `compose.yaml`              | root compose; includes `./.bayt/compose.yaml`                    |
| `skaffold.yaml`             | root skaffold (`requires:` of the per-target configs); cross-project graph composition is user-owned |
| `.vscode/tasks.json`        | user merges the `.bayt/vscode.<n>.json` entries in (no native include mechanism) |

Emitted under `.bayt/`:

| Path                        | Purpose                                                          |
|-----------------------------|------------------------------------------------------------------|
| `.bayt/bayt.<n>.json`       | canonical per-target manifest (srcs, outs, deps, cmds, …)        |
| `.bayt/Taskfile.yml`        | launch shim — root for bayt-initiated `task -t .bayt/Taskfile.yml bayt:<n>` |
| `.bayt/Taskfile.bayt.yml`   | bayt namespace aggregate (target + dep includes)                 |
| `.bayt/Taskfile.<n>.yaml`   | per-target go-task include                                       |
| `.bayt/Dockerfile.<n>`      | per-target Dockerfile body                                       |
| `.bayt/compose.yaml`, `.bayt/compose.bayt.yaml` | compose aggregate includes for the user root |
| `.bayt/compose.<n>.yaml`    | per-target compose service                                       |
| `.bayt/compose.<n>.closure.yaml` | up targets only (`compose.up: true` — launch/integrate): flat include of the target's fragment closure + the reserved `bayt` alias, loadable with no user root or federation (`docker compose -f … up bayt`) |
| `.bayt/skaffold.<n>.yaml`   | per-target skaffold config                                       |
| `.bayt/bake.<n>.hcl`        | per-target bake HCL                                              |
| `.bayt/depot.hcl` | depot.dev runtime-image build `group` — only with `#project.depot` |
| `.bayt/vscode.<n>.json`     | per-target vscode task entries (build/test only). User merges into `.vscode/tasks.json`; `sayt lint` warns on drift. |

The `.bayt/` directory is generated but committed. A single `sayt generate` (or `bayt generate --all`) rebuilds the whole tree atomically.

A bare `docker compose up` starts exactly the runtime stack: the non-`manual`
targets with a `compose:` block (launch, release-* service siblings).
Build-graph stages, the `_srcs`/`_outs`/`bayt` synthetics, and `compose.manual`
harnesses (integrate) are emitted with `scale: 0` — in the model so `service:`
build contexts resolve, but no container. The root's short-name aliases are
profile-gated under their own names, so `docker compose up integrate` still
works — it targets the alias (`scale: 1`) and runs the harness (naming a service
auto-activates its profiles) without the alias joining a bare up. Combine
with `--no-build` (or `BAYT_PULL_POLICY=missing` under `images: pull`) for a
runtime-only up that never touches the build graph. Local images carry their
compose project tag (`bayt-<svc>:${BAYT_IMAGE_TAG:-${COMPOSE_PROJECT_NAME}}`)
and `:latest`, so multiple checkouts never collide. Anything that flattens
the root for bake (`docker compose config -o` piped to `buildx bake`) must
pass `--profile "*"` to keep the alias target names in the flat file, and a
manual `docker compose down` needs the same flag to reap containers started
through an alias (`sayt integrate` already tears its stacks down by project
label, which is profile-blind).

Up targets (`compose: up: true` — the sayt stack sets it on launch and
integrate) additionally get `.bayt/compose.<n>.closure.yaml`: a FLAT
include of exactly the fragments the target's graph reaches, computed
inductively at generate time (the manifest's `upClosure` field), so
loading it is linear — compose's ApplyInclude re-parses per include path
and must never recurse. The file defines one service, the reserved
`bayt` alias (extends the qualified entry service, `scale: 1`), so
`docker compose -f .bayt/compose.integrate.closure.yaml up bayt`
works identically in every project — that's what the generated ci RUN
bodies use inside a bkid runner, where the user root and federation files
may not exist. Services defined outside the bayt graph ride in via
`#project.compose.includes` (a bare-services file, no includes, declared
in the referencing target's srcs so it reaches the layer and the
fingerprint); overlay projects widen the closure to the union of local
targets' closures, since bayt can't resolve hand-alias names (`caddy` →
release-proxy) to targets. Overlays must not define `bayt`.

## Design principles

1. **One declaration, every format.** Cross-cutting concerns live once on `#target`; each emitter projects into its own output format.
2. **Canonical manifest as the source of truth.** `#manifestGen` produces format-neutral JSON; every other emitter consumes it. So do downstream tools like `fingerprint.nu` and `cache.nu`.
3. **Pure CUE for schemas; impure nushell for I/O.** `generate.nu` is the only layer that touches the filesystem. `fingerprint.nu` hashes files. `cache.nu` talks to HTTP caches. CUE stays deterministic and sandboxable.
4. **No path math in CUE.** Repo-relative `../` computation lives in nushell, which has a proper path library. CUE carries structured data (`{name, projectDir}`), nushell joins it.
5. **Fragments via unification, not inheritance.** Verbs (`setup`, `build`, …) and base presets (`nubox`, `busybox`, …) are plain structs, not closed `#`-prefixed definitions — CUE's closed conjunction rejects cross-def fields. See the closedness note in `core/bayt.cue`.
6. **Version intent vs. version lock.** Base image tags go in `bayt.cue`; digests live in `images.lock.cue`, bumped as ordinary dependency changes.
7. **Pin what the archive can honor.** OS-package installs go through `distros/*` (`(zypper.#install & {pkgs: ["findutils=4.10.0-160000.2.2"]}).out`). The policy follows archive retention rather than being uniform: zypper requires a `name=version` pin and rejects a bare name at evaluation, because leap retains versions for the life of a release; apt takes a major.minor wildcard (`git=1:2.47.*`), because Debian/Ubuntu keep one revision per package in `-updates`, so an exact pin encodes a dated build failure, while a stable release holds each upstream major.minor for its life, so the wildcard resolves as long as the base does and a bare name would drift majors; apk takes bare names, because Alpine prunes. Where a build needs the exact packages, prefer a leap base, or point apt at `snapshot.ubuntu.com`, which fixes resolution at a timestamp. The base image is always digest-pinned, so reproducibility holds across registry-side base updates regardless — but the pin and the archive are two clocks, and they drift: a digest-pinned base eventually meets packages rebuilt against a libc it does not ship. Refresh the base pin when that happens. Nothing catches it until something forces a cold build, so a layer can stay broken for as long as its cache key holds.
8. **Never swallow errors.** fingerprint.nu fails fast on a malformed manifest, a missing dep manifest or srcs that match no file, and cache.nu on a failed PUT. A misconfigured target surfaces immediately instead of poisoning the cache with silent defaults.

## Layout

```
plugins/bayt/
├── README.md              ← this file
├── SPEC.md                ← what a bayt.cue may contain, field by field
├── bayt / bayt.nu         ← CLI entry (generate / fingerprint / cache / where)
├── bin/                   ← launchers (`bayt` sh + `bayt.ps1`) for PATH use
├── core/                  ← CUE package `bayt`: schema + emitters
│   ├── bayt.cue             (#target, #project, #cmd, #dockerfile, #compose,
│   │                         #skaffold, #bake, #vscode, #taskfile, #mount)
│   ├── capabilities.cue     (bayt.incremental, bayt.cache, …)
│   ├── healthcheck.cue      (bayt.healthcheck.* templates)
│   ├── images.cue           (nubox / bkid / busybox / scratch presets
│   │                         — set dockerfile.from)
│   ├── images.lock.cue      (digest pin per image — package.json-style)
│   ├── emitter.cue          (#render — composes the per-format generators)
│   ├── gen_bayt.cue         (manifest emitter — the canonical .bayt/bayt.<n>.json)
│   ├── gen_taskfile.cue     (Taskfile + per-target Taskfile.<n>.yaml)
│   ├── gen_compose.cue      (Dockerfile.<n> + compose.<n>.yaml + roots)
│   ├── gen_skaffold.cue
│   ├── gen_vscode.cue
│   ├── gen_bake.cue
│   ├── generate.nu          (reads `render` output, writes files atomically;
│   │                         runs cache gc at end)
│   ├── mapaslist.cue        (#MapAsList helper for compose-friendly defaults)
│   ├── listutils.cue
│   └── *_check.cue          (vet-as-test stress patterns)
├── distros/               ← OS package-manager libraries
│   ├── apt/apt.cue         (#install: pinned apt-get + archive/lists mounts)
│   ├── apk/apk.cue         (#install: apk add + cache-dir mount)
│   └── zypper/zypper.cue   (#install: pinned zypper + /var/cache/zypp mount)
├── stacks/                ← language preset libraries
│   ├── go/go.cue           (go concept fragments: modDownload, build,
│   │                        test, integrationTest, vet, run)
│   ├── gradle/gradle.cue   (gradle concept fragments: depsResolve, assemble,
│   │                        test, integrationTest, jibBuildTar, check, run)
│   ├── pnpm/pnpm.cue       (pnpm concept fragments + pnpmWorkspace)
│   ├── bun/bun.cue         (bun concept fragments: install, build,
│   │                        test, testInt, testE2E, dev)
│   ├── npm/npm.cue         (npm concept fragments: install, build,
│   │                        test, testInt, testE2E, dev)
│   ├── composer/composer.cue (composer concept fragments: install,
│   │                        dumpAutoload)
│   ├── uv/uv.cue           (uv concept fragments: sync, build, test,
│   │                        integrationTest, bytecode)
│   ├── mise/mise.cue       (install / exec / doctor — used by other stacks)
│   └── sayt/               (umbrella — maps 10 sayt verbs onto stack
│       ├── sayt.cue         fragments; sayt.gradle, sayt.pnpm, …
│       └── inject.cue       docker bridge plumbing for bkid flows)
├── runtime/               ← impure nushell bits invoked by generated files
│   ├── fingerprint.nu       (content hash + Merkle chain, git-aware,
│   │                         platform-key includes arch + libc flavor)
│   ├── cache.nu             (3-backend cache wrap: local-FS / bazel-remote /
│   │                         ORAS; `cache.nu run` is the per-cmd wrap;
│   │                         `cache.nu gc` evicts oldest mtimes to budget)
│   ├── where.nu / tools.nu  (bayt install-path lookup `root|runtime` +
│   │                         tool invocation helpers)
│   ├── bayt / bayt.ps1      (slim in-container launchers)
│   ├── nu.toml / cue.toml / oras.toml / curl.toml  (mise tool stubs pinning the runtime)
│   └── *_test.nu            (cache + fingerprint nu test suites)
└── tests/
    ├── bayt_test.nu         (positive + negative suite runner)
    ├── *_it.nu              (docker-backed: registry cache-hit, diamond
    │                         dedup, scoped clamp, bazel-remote wire
    │                         contract)
    ├── bazel_remote.nu      (disposable bazel-remote, shared by the
    │                         cache suites; not a suite itself)
    └── _negative*/ _positive*/  (intentional-fail / -pass CUE packages)
```

## Run the tests

bayt's own dev workflow is wired through standard sayt verbs (so the
sayt:sayt-dev-loop TDD skill can drive it):

```bash
cd plugins/bayt
just sayt build      # see plugins/bayt/.say.yaml for what each verb runs
just sayt test
just sayt integrate
```

Suites are discovered by glob and run in parallel. Direct invocation of a
single suite also works (skip the sayt wrapper):

```bash
nu tests/bayt_test.nu          # the CUE positive/negative suites main()
                               # lists. Strict `cue eval`, not lenient
                               # `cue vet`.

nu runtime/cache_test.nu       # 12 nu tests: miss / hit / hit-with-full
                               # / disabled / failed-cmd / gc-evicts /
                               # gc-noop / manifest-bypass / warm with
                               # --similar / no warm without --similar
                               # / debug-log records decisions /
                               # similarity picks closest candidate.
```

## Contributing

- Bayt is written in CUE + nushell. Every piece of file I/O lives in `runtime/*.nu`; everything else is pure CUE.
- Prefer to add new capabilities as plain structs unifiable into `#target`, not as closed `#`-prefixed definitions.
- Run `sayt test` before opening a PR, and `sayt integrate` when a change touches the runtime or the emitted compose graph.
- Keep the core schema small. Stacks are where toolchain-specific knowledge lives.
- No path math in CUE. Use nushell's `path` primitives from `fingerprint.nu` or equivalent.
- Never swallow errors — `try/catch` with a fallback is a smell. Let misconfigurations fail fast.

## License

[MIT](LICENSE)
