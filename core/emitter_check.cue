// emitter_check.cue — exercises #manifestGen, the canonical emitter
// every other gen_*.cue reads from. Bare bayt schema (no sayt verb
// fragments) so this stays a pure-bayt check.
package bayt

// --- E1: smallest project. projectManifest carries the identity triple,
// per-target manifests carry srcs/outs/deps/cmds in normalized form.
_e1: #project & {
	name: "e1"
	dir:  "plugins/sayt/e1"
	targets: {
		"setup": {cmd: "builtin": do: "true"}
		"build": {
			deps: [":setup"]
			srcs: globs:    ["**/*.rs"]
			outs: globs:    ["target/release/e1"]
			env: MODE:      "release"
			srcs: env:      ["TOOLCHAIN"]
			cmd: "builtin": {do: "cargo build --release", srcs: env: ["RUSTFLAGS"]}
		}
		"test": {
			deps: [":build"]
			srcs: globs: ["**/*.rs"]
			cmd: "builtin": do: "cargo test"
		}
		"release": {
			deps: [":build"]
			cmd: "builtin": do: "echo release"
		}
	}
}
_e1_m: (#manifestGen & {project: _e1, depManifests: {}})
_e1_m: projectManifest: name:     "e1"
_e1_m: projectManifest: dir:      "plugins/sayt/e1"
_e1_m: projectManifest: activate: "mise x --"
_e1_m: files: build: name: "build"
Tests: emitter: targetEnv:  _e1_m.files.build.srcs.env & ["TOOLCHAIN"]
Tests: emitter: commandEnv: _e1_m.files.build.cmds[0].srcs.env & ["RUSTFLAGS"]
Tests: emitter: assignment: _e1_m.files.build.env.MODE & "release"
_e1_m: files: build: project: "e1"
_e1_m: files: build: srcs: globs: ["**/*.rs"]
_e1_m: files: build: outs: globs: ["target/release/e1"]
// Same-project `:setup` ref is normalized to the bare name "setup".
_e1_m: files: build: deps: ["setup"]
_e1_m: files: build: cmds: [
	{name: "builtin", shell: "nu", do: "cargo build --release", stop: false, ...},
]

// --- E2: multiple same-project deps preserve order in the manifest.
_e2: #project & {
	name: "e2"
	dir:  "e2"
	targets: {
		"setup": {cmd: "builtin": do: "true"}
		"build": {
			deps: [":setup"]
			cmd: "builtin": do: "echo build"
		}
		"test": {
			deps: [":build", ":setup"]
			cmd: "builtin": do: "echo test"
		}
	}
}
_e2_m: (#manifestGen & {project: _e2, depManifests: {}})
_e2_m: files: build: deps: ["setup"]
_e2_m: files: test: deps:  ["build", "setup"]

// --- E3: transitiveDeps walks the same-project chain. test → build →
// setup ⇒ test.transitiveDeps = [build, setup].
_e3: #project & {
	name: "e3"
	dir:  "e3"
	targets: {
		"setup": {cmd: "builtin": do: "true"}
		"build": {
			deps: [":setup"]
			cmd: "builtin": do: "echo build"
		}
		"test": {
			deps: [":build"]
			cmd: "builtin": do: "echo test"
		}
	}
}
_e3_m: (#manifestGen & {project: _e3, depManifests: {}})
_e3_m: files: test: transitiveDeps: ["build", "setup"]

// --- E4: bare target with no output blocks — manifest still emitted,
// but the optional output keys (taskfile, dockerfile, ...) are absent.
_e4: #project & {
	name: "e4"
	dir:  "e4"
	targets: {
		"bare": {
			srcs: globs: ["x"]
			cmd: "builtin": do: "echo bare"
		}
	}
}
_e4_m: (#manifestGen & {project: _e4, depManifests: {}})
_e4_m: files: bare: srcs: globs: ["x"]
_e4_m: files: bare: project: "e4"
_e4_m: files: bare: {[!~"^(name|project|dir|activate|srcs|outs|state|env|visibility|emitsSrcs|synthetics|deps|sameProjectDeps|transitiveDeps|transitiveCrossDeps|chainedDeps|cmds|cache|upClosure)$"]: _|_}

// --- E5: project-level activate propagates into every target's manifest.
_e5: #project & {
	name:     "e5"
	dir:      "e5"
	activate: "devbox run --"
	targets: {
		"setup": {cmd: "builtin": do: "true"}
		"build": {cmd: "builtin": do: "echo"}
	}
}
_e5_m: (#manifestGen & {project: _e5, depManifests: {}})
_e5_m: files: build: activate: "devbox run --"
_e5_m: files: setup: activate: "devbox run --"

// --- E6: ten bare targets — projectManifest.targets enumerates all
// non-null keys, in declaration order.
_e6: #project & {
	name: "e6"
	dir:  "e6"
	targets: {
		"setup":     {cmd: "builtin": do: "true"}
		"doctor":    {cmd: "builtin": do: "true"}
		"build":     {cmd: "builtin": do: "true"}
		"test":      {cmd: "builtin": do: "true"}
		"launch":    {cmd: "builtin": do: "true"}
		"integrate": {cmd: "builtin": do: "true"}
		"release":   {cmd: "builtin": do: "true"}
		"verify":    {cmd: "builtin": do: "true"}
		"generate":  {cmd: "builtin": do: "true"}
		"lint":      {cmd: "builtin": do: "true"}
	}
}
_e6_m: (#manifestGen & {project: _e6, depManifests: {}})
_e6_m: projectManifest: targets: [
	"setup", "doctor", "build", "test", "launch",
	"integrate", "release", "verify", "generate", "lint",
]

// --- E7: a project that opts out of an inherited target via `null`
// gets it filtered from projectManifest.targets and from files.
_e7: #project & {
	name: "e7"
	dir:  "e7"
	targets: {
		"build":   {cmd: "builtin": do: "true"}
		"release": null
	}
}
_e7_m: (#manifestGen & {project: _e7, depManifests: {}})
_e7_m: projectManifest: targets: ["build"]
_e7_m: files: {[!="build"]: _|_}

// --- E8: every synthetic view reaches its dep manifest through the
// 3-segment ref, so _manifestRef must map each one back. A missing case
// builds a key nothing loaded, and an absent key can evaluate to top
// rather than `_|_` — the call sites' `!= _|_` guards then pass and a
// non-concrete value reaches the closure list, surfacing as an
// `invalid interpolation` on _fragPath that names neither ref nor view.
_e8: #project & {
	name: "e8"
	dir:  "e8"
	targets: {
		"integrate": {
			deps: ["up:launch:bayt", "up:launch:outs"]
			srcs: globs: ["tests/**"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose:    {up: true, manual: true}
		}
	}
}
// Each stub carries a fragment only it can contribute, so a view that
// resolved through the wrong key shows up in the closure below rather
// than being masked by its sibling.
_e8_dm: {
	project:             "up"
	dir:                 "up"
	visibility:          "public"
	transitiveCrossDeps: []
}
_e8_m: (#manifestGen & {project: _e8, depManifests: {
	"up:launch:bayt": _e8_dm & {
		name:      "launch_bayt"
		outs:      {globs: [".bayt/compose.launch.yaml"], exclude: []}
		upClosure: ["up/.bayt/compose.launch.yaml", "up/.bayt/compose.viabayt.yaml"]
	}
	// Image-only producer — empty interface (D20).
	"up:launch:outs": _e8_dm & {
		name:      "launch_outs"
		outs:      {globs: [], exclude: []}
		upClosure: ["up/.bayt/compose.launch.yaml", "up/.bayt/compose.viaouts.yaml"]
	}
}})
// The `outs` view is declared even though integrate has no outs: a ref
// whose view is absent fails generate, leaving image-only producers
// unreferenceable. D12 pins the compose side — declared, still no service.
_e8_m: files: integrate: synthetics: outs: {name: "integrate_outs", outs: globs: []}
_e8_m: files: integrate: upClosure: [
	"e8/.bayt/compose.integrate.yaml",
	"up/.bayt/compose.launch.yaml",
	"up/.bayt/compose.viabayt.yaml",
	"up/.bayt/compose.viaouts.yaml",
]

