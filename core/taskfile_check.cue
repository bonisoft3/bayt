// taskfile_check.cue — exercises #taskfileGen on top of the manifest.
// Two emitted Taskfiles per project: .bayt/Taskfile.bayt.yml
// (`bayt_root`) lists per-target file includes plus cross-project dep
// includes; .bayt/Taskfile.yml (`root`) is the launch shim for
// bayt-initiated `task -t` calls. The project-root Taskfile.yml is
// user-authored (never emitted) and hooks in via a single `bayt:`
// include. Each per-target file holds a `default:` task (single-cmd
// targets) or a wrapper + N internal cmd-tasks (multi-cmd).
package bayt

// --- T1: smallest project. bayt_root lists per-target files; each
// file's `default:` task wraps the cmd in the defer-EXIT_CODE pattern
// that writes the stamp only on success. `optional: true` on every
// include is load-bearing: Docker stages COPY only their own target's
// fragment and must not crash on missing siblings or dep projects.
_t1: #project & {
	name: "t1"
	dir:  "t1"
	targets: {
		"setup": {taskfile: {}, cmd: "builtin": do: "true"}
		"build": {
			taskfile: {}
			deps:     [":setup"]
			srcs: globs: ["**/*.rs"]
			outs: globs: ["target/release/t1"]
			cmd: "builtin": do: "cargo build --release"
		}
	}
}
_t1_tf: (#taskfileGen & {project: _t1, depManifests: {}})
_t1_tf: root: version: "3"
_t1_tf: root: includes: bayt: {
	taskfile: "./Taskfile.bayt.yml"
	dir:      "../"
	optional: true
}
_t1_tf: bayt_root: version: "3"
_t1_tf: bayt_root: includes: setup: {
	taskfile: "./Taskfile.setup.yaml"
	dir:      "../"
	optional: true
}
_t1_tf: bayt_root: includes: build: {
	taskfile: "./Taskfile.build.yaml"
	dir:      "../"
	optional: true
}
_t1_tf: files: build: version: "3"
_t1_tf: files: build: tasks: default: {
	deps: ["::bayt:setup"]
	// BAYTW invokes the `bayt` CLI (cache subcommand) + activate suffix;
	// the cmd line reads as `{{.BAYTW}} <do>`. Defer is last so source
	// order matches the task-exit firing order.
	vars: BAYTW: =~"^mise x -- bayt cache run --manifest '.*bayt\\.build\\.json'.* -- mise x --$"
	cmds: [
		"{{.BAYTW}} cargo build --release",
		{defer: =~"^{{if not .EXIT_CODE}}mise x -- bayt fingerprint .* --update-stamp{{end}}$"},
	]
}

// --- T2: targets without a taskfile block are omitted from both the
// bayt_root includes map AND the per-target files. Only `build` shows
// up here; `release` (no taskfile) is filtered.
_t2: #project & {
	name: "t2"
	dir:  "t2"
	targets: {
		"setup":   {taskfile: {}, cmd: "builtin": do: "true"}
		"build":   {taskfile: {}, cmd: "builtin": do: "cargo build"}
		"release": {cmd: "builtin": do: "cargo build --release"}
	}
}
_t2_tf: (#taskfileGen & {project: _t2, depManifests: {}})
_t2_tf: bayt_root: includes: {[!~"^(setup|build)$"]: _|_}
_t2_tf: files: {[!~"^(setup|build)$"]: _|_}

// --- T3: multi-cmd target → wrapper `default:` + one internal task per
// cmd, chained via deps in priority order. Wrapper has `deps: [<last>]`,
// internal tasks have `internal: true` and per-cmd `generates:`.
_t3: #project & {
	name: "t3"
	dir:  "t3"
	targets: {
		"build": {
			taskfile: {}
			cmd: {
				"pregen":    {priority: -10, do: "gen-code.nu"}
				"builtin":   {do: "go build"}
				"postcheck": {priority: 10, do: "govet"}
			}
		}
	}
}
_t3_tf: (#taskfileGen & {project: _t3, depManifests: {}})
_t3_tf: files: build: tasks: default: deps:       ["postcheck"]
_t3_tf: files: build: tasks: pregen: internal:    true
_t3_tf: files: build: tasks: builtin: internal:   true
_t3_tf: files: build: tasks: postcheck: internal: true
// Each internal task chains on the previous; the first has no intra-task dep.
_t3_tf: files: build: tasks: builtin: deps:   ["pregen"]
_t3_tf: files: build: tasks: postcheck: deps: ["builtin"]
// Per-cmd generates path under .task/bayt/.
_t3_tf: files: build: tasks: pregen: generates: [".task/bayt/build.pregen.hash"]
_t3_tf: files: build: tasks: pregen: vars: BAYTW: =~"^mise x -- bayt cache run --manifest '.*bayt\\.build\\.json' --cmd pregen.* -- mise x --$"
_t3_tf: files: build: tasks: pregen: cmds: [
	"{{.BAYTW}} gen-code.nu",
	{defer: =~"^{{if not .EXIT_CODE}}mise x -- bayt fingerprint --manifest '.*' --cmd pregen --stamp-file .*build\\.pregen\\.hash --update-stamp{{end}}$"},
]

// --- T4: env map flows through onto the emitted task.
_t4: #project & {
	name: "t4"
	dir:  "t4"
	targets: {
		"build": {
			taskfile: {}
			env: {
				GOFLAGS:   "-trimpath"
				JAVA_OPTS: "-Xmx2g"
			}
			cmd: "builtin": do: "go build"
		}
	}
}
_t4_tf: (#taskfileGen & {project: _t4, depManifests: {}})
_t4_tf: files: build: tasks: default: env: {
	GOFLAGS:   "-trimpath"
	JAVA_OPTS: "-Xmx2g"
}

// --- T5: `run: always` on the taskfile block becomes `run: always`
// on the emitted default task (used by doctor / lint to bypass the
// status-hook short-circuit).
_t5: #project & {
	name: "t5"
	dir:  "t5"
	targets: {
		"doctor": {
			taskfile: run: "always"
			cmd: "builtin": do: "true"
		}
	}
}
_t5_tf: (#taskfileGen & {project: _t5, depManifests: {}})
_t5_tf: files: doctor: tasks: default: run: "always"

// --- T6: custom activate propagates into the cmd line.
_t6: #project & {
	name:     "t6"
	dir:      "t6"
	activate: "devbox run --"
	targets: {
		"build": {taskfile: {}, cmd: "builtin": do: "cargo build"}
	}
}
_t6_tf: (#taskfileGen & {project: _t6, depManifests: {}})
_t6_tf: files: build: tasks: default: vars: BAYTW: =~"^mise x -- bayt cache run --manifest '.*bayt\\.build\\.json'.* -- devbox run --$"
_t6_tf: files: build: tasks: default: cmds: [
	"{{.BAYTW}} cargo build",
	{defer: string},
]

// --- T7: a project with no taskfile-bearing target emits a bayt_root
// with version only — no `includes` field (the emitter only sets it
// when the local includes map has at least one entry).
_t7: #project & {
	name: "t7"
	dir:  "t7"
	targets: {
		"release": {cmd: "builtin": do: "echo"}
	}
}
_t7_tf: (#taskfileGen & {project: _t7, depManifests: {}})
_t7_tf: bayt_root: version: "3"
_t7_tf: bayt_root: {[!="version"]: _|_}

// --- T8: a cmd with a windows override lowers into per-OS `platforms:`
// branches — windows gets the pwsh override, linux/darwin the base do.
// BAYTW stays OS-invariant; the `pwsh -c` wrap rides the windows line.
_t8: #project & {
	name: "t8"
	dir:  "t8"
	targets: {
		"build": {
			taskfile: {}
			cmd: "builtin": {
				do:      "./gradlew assemble"
				windows: {do: ".\\gradlew.bat assemble", shell: "pwsh"}
			}
		}
	}
}
_t8_tf: (#taskfileGen & {project: _t8, depManifests: {}})
_t8_tf: files: build: tasks: default: vars: BAYTW: =~"-- mise x --$"
_t8_tf: files: build: tasks: default: cmds: [
	{cmd: =~"^\\{\\{\\.BAYTW\\}\\} pwsh -c \".*gradlew.bat assemble\"$", platforms: ["windows"]},
	{cmd: =~"^\\{\\{\\.BAYTW\\}\\} ./gradlew assemble$", platforms: ["linux"]},
	{cmd: =~"^\\{\\{\\.BAYTW\\}\\} ./gradlew assemble$", platforms: ["darwin"]},
	{defer: string},
]

// --- T9: a RAW (non-incremental taskfile) cmd with a windows override
// branches by OS too — same shape, but bw: "" so no BAYTW cache wrap and
// no defer stamp. Pins that the raw path honors OS axes as well.
_t9: #project & {
	name: "t9"
	dir:  "t9"
	targets: {
		"doctor": {
			taskfile: incremental: false
			cmd: "builtin": {
				do:      "check.sh"
				windows: {do: "check.ps1", shell: "pwsh"}
			}
		}
	}
}
_t9_tf: (#taskfileGen & {project: _t9, depManifests: {}})
_t9_tf: files: doctor: tasks: default: cmds: [
	{cmd: "pwsh -c \"check.ps1\"", platforms: ["windows"]},
	{cmd: "check.sh", platforms: ["linux"]},
	{cmd: "check.sh", platforms: ["darwin"]},
]

// --- T10: cross-project chainedDeps become `cross_*` runner tasks in
// bayt_root (union over targets, `run: once`, each a dep on the target
// through the dep project's include, skipped where that project has no
// `.bayt`) plus `::bayt:cross_*` deps on the
// per-target default. Runners and includes are keyed by the dep's project
// name, not its dir: a project keeps its name when a mirror relocates it.
// Depth-aware paths: dir "apps/t10" → `../../`; a workspaceroot dep (dir "")
// drops the dir segment. Synthetic views and
// same-project entries never produce runners (t1–t9 stay runner-free —
// see T7's includes-only pin).
_t10: #project & {
	name: "t10"
	dir:  "apps/t10"
	targets: {
		"setup": {taskfile: {}, deps: ["workspaceroot:setup"], cmd: "builtin": do: "true"}
		"build": {
			taskfile: {}
			deps:     [":setup", "libx:build"]
			cmd: "builtin": do: "cargo build"
		}
	}
}
_t10_tf: (#taskfileGen & {project: _t10, depManifests: {
	"libx:build": {
		visibility: "public"
		name:       "build"
		project:    "libx"
		dir:        "libs/x"
		outs:       {globs: ["out/**"], exclude: []}
	}
	"workspaceroot:setup": {
		visibility: "public"
		name:       "setup"
		project:    "workspaceroot"
		dir:        ""
		outs:       {globs: [], exclude: []}
	}
}})
_t10_tf: bayt_root: tasks: cross_libx_build: {
	internal: true
	run:      "once"
	if:       "test -f ../../libs/x/Taskfile.yml"
	deps:     ["libx:bayt:build"]
}
_t10_tf: bayt_root: tasks: cross_libs_x_build?: _|_
_t10_tf: bayt_root: includes: libx: {
	taskfile: "../../../libs/x/Taskfile.yml"
	dir:      "../../../libs/x/"
	optional: true
}
_t10_tf: bayt_root: includes: libs_x?: _|_
_t10_tf: bayt_root: includes: workspaceroot: {
	taskfile: "../../../Taskfile.yml"
	dir:      "../../../"
	optional: true
}
_t10_tf: bayt_root: tasks: cross_workspaceroot_setup: {
	internal: true
	run:      "once"
	if:       "test -f ../../Taskfile.yml"
	deps:     ["workspaceroot:bayt:setup"]
}
_t10_tf: files: build: tasks: default: deps: ["::bayt:setup", "::bayt:cross_libx_build"]
_t10_tf: files: setup: tasks: default: deps: ["::bayt:cross_workspaceroot_setup"]

