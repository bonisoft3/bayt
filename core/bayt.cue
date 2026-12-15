// Package bayt is the CUE DSL for cross-format build targets.
// What a target may contain is ../SPEC.md; why it has that shape is ../docs/index.md.
//
// A #target describes a build unit: portable action (srcs/outs/deps/cmd)
// plus optional output-file-named blocks (dockerfile, compose, taskfile,
// skaffold, vscode, bake). Presence of a block = "emit this format".
//
// Composition uses CUE unification and the rulemap pattern from config.cue
// (#MapAsList / #MapToList). No string-keyed indirection, no inherits:.
package bayt

import (
	"strings"
	"crypto/sha256"
	"encoding/hex"
)

// #MapAsList / #MapToList live in mapaslist.cue.
// _uniqStrings (and other list comprehensions) live in listutils.cue.

// =============================================================================
// #cmd — a single command rule in the rulemap on #target.cmd.
//
// Two decoration axes:
//   - OS:             cmd.windows / cmd.linux / cmd.darwin  (picked at runtime)
//   - output-format:  cmd.dockerfile / cmd.vscode (picked at emission
//                     time by the corresponding generator)
//
// Far-away unification: a dockerfile block can decorate a cmd by setting
//   cmd: "builtin": dockerfile: mounts: [...]
// without the cmd itself knowing about the dockerfile block.
// =============================================================================

// Shells we know about. Closed disjunction (no open `string` arm) so a
// typo in a stack or project bayt.cue fails CUE evaluation rather than
// silently flowing through. Add a shell here when a real consumer
// needs it; we'd rather grow the list explicitly than open the schema.
// Covers: bare exec (no shell wrap, whitespace-tokenized argv), POSIX
// family (sh/bash/dash/ash), modern *nix shells (zsh/fish), the
// Windows pair (powershell legacy 5.x + pwsh 7+), cmd, and nushell
// (bayt's own runtime shell, mise-installed cross-platform).
//
// "exec" is the right choice for cmds that are a single program
// invocation with args (most build commands fit). For cmds with shell
// features — pipes, redirects, glob expansion, env-var interpolation,
// `&&` chains — pick a concrete shell.
#shell: *"exec" | "nu" | "sh" | "bash" | "dash" | "ash" | "zsh" | "fish" | "powershell" | "pwsh" | "cmd"

#_cmdSrcs: {
	globs:          *[] | [...string]
	defaultGlobs:   *null | #MapAsList
	exclude:        *[] | [...string]
	defaultExclude: *null | #MapAsList
}

#_cmdOS: {
	do?:    string
	shell?: #shell
}

// Structured wrap. When set, the RUN line gets `--mount=type=
// secret,…` flags for each entry in `secrets`, and the cmd body
// is wrapped in a /bin/sh -c '<setup>; trap <teardown> EXIT;
// <cmd>' shell. Setup lines come from (in order):
//   - each `secrets[].var.contents`/`.path` sugar (auto-emits
//     `export <name>=…`)
//   - `defaultSteps` (framework-supplied, keyed, ordered by
//     priority — composable / overridable by key)
//   - `steps` (project-leaf-additive plain list)
// Teardown is a single combined trap firing the steps' `post`
// lines in LIFO order, each protected with `${var:-}` guards in
// the user's source.
#_cmdInject: {
	// Kept separate from cmd mounts so stacks can compose their own cache lists.
	tmpfs?: [...=~"^/[-a-zA-Z0-9_./]+$"]
	secrets: [...{
		// Foreign-keyed to a compose `build.secrets[].id` on the
		// same target. The stack defines both halves; CUE does
		// not statically enforce (naming convention).
		id: string

		// Optional sugar — when set, emit a setup line at the
		// head of the wrap body. `contents` and `path` compose:
		// set both to extract the secret into an env var AND
		// place the secret content at a file path.
		var?: {
			// export <contents>="$(cat /run/secrets/<id>)" —
			// extract secret content into the named env var.
			contents?: string
			// Absolute path inside the sandbox where the secret
			// content should be written. Skipped silently when
			// the mounted secret is empty (compose env-source
			// unset). Mounting mode is preserved via `cp`.
			path?: =~"^/[-a-zA-Z0-9_./]+$"
		}

		// BuildKit --mount target= (literal absolute path). When
		// unset the secret appears at /run/secrets/<id>.
		target?: string
		// File mode for the mounted secret (e.g. "0600").
		mode?: string
	}]

	defaultSteps: *null | #MapAsList
	steps:        *[] | [...{pre: string, post?: string}]
}

#_cmdDockerfile: {
	inject?:  #_cmdInject
	mounts?:  [...#dockerfile.#mount]
	secrets?: [...string]
	network?: *"default" | "none" | "host"

	// RUN-only command form: the Dockerfile RUN renders this instead
	// of the base `do`. A cmd with ONLY `dockerfile.do` (no base `do`)
	// emits a RUN but no go-task — so it never runs on the host or
	// re-runs in a downstream task chain. Only meaningful on a
	// non-incremental target (an incremental one's container runs
	// `task bayt:<n>`, so its cmds must be tasks).
	do?:    string
	shell?: #shell
}

_cmd: {
	name:     string
	priority: *0 | int
	shell:    #shell
	// Optional so a cmd can be RUN-only via `dockerfile.do` (below).
	// #target.cmds enforces that one of the two is present.
	do?:  string
	stop: *false | bool

	// Per-cmd srcs — additive to the enclosing target's srcs. Same
	// {globs, defaultGlobs, exclude, defaultExclude} shape as
	// #target.srcs but defaults to empty, so the simple case (one
	// fileset per target) doesn't surface this layer.
	//
	// Effective cmd srcs (what fingerprint.nu hashes) = target.srcs ∪
	// cmd.srcs. Use when one target has multiple cmds with diverging
	// inputs — e.g. pnpm setup runs `mise install` (.mise.toml,
	// mise.lock) and then `pnpm install` (package.json,
	// pnpm-lock.yaml); per-cmd srcs let editing package.json
	// invalidate just the pnpm cmd's stamp instead of the whole
	// target's.
	srcs: #_cmdSrcs

	// OS axis — each variant fully overrides do/shell. Same closed
	// `#shell` set as the top-level field; uniform treatment across
	// every OS variant.
	windows?: #_cmdOS
	linux?:   #_cmdOS
	darwin?:  #_cmdOS

	// Output-format axis — decorations applied only when emitting that format.
	// Set `dockerfile: null` to opt a host task cmd out of Dockerfile RUN emission.
	dockerfile?: null | #_cmdDockerfile

	// Inject mode wraps cmd.do as the last shell line of a `RUN
	// <<HEREDOC` body — Dockerfile's heredoc-RUN form is interpreted
	// by /bin/sh. cmd.do becomes an honest shell line only when
	// `shell: "sh"`; any other value silently misrepresents what
	// runs. Enforce at the schema level so authors can't declare
	// `shell: "exec"` (or "nu", "bash", etc.) alongside an inject
	// block without a clear CUE error.
	if dockerfile != _|_ if dockerfile != null if dockerfile.inject != _|_ {
		shell: "sh"
	}
}

#cmd: {
	_cmd
}

// noop — a #cmd that does no real work but emits a real RUN/cmd line
// in every format. Use when a target needs a step in the chain (e.g.
// to anchor a stamp, hold a place in the dep graph, or carry an
// epilogue COPY) but has no actual command to run. Bare `true`, exec'd
// externally so it resolves on PATH — portable across /usr/bin/true
// (macOS) and /bin/true (the images), which a hardcoded path can't
// span; keep it a bare name. Windows: `where /q where` (where.exe is
// always at C:\Windows\System32\where.exe; /q suppresses output;
// looking for `where` itself reflexively signals "this is a noop").
//
// Distinct from `cmd: <name>: null`, which drops the cmd from the
// rulemap entirely — emitter writes nothing. Use null when there's
// genuinely nothing to do; use noop when the chain needs a marker.
noop: #cmd & {
	do:    "true"
	shell: "exec"
	windows: {
		do:    "where /q where"
		shell: "exec"
	}
}

