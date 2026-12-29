#!/usr/bin/env nu
# Tests for fingerprint.nu — content fingerprint CLI.
# Run with: nu fingerprint_test.nu (from plugins/bayt/runtime/).
#
# Each test uses a fresh tempdir. Most tests run in no-git mode
# (compute-fingerprint falls back to glob + per-file sha256), which
# keeps fixtures minimal. One test git-init's its tempdir to exercise
# the git-mode path (ls-files).

use std/assert
use ./fingerprint.nu [closure-hash, closure-hash-try, compute-fingerprint, manifest-fingerprint, manifest-root, outs-present, resolve-manifest, scope-list]
use ./tools.nu [parse-httpcheck-args, parse-portcheck-port]
use ./where.nu [resolve]

const fp_nu = (path self | path dirname | path join "fingerprint.nu")
const bayt_nu = (path self | path dirname | path dirname | path join "bayt.nu")

def main [] {
	print "Running fingerprint.nu tests...\n"

	# roots
	test_a_rooted_project_is_its_own_root
	test_a_nested_project_climbs_to_its_root

	# determinism + sensitivity
	test_a_synthetic_dep_resolves_from_its_parent
	test_a_compiler_source_view_invalidates_generation
	test_local_source_views
	test_cue_replacement_above_project
	test_an_unemitted_srcs_view_contributes_nothing
	test_an_unemitted_other_view_is_an_error
	test_outs_view_chains_through_producer_and_cmd_srcs
	test_multicmd_preserves_per_cmd_excludes
	test_a_dep_stamp_never_narrows_the_image_scope
	test_hash_stable_across_runs
	test_hash_changes_with_content
	if $nu.os-info.name != "windows" {
        test_directory_symlinks_hash_the_link
        test_docker_directory_symlinks_hash_the_link
        test_file_symlinks_track_content
    }
	test_invocation_is_target_scoped
	test_forced_invocation_discards_stamp
	test_declared_environment
	test_unit_settings
	test_docker_hash_differs_from_content
	test_docker_hash_stable_across_runs

	# output modes
	test_quiet_emits_single_hash_line
	test_quiet_json_emits_hash_object
	test_default_emits_per_file_tsv
	test_json_emits_ndjson_rows
	test_docker_dump_has_extra_columns

	# stamp ops
	test_write_then_check_matches
	test_concurrent_stamp_writers
	test_check_misses_when_content_changed
	test_check_misses_when_stamp_missing
	test_check_misses_when_outs_missing
	test_outs_present_passes_check
	test_update_stamp_without_stamp_file_errors
	test_check_mode_is_silent
	test_write_is_atomic

	# input merging
	test_manifest_provides_srcs
	test_positional_unions_with_manifest
	test_dep_change_reaches_the_root
	test_absent_stamp_still_counts_the_dep
	test_stamp_memo_agrees_with_recompute
	test_manifest_spelling_does_not_change_the_hash
	test_cmd_scopes_srcs_to_cmd_entry
	test_exclude_filters_files
	test_no_paths_errors

	# git mode
	test_git_mode_succeeds

	# state: in-place products gate presence like outs
	test_state_absence_fails_check
	test_cached_state_absence_passes_check

	# bracket-class globs (the optional-file idiom: `[m]ise.toml`)
	test_bracket_glob_hashes_matching_file
	test_bracket_glob_hashes_in_git_mode
	test_check_tolerates_missing_optional_bracket_out

	# file stat index
	test_file_index_caching_and_invalidation
	test_closure_hash_try_skips_writes_and_closure_hash_flushes_once
	test_closure_hash_retains_cold_file_hashes_in_memory
	test_scope_list_unions_own_contexts_and_deps
	if $nu.os-info.name != "windows" {
		test_stamped_transitive_dep_is_not_walked
		test_docker_xattr_reads_project_relative_path
	}
	test_unexpanded_root_and_dot_dep_dir
	test_outs_present_symlinks_braces_and_route_parens
	test_extensionless_manifest_plan_and_json_stamp_file
	test_where_unknown_target_and_microcheck_arg_parsing
	test_probe_runs_without_loading_bayt

	print "\nAll fingerprint.nu tests passed!"
}

# --- helpers --------------------------------------------------------

def test_invocation_is_target_scoped [] {
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	write-manifest ($tmp | path join ".bayt/bayt.test.json") []
	let base = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.test.json"])
	let manifest = ($tmp | path join ".bayt/bayt.test.json" | path expand)
	let first = with-env {BAYT_INVOCATION: ({manifest: $manifest, value: {args: ["first"], platform: ""}} | to json --raw)} { run-fp $tmp ["-q" "--manifest" ".bayt/bayt.test.json"] }
	let second = with-env {BAYT_INVOCATION: ({manifest: $manifest, value: {args: ["second"], platform: ""}} | to json --raw)} { run-fp $tmp ["-q" "--manifest" ".bayt/bayt.test.json"] }
	let unrelated = with-env {BAYT_INVOCATION: ({manifest: ($tmp | path join ".bayt/bayt.other.json"), value: {args: ["first"], platform: ""}} | to json --raw)} { run-fp $tmp ["-q" "--manifest" ".bayt/bayt.test.json"] }
	rm -rf $tmp
	for result in [$base $first $second $unrelated] { assert equal $result.exit 0 $result.stderr }
	assert not equal $first.stdout $base.stdout
	assert not equal $first.stdout $second.stdout
	assert equal $base.stdout $unrelated.stdout
}

def test_forced_invocation_discards_stamp [] {
	let tmp = (make-tmp)
	let manifest = ($tmp | path expand | path join "bayt.build.json")
	write-manifest $manifest [] --name build
	let stamp = ($tmp | path join "build.hash")
	let args = ["--manifest" $manifest "--stamp-file" $stamp]
	let invocation = ({manifest: $manifest, value: {args: [], platform: "host"}} | to json -r)
	with-env {BAYT_CACHE_ENABLED: "false"} {
		# Disabling the selected gate must leave dependency stamps usable.
		assert equal (run-fp $tmp [...$args "--update-stamp"]).exit 0
		assert equal (run-fp $tmp $args).exit 0
		with-env {BAYT_INVOCATION: $invocation} {
			with-env {BAYT_CACHE_ENABLED: "true"} {
				assert equal (run-fp $tmp [...$args "--update-stamp"]).exit 0
				assert equal (run-fp $tmp $args).exit 0
			}
			assert equal (run-fp $tmp $args).exit 1
			assert not ($stamp | path exists)
			assert equal (run-fp $tmp [...$args "--update-stamp"]).exit 0
			assert not ($stamp | path exists)
		}
	}
	rm -rf $tmp
}

def test_declared_environment [] {
	let tmp = (make-tmp)
	let m = ($tmp | path join "bayt.build.json")
	write-manifest $m [] --name build --cmds [
		{name: compile, srcs: {globs: [], exclude: [], env: [FP_FLAGS]}}
		{name: package, srcs: {globs: [], exclude: []}}
	]
	open $m | insert srcs.env [FP_TOOLCHAIN] | insert env {FP_MODE: debug} | to json | save -f $m
	hide-env -i FP_FLAGS FP_TOOLCHAIN fp_flags
	let keys = {||
		[[] [--cmd compile] [--cmd package]] | each {|args|
			let r = (run-fp $tmp ["-q" "--manifest" $m ...$args])
			assert equal $r.exit 0 $r.stderr
			$r.stdout
		}
	}
	let absent = (do $keys)
	assert equal $absent (with-env {FP_MODE: "ambient", FP_OTHER: "1"} { do $keys })
	let empty = (with-env {FP_FLAGS: ""} { do $keys })
	let flags = (with-env {FP_FLAGS: "a b"} { do $keys })
	for i in [0 1] {
		assert not equal ($absent | get $i) ($empty | get $i)
		assert not equal ($empty | get $i) ($flags | get $i)
	}
	assert equal $absent.2 $flags.2
	let lower = (with-env {fp_flags: "a b"} { do $keys })
	if $nu.os-info.name == "windows" { assert equal $lower $flags } else { assert equal $lower $absent }
	let changed = (with-env {FP_TOOLCHAIN: "next"} { do $keys })
	# Regeneration changes the assignment in the manifest, even without a srcs.env entry.
	open $m | update env.FP_MODE "release" | to json | save -f $m
	let reassigned = (do $keys)
	for i in [0 1 2] {
		assert not equal ($absent | get $i) ($changed | get $i)
		assert not equal ($absent | get $i) ($reassigned | get $i)
	}
	rm -rf $tmp
}

def test_unit_settings [] {
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	for target in [test integrate] {
		write-manifest ($tmp | path join $".bayt/bayt.($target).json") [] --name $target
	}
	let key = {|target, settings|
		let result = with-env $settings { run-fp $tmp ["-q" "--manifest" $".bayt/bayt.($target).json"] }
		assert equal $result.exit 0 $result.stderr
		$result.stdout
	}
	hide-env -i BATTERY_SEED CASE_FILTER MECHA_GENERATED_FUEL CORTEX_FAST_GENERATED_FUEL HOST_GENERATED_FUEL
	let alpha = (do $key test {GITHUB_SHA: alpha})
	assert not equal $alpha (do $key test {GITHUB_SHA: beta})
	assert equal $alpha (do $key test {GITHUB_SHA: beta, BATTERY_SEED: alpha})
	for name in [CASE_FILTER MECHA_GENERATED_FUEL CORTEX_FAST_GENERATED_FUEL HOST_GENERATED_FUEL] {
		assert not equal $alpha (do $key test {GITHUB_SHA: alpha, $name: "1"})
	}
	assert equal (do $key integrate {BATTERY_SEED: alpha}) (do $key integrate {BATTERY_SEED: beta})
	rm -rf $tmp
}

