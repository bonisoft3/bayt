---
type: reference
title: The bayt target, specified
description: What a bayt.cue may contain beyond its field list — #cmd and its override levels, refs and views, runtime bring-up, transitive walking — and the cache that keys on it.
---

# The bayt target, specified

Normative: the guards in `core/*_check.cue` fail a target that violates the
shape, so a statement here is a claim `bayt_test` can refute. The field list is
`core/bayt.cue` (`#project`, `#target`, the output blocks); this is what the
field list cannot say.

## A `bayt.cue`

One per project directory, in its own package, exporting `project:
bayt.#project`. Generation is two CUE passes: pass 1 collects the cross-project
refs; pass 2 loads each referenced project's emitted manifests and renders
through a generated driver, `.bayt/render.cue`. Projects never import each
other's CUE: cross-project facts travel as emitted manifests, which keeps every
project relocatable.

`project.dir` is relative to the workspace root. At the root, both `""` and
`"."` mean depth zero: a closure inside `.bayt/` needs one `../` to reach its
project files. The manifest retains the declared spelling; the manifest
generator treats both root spellings alike when calculating depth and prefixes.

Verbs, presets and capabilities (`sayt.build`, `bayt.nubox`, `bayt.cache.full`)
are plain struct values unified into a target, not closed definitions:
composition is unification, never inheritance, so a fragment is declared far
from the target and merged at evaluation. Keyed entries (`defaultGlobs`,
`defaultPreamble`, `cmd`) let another stack or the project add, reorder by
`priority` or delete with `null`.

`#dockerfile.#mount` carries `type`, `target`, `scope` (`"target" | "project" | "global"`), and an optional `sharing` (`"locked" | "shared" | "private"`). When omitted, `sharing` follows the `scope` diagonal (`target`/`project` $\to$ `locked`, `global` $\to$ `shared`); flock-safe toolchains (`GOCACHE`, `GOMODCACHE`) set `sharing: "shared"` explicitly even under narrower scopes.

When a target sets `dockerfile.from: null` and `compose.image` without `compose.build`, `srcs`, `env`, `entrypoint`, `expose`, `cmds`, or any Dockerfile directives (`copy`, `preamble`, `epilogue`, `add`, `finalCopy`, `incremental`, `workdir`, `user`, `healthcheck`, `entrypoint`, `cmd`, `expose`, `mounts`, `secrets`, `extra_hosts`), the emitter omits `Dockerfile.<n>`, synthetic `_srcs`/`_outs`/`_bayt` stages, and the compose `build:` block, emitting a pure `image:`-backed compose service so runtime `depends_on` does not create false Bake dependencies.

## `#cmd` and the three override levels

```cue
#cmd: {
    priority: *0 | int              // lower runs first
    shell:    *"exec" | "nu" | "sh" | "bash" | "pwsh" | …
    do?:      string                // host form; omit for a RUN-only cmd
    stop:     *false | bool
    srcs:     {globs, defaultGlobs, exclude, defaultExclude, env?}   // additive; per-cmd stamps
    windows?: {do?, shell?}         // OS axis: each fully overrides do/shell
    linux?:   {do?, shell?}
    darwin?:  {do?, shell?}
    dockerfile?: null | {           // format axis: only the Dockerfile emitter reads it; null skips RUN
        inject?, mounts?, secrets?, network?
        do?:      string            // RUN-only form; with no base `do`, no task is emitted
    }
}
```

`inject` forces `shell: "sh"`: the wrapped body is a heredoc `RUN` that
`/bin/sh` interprets. For a secret with `var.path`, list its parent
directory in `inject.tmpfs` (for example, `tmpfs: ["/root/.docker"]`).
Use a dedicated directory. The mount hides its previous contents for the
entire RUN, even when the secret is empty, and discards all writes afterward.
Use `target` for a read-only secret file in a shared directory.

Incremental RUNs retain singleton injection around Task. Multi-command
injection and differing `dockerfile.do`/shell overrides are rejected: a shared
Task invocation cannot preserve their individual execution scopes.

```cue
// 1. Shorthand: `do` is the "builtin" rule.
targets: build: do: "./gradlew assemble"

// 2. Rulemap: named rules, priority order, null to delete.
targets: build: cmd: {
    "pregen":  {priority: -10, do: "./scripts/gen-code.nu"}
    "builtin": {do: "./gradlew assemble"}
}

// 3. Far-away decoration: a stack adds a mount to the "builtin" rule only.
targets: build: cmd: "builtin": dockerfile: mounts: [{type: "cache", target: "/root/.gradle", scope: "global"}]
```

