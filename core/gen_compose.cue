// gen_compose.cue — Dockerfile + compose.yaml coupled emitter.
//
// Compose `additional_contexts: { <svc>: "service:<svc>" }` lets the
// Dockerfile write `COPY --from=<svc> --link ...` and BuildKit resolves
// through the compose graph at build time.
//
// Service names are qualified as `<project>-<targetName>` so
// composes from multiple projects can be federated via include: without
// colliding on the bare "build" / "release" names.
//
// Output:
//   dockerfiles: map of target-name → full Dockerfile text body
//                (target stage + its _srcs/_outs/_bayt synthetics).
//   compose:     root (short-name aliases), bayt_root (federation),
//                files (per-target fragments + up closures).
//
// File layout per project:
//   <dir>/.bayt/compose.yaml            generated root: federation
//                                         include + profile-gated
//                                         short-name aliases
//   <dir>/.bayt/compose.bayt.yaml       federation root: flat include
//                                         of local fragments + each
//                                         cross project's federation
//                                         root (relocatable relative
//                                         paths)
//   <dir>/.bayt/compose.<n>.yaml        fragment: the target's service
//                                         + its synthetic services
//   <dir>/.bayt/compose.<n>.closure.yaml  up targets only: flat
//                                         include of the target's
//                                         fragment closure + the
//                                         reserved bayt alias
//   <dir>/.bayt/Dockerfile.<n>            per-target Dockerfile (tool-prefixed
//                                         like the other .bayt/ files —
//                                         Taskfile.<n>.yaml, compose.<n>.yaml,
//                                         skaffold.<n>.yaml, bake.<n>.hcl —
//                                         so directory listings sort by tool)
//   <dir>/compose.yaml                  user-authored (not written by bayt)
//
// Pure CUE; generate.nu writes files to disk.
package bayt

import (
	"encoding/json"
	"list"
	"path"
	"strings"
)

// #buildkitSyntax — the external Dockerfile frontend pin. Generated
// Dockerfiles use `COPY --parents` with no committed `# syntax=` line,
// so BuildKit/depot need the BUILDKIT_SYNTAX build-arg to select a
// frontend that understands `--parents`. Emitted as a build arg on
// every buildable compose service (below) so it rides the compose /
// depot flatten — no `--set` at any bake call site. Matches the
// sayt/depot action default (which overrides with the same value).
#buildkitSyntax: "docker/dockerfile:1.27@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e"

// _mount renders one `--mount=...` directive. For cache mounts the emitter
// owns id + sharing, keyed by scope (see #mount); other mounts pass `id`.
//
// Package-level so gen_bayt.cue can render preamble RUN entries through it:
// one definition, so a preamble mount and a cmd mount cannot drift.
_mount: {
	m:       #dockerfile.#mount
	project: string
	name:    string
	out:     string
	let _t = m.type
	let _tg = [if m.target != _|_ {",target=\(m.target)"}, ""][0]
	let _sc = [if m.source != _|_ {",source=\(m.source)"}, ""][0]
	let _rq = [if m.required {",required=true"}, ""][0]

	// Scope carries both id and sharing (see #mount): only the diagonal is
	// motivated, so there is no separate sharing knob to get wrong.
	// Bound outside the lookup structs: a `project` key would otherwise
	// shadow the `project` parameter inside these interpolations.
	let _targetScopeId = "\(project)-\(name):\(m.target)"
	let _projectScopeId = "\(project):\(m.target)"
	let _cacheId = [
		if m.type == "cache" {{
			target:  _targetScopeId
			project: _projectScopeId
			global:  m.target
		}[m.scope]},
		"",
	][0]
	let _sharing = [
		if m.type == "cache" if m.sharing != _|_ {m.sharing},
		if m.type == "cache" {{
			target:  "locked"
			project: "locked"
			global:  "shared"
		}[m.scope]},
		"",
	][0]
	let _id = [
		if m.type == "cache" {",id=\(_cacheId),sharing=\(_sharing)"},
		if m.id != _|_ {",id=\(m.id)"},
		"",
	][0]
	out: "--mount=type=\(_t)\(_tg)\(_sc)\(_id)\(_rq)"
}

// _runForm renders a RUN line from an already-prefixed, already-activated
// command. Shared by cmd RUNs (_runLine) and preamble RUN entries
// (gen_bayt's _preambleLine) so shell selection and escaping cannot drift
// between the two positions.
// _execArg — one exec-form argument as a JSON string: backslash first, so the
// quote pass does not re-escape it. Unescaped, a quote in an argument leaves
// the array no JSON, and Docker runs it as no such command.
_execArg: {
	in: string
	let _in = in
	let _esc1 = strings.Replace(_in, "\\", "\\\\", -1)
	out: "\"" + strings.Replace(_esc1, "\"", "\\\"", -1) + "\""
}

_runForm: {
	prefix: string
	shell:  string
	do:     string
	out:    string
	// Dockerfile's default RUN is already `/bin/sh -c <cmd>`, so the "sh"
	// form avoids the JSON-escape dance and lets quotes and backslashes
	// flow through verbatim. Other shells take the exec form with the cmd
	// JSON-escaped: backslash first, so the quote pass doesn't re-escape it.
	let _esc1 = strings.Replace(do, "\\", "\\\\", -1)
	let _esc2 = strings.Replace(_esc1, "\"", "\\\"", -1)
	out: [
		if shell == "exec" {
			let _tokens = strings.Split(do, " ")
			let _quoted = [for tk in _tokens if tk != "" {"\"\(tk)\""}]
			"RUN \(prefix)[\(strings.Join(_quoted, ", "))]"
		},
		if shell == "sh" {"RUN \(prefix)\(do)"},
		"RUN \(prefix)[\"\(shell)\", \"-c\", \"\(_esc2)\"]",
	][0]
}

// _copyLine renders one COPY line from a copy entry. Shared by
// `dockerfile.copy` (gen_compose) and the preamble's copy arm (gen_bayt)
// so both spell COPY the same way.
_copyLine: {
	c:   _
	out: string
	// --link only on a same-path --from rebase: --from preserves the source's
	// dir mtimes only when src == dst (a rename synthesizes the new dest dir at
	// build time, like --parents), and a build-time dir entry drifts the
	// content-addressed output → breaks --link's cross-run cache reuse.
	//
	// `link` gates this test and cannot widen it: forcing the flag onto an
	// ineligible shape is the direction that breaks
	// tests/export_repro_it.nu, so the shape test is not a consumer's to
	// override. Suppressing costs cache reuse and nothing else.
	let _cLink = [if c.link if c.from != null if !c.parents if len(c.srcs) == 1 if c.srcs[0] == c.dst {"--link "}, ""][0]
	let _cChmod = [if c.chmod != _|_ {"--chmod=\(c.chmod) "}, ""][0]
	let _cChown = [
		if (c.chown & string) != _|_ {"--chown=\(c.chown) "},
		if (c.chown & {uid: int}) != _|_ {"--chown=\(c.chown.uid):\(c.chown.gid) "},
		"",
	][0]
	let _cParents = [if c.parents {"--parents "}, ""][0]
	let _cExclude = strings.Join([for e in c.exclude {"--exclude=\(e) "}], "")
	let _cFrom = [
		if c.from == null {""},
		if c.from != null {"--from=\(c.from.name) "},
	][0]
	let _cSrcs = strings.Join(c.srcs, " ")
	out: "COPY \(_cLink)\(_cChmod)\(_cChown)\(_cParents)\(_cExclude)\(_cFrom)\(_cSrcs) \(c.dst)"
}

_copyParents: {
	srcs:     [...string]
	excludes: [...string]
	_parts:   list.Concat([["COPY --parents"], [for e in excludes {"--exclude=\(e)"}], srcs, ["./"]])
	_single:  strings.Join(_parts, " ")
	out: [
		if len(_single) <= 60000 {_single},
		strings.Join(_parts, " \\\n  "),
	][0]
}

#dockerComposeGen: {
	project:      #project
	depManifests: {[string]: _}
	let _project = project
	let _depManifests = depManifests
	#dockerComposeFrom
	_m: (#manifestGen & {project: _project, depManifests: _depManifests})
}