def test_a_compiler_source_view_invalidates_generation [] {
	let tmp = (make-tmp)
	let app = ($tmp | path join "app")
	mkdir ($tmp | path join ".bayt") ($app | path join ".bayt")
	"old compiler" | save ($tmp | path join "compiler.ts")
	write-synthetic-owner ($tmp | path join ".bayt/bayt.compiler.json") --name compiler --view srcs --view-srcs ["compiler.ts"]
	{name: "program", dir: "app", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [{name: "compiler_srcs", dir: ""}], cmds: []} | to json | save ($app | path join ".bayt/bayt.program.json")
	{name: "generate", dir: "app", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [{name: "program", dir: "app"}], cmds: []} | to json | save ($app | path join ".bayt/bayt.generate.json")
	let before = (run-fp $app ["-q" "--manifest" ".bayt/bayt.generate.json"])
	"new compiler" | save -f ($tmp | path join "compiler.ts")
	let after = (run-fp $app ["-q" "--manifest" ".bayt/bayt.generate.json"])
	rm -rf $tmp
	assert equal $before.exit 0 $before.stderr
	assert equal $after.exit 0 $after.stderr
	assert not equal $before.stdout $after.stdout
}

def bind-compiler [app: path, dir: string, inputs: list<string>] {
  {srcs: [{dir: $dir, target: "compiler", inputs: $inputs}]} | to json | save ($app | path join bayt.local.json)
}

def test_local_source_views [] {
  let tmp = (make-tmp)
  let app = ($tmp | path join app)
  let owner = ($tmp | path join .bayt bayt.compiler.json)
  mkdir ($app | path join .bayt) ($tmp | path join .bayt) ($tmp | path join tool docs)
  "old compiler" | save ($tmp | path join tool compiler.ts)
  "one" | save ($tmp | path join tool docs readme.md)
  '[tools]
"example" = "path:../tool"' | save ($app | path join mise.local.toml)
  "unrelated" | save ($app | path join private.txt)
  write-manifest ($app | path join ".bayt/bayt.generate.json") ["mise.local.toml"] --name generate
  let key = {||
    let r = (run-fp $app ["-q" "--manifest" ".bayt/bayt.generate.json"])
    assert equal $r.exit 0 $r.stderr
    $r.stdout
  }
  let pinned = (do $key)
  "new compiler" | save -f ($tmp | path join tool compiler.ts)
  assert equal (do $key) $pinned
  bind-compiler $app ".." []
  let empty = (run-fp $app ["-q" "--manifest" ".bayt/bayt.generate.json"])
  assert not equal $empty.exit 0
  assert ($empty.stderr | str contains "empty inputs")
  rm ($app | path join bayt.local.json)
  bind-compiler $app ".." ["mise.local.toml", "**/*.cue"]
  let missing = (run-fp $app ["-q" "--manifest" ".bayt/bayt.generate.json"])
  assert not equal $missing.exit 0
  write-synthetic-owner $owner --name compiler --view-srcs ["tool"]
  let view = (open $owner | update synthetics.srcs.outs.exclude ["**/docs/**"])
  $view | to json | save -f $owner
  let local = (do $key)
  assert not equal $pinned $local
  # Image targets reach the checkout binding only through a source view.
  write-synthetic-owner ($app | path join .bayt bayt.setup.json) --name setup --view-srcs ["mise.local.toml"]
  let ci = ($app | path join .bayt bayt.ci.json)
  write-manifest $ci ["private.txt"] --name ci --deps [{name: "setup_srcs", dir: ""}]
  let image = {||
    let result = (closure-hash-try $ci "" false {} "" true false)
    assert $result.ok $result.err
    assert ($"bound:($owner | path expand)!srcs" in $result.memo) ($result.memo | columns | to json -r)
    $result.hash
  }
  let before = (do $image)
  mkdir ($tmp | path join cue.mod) ($tmp | path join sibling)
  'module: "example.com/root@v0", language: version: "v0.18.0"' | save ($tmp | path join cue.mod module.cue)
  'deps: {
    "example.com/compiler@v0": replaceWith: "./tool"
    "example.com/sibling@v0": replaceWith: "./sibling"
  }' | save ($tmp | path join cue.mod local-module.cue)
  "package app" | save ($app | path join main.cue)
  "package sibling" | save ($tmp | path join sibling lib.cue)
  let cue_key = {||
    let result = (run-fp $app ["-q" main.cue])
    assert equal $result.exit 0 $result.stderr
    $result.stdout
  }
  let initial = (do $cue_key)
  let isolated = (run-fp $app ["-q" private.txt])
  assert equal $isolated.exit 0 $isolated.stderr
  "two" | save -f ($tmp | path join tool docs readme.md)
  assert equal (do $key) $local
  assert equal (do $image) $before
  assert equal (do $cue_key) $initial
  "package sibling\nx: 1" | save -f ($tmp | path join sibling lib.cue)
  assert not equal (do $cue_key) $initial
  let sibling = (do $cue_key)
  "third compiler" | save -f ($tmp | path join tool compiler.ts)
  assert not equal (do $key) $local
  assert not equal (do $image) $before
  assert not equal (do $cue_key) $sibling
  assert equal (run-fp $app ["-q" private.txt]).stdout $isolated.stdout
  $view | update synthetics.srcs.visibility "private" | to json | save -f $owner
  let private = (run-fp $app ["-q" "--manifest" ".bayt/bayt.generate.json"])
  assert not equal $private.exit 0
  rm -rf $tmp
}

# Apps without a module of their own import through the checkout's overrides.
def test_cue_replacement_above_project [] {
  let tmp = (make-tmp)
  let app = ($tmp | path join app)
  let local = ($tmp | path join cue.mod local-module.cue)
  mkdir $app ($tmp | path join cue.mod) ($tmp | path join lib)
  'module: "example.com/root@v0", language: version: "v0.18.0"' | save ($tmp | path join cue.mod module.cue)
  'package app' | save ($app | path join main.cue)
  'package lib' | save ($tmp | path join lib lib.cue)
  let key = {||
    let result = (run-fp $app ["-q" "main.cue"])
    assert equal $result.exit 0 $result.stderr
    $result.stdout
  }
  let before = (do $key)
  'deps: "example.com/lib@v0": replaceWith: "./lib"' | save $local
  let redirected = (do $key)
  assert not equal $before $redirected
  assert equal $redirected (do $key)
  "package lib\nx: 1" | save -f ($tmp | path join lib lib.cue)
  assert not equal $redirected (do $key)
  rm $local
  assert equal $before (do $key)
  mkdir ($app | path join cue.mod)
  'module: "example.com/app@v0", language: version: "v0.18.0"' | save ($app | path join cue.mod module.cue)
  let nested = (do $key)
  assert not equal $before $nested
  'deps: "example.com/lib@v0": replaceWith: "./lib"' | save $local
  assert equal $nested (do $key)
  rm -rf $tmp
}

def make-tmp []: nothing -> string {
	mktemp -d
}

# Run fingerprint.nu as a subprocess from $tmp. Args is a list of
# strings so flags like "-q" don't collide with nu's flag parser.
def run-fp [tmp: string, args: list<string>]: nothing -> record {
	let r = (do { cd $tmp; ^nu $fp_nu ...$args } | complete)
	{stdout: $r.stdout, stderr: $r.stderr, exit: $r.exit_code}
}

# Write a minimal bayt manifest. `srcs` / `cmds` / `outs` overridable.
def write-manifest [
	path: string
	srcs: list<string>
	--outs: list<string> = []
	--state: list<string> = []
	--cmds: list = []
	--name: string = "test"
	--deps: list = []
] {
	{
		name: $name
		dir: ""
		srcs: {globs: $srcs, exclude: []}
		outs: {globs: $outs, exclude: []}
		state: {globs: $state}
		chainedDeps: $deps
		cmds: $cmds
	} | to json | save -f $path
}