The OS axis lives on the command, not the output block: the Taskfile emits one
line per variant under `platforms:`, the vscode entry emits `windows:`, and the
Dockerfile, compose, skaffold and bake are Linux and drop the Windows arm. A
target with several `do` cmds emits one internal task per cmd, chained by
priority, each with its own stamp and cache entry; the default task writes the
target stamp when all pass.

## Refs and synthetic views

```
":target"                                 same project
"project:target"                          cross project (project = the producer's #project.name,
                                          by default its dir with / → _)
":target:srcs" | "project:target:srcs"    scratch image of the target's srcs
":target:outs" | "project:target:outs"    scratch image of its outs
":target:bayt" | "project:target:bayt"    scratch image of its scaffolding
```

Every dockerfile target gets the three views as sibling compose services
(`<project>-<target>_srcs`, `_outs`, `_bayt`). A plain dep copies the producer's
workdir; `:outs` copies exactly its `outs`. `:outs` is
declared even when `outs` is empty, where it emits no image: depping it
federates the producer's compose fragments into the consumer's closure and
orders the two without copying, which is how a consumer names an image-only
producer (launch, release). `:bayt` carries the target's fragment, Dockerfile,
taskfile, manifest, go-task roots and up closure plus its deps' chained
scaffolding, nothing from siblings, so a sibling's churn never invalidates a
consumer layer. A `from: ref` is inheritance only and rejects views; a
cross-project `from: ref` federates on its own, and `deps` is added only when
the consumer also wants the dep's outs copied in.

Visibility is checked at the direct consumer-to-dep boundary: a cross-project
`deps` or `from.ref` onto an `internal` target fails generation. Once crossed,
transitive deps ride along regardless of their own visibility.

## Runtime bring-up

A container runs on bare `docker compose up` iff it declares a compose block and
is not `compose.manual` (a harness; the sayt stack sets it on integrate).
Everything else — build and setup stages, the synthetics,
manual harnesses — is emitted at `scale: 0`: in the model so `service:` build
contexts resolve, running no container. A user `compose.scale` wins. The root
`.bayt/compose.yaml` adds one short alias per target (`extends` the qualified
service), profile-gated under its own name and `scale: 1`, so `docker compose up
integrate` runs the harness and bare `up` skips it; flattening the root
(`compose config` for bake) needs `--profile "*"` or the aliases drop out. Why
`scale: 0` rather than profiles is measured in
[CONTRIBUTING.md](CONTRIBUTING.md#the-scale-gate).

Each `compose.up` target (a load-by-name point: launch, integrate) also gets
`compose.<n>.closure.yaml`: a flat include of the
manifest's `upClosure` (own fragment, same-project deps' closures, cross deps'
closures from their manifests — closed at generate time, never nested) plus the
project's `compose.includes`, defining one service, the reserved `bayt` alias at
`scale: 1`. It loads with no user root and no federation files, on the host or
at `/monorepo` inside a layer. A project with overlays widens every closure to
the union of its targets' closures, since hand-alias names in overlays cannot be
resolved to targets.

`.bayt/depot.hcl` names the images a CI build phase must push: a bake `group
"depot-build"` of `integrate` plus its transitive `compose.depends_on`, in its
own file because `bake.hcl` binds `tags = [IMAGE]` onto every matrix member and
HCL cannot say "leave unset". The build phase resolves the live Compose graph
with CI's environment, then pipes `buildx bake --print` JSON into Depot. The
same evaluated targets supply image repositories and Dockerfile-stage manifests
to `bayt depot-plan`; neither the plan nor flattened Compose is committed.

**Image tags and refs.** An explicit `image:` on every emitted service prevents
compose from inventing `<project>-<service>` and forcing a rebuild on `up`/`run`
without `--build`. Under local builds (default), the image is
`bayt-<svc>:${BAYT_IMAGE_TAG:-${COMPOSE_PROJECT_NAME}}`, following the caller's
compose project name (`-p`, `COMPOSE_PROJECT_NAME`, `name:` or directory default)
so distinct checkouts never collide or restart each other's containers; `build.tags`
lists that image first, followed by `bayt-<svc>:latest` (bake reads only
`build.tags`, so the image leads it, while `:latest` still names the most recent
build across the host). Under `images: pull`, the image is
`<registry>/bayt-<svc>:${BAYT_IMAGE_TAG:-latest}` and `build.tags` lists only
that registry ref. A target's explicit `compose.image` overrides both.