// =============================================================================
// Output-file-named blocks — presence means "emit this format".
// Kept narrow; each carries only what cannot be derived from the portable
// action. Deps/srcs/outs live on #target, not here.
// =============================================================================

// Resolve a Bazel-style ref to its qualified compose-service name plus
// a view discriminator. Six ref shapes:
//
//   `:target`               same-project workdir COPY from the build stage
//   `proj:target`           cross-project workdir COPY from the build stage
//   `:target:srcs`          same-project, scratch image holding srcs only
//   `:target:outs`          same-project, scratch image holding outs only
//   `:target:bayt`          same-project, scratch image holding scaffolding
//   `proj:target:<view>`    cross-project, same view discrimination
//
// One `_suffix` case per synthetic view (D21).
//
// Returns `name`, the qualified compose service. `_kind` (workdir/srcs/
// outs/bayt) is an internal discriminator used only to compute `name`.
#qualifyRef: {
	ref:  string
	proj: string
	let _parts = strings.Split(ref, ":")
	let _proj = [
		if _parts[0] == "" {proj},
		if _parts[0] != "" {_parts[0]},
	][0]
	let _target = _parts[1]

	// Third segment when present; `""` otherwise. The `if cond { body }`
	// branch isn't evaluated when cond is false, so `_parts[2]` stays
	// safe even when the ref has only two segments.
	let _suffix = [
		if len(_parts) >= 3 {_parts[2]},
		"",
	][0]
	_kind: [
		if _suffix == "srcs" {"srcs"},
		if _suffix == "outs" {"outs"},
		if _suffix == "bayt" {"bayt"},
		"workdir",
	][0]
	name: [
		if _kind == "srcs" {"\(_proj)-\(_target)_srcs"},
		if _kind == "outs" {"\(_proj)-\(_target)_outs"},
		if _kind == "bayt" {"\(_proj)-\(_target)_bayt"},
		"\(_proj)-\(_target)",
	][0]
}

// #userIdentity defines a structured user/group identity for container
// execution and file ownership.
//
// It couples symbolic names (for /etc/passwd and USER directives) with the
// numeric UID/GID required for BuildKit --link cache-independent COPY --chown.
#userIdentity: {
	name:   string & !=""
	uid:    int & >=0
	gid:    int & >=0
	group?: string
	chown:  "\(uid):\(gid)"
	user:   "\(uid):\(gid)"
}

// #nonroot represents the canonical unprivileged nonroot identity commonly
// used in distroless and wolfi minimal containers (UID/GID 65532:65532).
#nonroot: #userIdentity & {
	name:  "nonroot"
	group: "nonroot"
	uid:   65532
	gid:   65532
}

// #vscodeUser represents the canonical non-root user (UID/GID 1000:1000)
// used in VS Code Dev Containers, Codespaces, and single-user container setups.
#vscodeUser: #userIdentity & {
	name:  "vscode"
	group: "vscode"
	uid:   1000
	gid:   1000
}

// #users exposes universal container user identities.
#users: {
	root: {
		name:  "root"
		group: "root"
		uid:   0
		gid:   0
		chown: "0:0"
		user:  "0:0"
	}
	nobody: {
		name:  "nobody"
		group: "nobody"
		uid:   65534
		gid:   65534
		chown: "65534:65534"
		user:  "65534:65534"
	}
	vscode:  #vscodeUser
	nonroot: #nonroot
}