# Write a manifest carrying a synthetic view, the shape gen_bayt emits: the
# view lives inside `synthetics`, never as a `bayt.<n>_<view>.json` file, and
# it declares no `state`.
def write-synthetic-owner [
	path: string
	--name: string = "owner"
	--view: string = "srcs"
	--view-srcs: list<string> = []
] {
	{
		name: $name
		dir: ""
		srcs: {globs: [], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: []
		synthetics: {
			($view): {
				visibility: "public"
				name: $"($name)_($view)"
				dir: ""
				# A view's file set is its INTERFACE: the generator emits it as
				# `outs` and leaves `srcs` empty. A fixture that puts files in
				# `srcs` asserts a shape that cannot occur.
				srcs: {globs: [], exclude: []}
				outs: {globs: $view_srcs, exclude: []}
				chainedDeps: []
				transitiveDeps: []
				transitiveCrossDeps: []
				cmds: []
			}
		}
	} | to json | save -f $path
}

# A `:X:srcs` dep resolves to its parent manifest's `synthetics` entry. Deriving
# a `bayt.X_srcs.json` path instead finds no file and the whole walk errors, so
# any target whose chain reaches a synthetic cannot be fingerprinted at all.
def test_a_synthetic_dep_resolves_from_its_parent [] {
	print "test a synthetic view dep resolves from its parent manifest..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"payload\n" | save -f ($tmp | path join "viewed.txt")
	"own\n" | save -f ($tmp | path join "own.txt")

	write-synthetic-owner ($tmp | path join ".bayt/bayt.owner.json") --view-srcs ["viewed.txt"]
	write-manifest ($tmp | path join ".bayt/bayt.consumer.json") ["own.txt"] --name "consumer" --deps [
		{name: "owner_srcs", dir: ""}
	]

	let r = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.consumer.json"])
	assert ($r.exit == 0) $"synthetic dep did not resolve: ($r.stderr)"
	let first = $r.stdout

	# The view's own files are folded in: editing one must move the consumer.
	"payload changed\n" | save -f ($tmp | path join "viewed.txt")
	let r2 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.consumer.json"])
	assert ($r2.stdout != $first) "editing the synthetic's srcs did not move the consumer's hash"
	rm -rf $tmp
	print "  ok\n"
}

# A target with `emitsSrcs: false` exports no sources, so it emits no `srcs`
# view and a consumer's `:X:srcs` edge carries no files. Erroring there would
# make any consumer of such a target unfingerprintable.
def test_an_unemitted_srcs_view_contributes_nothing [] {
	print "test a srcs view that was never emitted contributes nothing..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"own\n" | save -f ($tmp | path join "own.txt")
	{
		name: "owner", dir: "", emitsSrcs: false
		srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}
		state: {globs: []}, chainedDeps: [], cmds: []
		synthetics: {bayt: {name: "owner_bayt", dir: "", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, chainedDeps: [], cmds: []}}
	} | to json | save -f ($tmp | path join ".bayt/bayt.owner.json")
	write-manifest ($tmp | path join ".bayt/bayt.consumer.json") ["own.txt"] --name "consumer" --deps [
		{name: "owner_srcs", dir: ""}
	]

	let r = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.consumer.json"])
	assert ($r.exit == 0) $"an unemitted srcs view should contribute nothing: ($r.stderr)"
	rm -rf $tmp
	print "  ok\n"
}

# Only `emitsSrcs: false` explains an absent view. Anything else is a
# generator bug, and dropping the dep would weaken the hash silently.
def test_an_unemitted_other_view_is_an_error [] {
	print "test an absent view with no emitsSrcs reason is an error..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"own\n" | save -f ($tmp | path join "own.txt")
	{
		name: "owner", dir: "", emitsSrcs: true
		srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}
		state: {globs: []}, chainedDeps: [], cmds: []
		synthetics: {srcs: {name: "owner_srcs", dir: "", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, chainedDeps: [], cmds: []}}
	} | to json | save -f ($tmp | path join ".bayt/bayt.owner.json")
	write-manifest ($tmp | path join ".bayt/bayt.consumer.json") ["own.txt"] --name "consumer" --deps [
		{name: "owner_outs", dir: ""}
	]

	let r = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.consumer.json"])
	assert ($r.exit != 0) "an absent `outs` view must not be treated as empty"
	rm -rf $tmp
	print "  ok\n"
}

# An `outs` view is a product of its producer target, so a consumer depending
# on `:launch:outs` must observe changes to `launch`'s upstream `:setup` target
# even when `:setup`'s sources live in `cmds[*].srcs.globs`.
def test_outs_view_chains_through_producer_and_cmd_srcs [] {
	print "test an outs view chains through its producer and cmd srcs..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"[tools]\n# v1\n" | save -f ($tmp | path join ".mise.toml")
	"own\n" | save -f ($tmp | path join "own.txt")
	{
		name: "setup", dir: "", emitsSrcs: true
		srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}
		state: {globs: []}, chainedDeps: []
		cmds: [{name: "builtin", srcs: {globs: ["[.]mise.toml"], exclude: []}}]
		synthetics: {outs: {name: "setup_outs", dir: "", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, chainedDeps: [], cmds: []}}
	} | to json | save -f ($tmp | path join ".bayt/bayt.setup.json")
	{
		name: "launch", dir: "", emitsSrcs: false
		srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}
		state: {globs: []}, cmds: []
		chainedDeps: [{name: "setup_outs", dir: ""}]
		synthetics: {outs: {name: "launch_outs", dir: "", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, chainedDeps: [], cmds: []}}
	} | to json | save -f ($tmp | path join ".bayt/bayt.launch.json")
	write-manifest ($tmp | path join ".bayt/bayt.integrate.json") ["own.txt"] --name "integrate" --deps [
		{name: "launch_outs", dir: ""}
	]

	let before = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.integrate.json"])
	assert ($before.exit == 0) $"unexpected exit: ($before.stderr)"
	"[tools]\n# v2\n" | save -f ($tmp | path join ".mise.toml")
	let after = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.integrate.json"])
	assert ($after.exit == 0) $"unexpected exit: ($after.stderr)"
	assert ($before.stdout != $after.stdout) "editing .mise.toml in setup.cmds[*].srcs did not move integrate's hash through launch_outs"
	rm -rf $tmp
	print "  ok\n"
}

# A stamp is written only at the narrow cmd scope, so consuming one under
# --all-cmds swaps a wide hash for a narrow one. The failure needs a .task/
# tree to appear, so it reaches any host that has run a task and no CI
# workspace check can see it: .task/ is gitignored.
def test_a_dep_stamp_never_narrows_the_image_scope [] {
	print "test a dep stamp does not narrow the image scope..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"own\n" | save -f ($tmp | path join "own.txt")
	"dep\n" | save -f ($tmp | path join "dep.txt")
	write-manifest ($tmp | path join ".bayt/bayt.owner.json") ["dep.txt"] --name "owner"
	write-manifest ($tmp | path join ".bayt/bayt.consumer.json") ["own.txt"] --name "consumer" --deps [
		{name: "owner", dir: ""}
	]

	let clean = (run-fp $tmp ["-q" "--all-cmds" "--manifest" ".bayt/bayt.consumer.json"])
	assert ($clean.exit == 0) $"unexpected exit: ($clean.stderr)"

	mkdir ($tmp | path join ".task/bayt")
	"DEADBEEF\n" | save -f ($tmp | path join ".task/bayt/owner.hash")
	let stamped = (run-fp $tmp ["-q" "--all-cmds" "--manifest" ".bayt/bayt.consumer.json"])

	assert ($clean.stdout == $stamped.stdout) "a stale stamp replaced the recomputed closure under --all-cmds"
	rm -rf $tmp
	print "  ok\n"
}

# --- determinism + sensitivity --------------------------------------

# (1) Same content, two runs → identical hash.
def test_hash_stable_across_runs [] {
	print "test hash stable across runs with unchanged content..."
	let tmp = (make-tmp)
	"alpha\n" | save -f ($tmp | path join "a.txt")
	"beta\n"  | save -f ($tmp | path join "b.txt")

	let r1 = (run-fp $tmp ["-q" "a.txt" "b.txt"])
	let r2 = (run-fp $tmp ["-q" "a.txt" "b.txt"])
	assert ($r1.exit == 0) $"unexpected exit: ($r1.exit): ($r1.stderr)"
	assert ($r1.stdout == $r2.stdout) $"hash drifted: ($r1.stdout) vs ($r2.stdout)"
	rm -rf $tmp
	print "  ok\n"
}

# (2) Content edit → hash changes.
def test_hash_changes_with_content [] {
	print "test hash changes when file content changes..."
	let tmp = (make-tmp)
	"v1\n" | save -f ($tmp | path join "x.txt")
	let r1 = (run-fp $tmp ["-q" "x.txt"])
	"v2\n" | save -f ($tmp | path join "x.txt")
	let r2 = (run-fp $tmp ["-q" "x.txt"])
	assert ($r1.stdout != $r2.stdout) "hash should differ after edit"
	rm -rf $tmp
	print "  ok\n"
}

# (3) --docker rolled-up hash diverges from content-only.
def test_docker_hash_differs_from_content [] {
	print "test --docker hash differs from content-only..."
	let tmp = (make-tmp)
	"data\n" | save -f ($tmp | path join "f.txt")
	let content = (run-fp $tmp ["-q" "f.txt"])
	let docker  = (run-fp $tmp ["-q" "--docker" "f.txt"])
	assert ($content.stdout != $docker.stdout) "hashes should differ"
	rm -rf $tmp
	print "  ok\n"
}

# (4) --docker hash also stable across runs (despite carrying mtime).
def test_docker_hash_stable_across_runs [] {
	print "test --docker hash stable across runs..."
	let tmp = (make-tmp)
	"data\n" | save -f ($tmp | path join "f.txt")
	let r1 = (run-fp $tmp ["-q" "--docker" "f.txt"])
	let r2 = (run-fp $tmp ["-q" "--docker" "f.txt"])
	assert ($r1.stdout == $r2.stdout) $"docker hash drifted: ($r1.stdout) vs ($r2.stdout)"
	rm -rf $tmp
	print "  ok\n"
}

# --- output modes ---------------------------------------------------

# -q emits exactly one line — the rolled-up hash.
def test_quiet_emits_single_hash_line [] {
	print "test -q emits a single hash line..."
	let tmp = (make-tmp)
	"a\n" | save -f ($tmp | path join "a.txt")
	"b\n" | save -f ($tmp | path join "b.txt")
	let r = (run-fp $tmp ["-q" "a.txt" "b.txt"])
	let lines = ($r.stdout | lines | where { |l| not ($l | is-empty) })
	assert (($lines | length) == 1) $"expected 1 line, got ($lines | length)"
	assert (($lines | first | str length) > 0) "hash should be non-empty"
	rm -rf $tmp
	print "  ok\n"
}