#dockerComposeFrom: {
	project:      #project
	depManifests: {[string]: _}
	let _project = project
	let _depManifests = depManifests

	_m: _
	let _manifest = _m
	let _inheritedDepKeysFn = _inheritedDepKeys

	// #project.imageDir: the project's own in-image paths are spelled with
	// the BAYT_DIR build arg every one of its stages declares.
	_argDir:     _project.imageDir != _|_
	_dirArg:     [if _argDir {["ARG BAYT_DIR"]}, []][0]
	_argWorkdir: "/monorepo/${BAYT_DIR}"
	// The WORKDIR instructions for a stage: BAYT_DIR relative to /monorepo,
	// so the image records a clean path whatever the arg holds.
	_workdirLines: {
		wd: string
		out: [
			if _argDir if wd == _argWorkdir {["WORKDIR /monorepo", "WORKDIR ./${BAYT_DIR}"]},
			["WORKDIR \(wd)"],
		][0]
	}
	_argPrefix:  "${BAYT_DIR:+${BAYT_DIR}/}"

	// Only targets that declared a dockerfile block.
	_emit: {for n, t in _manifest.files if t.dockerfile != _|_ {(n): t}}

	// Every port a service publishes, by its host variable: the default host
	// port it binds when the variable is unset. Each variable and each default
	// is the project's alone, or two services would bind one host port.
	let _pubs = [
		for n, t in _manifest.files if t.expose != _|_ for p, e in t.expose if e.publish != _|_ {
			let _var = (_publishVar & {target: n, name: p, port: e}).out
			let _port = (_hostDefault & {project: _project._portIdentity, target: n, name: p, port: e}).out
			target: n
			who:    "\(n).expose.\(p)"
			var:    _var
			port:   _port
			// The variable as a compose value with its default, spelled once.
			spelling: "${\(_var):-\(_port)}"
		},
	]

	// First claim per variable, so a second is reported by name below rather
	// than as a conflict here.
	_published: {for i, x in _pubs if len([for j, y in _pubs if j < i if y.var == x.var {y}]) == 0 {(x.var): x.spelling}}
	// What the project's host processes bind: a published port sharing one's
	// default or variable would bind it twice. A target that is both is not a
	// clash: launch starts it one way or the other, never both.
	let _procPorts = (_hostProcPorts & {files: _manifest.files, identity: _project._portIdentity}).out
	_publishClashes: {
		for n, t in _manifest.files if t.expose != _|_ for p, e in t.expose if e.publish != _|_ if t.compose == _|_ {
			"\(n).expose.\(p)": error("\(n).expose.\(p) publishes a port, but \(n) has no compose service to publish it")
		}
		for i, x in _pubs for j, y in _pubs if i < j if x.var == y.var {(x.who): error("\(x.who) and \(y.who) both publish under \(x.var)")}
		for i, x in _pubs for j, y in _pubs if i < j if x.port == y.port {(x.who): error("\(x.who) and \(y.who) both default to host port \(x.port)")}
		for x in _pubs for y in _procPorts if x.target != y.target if x.port == y.port {(x.who): error("\(x.who) and \(y.who) both default to host port \(x.port)")}
		for x in _pubs for y in _procPorts if x.target != y.target if y.var != _|_ if x.var == y.var {(x.who): error("\(x.who) and \(y.who) both move by \(x.var)")}
	}
	// A compose value naming a published variable bare, `${<var>}`, takes the
	// variable's default too, so a value built on the port (an origin) follows
	// wherever it binds.
	let _pubVars = [for v, _ in _published {v}]
	_withPublished: {
		in: string
		let _in = in
		_steps: [_in, for i, v in _pubVars {strings.Replace(_steps[i], "${\(v)}", _published[v], -1)}]
		out:    _steps[len(_pubVars)]
	}

	// Synthetic stages emitted alongside each user target. They're
	// FROM-scratch packaging images that downstream consumers reach via
	// the `:foo:srcs` / `:foo:outs` ref grammar (#qualifyRef resolves
	// these to compose services `<proj>-foo_srcs` / `<proj>-foo_outs`).
	//
	// Keys are the suffix-decorated synthetic names so generate.nu
	// writes Dockerfile.<key> + compose.<key>.yaml per entry, matching
	// the naming convention for user targets. Empty-srcs targets emit
	// no _srcs image (a zero-COPY scratch is useless); same for empty
	// outs.
	_dockerfileEmit: {for n, t in _emit if [if t.buildless != _|_ {!t.buildless}, true][0] {(n): t}}

	// Build-less compose-image services (e.g. `dockerfile.from == null` + `compose.image`)
	// keep runtime `depends_on` edges, never Bake `additional_contexts`.
	_buildlessSvcs: {
		for n, t in _manifest.files if t.buildless != _|_ if t.buildless {
			((_svcName & {pn: _project.name, tn: n}).out): true
		}
		for _, f in _depManifests if f.buildless != _|_ if f.buildless {
			((_svcName & {pn: f.project, tn: f.name}).out): true
		}
	}
	_buildlessImages: {
		for n, t in _manifest.files if t.buildless != _|_ if t.buildless if t.compose != _|_ if t.compose.image != _|_ {
			((_svcName & {pn: _project.name, tn: n}).out): t.compose.image
		}
		for _, f in _depManifests if f.buildless != _|_ if f.buildless if f.compose != _|_ if f.compose.image != _|_ {
			((_svcName & {pn: f.project, tn: f.name}).out): f.compose.image
		}
	}
	_buildlessRtEdges: {
		for n, t in _manifest.files if t.buildless != _|_ if t.buildless if t.compose != _|_ {
			((_svcName & {pn: _project.name, tn: n}).out): [for k, _ in t.compose.depends_on {k}]
		}
		for _, f in _depManifests if f.buildless != _|_ if f.buildless if f.compose != _|_ {
			((_svcName & {pn: f.project, tn: f.name}).out): [for k, _ in f.compose.depends_on {k}]
		}
	}
	_bKeys: [for bk, _ in _buildlessRtEdges {bk}]
	_resolveRuntimeDeps: {
		in: {[string]: _}
		let _in = in
		_steps: [
			{for k, _ in _in {(k): true}},
			for i, _ in _bKeys {
				{
					for k, _ in _steps[i] {(k): true}
					for k, _ in _steps[i] if _buildlessRtEdges[k] != _|_ for d in _buildlessRtEdges[k] {(d): true}
				}
			},
		]
		out: [for k, _ in _steps[len(_bKeys)] if _buildlessSvcs[k] == _|_ {k}]
	}

	_srcsEmit: {for n, t in _dockerfileEmit if t.emitsSrcs {"\(n)_srcs": t}}
	_outsEmit: {for n, t in _dockerfileEmit if len(t.outs.globs) > 0 {"\(n)_outs": t}}
	_baytEmit: {for n, t in _dockerfileEmit {"\(n)_bayt": t}}

	// Depth of project.dir so we can walk back to the monorepo root from
	// inside .bayt/ for cross-project include paths. `.bayt/` depth =
	// project depth + 1; workspace-root (depth 0) → "../" (one level
	// up from /.bayt/ to /).
	_rootFromBayt: strings.Repeat("../", _manifest._depth + 1)

	// Helper: qualified service name for a target, used in compose
	// service keys and Dockerfile `COPY --from=<svc>` references.
	_svcName: {
		pn:  string
		tn:  string
		out: (_serviceName & {project: pn, target: tn}).out
	}

	// Combined emit set: user-target dockerfiles + synthetic `_srcs` /
	// `_outs` per target + the per-project `bayt` synthetic. Used to
	// gate _targetDeps's same-project filter so synthetic refs like
	// `:x:bayt` pass through to _depCopies. Without this, the filter
	// `_emit[d.name] != _|_` would drop any synthetic ref because
	// synthetics aren't in `_emit`.
	_allEmit: {
		for n, _ in _dockerfileEmit {(n): true}
		for n, _ in _srcsEmit {(n): true}
		for n, _ in _outsEmit {(n): true}
		for n, _ in _baytEmit {(n): true}
	}

	// Helper: emittable deps for a target — same-project chainedDeps
	// (gated on dir match + _allEmit) plus all cross-project transitive
	// deps. Used by both _depCopies (Dockerfile path) and _depEntries
	// (compose additional_contexts path).
	_targetDeps: {
		t:   _
		out: [...]
		out: list.Concat([
			[for d in t.chainedDeps if d.dir == t.dir if _allEmit[d.name] != _|_ {d}],
			[for d in t.transitiveCrossDeps {d}],
		])
	}

	// Helper: whether dep entry `d` copies, and the context service to copy
	// from. The Dockerfile-COPY path (_depCopies) and the additional_contexts
	// path (_depEntries) MUST share this — a divergent gate strands a COPY
	// without its --from, or vice versa. Guarded by D12/D13 (D17 for the
	// `:outs` opt-in).
	//
	// A plain ref bulk-COPYs the dep's workdir. To take just the declared
	// interface, ref the `:outs` synth explicitly (`:foo:outs`) — it arrives
	// here as a `_outs` synth dep, and a synth copies only when it carries
	// outs (the synth service isn't emitted for an empty-outs dep).
	_depEdge: {
		d: _
		let _isSynth = strings.HasSuffix(d.name, "_srcs") || strings.HasSuffix(d.name, "_outs") || strings.HasSuffix(d.name, "_bayt")
		copy:   [if _isSynth {len(d.outs.globs) > 0}, true][0]
		ctxSvc: "\(d.project)-\(d.name)"
	}

	// Helper: dep keys ("<project>-<name>") that the FROM-chained
	// upstream of a target already provides. Empty when the target's
	// `from` is null (scratch) or resolves to an image (no ref). Both
	// the Dockerfile dep-COPY filter and the compose
	// additional_contexts filter use this to avoid emitting redundant
	// references to content the upstream stage already inherits.
	_inheritedDepKeys: {
		t:   _
		out: [...string]
		out: [
			if t.dockerfile.from == null {[]},
			if t.dockerfile.from != null && t.dockerfile.from.ref == _|_ {[]},
			if t.dockerfile.from != null && t.dockerfile.from.ref != _|_ {
				let _ref = t.dockerfile.from.ref
				let _parts = strings.Split(_ref, ":")
				let _proj = [if _parts[0] == "" {t.project}, _parts[0]][0]
				let _name = _parts[1]
				let _upstream = [if _parts[0] == "" {_manifest.files[_name]}, _depManifests[_ref]][0]

				// Upstream's self-key joins the dep keys: its filesystem
				// flows through FROM, so an explicit COPY --from=<upstream>
				// would duplicate content the stage already has.
				list.Concat([
					["\(_proj)-\(_name)"],
					[for d in _upstream.chainedDeps {"\(d.project)-\(d.name)"}],
					[for d in _upstream.transitiveCrossDeps {"\(d.project)-\(d.name)"}],
				])
			},
		][0]
	}

	// One optional `include:` entry to a dep's per-target compose file.
	// Same-project deps are local; cross-project deps resolve via
	// _rootFromBayt + the dep's dir.
	_includeEntry: {
		ownDir: string
		depDir: string
		file:   string
		let _dp = [if depDir != "" {"\(depDir)/"}, ""][0]
		out: {
			path: [
				if depDir == ownDir {"./compose.\(file).yaml"},
				"\(_rootFromBayt)\(_dp).bayt/compose.\(file).yaml",
			][0]
			required: false
		}
	}

	// Helper: render one RUN line for a cmd rule.
	//
	// Shell handling:
	//   shell: "exec" (default) → exec form `RUN [<json-tokens>]`; the
	//     wrap+activate+do string is whitespace-tokenized and JSON-
	//     formatted. No shell wraps the cmd; the runtime exec()s argv
	//     directly. Trade: no pipes, redirects, glob expansion, env-var
	//     interpolation, `&&` chains, etc. Most build cmds fit this.
	//   shell: any other value → `RUN ["<shell>", "-c", "<full-cmd>"]`.
	//     The shell wraps and interprets the cmd string. Use when the
	//     cmd has shell features.
	//
	// OS axis: containers are always Linux, so cmd.linux (if set)
	// overrides cmd-level do/shell. cmd.windows / cmd.darwin are
	// irrelevant here and ignored.
	_runLine: {
		t: _
		c: _

		execution?:  string
		extraMounts: *[] | [...string]

		// Each `[if cond { a }, default][0]` picks `a` when cond holds
		// and `default` otherwise. Used throughout for nullable cmd
		// sub-fields and for OS-axis overrides on linux.
		let _cmdMounts = [if c.dockerfile != _|_ && c.dockerfile.mounts != _|_ {c.dockerfile.mounts}, []][0]
		let _mountStrs = [
			for m in t.dockerfile.mounts {(_mount & {"m": m, project: t.project, name: t.name}).out},
			for m in _cmdMounts {(_mount & {"m": m, project: t.project, name: t.name}).out},
		]

		// inject. When set, the cmd's RUN line is a heredoc body that
		// does mounts + setup/teardown around the activated cmd.
		let _inject = [if c.dockerfile != _|_ && c.dockerfile.inject != _|_ {c.dockerfile.inject}, null][0]
		let _injectMountStrs = [
			if _inject == null {[]},
			if _inject != null {[
				if _inject.tmpfs != _|_ for d in _inject.tmpfs {"--mount=type=tmpfs,target=\(d)"},
				for s in _inject.secrets {
					if s.var != _|_ if s.var.path != _|_ {
						let dir = path.Dir(s.var.path, path.Unix)
						let dirs = [if _inject.tmpfs != _|_ {_inject.tmpfs}, []][0]
						if dir == "/" || path.Clean(s.var.path, path.Unix) != s.var.path || !list.Contains(dirs, dir) {
							error("secret \(s.id) needs a clean absolute var.path in a dedicated tmpfs mount at \(dir)")
						}
					}
					let _tg = [if s.target != _|_ {",target=\(s.target)"}, ""][0]
					let _md = [if s.mode != _|_ {",mode=\(s.mode)"}, ""][0]
					"--mount=type=secret,id=\(s.id)\(_tg)\(_md)"
				},
			]},
		][0]

		// Mount-flag prefix combines target mounts + cmd mounts + inject mounts + network.
		let _allMountStrs = (_uniqStrings & {in: list.Concat([_mountStrs, _injectMountStrs, extraMounts])}).out
		let _net = [
			if c.dockerfile != _|_ && c.dockerfile.network != _|_ && (c.dockerfile.network & ("none" | "host")) != _|_ {
				["--network=\(c.dockerfile.network)"]
			},
			[],
		][0]
		let _allPrefixStrs = list.Concat([_allMountStrs, _net])
		_prefix: [if len(_allPrefixStrs) > 0 {strings.Join(_allPrefixStrs, " ") + " "}, ""][0]

		// Container RUN form: `dockerfile.do` (output axis) overrides the
		// base `do`. The windows/linux/darwin OS axes are host-only
		// (gen_taskfile) — a container is always linux, so no OS selection
		// happens here.
		let _do = [if c.dockerfile != _|_ && c.dockerfile.do != _|_ {c.dockerfile.do}, c.do][0]
		let _shell = [if c.dockerfile != _|_ && c.dockerfile.shell != _|_ {c.dockerfile.shell}, c.shell][0]
		let _activated = [if execution != _|_ {execution}, if len(t.activate) > 0 {"\(t.activate) \(_do)"}, _do][0]

		// --- inject body assembly ---
		// Auto-emitted pre lines from secrets[].var sugar.
		//   var.contents: "VAR"     → export VAR="$(cat <path>)"
		//   var.path:     "/abs/p"  → guarded mkdir + cp <path> /abs/p
		// Both can be set on the same secret; emission order matches the
		// schema (contents first). Empty mounted secrets (compose env-
		// source unset → zero-byte file) skip placement so partial
		// configurations leave the canonical paths alone.
		let _varPres = [
			if _inject == null {[]},
			if _inject != null {list.Concat([
				for s in _inject.secrets if s.var != _|_ {
					let _path = [if s.target != _|_ {s.target}, "/run/secrets/\(s.id)"][0]
					[
						if s.var.contents != _|_ {"export \(s.var.contents)=\"$(cat \(_path))\""},
						if s.var.path != _|_ {"if [ -s \"\(_path)\" ]; then mkdir -p \"$(dirname \"\(s.var.path)\")\"; cp -p \"\(_path)\" \"\(s.var.path)\"; fi"},
					]
				},
			])},
		][0]
		let _defaultStepsList = [
			if _inject != null && _inject.defaultSteps != _|_ && _inject.defaultSteps != null {
				(#MapToList & {in: _inject.defaultSteps}).out
			},
			[],
		][0]
		let _injectSteps = [
			if _inject == null {[]},
			if _inject != null {[for s in _inject.steps {s}]},
		][0]
		let _allSteps = list.Concat([_defaultStepsList, _injectSteps])
		let _allPres = list.Concat([_varPres, [for st in _allSteps {st.pre}]])
		let _allPosts = [for st in _allSteps if st.post != _|_ {st.post}]

		// LIFO teardown.
		let _postsLifo = [for i, _ in _allPosts {_allPosts[len(_allPosts)-1-i]}]

		out: string
		out: [
			// inject is set → multi-line heredoc RUN. Mounts on the RUN
			// line; body is /bin/sh with set -e + setup + trap-LIFO-post
			// + activated cmd.
			if _inject != null {
				let _trap = [if len(_postsLifo) > 0 {"trap '\(strings.Join(_postsLifo, "; "))' EXIT"}, ""][0]
				let _bodyLines = list.Concat([
					["set -e"],
					_allPres,
					[if _trap != "" {_trap}],
					[_activated],
				])
				"RUN \(_prefix)<<BAYT_INJECT\n\(strings.Join(_bodyLines, "\n"))\nBAYT_INJECT"
			},
			// No inject → the shared shell-form rules.
			if _inject == null {
				(_runForm & {prefix: _prefix, shell: _shell, do: _activated}).out
			},
		][0]
	}

	// The Dockerfile frontend is the invoker's decision: bakes that
	// want an external frontend pass the BUILDKIT_SYNTAX build-arg and
	// the built-in frontend delegates to the named image; absent, the
	// built-in frontend runs. Keep it out of generation — a `# syntax=`
	// line here would force one frontend onto every engine's cache
	// chain. The frontend lowers the LLB that chain IDs hash, which is
	// why the CACHE_SCOPE producers carry a frontend dimension.

	// Helper: render the full Dockerfile body for one target.
	_renderDockerfile: {
		t: _
		// `from: null` → `FROM scratch AS <target>` with no
		// additional_contexts entry (Docker's parser-level keyword).
		// `from != null` → `FROM <name> AS <target>` with the
		// corresponding additional_contexts entry written below in
		// _service.
		_stage: [if t.dockerfile.finalCopy != _|_ if len(t.dockerfile.finalCopy) > 0 {"\(t.name)_build"}, t.name][0]
		_from: [
			if t.dockerfile.from == null {"FROM scratch AS \(_stage)"},
			"FROM \(t.dockerfile.from.name) AS \(_stage)",
		][0]
		_workdir: [
			if t.dockerfile.workdir != _|_ {t.dockerfile.workdir},
			if _argDir {_argWorkdir},
			if t.dir == "" {"/monorepo"},
			"/monorepo/\(t.dir)",
		][0]

		// Deps: COPY --from=<qualified-svc> --link ... resolves through
		// compose additional_contexts (see _service below). Iterates over
		// t.chainedDeps (structured {name, project, dir}) so
		// we uniformly handle same-project string deps AND cross-project
		// #target refs. Same-project deps need a dockerfile stage on the
		// other end (G._emit gate); cross-project deps assume their
		// service exists in the federated compose graph (bayt's compose
		// includes handle that).
		//
		// Per-glob COPY using the producer's outs.globs/exclude — what
		// flows is the dep's choice. No framework `--exclude`: if a
		// producer wants to expose `.task/bayt/<target>.hash` to
		// short-circuit consumer task chains, they include it in outs;
		// if not, they exclude it. Same model for same-project and
		// cross-project deps.
		//
		// COPY form: `--parents /monorepo/<depDir>/<glob> /`. With
		// --parents and a `/` destination, BuildKit places files at
		// their original absolute paths, so a producer file at
		// `/monorepo/<depDir>/build/libs/foo.jar` lands at the same
		// path in the consumer — a unified coordinate system.
		//
		// Empty outs → no COPY emitted. Producers that want to be
		// consumable cross-project must declare outs (or chain via
		// `dockerfile.from` for whole-state inheritance).
		//
		// Same-project chainedDeps pull only direct deps; cross-project
		// transitiveCrossDeps pulls the transitive set so a build target
		// chaining through same-project setup → workspace-root setup
		// brings the wsroot taskfile + manifest into this stage too
		// (needed for in-container task resolution of
		// `bayt:workspaceroot:bayt:setup`).
		//
		// FROM-chain dedup: when this target chains its FROM off another
		// bayt target (`dockerfile.from.ref`), the upstream's filesystem
		// — including its own COPY --from'd dep content — is inherited.
		// Re-COPY'ing those deps here is redundant AND inflates BuildKit's
		// frontend gRPC payload (each dep entry becomes a recursive
		// service: ref expansion in compose's additional_contexts). At
		// ~10 cross-project deps this overflows BuildKit's 4 MB grpc
		// max_recv_msg_size. _inheritedDepKeys is the set of dep keys
		// the upstream already provides; we filter them out of both
		// _depCopies (here) and _depEntries (in _service below).
		// FROM-scratch targets skip auto cross-stage COPYs. By
		// definition, a scratch image is a packaging stage — the
		// runtime artifact has already encoded everything via the
		// upstream chain (build → ... → releaseLayers → release).
		// Auto-COPY'ing transitive cross-deps' source/build trees
		// into a scratch deployable is just bloat. Cross-stage COPYs
		// the leaf actually needs (e.g. layers from a sibling target)
		// go in `dockerfile.epilogue` explicitly. additional_contexts
		// wiring still flows through deps so bake can resolve those
		// epilogue COPYs' --from refs.
		// Per-dep COPY (one per dep), with all of that dep's outs.globs
		// joined into a single --parents argument list. Per-dep
		// splitting is intentional — it keeps cache granularity across
		// deps so editing dep A's outputs doesn't invalidate the layer
		// carrying dep B. Per-glob splitting *within* a dep added no
		// granularity (the --from and --exclude are constant per dep
		// and any glob's content change re-pulls the same dep stage's
		// state anyway), so we emit one line per dep.
		//
		// Same-project chainedDeps and cross-project transitiveCrossDeps
		// have different filter rules (dir match + G._emit gate for
		// same-project) but share the COPY line shape, so a single
		// line-render closure keeps both branches honest.
		let _depCopyLine = {
			d:   _
			out: string
			// Ref shape → COPY shape dispatch:
			//
			//   `:x:bayt` (scaffolding synth) — BULK COPY /monorepo /monorepo
			//     from the `<x>_bayt` scratch synth: x's scaffolding fileset
			//     plus its chained transitive scaffolding (each dep's `_bayt`
			//     carries its own chain — see _renderSyntheticBaytT).
			//
			//   `:foo` (plain target ref) — BULK COPY of the dep's project
			//     workdir (/monorepo/<dep.dir>). Mental model: "give me what
			//     this build produced." Consumers needing just the declared
			//     interface opt into `:foo:outs` (or `:foo:srcs`).
			//
			//   `:foo:srcs` / `:foo:outs` (synth) — per-glob filter using
			//     the synth's outs.globs/exclude. The synth itself is a
			//     scratch stage that only carries the filtered fileset.
			// A root project spells no segment: `/monorepo/./x` under --parents
			// pivots at `/./` and lands the file at `/x`.
			let _own = _argDir && d.project == _project.name
			let _dp = [if _own {_argPrefix}, if d.dir != "" if d.dir != "." {"\(d.dir)/"}, ""][0]
			let _bulkDest = [if _own {_argWorkdir}, if d.dir != "" {"/monorepo/\(d.dir)"}, "/monorepo"][0]
			let _isSynth = strings.HasSuffix(d.name, "_srcs") || strings.HasSuffix(d.name, "_outs")
			let _excludeTail = strings.Join([for e in d.outs.exclude {"--exclude=\(e)"}], " ")
			let _excludeJ = [if len(d.outs.exclude) > 0 {" \(_excludeTail)"}, ""][0]
			let _globPaths = strings.Join([for g in d.outs.globs {"/monorepo/\(_dp)\(g)"}], " ")
			out: [
				// Scaffolding synth — bulk tree copy: the `<x>_bayt` stage
				// is the closure's scaffolding at canonical paths.
				if strings.HasSuffix(d.name, "_bayt") {
					"COPY --from=\(d.project)-\(d.name) --link /monorepo /monorepo"
				},
				if !_isSynth && d.name != "bayt" {
					"COPY --from=\(d.project)-\(d.name) --link \(_bulkDest) \(_bulkDest)"
				},
				"COPY --from=\(d.project)-\(d.name)\(_excludeJ) --parents \(_globPaths) /",
			][0]
		}
		let _emitForDep = {
			d:   _
			out: bool
			out: !list.Contains(_inheritedDepKeys, "\(d.project)-\(d.name)") &&
				(_depEdge & {"d": d}).copy
		}
		_depCopies: [
			if t.dockerfile.from != null
			for d in (_targetDeps & {"t": t}).out
			if (_emitForDep & {"d": d}).out {
				(_depCopyLine & {"d": d}).out
			},
		]

		_inheritedDepKeys: (_inheritedDepKeysFn & {"t": t}).out

		// `--parents` preserves source path
		// structure in the destination. Without it we'd have to emit
		// `COPY src/**/*.kt ./src/**/*.kt` — the glob in the
		// destination breaks BuildKit ("lstat /src: no such file") and
		// even when it doesn't, empty glob matches can fail. With
		// --parents we emit `COPY --parents src/**/*.kt ./` and
		// BuildKit places matched files at their original paths while
		// gracefully handling zero-match globs (e.g. libstoml has no
		// *.java files — glob matches nothing, COPY succeeds silently).
		//
		// Srcs must stay inside the project dir (no `../` escapes).
		// Files that live at the monorepo root belong to a workspace-
		// root project — declare it as a target there and add a
		// cross-project dep instead of reaching across with `..`.
		_srcCopies: [
			if len(t.srcs.globs) > 0 {
				(_copyParents & {srcs: t.srcs.globs, excludes: t.srcs.exclude}).out
			},
		]

		_envs: [
			for k, v in t.env {"ENV \(k)=\(v)"},
		]

		// Multi-arch platform download stages: emit `FROM scratch AS _add_<t>_<i>_<arch>`
		// stages followed by `FROM _add_<t>_<i>_$TARGETARCH AS _add_<t>_<i>` so BuildKit
		// handles multi-arch binary fetching and unpacking with zero cross-build emulation.
		_multiArchAddStages: list.FlattenN([
			for i, a in t.dockerfile.add if a.platforms != _|_ {
				let _unpack = [if a.unpack != _|_ && a.unpack {" --unpack=true"}, ""][0]
				list.Concat([
					[for aArch, p in a.platforms {
						let _arch = strings.TrimPrefix(aArch, "linux-")
						let _pchk = [if p.checksum != _|_ {p.checksum}, if p.sha256 != _|_ {"sha256:\(p.sha256)"}, ""][0]
						let _dest = [if a.unpack != _|_ && a.unpack {"/"}, "/\(path.Base(a.dest))"][0]
						"FROM scratch AS fetch_\(t.name)_\(i)_\(_arch)\nADD --checksum=\(_pchk)\(_unpack) \(p.url) \(_dest)"
					}],
					[
						"FROM fetch_\(t.name)_\(i)_$TARGETARCH AS fetch_\(t.name)_\(i)",
					],
				])
			},
		], 1)

		// dockerfile.add — pinned ADD stanzas (see #dockerfile.#add).
		// `--unpack` emitted only when set, so unset keeps ADD's default
		// (local tar extracts, remote never).
		_addLines: [
			for i, a in t.dockerfile.add {
				let _unpack = [if a.unpack != _|_ {" --unpack=\(a.unpack)"}, ""][0]
				let _chk = [if a.checksum != _|_ {a.checksum}, if a.sha256 != _|_ {"sha256:\(a.sha256)"}, ""][0]
				[
					if a.platforms != _|_ {
						let _fromPath = [
							if a.src != _|_ {a.src},
							if a.unpack != _|_ && a.unpack && strings.HasSuffix(a.dest, "/") {"/"},
							if a.unpack != _|_ && a.unpack {"/\(path.Base(a.dest))"},
							"/\(path.Base(a.dest))",
						][0]
						"COPY --from=fetch_\(t.name)_\(i) \(_fromPath) \(a.dest)"
					},
					if a.url != _|_ {"ADD --checksum=\(_chk)\(_unpack) \(a.url) \(a.dest)"},
					if a.src != _|_ {"ADD\(_unpack) \(a.src) \(a.dest)"},
				][0]
			},
		]

		// Always-on per-target taskfile+manifest publish: every emitted
		// Dockerfile stage carries its own .bayt/Taskfile.<n>.yaml +
		// .bayt/bayt.<n>.json + the .bayt/Taskfile{,.bayt}.yml roots.
		// Cheap (tiny files, --link), and cross-project incremental
		// consumers need the dep's taskfiles + manifest in-container —
		// the consumer's `COPY --from=<dep>-<n> --link
		// /monorepo/<dep.dir>/. ...` in _depCopies above brings the dep
		// stage's full workdir in, including these files at their
		// canonical paths.
		//
		// .bayt/Taskfile.yml is the in-container launch point (the
		// user-authored project-root Taskfile.yml is never COPY'd).
		// The .bayt/* sources land in one COPY: they're emitted
		// together by a single generate.nu pass, so per-file
		// granularity provides no realistic cache benefit (and the
		// immediately-following RUN layer invalidates on any FS change
		// either way). init.gradle.kts exists only for gradle-stack
		// projects (projectManifest.gradleInit).
		//
		// Per-target Taskfile.<n>.yaml is conditional: gen_taskfile only
		// emits it when t.taskfile != _|_ (e.g. sayt.launch defines no
		// taskfile fragment). COPY'ing a missing file would fail the
		// build at the COPY layer.
		_selfTaskfileSources: [
			".bayt/Taskfile.yml",
			".bayt/Taskfile.bayt.yml",
			if t.taskfile != _|_ {".bayt/Taskfile.\(t.name).yaml"},
			".bayt/bayt.\(t.name).json",
			if _manifest.projectManifest.gradleInit {".bayt/init.gradle.kts"},
		]
		_selfTaskfileCopies: [
			"COPY \(strings.Join(_selfTaskfileSources, " ")) ./.bayt/",
		]

		_incrementalCopies: list.Concat([
			if t.dockerfile.incremental {[
				for d in t.transitiveDeps if _manifest.files[d] != _|_ {
					"COPY .bayt/Taskfile.\(d).yaml .bayt/bayt.\(d).json ./.bayt/"
				},
			]},
			if !t.dockerfile.incremental {[]},
		])

		_dockerCmds: [for c in t.cmds if [if c.dockerfile != _|_ {c.dockerfile != null}, true][0] {c}]

		// Mounts collected from target level + every cmd in the rulemap.
		// Incremental mode runs all cmds through `task`, so its single
		// RUN must carry every mount any cmd needs (gradle cache, pnpm
		// store, secret mounts). Direct mode has one RUN per cmd with
		// only that cmd's mounts.
		_targetMountStrs: [for m in t.dockerfile.mounts {(_mount & {"m": m, project: t.project, name: t.name}).out}]
		_cmdMountStrs: [
			for c in _dockerCmds
			if c.dockerfile != _|_ if c.dockerfile.mounts != _|_
			for m in c.dockerfile.mounts {
				(_mount & {"m": m, project: t.project, name: t.name}).out
			},
		]

		// Incremental: single RUN wrapping `task bayt:<n>`, target mounts
		// + every cmd's mounts unioned (one RUN, all chained cmds).
		// Non-incremental: one COPY+RUN block per cmd, each carrying
		// only that cmd's mounts and its own srcs. Layering per cmd
		// keeps cmd A's RUN cached when only cmd B's inputs change.
		// Target.srcs lands upfront in _srcCopies as the shared baseline.

		// Persistent per-target cache slot for cache.nu's content-
		// addressable task store. Cross-project / cross-build reuse
		// goes through cache.nu's network backends
		// (`BAYT_CACHE_URL` / `BAYT_CACHE_REGISTRY`).
		_baytCacheMount:    {type: "cache", target: "/root/.cache/bayt"}
		_baytCacheMountStr: (_mount & {m: _baytCacheMount, project: t.project, name: t.name}).out

		_injectedCommands: [for c in _dockerCmds if c.dockerfile != _|_ if c.dockerfile.inject != _|_ {c.name}]
		_incrementalExecution: [
			if t.dockerfile.incremental if len(_injectedCommands) > 0 && len(t.cmds) != 1 {error("incremental RUN injection requires a single task command")},
			for c in t.cmds if t.dockerfile.incremental if c.do == _|_ {error("incremental RUN requires a host task command")},
			for c in t.cmds if t.dockerfile.incremental if c.dockerfile != _|_ if c.dockerfile == null {error("incremental RUN cannot skip a task with dockerfile: null")},
			for c in _dockerCmds if t.dockerfile.incremental if c.dockerfile != _|_ if c.dockerfile.do != _|_ if c.do != c.dockerfile.do {error("incremental RUN cannot replace a task with dockerfile.do")},
			for c in _dockerCmds if t.dockerfile.incremental if c.dockerfile != _|_ if c.dockerfile.shell != _|_ if c.shell != c.dockerfile.shell {error("incremental RUN cannot replace a task shell")},
			true,
		][0]

		_runs: list.Concat([
			if t.dockerfile.incremental && _incrementalExecution {
				let _allMounts = (_uniqStrings & {in: list.Concat([[_baytCacheMountStr], _targetMountStrs, _cmdMountStrs])}).out
				let _mountStr = [if len(_allMounts) > 0 {strings.Join(_allMounts, " ") + " "}, ""][0]
				if len(t.cmds) == 1 {
					[(_runLine & {
						"t":         t
						"c":         t.cmds[0]
						extraMounts: [_baytCacheMountStr]
						execution:   "task -t .bayt/Taskfile.yml bayt:\(t.name)"
					}).out]
				}
				if len(t.cmds) != 1 {
					["RUN \(_mountStr)[\"task\", \"-t\", \".bayt/Taskfile.yml\", \"bayt:\(t.name)\"]"]
				}
			},
			if !t.dockerfile.incremental {[]},
			if !t.dockerfile.incremental {
				// gen_bayt.cue unions target.srcs into each cmd's
				// srcs.globs for fingerprint.nu's stamp logic. Here in
				// the Dockerfile path target.srcs already landed in
				// _srcCopies — subtract via list.Contains to recover
				// the cmd's own contribution. Same shape for exclude.
				// Empty cmd-only globs → no COPY emitted, RUN only.
				// list.FlattenN(_, 1) flattens the per-cmd
				// [optional-COPY, RUN] sublists into one flat list.
				list.FlattenN([
					for c in _dockerCmds {
						let _cmdOnlyGlobs = [for g in c.srcs.globs if !list.Contains(t.srcs.globs, g) {g}]
						let _cmdOnlyExclude = [for e in c.srcs.exclude if !list.Contains(t.srcs.exclude, e) {e}]
						let _cCopy = [
							if len(_cmdOnlyGlobs) > 0 {
								(_copyParents & {srcs: _cmdOnlyGlobs, excludes: _cmdOnlyExclude}).out
							},
						]
						list.Concat([_cCopy, [(_runLine & {"t": t, "c": c}).out]])
					},
				], 1)
			},
			if t.dockerfile.incremental {[]},
		])

		let _sugarPorts = [if t.expose != _|_ for _, e in t.expose if !list.Contains(t.dockerfile.expose, e.port) {e.port}]
		_exposes: [
			for p in list.Concat([t.dockerfile.expose, _sugarPorts]) {"EXPOSE \(p)"},
		]

		// ENTRYPOINT — three-form schema (null | list | string). Type-
		// discriminate via `& <type>` unification, then narrow into a
		// concrete value with the disjunction-default pattern so `len()`
		// is safe regardless of which branch fires (CUE eager-evaluates
		// the if-body, so naked `len(t.dockerfile.entrypoint)` errors
		// when entrypoint is null even with a guarded if).
		// null / "" / [] all emit no instruction; non-empty string emits
		// shell form, non-empty list emits exec form, each argument a JSON
		// string (_execArg).
		let _ep = t.dockerfile.entrypoint
		let _epStr = [
			if _ep != null && (_ep & string) != _|_ {_ep},
			"",
		][0]
		let _epList = [
			if _ep != null && (_ep & [...string]) != _|_ && (_ep & string) == _|_ {_ep},
			[],
		][0]
		let _hasComposeCmd = [
			if t.compose != _|_ if t.compose.command != _|_ if t.compose.command != null {
				json.Marshal(t.compose.command) != "\"\"" && json.Marshal(t.compose.command) != "[]"
			},
			false,
		][0]
		let _hasComposeEp = [
			if t.compose != _|_ if t.compose.entrypoint != _|_ if t.compose.entrypoint != null {
				json.Marshal(t.compose.entrypoint) != "\"\"" && json.Marshal(t.compose.entrypoint) != "[]"
			},
			false,
		][0]
		let _epSugarEnabled = [
			if t.entrypoint == _|_ {false},
			if t.entrypoint != _|_ if t.entrypoint.dockerfile != _|_ if t.entrypoint.dockerfile == null {false},
			len(_epStr) == 0 && len(_epList) == 0 && len(_cmStr) == 0 && len(_cmList) == 0 && !_hasComposeCmd && !_hasComposeEp,
		][0]
		let _sugarArgv = [if _epSugarEnabled {(_containerArgv & {"t": t}).out}, []][0]
		_entrypoint: [
			if len(_epStr) > 0 {
				"ENTRYPOINT \(_epStr)"
			},
			if len(_epList) > 0 {
				let quoted = [for a in _epList {(_execArg & {in: a}).out}]
				"ENTRYPOINT [\(strings.Join(quoted, ", "))]"
			},
			if t.entrypoint != _|_ if t.entrypoint.windows != _|_ || t.entrypoint.linux != _|_ || t.entrypoint.darwin != _|_ {
				error("\(t.name): an entrypoint carries no windows/linux/darwin variants: a container selects none, and process-compose cannot")
			},
			// The entrypoint sugar is the base; an explicit dockerfile.entrypoint,
			// dockerfile.cmd, compose.entrypoint, compose.command, or
			// entrypoint.dockerfile: null overrides it.
			if _epSugarEnabled {
				"ENTRYPOINT \(json.Marshal(_sugarArgv))"
			},
		]

		// CMD — three-form schema mirroring _entrypoint above. Pure
		// pass-through; Docker handles the ENTRYPOINT/CMD combination
		// per its standard semantics.
		let _cm = t.dockerfile.cmd
		let _cmStr = [
			if _cm != null && (_cm & string) != _|_ {_cm},
			"",
		][0]
		let _cmList = [
			if _cm != null && (_cm & [...string]) != _|_ && (_cm & string) == _|_ {_cm},
			[],
		][0]

		// Prepend the project's activate tokens (e.g. `mise x --`) to
		// the CMD so the launch container's PATH carries the same
		// toolchain wrap that build-time RUNs already get. Same shape
		// for both forms: shell-form gets a string prefix, exec-form
		// gets activate split into argv tokens. Empty activate → no
		// prefix, no extra tokens.
		let _activatePrefix = [
			if len(t.activate) > 0 {"\(t.activate) "},
			"",
		][0]
		let _activateTokens = [
			if len(t.activate) > 0 {[for tk in strings.Split(t.activate, " ") if tk != "" {tk}]},
			[],
		][0]
		_cmdLine: [
			if len(_cmStr) > 0 {
				"CMD \(_activatePrefix)\(_cmStr)"
			},
			if len(_cmList) > 0 {
				let _activated = list.Concat([_activateTokens, _cmList])
				let quoted = [for a in _activated {(_execArg & {in: a}).out}]
				"CMD [\(strings.Join(quoted, ", "))]"
			},
		]

		// Layer ordering: for incremental targets the RUN is
		// `task -t .bayt/Taskfile.yml bayt:<n>`, which needs .bayt/
		// state + bayt-runtime present BEFORE the RUN to resolve
		// the task graph — so _selfTaskfileCopies + _incrementalCopies
		// go before _runs. For non-incremental targets the RUN only
		// needs srcs (+ upstream deps); the .bayt/ files are
		// published only for cross-project consumers, so emit them
		// AFTER the RUN. Net: .bayt regen (Taskfile/target json
		// rewrites) doesn't invalidate non-incremental install RUNs.
		_preRun: list.Concat([
			[if t.dockerfile.incremental {list.Concat([_selfTaskfileCopies, _incrementalCopies])}, []][0],
		])
		_postRun: [if !t.dockerfile.incremental {_selfTaskfileCopies}, []][0]

		// Structured COPY directives from t.dockerfile.copy. Each entry
		// renders to one COPY line (see package-level _copyLine). For
		// from-COPYs, the alias is computed from the entry: external uses
		// from.name directly; internal uses the bayt target's qualified
		// name (matching deps' aliasing).
		_copyLines: [
			for c in t.dockerfile.copy {
				(_copyLine & {"c": c}).out
			},
		]

		// Structured HEALTHCHECK directive from t.dockerfile.healthcheck.
		// `test` follows compose-spec prefix convention:
		//   ["NONE"]                       → HEALTHCHECK NONE (disable)
		//   ["CMD", arg, arg, ...]         → exec form, JSON array
		//   ["CMD-SHELL", "shell string"]  → shell form, raw string
		// Nested guard: outer `if != null` keeps `.test` access in a
		// scope where healthcheck is guaranteed struct. CUE's `&&` does
		// not short-circuit, so we can't gate `.test[0]` on the same
		// `if` line as the null check.
		_healthcheckLine: [
			if t.dockerfile.healthcheck == null {[]},
			if t.dockerfile.healthcheck != null {
				let hc = t.dockerfile.healthcheck
				[
					if hc.test[0] == "NONE" {["HEALTHCHECK NONE"]},
					if hc.test[0] != "NONE" {
						let _interval = [if hc.interval != _|_ {"--interval=\(hc.interval) "}, ""][0]
						let _timeout = [if hc.timeout != _|_ {"--timeout=\(hc.timeout) "}, ""][0]
						let _retries = [if hc.retries != _|_ {"--retries=\(hc.retries) "}, ""][0]
						let _start_period = [if hc.start_period != _|_ {"--start-period=\(hc.start_period) "}, ""][0]
						let _cmd = [
							if hc.test[0] == "CMD" {json.Marshal(hc.test[1:])},
							if hc.test[0] == "CMD-SHELL" {hc.test[1]},
						][0]
						["HEALTHCHECK \(_interval)\(_timeout)\(_retries)\(_start_period)CMD \(_cmd)"]
					},
				][0]
			},
		][0]

		_userLine: [
			if (t.dockerfile.user & string) != _|_ {["USER \(t.dockerfile.user)"]},
			if (t.dockerfile.user & {uid: int}) != _|_ {["USER \(t.dockerfile.user.uid):\(t.dockerfile.user.gid)"]},
			[],
		][0]

		// Ordered by volatility: repo-derived instructions emit below the
		// preamble, so a source edit does not re-key what sits above it.
		// `copy` is below because its ref arm and its in-context form are
		// both repo-derived; a pinned COPY that a preamble RUN depends on
		// belongs in the preamble's own copy arm. How far the guarantee
		// actually reaches is on #dockerfile.preamble.
		_lines: list.Concat([
			_multiArchAddStages,
			[
				_from,
				for a in _dirArg {a},
				for l in (_workdirLines & {wd: _workdir}).out {l},
				for p in t.dockerfile.preamble {p},
				for l in _addLines {l},
				for p in _copyLines {p},
				for l in _depCopies {l},
				for l in _srcCopies {l},
				for l in _preRun {l},
				for l in _envs {l},
				for l in _runs {l},
				for l in _postRun {l},
				for l in _exposes {l},
				for l in _entrypoint {l},
				for l in _cmdLine {l},
				for l in t.dockerfile.epilogue for x in [
					if (l & string) != _|_ {l},
					if (l & string) == _|_ {strings.Join(list.Concat([["COPY"], l.srcs, ["./"]]), " ")},
				] {x},
				for l in _userLine {l},
				for l in _healthcheckLine {l},
			],
			[if t.dockerfile.finalCopy != _|_ if len(t.dockerfile.finalCopy) > 0 {"FROM scratch AS \(t.name)"}, if t.dockerfile.finalCopy != _|_ for p in t.dockerfile.finalCopy {"COPY --from=\(_stage) \(p) \(p)"}, if t.dockerfile.finalCopy != _|_ if len(t.dockerfile.finalCopy) > 0 {"USER 65534:65534"}],
		])
		out: string
		out: strings.Join(_lines, "\n") + "\n"
	}

	// =========================================================================
	// Synthetic-stage renderers (FROM-scratch packaging images for the
	// `:foo:srcs` / `:foo:outs` / `:foo:bayt` ref views).
	//
	// Each renderer emits a small Dockerfile body. WORKDIR is set to the
	// project workdir for COPY --parents consistency with the existing
	// _srcCopies emission; absolute-path COPYs ignore WORKDIR anyway.
	// =========================================================================

	// Stage WORKDIR for a project. Mirrors _renderDockerfile's _workdir
	// rule: dir=="" → /monorepo (workspaceroot); else /monorepo/<dir>.
	_syntheticWorkdir: {
		dir: string
		out: string
		out: [
			if _argDir {_argWorkdir},
			if dir == "" {"/monorepo"},
			"/monorepo/\(dir)",
		][0]
	}

	// A chainedDeps entry's key: its bare name in this project, the
	// `<project>:<name>` ref into depManifests across projects. Edges
	// read per-dep facts from the key-indexed flag sets below: binding a
	// dep's whole manifest per edge copies it per edge.
	_depKey: {
		d:   _
		out: [if d.project == _project.name {d.name}, "\(d.project):\(d.name)"][0]
	}

	// Deps whose `COPY --from=<dep>_srcs` stage exists. A cross manifest
	// may lack `emitsSrcs` (stale on-disk regen); that reads as false.
	_depsWithSrcs: {
		for n, f in _manifest.files if f.emitsSrcs {(n): true}
		for r, f in _depManifests if f.emitsSrcs != _|_ if f.emitsSrcs {(r): true}
	}
	_depsWithDockerfile: {
		for n, f in _manifest.files if f.dockerfile != _|_ if [if f.buildless != _|_ {!f.buildless}, true][0] {(n): true}
		for r, f in _depManifests if f.dockerfile != _|_ if [if f.buildless != _|_ {!f.buildless}, true][0] {(r): true}
	}

	// A target's `_srcs`-bearing chained deps: same filter feeds the
	// Dockerfile COPY (_renderSyntheticSrcs) and the compose
	// additional_contexts (_syntheticSrcsService), so it lives here once.
	// Skips `:x:bayt` (scaffolding synths have no `_srcs` variant) and deps
	// whose manifest doesn't emit `_srcs`.
	_srcsChainDeps: {
		t:   _
		out: [...]
		out: [for d in t.chainedDeps if d.name != "bayt" if _depsWithSrcs[(_depKey & {"d": d}).out] != _|_ {d}]
	}

	// _clampFlatten — the shared synthetic-image skeleton. A busybox `_ctxs`
	// stage runs `bodyLines` to assemble the host-COPY'd subtree, normalises its
	// mtimes to SOURCE_DATE_EPOCH, then flattens into `FROM scratch AS stage`
	// so the synthetic has a stable digest for service-graph dedup (an inline
	// normalise can't — the COPY layers still float). See
	// docs/bayt-synthetic-digest-investigation.md.
	//
	// `depLines` (the chained deps' `COPY --from=<dep> /monorepo /monorepo`)
	// land in the flattened stage, after the clamp, not in `_ctxs`: their
	// content is already at EPOCH, and a RUN's cache key covers every layer
	// beneath it, so a dep COPY'd before the clamp re-ran it (and every
	// consumer's, down the chain) whenever any ancestor changed, though the
	// walk never reads dep content. After the clamp, a dep change re-runs
	// only the COPYs; the RUN stays cached. Own files still sit beneath the
	// deps, as when both were COPY'd into `_ctxs`.
	//
	// `find` is scoped to `workdir`, the only subtree that floats. Ancestor
	// dirs above workdir float too (buildkit stamps implicitly-created dirs at
	// build time) but sit outside the scoped walk, so they are clamped
	// explicitly.
	// `BAYT_CLAMP=0` skips the clamp to measure its cost (the digest then floats).
	_clampFlatten: {
		ctxsStage: string
		stage:     string
		workdir:   string
		bodyLines: [...string]
		depLines:  *[] | [...string]
		// Copy `workdir` into the RUN's own upper layer before clamping source
		// and scaffolding trees (`_srcs` / `_bayt`), moving any xattr-bearing
		// files into place directly so multiline/binary attributes survive
		// byte-for-byte. Disabled on `_outs`, whose container-built artifacts
		// may also carry non-`user.*` attributes such as `security.capability`.
		copyUp: *true | bool
		out:    string

		// Normalize static dot-root (`/monorepo/.`, `/monorepo/./`) to
		// `/monorepo`: BusyBox `rm -rf` refuses a trailing `/.` segment.
		_cleanWd: [if _argDir {workdir}, path.Clean(workdir, path.Unix)][0]

		// Strict ancestor dirs of _cleanWd: "/monorepo/a/b" →
		// ["/monorepo", "/monorepo/a"]; empty when _cleanWd is /monorepo.
		_wdSegs:    strings.Split(_cleanWd, "/")
		_ancestors: [for i, _ in _wdSegs if i >= 2 {strings.Join(list.Slice(_wdSegs, 0, i), "/")}]

		_epoch: "@${SOURCE_DATE_EPOCH:-0}"
		// Touching a lower-layer file in place triggers a per-file overlayfs
		// copy-up + fsync (25-105s for ~5.6k files on network block storage vs
		// <1s in the upper layer). Scoping the copy to `_cleanWd` leaves
		// chained-dep subtrees outside `_cleanWd` untouched so symlinks they
		// carry keep their already-clamped mtimes. If any entry in `workdir`
		// carries `user.*` xattrs (`[ -s /.bayt-clamp/x ]`), skip `cp -a` so
		// file and directory xattrs survive clamping in place byte-for-byte.
		_copyUp: [
			if _argDir {"{ w=$(pwd); mkdir -p /.bayt-clamp && find \"$w\" -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a \"$w\" /.bayt-clamp/w && rm -rf \"$w\" && mv /.bayt-clamp/w \"$w\"; fi && rm -rf /.bayt-clamp; }"},
			"mkdir -p /.bayt-clamp && find \(_cleanWd) -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a \(_cleanWd) /.bayt-clamp/w && rm -rf \(_cleanWd) && mv /.bayt-clamp/w \(_cleanWd); fi && rm -rf /.bayt-clamp",
		][0]
		_clamp: strings.Join(list.Concat([
			[if copyUp {_copyUp}],
			["find \(_cleanWd) -exec touch -hd \(_epoch) {} +"],
			[if _argDir {"{ d=$(dirname \(workdir)); while [ \"$d\" != / ]; do touch -hd \(_epoch) \"$d\" || exit; d=$(dirname \"$d\"); done; }"}],
			[if !_argDir if len(_ancestors) > 0 {"touch -hd \(_epoch) \(strings.Join(_ancestors, " "))"}],
		]), " && ")

		out: strings.Join(list.Concat([
			["FROM \(lock.images.busybox) AS \(ctxsStage)"], _dirArg, (_workdirLines & {wd: workdir}).out,
			bodyLines,
			[
				"ARG SOURCE_DATE_EPOCH",
				"ARG BAYT_CLAMP=1",
				"RUN if [ \"${BAYT_CLAMP:-1}\" != 0 ]; then \(_clamp); fi",
				"USER 65534:65534",
				"FROM scratch AS \(stage)",
				"COPY --from=\(ctxsStage) /monorepo /monorepo",
			],
			depLines,
			["USER 65534:65534"],
		]), "\n") + "\n"
	}

	// Render T_srcs body: COPY srcs from host + a chained
	// `COPY --from=<dep>_srcs /monorepo /monorepo` per direct dep that
	// itself has a _srcs image (transitive content flows because each
	// dep's _srcs already contains its own transitive chain). Both
	// same- and cross-project deps participate.
	_renderSyntheticSrcs: {
		t: _
		let _t = t
		_workdir: (_syntheticWorkdir & {dir: _t.dir}).out
		_stage:   "\(_t.name)_srcs"
		// Shared (not project-qualified) on purpose: per-project ctxs names
		// destabilise the outer bake cache key on deep graphs. See
		// docs/bayt-synthetic-digest-investigation.md.
		_ctxsStage: "\(_t.name)_ctxs"
		// Each cmd's srcs already hold the target's (see gen_bayt's _ownSrcGlobs).
		_globs: (_uniqStrings & {in: list.Concat([
			_t.srcs.globs,
			for c in _t.cmds if [if c.dockerfile != _|_ {c.dockerfile != null}, true][0] {c.srcs.globs},
			if _t.dockerfile != _|_ for l in _t.dockerfile.epilogue if (l & string) == _|_ {l.srcs},
		])}).out
		_srcCopy: [
			if len(_globs) > 0 {
				(_copyParents & {srcs: _globs, excludes: _t.srcs.exclude}).out
			},
		]
		// Non-link: a `--link` cross-stage copy re-synthesises the dest
		// parent chain.
		_depCopies: [
			for d in (_srcsChainDeps & {"t": _t}).out {
				"COPY --from=\(d.project)-\(d.name)_srcs /monorepo /monorepo"
			},
		]
		out: (_clampFlatten & {
			ctxsStage: _ctxsStage
			stage:     _stage
			workdir:   _workdir
			bodyLines: _srcCopy
			depLines:  _depCopies
		}).out
	}

	// Render T_outs body: COPY --from=T <outs.globs> (leaf only, no
	// transitive walk; T's outs come from T's build stage via the
	// additional_contexts wired in the compose service below). Unclamped,
	// the digest floats per build even with the producing stage cache-hit
	// (guarded by d9_outs_clamp).
	_renderSyntheticOuts: {
		t:             _
		_workdir:      (_syntheticWorkdir & {dir: t.dir}).out
		_stage:        "\(t.name)_outs"
		_ctxsStage:    "\(t.name)_outs_ctxs"
		_excludeFlags: [for e in t.outs.exclude {"--exclude=\(e)"}]
		_excludeJoin:  [if len(_excludeFlags) > 0 {" \(strings.Join(_excludeFlags, " "))"}, ""][0]
		_dirPath:      [if _argDir {_argPrefix}, if t.dir != "" if t.dir != "." {"\(t.dir)/"}, ""][0]
		_outsPaths:    strings.Join([for g in t.outs.globs {"/monorepo/\(_dirPath)\(g)"}], " ")
		_copy: [
			if len(t.outs.globs) > 0 {
				"COPY --from=\(t.project)-\(t.name)\(_excludeJoin) --parents \(_outsPaths) /"
			},
		]
		out: (_clampFlatten & {
			ctxsStage: _ctxsStage
			stage:     _stage
			workdir:   _workdir
			bodyLines: _copy
			copyUp:    false
		}).out
	}

	// Chain targets for a `<n>_bayt` synthetic: every dep entry,
	// mapped to its PARENT's `_bayt` service (a `:build:srcs` dep
	// needs build's scaffolding) and deduped. Emission gate: same-project
	// via _allEmit, cross via _depsWithDockerfile.
	_baytChain: {
		t:   _
		out: [...string]
		let _entries = list.Concat([
			[for d in t.chainedDeps {d}],
			[for d in t.transitiveCrossDeps {d}],
		])
		let _mapped = [
			for d in _entries
			if d.name != "bayt"
			let _isSynth = strings.HasSuffix(d.name, "_srcs") || strings.HasSuffix(d.name, "_outs") || strings.HasSuffix(d.name, "_bayt")
			let _p = [
				if strings.HasSuffix(d.name, "_srcs") {strings.TrimSuffix(d.name, "_srcs")},
				if strings.HasSuffix(d.name, "_outs") {strings.TrimSuffix(d.name, "_outs")},
				if strings.HasSuffix(d.name, "_bayt") {strings.TrimSuffix(d.name, "_bayt")},
				d.name,
			][0]
			let _ok = [
				if _isSynth {true},
				if d.dir == _project.dir {_dockerfileEmit[d.name] != _|_},
				_depsWithDockerfile[(_depKey & {"d": d}).out] != _|_,
			][0]
			if _ok {"\(d.project)-\(_p)_bayt"},
		]
		out: (_uniqStrings & {in: _mapped}).out
	}

	// Render T_bayt: busybox `_ctxs` stage COPYing and clamping T's scaffolding
	// fileset (gen_bayt._baytScaffold), flattened into `FROM scratch` with one
	// bulk COPY per chain dep's `_bayt` landed after the clamp. Each dep's `_bayt`
	// carries its own chain, so a consumer gets the transitive scaffolding
	// closure in one COPY — and nothing from sibling targets, so their
	// definition churn never invalidates a consumer layer. Guarded by D9/D10.
	_renderSyntheticBaytT: {
		t: _
		let _t = t
		_n:         _t.name
		_workdir:   (_syntheticWorkdir & {dir: _t.dir}).out
		_stage:     "\(_n)_bayt"
		_ctxsStage: "\(_n)_bayt_ctxs"
		_files:     _t.synthetics.bayt.outs.globs
		_chain:     (_baytChain & {"t": _t}).out
		out: (_clampFlatten & {
			ctxsStage: _ctxsStage
			stage:     _stage
			workdir:   _workdir
			bodyLines: ["COPY --parents \(strings.Join(_files, " ")) ./"]
			depLines:  [for e in _chain {"COPY --from=\(e) /monorepo /monorepo"}]
		}).out
	}

	// Per-target Dockerfile bodies. A target's `<n>_srcs`/`<n>_outs`/
	// `<n>_bayt` are appended as extra `FROM` stages in Dockerfile.<n>
	// (compose services point distinct `target:` at them). Plain
	// concatenation is valid only because no `# syntax=` line is
	// emitted (see above) — don't add one.
	dockerfiles: {
		for n, t in _dockerfileEmit {
			(n): (_renderDockerfile & {"t": t}).out +
				[if t.emitsSrcs {"\n" + (_renderSyntheticSrcs & {"t": t}).out}, ""][0] +
				[if len(t.outs.globs) > 0 {"\n" + (_renderSyntheticOuts & {"t": t}).out}, ""][0] +
				"\n" + (_renderSyntheticBaytT & {"t": t}).out
		}
	}

	// A dependency waited on for health is one the dependent is bound to:
	// recreated inside the `up` that recreates it, so `--wait` waits on the
	// dependent's new health rather than the health it had. An explicit
	// `restart` on the entry wins.
	_restartOnHealthy: {
		in: {[string]: _}
		let _in = in
		out: {
			for k, v in _in {
				// Nested guards, not `&&` (CUE doesn't short-circuit).
				(k): [
					if v.condition != _|_ if v.condition == "service_healthy" if v.restart == _|_ {v & {restart: true}},
					v,
				][0]
			}
		}
	}

	// Helper: one service entry inside a per-target compose file.
	// Service key = qualified name; Dockerfile stage name stays bare
	// (stage names are local to one Dockerfile).
	_service: {
		n:   string
		t:   _
		svc: (_svcName & {pn: t.project, tn: n}).out

		out: {
			// The entrypoint's waits, built once for the build tree and the run tree.
			let _waits = (_containerWaits & {"t": t, files: _manifest.files}).out
			let _imagesPull = [
				if _project.bake != _|_ if _project.bake.images != _|_ {_project.bake.images.pull},
				false,
			][0]

			// Registry prefix for pull-mode image refs: images.registry,
			// else cache.registry (image blobs dedup against cache
			// blobs in the same repository).
			let _imagesRegistry = [
				if _imagesPull if _project.bake.images.registry != _|_ {_project.bake.images.registry + "/"},
				if _imagesPull if _project.bake.cache.registry != _|_ {_project.bake.cache.registry + "/"},
				"",
			][0]

			// Image and bake tags (SPEC.md, Image tags and refs). Bake reads only
			// build.tags, so the project-scoped image leads the list.
			let _local = !_imagesPull && (t.compose == _|_ || t.compose.image == _|_)
			let _image = [
				if t.compose != _|_ if t.compose.image != _|_ {t.compose.image},
				if _imagesPull {"\(_imagesRegistry)bayt-\(svc):${BAYT_IMAGE_TAG:-latest}"},
				"bayt-\(svc):${BAYT_IMAGE_TAG:-${COMPOSE_PROJECT_NAME}}",
			][0]
			let _tags = [_image, for x in ["bayt-\(svc):latest"] if _local {x}]

			let _buildless = [if t.buildless != _|_ {t.buildless}, false][0]

			// Build block: context is one up from .bayt/ (= project root)
			// so `COPY src/...` in the Dockerfile reaches real files.
			// Omitted for build-less image-only services (`dockerfile.from == null`
			// + `compose.image` set, no Dockerfile body).
			if !_buildless {
				build: {
					context:    ".."
					dockerfile: ".bayt/Dockerfile.\(n)"
					target:     n
					tags:       _tags

					// A target's own build args (compose.build.args) beside the
					// frontend pin, which they cannot replace.
					if _argDir {args: BAYT_DIR: _project.imageDir}
					args: {
						BUILDKIT_SYNTAX: #buildkitSyntax
						if t.compose != _|_ if t.compose.build != _|_ if t.compose.build.args != _|_ {t.compose.build.args}
					}

					// Dep services become additional build contexts so the
					// Dockerfile can `COPY --from=<svc>`. Same-project deps
					// use direct chainedDeps (only the next stage hop is
					// physically wired); cross-project deps use the transitive
					// set so an incremental build that chains through a
					// same-project setup into a workspace-root setup carries
					// the workspace-root context too. Same-project gating on
					// _emit; cross-project assumes the federated compose
					// graph supplies the dep service via the includes derived
					// from _m.projectManifest.crossProjectDirs at the root.
					// Same dedup as _depCopies: drop entries the FROM-chained
					// upstream already provides. Keeps additional_contexts
					// flat — the recursive `service:X` resolution that fills
					// the gRPC frontend message only fires for entries we
					// actually emit, so dropping these directly shrinks the
					// payload (and lets us keep cross-project FROM-chains
					// without overflowing 4 MB).
					let _inheritedKeys = (_inheritedDepKeysFn & {"t": t}).out
					let _depEntries = [
						for d in (_targetDeps & {"t": t}).out
						let _edge = (_depEdge & {"d": d})
						if !list.Contains(_inheritedKeys, "\(d.project)-\(d.name)")
						if _edge.copy {
							_edge.ctxSvc
						},
					]

					// from-ref: present a single additional_contexts entry so
					// the Dockerfile can FROM the named alias. Keeps every
					// FROM source uniform (image / sibling stage / bake target
					// / ...) without forcing the user to remember which
					// schemes need additional_contexts and which don't.
					// `from: null` (scratch) skips the entry entirely —
					// Docker's parser handles `FROM scratch` directly.
					// `bayt`: when a stage needs bayt's runtime tree (any
					// incremental target, sayt.inject stages, or
					// dockerfile.baytRuntime: true), the consumer's COPY
					// `--from=bayt . /monorepo/plugins/bayt/runtime`
					// pulls only `runtime/*` (the slim self-contained tree
					// with bayt.nu / cache.nu / fingerprint.nu / nu.toml).
					// additional_contexts wires it to
					// `docker-image://<image>`, which generate.nu's
					// _inject-runtime turns into a relative path under
					// --runtime and into `${BAYT_RUNTIME:-…}` without.
					// Auto-mirror compose.runtime.depends_on as additional_contexts:
					// service:X on the same target. depends_on is the runtime
					// tree; additional_contexts is the build tree. Docker
					// compose's COMPOSE_BAKE serializer walks only the build
					// tree when a service is reached transitively (i.e. when
					// the requested service depends_on this one). Without the
					// mirror, this service's depends_on entries appear as
					// dangling `target:` (empty) refs in the bake JSON for the
					// transitive case and bake errors with `failed to find
					// target`. Bake walks additional_contexts transitively,
					// so mirroring direct depends_on is sufficient — each
					// service self-extends the chain. Same discipline applies
					// in hand-maintained compose.yaml.
					// depends_on is mirrored into additional_contexts so the
					// inner bake walk builds the runtime stack (transitively —
					// each service self-extends the chain). Kept on under
					// images:pull too: a baking phase (dev, or a build phase
					// with BAYT_COMPOSE_OUTPUT=registry) needs the deps built to
					// load/push them; the run phase only `compose up`s (no bake),
					// so the mirror is inert there and it still pulls the deps via
					// pull_policy=missing.
					let _runtimeDeps = [
						if t.compose == _|_ {[]},
						if t.compose != _|_ {
							let _mergedDeps = {
								for k, v in _waits if t.compose.depends_on[k] == _|_ {(k): v}
								for k, v in t.compose.depends_on {(k): v}
							}
							(_resolveRuntimeDeps & {in: _mergedDeps}).out
						},
					][0]

					// Preamble copy arms feed the same collector as
					// `dockerfile.copy`: they render at a different position but
					// need identical additional_contexts wiring — notably the
					// `image:` override generate.nu rewrites to a path context
					// under --runtime. A separate collector would silently drop
					// a preamble COPY's context entry. Unguarded on purpose: the
					// manifest always carries the field, and a fallback here
					// would turn a rename into a silently missing context.
					let _preambleCopyEntries = t.dockerfile.preambleCopyContexts
					let _copyContextEntries = list.Concat([
						[for c in t.dockerfile.copy if c.from != null {c.from}],
						_preambleCopyEntries,
					])
					let _userAddlCtx = [
						if t.compose == _|_ {{}},
						if t.compose != _|_ && t.compose.build == _|_ {{}},
						if t.compose != _|_ && t.compose.build != _|_ {t.compose.build.additional_contexts},
					][0]

					// Ref-arm FROM (`from: ref:`) and ref-arm copy entries
					// need explicit `service:<qualified-name>` redirects so
					// bake resolves the alias to the sibling target's compose
					// service rather than trying to pull it from a registry.
					// Image-name arm entries (leaf registry images) are
					// resolved by bake's default registry fetch — no entry
					// needed unless the user wants to override the source,
					// which they do via compose.build.additional_contexts
					// directly (picked up below as _userAddlCtx).
					let _selfFromIsRef = t.dockerfile.from != null && t.dockerfile.from.ref != _|_
					let _copyRefEntries = [for f in _copyContextEntries if f.ref != _|_ {f}]

					// Image-based copy.from entries (e.g. bayt-runtime / `bayt`
					// from capabilities.incremental + sayt.inject) wire the
					// `bayt: docker-image://…` additional_contexts entry that
					// generate.nu rewrites to a relative path under
					// --runtime (monorepo-dev mode).
					let _copyImageEntries = [for f in _copyContextEntries if f.image != _|_ if f.ref == _|_ {f}]
					if t.dockerfile.incremental || len(_depEntries) > 0 || _selfFromIsRef || len(_runtimeDeps) > 0 || len(_copyRefEntries) > 0 || len(_copyImageEntries) > 0 || len(_userAddlCtx) > 0 {
						additional_contexts: {
							for e in _depEntries {
								(e): "service:\(e)"
							}
							for f in _copyImageEntries {
								(f.name): "docker-image://\(f.image)"
							}
							if _selfFromIsRef {
								(t.dockerfile.from.name): [
									if _buildlessImages[t.dockerfile.from.name] != _|_ {"docker-image://\(_buildlessImages[t.dockerfile.from.name])"},
									"service:\(t.dockerfile.from.name)",
								][0]
							}
							for k in _runtimeDeps {
								(k): "service:\(k)"
							}
							for f in _copyRefEntries {
								(f.name): [
									if _buildlessImages[f.name] != _|_ {"docker-image://\(_buildlessImages[f.name])"},
									"service:\(f.name)",
								][0]
							}
							for k, v in _userAddlCtx {
								(k): v
							}
						}
					}

					if len(t.dockerfile.secrets) > 0 {
						secrets: [for k, _ in t.dockerfile.secrets {k}]
					}

					if len(t.dockerfile.extra_hosts) > 0 {
						extra_hosts: t.dockerfile.extra_hosts
					}

					// Per-target x-bake config — `docker buildx bake -f
					// compose.yaml` reads build.x-bake.* at this target's
					// RUN. Same fields fed to bake.<target>.hcl
					// (gen_bake.cue), so compose-as-bake-input and the
					// release HCL stay in sync.
					//
					// Note: SLSA provenance + SBOM attestations include a
					// build timestamp baked into the image manifest, so
					// the manifest digest drifts per build even with all
					// layers CACHED. compose-spec's `x-bake` doesn't pass
					// through `attest` / `provenance` / `sbom` fields
					// (verified via `bake --print`), so they must be
					// disabled out-of-band by every bake caller. bkid
					// compose sets BUILDX_NO_DEFAULT_ATTESTATIONS=1 for the
					// inner-bake; CI workflows must disable them on the outer
					// host bake. That env var reaches buildx only — `depot
					// bake` resolves an identical plan with and without it, so
					// a depot caller must pass `--provenance=false
					// --sbom=false`, which land in the plan as `attest`.
					// `bake?: #bake` means non-bake targets leave t.bake
					// at _|_, so guard before touching its fields.
					if t.bake != _|_ {
						"x-bake": {
							if len(t.bake.platforms) > 0 {
								platforms: t.bake.platforms
							}

							// Daemon-local aliases for the type=docker load
							// flow. Under images:pull nothing loads
							// locally, and a registry push would resolve
							// their bare names to docker.io and fail.
							if !_imagesPull && len(t.bake.tags) > 0 {
								tags: list.Concat([_tags, t.bake.tags])
							}
							if len(t.bake.args) > 0 {
								args: t.bake.args
							}
							if len(t.bake.cache.from) > 0 {
								"cache-from": t.bake.cache.from
							}
							if len(t.bake.cache.to) > 0 {
								"cache-to": t.bake.cache.to
							}

							// Targets carrying compose runtime config
							// (`compose: {}` set on the target) emit an output
							// so the inner bake's positional `<target>`
							// invocation materializes them — by default
							// `type=docker`, loading them into the bkid's
							// daemon, what `compose up` needs to start the
							// container. BAYT_COMPOSE_OUTPUT switches that for
							// the build phase of a build/run split: set it to
							// `registry` and the bake pushes exactly this set
							// (the composed-up images the run phase pulls), since
							// build-only stages (no compose runtime — build,
							// test, release-*, *_srcs) skip this and stay
							// cacheonly. Warm/aggregator phases still override
							// with `--set "*.output=type=cacheonly"`; the
							// wildcard wins.
							if t.compose != _|_ {
								output: ["type=${BAYT_COMPOSE_OUTPUT:-docker}"]
							}
						}
					}
				}

				if len(t.dockerfile.secrets) > 0 {
					secrets: [for k, _ in t.dockerfile.secrets {k}]
				}
			}

			// A container runs on bare `up` iff it declares a compose block
			// and isn't manual. build/setup stages, synthetics, and manual
			// harnesses are scale: 0 — present so `service:` additional_contexts
			// resolve, but no container. A manual harness stays reachable by
			// targeting its root alias (`docker compose up <n>`). User
			// compose.scale wins. Guarded by D16.
			let _userScale = t.compose != _|_ && t.compose.scale != _|_
			let _manual = [if t.compose != _|_ {t.compose.manual}, false][0]
			if _userScale {
				scale: t.compose.scale
			}
			if !_userScale && (t.compose == _|_ || _manual) {
				scale: 0
			}

			// Deterministic image ref (SPEC.md, Image tags and refs): prevents
			// compose from falling back to an implicit tag that misses bake's output.
			if t.compose == _|_ || t.compose.image == _|_ {
				image: _image
			}
			if !_buildless && _imagesPull && (t.compose == _|_ || t.compose.pull_policy == _|_) {
				pull_policy: "${BAYT_PULL_POLICY:-build}"
			}

			// A compose block is what runs a container, so the sugar's
			// environment and waits join it there, overridden per key by the
			// compose block's own.
			if t.compose != _|_ {
				let _baseEnv = (_containerEnv & {"t": t, files: _manifest.files}).out
				let _environment = {
					for k, v in _baseEnv if t.compose.environment[k] == _|_ {(k): v}
					for k, v in t.compose.environment {(k): v}
				}
				let _dependsOn = {
					for k, v in _waits if t.compose.depends_on[k] == _|_ {(k): v}
					for k, v in t.compose.depends_on {(k): v}
				}
				let r = t.compose
				if r.image != _|_ {image: r.image}
				if r.command != _|_ {command: r.command}
				if r.entrypoint != _|_ {entrypoint: r.entrypoint}
				if len(_environment) > 0 {
					environment: {for k, v in _environment {(k): (_withPublished & {in: v}).out}}
				}
				if r.env_file != _|_ {env_file: r.env_file}
				if len(r.ports) > 0 {ports: r.ports}
				if len(r.volumes) > 0 {volumes: r.volumes}
				if r.volumes_from != _|_ {volumes_from: r.volumes_from}
				if len(_dependsOn) > 0 {depends_on: (_restartOnHealthy & {in: _dependsOn}).out}
				if r.network_mode != _|_ {network_mode: r.network_mode}
				if r.networks != _|_ {networks: r.networks}
				if r.extra_hosts != _|_ {extra_hosts: r.extra_hosts}
				if r.pull_policy != _|_ {pull_policy: r.pull_policy}
				if r.platform != _|_ {platform: r.platform}
				if r.container_name != _|_ {container_name: r.container_name}
				if r.restart != _|_ {restart: r.restart}
				if r.working_dir != _|_ {working_dir: r.working_dir}
				if r.user != _|_ {
					user: [
						if (r.user & string) != _|_ {r.user},
						if (r.user & {uid: int}) != _|_ {"\(r.user.uid):\(r.user.gid)"},
					][0]
				}
				if r.ulimits != _|_ {ulimits: r.ulimits}
				if r.shm_size != _|_ {shm_size: r.shm_size}
				if r.security_opt != _|_ {security_opt: r.security_opt}
				if r.devices != _|_ {devices: r.devices}
				if r.cap_add != _|_ {cap_add: r.cap_add}

				// healthcheck is open-struct ({...}) in #compose so users
				// pass compose-spec values verbatim — bayt doesn't
				// re-validate compose's own schema for this.
				if r.healthcheck != _|_ {healthcheck: r.healthcheck}
			}

			if t.compose != _|_ && t.compose.develop != _|_ {
				let _hasWatch = t.compose.develop.watch != _|_
				if !_hasWatch || len(t.compose.develop.watch) > 0 {
					develop: t.compose.develop
				}
			}

			let _hmrWorkdir = [
				if t.dockerfile != _|_ && t.dockerfile.workdir != _|_ {t.dockerfile.workdir},
				if _argDir {"/monorepo/\(_project.imageDir)"},
				if t.dir == "" {"/monorepo"},
				"/monorepo/\(t.dir)",
			][0]
			if t.hmr != _|_ {
				let _watch = (#hmrCompose & {hmr: t.hmr, workdir: _hmrWorkdir}).watch
				if len(_watch) > 0 {develop: watch: _watch}
			}
		}
	}

	// =========================================================================
	// Synthetic-stage compose service helpers. The build block + image tag +
	// per-target x-bake cache. No runtime fields (image/command/env/...), no
	// secrets. additional_contexts wires the COPY --from refs each stage needs.
	// =========================================================================

	// _xbakeCache: a synthetic's x-bake cache block — a project-qualified tag (so
	// each synthetic under a shared scope is distinct) at the caller's cache-to
	// mode. #bakeCacheRefs bounds the tag's length.
	_xbakeCache: {
		svc:  string
		mode: *"min" | "max"
		let _svc = svc
		let _mode = mode
		out: {
			if _project.bake != _|_ {
				let _r = (#bakeCacheRefs & {
					c:    _project.bake.cache
					t:    _svc
					mode: _mode
				})

				// No refs, no key: a contentless `x-bake` has no consumer.
				if len(_r.from) > 0 || len(_r.to) > 0 {
					"x-bake": {
						if len(_r.from) > 0 {"cache-from": _r.from}
						if len(_r.to) > 0 {"cache-to": _r.to}
					}
				}
			}
		}
	}

	// T_srcs service: pulls from each direct dep's _srcs image via
	// additional_contexts. Transitive content flows through each dep's
	// own _srcs (which carries its own chained copies).
	_syntheticSrcsService: {
		n: string
		t: _
		let _n = n
		let _t = t
		_svc: "\(_t.project)-\(_n)"
		_depCtxEntries: [
			for d in (_srcsChainDeps & {"t": _t}).out {
				"\(d.project)-\(d.name)_srcs"
			},
		]
		out: {
			build: {
				context:    ".."
				dockerfile: ".bayt/Dockerfile.\(_t.name)"
				target:     _n
				args: BUILDKIT_SYNTAX: #buildkitSyntax
				if _argDir {args: BAYT_DIR: _project.imageDir}
				if len(_depCtxEntries) > 0 {
					additional_contexts: {
						for e in _depCtxEntries {
							(e): "service:\(e)"
						}
					}
				}
			}
			build: (_xbakeCache & {svc: _svc, mode: "max"}).out
			image: "bayt-\(_svc):latest"
			// Packaging stage, never a container — see _service's scale rule.
			scale: 0
		}
	}

	// T_outs service: additional_contexts pull T's actual build stage
	// (leaf-only, no transitive walk). Kept standalone (not on
	// _syntheticService): its single context is unconditional, and routing
	// it through the helper's `if len>0` gate reorders the emitted key.
	_syntheticOutsService: {
		n: string
		t: _
		let _n = n
		let _t = t
		_svc:    "\(_t.project)-\(_n)"
		_parent: "\(_t.project)-\(_t.name)"
		out: {
			build: {
				context:    ".."
				dockerfile: ".bayt/Dockerfile.\(_t.name)"
				target:     _n
				args: BUILDKIT_SYNTAX: #buildkitSyntax
				if _argDir {args: BAYT_DIR: _project.imageDir}
				additional_contexts: {
					(_parent): "service:\(_parent)"
				}
			}
			build: (_xbakeCache & {svc: _svc, mode: "max"}).out
			image: "bayt-\(_svc):latest"
			// Packaging stage, never a container — see _service's scale rule.
			scale: 0
		}
	}

	// T_bayt service: additional_contexts wire each chain dep's `_bayt`
	// service so the stage's COPY --from refs resolve through the graph.
	_syntheticBaytTService: {
		n: string
		t: _
		let _n = n
		let _t = t
		_svc:   "\(_t.project)-\(_n)"
		_chain: (_baytChain & {"t": _t}).out
		out: {
			build: {
				context:    ".."
				dockerfile: ".bayt/Dockerfile.\(_t.name)"
				target:     _n
				args: BUILDKIT_SYNTAX: #buildkitSyntax
				if _argDir {args: BAYT_DIR: _project.imageDir}
				if len(_chain) > 0 {
					additional_contexts: {
						for e in _chain {
							(e): "service:\(e)"
						}
					}
				}
			}
			build: (_xbakeCache & {svc: _svc, mode: "max"}).out
			image: "bayt-\(_svc):latest"
			// Packaging stage, never a container — see _service's scale rule.
			scale: 0
		}
	}

	// Compose graph: per-target service files + a federated root that
	// includes them all. Cross-project includes come from
	// _m.projectManifest.crossProjectDirs — derived from each target's
	// #target ref deps (single source of truth, no manual sync).
	compose: {
		files: {
			// Empty unless two published ports clash, so a clash fails any read.
			_publishClashes

			for n, t in _emit {
				(n): {
					// Fragment: the target's service plus its `<n>_srcs` /
					// `<n>_outs` services (each a distinct `target:` into
					// Dockerfile.<n>). No includes — see bayt_root below on
					// why include trees must stay flat.
					let svc = (_svcName & {pn: t.project, tn: n}).out

					// `let` the names: inside `{n: "\(n)_srcs"}` the `\(n)` would
					// bind the struct's own `n` field (CUE scoping) → cycle.
					let _srcsName = "\(n)_srcs"
					let _outsName = "\(n)_outs"
					let _baytName = "\(n)_bayt"
					let _buildless = [if t.buildless != _|_ {t.buildless}, false][0]
					services: {
						(svc): (_service & {"n": n, "t": t}).out
						if !_buildless && t.emitsSrcs {
							"\(t.project)-\(_srcsName)": (_syntheticSrcsService & {n: _srcsName, "t": t}).out
						}
						if !_buildless && len(t.outs.globs) > 0 {
							"\(t.project)-\(_outsName)": (_syntheticOutsService & {n: _outsName, "t": t}).out
						}
						if !_buildless {
							"\(t.project)-\(_baytName)": (_syntheticBaytTService & {n: _baytName, "t": t}).out
						}
					}

					if !_buildless && len(t.dockerfile.secrets) > 0 {
						secrets: {
							for s, src in t.dockerfile.secrets {
								// Compose-spec shape: per-secret value picks the
								// source. Map value is the secret spec — null
								// means default file source, an `environment`
								// arm means a sibling service supplies the value
								// at compose-up time (e.g. bkid sidecar's
								// published port).
								if src == null {
									(s): {file: "${BAYT_\(strings.ToUpper(strings.Replace(s, ".", "_", -1)))_FILE}"}
								}
								if src != null {
									(s): src
								}
							}
						}
					}
				}
			}

			// (Synthetic services live in their parent fragment — no
			// per-synthetic fragments.)

			// Up closures: the standalone / in-layer load path,
			//   docker compose -f .bayt/compose.<n>.closure.yaml up bayt
			// A FLAT one-level include of the manifest's upClosure
			// (recursion happened at generate time — see bayt_root below
			// for why includes must never nest) plus the project's
			// overlays. One local service, the RESERVED `bayt` alias
			// (overlays must not define the name): static across
			// projects, ungated, scale: 1 — a target-named alias instead
			// would collide with overlay services (compose rejects
			// include-vs-local conflicts).
			// Relative paths: the same file loads on the host and at
			// /monorepo inside a layer. Shape guarded by D18.
			//
			// Overlay projects widen to the union of local targets'
			// closures: overlay services reference fragments by
			// hand-alias names bayt cannot resolve to targets, so the
			// union is the smallest set provably complete. Overlay-free
			// projects keep the exact per-target closure. `:x:bayt`-
			// depping targets (the bkid tier) are excluded — they ARE
			// the layer the closure loads inside.
			let _unionClosure = (_uniqStrings & {
				in: list.FlattenN([
					for _, t2 in _emit
					if len([for d in t2.chainedDeps if strings.HasSuffix(d.name, "_bayt") {d}]) == 0 {
						t2.upClosure
					},
				], 1)
			}).out
			for n, t in _emit if t.compose != _|_ if t.compose.up {
				let _svc = (_svcName & {pn: t.project, tn: n}).out
				let _paths = [
					if len(_project.compose.includes) > 0 {_unionClosure},
					t.upClosure,
				][0]
				"\(n).closure": {
					include: list.Concat([
						[for p in _paths {{path: "\(_rootFromBayt)\(p)", required: false}}],
						[for o in _project.compose.includes {{path: "../\(o)", required: false}}],
					])
					services: "bayt": {
						extends: {
							file:    "./compose.\(n).yaml"
							service: _svc
						}
						scale: 1
					}
				}
			}
		}

		// The published ports, merged over the federation root by the user
		// root alone (compose.bayt.ports.yaml): what a person brings up binds
		// them, and a closure, which includes fragments, keeps them private.
		// Empty when the project publishes nothing.
		ports: {
			let _svcPorts = {
				for n, t in _manifest.files if t.expose != _|_ for p, e in t.expose if e.publish != _|_ {
					let _v = (_publishVar & {target: n, name: p, port: e}).out
					let _a = [if e.address != _|_ {"\(e.address):"}, ""][0]
					((_svcName & {pn: _project.name, tn: n}).out): {
						"\(p)": "\(_a)\(_published[_v]):\(e.port)"
						if e.udp != _|_ if e.udp {
							"\(p)_udp": "\(_a)\(_published[_v]):\(e.port)/udp"
						}
					}
				}
			}
			if len(_svcPorts) > 0 {
				services: {for s, ps in _svcPorts {(s): ports: [for k in list.SortStrings([for k, _ in ps {k}]) {ps[k]}]}}
			}
		}

		// Federation root: every local fragment + each cross project's bayt_root,
		// one include level only — compose-go's ApplyInclude has no dedup, so
		// nesting would re-parse each subtree per include path; keep it flat.
		// No `integrate` filter on the cross-include either: integrate is a graph
		// sink, and sibling integrates share the sayt compose resources and merge.
		bayt_root: {
			// One include per parent fragment; each carries its target's
			// service plus its `_srcs`/`_outs` services.
			let _localIncludes = [for n, _ in _emit {{path: "./compose.\(n).yaml", required: false}}]
			let _crossIncludes = [
				for dep in _manifest.projectManifest.crossProjectDirs {
					(_includeEntry & {ownDir: _project.dir, depDir: dep, file: "bayt"}).out
				},
			]

			// The project's own includes, as every closure has them: a fragment
			// here may name a service only they declare.
			let _projectIncludes = [for o in _project.compose.includes {{path: "../\(o)", required: false}}]
			let _allIncludes = list.Concat([_localIncludes, _crossIncludes, _projectIncludes])
			if len(_allIncludes) > 0 {
				include: _allIncludes
			}

		}

		// User root: federation root + one short-name `extends` alias per local
		// target (so `docker compose up integrate` works, not `<proj>-integrate`).
		// Each alias's `extends.file` must point at the target's own fragment
		// (./compose.<n>.yaml), not compose.bayt.yaml: compose resolves `extends`
		// against the file's own services map, not its includes.
		//
		// Aliases are profile-gated under their own name (bare `up`
		// skips them; naming auto-activates) and compose-block targets
		// re-arm with scale: 1. Guarded by D6 + D16. Flattens of this
		// root need `--profile "*"` or the alias target names drop out.
		root: {
			include: [{
				path: [
					if len(_published) == 0 {"./compose.bayt.yaml"},
					["./compose.bayt.yaml", "./compose.bayt.ports.yaml"],
				][0]
				required: false
			}]

			if len(_emit) > 0 {
				services: {
					for n, t in _emit {
						let _svc = (_svcName & {pn: _project.name, tn: n}).out
						(n): {
							extends: {
								file:    "./compose.\(n).yaml"
								service: _svc
							}
							profiles: [n]
							if t.compose != _|_ {
								scale: 1
							}
						}
					}
				}
			}
		}
	}
}