// --- E9: a fileset expressed as a disjunction with a default reaches the
// synthetic views intact. Re-typing it there re-unifies it with
// `#fileset`'s own `*[]`: two defaults leave none, the disjunction goes
// empty, and generate dies at scan naming only the CUE path.
_e9: {
	in?:    [...string]
	_globs: *in | ["config.json"]
	let _g = _globs
	out: #project & {
		name: "e9"
		dir:  "e9"
		targets: "build": {
			srcs: globs: _g
			outs: {globs: _g, exclude: _g}
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
	}
}
_e9_set_m:  (#manifestGen & {project: (_e9 & {in: ["dist/app", "dist/lib"]}).out, depManifests: {}})
_e9_fall_m: (#manifestGen & {project: (_e9 & {}).out, depManifests: {}})
// len + index, not the expected list: unifying a concrete list in would
// resolve the disjunction and the guard would pass against a broken stub.
_e9_set_len:   len(_e9_set_m.files.build.synthetics.outs.outs.globs) & 2
_e9_set_head:  _e9_set_m.files.build.synthetics.outs.outs.globs[0] & "dist/app"
_e9_set_excl:  len(_e9_set_m.files.build.synthetics.outs.outs.exclude) & 2
_e9_fall_len:  len(_e9_fall_m.files.build.synthetics.outs.outs.globs) & 1
_e9_fall_head: _e9_fall_m.files.build.synthetics.outs.outs.globs[0] & "config.json"

// Public aggregator forces evaluation of the hidden _e* bindings.
Tests: emitter: {
	e1:           _e1_m
	e2:           _e2_m
	e3:           _e3_m
	e4:           _e4_m
	e5:           _e5_m
	e6:           _e6_m
	e7:           _e7_m
	e8:           _e8_m
	e9_set_len:   _e9_set_len
	e9_set_head:  _e9_set_head
	e9_set_excl:  _e9_set_excl
	e9_fall_len:  _e9_fall_len
	e9_fall_head: _e9_fall_head
}