# -q --json wraps the hash in a single-line object.
def test_quiet_json_emits_hash_object [] {
	print "test -q --json emits {hash: ...} object..."
	let tmp = (make-tmp)
	"a\n" | save -f ($tmp | path join "a.txt")
	let r = (run-fp $tmp ["-q" "--json" "a.txt"])
	let obj = ($r.stdout | from json)
	assert (($obj | columns) == ["hash"]) $"expected only hash key, got ($obj | columns)"
	rm -rf $tmp
	print "  ok\n"
}

# Default mode emits one TSV row per file.
def test_default_emits_per_file_tsv [] {
	print "test default emits per-file TSV rows..."
	let tmp = (make-tmp)
	"a\n" | save -f ($tmp | path join "a.txt")
	"b\n" | save -f ($tmp | path join "b.txt")
	let r = (run-fp $tmp ["a.txt" "b.txt"])
	let rows = ($r.stdout | lines | where { |l| not ($l | is-empty) })
	assert (($rows | length) == 2) $"expected 2 rows, got ($rows | length)"
	for row in $rows {
		let cols = ($row | split row "\t")
		assert (($cols | length) == 2) $"plain row should have 2 cols, got ($cols | length)"
	}
	rm -rf $tmp
	print "  ok\n"
}

# --json emits NDJSON; each line has sha256 + path.
def test_json_emits_ndjson_rows [] {
	print "test --json emits NDJSON rows..."
	let tmp = (make-tmp)
	"a\n" | save -f ($tmp | path join "a.txt")
	"b\n" | save -f ($tmp | path join "b.txt")
	let r = (run-fp $tmp ["--json" "a.txt" "b.txt"])
	let rows = ($r.stdout | lines | where { |l| not ($l | is-empty) } | each { from json })
	assert (($rows | length) == 2) $"expected 2 NDJSON lines, got ($rows | length)"
	for row in $rows {
		let cols = ($row | columns)
		assert ("sha256" in $cols) "row should have sha256"
		assert ("path"   in $cols) "row should have path"
	}
	rm -rf $tmp
	print "  ok\n"
}

# --docker dump rows carry extra columns (mode/uid:gid/mtime/size).
def test_docker_dump_has_extra_columns [] {
	print "test --docker rows have extra columns..."
	let tmp = (make-tmp)
	"data\n" | save -f ($tmp | path join "f.txt")
	let r = (run-fp $tmp ["--docker" "f.txt"])
	let row = ($r.stdout | str trim)
	let cols = ($row | split row "\t")
	# At least: sha256, mode, user:group, mtime, size, path = 6 columns.
	# Plus xattr when a reader is on PATH = 7. Either is acceptable.
	assert (($cols | length) >= 6) $"docker row should have ≥6 cols, got ($cols | length): ($row)"
	rm -rf $tmp
	print "  ok\n"
}

# --- stamp ops ------------------------------------------------------

# Writers racing on one stamp must all succeed. A target reached through
# several dependents is stamped by several processes at once; with one fixed
# temp name, one writer renames the temp away and the next finds it gone.
def test_concurrent_stamp_writers [] {
	print "test concurrent stamp writers..."
	let tmp = (make-tmp)
	"stable\n" | save -f ($tmp | path join "x.txt")
	let stamp = ($tmp | path join "stamp.hash")
	let runs = (1..16 | par-each { |_|
		run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "x.txt"]
	})
	let failed = ($runs | where exit != 0)
	assert ($failed | is-empty) $"all writers should succeed, ($failed | length) failed: ($failed | first | get stderr? | default '')"
	let c = (run-fp $tmp ["--stamp-file" $stamp "x.txt"])
	assert ($c.exit == 0) "the stamp left behind should match"
	let strays = (ls $tmp | where name =~ 'stamp\.hash\.' | length)
	assert ($strays == 0) $"no temp files should be left behind, found ($strays)"
	rm -rf $tmp
	print "  ok\n"
}

# Write then check round-trips successfully.
def test_write_then_check_matches [] {
	print "test stamp write then check matches..."
	let tmp = (make-tmp)
	"stable\n" | save -f ($tmp | path join "x.txt")
	let stamp = ($tmp | path join "stamp.hash")
	let w = (run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "x.txt"])
	assert ($w.exit == 0) $"write should exit 0, got ($w.exit): ($w.stderr)"
	assert ($stamp | path exists) "stamp should exist after write"
	let c = (run-fp $tmp ["--stamp-file" $stamp "x.txt"])
	assert ($c.exit == 0) $"check should exit 0, got ($c.exit): ($c.stderr)"
	rm -rf $tmp
	print "  ok\n"
}

# After content edit, check exits 1.
def test_check_misses_when_content_changed [] {
	print "test check misses after content edit..."
	let tmp = (make-tmp)
	"v1\n" | save -f ($tmp | path join "x.txt")
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "x.txt"]
	"v2\n" | save -f ($tmp | path join "x.txt")
	let r = (run-fp $tmp ["--stamp-file" $stamp "x.txt"])
	assert ($r.exit == 1) $"check should fail (1) after edit, got ($r.exit)"
	rm -rf $tmp
	print "  ok\n"
}

# Missing stamp file → exit 1.
def test_check_misses_when_stamp_missing [] {
	print "test check misses when stamp file doesn't exist..."
	let tmp = (make-tmp)
	"x\n" | save -f ($tmp | path join "f.txt")
	let r = (run-fp $tmp ["--stamp-file" ($tmp | path join "no.hash") "f.txt"])
	assert ($r.exit == 1) "check on missing stamp should exit 1"
	rm -rf $tmp
	print "  ok\n"
}

# Stamp matches but an outs glob has no files → exit 1.
def test_check_misses_when_outs_missing [] {
	print "test check misses when --outs file is absent..."
	let tmp = (make-tmp)
	"src\n" | save -f ($tmp | path join "src.txt")
	"out\n" | save -f ($tmp | path join "out.txt")
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "src.txt"]
	rm ($tmp | path join "out.txt")
	let r = (run-fp $tmp ["--stamp-file" $stamp "--outs" "out.txt" "src.txt"])
	assert ($r.exit == 1) "check should fail when outs missing"
	rm -rf $tmp
	print "  ok\n"
}

# Stamp matches and outs exist → exit 0.
def test_outs_present_passes_check [] {
	print "test check passes when --outs file exists..."
	let tmp = (make-tmp)
	"src\n" | save -f ($tmp | path join "src.txt")
	"out\n" | save -f ($tmp | path join "out.txt")
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "src.txt"]
	let r = (run-fp $tmp ["--stamp-file" $stamp "--outs" "out.txt" "src.txt"])
	assert ($r.exit == 0) $"check should pass, got ($r.exit): ($r.stderr)"
	rm -rf $tmp
	print "  ok\n"
}

# --update-stamp without --stamp-file errors with a clear message.
def test_update_stamp_without_stamp_file_errors [] {
	print "test --update-stamp without --stamp-file errors..."
	let tmp = (make-tmp)
	"x\n" | save -f ($tmp | path join "f.txt")
	let r = (run-fp $tmp ["--update-stamp" "f.txt"])
	assert ($r.exit != 0) "should error without --stamp-file"
	assert ($r.stderr | str contains "requires --stamp-file") "error should explain"
	rm -rf $tmp
	print "  ok\n"
}

# Both check and write are silent on stdout (exit-code-driven contract).
def test_check_mode_is_silent [] {
	print "test stamp ops produce no stdout..."
	let tmp = (make-tmp)
	"x\n" | save -f ($tmp | path join "f.txt")
	let stamp = ($tmp | path join "s.hash")
	let w = (run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "f.txt"])
	let c = (run-fp $tmp ["--stamp-file" $stamp "f.txt"])
	assert (($w.stdout | str trim) == "") $"write should be silent, got: ($w.stdout)"
	assert (($c.stdout | str trim) == "") $"check should be silent, got: ($c.stdout)"
	rm -rf $tmp
	print "  ok\n"
}

# Stamp writes go through a `.tmp` + rename, so a crash mid-write
# leaves the prior stamp intact. Hard to truly crash-test from nu;
# verify at least that no `.tmp` leftover remains after a clean write.
def test_write_is_atomic [] {
	print "test stamp write leaves no .tmp leftover..."
	let tmp = (make-tmp)
	"x\n" | save -f ($tmp | path join "f.txt")
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "f.txt"]
	assert ($stamp | path exists) "stamp should exist"
	assert (not ($"($stamp).tmp" | path exists)) "no .tmp leftover should remain"
	rm -rf $tmp
	print "  ok\n"
}

# --- input merging --------------------------------------------------

# --manifest provides srcs even without positional paths.
def test_manifest_provides_srcs [] {
	print "test --manifest provides srcs..."
	let tmp = (make-tmp)
	"data\n" | save -f ($tmp | path join "input.txt")
	let m = ($tmp | path join "bayt.test.json")
	write-manifest $m ["input.txt"]
	let r = (run-fp $tmp ["-q" "--manifest" $m])
	assert ($r.exit == 0) $"should succeed: ($r.stderr)"
	assert (($r.stdout | str trim | str length) > 0) "should emit a hash"
	rm -rf $tmp
	print "  ok\n"
}

