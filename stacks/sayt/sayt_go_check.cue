// sayt_go_check.cue — dogfood check for sayt.go and sayt.#go consumers.
package sayt

import (
	"list"
	"strings"

	"github.com/bonisoft3/bayt/core:bayt"
	Go "github.com/bonisoft3/bayt/stacks/go"
)

// Guard pass-2 export of Go._twoPhase's defaulted `dockerfile.do` arms inside
// `*(...) | null` targets (`deps`, `integrate` + `sayt.inject`): an incomplete
// helper comprehension leaves the default non-concrete under `shell: "exec"`
// only when exported through `#render`.
_go1: go & {
	name: "shelfie"
	dir:  "services/shelfie"
	targets: {
		"build": outs: globs: ["shelfie"]
		"integrate": inject
		"launch":    null
		"release":   null
		"verify":    null
	}
}

_go1_render:        bayt.#render & {project: _go1, depManifests: {}}
_go1_deps_arm:      true & strings.Contains(_go1_render.docker.dockerfiles.deps, #"["mise", "x", "--", "env", "GOMODCACHE=/root/go/pkg/mod", "go", "mod", "download"]"#)
_go1_integrate_arm: true & strings.Contains(_go1_render.docker.dockerfiles.integrate, #"["mise", "x", "--", "env", "GOMODCACHE=/root/go/pkg/mod", "go", "-C", "it", "mod", "download"]"#)

// --- G2: Default sayt.go keeps bakeBuildCache off so binary-only services
// do not carry the GOCACHE closure in their build stage.
_go2: go & {
	name: "shelf"
	dir:  "services/shelf"
	targets: {
		"build":   outs: globs: ["shelf"]
		"launch":  null
		"release": null
		"verify":  deps: [":build"]
	}
}

_go2_df:          (bayt.#dockerComposeGen & {project: _go2, depManifests: {}}).dockerfiles.build
_go2_tf:          (bayt.#taskfileGen & {project: _go2, depManifests: {}}).files.build.tasks
_go2_mod:         strings.Contains(_go2_df, "GOMODCACHE=$PWD/.gomodcache") & true
_go2_no_cache:    strings.Contains(_go2_df, ".gobuildcache") & false
_go2_no_prog:     strings.Contains(_go2_df, "GOCACHEPROG") & false
_go2_single_task: [for k, _ in _go2_tf {k}] & ["default"]

// --- G3: Opt-in via `(sayt.#go & {bakeBuildCache: true}).out`. Overriding
// `cmd.builtin.do` preserves `test-compile` because it sits on its own
// rulemap key at priority 1, and incremental RUN mount deduplication emits
// the shared `/root/.cache/go-build` mount once.
_go3: (#go & {bakeBuildCache: true}).out & {
	name: "banking"
	dir:  "octopus/banking"
	targets: {
		"build": {
			env: CGO_ENABLED: "0"
			outs: globs: ["banking"]
			cmd: "builtin": do: "go build ./..."
		}
		"launch":  null
		"release": null
		"verify":  null
	}
}

_go3_df: (bayt.#dockerComposeGen & {project: _go3, depManifests: {}}).dockerfiles.build
_go3_tf: (bayt.#taskfileGen & {project: _go3, depManifests: {}}).files.build.tasks

_go3_has_modcache:   strings.Contains(_go3_df, "GOMODCACHE=$PWD/.gomodcache") & true
_go3_has_buildcache: strings.Contains(_go3_df, "GOCACHE=%s/.gobuildcache") & true
_go3_has_prog:       strings.Contains(_go3_df, "GOCACHEPROG=/root/.config/go/gocacheprog") & true
_go3_strips_prog:    strings.Contains(_go3_df, "RUN sed -i '/^GOCACHEPROG=/d' /root/.config/go/env") & true
_go3_dedup_mount:    strings.Count(_go3_df, "--mount=type=cache,target=/root/.cache/go-build,id=/root/.cache/go-build,sharing=shared") & 1

_go3_default_deps:      _go3_tf.default.deps & ["test-compile"]
_go3_default_env:       _go3_tf.default.env.CGO_ENABLED & "0"
_go3_default_publish:   strings.Contains(_go3_tf.default.cmds[0], "cache publish --manifest '{{.TASKFILE_DIR}}/bayt.build.json'") & true
_go3_test_compile_deps: _go3_tf["test-compile"].deps & ["builtin"]
_go3_builtin_cmd:       _go3_tf.builtin.cmds[0] & "{{.BAYTW}} go build ./..."
_go3_test_compile_cmd:  _go3_tf["test-compile"].cmds[0] & "{{.BAYTW}} go test -exec true ./..."

// --- G4: Composing `Go.bakeBuildCache` directly onto `targets.build` produces
// the same stage and taskfile shape as `sayt.#go`.
_go4: go & {
	name: "banking"
	dir:  "octopus/banking"
	targets: {
		"build": Go.bakeBuildCache & {
			env: CGO_ENABLED: "0"
			outs: globs: ["banking"]
			cmd: "builtin": do: "go build ./..."
		}
		"launch":  null
		"release": null
		"verify":  null
	}
}

_go4_df:      (bayt.#dockerComposeGen & {project: _go4, depManifests: {}}).dockerfiles.build
_go4_same_df: (_go4_df == _go3_df) & true

// --- G5: sayt.go defaults: integrate skips remote cache by default (overridable
// via bayt.cache.restoreDeps), build excludes **/*_test.go, and verify retains test inputs.
_go5_m:                (bayt.#manifestGen & {project: _go2, depManifests: {}}).files
_go5_int_no_remote:    (_go5_m.integrate.cache.remote == "none") & true
_go5_build_excl_tests: list.Contains(_go5_m.build.srcs.exclude, "**/*_test.go") & true
_go5_verify_has_tests: list.Contains(_go5_m.verify.srcs.globs, "**/*_test.go") & true
_go5_override_int: go & {
	name: "shelf"
	dir:  "services/shelf"
	targets: {
		"build":     outs: globs: ["shelf"]
		"integrate": bayt.cache.restoreDeps
		"launch":    null
		"release":   null
		"verify":    null
	}
}
_go5_override_m:    (bayt.#manifestGen & {project: _go5_override_int, depManifests: {}}).files
_go5_int_deps_only: (_go5_override_m.integrate.cache.remote == "deps-only") & true

// --- G6: Opt-in via `(sayt.#go & {cacheOverlay: true}).out` mounts `/root/.cache/go-build`
// shared plus `.gobuildcache` target-locked, enables state.cache: true, and runs gocacheprog -overlay.
_go6: (#go & {cacheOverlay: true}).out & {
	name: "banking"
	dir:  "octopus/banking"
	targets: {
		"build": {
			outs: globs: ["banking"]
			cmd: "builtin": do: "go build ./..."
		}
		"launch":  null
		"release": null
		"verify":  null
	}
}
_go6_df:           (bayt.#dockerComposeGen & {project: _go6, depManifests: {}}).dockerfiles.build
_go6_m:            (bayt.#manifestGen & {project: _go6, depManifests: {}}).files.build
_go6_shared_mount: strings.Contains(_go6_df, "--mount=type=cache,target=/root/.cache/go-build,id=/root/.cache/go-build,sharing=shared") & true
_go6_active_mount: strings.Contains(_go6_df, "--mount=type=cache,target=.gobuildcache,id=banking-build:.gobuildcache,sharing=locked") & true
_go6_mount:        (_go6_shared_mount && _go6_active_mount)
_go6_overlay_flag: strings.Contains(_go6_df, "exec /root/.config/go/gocacheprog.bin -overlay \"$@\"") & true
_go6_strips_prog:  strings.Contains(_go6_df, "RUN sed -i '/^GOCACHEPROG=/d' /root/.config/go/env") & true
_go6_state_cache:  _go6_m.state.cache & true
_go6_state_globs:  _go6_m.state.globs & [".gobuildcache/[0-9a-f][0-9a-f]/*"]

_go_bake_checks: {
	g2: {
		mod:         _go2_mod
		no_cache:    _go2_no_cache
		no_prog:     _go2_no_prog
		single_task: _go2_single_task
	}
	g3: {
		has_modcache:      _go3_has_modcache
		has_buildcache:    _go3_has_buildcache
		has_prog:          _go3_has_prog
		strips_prog:       _go3_strips_prog
		dedup_mount:       _go3_dedup_mount
		default_deps:      _go3_default_deps
		default_env:       _go3_default_env
		default_publish:   _go3_default_publish
		test_compile_deps: _go3_test_compile_deps
		builtin_cmd:       _go3_builtin_cmd
		test_compile_cmd:  _go3_test_compile_cmd
	}
	g4: {
		same_df: _go4_same_df
	}
	g5: {
		int_no_remote:    _go5_int_no_remote
		int_deps_only:    _go5_int_deps_only
		build_excl_tests: _go5_build_excl_tests
		verify_has_tests: _go5_verify_has_tests
	}
	g6: {
		mount:        _go6_mount
		overlay_flag: _go6_overlay_flag
		strips_prog:  _go6_strips_prog
		state_cache:  _go6_state_cache
		state_globs:  _go6_state_globs
	}
}
