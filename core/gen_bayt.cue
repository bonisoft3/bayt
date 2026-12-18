// gen_bayt.cue — canonical per-target manifest emission. Output is
// `bayt.<target>.json` (the same content as bayt.cue's `#target`,
// resolved and normalized): one source of truth that every other
// `gen_*.cue` reads from.
//
// Pure CUE: no file IO, no exec. The nushell runtime
// (generate.nu) walks the bundle and writes files.
package bayt

import (
	"list"
	"strings"
)

// _expandGlobs — flatten a #MapAsList default (srcs/outs/exclude, whose
// elements have `glob: string`) into a plain list, [] when null.
_expandGlobs: {
	in:  null | #MapAsList
	out: [...string]
	out: [if in == null {[]}, [for v in (#MapToList & {"in": in}).out {v.glob}]][0]
}

// _preambleLine — one #dockerfile._preambleEl rendered to its Dockerfile
// instruction. Arms are discriminated by which field is present; the
// schema's closed disjunction guarantees exactly one is.
//
// COPY and RUN rendering come from gen_compose's package-level _copyLine /
// _mount / _runForm, so a preamble entry and a cmd of the same shape emit
// byte-identical lines — including emitter-owned cache-mount id/sharing.
// No `activate` wrap: the preamble runs before any toolchain is staged.
_preambleLine: {
	v:       _
	project: string
	target:  string
	out:     string
	let _project = project
	let _target = target

	// The RUN arm is unconditional (last), so the list is never empty when
	// `v` is unconstrained — an all-`if` list would index out of range on
	// this helper's own standalone evaluation. Same shape as _expandGlobs.
	// A real entry can't fall through by mistake: the schema's closed
	// disjunction guarantees one arm's fields are present, so an entry
	// reaching here without `do` errors on the missing reference.
	let _mountStrs = [for m in v.mounts {(_mount & {"m": m, project: _project, name: _target}).out}]
	let _prefix = [if len(_mountStrs) > 0 {strings.Join(_mountStrs, " ") + " "}, ""][0]
	out: [
		if v.line != _|_ {v.line},
		if v.copy != _|_ {(_copyLine & {c: v.copy}).out},
		(_runForm & {prefix: _prefix, shell: v.shell, do: v.do}).out,
	][0]
}

// _expandPreamble — flatten a defaultPreamble #MapAsList into rendered
// Dockerfile lines. `project`/`target` key the cache-mount ids.
_expandPreamble: {
	in:      null | {[string]: _}
	project: string
	target:  string
	out:     [...string]
	let _in = in
	let _project = project
	let _target = target
	out: [
		if _in == null {[]},
		[for v in (#MapToList & {in: _in}).out {
			(_preambleLine & {"v": v, project: _project, target: _target}).out
		}],
	][0]
}

// _expandCopy — flatten a defaultCopy #MapAsList into a list of copy
// entries, dropping the map-key `name` (#MapToList already drops priority)
// so each element is a plain copy entry ready to concat with `copy`.
_expandCopy: {
	in:  null | {[string]: _}
	out: [...]
	out: [if in == null {[]}, [for v in (#MapToList & {"in": in}).out {{for k, x in v if k != "name" {(k): x}}}]][0]
}

#manifestGen: {
	project: #project
	// Flat map of cross-project dep string → pre-computed manifest object.
	// Injected by nushell (second-pass CUE export with stdin JSON).
	// Default {[string]: _} means same-project-only projects work without
	// injection; any string key returns _ (unconstrained) rather than _|_.
	depManifests: {[string]: _}
	let _project = project
	let _depManifests = depManifests

	// Empty and dot name the workspace root, at depth zero.
	_depth: [
		if _project.dir == "" || _project.dir == "." {0},
		if _project.dir != "" && _project.dir != "." {len(strings.Split(_project.dir, "/"))},
	][0]

	// Prefix for emitted paths; a root project has no directory segment.
	_dirPath: [
		if _project.dir == "" || _project.dir == "." {""},
		if _project.dir != "" && _project.dir != "." {"\(_project.dir)/"},
	][0]

	projectManifest: {
		name:     _project.name
		dir:      _project.dir
		activate: _project.activate
		// Mirrors #project.depot; generate.nu gates the depot pair on it.
		depot: _project.depot
		// Targets the project actually emits — null entries (a project
		// opting out of an inherited target via `"<target>": null`) are
		// filtered here so downstream consumers only see live targets.
		targets: [for n, t in _project.targets if t != null {n}]

		// Cross-project dirs reached via string deps containing ":",
		// transitively. Single source of truth for "which other projects
		// does this project depend on (directly or through a chain of
		// same-project deps)" — derived, not hand-listed. Used by the
		// emitters (compose, taskfile bayt namespace) to wire
		// cross-project includes / requires automatically.
		crossProjectDirs: [for p in crossProjects {p.dir}]
		// The same deps with the project name each answers to, in the same
		// order: a dep is addressed by name, which a mirror that relocates
		// its dir leaves alone.
		crossProjects: [for i, p in _crossProjectsAll
		if !list.Contains(list.Slice(_crossProjectDirsAll, 0, i), p.dir) {p}]

		// Gradle-stack targets pass `--init-script .bayt/init.gradle.kts`
		// (stacks/gradle _initFlag). Emitters gate the file and its COPY
		// on this, so non-gradle projects carry no gradle residue.
		gradleInit: len([
			for n, t in _project.targets if t != null
			for c in t.cmds if c.do != _|_ if strings.Contains(c.do, "init.gradle.kts") {1},
		]) > 0
	}

	// Builds a structured entry `{name, project, dir, outs}` for a
	// cross-project ref. The visibility gate unifies the dep's visibility
	// with "public", so any cross-project ref to an internal target
	// fails with `conflicting values "internal" and "public"`.
	_buildCrossEntry: {
		ref: string
		let _ref = ref
		out: {
			_visibility: _depManifests[_ref].visibility & "public"
			name:        _depManifests[_ref].name
			project:     _depManifests[_ref].project
			if _depManifests[_ref].discriminator != _|_ {discriminator: _depManifests[_ref].discriminator}
			dir: _depManifests[_ref].dir
			outs: {
				globs:   _depManifests[_ref].outs.globs
				exclude: _depManifests[_ref].outs.exclude
			}
		}
	}

	// _fromRef — a target's `dockerfile.from.ref`, or "" when it has none.
	// Classify with HasPrefix/Contains, not `== ""`. Input field is `tgt`
	// not `t` so `& {tgt: t}` at a `for _, t in …` site binds the loop var,
	// not this struct's own field.
	_fromRef: {
		tgt: _
		// Chained `if` (not `&&`, which CUE doesn't short-circuit — the
		// later probes would index past an absent dockerfile/from).
		out: [
			if tgt.dockerfile != _|_ if tgt.dockerfile.from != null if tgt.dockerfile.from.ref != _|_ {tgt.dockerfile.from.ref},
			"",
		][0]
	}

	// Per-target direct cross-project deps. Collects from t.deps +
	// t.dockerfile.from.ref (both Bazel-style: ":X" same-project drops;
	// "P:X" cross-project keeps). Deduped by "<project>-<name>" with a
	// prefix scan, not a struct keyed by it: generate's first pass runs
	// before cross manifests load, while those names are still incomplete,
	// and a struct label must be concrete.
	_targetCrossDeps: {
		for n, t in _project.targets if t != null {
			let _fr = (_fromRef & {tgt: t}).out
			let _depEntries = [
				for d in t.deps
				if !strings.HasPrefix(d, ":") {
					(_buildCrossEntry & {ref: d}).out
				},
			]
			let _fromEntries = [
				if strings.Contains(_fr, ":") if !strings.HasPrefix(_fr, ":") {(_buildCrossEntry & {ref: _fr}).out},
			]
			let _all = list.Concat([_depEntries, _fromEntries])
			let _keys = [for x in _all {"\(x.project)-\(x.name)"}]
			(n): [for i, x in _all if !list.Contains(list.Slice(_keys, 0, i), _keys[i]) {x}]
		}

		// Synthetic `<n>_srcs`: parent's cross-project deps flipped to
		// their `:srcs` siblings. Entries whose name already ends with
		// `_srcs` pass through (the parent already referenced the
		// upstream's `:srcs` variant directly); `_outs` entries are
		// dropped (compiled artifacts don't belong in a srcs closure);
		// plain entries get the `:srcs` variant if it exists in
		// _depManifests (skip otherwise — parent had no srcs synthetic).
		for n, t in _project.targets if t != null
		if t.dockerfile != _|_ if !_isBuildless[n] {
			"\(n)_srcs": list.Concat([
				[for d in _targetCrossDeps[n] if strings.HasSuffix(d.name, "_srcs") {d}],
				[for d in _targetCrossDeps[n]
				if !strings.HasSuffix(d.name, "_srcs")
				if !strings.HasSuffix(d.name, "_outs")
				let _srcsRef = "\(d.project):\(d.name):srcs"
				if _depManifests[_srcsRef] != _|_ {
					(_buildCrossEntry & {ref: _srcsRef}).out
				}],
			])
		}
	}

	// Resolve a same-project ref `:X[:view]` to the synthetic-aware
	// compose service name. Keyed by ref string, computed once across
	// every same-project ref used in any target's deps or
	// dockerfile.from.ref.
	//
	//   `:foo`       → "foo"
	//   `:foo:srcs`  → "foo_srcs"     (synthetic name)
	//   `:foo:outs`  → "foo_outs"     (synthetic name)
	//   `:foo:bayt`  → "foo_bayt"     (synthetic name)
	//
	// A bare `:bayt` resolves to "bayt", which nothing emits — the
	// outs lookup fails loudly at generate time; scaffolding deps are
	// per-target (`:foo:bayt`).
	_sameProjectRefs: [
		for n, t in _project.targets if t != null
		for d in t.deps if strings.HasPrefix(d, ":") {d},
		for n, t in _project.targets if t != null
		let _fr = (_fromRef & {tgt: t}).out
		if strings.HasPrefix(_fr, ":") {_fr},
		for n, t in _project.targets if t != null
		for r in (_copyRefs & {tgt: t}).out
		if strings.HasPrefix(r, ":") {r},
	]

	_copyRefs: {
		tgt: _
		out: [
			if tgt.dockerfile != _|_ for c in tgt.dockerfile.copy
			if c.from != null if c.from.ref != _|_ {c.from.ref},
		]
	}
	_sameProjectRefName: {
		for d in _sameProjectRefs {
			let _bare = strings.TrimPrefix(d, ":")
			let _parts = strings.Split(_bare, ":")

			// Materialize the view segment to "" when absent, so CUE
			// evaluates conditions on _view without indexing past the
			// list (`&&` doesn't short-circuit).
			let _target = _parts[0]
			let _view = [if len(_parts) >= 2 {_parts[1]}, ""][0]
			(d): [
				if _target == "bayt" {"bayt"},
				if _target != "bayt" && _view == "srcs" {"\(_target)_srcs"},
				if _target != "bayt" && _view == "outs" {"\(_target)_outs"},
				if _target != "bayt" && _view == "bayt" {"\(_target)_bayt"},
				_target,
			][0]
		}
	}

	// Per-target scaffolding fileset — what the `<n>_bayt` synthetic
	// carries (the canonical list; emitters and stubs point here).
	// Dockerfile.<n> is load-bearing: the in-layer bake builds from it.
	// The go-task roots ride along because every include in them is
	// `optional: true` and their content is membership-stable — so
	// everything here changes only with n's own definition, never a
	// sibling's (the cache-honesty contract, measured in PR #1470).
	//
	// Up targets in overlay projects widen to ALL local .bayt tool
	// files plus the overlay files themselves: their closure file is
	// the union of local targets' closures (see gen_compose), so the
	// layer must carry every local fragment the union references —
	// including runtime-stack targets (launch, release-*) outside the
	// up target's build-dep chain. Local-coarse is the overlay trade;
	// the cross-project scoping (the real cache win) is untouched.
	// Cross fragments still arrive via the `_bayt` dep chain.
	_procs: {for n, t in _project.targets if t != null if t.entrypoint != _|_ if t.entrypoint.host {(n): t}}
	let _procsMap = _procs
	_baytScaffold: {
		n: string
		t: _
		// Disjunction-default, not `&&` (CUE doesn't short-circuit).
		let _isUp = [if t.compose != _|_ {t.compose.up}, false][0]
		let _overlay = len(_project.compose.includes) > 0
		let _hasProcs = len(_procsMap) > 0
		out: list.Concat([
			[".bayt/compose.\(n).yaml", if !_isBuildless[n] {".bayt/Dockerfile.\(n)"}, ".bayt/bayt.\(n).json", ".bayt/Taskfile.yml", ".bayt/Taskfile.bayt.yml"],
			[if t.taskfile != _|_ {[".bayt/Taskfile.\(n).yaml"]}, []][0],
			[if _isUp {[".bayt/compose.\(n).closure.yaml"]}, []][0],
			[if _hasProcs {[".bayt/process-compose.yaml"]}, []][0],
			[if _isUp && _overlay {list.Concat([
				[".bayt/compose.*.yaml", ".bayt/Dockerfile.*", ".bayt/bayt.*.json", ".bayt/Taskfile.*.yaml"],
				_project.compose.includes,
			])}, []][0],
			[if projectManifest.gradleInit {[".bayt/init.gradle.kts"]}, []][0],
		])
	}

	// Outs lookup by resolved same-project name. Callers resolve a ref
	// to a name via `_sameProjectRefName`, then look up outs here.
	//   `<n>`        → target's outs
	//   `<n>_srcs`   → target's expanded srcs (the synthetic's outs)
	//   `<n>_outs`   → target's outs (the synthetic's outs)
	//   `<n>_bayt`   → target's scaffolding fileset
	// A target's source globs: its own and every cmd's. A cmd's srcs (mise
	// install's manifests) are as much the target's sources as its own are.
	_ownSrcGlobs: {
		for n, t in _project.targets if t != null {
			(n): (_uniqStrings & {
				in: list.Concat([
					(_expandGlobs & {in: t.srcs.defaultGlobs}).out,
					t.srcs.globs,
					for _, c in t.cmd if c != null if [if c.dockerfile != _|_ {c.dockerfile != null}, true][0] {(_expandGlobs & {in: c.srcs.defaultGlobs}).out},
					for _, c in t.cmd if c != null if [if c.dockerfile != _|_ {c.dockerfile != null}, true][0] {c.srcs.globs},
					// A late `{srcs}` epilogue copy reads these too: the view and
					// the fingerprint hold them, the build stage copies them late.
					if t.dockerfile != _|_ for l in t.dockerfile.epilogue if (l & string) == _|_ {l.srcs},
				])
			}).out
		}
	}

	_sameProjectOutsByName: {
		for n, t in _project.targets if t != null {
			(n): t.outs
			if t.dockerfile != _|_ if !_isBuildless[n] {
				"\(n)_srcs": {
					globs:   _ownSrcGlobs[n]
					exclude: list.Concat([(_expandGlobs & {in: t.srcs.defaultExclude}).out, t.srcs.exclude])
				}
				"\(n)_outs": t.outs
				"\(n)_bayt": {globs: (_baytScaffold & {"n": n, "t": t}).out, exclude: []}
			}
		}
	}

	// Same-project chainedDeps entry from a resolved name. Mirrors
	// _buildCrossEntry's shape so consumers treat same-project and
	// cross-project entries uniformly.
	_sameProjectEntry: {
		name: string
		let _name = name
		out: {
			name:    _name
			project: _project.name
			if _project.discriminator != _|_ {discriminator: _project.discriminator}
			dir:  _project.dir
			outs: _sameProjectOutsByName[_name]
		}
	}

	// Leaf synthetic stub — the `outs` and `bayt` views: a scratch view of
	// the parent with no chain of its own.
	_leafSynth: {
		n:    string
		t:    _
		view: "outs" | "bayt"
		// Untyped: the stub resolves the caller's fileset rather than
		// re-typing it (E9).
		files: _
		let _n = n
		let _t = t
		let _view = view
		let _files = files
		out: {
			name:    "\(_n)_\(_view)"
			project: _project.name
			if _project.discriminator != _|_ {discriminator: _project.discriminator}
			dir:      _project.dir
			activate: ""
			srcs:     {globs: [], exclude: []}
			outs: {
				globs:   [...string] & [for g in _files.globs {g}]
				exclude: [...string] & [for e in _files.exclude {e}]
			}
			env:                 {}
			visibility:          _t.visibility
			deps:                []
			transitiveDeps:      []
			transitiveCrossDeps: []
			chainedDeps:         []
			cmds:                []
			cache:               {full: false, similar: false}
			upClosure:           _upClosure[_n]
		}
	}

	// Same-project dep names per target — refs with the leading `:`
	// stripped and view suffix folded into the synthetic name (so
	// `:foo:srcs` → `foo_srcs`). Plain refs `:foo` produce `foo`, the
	// _project.targets[name] key. Reused by _transitiveDeps + per-target
	// files emission.
	_sameProjectDepNames: {
		for n, t in _project.targets if t != null {
			let _fr = (_fromRef & {tgt: t}).out
			let _fromRefs = [if strings.HasPrefix(_fr, ":") {_fr}]
			let _depRefs = [for d in t.deps if strings.HasPrefix(d, ":") {d}]
			let _all = list.Concat([_fromRefs, _depRefs])
			(n): [for d in (_uniqStrings & {in: _all}).out {_sameProjectRefName[d]}]
		}
	}

	// Transitive same-project dep names per target. Walks
	// _sameProjectDepNames recursively and dedupes; cross-project deps
	// live in _targetCrossDeps. Used to compute _transitiveCrossDeps
	// (a target that chains through same-project steps into a cross-
	// project dep must still federate that cross-project dep).
	_transitiveDeps: {
		for n, t in _project.targets if t != null {
			let _dn = _sameProjectDepNames[n]
			(n): (_uniqStrings & {
				in: list.FlattenN([
					_dn,
					[for name in _dn if _transitiveDeps[name] != _|_ {_transitiveDeps[name]}],
				], 2)
			}).out
		}

		// Same-project synthetic `<n>_srcs` participation: a synthetic
		// `:foo:srcs` carries the source closure of its parent target,
		// so its same-project transitive deps mirror the parent's with
		// each name flipped to its `_srcs` synthetic counterpart. Lets
		// a downstream consumer `deps: [":foo:srcs"]` walk through and
		// pick up `:bar:srcs` automatically when the parent foo chains
		// to bar in same-project.
		for n, t in _project.targets if t != null
		if t.dockerfile != _|_ if !_isBuildless[n] {
			"\(n)_srcs": (_uniqStrings & {
				in: list.Concat([
					[for dep in _transitiveDeps[n] if strings.HasSuffix(dep, "_srcs") {dep}],
					[for dep in _transitiveDeps[n]
					if !strings.HasSuffix(dep, "_srcs")
					if !strings.HasSuffix(dep, "_outs")
					if !strings.HasSuffix(dep, "_bayt") {"\(dep)_srcs"}],
				])
			}).out
		}
	}

	// Build-less compose-image target: `dockerfile.from == null` with no
	// Dockerfile body/directives/srcs/env/entrypoint/expose/cmds and `compose.image` set.
	// Emits a pure `image:` compose service with no Dockerfile.<n> and no build: block.
	_isBuildless: {
		for n, t in _project.targets if t != null {
			let _dockerCmdCount = len([for c in t.cmds if [if c.dockerfile != _|_ {c.dockerfile != null}, true][0] {c}])
			let _defaultCopyCount = [if t.dockerfile != _|_ && t.dockerfile.defaultCopy != null {len([for _, e in t.dockerfile.defaultCopy if e != null {e}])}, 0][0]
			let _defaultPreambleCount = [if t.dockerfile != _|_ && t.dockerfile.defaultPreamble != null {len([for _, e in t.dockerfile.defaultPreamble if e != null {e}])}, 0][0]
			let _exposeCount = [if t.expose != _|_ {len(t.expose)}, 0][0]
			(n): [
				if t.dockerfile != _|_
				if t.dockerfile.from == null
				if t.compose != _|_
				if t.compose.image != _|_
				if t.compose.build == _|_
				if len(_ownSrcGlobs[n]) == 0
				if len(t.env) == 0
				if t.entrypoint == _|_
				if _exposeCount == 0
				if !t.dockerfile.incremental
				if _dockerCmdCount == 0
				if len(t.dockerfile.copy) == 0
				if _defaultCopyCount == 0
				if len(t.dockerfile.preamble) == 0
				if _defaultPreambleCount == 0
				if len(t.dockerfile.epilogue) == 0
				if len(t.dockerfile.add) == 0
				if len(t.dockerfile.expose) == 0
				if len(t.dockerfile.mounts) == 0
				if len(t.dockerfile.secrets) == 0
				if len(t.dockerfile.extra_hosts) == 0
				if t.dockerfile.workdir == _|_
				if t.dockerfile.user == _|_
				if t.dockerfile.healthcheck == null
				if t.dockerfile.entrypoint == null
				if t.dockerfile.cmd == null
				if t.dockerfile.finalCopy == _|_ {true},
				false,
			][0]
		}
	}

	// True iff the target has a dockerfile and a non-empty same-project source
	// closure (own srcs, or a direct dep that itself emits a `_srcs`). Surfaced
	// as the `emitsSrcs` manifest field; every srcs gate (_srcsEmit,
	// _depsWithSrcs, the synthetic-manifest stub) reads it. Recurse on DIRECT
	// deps, not flat over transitiveDeps: a non-srcs intermediate must still
	// emit a `_srcs` when a deeper dep has srcs, or the COPY chain breaks.
	_emitsSrcs: {
		for n, t in _project.targets if t != null {
			(n): [
				if t.dockerfile == _|_ || _isBuildless[n] {false},
				if len(_ownSrcGlobs[n]) > 0 {true},
				// `!= _|_` skips dep names that aren't targets (e.g. the `bayt`
				// synthetic from `:bayt`) — never part of the `_srcs` closure.
				if len([for dn in _sameProjectDepNames[n] if _emitsSrcs[dn] != _|_ if _emitsSrcs[dn] {dn}]) > 0 {true},
				false,
			][0]
		}
	}

	// Transitive cross-project closure for a target or synthetic name.
	// Two layers:
	//   1. Direct: walk the same-project chain (self + _transitiveDeps[name])
	//      and collect each step's cross-project deps from _targetCrossDeps.
	//   2. Manifest pull: for each direct cross-project dep, federate its
	//      own transitiveCrossDeps from _depManifests. Cross-project
	//      transitivity becomes implicit — a consumer that `deps: [":b"]`
	//      a cross-project :b auto-gets :b's full closure.
	// Deduped by "<project>-<name>".
	// Reconstruct the depManifest lookup ref from a chained-dep entry.
	// Plain names go via "<project>:<name>"; synthetic suffix names map
	// back to the 3-segment ref form so they match load-dep-manifests'
	// keying ("foo_srcs" → "<project>:foo:srcs").
	//
	// One case per synthetic view (E8).
	_manifestRef: {
		d: _
		out: [
			if strings.HasSuffix(d.name, "_srcs") {
				"\(d.project):\(strings.TrimSuffix(d.name, "_srcs")):srcs"
			},
			if strings.HasSuffix(d.name, "_outs") {
				"\(d.project):\(strings.TrimSuffix(d.name, "_outs")):outs"
			},
			if strings.HasSuffix(d.name, "_bayt") {
				"\(d.project):\(strings.TrimSuffix(d.name, "_bayt")):bayt"
			},
			"\(d.project):\(d.name)",
		][0]
	}

	_computeTransitiveCross: {
		name:          string
		_selfPlusDeps: list.Concat([[name], _transitiveDeps[name]])
		_direct: list.Concat([
			for tn in _selfPlusDeps
			if _targetCrossDeps[tn] != _|_ {_targetCrossDeps[tn]}
		])
		_viaManifests: list.Concat([
			for d in _direct
			let _ref = (_manifestRef & {"d": d}).out
			if _depManifests[_ref] != _|_
			if _depManifests[_ref].transitiveCrossDeps != _|_ {
				_depManifests[_ref].transitiveCrossDeps
			}
		])
		_all: list.Concat([_direct, _viaManifests])
		// Prefix scan: see _targetCrossDeps.
		_keys: [for x in _all {"\(x.project)-\(x.name)"}]
		out:   [for i, x in _all if !list.Contains(list.Slice(_keys, 0, i), _keys[i]) {x}]
	}

	_transitiveCrossDeps: {
		for n, t in _project.targets if t != null {
			(n): (_computeTransitiveCross & {name: n}).out
		}
		for n, t in _project.targets if t != null
		if t.dockerfile != _|_ if !_isBuildless[n] {
			"\(n)_srcs": (_computeTransitiveCross & {name: "\(n)_srcs"}).out
		}
	}

	// _copyFedProjects — cross-project deps pulled in via typed copy.from.ref, so
	// the producer's compose is federated and its service: context resolves.
	// Kept OUT of _targetCrossDeps by design: that list renders COPY edges, and
	// a copy-ref there would duplicate the COPY the user already wrote.
	_crossProjectDirsAll: [for p in _crossProjectsAll {p.dir}]
	_crossProjectsAll: list.Concat([
		[for n, t in _project.targets if t != null
		for d in _transitiveCrossDeps[n] {(_projectOf & {in: d}).out}],
		_copyFedProjects,
	])

	_copyFedProjects: [
		for n, t in _project.targets if t != null
		if t.dockerfile != _|_
		for c in list.Concat([t.dockerfile.copy, (_expandCopy & {in: t.dockerfile.defaultCopy}).out])
		if c.from != null if c.from.ref != _|_
		if strings.Contains(c.from.ref, ":") if !strings.HasPrefix(c.from.ref, ":")
		let _m = _depManifests[c.from.ref]
		for _p in list.Concat([[_m], _m.transitiveCrossDeps]) {(_projectOf & {in: _p}).out},
	]

	// A dep's project identity: name, discriminator when it has one, dir.
	_projectOf: {
		in: _
		let _in = in
		out: {
			project: _in.project
			if _in.discriminator != _|_ {discriminator: _in.discriminator}
			dir: _in.dir
		}
	}

	// Repo-root-relative compose-fragment path for a dep at (dir, name).
	// Synthetic names map to their parent fragment — the `_srcs`/`_outs`
	// services live there (gen_compose emits no per-synthetic files).
	_fragPath: {
		dir:  _
		name: _
		let _parent = [
			if strings.HasSuffix(name, "_srcs") {strings.TrimSuffix(name, "_srcs")},
			if strings.HasSuffix(name, "_outs") {strings.TrimSuffix(name, "_outs")},
			if strings.HasSuffix(name, "_bayt") {strings.TrimSuffix(name, "_bayt")},
			name,
		][0]
		let _dp = [if dir != "" {"\(dir)/"}, ""][0]
		out: "\(_dp).bayt/compose.\(_parent).yaml"
	}

	// upClosure — repo-root-relative fragment paths covering the
	// target's full compose graph: reachable same-project fragments +
	// cross deps' closures from their manifests (already closed by
	// generation order). Entry closure files include this list FLAT
	// (see gen_compose bayt_root on ApplyInclude cost). Synthetic dep
	// names map to their parent's fragment. Reachability squares over
	// struct sets in log2(N) steps so diamond DAGs do not re-walk
	// shared subgraphs per path.
	_stripSynth: {
		in: string
		out: [
			if strings.HasSuffix(in, "_srcs") {strings.TrimSuffix(in, "_srcs")},
			if strings.HasSuffix(in, "_outs") {strings.TrimSuffix(in, "_outs")},
			if strings.HasSuffix(in, "_bayt") {strings.TrimSuffix(in, "_bayt")},
			in,
		][0]
	}
	_upHasTarget: {for k, v in _project.targets if v != null {(k): true}}
	_upDirectLocal: {
		for n, t in _project.targets if t != null {
			(n): (_uniqStrings & {
				in: list.Concat([
					[
						for dn in _sameProjectDepNames[n]
						let _p = (_stripSynth & {in: dn}).out
						if _upHasTarget[_p] != _|_ {_p},
					],
					// Compose resolves `service:` additional_contexts at parse time,
					// so a copy ref's target must be in the closure without adding a
					// dep edge that would also emit a workdir COPY (CF1).
					[
						for r in (_copyRefs & {tgt: t}).out
						if strings.HasPrefix(r, ":")
						let _cp = (_stripSynth & {in: _sameProjectRefName[r]}).out
						if _upHasTarget[_cp] != _|_ {_cp},
					],
				])
			}).out
		}
	}
	_upLocalParts: {
		for n, t in _project.targets if t != null {
			(n): {
				own: [if t.dockerfile != _|_ {(_fragPath & {dir: _project.dir, name: n}).out}]
				copyCross: list.FlattenN([
					for r in (_copyRefs & {tgt: t}).out
					if strings.Contains(r, ":") if !strings.HasPrefix(r, ":")
					if _depManifests[r] != _|_
					if _depManifests[r].upClosure != _|_ {_depManifests[r].upClosure},
				], 1)
				cross: list.FlattenN([
					for d in _targetCrossDeps[n]
					if d.name != "bayt"
					let _ref = (_manifestRef & {"d": d}).out {[
						// Nested guards, not `&&` (CUE doesn't short-circuit).
						if _depManifests[_ref] != _|_ {[
							if _depManifests[_ref].upClosure != _|_ {_depManifests[_ref].upClosure},
							// Dep manifest predates the field (stale regen):
							// its own fragment still anchors the include; a
							// full `generate --all` backfills the rest.
							[(_fragPath & {dir: d.dir, name: d.name}).out],
						][0]},
						[(_fragPath & {dir: d.dir, name: d.name}).out],
					][0]},
				], 1)
			}
		}
	}
	_upTargetCount: len([for _, t in _project.targets if t != null {1}])
	_upDoublings:   [for p in [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024, 2048, 4096] if p < _upTargetCount {p}]
	_upSteps: [
		{
			for n, deps in _upDirectLocal {
				(n): {
					(n): true
					for p in deps {(p): true}
				}
			}
		},
		for i, _ in _upDoublings {
			{
				for n, cur in _upSteps[i] {
					(n): {
						for m, _ in cur for k, _ in _upSteps[i][m] {(k): true}
					}
				}
			}
		},
	]
	_upReachFinal: _upSteps[len(_upSteps)-1]
	_upClosure: {
		for n, t in _project.targets if t != null {
			let _reach = _upReachFinal[n]
			let _orderedLocal = (_uniqStrings & {
				in: list.Concat([
					[n],
					_upDirectLocal[n],
					list.Sort([for m, _ in _reach {m}], list.Ascending),
				])
			}).out
			(n): (_uniqStrings & {
				in: list.Concat([
					list.FlattenN([for m in _orderedLocal {_upLocalParts[m].own}], 1),
					list.FlattenN([for m in _orderedLocal {_upLocalParts[m].copyCross}], 1),
					list.FlattenN([for m in _orderedLocal {_upLocalParts[m].cross}], 1),
				])
			}).out
		}
	}

	// Per-target manifests. Skip null entries (a project opting out
	// of an inherited target) so we don't emit ghost manifest files.
	files: {
		for n, t in _project.targets if t != null {
			// All normalized dep names: same-project bare names plus
			// cross-project target names resolved via _depManifests.
			let _depNames = list.Concat([
				_sameProjectDepNames[n],
				[for d in t.deps if !strings.HasPrefix(d, ":") {_depManifests[d].name}],
			])
			(n): {
				// Identity triple — `name` is the target, `project` is
				// the project's name, `dir` is its location relative to
				// monorepo root. Same triple is emitted on every
				// chainedDeps entry below.
				name:    t.name
				project: _project.name
				if _project.discriminator != _|_ {discriminator: _project.discriminator}
				dir: _project.dir
				// Target-level activate overrides project-level when
				// explicitly set (e.g. setup wants `""` so its mise +
				// pnpm cmds control their own prefixes individually);
				// otherwise inherit the project default.
				activate: [if t.activate != _|_ {t.activate}, _project.activate][0]

				// Portable action.
				// srcs is emitted as the merged list — defaultGlobs
				// (framework MapAsList) values prepended to globs (user
				// list). Same for exclude.
				let _targetSrcs = {
					if t.srcs.env != _|_ {env: t.srcs.env}
					globs:   list.Concat([(_expandGlobs & {in: t.srcs.defaultGlobs}).out, t.srcs.globs])
					exclude: list.Concat([(_expandGlobs & {in: t.srcs.defaultExclude}).out, t.srcs.exclude])
				}
				srcs: _targetSrcs
				outs: t.outs
				state: {
					globs: t.state.globs
					if t.state.exclude != _|_ if len(t.state.exclude) > 0 {
						exclude: t.state.exclude
					}
					if t.state.cache != _|_ if t.state.cache {
						cache: true
					}
				}
				env:        t.env
				visibility: t.visibility
				// Passthrough emission entries ride the manifest so a
				// content edit re-keys the target's fingerprint like any
				// other declaration change.
				if t.files != _|_ {
					files: t.files
				}

				// The one srcs-emission gate (read here, in gen_compose, and by
				// cross-project consumers via G.depManifests). See _emitsSrcs.
				emitsSrcs: _emitsSrcs[n]
				if _isBuildless[n] {buildless: true}

				// Deps normalized to name strings (direct only).
				deps: _depNames

				// Direct same-project dep names — the go-task `::bayt:<dep>`
				// edges. Only DIRECT: go-task reaches an indirect dep through
				// the chain, so emitting a transitive edge too (as chainedDeps
				// would) makes go-task's parallel `deps:` double-start it.
				sameProjectDeps: _sameProjectDepNames[n]

				// Transitive same-project dep names (direct ∪ indirect).
				// Emitted so Dockerfile generation can list the exact set
				// of .bayt/Taskfile.<d>.yaml + .bayt/bayt.<d>.json files
				// this target needs inside the container — no more, no less.
				transitiveDeps: _transitiveDeps[n]

				// Transitive cross-project deps. Used by Dockerfile for
				// COPY --from chains so incremental task resolution finds
				// all dep projects' taskfiles + manifests inside the stage.
				transitiveCrossDeps: _transitiveCrossDeps[n]

				// The flat fragment closure gen_compose emits for `up`
				// targets. up/manual themselves ride the manifest's compose
				// block (emitted above).
				upClosure: _upClosure[n]

				// Merkle-chain metadata. One entry per dep in original order:
				// same-project deps (`:X`) use the current project's
				// name+dir; cross-project deps (`proj:X`) resolve through
				// G.depManifests. outs come along on both branches so the
				// Dockerfile emitter's per-glob COPY emission has the
				// producer's declared interface available without a
				// second lookup.
				let _fr = (_fromRef & {tgt: t}).out
				let _directNames = list.Concat([
					[if strings.HasPrefix(_fr, ":") if !list.Contains(t.deps, _fr) {_sameProjectRefName[_fr]}],
					[for d in t.deps if strings.HasPrefix(d, ":") {_sameProjectRefName[d]}],
				])
				chainedDeps: list.Concat([
					// FROM-chain ref leads. A `from.ref` is itself a dep, so it
					// seeds this host fingerprint Merkle chain — a FROM'd
					// upstream's inputs re-key this target (FROM alone only
					// covers container builds). Same-project → _sameProjectEntry;
					// cross-project → _buildCrossEntry (generate.nu federates
					// from.ref refs, so its manifest is resolved). Skipped when
					// t.deps already lists the ref.
					[if strings.HasPrefix(_fr, ":") if !list.Contains(t.deps, _fr) {
						(_sameProjectEntry & {name: _sameProjectRefName[_fr]}).out
					}],
					[if strings.Contains(_fr, ":") if !strings.HasPrefix(_fr, ":") if !list.Contains(t.deps, _fr) {
						(_buildCrossEntry & {ref: _fr}).out
					}],
					[for d in t.deps {
						[
							if strings.HasPrefix(d, ":") {
								(_sameProjectEntry & {name: _sameProjectRefName[d]}).out
							},
							(_buildCrossEntry & {ref: d}).out,
						][0]
					}],
					// Transitive same-project entries reached via the
					// synthetic `:srcs` chain. Lets a consumer `deps:
					// [":foo:srcs"]` pick up the upstream same-project
					// chain (e.g. `:build:srcs` reached transitively from
					// `:integrate:srcs`) without listing each step.
					// Dedup against _directNames so a directly-listed
					// dep keeps its outs unchanged.
					[for tn in _transitiveDeps[n]
					if !list.Contains(_directNames, tn)
					if _sameProjectOutsByName[tn] != _|_ {
						(_sameProjectEntry & {name: tn}).out
					}],
				])

				// Priority-sorted commands. Each cmd's `srcs` is its
				// EFFECTIVE input set (target.srcs ∪ cmd.srcs, with
				// defaultGlobs MapAsList expansion on both sides) —
				// what fingerprint.nu hashes for the cmd-task's stamp.
				// Manifest carries the resolved list; downstream
				// emitters / fingerprint.nu read it directly.
				cmds: [for c in t.cmds {
					// Field-copy (not unification) on srcs because list-
					// unification is length-strict. When a stack sets
					// concrete cmd-level srcs (e.g. mise.install pinning
					// `cmd: "builtin": srcs: globs: [.mise.toml, mise.lock]`)
					// unifying that length-2 list with the length-(2+N)
					// concat result fails on length mismatch. Same pattern
					// as t.dockerfile.preamble below.
					let _cmdGlobsExtras = (_expandGlobs & {in: c.srcs.defaultGlobs}).out
					let _cmdExcludeExtras = (_expandGlobs & {in: c.srcs.defaultExclude}).out
					{
						for k, v in c if k != "srcs" {(k): v}
						srcs: {
							if c.srcs.env != _|_ {env: c.srcs.env}
							globs:          list.Concat([_targetSrcs.globs, _cmdGlobsExtras, c.srcs.globs])
							exclude:        list.Concat([_targetSrcs.exclude, _cmdExcludeExtras, c.srcs.exclude])
							defaultGlobs:   [if c.srcs.defaultGlobs == null {null}, c.srcs.defaultGlobs][0]
							defaultExclude: [if c.srcs.defaultExclude == null {null}, c.srcs.defaultExclude][0]
						}
					}
				}]

				// Output blocks (optional — only present if target emits them).
				if t.taskfile != _|_ {taskfile: t.taskfile}

				// Only a target with an entrypoint has a host process, so only its
				// manifest records what the host projection reads, field by field:
				// the #cmd it embeds, copied whole, costs every generator reading
				// the manifest its evaluation again.
				if t.entrypoint != _|_ {
					let _e = t.entrypoint
					entrypoint: {
						do:    _e.do
						shell: _e.shell
						env:   _e.env
						after: _e.after
						host:  _e.host
						for os in ["windows", "linux", "darwin"] if _e[os] != _|_ {(os): _e[os]}
						if _e.dockerfile != _|_ {
							if _e.dockerfile == null {dockerfile: null}
							if _e.dockerfile != null {
								dockerfile: {
									if _e.dockerfile.do != _|_ {do: _e.dockerfile.do}
									if _e.dockerfile.shell != _|_ {shell: _e.dockerfile.shell}
								}
							}
						}
					}
					if t["process-compose"] != _|_ {"process-compose": t["process-compose"]}

					// The host probe derives from it (gen_process_compose).
					if t.healthcheck != _|_ {healthcheck: t.healthcheck}
				}
				if t.entrypoint == _|_ if t["process-compose"] != _|_ {"process-compose": t["process-compose"]}
				if t.expose != _|_ if len(t.expose) > 0 {expose: t.expose}
				if t.dockerfile != _|_ {
					// Merge defaultPreamble (framework #MapAsList, keyed)
					// + preamble (project-leaf list) at manifest emit
					// time so downstream emitters see one resolved
					// preamble list. Same shape as the srcs.globs /
					// defaultGlobs merge above. Field-copy (not
					// unification) because list-unification is length-
					// strict — t.dockerfile.preamble (length N) can't
					// unify with the concat result (length N+M).
					let _preambleExtras = (_expandPreamble & {
						in:      t.dockerfile.defaultPreamble
						project: t.project
						target:  t.name
					}).out
					let _copyExtras = (_expandCopy & {in: t.dockerfile.defaultCopy}).out
					dockerfile: {
						// One dynamic field per iteration (splitting into two
						// guarded branches, or a static `copy:`, reorders the
						// output) so copy keeps its manifest position; the value
						// is the merged list at copy, else the field verbatim.
						// defaultCopy is dropped.
						for k, v in t.dockerfile if k != "preamble" && k != "defaultPreamble" && k != "defaultCopy" {
							(k): [if k == "copy" {list.Concat([_copyExtras, v])}, v][0]
						}
						preamble: list.Concat([_preambleExtras, t.dockerfile.preamble])
						// defaultPreamble is dropped from the manifest (its
						// entries are already rendered into `preamble`), but a
						// copy-arm entry still needs an additional_contexts
						// entry downstream. Carry just the `from` values so
						// gen_compose can wire them without the raw map.
						preambleCopyContexts: [
							if t.dockerfile.defaultPreamble == null {[]},
							[for _, e in t.dockerfile.defaultPreamble if e != null if e.copy != _|_ {e.copy.from}],
						][0]
					}
				}
				if t.compose != _|_ {compose: t.compose}
				if t.skaffold != _|_ {skaffold: t.skaffold}
				if t.vscode != _|_ {vscode: t.vscode}
				if t.bake != _|_ {bake: t.bake}
				if t.hmr != _|_ {hmr: t.hmr}

				// cache.nu reads outs from the manifest at runtime; the
				// `cache` block here records the per-target wrap policy
				// (full / similar) that gen_taskfile.cue used when
				// generating the wrapping invocation. Snapshotted for
				// debuggability — the actual --full / --similar flags in
				// the Taskfile are what cache.nu sees.
				cache: {
					full:    t.cache.full
					similar: t.cache.similar
					if t.cache.remote != _|_ if t.cache.remote != "readwrite" {
						remote: t.cache.remote
					}
				}
			}
		}

		// Synthetic-stage manifests — minimum shape needed for downstream
		// emitters (gen_compose._depCopies, gen_bayt._buildCrossEntry) to
		// resolve cross-project refs to `:foo:srcs` / `:foo:outs` /
		// `:foo:bayt`. Consumers read {visibility, name,
		// project, dir, outs.{globs, exclude}, transitiveCrossDeps,
		// chainedDeps} from these stubs.
		//
		// Gated on `t.dockerfile != _|_` so synthetics align with the
		// dockerfile/compose emission in gen_compose.cue (`_emit` map).
		// A target without a dockerfile has no compose service for
		// consumers to reference; no synthetic, no manifest.
		//
		// All three nest under the parent as
		// `files.<n>.synthetics.{srcs,outs,bayt}`; load-dep-manifests reads a
		// cross ref `proj:foo:<view>` from `bayt.foo.json` `.synthetics.<view>`.
		// Each carries the parent's upClosure — a synthetic's compose graph
		// is a subset of it.
		for n, t in _project.targets if t != null
		if t.dockerfile != _|_ if !_isBuildless[n] {
			// outs = the full transitive source closure the `_srcs` image
			// carries: union own-srcs globs over {self} ∪ same-project
			// transitive deps, so a dep-fed target still reports what it packages.
			let _srcsGlobs = (_uniqStrings & {
				in: list.FlattenN([
					for x in list.Concat([[n], _transitiveDeps[n]])
					if _sameProjectOutsByName["\(x)_srcs"] != _|_ {_sameProjectOutsByName["\(x)_srcs"].globs}
				], 1)
			}).out
			let _srcsExclude = list.Concat([(_expandGlobs & {in: t.srcs.defaultExclude}).out, t.srcs.exclude])
			if _emitsSrcs[n] {
				(n): synthetics: srcs: {
					name:    "\(n)_srcs"
					project: _project.name
					if _project.discriminator != _|_ {discriminator: _project.discriminator}
					dir: _project.dir
					// Synthetic carries no toolchain; activate empty.
					activate: ""
					// Consumer COPYs land every chained dep's srcs at their
					// natural paths via these globs.
					srcs: {globs: [], exclude: []}
					outs: {globs: _srcsGlobs, exclude: _srcsExclude}
					env:  {}
					// Synthetic inherits parent visibility. Cross-project
					// consumers of an internal target's _srcs fail the
					// public-visibility unification at _buildCrossEntry.
					visibility: t.visibility
					deps:       []
					// Synthetic transitive deps mirror the parent's
					// (name suffix added) so a downstream `:foo:srcs`
					// consumer transitively pulls the upstream `:srcs`
					// closure. Cross-project entries are filtered to
					// those whose `:srcs` synthetic exists in
					// _depManifests; missing ones drop silently.
					transitiveDeps: _transitiveDeps["\(n)_srcs"]
					// transitiveCrossDeps surfaces both the parent's
					// cross-project closure (for downstream cross-project
					// walking) AND the same-project transitive synthetic
					// chain — the latter expressed as cross-project entries
					// (project = this project's name) so a cross-project
					// consumer of `:foo:srcs` pulls e.g. `:setup:srcs` from
					// the same project too. Same-project consumers ignore
					// the latter via in-memory _transitiveDeps walking.
					transitiveCrossDeps: list.Concat([
						_transitiveCrossDeps["\(n)_srcs"],
						[for tn in _transitiveDeps["\(n)_srcs"]
						if _sameProjectOutsByName[tn] != _|_
						if len(_sameProjectOutsByName[tn].globs) > 0 {
							{
								project: _project.name
								if _project.discriminator != _|_ {discriminator: _project.discriminator}
								name: tn
								dir:  _project.dir
								outs: _sameProjectOutsByName[tn]
							}
						}],
					])
					chainedDeps: []
					cmds:        []
					cache:       {full: false, similar: false}
					upClosure:   _upClosure[n]
				}
			}

			// Declared for every dockerfile target, `outs: globs: []`
			// included (D20). gen_compose's `_outsEmit` gates the stage
			// and service on a non-empty interface.
			(n): synthetics: outs: (_leafSynth & {"n": n, "t": t, view: "outs", files: t.outs}).out
			// Scaffolding view — `:foo:bayt`. The `<n>_bayt` stage chains
			// its deps' `_bayt` synths internally.
			(n): synthetics: bayt: (_leafSynth & {"n": n, "t": t, view: "bayt", files: {globs: (_baytScaffold & {"n": n, "t": t}).out, exclude: []}}).out
		}

	}
}