#dockerfile: {
	// _project — injected by #target so the `from: ref: ":<target>"`
	// shorthand can resolve same-project refs without the user passing
	// the project name explicitly.
	_project: string

	// #add — one `add` entry.
	//   local:  {src, dest}         — build-context path; tar archives
	//                                 auto-extract (unpack: false keeps
	//                                 the archive). List the src in
	//                                 target srcs too: the fingerprint
	//                                 hashes worktree files via srcs.
	//   remote: {url, checksum (or sha256), dest} — BuildKit downloads, verifies, and
	//                                 layer-caches by the digest; no
	//                                 curl/CA tooling in the stage.
	//                                 Extracts only with unpack: true.
	//   multi-arch: {platforms, dest} — BuildKit downloads per-arch tarballs into
	//                                 `FROM scratch` stages and selects $TARGETARCH,
	//                                 avoiding cross-build emulation.
	// Closed disjunction: mixing forms or omitting the remote checksum
	// fails unification.
	#add: close({
		src:     string
		dest:    string
		unpack?: bool
	}) | close({
		url:      string & =~"^https://"
		dest:     string
		unpack?:  bool
		checksum: string & =~"^sha256:[0-9a-f]{64}$"
	}) | close({
		url:     string & =~"^https://"
		dest:    string
		unpack?: bool
		sha256:  string & =~"^[0-9a-f]{64}$"
	}) | close({
		platforms: {
			[string]~(Arch,_): close({
				url:      string & =~"^https://"
				checksum: string & =~"^sha256:[0-9a-f]{64}$"
			}) | close({
				url:    string & =~"^https://"
				sha256: string & =~"^[0-9a-f]{64}$"
			})
		}
		src?:    string
		dest:    string
		unpack?: bool
	})

	// #mount — a BuildKit RUN mount, discriminated by `type`, consumed by the
	// dockerfile emitter (this block's `mounts` + #cmd.dockerfile.mounts). For
	// cache mounts the emitter owns `id`, keyed by `scope`: "target"
	// (default) = per-(project,target); "project" = per-project (sibling
	// targets); "global" = the bare target path (every project).
	//
	// Scope fixes the default BuildKit `sharing`, which `sharing` can override
	// for flock-safe toolchains (`GOCACHE`/`GOMODCACHE`):
	//
	//   target  → locked   per-(project,target)
	//   project → locked   a project's targets, serialized
	//   global  → shared   every project, concurrent
	//
	// `shared` requires the store to verify its own content (mise, go, pnpm
	// do). One that doesn't takes `locked` — four parallel apt installs against
	// a concurrent mount fail three times out of four, while a lock at global
	// scope would serialize every install in the monorepo.
	//
	// Secret/ssh mounts take `id` (the secret / key name).
	#mount: {
		type:     "cache" | "secret" | "bind" | "ssh" | "tmpfs"
		required: *false | bool
		if type == "cache" {
			close({
				type:     "cache"
				target:   string
				scope:    *"target" | "project" | "global"
				sharing?: "locked" | "shared" | "private"
				required: bool
			})
		}
		if type == "secret" || type == "ssh" {
			close({
				type:     "secret" | "ssh"
				target?:  string
				source?:  string
				id?:      string
				required: bool
			})
		}
		if type == "bind" {
			close({
				type:     "bind"
				target?:  string
				source?:  string
				required: bool
			})
		}
		if type == "tmpfs" {
			close({
				type:     "tmpfs"
				target?:  string
				required: bool
			})
		}
	}

	// Field order intentionally mirrors Dockerfile statement order so
	// the CUE struct reads top-to-bottom the same way the emitted
	// Dockerfile does:
	//
	//   FROM <from.name> AS <target>    ← from
	//   WORKDIR <workdir>                ← workdir
	//   <preamble lines>                 ← preamble (lazybox COPY, ENVs, etc.)
	//   COPY --from=<dep> ...            ← (emitter-driven from deps + outs)
	//   RUN ... <cmd>                    ← (emitter-driven from t.cmds)
	//   <epilogue lines>                 ← epilogue
	//   EXPOSE <port> ...                ← expose
	//
	// Build-time-only fields (mounts, secrets) sit alongside the RUN
	// machinery; `incremental` is internal and lives at the bottom.

	// FROM source as a structured additional_contexts entry. Three
	// arms of the disjunction:
	//
	//   null              — emit `FROM scratch AS <target>`. No
	//                       additional_contexts entry. (Docker's parser
	//                       treats `scratch` as a keyword that bypasses
	//                       the context resolver, so `from.name ==
	//                       "scratch"` is rejected on the canonical arm.)
	//
	//   {name, context}   — canonical form. Emits
	//                       `additional_contexts: <name>: <context>`
	//                       then `FROM <name> AS <target>`. `context`
	//                       defaults to `docker-image://<name>`, so the
	//                       common image-FROM case is one line:
	//                         from: name: lock.images.debian
	//
	//   {ref}             — Bazel-style target ref shorthand:
	//                         ":target"          → same-project target
	//                         "project:target"   → cross-project target
	//                       Resolves to {name: "<target>", context:
	//                       "service:<project>-<target>"}; the schema
	//                       fills in _project for the same-project arm.
	//
	// `bayt-runtime` is auto-injected by the emitter when
	// `dockerfile.incremental` is true. If user code picks the same
	// name with a different context, CUE's struct unification of
	// additional_contexts catches the collision — no explicit
	// reservation needed.
	//
	// The two struct arms are CLOSED so mixing them (e.g. an image
	// preset that already sets `name` unified with a user's `{ref:}`
	// override) errors with "no disjunction arm matches" rather than
	// silently picking one. Use ref-arm shorthand on bare targets;
	// FROM-chaining off another bayt target inherits the upstream
	// stage's filesystem and ENVs, so layering a preset on top is
	// neither needed nor expressible.
	from: null | (*close({
		name: string & !~"^scratch$"
	}) | close({
		// FROM is inheritance-only: the whole upstream stage filesystem
		// flows in. Every synthetic view is a scratch packaging stage
		// that you'd never want as a FROM base, so reject the suffix at
		// the schema level. `dockerfile.copy[].from.ref` accepts all
		// suffixes (curated COPYs are exactly the use case for the
		// narrow views).
		ref: string & !~":(srcs|outs|bayt)$"
		// Qualified alias: `<project>-<target>` rather than just
		// `<target>`. BuildKit silently collapses `FROM X AS Y` when
		// X==Y (the downstream stage steals the upstream's name), so
		// a same-target chain like `FROM setup AS setup` would lose
		// the chain entirely. Qualifying with project disambiguates.
		name: (#qualifyRef & {"ref": ref, proj: _project}).name
	}))

	// WORKDIR. Defaults to /monorepo/<projectDir> in the emitter.
	workdir?: string

	// Stage setup, emitted directly after FROM + WORKDIR and before every
	// source-derived instruction (`add`, `copy`, dep COPYs, src COPYs).
	//
	// INVARIANT: a `defaultPreamble` entry cannot reference the repo. No
	// `srcs`, no target `ref`, no build context — every arm below is
	// reachable only through an external pin (image digest, checksummed URL,
	// versioned package), so nothing in the repo can invalidate one. The arms
	// enforce that; it is not a convention.
	//
	// `preamble` is the raw escape hatch and carries no such guarantee: it is
	// a list of strings, and projects do put repo COPYs in it. A line there
	// re-couples the region to source churn, which is the cost of the hatch.
	// Prefer `copy` / `srcs` for anything repo-derived.
	//
	// Same two-position pattern as `srcs.globs` / `srcs.defaultGlobs`:
	//
	//   preamble        — project-leaf-additive plain list of raw lines,
	//                     appended after the framework's contribution.
	//   defaultPreamble — framework/preset's #MapAsList, keyed so
	//                     multiple stacks (image preset + bkid overlay
	//                     + project add-on) compose by key rather than
	//                     positional list-unification (which is
	//                     length-strict and rejects extension).
	//
	// Manifest emits the merged list as `defaultPreamble values + preamble`.
	preamble:        [...string]
	defaultPreamble: *null | {[string]~(Name,_): (_preambleEl & {name: Name}) | null}

	// Three arms, closed so a mistyped field errors here rather than
	// silently emitting nothing:
	//
	//   line — verbatim Dockerfile instruction. ENVs, and the escape
	//          hatch for anything the other two arms don't model.
	//   copy — COPY from a pinned image. `from` is required and takes the
	//          image-name arm only: `from: null` is an in-context COPY
	//          (reads the build context) and the ref arm reads a sibling
	//          target — both violate the invariant above.
	//   do   — RUN. `mounts` get the same emitter-owned id/sharing as a
	//          cmd's (see #mount), so a package manager's cache mount is
	//          spelled once and behaves identically in both positions.
	//          No `srcs`: a preamble RUN's inputs are its own text.
	_preambleEl: close({
		name:      string
		priority?: int
		line:      string
	}) | close({
		name:      string
		priority?: int
		copy:      _copyBase & {from: _copyImageFrom}
	}) | close({
		name:      string
		priority?: int
		do:        string
		// Defaults to "sh", not #shell's "exec": a preamble RUN is
		// almost always a package-manager line needing `&&`.
		shell:  *"sh" | #shell
		mounts: [...#mount]
	})

	// Pinned ADD stanzas, emitted after the preamble (stable blobs
	// layer before source COPYs). Two forms — see #add. The remote form
	// requires the checksum; an unpinned ADD has no place in the DSL
	// (raw preamble remains the escape hatch).
	add: [...#add]

	// Build-time mounts (BuildKit `--mount=type=cache,...`) and
	// secrets (BuildKit `--mount=type=secret,...`). Attached to RUN
	// lines per cmd rulemap.
	mounts: [...#mount]
	// Per-id secret source map, mirrors compose-spec `secrets.<id>`.
	// null → file at ${BAYT_<UPPER_ID>_FILE}; {environment: V} → bake
	// reads $V at compose-up time; {file: P} → explicit path.
	secrets: [string]~(Name,_): *null | close({
		environment: string
	}) | close({
		file: string
	})

	extra_hosts: [...string]

	// Lines emitted after the cmd RUN, before EXPOSE. A `{srcs}` entry is a
	// plain `COPY <srcs> ./` there, and also joins its files to the target's
	// `_srcs` view, which a raw line cannot: a tree assembled from `_srcs`
	// views then carries what the late copy reads. Workdir-root names only,
	// which a plain COPY keeps without --parents and the directories it would
	// stamp with the build's time.
	epilogue: [...(string | close({srcs: [...(string & =~"^[^/]+$")] & [_, ...]}))]
	// Export only these absolute paths from a scratch final stage, discarding build history.
	finalCopy?: [...(string & =~"^/")]

	// Container runtime user, emitted as USER in the Dockerfile after
	// epilogue and before ENTRYPOINT/CMD.
	// Accepts a raw string (e.g. "nobody", "10001:10001") or a #userIdentity.
	user?: string | #userIdentity

	// Structured COPY directives. Maps directly to Dockerfile COPY
	// grammar; emitted after the preamble and `add`, before the dep and
	// source COPYs.
	//
	// `from` reuses the same shape as the stage's primary `from`:
	// either an external image ref (`name`) or a bayt target ref
	// (`ref`, with `:<target>` or `<project>:<target>` syntax). When
	// `from.ref` is set, the emitter also adds a compose
	// additional_contexts entry so bake resolves the cross-target
	// reference. When `from` is unset, it's an in-context COPY from
	// the build context.
	//
	// `link` suppresses `--link`; it does not request it. The flag is only
	// correct on a same-path `--from` rebase (see _copyLine), so the
	// default means "where that holds" and `false` means "never" — which is
	// the escape for a destination that must not be overlaid, such as a
	// usrmerged base's /bin. Other BuildKit flags map directly: --chmod,
	// --chown, --parents, --exclude.
	// from.name doubles as the additional_context key and the
	// `--from=<name>` reference in the COPY. Default value emitted
	// in additional_contexts is `docker-image://<name>`; `image:`
	// overrides that so one fixed key aliases a pinned digest
	// (bayt-runtime → docker-image://bonitao/bayt-runtime:…).
	_copyImageFrom: close({
		name:   string & !~"^scratch$"
		image?: string
	})
	// Open (not closed) so `defaultCopy`'s #MapAsList can add name/priority.
	_copyBase: {
		srcs:    [...string]
		dst:     string
		chmod?:  string
		chown?:  string | #userIdentity
		link:    *true | bool
		parents: *false | bool
		exclude: [...string]
	}
	_copyEntry: _copyBase & {
		// Default the non-null branch to the image-name arm so `{from: {name: X}}`
		// resolves immediately instead of carrying an incomplete `ref: string` arm
		// into list.Concat cross-products; `{from: {ref: ...}}` still rejects the
		// closed image-name arm and selects the ref arm.
		from: *null | (*_copyImageFrom | close({
			ref:  string
			name: (#qualifyRef & {"ref": ref, proj: _project}).name
		}))
	}
	// Two-position, same as preamble: `copy` (user-side) is appended after
	// `defaultCopy` (framework-side, keyed) at manifest emit, so a mixin's
	// COPYs and a consumer's own `copy` coexist instead of conflicting.
	copy:        [..._copyEntry]
	defaultCopy: *null | {[string]~(Name,_): (_copyEntry & {name: Name, priority?: int}) | null}

	// Structured HEALTHCHECK directive. Maps directly to Dockerfile
	// HEALTHCHECK grammar. `test` follows compose-spec convention:
	//   ["NONE"]                       — disable inherited HEALTHCHECK
	//   ["CMD", arg, ...]              — exec form
	//   ["CMD-SHELL", "shell string"]  — shell form
	// Bayt also emits the same data into compose's healthcheck override
	// (with the additional `start_interval` compose-spec extension), so
	// the directive applies in both `docker run` and `docker compose up`.
	//
	// Authored either directly or via the `bayt.healthcheck.<template>`
	// fragments (http, tcp, postgres, redis, ollama) which set this
	// field plus dockerfile.copy + compose.healthcheck in one
	// declaration.
	//
	// `*null` default makes the field always-defined for guarded reads
	// in the gen pass (matches the `from` pattern).
	healthcheck: *null | close({
		test:          [...string]
		interval?:     string
		timeout?:      string
		retries?:      int
		start_period?: string
	})

	// Ports the runtime listens on. EXPOSE in the Dockerfile.
	expose: [...int]

	// ENTRYPOINT exec form (`ENTRYPOINT ["bin", "arg1", ...]`). Empty
	// list ⇒ no ENTRYPOINT instruction emitted. Required for
	// production images (Cloud Run, k8s) where the platform reads the
	// image's baked-in entrypoint. Distinct from `compose.runtime.entrypoint`,
	// which overrides the image's entrypoint per-service at run time.
	//
	// Mirrors Dockerfile's two-form support:
	//   null         → no ENTRYPOINT instruction (image inherits from
	//                  FROM / scratch). Default.
	//   [...string]  → exec form: ENTRYPOINT ["a", "b", "c"]. Preferred
	//                  for production images — runs without a shell.
	//                  Each argument is emitted as a JSON string, quotes
	//                  and backslashes escaped.
	//   string       → shell form: ENTRYPOINT cmd args... Wraps the value
	//                  in `/bin/sh -c` at runtime. Convenient for env-
	//                  var substitution but loses signal forwarding.
	entrypoint: *null | [...string] | string

	// Incremental builds: when true, the RUN line invokes
	// `task <n>:<n>` instead of the cmd rulemap directly. go-task's
	// status: hook + fingerprint.nu then provide content-addressed
	// work avoidance INSIDE the container, in addition to BuildKit's
	// layer cache. Stamps persist via a BuildKit cache mount on
	// .task/. Taskfiles are COPY'd into the image automatically.
	// Enable via the `bayt.incremental` capability (capabilities.cue).
	incremental: *false | bool

	// Dockerfile CMD instruction. Same three-form schema as `entrypoint`
	// above. Distinct from `compose.command` (service-level runtime
	// override). Docker's standard ENTRYPOINT/CMD combination applies.
	//   null         → no CMD instruction. Default.
	//   [...string]  → exec form: CMD ["a", "b", "c"].
	//   string       → shell form: wraps in `/bin/sh -c` at runtime.
	cmd: *null | [...string] | string
}

#compose: {
	// #watch — develop.watch entry. Compose-domain (sync/rebuild action
	// vocab is compose-specific), so nested here rather than top-level.
	#watch: {
		action: "sync" | "sync+restart" | "sync+exec" | "rebuild"
		path:   string
		// Required even on rebuild entries, where compose ignores it —
		// authors supply the in-image destination as documentation.
		target: string
		// Optional — compose rejects `ignore: []` on rebuild entries.
		// Either pass a non-empty list or omit.
		ignore?: [...string]
		exec?: command: string | [string, ...string]
	}

	// up / manual — bayt control flags (consumed by the emitter, never
	// emitted onto the service). Declaring either creates the compose
	// block, so the target joins the runtime graph.
	//   up — a load-by-name point: something `docker compose up`s it by
	//     name. Set on launch and integrate.
	//   manual — a harness kept off the bare-`up` stack; reached by targeting
	//     its root alias (`docker compose up <n>`).
	// See CONTRIBUTING.md. Emission in gen_compose (scale gate / closure).
	up:     *false | bool
	manual: *false | bool

	service?: string

	build?: {
		target?:     string
		dockerfile?: string
		additional_contexts: [string]~(dep,_): string
		secrets: [...string]
		args: [string]: string
	}
	// Compose-spec passthrough — fields here are emitted verbatim onto
	// the compose service. Shape mirrors the actual compose-spec service
	// schema (no synthetic `runtime:` wrapper) so authoring matches the
	// generated YAML.
	image?: string
	// Same `null | list | string` shape as docker-compose's spec —
	// list = exec form (no shell wrapping), string = shell form
	// (`/bin/sh -c …`), null explicitly clears the image's baked-in
	// value. Omit the field entirely to inherit it.
	command?:    null | [...string] | string
	entrypoint?: null | [...string] | string
	environment: [string]: string
	// On bake-reachable targets use `{path, required: false}`: depot bake stats
	// env_file paths at load, so a runtime file absent from the build context
	// fails the bake ("env file not found").
	env_file?: string | [...(string | {path: string, required?: bool})]
	ports:     [...string]
	volumes:   [...string]
	// Another service's volumes, mounted at their own paths: `<service>` or
	// `<service>:ro`.
	volumes_from?: [...string]
	// Compose-spec long form: map keyed by service name with per-dep
	// config (typically `{condition: "service_healthy"}`). Bayt
	// passes this through verbatim and auto-mirrors keys as
	// additional_contexts entries (see gen_compose.cue) so consumers
	// don't have to write the build-tree mirror by hand.
	depends_on:    {[string]: _}
	network_mode?: string
	networks?: [...string] | {
		[string]: null | {
			aliases?:      [...string]
			ipv4_address?: string
			ipv6_address?: string
			priority?:     int
		}
	}
	extra_hosts?:    [...string]
	pull_policy?:    string
	platform?:       string
	container_name?: string
	restart?:        string
	working_dir?:    string
	user?:           string | #userIdentity
	ulimits?: [string]: int | {soft: int, hard: int}
	// shm_size: a size string ("2gb") or a byte count.
	shm_size?:     string | int
	security_opt?: [...string]
	devices?:      [...string]
	cap_add?:      [...string]
	healthcheck?:  {...}
	// User scale wins over the bare-up runtime gate (gen_compose's
	// _service). scale: 0 turns a running service into a
	// template: image + config in the model, no container — an
	// overlay or alias instantiates it via extends + scale: 1.
	scale?: int
	develop?: {
		watch: [...#watch]
	}
}

// #shellQuote — a cmd `do` escaped for embedding inside a double-
// quoted shell string. The single escaping authority for every
// emitter (Taskfile, say fragments, vscode tasks).
#shellQuote: {
	in:  string
	out: strings.Replace(strings.Replace(in, "\\", "\\\\", -1), "\"", "\\\"", -1)
}

#taskfile: {
	// A target runs at most once per invocation, however many dependents
	// reach it. Not when_changed: go-task keys that on the merged task, whose
	// dep names carry the include path, so each path gets its own key.
	run: *"once" | "when_changed" | "always"

	// incremental — when true (default), the per-target Taskfile entry
	// emits go-task's `status:` hook (fingerprint.nu stamp check),
	// `BAYTW` cache.nu wrapper for the cmds, and the `defer:`
	// update-stamp on success. The full work-avoidance loop.
	//
	// Set false for ephemeral / always-fresh tasks where stamp-based
	// skip is undesirable (e.g. doctor checks, regenerators that
	// derive from external state, runtime test commands where the
	// outer cache layer already gates execution).
	//
	// Orthogonal to dockerfile.incremental: this gates the Taskfile
	// shape, which fires the same machinery whether the task is
	// invoked from a Dockerfile RUN at build-time or from a compose
	// `command:` at runtime. The `bayt.incremental` capability turns
	// BOTH flags on plus adds the shared-storage cache mount for
	// cache.nu's local backend.
	incremental: *true | bool

	preconditions: [...{sh: string, msg?: string}]

	// `sources:` / `generates:` intentionally NOT exposed here. go-task
	// uses them for its own checksum-based change detection, but bayt
	// handles change detection through fingerprint.nu reading srcs/outs
	// from the per-target manifest. Carrying both is redundant at best
	// and lets the two pictures drift at worst. The schema is a closed
	// definition, so naming `sources:` / `generates:` (or the previous
	// `extraSources:` / `extraGenerates:`) anywhere up the unification
	// chain fails CUE evaluation.
}

// #skaffold — profile-only emission shape. Per-target skaffold fragment
// emitted to .bayt/<target>.skaffold.yaml carries ONLY apiVersion +
// kind + metadata at the base level. Everything else (artifact, sync,
// manifests, test, verify, portForward) lives inside named profiles.
//
// Why profiles-only: skaffold's `requires:` is purely additive — a
// parent that includes a fragment can activate child profiles by name
// but cannot patch or override the child's base content. With image,
// platforms, push policy, etc. in base, every parent gets them
// unconditionally. With those decisions in profiles, parents pick.
//
// Activation: profiles auto-fire via skaffold's built-in `activation:`
// rules (command/kubeContext/env). stacks/sayt picks names + activation
// rules; bayt-the-schema doesn't interpret either.
#skaffold: {
	// Map keyed by skaffold profile name. Emitted as an ordered list
	// (alphabetical by key) at gen time; profile order doesn't affect
	// skaffold semantics. Null entries are filtered out so a project
	// that wants to opt out of a stack-supplied profile says
	// `skaffold: profiles: "<name>": null`.
	profiles: [string]~(Name,_): (#skaffoldProfile & {name: Name}) | null
}

#skaffoldProfile: {
	name: string
	// Auto-activation rules. Empty list = explicit-only (`-p <name>`
	// CLI or `activeProfiles:` propagation from a parent require).
	//
	// command — closed enum of skaffold's CLI verbs. Add a value here
	//   when a real consumer needs it; the typo-loud trade is the
	//   same as #shell.
	// kubeContext — Go regexp matched against the active kube-context
	//   name (e.g. "kind-dev" or "gke_.*-prod-.*"). CUE doesn't
	//   compile regexps so we just constrain the shape: non-empty.
	// env — "VAR=value" or "VAR=<regex>" per skaffold's spec; one
	//   single rule per entry. Constrained to that shape.
	activation: *[] | [...{
		command?:     "dev" | "run" | "build" | "test" | "debug" | "deploy" | "render" | "apply"
		kubeContext?: string & !=""
		env?:         =~"^[A-Za-z_][A-Za-z0-9_]*=.+$"
	}]

	// Build artifact. One per profile — multi-image needs come from
	// emitting multiple profiles or wrapping bake in a custom build.
	build: {
		artifact: #skaffoldArtifact
		local: {
			useBuildkit: *true | bool
			concurrency: *64 | int
			push:        *false | bool
		}
		// Build platforms list. Empty = let docker daemon pick its
		// native target (the right default for `skaffold dev`); pin
		// explicitly for release profiles targeting a fixed runtime.
		platforms: *[] | [..."linux/amd64" | "linux/arm64" | "linux/arm/v7" | "linux/arm/v6" | "linux/386" | "linux/ppc64le" | "linux/s390x" | "linux/riscv64"]
		// tagPolicy controls the image tag skaffold computes. When
		// unset, skaffold defaults to `gitCommit: {variant: Tags}`,
		// which uses `git describe --tags`. On a monorepo with
		// prefixed tags (`<dir>/vX`) that yields a tag
		// containing slashes that skaffold then normalizes,
		// generating a noisy WARN. Profiles that care should pick a
		// tag policy explicitly. Common picks:
		//   gitCommit:  {variant: AbbrevCommitSha}  (7-char hash)
		//   sha256:     {}                          (content-addressable)
		//   inputDigest: {}                         (build-input hash)
		// Schema is loose (any struct) — skaffold validates the shape.
		tagPolicy?: {...}
	}

	manifests: kustomize?: paths: [...string]
	test:        *[] | [...]
	verify:      *[] | [...]
	portForward: *[] | [...]
}