// --- T11: a single-cmd cache.full leaf carries the cache check, with
// --outs-only, as its task-level `if:`, which go-task evaluates before the
// deps; only the check's exit 10 skips. A target that is not full (T1) gets none.
_t11: #project & {
	name: "t11"
	dir:  "t11"
	targets: {
		"setup": {taskfile: {}, cmd: "builtin": do: "true"}
		"build": {
			taskfile: {}
			cache: full: true
			deps: [":setup"]
			cmd: "builtin": do: "./gradlew assemble"
		}
	}
}
_t11_tf: (#taskfileGen & {project: _t11, depManifests: {}})
_t11_tf: files: build: tasks: default: if: =~"^mise x -- bayt cache check --manifest '\\{\\{\\.TASKFILE_DIR\\}\\}/bayt\\.build\\.json' --stamp-file \\.task/bayt/build\\.hash --outs-only; \\[ \\$\\? -ne 10 \\]$"
_t11_tf: files: setup: tasks: default: {[=~"^if$"]: _|_}
_t1_tf: files: build: tasks: default:  {[=~"^if$"]: _|_}

// --- T11b: a cache.full target with a consumer checks without --outs-only,
// restoring on a hit but never skipping, so its deps still rebuild their
// state (vendor/, node_modules/) for a consumer that misses; only a leaf
// gets --outs-only and skips its subgraph. A public target counts as
// consumed: another project may depend on it.
_t11b: #project & {
	name: "t11b"
	dir:  "t11b"
	targets: {
		"setup": {taskfile: {}, cmd: "builtin": do: "true"}
		"build": {
			taskfile: {}
			cache: full: true
			deps: [":setup"]
			cmd: "builtin": do: "./gradlew assemble"
		}
		"integrate": {
			taskfile: {}
			cache: full: true
			deps: [":build"]
			cmd: "builtin": do: "./gradlew integrationTest"
		}
		"lib": {
			taskfile: {}
			cache: full: true
			visibility: "public"
			cmd: "builtin": do: "./gradlew jar"
		}
	}
}
_t11b_tf: (#taskfileGen & {project: _t11b, depManifests: {}})
_t11b_tf: files: build: tasks: default: if:     =~"--stamp-file \\.task/bayt/build\\.hash; \\[ \\$\\? -ne 10 \\]$"
_t11b_tf: files: integrate: tasks: default: if: =~"--stamp-file \\.task/bayt/integrate\\.hash --outs-only; \\[ \\$\\? -ne 10 \\]$"
_t11b_tf: files: lib: tasks: default: if:       =~"--stamp-file \\.task/bayt/lib\\.hash; \\[ \\$\\? -ne 10 \\]$"

// Public aggregator forces evaluation of the hidden _t* bindings.
Tests: taskfile: {
	t1:   _t1_tf
	t11b: _t11b_tf
	t2:   _t2_tf
	t3:   _t3_tf
	t4:   _t4_tf
	t5:   _t5_tf
	t6:   _t6_tf
	t7:   _t7_tf
	t8:   _t8_tf
	t9:   _t9_tf
	t10:  _t10_tf
	t11:  _t11_tf
}

// --- T12: a dep that states a discriminator is keyed by it, so a local
// target of its name does not collide: a target `libx` and a dep project
// `libx` (discriminator k4wz) include side by side. Without one, the two
// would conflict, telling the dep's author to mint it.
_t12: #project & {
	name: "t12"
	dir:  "apps/t12"
	targets: {
		"libx":  {taskfile: {}, cmd: "builtin": do: "true"}
		"build": {taskfile: {}, deps: [":libx", "libx:build"], cmd: "builtin": do: "true"}
	}
}
_t12_tf: (#taskfileGen & {project: _t12, depManifests: {
	"libx:build": {
		visibility:    "public"
		name:          "build"
		project:       "libx"
		discriminator: "k4wz"
		dir:           "libs/x"
		outs:          {globs: [], exclude: []}
	}
}})
_t12_tf: bayt_root: includes: libx: taskfile:        "./Taskfile.libx.yaml"
_t12_tf: bayt_root: includes: "libx-k4wz": taskfile: "../../../libs/x/Taskfile.yml"
_t12_tf: bayt_root: tasks: cross_libx_build: deps:   ["libx-k4wz:bayt:build"]

_toolTask: #taskfileGen & {
	runtime:      "plugins/bayt"
	depManifests: {}
	project: {
		name: "tools"
		dir:  "tools"
		taskTools: helper: "helper/main.nu"
		targets: {
			"build": {taskfile: {}, cmd: builtin: do: "helper compile"}
			"test":  {taskfile: {}, cmd: builtin: do: "echo helper compile"}
		}
	}
}
_toolTask: files: build: tasks: default: cmds: ["{{.BAYTW}} nu ../plugins/helper/main.nu compile", ...]
_toolTask: files: test: tasks: default: cmds:  ["{{.BAYTW}} echo helper compile", ...]