# Positional paths union with --manifest srcs.
def test_positional_unions_with_manifest [] {
	print "test positional paths union with --manifest..."
	let tmp = (make-tmp)
	"a\n" | save -f ($tmp | path join "a.txt")
	"b\n" | save -f ($tmp | path join "b.txt")
	let m = ($tmp | path join "bayt.test.json")
	write-manifest $m ["a.txt"]

	let m_only   = (run-fp $tmp ["-q" "--manifest" $m])
	let unioned  = (run-fp $tmp ["-q" "--manifest" $m "b.txt"])
	# Adding b.txt via positional must change the hash.
	assert ($m_only.stdout != $unioned.stdout) "positional addition should change hash"
	rm -rf $tmp
	print "  ok\n"
}

# --cmd picks per-cmd srcs; resulting hash differs from target-level.
def test_cmd_scopes_srcs_to_cmd_entry [] {
	print "test --cmd scopes hash to per-cmd srcs..."
	let tmp = (make-tmp)
	"a\n" | save -f ($tmp | path join "a.txt")
	"b\n" | save -f ($tmp | path join "b.txt")
	let m = ($tmp | path join "bayt.test.json")
	write-manifest $m ["a.txt"] --cmds [
		{name: "foo", srcs: {globs: ["b.txt"], exclude: []}}
	]
	let target  = (run-fp $tmp ["-q" "--manifest" $m])
	let cmd_foo = (run-fp $tmp ["-q" "--manifest" $m "--cmd" "foo"])
	assert ($target.exit == 0)  $"target run failed: ($target.stderr)"
	assert ($cmd_foo.exit == 0) $"cmd run failed: ($cmd_foo.stderr)"
	assert ($target.stdout != $cmd_foo.stdout) "target and per-cmd hashes should differ"
	rm -rf $tmp
	print "  ok\n"
}

# --exclude filters files out of the hash input.
def test_exclude_filters_files [] {
	print "test --exclude filters files..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join "src")
	mkdir ($tmp | path join "src/skip")
	"keep\n" | save -f ($tmp | path join "src/k.txt")
	"drop\n" | save -f ($tmp | path join "src/skip/d.txt")

	let with_skip = (run-fp $tmp ["-q" "src"])
	let no_skip   = (run-fp $tmp ["-q" "--exclude" "**/skip/**" "src"])
	assert ($with_skip.stdout != $no_skip.stdout) "excluding files should change hash"
	rm -rf $tmp
	print "  ok\n"
}

# Bare invocation (no paths, no manifest) errors loudly.
def test_no_paths_errors [] {
	print "test no paths + no --manifest errors..."
	let tmp = (make-tmp)
	let r = (run-fp $tmp ["-q"])
	assert ($r.exit != 0) "should error without input"
	assert ($r.stderr | str contains "path required") "error should explain"
	rm -rf $tmp
	print "  ok\n"
}

# --- git mode -------------------------------------------------------

# A tracked file in a git work tree is listed by git ls-files.
# This exercises the git branch of compute-fingerprint (vs. the
# glob+sha256 fallback every other test runs).
# Bracket-class pattern must resolve to its file (no-git mode) — a
# pattern like `[m]ise.toml` is a glob, not a literal, and editing the
# matched file must flip the hash.
def test_bracket_glob_hashes_matching_file [] {
	print "test bracket glob hashes its matching file..."
	let tmp = (make-tmp)
	"[tools]\n# v1\n" | save -f ($tmp | path join "mise.toml")
	let r1 = (run-fp $tmp ["-q" "[m]ise.toml"])
	assert ($r1.exit == 0) $"bracket glob should resolve: ($r1.stderr)"
	let direct = (run-fp $tmp ["-q" "mise.toml"])
	assert ($r1.stdout == $direct.stdout) "bracket glob should hash the same file as the literal"
	"[tools]\n# v2\n" | save -f ($tmp | path join "mise.toml")
	let r2 = (run-fp $tmp ["-q" "[m]ise.toml"])
	assert ($r1.stdout != $r2.stdout) "hash should change when the bracket-matched file changes"
	rm -rf $tmp
	print "  ok\n"
}

# Same contract in git mode: bracket patterns route through the git
# pathspec branch (git ls-files understands them), not the literal
# existence probe.
def test_bracket_glob_hashes_in_git_mode [] {
	print "test bracket glob resolves through git pathspecs..."
	let tmp = (make-tmp)
	"[tools]\n" | save -f ($tmp | path join "mise.toml")
	let init = (do {
		cd $tmp
		^git init -q
		^git -c user.email=t@t -c user.name=t add mise.toml
		^git -c user.email=t@t -c user.name=t commit -q -m init
	} | complete)
	assert ($init.exit_code == 0) $"git init/commit failed: ($init.stderr)"
	let r = (run-fp $tmp ["-q" "[m]ise.toml"])
	assert ($r.exit == 0) $"git-mode bracket glob should succeed: ($r.stderr)"
	assert (not ($r.stderr | str contains "skipping")) $"bracket glob must not be dropped as a missing literal: ($r.stderr)"
	rm -rf $tmp
	print "  ok\n"
}

# Bracket-only outs are the optional-file idiom: absence is a valid state and
# must not fail the stamp check. Guards nushell 0.115, where `path type`
# glob-expands its input, so a bracket out matching nothing errored instead.
# Star globs keep the strict ≥1-match contract (test_check_misses_when_outs_missing).
def test_check_tolerates_missing_optional_bracket_out [] {
	print "test check tolerates absent bracket-only optional out..."
	let tmp = (make-tmp)
	"src\n" | save -f ($tmp | path join "src.txt")
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--stamp-file" $stamp "--update-stamp" "src.txt"]
	let r = (run-fp $tmp ["--stamp-file" $stamp "--outs" "[o]ptional.toml" "src.txt"])
	assert ($r.exit == 0) $"optional bracket out should not fail the check, got ($r.exit): ($r.stderr)"
	rm -rf $tmp
	print "  ok\n"
}

# state entries join the presence probe (never the cache payload): a
# stamped check fails when a state path is deleted, forcing the cmd —
# whose tool owns the restore — to rerun.
def test_state_absence_fails_check [] {
	print "test state absence fails the stamp check..."
	let tmp = (make-tmp)
	"src\n" | save -f ($tmp | path join "src.txt")
	mkdir ($tmp | path join "node_modules")
	"x\n" | save -f ($tmp | path join "node_modules/marker")
	write-manifest ($tmp | path join "m.json") ["src.txt"] --state ["node_modules"]
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--manifest" "m.json" "--stamp-file" $stamp "--update-stamp"]
	let ok = (run-fp $tmp ["--manifest" "m.json" "--stamp-file" $stamp])
	assert ($ok.exit == 0) $"check should pass with state present: ($ok.stderr)"
	rm -rf ($tmp | path join "node_modules")
	let r = (run-fp $tmp ["--manifest" "m.json" "--stamp-file" $stamp])
	assert ($r.exit == 1) "check must fail when a state path is deleted"
	rm -rf $tmp
	print "  ok\n"
}