## The runtime process

`entrypoint` is the process a target runs, whether it serves until stopped or
runs to completion: a `#cmd` (so `do`, `shell` and the `dockerfile` axis) plus
`env`, `after` and `host`, without the `windows`/`linux`/`darwin` variants a
container would ignore and process-compose cannot select. `expose` names the ports it listens on, each
`{port, env}`. Like `healthcheck`, both are the base across projections; a
more-specific projection (`dockerfile`, `compose`, `"process-compose"`) overrides
the base per field or key where set. `host: false` keeps a process only
its image can run out of `.bayt/process-compose.yaml` and every host rule below.

| | container | host |
|---|---|---|
| process | Dockerfile `ENTRYPOINT`, exec form | a process in `.bayt/process-compose.yaml` |
| `env` | compose `environment` | process `environment`, `#portRef` lowered to loopback |
| `after` | compose `depends_on`, `service_*` | process `depends_on`, `process_*` |
| `expose` | `EXPOSE`; `env` set to the canonical port | `env` set to the port's variable |

**The process.** An image whose own entrypoint does work, as postgres's initdb
and user switch, has that wrapper lifted into `do` (`docker-entrypoint.sh
postgres`), so both sides run it; an image whose upstream `ENTRYPOINT`/`CMD` runs
the container sets `entrypoint.dockerfile: null` (or sets `dockerfile.entrypoint`
/ `dockerfile.cmd` / `compose.command` / `compose.entrypoint`, which take
precedence over the base `entrypoint`). A container's process
starts from what its image baked in; an image whose process needs a wrapper
says so in `dockerfile.do`. On the host the target's `activate` wraps the
entrypoint and its probes, whole command and shell included, and
`process-compose.activate` replaces it where the process's toolchain differs from
the one the target's build cmds run under; both resolve their tools from the
project's own config and lock, as `mise x --` does.

**Containers.** The compose side lowers only into a target with a `compose`
block, which is what runs a container; `compose.environment` and
`compose.depends_on` override the base `entrypoint.env` and `entrypoint.after`
per key, and `"process-compose".env` overrides `entrypoint.env` per key on the
host. A container's `after` names only peers that have one, and that its `deps`
name, since a compose file includes only what its target depends on.

**Ports.** A port reaches its process only through `env`, read directly or by
the entrypoint's shell (`-p "$PORT"`), which expands at run time on both sides.
On the host it is `${<TARGET>_<NAME>_PORT:-<n>}`, where `<n>` is the port's
`host`, or else a hash into 10000–32767, below the Linux and macOS ephemeral
ranges, of the repo's CUE module path, the project's name and `discriminator`,
the target and the port: two projects differ, in one repo or two, and two
checkouts of one collide loudly on the bind; a `discriminator` separates two
projects whose ports collide. Two host processes' ports on one variable or one
default fail generation; containers each have their own network. A port without
`env` keeps its number on the host, where no caller can move it either.