// #skaffoldArtifact — one of three build modes. CUE doesn't enforce
// mutual exclusion across optional fields (would need closed-struct
// disjunction gymnastics); the gen_skaffold.cue emitter validates
// exactly-one-set at emit time.
//
//   docker — build via .bayt/<n>.Dockerfile.
//   custom — arbitrary buildCommand string. Use for tools skaffold
//            doesn't speak natively (jib via gradle, ko, …).
//   bake   — sugar for `custom`. gen_skaffold expands {target} into the
//            `docker compose config | docker buildx bake -f .bayt/bake.hcl`
//            buildCommand; `target` is the federated compose name, a bare
//            positional the HCL matrix names.
#skaffoldArtifact: {
	// image — registry ref the artifact builds. Optional so a stack can
	// seed activation + dockerfile defaults without forcing every
	// project that composes the verb fragment to declare a skaffold
	// image. The emitter skips a profile entirely when image is unset
	// or empty — it's the project's opt-in lever for cluster-side dev.
	image?: string
	// Skaffold resolves `context` relative to its INVOCATION cwd
	// (sayt verbs invoke from the project root), not the config-file
	// location. Default `.` lands customBuild's cwd at the project
	// root — what consumers expect for `-f .bayt/<config>` paths and
	// project-relative `docker compose config`. Targets needing a
	// different context (e.g. workspace root) override per-target.
	context: *"." | string
	sync: {
		manual: *[] | [...{src: string, dest: string}]
		auto:   *false | bool
	}
	docker?: {dockerfile: string}
	custom?: {buildCommand: string}
	bake?:   {target: string}
}