# state.cache: true represents a mounted build-cache overlay (unmounted when
# container RUN ends). Its absence must NOT fail the stamp check.
def test_cached_state_absence_passes_check [] {
	print "test state.cache: true absence passes the stamp check..."
	let tmp = (make-tmp)
	"src\n" | save -f ($tmp | path join "src.txt")
	{
		name: "build", dir: "",
		srcs: {globs: ["src.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: [".gobuildcache/[0-9a-f][0-9a-f]/*"], exclude: [], cache: true},
		chainedDeps: [], cmds: [],
	} | to json | save -f ($tmp | path join "m.json")
	let stamp = ($tmp | path join "s.hash")
	run-fp $tmp ["--manifest" "m.json" "--stamp-file" $stamp "--update-stamp"]
	let r = (run-fp $tmp ["--manifest" "m.json" "--stamp-file" $stamp])
	rm -rf $tmp
	assert ($r.exit == 0) $"state.cache: true check must pass when mounted cache is absent: ($r.stderr)"
	print "  ok\n"
}

def test_git_mode_succeeds [] {
	print "test git-mode (ls-files + hash-object) succeeds..."
	let tmp = (make-tmp)
	"tracked\n" | save -f ($tmp | path join "t.txt")
	let init = (do {
		cd $tmp
		^git init -q
		^git -c user.email=t@t -c user.name=t add t.txt
		^git -c user.email=t@t -c user.name=t commit -q -m init
	} | complete)
	assert ($init.exit_code == 0) $"git init/commit failed: ($init.stderr)"
	let r = (run-fp $tmp ["-q" "t.txt"])
	assert ($r.exit == 0) $"git-mode hash should succeed: ($r.stderr)"
	assert (($r.stdout | str trim | str length) > 0) "should emit a hash"
	rm -rf $tmp
	print "  ok\n"
}

# A dep contributes its own fingerprint, so a change anywhere in the chain
# reaches the root.
def test_dep_change_reaches_the_root [] {
	print "test a change in a dep moves the dependent's hash..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"leaf\n" | save -f ($tmp | path join "leaf.txt")
	"root\n" | save -f ($tmp | path join "root.txt")
	write-manifest ($tmp | path join ".bayt" "bayt.leaf.json") ["leaf.txt"] --name "leaf"
	write-manifest ($tmp | path join ".bayt" "bayt.root.json") ["root.txt"] --name "root" --deps [{name: "leaf", dir: ""}]

	let before = (run-fp $tmp ["-q" "--manifest" ($tmp | path join ".bayt" "bayt.root.json")])
	"leaf changed\n" | save -f ($tmp | path join "leaf.txt")
	let after = (run-fp $tmp ["-q" "--manifest" ($tmp | path join ".bayt" "bayt.root.json")])
	assert ($before.stdout != $after.stdout) "a dep source change must move the dependent's hash"
	rm -rf $tmp
	print "  ok\n"
}

# With no stamp to read, the dep must still be hashed. Dropping it yields a
# hash that collides across trees differing only inside that dep.
def test_absent_stamp_still_counts_the_dep [] {
	print "test a missing dep stamp does not drop the dep..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"leaf\n" | save -f ($tmp | path join "leaf.txt")
	write-manifest ($tmp | path join ".bayt" "bayt.leaf.json") ["leaf.txt"] --name "leaf"
	write-manifest ($tmp | path join ".bayt" "bayt.root.json") [] --name "root" --deps [{name: "leaf", dir: ""}]
	let mroot = ($tmp | path join ".bayt" "bayt.root.json")

	# No stamps anywhere: the dep must still be walked.
	let a = (run-fp $tmp ["-q" "--manifest" $mroot])
	"leaf changed\n" | save -f ($tmp | path join "leaf.txt")
	let b = (run-fp $tmp ["-q" "--manifest" $mroot])
	assert ($a.stdout != $b.stdout) "with no stamp the dep must still be hashed"
	rm -rf $tmp
	print "  ok\n"
}

# A present stamp is read instead of recomputing, and must agree with what
# recomputation would have produced.
def test_stamp_memo_agrees_with_recompute [] {
	print "test a fresh stamp memo agrees with recomputing the dep..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	mkdir ($tmp | path join ".task" "bayt")
	"leaf\n" | save -f ($tmp | path join "leaf.txt")
	write-manifest ($tmp | path join ".bayt" "bayt.leaf.json") ["leaf.txt"] --name "leaf"
	write-manifest ($tmp | path join ".bayt" "bayt.root.json") [] --name "root" --deps [{name: "leaf", dir: ""}]
	let mroot = ($tmp | path join ".bayt" "bayt.root.json")

	let no_memo = (run-fp $tmp ["-q" "--manifest" $mroot])
	run-fp $tmp ["--manifest" ($tmp | path join ".bayt" "bayt.leaf.json")
	             "--stamp-file" ".task/bayt/leaf.hash" "--update-stamp"]
	let with_memo = (run-fp $tmp ["-q" "--manifest" $mroot])
	assert ($with_memo.stdout == $no_memo.stdout) "reading the memo must equal recomputing"
	rm -rf $tmp
	print "  ok\n"
}

# The manifest is one of its own srcs, so the walk finds it too. Two spellings
# of the same file survive dedup and get hashed twice, moving the digest.
def test_manifest_spelling_does_not_change_the_hash [] {
	print "test relative and absolute --manifest agree..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"x\n" | save -f ($tmp | path join "a.txt")
	let m = ($tmp | path join ".bayt" "bayt.test.json")
	write-manifest $m ["**/*"]
	let absolute = (run-fp $tmp ["-q" "--manifest" $m])
	let relative = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.test.json"])
	assert ($absolute.stdout == $relative.stdout) "path spelling must not change the hash"
	rm -rf $tmp
	print "  ok\n"
}

# The file index memoizes (mtime, size, hash). Unchanged files are served
# from index without re-reading bytes; edits invalidate on mtime/size/content change.
def test_file_index_caching_and_invalidation [] {
	print "test index caches and invalidates on edit..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".task" "bayt")
	"hello\n" | save -f ($tmp | path join "a.txt")
	let r1 = (run-fp $tmp ["-q" "a.txt"])
	assert ($r1.exit == 0) $"first run should succeed: ($r1.stderr)"
	let idx_file = ($tmp | path join ".task" "bayt" "index")
	assert ($idx_file | path exists) "index file should be created"
	let idx = (open $idx_file | from json)
	assert ("a.txt" in $idx) "a.txt should be indexed"
	let expected_h1 = (open --raw ($tmp | path join "a.txt") | hash sha256)
	let cached_hash = ($idx | get "a.txt" | get hash)
	assert ($cached_hash == $expected_h1) "cached hash must match computed file hash"

	sleep 50ms
	"world!\n" | save -f ($tmp | path join "a.txt")
	let expected_h2 = (open --raw ($tmp | path join "a.txt") | hash sha256)
	let r2 = (run-fp $tmp ["-q" "a.txt"])
	assert ($r2.exit == 0) $"second run should succeed: ($r2.stderr)"
	assert ($r1.stdout != $r2.stdout) "hash must change when file is modified"
	let idx2 = (open $idx_file | from json)
	assert (($idx2 | get "a.txt" | get hash) == $expected_h2) "index must be updated with new file hash"
	rm -rf $tmp
	print "  ok\n"
}

# dir "." roots a project at itself: depth 0, as the generator counts it,
# not one segment that would land a level up.
def test_a_rooted_project_is_its_own_root [] {
	print "test a rooted project's manifest resolves to its own dir..."
	# Expanded: Windows roots "/w" on the current drive.
	assert equal (manifest-root "/w/apps/x/.bayt/bayt.build.json" ".") ("/w/apps/x" | path expand)
	assert equal (manifest-root "/w/.bayt/bayt.build.json" "") ("/w" | path expand)
}

def test_a_nested_project_climbs_to_its_root [] {
	print "test a nested project's manifest climbs to the root..."
	assert equal (manifest-root "/w/apps/x/.bayt/bayt.build.json" "apps/x") ("/w" | path expand)
}


def test_directory_symlinks_hash_the_link [] {
    let tmp = (make-tmp)
    mkdir ($tmp | path join "one") ($tmp | path join "two")
    ^ln -s one ($tmp | path join "runtime")
    let first = (run-fp $tmp ["-q" "**"])
    assert ($first.exit == 0) $first.stderr
    let warm = (run-fp $tmp ["-q" "**"])
    assert ($warm.stdout == $first.stdout)
    rm ($tmp | path join "runtime")
    ^ln -s two ($tmp | path join "runtime")
    let changed = (run-fp $tmp ["-q" "**"])
    assert ($changed.exit == 0) $changed.stderr
    assert ($changed.stdout != $first.stdout)
    rm -rf $tmp
}


def test_file_symlinks_track_content [] {
    let tmp = (make-tmp)
    "one" | save ($tmp | path join "target")
    ^ln -s target ($tmp | path join "input")
    let first = (run-fp $tmp ["-q" "input"])
    assert ($first.exit == 0) $first.stderr
    "two" | save -f ($tmp | path join "target")
    let changed = (run-fp $tmp ["-q" "input"])
    assert ($changed.exit == 0) $changed.stderr
    assert ($changed.stdout != $first.stdout)
    rm -rf $tmp
}


def test_docker_directory_symlinks_hash_the_link [] {
    let tmp = (make-tmp)
    mkdir ($tmp | path join "empty")
    ^ln -s empty ($tmp | path join "input")
    let first = (run-fp $tmp ["-q" "--docker" "input"])
    assert ($first.exit == 0) $first.stderr
    "child" | save ($tmp | path join "empty/child")
    let populated = (run-fp $tmp ["-q" "--docker" "input"])
    assert ($populated.exit == 0) $populated.stderr
    assert equal $first.stdout $populated.stdout
    rm -rf $tmp
}

# closure-hash-try evaluates closures in memory without rewriting
# .task/bayt/index, while reading warm entries; closure-hash flushes dirty
# entries across nested dependencies and external source view roots once.
def test_closure_hash_try_skips_writes_and_closure_hash_flushes_once [] {
	print "test closure-hash-try skips index writes while reading warm entries, and closure-hash flushes once..."
	let tmp = (make-tmp)
	let ws = ($tmp | path join "ws")
	let app = ($ws | path join "app")
	let dep = ($ws | path join "dep")
	let tool_dir = ($tmp | path join "ext" "compiler")
	mkdir ($app | path join ".bayt") ($dep | path join ".bayt") $tool_dir
	"alpha\n" | save -f ($app | path join "a.txt")
	"beta\n" | save -f ($app | path join "b.txt")
	"dep\n" | save -f ($dep | path join "dep.txt")
	"tool\n" | save -f ($tool_dir | path join "main.ts")
	mkdir ($tool_dir | path join .bayt)
	write-synthetic-owner ($tool_dir | path join .bayt bayt.compiler.json) --name compiler --view-srcs ["main.ts"]
	"input" | save ($app | path join tool.lock)
	bind-compiler $app "../../ext/compiler" ["tool.lock"]
	{name: "dep", dir: "dep", srcs: {globs: ["dep.txt"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []}
		| to json | save -f ($dep | path join ".bayt" "bayt.dep.json")
	{name: "app", dir: "app", srcs: {globs: ["a.txt" "b.txt" "tool.lock"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [{dir: "dep", name: "dep"}], cmds: []}
		| to json | save -f ($app | path join ".bayt" "bayt.app.json")
	let m = ($app | path join ".bayt" "bayt.app.json")
	let ws_idx_file = ($ws | path join ".task" "bayt" "index")
	let tool_idx_file = ($tool_dir | path join ".task" "bayt" "index")

	let cold_try = (closure-hash-try $m "" false {} "" true false)
	assert $cold_try.ok $cold_try.err
	assert (not ($ws_idx_file | path exists)) "closure-hash-try must not create workspace .task/bayt/index"
	assert (not ($tool_idx_file | path exists)) "closure-hash-try must not create source view .task/bayt/index"

	# Seed app/a.txt into the workspace index with its real (mtime, size), then
	# replace its stored digest with a sentinel to prove closure-hash-try serves
	# warm entries without rewriting .task/bayt/index on disk.
	let seed = (run-fp $ws ["-q" "app/a.txt"])
	assert equal $seed.exit 0 $seed.stderr
	let sentinel = ("0" | fill --character "0" --width 64)
	(open $ws_idx_file | from json | upsert (["app/a.txt" "hash"] | into cell-path) $sentinel | to json) | save -f $ws_idx_file
	let seeded_bytes = (open --raw $ws_idx_file)

	let warm_try = (closure-hash-try $m "" false {} "" true false)
	assert $warm_try.ok $warm_try.err
	assert not equal $warm_try.hash $cold_try.hash "warm sentinel entry must affect closure-hash-try"
	assert equal (open --raw $ws_idx_file) $seeded_bytes "closure-hash-try must not rewrite an existing index"
	assert (not ($tool_idx_file | path exists)) "closure-hash-try must still not create source view .task/bayt/index"

	let persisted = (closure-hash $m "" false {} "" true false)
	assert equal $persisted.hash $warm_try.hash
	let ws_idx = (open $ws_idx_file | from json)
	assert ("app/b.txt" in $ws_idx) "top-level closure-hash must flush own newly hashed entries"
	assert ("dep/dep.txt" in $ws_idx) "top-level closure-hash must flush dependency dirty entries"
	assert ($tool_idx_file | path exists) "top-level closure-hash must flush external source view index"
	assert ("main.ts" in (open $tool_idx_file | from json)) "top-level closure-hash must persist source view dirty entries"
	rm -rf $tmp
	print "  ok\n"
}

def test_closure_hash_retains_cold_file_hashes_in_memory [] {
	print "test closure-hash-try threads newly computed file and source view hashes across cold closures..."
	let tmp = (make-tmp)
	let app1 = ($tmp | path join "app1")
	let app2 = ($tmp | path join "app2")
	let tool_root = ($tmp | path join "ext")
	let tool_dir = ($tool_root | path join "compiler")
	mkdir ($app1 | path join ".bayt") ($app2 | path join ".bayt") $tool_dir
	"tool-code\n" | save -f ($tool_dir | path join "main.ts")
	mkdir ($tool_dir | path join .bayt)
	write-synthetic-owner ($tool_dir | path join .bayt bayt.compiler.json) --name compiler --view-srcs ["main.ts"]
	"input" | save ($app1 | path join tool.lock)
	bind-compiler $app1 "../ext/compiler" ["tool.lock"]
	"input" | save ($app2 | path join tool.lock)
	bind-compiler $app2 "../ext/compiler" ["tool.lock"]
	"two\n" | save -f ($app2 | path join "two.txt")
	{name: "one", dir: ".", srcs: {globs: ["tool.lock"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []}
		| to json | save -f ($app1 | path join ".bayt" "bayt.one.json")
	{name: "two", dir: ".", srcs: {globs: ["tool.lock" "two.txt"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []}
		| to json | save -f ($app2 | path join ".bayt" "bayt.two.json")

	let m1 = ($app1 | path join ".bayt" "bayt.one.json")
	let m2 = ($app2 | path join ".bayt" "bayt.two.json")
	let r1 = (closure-hash-try $m1 "" false {} "" true false {} null null {})
	assert $r1.ok $r1.err
	assert (not ($app1 | path join ".task" "bayt" "index" | path exists))
	assert (not ($tool_dir | path join ".task" "bayt" "index" | path exists))
	let tool_dir_exp = ($tool_dir | path expand)
	assert (($r1.indexes | get -o ([$tool_dir_exp "main.ts"] | into cell-path)) != null) "first closure must retain source view file hashes in indexes"

	let baseline_r2 = (closure-hash-try $m2 "" false $r1.memo "" true false {} null null $r1.indexes)
	let poisoned_indexes = ($r1.indexes | upsert ([$tool_dir_exp "main.ts" "hash"] | into cell-path) ("f" | fill --character "f" --width 64))
	let memoized = (closure-hash-try $m2 "" false $r1.memo "" true false {} null null $poisoned_indexes $r1.trees_by_root)
	assert $memoized.ok $memoized.err
	assert equal $baseline_r2.hash $memoized.hash "a bound view already in the memo needs no index lookup"
	let poisoned_r2 = (closure-hash-try $m2 "" false {} "" true false {} null null $poisoned_indexes)

	let first = (manifest-fingerprint (resolve-manifest $m1))
	let sibling = (resolve-manifest $m2)
	let independent = (manifest-fingerprint $sibling)
	let shared = (manifest-fingerprint $sibling --memo $first.memo)
	assert equal $shared.hash $independent.hash
	assert equal $shared.inputs $independent.inputs
	assert not equal $shared.hash $first.hash
	assert not equal (manifest-fingerprint $sibling --memo $poisoned_r2.memo).hash $shared.hash
	rm -rf $tmp
	assert $baseline_r2.ok $baseline_r2.err
	assert $poisoned_r2.ok $poisoned_r2.err
	assert not equal $baseline_r2.hash $poisoned_r2.hash "second distinct closure must reuse the threaded source view index"
	print "  ok\n"
}

def test_scope_list_unions_own_contexts_and_deps [] {
	print "test scope-list unions own, contexts and deps and normalizes rooted '.'..."
	let root = ("/w" | path expand)
	let nested = {
		root:     $root
		project:  ($root | path join "apps" "web")
		contexts: ["proto" (["apps" "web"] | path join)]
		deps:     [{dir: "libs/core"} {dir: "proto"} {dir: ""}]
	}
	assert equal (scope-list $nested) [
		(["apps" "web"] | path join)
		"proto"
		"libs/core"
		""
	]

	let rooted = {
		root:     $root
		project:  $root
		contexts: []
		deps:     [{dir: "."}]
	}
	assert equal (scope-list $rooted) [""]
	print "  ok\n"
}

# In an A -> B -> C chain where B has no stamp and C has a valid stamp,
# fingerprinting A (content-only, trust stamps) must not walk C's directory.
def test_stamped_transitive_dep_is_not_walked [] {
	print "test stamped transitive dep is not walked..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join "a" ".bayt") ($tmp | path join "b" ".bayt") ($tmp | path join "c" ".bayt") ($tmp | path join "c" ".task" "bayt")
	"a\n" | save -f ($tmp | path join "a" "a.txt")
	"b\n" | save -f ($tmp | path join "b" "b.txt")
	"c\n" | save -f ($tmp | path join "c" "c.txt")
	{name: "lib", dir: "c", srcs: {globs: ["**/*"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []}
		| to json | save -f ($tmp | path join "c" ".bayt" "bayt.lib.json")
	{name: "mid", dir: "b", srcs: {globs: ["**/*"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [{name: "lib", dir: "c"}], cmds: []}
		| to json | save -f ($tmp | path join "b" ".bayt" "bayt.mid.json")
	{name: "top", dir: "a", srcs: {globs: ["**/*"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [{name: "mid", dir: "b"}], cmds: []}
		| to json | save -f ($tmp | path join "a" ".bayt" "bayt.top.json")

	let stamp_c = (run-fp ($tmp | path join "c") ["--manifest" ".bayt/bayt.lib.json" "--stamp-file" ".task/bayt/lib.hash" "--update-stamp"])
	assert equal $stamp_c.exit 0 $stamp_c.stderr
	let baseline = (run-fp ($tmp | path join "a") ["-q" "--manifest" ".bayt/bayt.top.json"])
	assert equal $baseline.exit 0 $baseline.stderr

	^ln -s ($tmp | path join "does-not-exist") ($tmp | path join "c" ".gitignore")
	let with_stamp = (run-fp ($tmp | path join "a") ["-q" "--manifest" ".bayt/bayt.top.json"])
	rm -rf $tmp
	assert equal $with_stamp.exit 0 $"stamped C should not be walked: ($with_stamp.stderr)"
	assert equal $with_stamp.stdout $baseline.stdout
	print "  ok\n"
}

def test_multicmd_preserves_per_cmd_excludes [] {
	print "test multi-cmd target fingerprint preserves files excluded by only one cmd..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"prep-v1\n" | save -f ($tmp | path join "prep.txt")
	"shared-v1\n" | save -f ($tmp | path join "shared.txt")
	{
		name: "build", dir: ".",
		srcs: {globs: ["prep.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [],
		cmds: [
			{name: "prep", do: "prep", srcs: {globs: ["prep.txt", "shared.txt"], exclude: ["shared.txt"]}}
			{name: "compile", do: "compile", srcs: {globs: ["shared.txt"], exclude: []}}
		]
	} | to json | save -f ($tmp | path join ".bayt" "bayt.build.json")

	let h1 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.build.json"])
	assert equal $h1.exit 0 $h1.stderr
	"shared-v2\n" | save -f ($tmp | path join "shared.txt")
	let h2 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.build.json"])
	rm -rf $tmp
	assert equal $h2.exit 0 $h2.stderr
	assert ($h1.stdout != $h2.stdout) "target-wide fingerprint must observe file excluded by prep but read by compile"
	print "  ok\n"
}

def test_docker_xattr_reads_project_relative_path [] {
	print "test --docker xattr reads project-joined file path..."
	let has_xattr = (which xattr | is-not-empty)
	let has_setfattr = ((which getfattr | is-not-empty) and (which setfattr | is-not-empty))
	if not ($has_xattr or $has_setfattr) {
		print "  skip (no xattr CLI)\n"
		return
	}
	let tmp = (make-tmp)
	let sub = ($tmp | path join "sub")
	mkdir $sub
	let f = ($sub | path join "f.txt")
	"payload\n" | save -f $f
	let before = (compute-fingerprint ["f.txt"] [] true $tmp $sub)
	let wrote = if $has_xattr {
		(do { ^xattr -w user.bayt_test v1 $f } | complete).exit_code == 0
	} else {
		(do { ^setfattr -n user.bayt_test -v v1 $f } | complete).exit_code == 0
	}
	if $wrote {
		let after = (compute-fingerprint ["f.txt"] [] true $tmp $sub)
		assert not equal $before.hash $after.hash "xattr on file outside cwd must enter --docker hash"
	}
	rm -rf $tmp
	print "  ok\n"
}

def test_unexpanded_root_and_dot_dep_dir [] {
	print "test unexpanded root and '.' dep dir normalize cleanly..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join "src") ($tmp | path join ".bayt")
	"hello\n" | save -f ($tmp | path join "src/a.txt")
	let direct = (do { cd $tmp; compute-fingerprint ["src/**/*.txt"] [] false "." "." })
	assert (($direct.hash | str length) == 64)

	{name: "leaf", dir: ".", srcs: {globs: ["src/a.txt"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []}
		| to json | save -f ($tmp | path join ".bayt/bayt.leaf.json")
	{name: "top", dir: ".", srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [{name: "leaf", dir: "."}], cmds: []}
		| to json | save -f ($tmp | path join ".bayt/bayt.top.json")
	let res = (do {
		cd $tmp
		closure-hash-try ".bayt/bayt.top.json" "" false {} "" false false {} null {
			root: ".", project: ".", paths: ["src/a.txt"], excludes: [], outs: [], contexts: [], invocation: [],
			deps: [{manifest: ".bayt/bayt.leaf.json", view: "", dir: ".", stamp: ".task/bayt/leaf.hash"}]
		}
	})
	let mfp = (do {
		cd $tmp
		manifest-fingerprint {root: ".", project: ".", paths: ["src/a.txt"], excludes: [], outs: [], contexts: [], deps: []}
	})
	rm -rf $tmp
	assert $res.ok $res.err
	assert (($mfp.hash | str length) == 64)
	print "  ok\n"
}

def test_outs_present_symlinks_braces_and_route_parens [] {
	print "test outs-present handles symlinks, brace alternation, and route-group parens..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join "dist") ($tmp | path join "app/(auth)") ($tmp | path join "app/[slug]")
	"mjs\n" | save -f ($tmp | path join "dist/index.mjs")
	"page\n" | save -f ($tmp | path join "app/(auth)/page.js")
	"slug\n" | save -f ($tmp | path join "app/[slug]/item.js")
	if $nu.os-info.name != "windows" {
		^ln -s "dist/index.mjs" ($tmp | path join "link_file")
		^ln -s "dist" ($tmp | path join "link_dir")
		^ln -s "dist/does-not-exist" ($tmp | path join "dangling_link")
		^mkfifo ($tmp | path join "named_pipe")
	}
	do {
		cd $tmp
		assert (outs-present ["dist/index.{js,mjs}" "app/(auth)/page.js" "app/(auth)/**/*.js"])
		assert (not (outs-present ["dist/missing.{js,mjs}"]))
		assert (not (outs-present ["app/(auth)/missing.js"]))
		if $nu.os-info.name != "windows" {
			assert (outs-present ['app/\[slug\]/*.js' 'app/\(auth\)/page.js'])
			assert (not (outs-present ['app/\(auth\)/missing.js']))
			assert (outs-present ["link_file" "link_dir"])
			assert (not (outs-present ["dangling_link"]))
			assert (not (outs-present ["named_pipe"]))
			assert (not (outs-present ["named_pip*"]))
		}
	}
	rm -rf $tmp
	print "  ok\n"
}

def test_extensionless_manifest_plan_and_json_stamp_file [] {
	print "test extensionless --manifest/--plan and .json/.yaml --stamp-file..."
	let tmp = (make-tmp)
	mkdir ($tmp | path join ".bayt")
	"src\n" | save -f ($tmp | path join "a.txt")
	let extless_manifest = ($tmp | path join "manifest_no_ext")
	write-manifest $extless_manifest ["a.txt"]
	let json_stamp = ($tmp | path join "stamp.json")
	let w = (run-fp $tmp ["--manifest" $extless_manifest "--stamp-file" $json_stamp "--update-stamp"])
	assert equal $w.exit 0 $w.stderr
	let c = (run-fp $tmp ["--manifest" $extless_manifest "--stamp-file" $json_stamp])
	assert equal $c.exit 0 $c.stderr

	if $nu.os-info.name != "windows" {
		let outside = (make-tmp)
		let ext_manifest = ($outside | path join "external.bayt.json")
		write-manifest $ext_manifest ["a.txt"] --name "linked"
		^ln -s $ext_manifest ($tmp | path join ".bayt/bayt.linked.json")
		let linked_fp = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.linked.json"])
		assert equal $linked_fp.exit 0 $linked_fp.stderr
		assert (($linked_fp.stdout | str trim | str length) == 64)
		let bs_manifest = ($tmp | path join '.bayt/bayt.back\slash.json')
		write-manifest $bs_manifest ["a.txt"] --name "bs"
		let bs_fp1 = (run-fp $tmp ["-q" "--manifest" '.bayt/bayt.back\slash.json'])
		write-manifest $bs_manifest ["a.txt"] --name "bs_edited"
		let bs_fp2 = (run-fp $tmp ["-q" "--manifest" '.bayt/bayt.back\slash.json'])
		assert equal $bs_fp1.exit 0 $bs_fp1.stderr
		assert equal $bs_fp2.exit 0 $bs_fp2.stderr
		assert not equal $bs_fp1.stdout $bs_fp2.stdout
		rm -rf $outside
	}

	mkdir ($tmp | path join "docs")
	"v1\n" | save -f ($tmp | path join "docs/draft[1.md")
	write-manifest ($tmp | path join ".bayt/bayt.unclosed.json") ["docs/draft[1.md"] --name "unclosed"
	let uc1 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.unclosed.json"])
	"v2\n" | save -f ($tmp | path join "docs/draft[1.md")
	let uc2 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.unclosed.json"])
	assert equal $uc1.exit 0 $uc1.stderr
	assert equal $uc2.exit 0 $uc2.stderr
	assert not equal $uc1.stdout $uc2.stdout
	if $nu.os-info.name != "windows" {
		write-manifest ($tmp | path join ".bayt/bayt.esc-unclosed.json") ["a.txt" 'docs/draft\[1.md'] --name "esc-unclosed"
		let esc1 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.esc-unclosed.json"])
		"v3\n" | save -f ($tmp | path join "docs/draft[1.md")
		let esc2 = (run-fp $tmp ["-q" "--manifest" ".bayt/bayt.esc-unclosed.json"])
		assert equal $esc1.exit 0 $esc1.stderr
		assert equal $esc2.exit 0 $esc2.stderr
		assert not equal $esc1.stdout $esc2.stdout
	}

	write-manifest ($tmp | path join ".bayt/bayt.release.json") ["a.txt"] --name "release"
	let extless_plan = ($tmp | path join "bake_plan_tmp")
	{
		group: {depot-build: {targets: ["app"]}}
		target: {app: {context: $tmp, target: "release", tags: ["r.example/app:ci"]}}
	} | to json | save -f $extless_plan
	let dp = (do { cd $tmp; ^$nu.current-exe $bayt_nu depot-plan --plan $extless_plan } | complete)
	rm -rf $tmp
	assert equal $dp.exit_code 0 $dp.stderr
	assert ((($dp.stdout | from json) | first | get fingerprint | str length) == 64)
	print "  ok\n"
}

def test_where_unknown_target_and_microcheck_arg_parsing [] {
	print "test where.nu unknown target error and tools.nu microcheck arg parsing..."
	let err = (try { resolve "bogus"; "" } catch { |e| $e.msg })
	assert equal $err "bayt where: unknown target 'bogus' (want root|runtime)"

	let parsed = (parse-httpcheck-args ["-H" "X-Token:abc" "-H" "Authorization: Bearer x:y" "http://127.0.0.1:8080/health"])
	assert equal $parsed.headers ["X-Token" "abc" "Authorization" "Bearer x:y"]
	assert equal $parsed.url "http://127.0.0.1:8080/health"
	assert equal (parse-portcheck-port ["--port=8080"]) "8080"
	assert equal (parse-portcheck-port ["--port" "9090"]) "9090"
	print "  ok\n"
}

# Each probe once loaded all of bayt. Twenty services probed every second kept
# two CPUs busy, and snapcards' browser suites ran up to 24 times slower.
def test_probe_runs_without_loading_bayt [] {
	print "test a host probe runs its checker without bayt.nu..."
	if $nu.os-info.name == "windows" { return }
	let bayt = ($env.FILE_PWD | path dirname)
	let dir = (mktemp -d)
	cp -r ($bayt | path join bin) ($bayt | path join runtime) $dir
	for checker in [httpcheck portcheck] {
		let res = (do { ^($dir | path join bin bayt) microcheck $checker --help } | complete)
		assert equal $res.exit_code 0 $res.stderr
	}
	let closed = (do { ^($dir | path join bin bayt) microcheck portcheck --port 1 } | complete)
	assert ($closed.exit_code != 0)
	rm -rf $dir
	print "  ok\n"
}