**Published ports.** A container's port with `publish` binds the host at
`${<VAR>:-<n>}:<port>`, `<n>` as above. Its variable is sourced as a secret's
is: `publish: true` takes the derived `<TARGET>_<NAME>_PORT`, the one a host
process's port moves by; `publish: {environment: V}` takes one the declaring
project names. `address` binds it on that host address alone, as `127.0.0.1` keeps
a service to whoever sits at the host. Only the project's root compose publishes it, merging
`.bayt/compose.bayt.ports.yaml` over the federation root: what a person brings
up binds it, while a closure (integrate's), which includes fragments, keeps it
private, as is every port without `publish`. A bare `${<VAR>}` in the project's
compose environment takes the same default, so a value built on the port, an
origin, follows it. Generation fails, naming the ports, when two published
ports share a variable or a default, when one shares a variable or a default
with another target's host process, or when the target publishing it has no
compose service. A target that is both a host process and a container may
publish the port its process moves by: launch starts it one way or the other.

**Addresses.** `entrypoint.env` values are `#envValue` (`string | #portRef |
[...(string | #portRef)]`). A `#portRef` (`{peer?, port, part, host?, prefix,
suffix}`) names a port in the project's `expose` maps (a peer's when `peer` is
set, else the target's own) and is composed into `<peer>:<port>` in compose and
`127.0.0.1:${<VAR>:-<default>}` in `process-compose` (`part: "host"` or `"port"`
selects the host or port alone; `host` overrides the hostname on both sides).
Plain string values pass through untouched. Generation fails when a `#portRef`
names an unknown target, a port the target does not expose, or (on the host) a
peer that does not run on the host.

**Expansion and probes.** process-compose expands `${…}` at load, from the
launching environment, and reads `$$` as `$`; it renders a probe's command as a
Go template too. Environment values and probes use that, as compose does; the
entrypoint has every `$` doubled, so its own shell expands it at run time, as in
a container. A host process using a `healthcheck` template gets the container's
check as its readiness probe, on the host's spelling of each own port (for HTTP,
`healthcheck: {port, path, host?, scheme?}`). A target
with no image takes the check alone, `healthcheck: bayt.healthcheck.#<kind> &
{…}`, since the template also writes the Dockerfile and compose checks.
microcheck's run through `bayt microcheck`, from checksum-pinned stubs that a
`bayt:<checker>` one-shot installs before the process probing with them starts,
and need a Linux or macOS host, microcheck publishing no Windows build. process-compose
terminates a process that misses `failure_threshold` and skips what waits on it,
so the threshold covers `start_period` as well as the retries; a duration compose
would refuse fails generation. It waits forever for health a process has no probe
to report, so `after: X: "healthy"` fails generation when X has none. A
`dockerfile.healthcheck`, `compose.healthcheck`, or `process-compose.readiness_probe`
overrides the template's check per field.

**Running.** process-compose runs the file from the project directory, which
`working_dir` and the in-tree paths resolve against: `process-compose -f
.bayt/process-compose.yaml up <n>` keeps the stack running, and `run <n>` exits
with the process's code and stops what it started, as compose's `up` and `run`
do. Its HTTP server defaults to TCP 8080, so a caller passes `--no-server` or
`--use-uds`. A host process whose target has a `taskfile` block waits on a
`<n>:build` one-shot, `task -t .bayt/Taskfile.yml bayt:<n>`, so a stack builds
what it starts, as `compose up --build` does, and `default` stays the build
every dependent reaches. A caller moves the stack by setting its port variables
before load; process-compose's `env_cmds` reach only the processes, never the
`${…}` the file expands. Every process sets `exit_on_skipped`, or a stack that
cannot start would pass its check, and the stack stops in reverse dependency
order. The `process-compose` block passes
`availability` (restart policies), the probes, `shutdown` and `working_dir`
through. Processes with readiness or liveness probes default to a ten-second
shutdown deadline, overridable through `shutdown.timeout_seconds`: after a
failed probe, a service ignoring SIGTERM must terminate before its restart
policy can recover it. A one-shot that exits 0 is a success, and what needs it finished waits
on `"completed"`.

## Transitive walking

The manifest carries `chainedDeps` (`{name, project, dir, outs}` per direct
dep, same or cross project), `transitiveCrossDeps`, `crossProjectDirs` and
`upClosure`. Three pipelines feed them:

1. **Same-project chain.** `deps: [":b"]` or `from: ref: ":b"` inherits `:b`'s
   same-project transitive deps, and the emitter COPYs each entry's `outs`
   unless the FROM-chained upstream already provides it.
2. **Cross-project federation.** A dep `proj:b` brings `proj:b`'s own
   `transitiveCrossDeps` from its manifest, so the consumer names its immediate
   dep only; compose includes and `additional_contexts` follow.
3. **`:srcs` federation.** A `:srcs` view mirrors its parent's chain with each
   ref flipped to `:srcs`, so a consumer of `:integrate:srcs` pulls every
   upstream's `:setup:srcs` (toolchain files) without listing them.