#vscode: {
	group?: {kind: "build" | "test" | "none", isDefault?: bool}
}

#bake: {
	// Registry image ref. Its presence marks a release image: gen_bake emits
	// the bake.hcl build recipe skaffold / goreleaser / depot bake with. The
	// $IMAGE tag and the registry-vs-load flip ($PUSH_IMAGE) are HCL env vars,
	// so this ref is a gate, not a value baked into the HCL.
	image?:    string
	platforms: *[] | [...string]
	tags:      [...string]
	args: [string]: string
	// Buildx cache wiring. Same record feeds two emitters:
	//   - gen_bake.cue → `bake.<target>.hcl` cache-from / cache-to
	//   - gen_compose.cue → `compose.yaml` build.x-bake.{cache-from,cache-to}
	//
	// On a #target, only `from` / `to` are meaningful — they carry the
	// resolved per-target cache strings. The sugar inputs (`type`,
	// `scope`, `registry`) live at #project.bake.cache and are consumed
	// by the per-target loop, which composes `from` / `to` with the
	// target name baked into each scope key (so mode=max writers from
	// sibling targets can't clobber each other).
	//
	// Sugar by type (set at #project.bake.cache):
	//   - "gha":      requires `scope`.
	//   - "registry": requires `registry` + `scope`.
	//
	// Sugar and passthrough are mutually exclusive: when `type` is set,
	// `from` / `to` are constrained to `[]`. Mixing the two (e.g.
	// `type: "gha"` alongside `from: ["custom"]`) fails CUE unification
	// rather than silently dropping one side.
	cache: {
		type?:     "gha" | "registry"
		scope?:    string
		registry?: string
		from:      [...string]
		to:        [...string]
		if type != _|_ {
			from: []
			to:   []
		}
	}
	// images.pull — compose pulls launch-dep images instead of the ci
	// cascade's inner bake building them. Image refs become
	// `<registry>/bayt-<target>:${BAYT_IMAGE_TAG:-latest}`; CI
	// supplies BAYT_PULL_POLICY=missing and the tag for the pushed
	// refs, while with no env set everything builds locally under the
	// same names. registry defaults to cache.registry (image blobs
	// dedup against cache blobs). Read at #project.bake only.
	images?: {
		pull:      *false | bool
		registry?: string
	}
}

// =============================================================================
// #bakeCacheRefs resolves cache-from / cache-to ref lists for one bake
// tag from #project.bake.cache sugar. Shared by the per-target loop and
// the synthetic _srcs/_outs emitters so a target and its synthetics get
// identical refs differing only by the tag (siblings never clobber each
// other).
// =============================================================================
#bakeCacheRefs: {
	c: _ // #project.bake.cache sugar
	t: string
	// An unset optional cannot be referenced, so the arms select on a presence
	// probe: iterating a struct yields regular fields only, so an omitted `type`
	// falls through. A default on #bake.cache would read the same and emit
	// `type` into every per-target block.
	_type: [for k, v in c if k == "type" {v}, "none"][0]
	let _c = c
	let _t = t
	let _scopeVal = [if _type != "none" {(#cacheTagScope & {in: _c.scope}).out}, ""][0]
	let _segVal = [if _type != "none" {(#cacheTagSeg & {in: _t, scope: _c.scope}).out}, ""][0]

	// Keyed on the type, not on `scope`: passthrough carries no scope, while a
	// sugar type that omits one must still report `scope` rather than a name the
	// author never wrote. `_ct_direct` guards the shape that needs the guard.
	if _type != "none" {
		_scope: _scopeVal
		_seg:   _segVal
	}

	// cache-to mode. Use "min": bayt models the full dependency graph, so min
	// exports every modelled stage. Use "max" only for local dependencies bayt
	// cannot see — an intermediate stage that is not its own modelled target.
	mode: *"min" | "max"
	from: [
		if len(c.from) > 0 {c.from},
		if _type == "none" {[]},
		if _type == "gha" {[
			// Same branch dimension as the registry arm below: without it every
			// branch reads and writes one key, so a PR's writes land on main's.
			// version=2 selects the Twirp cache service at ACTIONS_RESULTS_URL;
			// without it or ACTIONS_CACHE_SERVICE_V2 in the sandbox, buildx
			// speaks v1 REST to the v2 endpoint.
			"type=gha,version=2,scope=\(_scopeVal)-${CACHE_SCOPE:-unscoped}-\(_segVal)",
			"type=gha,version=2,scope=\(_scopeVal)-${CACHE_SCOPE_FALLBACK:-unscoped}-\(_segVal)",
		]},
		if _type == "registry" {[
			// CACHE_SCOPE — branch + builder identity (engine, frontend,
			// platform) of whichever builder runs THIS bake, composed
			// host-side by sayt (docker-bridge.nu for local builders, the sayt/depot
			// action for depot) and interpolated here by compose. bayt only
			// transports it into bkid sandboxes via the env-sourced
			// cache_scope secret — never derive it in-sandbox.
			// CACHE_SCOPE_FALLBACK is the same identity at main: branches
			// read their own scope first, then main's, so PRs never pollute
			// main's writes. The `unscoped` default quarantines invocations
			// outside the sayt env plumbing — they collide only with each
			// other, and mismatched reads degrade to graceful chain-ID misses.
			"type=registry,ref=\(c.registry):\(_scopeVal)-${CACHE_SCOPE:-unscoped}-\(_segVal)",
			"type=registry,ref=\(c.registry):\(_scopeVal)-${CACHE_SCOPE_FALLBACK:-unscoped}-\(_segVal)",
		]},
	][0]
	to: [
		if len(c.to) > 0 {c.to},
		if _type == "none" {[]},
		if _type == "gha" {[
			"type=gha,version=2,mode=\(mode),scope=\(_scopeVal)-${CACHE_SCOPE:-unscoped}-\(_segVal)",
		]},
		if _type == "registry" {[
			// zstd pays on the import side: a cache blob is written once and
			// re-imported by every later build. It can only be set here —
			// buildx `--set '*.cache-to=…'` replaces the whole value, so
			// appending downstream would mean restating the
			// scope-interpolated ref.
			"type=registry,ref=\(c.registry):\(_scopeVal)-${CACHE_SCOPE:-unscoped}-\(_segVal),mode=\(mode),image-manifest=true,oci-mediatypes=true,compression=zstd,compression-level=3",
		]},
	][0]
}

// Docker caps a tag at 128 chars. A registry cache tag is
// `<scope>-${CACHE_SCOPE}-<seg>` and CACHE_SCOPE is host-bounded to ≤64, so
// scope and segment share 128 − 64 − 2 separators = 62 chars.
_cacheTagBudget: 62

// Hex chars of sha256 kept when a name is collapsed. 16 hex = 8 bytes, so
// distinct names never land on the same cache manifest.
_cacheTagHash: 16

// Splitting the budget leaves every segment `_cacheTagHash + 2` chars — one
// readable char, a separator, and the hash — so #cacheTagFit's slice stays
// non-negative for any scope in the OCI tag charset.
_cacheScopeMax: _cacheTagBudget - (_cacheTagHash + 2)

// #cacheTagFit bounds `in` to `max` chars, idempotently — a name already within
// budget passes through, which is what lets independent call sites apply it
// without agreeing on who goes first. Over budget the hash is of the *full*
// name, so a collapsed name stays distinct from the siblings it shares a
// readable prefix with.
#cacheTagFit: {
	in: string
	// len() counts bytes and SliceRunes counts runes, so outside the tag charset
	// the budget can go negative. This turns that slice into a diagnosis.
	max:   int & >=(_cacheTagHash + 2)
	_slug: max - 1 - _cacheTagHash
	out: [
		if len(in) <= max {in},
		strings.SliceRunes(in, 0, _slug) + "-" + strings.SliceRunes(hex.Encode(sha256.Sum256(in)), 0, _cacheTagHash),
	][0]
}

// Callers derive `bake.cache.scope` from project directories, so a nested path
// plus a cache-busting suffix clears the budget without looking unusual. bayt
// owns the 128-char invariant, so it bounds what it is handed.
#cacheTagScope: {
	in: string
	let _in = in
	out: (#cacheTagFit & {in: _in, max: _cacheScopeMax}).out
}

// Bounds `scope` itself rather than trusting the caller to, so the budget a
// segment is measured against and the scope actually emitted cannot disagree.
#cacheTagSeg: {
	in:    string
	scope: string
	let _in = in
	out: (#cacheTagFit & {in: _in, max: _cacheTagBudget - len((#cacheTagScope & {in: scope}).out)}).out
}

#generatedFiles: {
	[=~"^[A-Za-z0-9_-][A-Za-z0-9_.-]*\\.(yaml|yml|json|toml|cue|txt)$"]: _
}

// =============================================================================
// #target — the build unit.
//
// Identity (name, project) is bound by the enclosing #project. Everything
// else is either the portable action or an optional output-file block.
// =============================================================================

#target: {
	// Bound by the enclosing #project.targets map key.
	name:   string
	files?: #generatedFiles

	// Injected by #project — the project's name and dir. Emitters
	// read these on cross-project dep refs (when dep.project differs
	// from the consuming project's) to compute the relative include
	// path. The string-typed field `project` doesn't collide with the
	// schema definition `#project` because `#`-prefix names live in a
	// separate namespace.
	project: string
	dir:     string

	// --- Portable action (format-agnostic) ---
	// srcs — input files that invalidate this target. globs+exclude both
	// project-relative (no `..` escapes — files outside the project dir
	// belong to a workspace-root project, reached via cross-project deps).
	//
	// Two-position composition for additive lists:
	//
	//   - `globs` / `exclude` (plain `[...string]`) — the user-side
	//     position. Leaves typically write a small list here. Replaces
	//     whatever a stack has set; ergonomic for the common case.
	//
	//   - `defaultGlobs` / `defaultExclude` (`*null | #MapAsList`) —
	//     the framework-side position. Stacks register named entries
	//     here so other stacks (or layered conventions) can compose,
	//     modify, or null-delete by key without positional list-
	//     unification gymnastics. Each entry is `{glob: string,
	//     priority?: int}`.
	//
	// The manifest emits the merged list (defaultGlobs values + globs)
	// as `srcs.globs`; downstream emitters see only the resolved form.
	//
	// outs — files this target exposes to consumers: the declared
	// interface. Same shape as srcs. Consumers COPY only outs on `:outs`
	// view refs (`:foo:outs`); a plain dep ref bulk-COPYs the whole
	// workdir. For same-project chain via `dockerfile.from`,
	// the entire stage filesystem flows in (outs irrelevant). For
	// out-of-tree side effects (toolchain installs at /root/.local/...),
	// use `dockerfile.from` to inherit the producer stage.
	srcs: {
		globs:          *[] | [...string]
		defaultGlobs:   *null | #MapAsList
		exclude:        *[] | [...string]
		defaultExclude: *null | #MapAsList
	}
	outs: {
		globs:   *[] | [...string]
		exclude: *[] | [...string]
	}

	// state — in-place, tool-owned products (node_modules, warm tool
	// caches) or mounted cache overlays. When `cache` is false (default),
	// presence gates the status skip and entries never enter CAS or :outs:
	// the owning tool is the canonical cache. When `cache` is true, cache.nu
	// stores/restores state in CAS (without entering :outs or OCI layers),
	// and absent mounted state does not invalidate status/prepare-deps.
	state: {
		globs:    *[] | [...string]
		exclude?: [...string]
		cache?:   bool
	}

	// visibility — who is allowed to consume this target.
	//   "internal" (default) — only same-project verbs may reference this
	//     via `deps:` or `dockerfile.from:`. Generation errors if a
	//     cross-project bayt.cue tries to depend on it.
	//   "public" — any project may reference this via `deps:` or
	//     `dockerfile.from:`. The target's compose service joins the
	//     federation graph published to consumers.
	// Note: same-project consumers can always reach internal targets;
	// visibility only governs cross-project access.
	visibility: *"internal" | "public"

	// Toolchain activator. Default comes from the enclosing #project.activate;
	// per-target override rare. Emitters read project.activate directly.
	activate?: string

	// Shorthand: `do: "cmd"` on a target desugars into the full form
	// `cmd: "builtin": do: "cmd"`. Keeps the common case (a single
	// shell command, no OS variants, no dockerfile wrapping) terse
	// while leaving the full cmd rulemap available for layered cases
	// like `cmd: "builtin": { do: ..., windows: {...}, dockerfile: {...} }`.
	// Mirrors sayt.cue's `say.<verb>.do` convention.
	do?: string
	if do != _|_ {
		cmd: "builtin": "do": do
	}

	cmd: [string]~(Name,_): #cmd & {name: Name} | null
	env: [string]:          string

	// Deps as Bazel-style target refs:
	//   ":<target>"          — same-project target (leading `:`)
	//   "<project>:<target>" — cross-project target (project is the
	//                          producer's #project.name; defaults from
	//                          dir via slash→underscore).
	// The nushell runtime builds a project_index (project_name → dir)
	// up front, resolves cross-project refs to manifest JSON, and
	// injects them via `_deps` before the second CUE export pass.
	deps: [...string]

	// --- Output-file-named blocks (all optional) ---
	// dockerfile gets `_project` injected so its `from: ref: ...`
	// shorthand can resolve same-project refs without the user passing
	// the project name explicitly.
	dockerfile?: #dockerfile & {_project: project}
	compose?:    #compose
	taskfile?:   #taskfile
	skaffold?:   #skaffold
	vscode?:     #vscode
	bake?:       #bake
	// The host projection's control and passthrough, for a target with an
	// entrypoint.
	"process-compose"?: #processCompose

	// healthcheck — parameter holder for the bayt.healthcheck.<template>
	// fragments. The fragments unify into the target, reading their
	// inputs from this field and setting dockerfile.copy +
	// dockerfile.healthcheck + compose.healthcheck. Open-typed because
	// each template defines its own input schema.
	healthcheck?: _

	// The process this target runs and the ports it listens on, by name.
	// Like healthcheck, sugar over every projection: Dockerfile ENTRYPOINT and
	// EXPOSE, the compose service's environment and depends_on, and its
	// process in .bayt/process-compose.yaml (process_compose.cue).
	// A field set both here and in a projection block must agree.
	entrypoint?: #entrypoint
	expose?: [string]~(Name,_): #port

	// HMR paths are relative to the project root. Reactions are optional;
	// absent reactions retain the legacy Compose projection.
	hmr?: #hmr

	// Resolved cmd list (priority-sorted, nulls removed).
	cmds: (#MapToList & {in: cmd}).out
	// Every emitted cmd must carry a form (base `do` or `dockerfile.do`); a
	// form-less one trips the empty-list index and fails generation. On the
	// concrete list, not #cmd — the bare definition legitimately has neither.
	_cmdForms: [for c in cmds {
		[if c.do != _|_ {c.do}, if c.dockerfile != _|_ if c.dockerfile != null if c.dockerfile.do != _|_ {c.dockerfile.do}][0]
	}]

	// cache — content-addressable cache.nu wrap behavior. Two
	// orthogonal opt-in flags; defaults to "exact-match only, run
	// cmd on hit" (the safest, least-effective shape).
	//
	//   full (default false) — on EXACT match, skip cmd entirely.
	//     The cache is treated as a complete reproduction of the
	//     cmd's effect. Reserved for cmds whose even-no-op startup
	//     cost is intolerable (gradle's daemon roundtrip is the
	//     canonical case). Trades cmd-side correctness checking
	//     for raw speed.
	//
	//   similar (default false) — on EXACT-match miss, look for the
	//     "closest" cached entry (weighted intersection over inputs
	//     + user/branch/day metadata) and restore its outs as a
	//     warm starting state before running cmd. Cache becomes a
	//     starting point, not a final answer; cmd's incremental
	//     engine (gradle's UP-TO-DATE walk, cargo's fingerprinting)
	//     does the work delta. Safe when the cmd validates restored
	//     state — true for every modern build tool.
	//
	//   remote (default "readwrite") — remote backend policy:
	//     "readwrite" — normal remote GET/PUT when configured.
	//     "deps-only" — skip remote GET/PUT for this target; restore
	//                   missing `state.cache: true` upstream chainedDeps.
	//     "none"      — never hit a remote backend.
	//
	// Use bayt.cache.* capabilities to set.
	cache: {
		_remoteDefault: *"readwrite" | "deps-only" | "none"
		full:           *false | bool
		similar:        *false | bool
		if _remoteDefault != "readwrite" {
			remote: *_remoteDefault | "readwrite" | "deps-only" | "none"
		}
		if _remoteDefault == "readwrite" {
			remote?: "readwrite" | "deps-only" | "none"
		}
	}
}

// =============================================================================
// #project — a named group of targets sharing toolchain activation.
// =============================================================================

// Reserved target names, as one pattern so the rule and reserved_names_check
// cannot drift apart. Documented at #project.targets, where it is applied.
_reservedNamePattern: "^bayt$|_(srcs|outs|bayt)$"

#project: {
	files?: #generatedFiles
	// "." roots the project at its own directory, wherever it sits: an
	// installed app, or a mirror's root, has no sibling projects, and bayt
	// computes its paths from there in every checkout.
	//
	// Where the project sits, relative to its root; copybara-friendly.
	// `name` is its identity, the key dependents address it by, and
	// defaults from `dir` via slash→underscore (with the empty-dir
	// workspace-root case mapping to "workspaceroot", matching what
	// generate.nu prints). Override only when the project's
	// conventional name diverges from its directory. A project
	// rooted at itself has no dir to name it after, so it states its name.
	dir:  string
	name: string
	// Where the project's files sit under /monorepo in its images, when
	// that is decided at build time rather than by `dir`: a compose
	// interpolation, passed to every stage as the BAYT_DIR build arg. A
	// project whose repository is laid out two ways (its own, and a
	// workspace's) states which one an image takes from the environment
	// its compose runs in.
	imageDir?: string
	if dir == "" {name: *"workspaceroot" | string}
	if dir != "" && dir != "." {name: *strings.Replace(dir, "/", "_", -1) | string}

	// Four random characters the author mints once, when the project is
	// created, and never changes, like a proto field's tag. Opt-in: a
	// dependent keys the project's Taskfile include as `<name>-<discriminator>`
	// instead of its bare name, so the key cannot collide with a local
	// target's. A collision without one fails as a CUE conflict. It also
	// salts the project's default host ports, the fix for two projects whose
	// ports collide.
	discriminator?: =~"^[a-z0-9]{4}$"

	// The consuming repo's CUE module path, injected by #render: projects of
	// one name in two repos default to different host ports.
	_module: *"" | string
	// What a default host port is hashed from (process_compose.cue).
	_portIdentity: strings.Join([
		if _module != "" {_module},
		name,
		if discriminator != _|_ {discriminator},
	], "/")

	// Toolchain activator; prefixes every emitted command. Emitters read
	// it from here; targets don't carry it unless they need to override.
	activate: *"mise x --" | string

	// Project-level bake config. Same #bake schema as #target.bake;
	// the cache.from/to lists (whether typed directly or derived from
	// the type+scope[+ref] sugar) propagate down to every target keyed
	// by its target name so each target's writer doesn't clobber its
	// siblings. Optional — non-release projects leave this unset.
	bake?: #bake

	// Emit the runtime-image build group in `.bayt/depot.hcl`.
	depot: *false | bool

	// compose.includes — project-root-relative compose files (any name;
	// user-authored) appended to every up closure: the escape hatch
	// for services defined OUTSIDE the bayt graph that fragments
	// reference. Included files hold bare service definitions (no
	// includes of their own — the closure loads where federation files
	// may be absent; and never `bayt`, the closure's reserved
	// alias) and must ride into layers via the referencing target's
	// srcs, which also fingerprints them.
	compose: includes: [...string] | *[]

	// Targets. Map key becomes target.name; project name + dir are
	// propagated so cross-project dep refs can build relative paths.
	// `| null` lets a project opt out of a target inherited from a
	// stack umbrella — e.g. a library that uses `sayt.gradle` but
	// has no release/launch/verify writes `targets: "release": null`.
	// Emitters filter null entries when iterating.
	//
	// Reserved target-name patterns. The emitter synthesizes:
	//   `<proj>-bayt`           per project — scaffolding (.bayt/ tree)
	//   `<proj>-<target>_srcs`  per target — srcs scratch image
	//   `<proj>-<target>_outs`  per target — outs scratch image
	// Authoring a target whose name collides with any synthetic would
	// produce two services with the same qualified name (or two
	// .bayt/Dockerfile.<n> files at the same path). The regex rejects:
	//   - exact `bayt` (collides with the project synthetic)
	//   - anything ending in `_bayt`, `_srcs`, or `_outs`
	//     (collides with file-name + service-name pattern of synthetics)
	// Names with incidental endings (e.g. `playbayt`, `outside`) are
	// allowed — only the underscore-suffix forms are reserved. Checked on the
	// project, not on the target: CUE reports every arm of an empty
	// disjunction, so a violation of this inside the `| null` below would lead
	// with the mismatch against `null` and name neither the rule nor the key.
	_reservedNames: {
		for Name, _ in targets {
			(Name): Name & !~_reservedNamePattern
		}
	}
	let _pName = name
	let _pDir = dir
	let _pBake = [if bake != _|_ {bake}, null][0]
	targets: [string]~(Name,_): (#target & {
		name:    Name
		project: _pName
		dir:     _pDir
		// Compose per-target cache strings keyed by this target's name
		// (sibling targets sharing a key would clobber each other's cache
		// manifest). Project identity is already carried by the per-project
		// registry + scope, so the key is the bare target name — a
		// `<project>-` prefix here would only duplicate it and eat into the
		// 128-char OCI tag budget. Sugar at P.bake.cache (type + scope
		// [+ registry]) selects a backend recipe; explicit
		// P.bake.cache.from / to win when non-empty.
		if _pBake != null {
			let _t = Name
			let _c = _pBake.cache
			let _refs = (#bakeCacheRefs & {c: _c, t: _t})
			bake: cache: {
				from: _refs.from
				to:   _refs.to
			}
		}
	}) | null
	// Nulling a target is how a consumer opts out, so never author one inside a
	// defaulted disjunction: whichever side the default sits on, a target that
	// fails a check here drops to the null disjunct and reads as deliberately
	// absent rather than failing generation. Keep checks bayt owns at this level
	// out of the disjunction either way — see `_reservedNames`.
}