`fingerprint.nu` reads the same `chainedDeps`: a target's key is its own inputs
plus each dep's hash, trusting a dep's stamp when go-task has just refreshed it
and walking the dep's manifest when it has not
([the cache check](CONTRIBUTING.md#the-cache-check)).

## The cache

Three layers each skip something different at a different scope, and none
depends on another being enabled.

| Layer | Engine | Key | Scope |
|---|---|---|---|
| **The stamp** | `bayt fingerprint` in go-task's `status:` | SHA-256 of the platform key (kernel, arch, libc), the manifest, `srcs` and the direct deps' stamps | one worktree |
| **The cache** | `bayt cache run` around every command: local disk, bazel-remote or ORAS, chosen by environment | the stamp's key | one machine, or shared with CI |
| **BuildKit** | Docker's content-addressed layer store | the Dockerfile slice and the bytes it COPYs | per host, plus a registry cache |

**The stamp** is

    stamp(T) = hash(platform-key ∪ manifest(T) ∪ srcs(T) ∪ {stamp(d) for d in directDeps(T)})

go-task runs a task's deps before it evaluates its `status:`, so each dep's
stamp is fresh when read, and invalidation is transitive at O(direct deps) per
target. The task's `defer:` writes the stamp atomically after a success. A
missing literal file is skipped with a warning, srcs that match no file fail the
check, and a missing out forces a rerun, which the cache can answer with a
fetch. Files hash with nushell's `hash sha256`, memoized by path, size and
mtime in `.task/bayt/index`; git, when bayt's root is a work tree's top level,
only lists the files faster. Symbolic links hash their target path and, for a
file, its contents. Directory link contents belong to a separately declared
source dependency. The stamp needs only nushell, so it runs in containers, on
Windows and in air-gapped CI.

**Local source dependencies.** A checkout that substitutes local code for
a pinned tool declares the dependency in the consuming project's
`bayt.local.json`. Keep the file out of installed distributions. For example,
a project two levels below the workspace root can use its compiler's public
`:srcs` view.

```json
{"srcs":[{"dir":"../..","target":"compiler","inputs":["tool.local.toml","**/*.cue"]}]}
```

Resolve `dir` relative to the consumer. If any project-relative input matches
after exclusions, Bayt walks the producer's generated source view and its
dependencies, respecting the view's exclusions. Missing or private views
fail fingerprinting. The view contributes a content hash without scheduling
the producer. A directory named in the view also supplies that CUE replacement's
sources. Unrelated replacements retain their own trees.

Tool configuration files contribute their bytes like other inputs. Bayt resolves
local tools only through declared views. Keep the pinned config and lock in the target
inputs for installations without a checkout.

**Environment inputs.** Use `env` to assign values and `srcs.env` to declare
which variables Bayt reads from the environment when computing the key.

```cue
targets: build: {
    env: MODE: "release"
    srcs: env: ["TOOLCHAIN"]
    cmd: compile: {do: "cargo build --release", srcs: env: ["RUSTFLAGS"]}
}
```

Changing a fixed assignment such as `MODE` changes the generated manifest,
which Bayt hashes for every command. Go Task treats that assignment as a
default. Include `MODE` in `srcs.env` if caller overrides should also
invalidate the cache. If a consumer assigns a variable that a dependency
reads, Bayt waits for the dependency's stamp before deciding whether to
reuse the consumer's result. If the dependency has no usable stamp (for
example, it sets `taskfile.incremental: false`), Bayt runs the consumer
without reusing or publishing a result under the masked input.

Bayt reads the environment at fingerprint time. If a command activates
tools with `mise x` and changes the environment after that point, declare
the configuration files that control activation as source inputs.

Every command inherits the target's input names. A command's own names
affect its stamp and the aggregate target key. Changing `RUSTFLAGS` here
leaves sibling command stamps valid. An unset variable differs from an
empty string. The manifest stores only the names of ambient inputs.
Bayt hashes name/value
pairs when checking stamps, walking dependencies and looking up cached results.

Bayt also includes these inputs in image plans and run stamps. Declare
host-only settings on the host target to avoid invalidating an image plan.
`srcs.env` does not pass values into a container or change BuildKit's layer
inputs. Wire build arguments separately. Keep secrets out of `srcs.env`
and use secret mounts. Published keys can reveal guessable values.

An interactive caller can set `BAYT_INVOCATION` to JSON containing `manifest`
(the absolute manifest path) and `value` (its arguments and execution options).
That value contributes to both stamp and cache keys for the selected target;
dependencies, synthetic source views and image fingerprints ignore it. Sayt
sets this for the requested verb so changing arguments or platform runs the
new invocation without invalidating its prerequisites. With
`BAYT_CACHE_ENABLED=false`, the selected invocation ignores and removes
its stamp and writes no replacement. A `generate` with no
arguments and no configured flags is the run its dependents make, its platform
hidden in both, and sayt sends it as `{}` so both share one stamp and cache
key.

### Sayt stack

The [[stacks/sayt/gate.cue|Sayt stack]] connects verbs to Taskfile targets.
Projects that compose individual verbs can include `sayt.tools` to resolve
the Sayt entry point from a source checkout. The language stacks include it.
`taskTools` maps command names to Nu scripts beside the runtime directory.
Installed commands keep their ordinary names.

To generate from a project's rules, import
`mise:github:bonisoft3/bayt//stacks/sayt/auto-bayt.nu` as the command’s
`use` and invoke `auto-bayt`. Monorepo projects can use `project:` paths.
The stack's [[stacks/sayt/rules.nu|rule runner]] handles stamps and
cache entries for checks without their own targets. A rule with
`unit.target` delegates verdicts to that target. Its environment inputs
still participate in the enclosing gate. The stack removes only explicitly
private paths from the common input set. A suite’s full source list may
contain shared helpers and cannot establish ownership.

Use `runner.srcs` relative to `runner.root` for the default inputs of a
direct runner. A rule can declare its own complete `unit.srcs` instead.
Inside a target, that rule can only select files the gate already tracks.
Alternatively, `unit.exclude` removes globs from shared inputs. Explicit
private files still participate. Combining both filters is an error.

By default a rule inherits all prerequisite hashes. Set `unit.deps: false`
only when every consumed product is already in the rule’s file snapshot.
The gate still orders and fingerprints prerequisites. The rule retains
platform, tool bindings, invocation and environment inputs. This lets a
compiler run without invalidating tests of unchanged output.

When upgrading an existing project, register generation explicitly before
switching Sayt. Installed projects must pin compatible Sayt and Bayt versions
together before consuming gates generated with this stack.

### Reusable tests

Use `bayt.cache.test` when a successful test and its declared reports
satisfy a future invocation on identical inputs. Declare every source,
environment control and tool version the test reads.

```cue
targets: "test-parser": bayt.cache.test & {
    taskfile: {}
    srcs: globs: ["src/**", "tests/parser/**", "mise.lock"]
    cmd: builtin: do: "deno test --no-config tests/parser"
}
```

This capability sets `cache.full`, excludes similarity matching and
requires empty `state.globs`. Declare required reports such as JUnit XML
in `outs.globs`. Keep a test that must always refresh a service or
produce fresh observations outside this capability.

The local backend stores successful tests under `tests/<fingerprint>/`
in the Bayt cache root. A test without outputs needs one `passed` file
containing its fingerprint. A test with reports uses the ordinary
verified file format in the same namespace. CI can archive just
`tests/`. Task stamps remain local freshness checks in each checkout.
A forced run with `BAYT_CACHE_ENABLED=false` evicts the matching local
test result before execution and publishes nothing.

### Command execution and restoration

**`bayt cache run [--full] [--similar] -- <cmd>`** computes the same key and
restores an exact hit's outs. With `--full` (`bayt.cache.full`) it skips the
command on that hit, which suits a command whose own no-op is expensive, such
as gradle's daemon start; otherwise it runs the command over the warm outs, and
it stores the outs after a miss that succeeds. `--similar` restores the closest
entry as warm state on a miss. The local backend scores its stored entries;
bazel-remote scores the available opt-in entry on the current branch and
the shared entry for this command, output declaration, and platform; ORAS
answers no similarity lookup. In a multi-cmd target, non-final cmds restore
upstream `state.cache: true` deps and run without reading or storing cache
entries; the final cmd reads and stores the target-wide payload under the
full target input closure (union of each cmd's independently filtered inputs),
and the target wrapper invokes `bayt cache publish` before stamping so
incremental reruns that skip an unchanged final cmd still publish under the new
target key. Toolchain changes reach the key through the setup target's
outputs and any declared local source dependencies. A failed GET warns and counts
as a miss; an unresolvable manifest warns and bypasses the cache, running the
command raw and storing nothing; a restore that fails partway
clears the target's declared outs first; a failed PUT, a missing `oras` CLI
under ORAS, or a failed GC dies. The backends, their environment and
bazel-remote's storage layout are [`cache.nu`](runtime/cache.nu)'s.

**`bayt cache check`** is a single-command `cache.full` target's task-level
`if:`, spelled `bayt cache check …[ --outs-only]; [ $? -ne 10 ]`, which go-task evaluates
before the deps. By default it never exits 10: it first drops the stamps of
every dep whose `state` is missing, while that is still visible, then on an
exact hit restores the outs, so go-task runs the deps, which rebuild their
state over outs already in place. It never writes the stamp: any dep that
runs may rewrite an out it shares a path with, so the target's own `cache run
--full` restores the outs again after the deps, skips the command and stamps
it. A target stamp from an earlier run would skip that second restore, so the
check also drops it whenever a dep is going to run, as decided by that dep's
own `status:` check (per cmd for a multi-cmd dep; always when not
incremental). `--outs-only` is the leaf optimization, emitted for a
`cache.full` target that no other target depends on and that is not `public`:
it exits 10 when the target is satisfied without running anything (the stamp
holds the key and every declared out and `state` path is present, or an exact
hit restored the outs and the check wrote the stamp), which skips the whole
subgraph. Anything else exits 0, and go-task runs the deps, `status:` and the
command.
The check walks the key from manifests, trusting only the stamp of a dep with
no manifest on disk. `task --force` bypasses `status:`, not `if:`; to force a
run, delete the stamp and outs, or set `BAYT_CACHE_ENABLED=false` with no
stamp.

**Local cache collection.** After a successful scan, `bayt generate` skips
collection for `BAYT_CACHE_GC_INTERVAL` seconds (default 3600). Concurrent
generators can both scan a cold cache. The size budget applies at the next
scan, even if it changes during the interval. Set the interval to zero to
scan on every generation, or run `bayt cache gc` to collect immediately.
Use `BAYT_CACHE_NO_GC=true` to disable both on a read-only cache.

**`state.cache` and `cache.remote`.** `#target.state` carries `globs`,
`exclude`, and `cache` (default `false`). When `state.cache` is `true` (e.g. a
mounted tool cache overlay), `cache.nu` includes `state.globs` (minus
`state.exclude`) in CAS payloads alongside `outs`, while `:outs` views and OCI
layers still omit `state`, and `fingerprint.nu` / `prepare-deps` do not treat
absent mounted state as stale. Downstream `FROM`-chained targets (such as
`integrate`) materialize missing `state.cache: true` upstream `chainedDeps` via
`.task/bayt/<dep>.hash` on `bayt cache run` (when remote mode allows) or
explicitly via `bayt cache restore-deps --manifest <m>`. `#target.cache.remote`
(`"readwrite"` default, `"deps-only"`, or `"none"`) controls remote backend
access per target and can be overridden at runtime with `BAYT_CACHE_REMOTE`
(`sayt.integrate` defaults to `"none"`).

**Bulk cache transfer.**

Batching changes how Bayt moves cache entries. Each fingerprint retains
its ordinary Bazel action-cache address. Each payload file retains its
content digest. A single target can consume a bulk publication, and a
batch can read results published individually.

Set `BAYT_CACHE_BATCH` to a fresh, absolute, job-private directory shared
by the participating processes. Keep it outside the source tree and the
persistent cache. This selects local execution and queues newly stored
entries. Keep the same `BAYT_CACHE_DIR` available until publication.
Bayt skips garbage collection in processes using the batch so a
generation step cannot evict queued snapshots. Discard the batch
directory at the end of the job and run collection outside the batch.

| Declaration | Exact result | Transfer |
|---|---|---|
| `cache.full` without `outs` or `state` | Successful exit | Empty file list |
| Declared `outs`, including test reports | Output snapshot | Manifest and missing blobs |
| `state.cache: true` | Includes selected state | Same manifest and blob store |
| `cache.similar` with files | Candidate for a warm run | Candidate metadata after the exact entry |

With `BAYT_CACHE_URL` configured, `bayt cache prefetch <key>…` retrieves
action records together. In batch mode, targets declaring files read
remote results only for explicitly prefetched keys. Bayt fetches missing
bytes when the target consumes the record. Missing or malformed records
leave the work to the local runner. File-free `cache.full` targets probe
automatically. Only these targets and independent file-free checks can
skip on an empty file list. A target with declared files still needs
its payload.

After successful execution, `bayt cache publish --bulk` uploads missing
blobs once across targets, publishes individual action records, then
publishes similarity metadata. `--results-only` restricts publication to
file-free successes. Restored results and historical cache contents do
not enter the queue. A forced run drops its queued result before running,
even if the command fails. With `BAYT_CACHE_ENABLED=false`, a file-free
`cache.full` target also bypasses its task stamp.

A target's `cache.remote` governs its own entry. The Sayt stack and
Pronto integration planner separately fingerprint individual checks
and group their lookups. The default `none` for `sayt.integrate` keeps
the enclosing target local. Independent checks can still reuse exact
results in a batch. Set `BAYT_CACHE_REMOTE=none` to disable exchange
for the target and its checks together.

Give consumers read access and supply a write credential only to
trusted publishers. Publish after all producers finish. Retrying a
publication uses the same immutable snapshot. Backends can retain an
older similarity pointer after a write. A warm match always runs the
command and can only provide starting files.

**BuildKit and the tool's own cache.** `COPY --link` keeps one target's srcs
from invalidating another's layers, cache mounts keep tool caches (`~/.gradle`,
the pnpm store, `~/.cache/go-build`) across builds, and a registry cache shares
layers across machines. A tool's own cache composes with all three: the gradle
stack points gradle's build cache at `$BAYT_CACHE_DIR/gradle` through
`.bayt/init.gradle.kts`, so gradle's per-task hits cover a change to some
inputs and a `cache.full` hit covers a change to none.

### Rejected

- **Hashing a dep's srcs instead of its stamp** — every check would walk the
  closure, in CUE or nushell; the stamp go-task has just refreshed carries it.
  Only the check, which runs before the deps, pays the walk.
- **Folding tool versions into the key** — `.mise.toml` and `mise.lock` already
  reach every key through the setup target's outs.
- **bayt's cache in place of a tool's own** — a per-target key misses whenever
  any input changed, where gradle's per-task cache still hits on the rest.

## Additional file emission

`#project.files` maps filenames to values emitted under `.bayt/` without changing
the names. `#target.files` inserts the target name before the final extension.
Supported extensions are `yaml`, `yml`, `json`, `toml`, `cue` and `txt`. Text
requires a string; other formats serialize the declared data. Generated JSON
contains exactly that data, and generated CUE contains data without a package.

The writer validates filenames, duplicate destinations and built-in output
collisions before clearing the previous output tree. Only `.bayt/.env` survives
the normal sweep; removed custom files do not. Target-level declarations ride
in their target manifest. Consumers of project-level files declare the emitted
paths as inputs.

## HMR projections

A target's `hmr` classifies project-relative paths into `code`, `configs`,
`assets`, `tools`, and `docs`. Compose syncs code and configs, syncs and
restarts for assets, rebuilds for tools, and ignores docs. The `native` flag
is stack metadata; it does not start a watcher.

`hmr.reactions` can override code, configs, or assets with `native`, `none`,
`restart`, or `{command: ["program", "arg"]}`. Compose syncs for `native`
and `none`, syncs and restarts for `restart`, and syncs then executes the
command for the command reaction. An absent reaction retains the defaults
above. Sync rules request initial synchronization. A command must exist in the
container when Compose executes it.

`#hmrCompose` projects the metadata to Compose watch entries using a supplied
`workdir` and an optional source prefix (default `../`). Host watch projection
is deferred; Process Compose output does not acquire file watchers or reload
helpers. See [[../pronto/docs/pronto-hmr|Pronto HMR]] for the lifecycle choices.

### HTTP 200 probes

`healthcheck.http200` describes a GET whose final response status is exactly 200.
It does not consume the response body. Set `port`, with optional `scheme` (`http`
or `https`), `host` (default `127.0.0.1`) and `path` (default `/`). The URL is
constructed from these fields. Existing `healthcheck.http` retains its 2xx contract.

Both backends follow at most nine HTTP/HTTPS redirects. `timeout` covers the
request including redirects and waiting for response headers; it must be a positive
whole number of seconds (default `5s`). A 204, redirect loop, timeout or TLS error
fails the probe. TLS verifies the server against the runtime's trusted roots:
process-compose uses the host trust store; containers use the pinned CA bundle,
with `SSL_CERT_FILE` available for a replacement bundle. These stores need not
contain the same certificates.

`headers` is a map with case-insensitively unique names and no CR/LF in values.
Host/framing headers and credential/cookie headers are rejected because the
backends differ in their treatment and forwarding across redirects. For checks
requiring those semantics, use the existing HTTP template or an explicit probe.

Process-compose emits native `http_get` with status 200, avoiding per-probe tool
processes and microcheck setup. Timing-only readiness overrides preserve the native
probe; an explicit `exec` or `http_get` replaces the other kind. Exec readiness
and liveness probes still retain their checker prerequisites.

Containers copy static curl and its CA bundle from the pinned Lazybox image and
BusyBox from its pinned image. The shell compares curl's final status with 200;
this works in scratch images but adds several megabytes and a shell, substantially
more than microcheck. Existing microcheck cannot enforce exactly 200. The native
host backend supports process-compose's macOS, Linux and Windows platforms;
container artifacts support the architectures published by those pinned images.
