#!/usr/bin/env nu
# Tests for cache.nu — local-FS content-addressable cache.
#
# Each test uses a fresh tempdir for both the project workspace and
# the cache root (BAYT_CACHE_DIR override) so there's zero leakage
# between tests. Synthetic manifests are minimal — just enough to
# exercise resolve-manifest's path-walking + compute-fingerprint's input set.
# Real bayt manifests carry many more fields; cache.nu only consumes
# srcs (via fingerprint.nu) and outs (for restore/store), so the
# minimal shape suffices.
#
# Run with: nu cache_test.nu (from this directory).

use std/assert
use ./fingerprint.nu [resolve-manifest manifest-fingerprint]
use ./cache.nu [expand-globs, unsafe-rel-path?, unit-keys, record-test, forget-test, test-passed, restore-results]

const cache_nu = (path self | path dirname | path join "cache.nu")
const fingerprint_nu = (path self | path dirname | path join "fingerprint.nu")

def main [] {
	hide-env -i BAYT_CACHE_URL BAYT_CACHE_TOKEN BAYT_CACHE_REGISTRY BAYT_CACHE_ENABLED BAYT_CACHE_BATCH
	print "Running cache.nu tests...\n"

	test_unit_inputs
	test_compiled_inputs
	test_miss_runs_cmd_and_stores
	test_outs_exclude_filters_store
	test_outs_exclude_under_a_glob_prefix
	test_hit_restores_and_runs_cmd
	test_hit_full_restores_without_running
	test_full_environment_without_outputs
	test_success_cache
	test_full_keys_each_cmd_apart
	test_glob_srcs_reach_the_cache
	test_cross_dep_without_outs_refuses
	test_cross_dep_ignores_internal_task_stamps
	test_check_hit_restores_and_stamps
	test_check_miss_runs
	test_check_failure_runs
	test_check_missing_state_runs
	test_check_invalidates_missing_dep_state
	test_check_ignores_static_view_deps
	test_check_drops_target_stamp_when_a_dep_runs
	test_check_sees_a_missing_per_cmd_stamp
	test_check_skips_cross_deps_without_a_taskfile
	test_check_drops_only_the_deps_own_stamps
	test_check_state_probe_ignores_checkout_brackets
	test_check_walks_past_stale_dep_stamp
	test_check_trusts_stamp_of_dep_without_bayt
	test_corrupt_entry_degrades_to_miss
	test_disabled_bypasses_entirely
	test_failed_cmd_does_not_pollute_cache
	test_gc_evicts_oldest_to_budget
	test_gc_noop_under_budget
	test_gc_interval
	test_unresolvable_manifest_bypasses
	test_warm_hit_restores_similar_entry
	test_no_similar_flag_no_warm_restore
	test_debug_log_records_decisions
	test_similarity_picks_closest_among_candidates
	test_state_cache_stores_and_restores_with_exclude
	test_check_ignores_missing_cached_dep_state
	test_restore_dep_states_on_run_and_cli
	test_multicmd_stores_target_payload_on_final_cmd_only
	test_multicmd_full_runs_nonfinal_when_final_changes
	test_restore_dep_states_filters_state_only_and_multicmd_stamp
	test_restore_dep_states_tracks_snapshot_keys_and_excludes
	test_restore_dep_states_relative_cache_dir
	test_local_backend_keeps_caching_under_remote_policies
	test_restore_dep_states_propagates_metadata_errors
	test_remote_mode_policies_and_validation
	test_multicmd_per_cmd_exclude_invalidates_final_cache_key
	test_brace_globs_store_and_restore_state
	test_multicmd_publish_skips_when_final_up_to_date
	test_oras_partial_restore_rolls_back
	test_multicmd_overlay_token_refreshes_when_first_skipped
	test_oras_overlapping_state_globs_restore_cleanly
	test_publish_quarantines_corrupt_local_entry
	test_cache_dir_with_wax_metacharacters_restores_status_and_gc
	test_outs_exclude_shallower_than_glob_prefix_and_literal_out
	test_readonly_outs_restore_and_corrupt_warm_entry_reports_miss
	test_unsafe_rel_path_allows_catchall_routes_and_blocks_traversal
	test_extensionless_manifest_and_json_stamp_in_cache
	test_restore_preserves_conflicting_directory_and_anchored_excludes

	print "\nAll cache.nu tests passed!"
}

# Same escape hazard as cache.nu's glob-pat.
def cache-pat [root: path, pat: string]: nothing -> string {
	($root | path join $pat) | str replace -a '\' '/'
}

def make-fixture []: nothing -> record {
	let proj = (mktemp -d)
	let cache = (mktemp -d)
	"hello\n" | save -f ($proj | path join "input.txt")
	let fix = {
		manifest: ($proj | path join "manifest.json")
		input:    ($proj | path join "input.txt")
		output:   ($proj | path join "output.txt")
		project:  $proj
		cache:    $cache
	}
	# Standard manifest for the fixture: srcs = input.txt, outs =
	# output.txt, no deps, no cmds. Tests that need a different shape
	# overwrite $fix.manifest after this returns.
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: []
	} | to json | save -f $fix.manifest
	$fix
}

# Run cache.nu against the fixture's manifest. cmd is passed as a
# single list to avoid nushell's flag parser eating cmd flags like -c
# before they reach cache.nu's `--`.
def run-cache [
	fix: record,
	cmd: list<string>,
	--full,
	--similar,
	--debug: string = "",        # path for BAYT_CACHE_DEBUG
	--user: string = "",         # override $USER for this invocation
	--branch: string = "",       # set BAYT_CACHE_BRANCH
	--cmd-name: string = "",     # run one cmd of a multi-cmd manifest (cache.nu's --cmd)
]: nothing -> record {
	let flags = ([
		(if $full    { ["--full"]    } else { [] }),
		(if $similar { ["--similar"] } else { [] }),
		(if ($cmd_name | is-not-empty) { ["--cmd" $cmd_name] } else { [] }),
	] | flatten)
	mut envs = { BAYT_CACHE_DIR: $fix.cache }
	if ($debug | is-not-empty)  { $envs = ($envs | merge { BAYT_CACHE_DEBUG: $debug }) }
	if ($user | is-not-empty)   { $envs = ($envs | merge { USER: $user }) }
	if ($branch | is-not-empty) { $envs = ($envs | merge { BAYT_CACHE_BRANCH: $branch }) }
	let result = with-env $envs {
		do { cd $fix.project; ^nu $cache_nu run --manifest $fix.manifest ...$flags -- ...$cmd } | complete
	}
	{stdout: $result.stdout, exit: $result.exit_code}
}

# Read the BAYT_CACHE_DEBUG log — JSON lines, one per cache.nu run.
def read-debug-log [path: string]: nothing -> list {
	if not ($path | path exists) { return [] }
	open --raw $path | lines | where { |l| ($l | is-not-empty) } | each { |l| $l | from json }
}

# (1) cold cache → cmd runs → outs land in cache + workspace.
def test_miss_runs_cmd_and_stores [] {
	print "test miss runs cmd and stores outs..."
	let fix = (make-fixture)

	let r = (run-cache $fix [sh -c "echo computed > output.txt && echo MARKER"])
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"
	assert ($r.stdout | str contains "MARKER") "cmd stdout should reach caller on miss"
	assert (($fix.output | path exists)) "output.txt should be written by the cmd"

	# Cache directory has at least one shard with one entry, carrying
	# the full v2 schema (both manifests are required by local-verify).
	let entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" })
	assert ((($entries | length) >= 1)) "expected at least one cache entry after miss"
	let entry = ($entries | first)
	for f in ["outs.manifest.json" "srcs.manifest.json" "metadata.json" "manifest.json"] {
		assert ((($entry | path join $f) | path exists)) $"entry should carry ($f)"
	}
	assert ("inputs" not-in (open ($entry | path join "metadata.json") | columns)) "metadata.json should not carry inputs anymore"
	print "  ok\n"
}

# outs.exclude prunes the store-side glob walk — tool-owned trees
# (node_modules) must not enter the entry payload.
def test_outs_exclude_filters_store [] {
	print "test outs exclude filters stored payload..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["**/package.json"], exclude: ["**/node_modules/**"]}
		state: {globs: []}
		chainedDeps: []
		cmds: []
	} | to json | save -f $fix.manifest
	mkdir ($fix.project | path join "pkg")
	mkdir ($fix.project | path join "node_modules" "dep")
	"{}" | save -f ($fix.project | path join "pkg" "package.json")
	"{}" | save -f ($fix.project | path join "node_modules" "dep" "package.json")

	let r = (run-cache $fix [sh -c "exit 0"])
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"

	let entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	assert ((($entries | length) == 1)) "expected one cache entry"
	let stored = (open (($entries | first) | path join "outs.manifest.json") | get path)
	assert ("pkg/package.json" in $stored) "tracked package.json should be stored"
	assert (($stored | where { |p| $p | str contains "node_modules" } | is-empty)) "excluded node_modules files must not be stored"
	print "  ok\n"
}

# Excludes are project-relative, like the globs. `build/distributions/**`
# under `build/**/*` is the shape the gradle stack declares.
def test_outs_exclude_under_a_glob_prefix [] {
	print "test outs exclude under a glob prefix..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["build/**/*"], exclude: ["build/distributions/**", "build/a**b.js"]}
		state: {globs: []}
		chainedDeps: []
		cmds: []
	} | to json | save -f $fix.manifest

	let r = (run-cache $fix [sh -c "mkdir -p build/libs build/distributions build/a/nest && echo j > build/libs/a.jar && echo t > build/distributions/a.tar && echo n > build/a/nest/b.js && echo x > build/axb.js"])
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"

	let entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	let stored = (open (($entries | first) | path join "outs.manifest.json") | get path)
	assert ("build/libs/a.jar" in $stored) $"the jar should be stored: ($stored)"
	assert (not ("build/distributions/a.tar" in $stored)) $"the excluded archive must not be stored: ($stored)"
	assert ("build/a/nest/b.js" in $stored) $"embedded ** must not exclude nested segment: ($stored)"
	assert (not ("build/axb.js" in $stored)) $"embedded ** should exclude same-segment match: ($stored)"
	print "  ok\n"
}

# (2) warm cache → cmd runs again, but cache pre-restored outs first.
# Verified by deleting output.txt before the second invocation: if
# cache.nu didn't restore it, the cmd would either fail or have
# nothing to find. With restore, the file is present when cmd starts.
def test_hit_restores_and_runs_cmd [] {
	print "test hit restores outs and still runs cmd..."
	let fix = (make-fixture)

	# Populate.
	run-cache $fix [sh -c "echo first > output.txt"]
	# Wipe the workspace output.
	rm $fix.output
	assert (not ($fix.output | path exists)) "precondition: output cleared"

	# Re-run with a cmd that ASSERTS the output is already there (cache
	# restored it before cmd ran), then OVERWRITES it (cmd executed).
	let r = (run-cache $fix [sh -c "test -f output.txt && echo SAW_RESTORED && echo modified > output.txt"])
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"
	assert ($r.stdout | str contains "SAW_RESTORED") "cmd should see restored output before running"
	assert ((open $fix.output | str trim) == "modified") "cmd should have run and overwritten output"
	print "  ok\n"
}

# Corrupt entry (payload truncated after store) → quarantined, treated
# as a miss: the cmd runs again and the entry is re-stored.
def test_corrupt_entry_degrades_to_miss [] {
	print "test corrupt entry quarantined and rerun..."
	let fix = (make-fixture)

	run-cache $fix [sh -c "echo first > output.txt"]
	# Hollow the stored payload: truncate the copied out inside the entry.
	let payloads = (glob (cache-pat $fix.cache "*/*/outs/**/*") --no-dir)
	assert (($payloads | length) >= 1) "precondition: entry payload exists"
	"" | save -f ($payloads | first)
	rm $fix.output

	let r = (run-cache $fix [sh -c "echo repaired > output.txt && echo RAN"])
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"
	assert ($r.stdout | str contains "RAN") "cmd should have rerun (corrupt entry = miss)"
	assert ((open $fix.output | str trim) == "repaired") "workspace out should be the rerun's"
	# Quarantine + re-store: the fresh entry's payload matches the rerun.
	let stored = (glob (cache-pat $fix.cache "*/*/outs/**/*") --no-dir)
	assert (($stored | length) >= 1) "entry should be re-stored after quarantine"
	assert ((open ($stored | first) | str trim) == "repaired") "re-stored payload should be fresh"
	print "  ok\n"
}

# (3) warm cache + --full → cmd is NOT invoked, outs come from cache.
# A multi-cmd target runs one `cache run --cmd <c>` per cmd. Two cmds with
# no srcs of their own share the target's scope, so they must still not
# share an entry: the second would hit the first's (stored before it ran)
# and, under --full, skip. As onhappy-backend's build: composer
# dump-autoload, then the Vite build, whose manifest never got written.
def test_full_keys_each_cmd_apart [] {
	print "test --full keys each cmd of a multi-cmd target apart..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["vendor/autoload.txt", "public/build/manifest.json"], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: [
			{name: "composer", do: "dump", srcs: {globs: [], exclude: []}}
			{name: "builtin", do: "assets", srcs: {globs: [], exclude: []}}
		]
	} | to json | save -f $fix.manifest
	let first = (run-cache $fix [sh -c "mkdir -p vendor && echo autoload > vendor/autoload.txt"] --full --cmd-name composer)
	assert ($first.exit == 0) $"the first cmd should run: ($first.exit)"
	let second = (run-cache $fix [sh -c "echo ASSETS_RAN; mkdir -p public/build && echo '{}' > public/build/manifest.json"] --full --cmd-name builtin)
	assert ($second.exit == 0) $"the second cmd should run: ($second.exit)"
	assert ($second.stdout | str contains "ASSETS_RAN") "the second cmd must not hit the first cmd's entry"
	assert ($fix.project | path join "public" "build" "manifest.json" | path exists) "the second cmd's out should be built"

	# Each cmd's own entry still hits on a rerun.
	rm -rf ($fix.project | path join "vendor") ($fix.project | path join "public")
	let again = (run-cache $fix [sh -c "echo ASSETS_RAN"] --full --cmd-name builtin)
	assert (not ($again.stdout | str contains "ASSETS_RAN")) "a rerun of the same cmd hits its own entry"
	assert ($fix.project | path join "public" "build" "manifest.json" | path exists) "and restores its outs"
	print "  ok\n"
}

def test_success_cache [] {
	let fix = (make-fixture)
	open $fix.manifest | insert cache {test: true, full: true} | update outs.globs [] | to json | save -f $fix.manifest
	let run = { run-cache $fix [sh -c "echo ran"] }
	assert equal (do $run).stdout "ran\n"
	let markers = (glob (cache-pat $fix.cache "tests/*/passed"))
	assert equal ($markers | length) 1
	assert equal (open --raw $markers.0) ($markers.0 | path dirname | path basename)
	assert equal (glob (cache-pat $fix.cache "*/*/srcs.manifest.json")) []
	assert equal (do $run).stdout ""
	"damaged" | save -f $markers.0
	assert equal (do $run).stdout "ran\n"
	let failed = with-env {BAYT_CACHE_ENABLED: "false"} { run-cache $fix [sh -c "exit 7"] }
	assert equal $failed.exit 7
	assert equal (do $run).stdout "ran\n"
	open $fix.manifest | update outs.globs [output.txt] | to json | save -f $fix.manifest
	assert not equal (do $run).exit 0
	assert equal (run-cache $fix [sh -c "echo report > output.txt"]).exit 0
	rm $fix.output
	assert equal (do $run).stdout ""
	assert equal (open --raw $fix.output | str trim) "report"
	rm -rf $fix.cache $fix.project
}

def test_full_environment_without_outputs [] {
	let fix = (make-fixture)
	open $fix.manifest | insert srcs.env [BUILD_MODE] | update outs.globs [] | to json | save -f $fix.manifest
	let run = {|mode|
		let result = with-env {BUILD_MODE: $mode} { run-cache $fix [sh -c "echo ran"] --full }
		assert equal $result.exit 0
		$result.stdout | str trim
	}
	assert equal (do $run "debug") "ran"
	assert equal (do $run "release") "ran"
	assert equal (do $run "debug") ""
	rm -rf $fix.cache $fix.project
}

def test_hit_full_restores_without_running [] {
	print "test hit + --full restores without running cmd..."
	let fix = (make-fixture)

	run-cache $fix [sh -c "echo from-cache > output.txt"]
	rm $fix.output

	# A failing cmd that would print something on execution. If --full
	# works, neither the failure nor the print is observed.
	let r = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; exit 99"] --full)
	assert ($r.exit == 0) $"--full should short-circuit success regardless of cmd: ($r.exit)"
	assert (not ($r.stdout | str contains "SHOULD_NOT_RUN")) "cmd should never have run"
	assert ((open $fix.output | str trim) == "from-cache") "output should come from cache, not cmd"
	print "  ok\n"
}

# A glob in srcs must reach the cache. Every real manifest has one
# (`src/**/*.kt`), while the fixture above names its src as a literal,
# which never enters the globbing branch — the branch where a relative
# root cut the head off an absolute project path, so every host
# invocation bypassed and every test here still passed.
def test_glob_srcs_reach_the_cache [] {
	print "test glob srcs reach the cache..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join "src")
	"hello\n" | save -f ($fix.project | path join "src" "a.txt")
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["src/**/*.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: []
	} | to json | save -f $fix.manifest

	run-cache $fix [sh -c "echo from-cache > output.txt"]
	rm $fix.output

	# A bypass stores nothing, so this --full run would miss and execute.
	let r = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; exit 99"] --full)
	assert ($r.exit == 0) $"a glob-keyed entry should hit: exit ($r.exit)"
	assert (not ($r.stdout | str contains "SHOULD_NOT_RUN")) "cmd should never have run"
	assert ((open $fix.output | str trim) == "from-cache") "output should come from the cache"
	print "  ok\n"
}

# A cross-project dep must leave its outs before its dependent runs. Its
# runner is skipped where the dep project has no `.bayt`, so a dep skipped
# where it should have built would otherwise let this target build on nothing.
def test_cross_dep_without_outs_refuses [] {
	print "test cross dep without outs refuses..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "libs_dep", dir: "libs/dep", outs: {globs: ["out/lib.txt"], exclude: []}}]
		cmds: []
	} | to json | save -f $fix.manifest

	let r = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; echo built > output.txt"])
	assert ($r.exit != 0) "a cross dep with no outs should stop the target"
	assert (not ($r.stdout | str contains "SHOULD_NOT_RUN")) "the cmd should never have run"
	assert (not ($fix.output | path exists)) "nothing should have been built"

	mkdir ($fix.project | path join "libs" "dep" "out")
	"lib\n" | save -f ($fix.project | path join "libs" "dep" "out" "lib.txt")
	let ok = (run-cache $fix [sh -c "echo built > output.txt"])
	assert ($ok.exit == 0) $"with the dep's outs present the target should run: exit ($ok.exit)"
	assert ($fix.output | path exists) "output should have been built"
	print "  ok\n"
}

# Internal task stamps (.task/bayt/*.hash) are not runtime build artifacts and
# must not cause a cross-dep check failure in containers where task did not run.
def test_cross_dep_ignores_internal_task_stamps [] {
	print "test cross dep ignores internal task stamps..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "libs_dep", dir: "libs/dep", outs: {globs: ["out/lib.txt", ".task/bayt/build.hash"], exclude: []}}]
		cmds: []
	} | to json | save -f $fix.manifest

	mkdir ($fix.project | path join "libs" "dep" "out")
	"lib\n" | save -f ($fix.project | path join "libs" "dep" "out" "lib.txt")
	# Notice: .task/bayt/build.hash is intentionally NOT created on disk.
	let ok = (run-cache $fix [sh -c "echo built > output.txt"])
	assert ($ok.exit == 0) $"target should run despite missing .task stamp: exit ($ok.exit)"
	assert ($fix.output | path exists) "output should have been built"
	print "  ok\n"
}

# `cache.nu check` against the fixture, as a cache.full target's `if:` runs it.
def run-check [fix: record, --manifest: string = "", --outs-only]: nothing -> record {
	let m = (if ($manifest | is-empty) { $fix.manifest } else { $manifest })
	let only = (if $outs_only { ["--outs-only"] } else { [] })
	let result = with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu check --manifest $m --stamp-file .task/bayt/test.hash ...$only } | complete
	}
	{exit: $result.exit_code, stderr: $result.stderr}
}

# A hit answers yes and leaves the target as its own run would have: outs
# restored and the stamp written, since a task skipped by `if:` never reaches
# its stamping defer. The next check answers from the stamp alone.
def test_check_hit_restores_and_stamps [] {
	print "test check hit restores and stamps..."
	let fix = (make-fixture)
	run-cache $fix [sh -c "echo from-cache > output.txt"] --full
	rm $fix.output

	let r = (run-check $fix --outs-only)
	assert ($r.exit == 10) $"a hit should answer 10: ($r.exit) ($r.stderr)"
	assert ((open $fix.output | str trim) == "from-cache") "the hit should restore the outs"
	let stamp = ($fix.project | path join ".task" "bayt" "test.hash")
	assert ($stamp | path exists) "the hit should write the stamp"

	rm -rf $fix.cache
	let again = (run-check $fix --outs-only)
	assert ($again.exit == 10) $"a matching stamp should answer 10 without the cache: ($again.exit)"
	with-env {BAYT_CACHE_ENABLED: "false"} {
		assert equal (run-check $fix --outs-only).exit 0
		assert not ($stamp | path exists)
	}
	print "  ok\n"
}

def test_check_miss_runs [] {
	print "test check miss runs..."
	let fix = (make-fixture)
	let r = (run-check $fix --outs-only)
	assert ($r.exit == 0) $"a miss should answer 0: ($r.exit) ($r.stderr)"
	assert (not ($fix.output | path exists)) "a miss should restore nothing"
	print "  ok\n"
}

# The `if:` skips on 10 alone, so a check that cannot run must not answer 10.
def test_check_failure_runs [] {
	print "test check failure runs..."
	let fix = (make-fixture)
	let r = (run-check $fix --outs-only --manifest ($fix.project | path join "missing.json"))
	assert ($r.exit != 10) "a failing check must not answer 10"
	print "  ok\n"
}

# A restore brings back outs, not state; a target whose state is gone has to
# run to rebuild it.
def test_check_missing_state_runs [] {
	print "test check missing state runs..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: ["tool_state"]}
		chainedDeps: []
		cmds: []
	} | to json | save -f $fix.manifest
	run-cache $fix [sh -c "echo from-cache > output.txt"] --full
	rm $fix.output

	let r = (run-check $fix --outs-only)
	assert ($r.exit == 0) $"with state missing the target should run: ($r.exit) ($r.stderr)"
	print "  ok\n"
}

# Without --outs-only the check never skips: a target with a consumer needs
# its deps to rebuild their state for a consumer that misses. Its outs live
# inside the dep's state dir (composer's vendor/autoload.php inside setup's
# vendor/), so the check drops the dep's stamps while the state is visibly
# missing, before the restore recreates the dir and would fake it, and still
# restores the outs. Any dep that runs may rewrite those outs, so the check
# never stamps: the target's own `cache run --full` restores them again after
# the deps and stamps it.
def test_check_invalidates_missing_dep_state [] {
	print "test check invalidates a dep whose state is missing..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt")
	let setup = {
		name: "setup"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		# An optional (bracket-only) pattern with no match counts as present, as
		# in the stamp check's own outs-present; only vendor decides.
		state: {globs: ["vendor", "[o]ptional.lock"]}
		chainedDeps: []
		cmds: [{name: "composer", do: "composer install", srcs: {globs: [], exclude: []}}, {name: "npm", do: "npm ci", srcs: {globs: [], exclude: []}}]
	}
	$setup | to json | save -f ($fix.project | path join ".bayt" "bayt.setup.json")
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["vendor/autoload.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "setup", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest
	mkdir ($fix.project | path join "vendor")
	run-cache $fix [sh -c "echo from-cache > vendor/autoload.txt"] --full
	let stamps = ($fix.project | path join ".task" "bayt")
	mkdir $stamps
	for st in ["setup" "setup.composer" "setup.npm" "setup.docs"] { "stale\n" | save -f ($stamps | path join $"($st).hash") }
	# A fresh checkout: the stamps came back from a CI cache, vendor/ did not.
	rm -rf ($fix.project | path join "vendor")

	let r = (run-check $fix)
	assert ($r.exit == 0) $"without --outs-only the check must never answer 10: ($r.exit) ($r.stderr)"
	assert ((open ($fix.project | path join "vendor" "autoload.txt") | str trim) == "from-cache") "the hit should still restore the outs first"
	for st in ["setup" "setup.composer" "setup.npm"] {
		assert (not ($stamps | path join $"($st).hash" | path exists)) $"the dep's stamp ($st) should be dropped"
	}
	assert ($stamps | path join "setup.docs.hash" | path exists) "a dotted sibling target's stamp is not the dep's"
	assert (not ($stamps | path join "test.hash" | path exists)) "without --outs-only the check never stamps"

	# go-task now runs the dep, which rewrites the out they share; the
	# target's own `cache run --full` then restores it again and skips.
	"from-setup\n" | save -f ($fix.project | path join "vendor" "autoload.txt")
	let run = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; echo rebuilt > vendor/autoload.txt"] --full)
	assert ($run.exit == 0) $"the target's cache run should hit: ($run.exit)"
	assert (not ($run.stdout | str contains "SHOULD_NOT_RUN")) "an exact hit skips the cmd"
	assert ((open ($fix.project | path join "vendor" "autoload.txt") | str trim) == "from-cache") "the run restores the out over what the dep wrote"

	# With the state present nothing is dropped, and still nothing is stamped.
	"fresh\n" | save -f ($stamps | path join "setup.hash")
	let again = (run-check $fix)
	assert ($again.exit == 0) $"without --outs-only the check must never answer 10: ($again.exit)"
	assert ($stamps | path join "setup.hash" | path exists) "a dep whose state is present keeps its stamp"
	assert (not ($stamps | path join "test.hash" | path exists)) "without --outs-only the check never stamps"
	print "  ok\n"
}

# A single-cmd dep has only `<name>.hash`: the generator makes per-cmd tasks
# (and stamps) only for several cmds with a `do`. `setup.builtin.hash` would
# be a sibling target named `setup.builtin`, so it stays.
def test_check_drops_only_the_deps_own_stamps [] {
	print "test check drops only the dep's own stamps..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt")
	{
		name: "setup", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: ["vendor"]}
		chainedDeps: []
		cmds: [{name: "builtin", do: "true", srcs: {globs: [], exclude: []}}]
	} | to json | save -f ($fix.project | path join ".bayt" "bayt.setup.json")
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "setup", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest
	let stamps = ($fix.project | path join ".task" "bayt")
	mkdir $stamps
	for st in ["setup" "setup.builtin"] { "stale\n" | save -f ($stamps | path join $"($st).hash") }
	let r = (run-check $fix)
	assert ($r.exit == 0) $"without --outs-only the check must never answer 10: ($r.exit) ($r.stderr)"
	assert (not ($stamps | path join "setup.hash" | path exists)) "the dep's own stamp should be dropped"
	assert ($stamps | path join "setup.builtin.hash" | path exists) "a single-cmd dep has no per-cmd stamp to drop"
	print "  ok\n"
}

# The state probe runs from the dep's dir: rooted under a checkout path with
# a `[`, `vendor` would read as an optional bracket pattern and pass.
def test_check_state_probe_ignores_checkout_brackets [] {
	print "test check state probe ignores brackets in the checkout path..."
	let outer = (mktemp -d)
	let proj = ($outer | path join "proj[1]")
	mkdir ($proj | path join ".bayt")
	"hello\n" | save -f ($proj | path join "input.txt")
	let fix = {
		manifest: ($proj | path join "manifest.json")
		input:    ($proj | path join "input.txt")
		output:   ($proj | path join "output.txt")
		project:  $proj
		cache:    (mktemp -d)
	}
	{
		name: "setup", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: ["vendor"]}
		chainedDeps: []
		cmds: []
	} | to json | save -f ($proj | path join ".bayt" "bayt.setup.json")
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "setup", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest
	let stamps = ($proj | path join ".task" "bayt")
	mkdir $stamps
	"stale\n" | save -f ($stamps | path join "setup.hash")
	let r = (run-check $fix)
	assert ($r.exit == 0) $"without --outs-only the check must never answer 10: ($r.exit) ($r.stderr)"
	assert (not ($stamps | path join "setup.hash" | path exists)) "missing state under a bracketed checkout path must still drop the stamp"
	print "  ok\n"
}

# A target stamp from an earlier run survives only while no dep is going to
# run: a dep that reruns (here, its stamp lost while its state is present)
# may rewrite a shared out, and `status:` passing on the old stamp would skip
# the target's second restore.
def test_check_drops_target_stamp_when_a_dep_runs [] {
	print "test check drops the target stamp when a dep is going to run..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt")
	{
		name: "setup", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: ["vendor"]}
		chainedDeps: []
		cmds: []
		taskfile: {incremental: true}
	} | to json | save -f ($fix.project | path join ".bayt" "bayt.setup.json")
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "setup", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest
	mkdir ($fix.project | path join "vendor")
	"built\n" | save -f $fix.output
	let stamps = ($fix.project | path join ".task" "bayt")
	# Both built and stamped, as a finished `task` run leaves them.
	do { cd $fix.project; ^nu $fingerprint_nu --manifest ($fix.project | path join ".bayt" "bayt.setup.json") --stamp-file .task/bayt/setup.hash --update-stamp }
	do { cd $fix.project; ^nu $fingerprint_nu --manifest $fix.manifest --stamp-file .task/bayt/test.hash --update-stamp }

	let kept = (run-check $fix)
	assert ($kept.exit == 0) $"without --outs-only the check must never answer 10: ($kept.exit) ($kept.stderr)"
	assert ($stamps | path join "test.hash" | path exists) "with no dep going to run, the target keeps its stamp"

	# A stamp written by a run on other inputs: present, but its status: misses.
	"0123stale\n" | save -f ($stamps | path join "setup.hash")
	let stale = (run-check $fix)
	assert ($stale.exit == 0) $"without --outs-only the check must never answer 10: ($stale.exit) ($stale.stderr)"
	assert (not ($stamps | path join "test.hash" | path exists)) "a dep with a stale stamp is going to run, so the target's stamp goes"

	do { cd $fix.project; ^nu $fingerprint_nu --manifest ($fix.project | path join ".bayt" "bayt.setup.json") --stamp-file .task/bayt/setup.hash --update-stamp }
	do { cd $fix.project; ^nu $fingerprint_nu --manifest $fix.manifest --stamp-file .task/bayt/test.hash --update-stamp }
	rm ($stamps | path join "setup.hash")
	let r = (run-check $fix)
	assert ($r.exit == 0) $"without --outs-only the check must never answer 10: ($r.exit) ($r.stderr)"
	assert (not ($stamps | path join "test.hash" | path exists)) "a dep with no stamp is going to run, so the target's stamp goes"
	print "  ok\n"
}

# A multi-cmd dep runs per-cmd tasks gated by `<name>.<cmd>.hash`: one of
# them missing means that cmd reruns, even with the aggregate stamp in place.
def test_check_sees_a_missing_per_cmd_stamp [] {
	print "test check sees a multi-cmd dep's missing per-cmd stamp..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt")
	let setup_manifest = ($fix.project | path join ".bayt" "bayt.setup.json")
	{
		name: "setup", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: [{name: "composer", do: "composer install", srcs: {globs: ["input.txt"], exclude: []}}, {name: "npm", do: "npm ci", srcs: {globs: ["input.txt"], exclude: []}}]
		taskfile: {incremental: true}
	} | to json | save -f $setup_manifest
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "setup", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest
	"built\n" | save -f $fix.output
	let stamps = ($fix.project | path join ".task" "bayt")
	do {
		cd $fix.project
		^nu $fingerprint_nu --manifest $setup_manifest --cmd composer --stamp-file .task/bayt/setup.composer.hash --update-stamp
		^nu $fingerprint_nu --manifest $setup_manifest --cmd npm --stamp-file .task/bayt/setup.npm.hash --update-stamp
		^nu $fingerprint_nu --manifest $setup_manifest --stamp-file .task/bayt/setup.hash --update-stamp
		^nu $fingerprint_nu --manifest $fix.manifest --stamp-file .task/bayt/test.hash --update-stamp
	}
	let kept = (run-check $fix)
	assert ($stamps | path join "test.hash" | path exists) $"with every per-cmd stamp current the target keeps its stamp: ($kept.stderr)"

	rm ($stamps | path join "setup.npm.hash")
	let r = (run-check $fix)
	assert ($r.exit == 0) $"without --outs-only the check must never answer 10: ($r.exit) ($r.stderr)"
	assert (not ($stamps | path join "test.hash" | path exists)) "a missing per-cmd stamp means that cmd reruns, so the target's stamp goes"
	print "  ok\n"
}

# A cross-project dep runs through a runner that skips it when the dep's
# project has no Taskfile.yml, so there it cannot rewrite anything and the
# target keeps its stamp; with the file present it runs (here, always).
def test_check_skips_cross_deps_without_a_taskfile [] {
	print "test check skips cross-project deps whose runner would skip..."
	let fix = (make-fixture)
	let dep = ($fix.project | path join "libs" "dep")
	mkdir ($dep | path join ".bayt")
	{
		name: "build", project: "libs_dep", dir: "libs/dep"
		srcs: {globs: [], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: []
		taskfile: {incremental: false}
	} | to json | save -f ($dep | path join ".bayt" "bayt.build.json")
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "libs_dep", dir: "libs/dep"}]
		cmds: []
	} | to json | save -f $fix.manifest
	"built\n" | save -f $fix.output
	let stamps = ($fix.project | path join ".task" "bayt")
	do { cd $fix.project; ^nu $fingerprint_nu --manifest $fix.manifest --stamp-file .task/bayt/test.hash --update-stamp }

	let kept = (run-check $fix)
	assert ($kept.exit == 0) $"without --outs-only the check must never answer 10: ($kept.exit) ($kept.stderr)"
	assert ($stamps | path join "test.hash" | path exists) "a cross dep whose runner skips keeps the target's stamp"

	"version: '3'\n" | save -f ($dep | path join "Taskfile.yml")
	let r = (run-check $fix)
	assert (not ($stamps | path join "test.hash" | path exists)) "with its Taskfile.yml the non-incremental cross dep runs, so the target's stamp goes"
	print "  ok\n"
}

# A `_srcs` (or `_bayt`) edge is a static view with no runnable task behind
# it: nothing would rebuild the producer's state or restamp it, so the walk
# does not follow it.
def test_check_ignores_static_view_deps [] {
	print "test check ignores static view deps..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt")
	{
		name: "setup"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: ["vendor"]}
		chainedDeps: []
		cmds: []
		synthetics: {srcs: {
			name: "setup_srcs", project: "test_proj", dir: "", activate: ""
			srcs: {globs: [], exclude: []}
			outs: {globs: ["input.txt"], exclude: []}
			state: {globs: []}
			chainedDeps: []
			cmds: []
		}}
	} | to json | save -f ($fix.project | path join ".bayt" "bayt.setup.json")
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "setup_srcs", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest
	let stamps = ($fix.project | path join ".task" "bayt")
	mkdir $stamps
	"kept\n" | save -f ($stamps | path join "setup.hash")
	let r = (run-check $fix)
	assert ($r.exit == 0) $"without --outs-only the check must never answer 10: ($r.exit) ($r.stderr)"
	assert ($stamps | path join "setup.hash" | path exists) "a _srcs edge must not drop the producer's stamps"
	print "  ok\n"
}

# The check runs before the deps, so a dep's stamp can predate an edit to
# the dep. Trusting it would reproduce the consumer's old key and skip.
def test_check_walks_past_stale_dep_stamp [] {
	print "test check walks past a stale dep stamp..."
	hide-env -i DEP_COMPILE_FLAGS
	let fix = (make-fixture)
	let dep = ($fix.project | path join "libs" "dep")
	mkdir ($dep | path join ".bayt")
	"v1\n" | save -f ($dep | path join "a.txt")
	{
		name: "build"
		project: "libs_dep"
		dir: "libs/dep"
		env: {DEP_COMPILE_FLAGS: "release"}
		srcs: {globs: ["a.txt"], exclude: [], env: [DEP_COMPILE_FLAGS]}
		outs: {globs: [], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: []
	} | to json | save -f ($dep | path join ".bayt" "bayt.build.json")
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "libs_dep", dir: "libs/dep"}]
		cmds: []
	} | to json | save -f $fix.manifest

	# Both built and stamped, as a finished `task` run leaves them.
	with-env {DEP_COMPILE_FLAGS: release} { cd $dep; ^nu $fingerprint_nu --manifest ($dep | path join ".bayt" "bayt.build.json") --stamp-file .task/bayt/build.hash --update-stamp }
	"built\n" | save -f $fix.output
	do { cd $fix.project; ^nu $fingerprint_nu --manifest $fix.manifest --stamp-file .task/bayt/test.hash --update-stamp }
	assert ((run-check $fix --outs-only).exit == 10) "a built, unedited tree should answer 10"

	let reconfigured = with-env {DEP_COMPILE_FLAGS: "-g"} { run-check $fix --outs-only }
	assert equal $reconfigured.exit 0 "a changed environment must invalidate the consumer before the dep runs"

	# Edit the dep; its stamp is not refreshed until it runs.
	"v2\n" | save -f ($dep | path join "a.txt")
	let r = (run-check $fix --outs-only)
	assert ($r.exit == 0) $"an edited dep should make the consumer run: ($r.exit)"
	print "  ok\n"
}

# A container COPYs a dep's outs and stamp but never its `.bayt`. With no
# manifest to walk, the dep cannot run here either, so its stamp stands.
def test_check_trusts_stamp_of_dep_without_bayt [] {
	print "test check trusts the stamp of a dep without .bayt..."
	let fix = (make-fixture)
	let dep = ($fix.project | path join "libs" "dep")
	mkdir ($dep | path join ".task" "bayt")
	"0123abcd" | save -f ($dep | path join ".task" "bayt" "build.hash")
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "libs_dep", dir: "libs/dep"}]
		cmds: []
	} | to json | save -f $fix.manifest
	"built\n" | save -f $fix.output
	do { cd $fix.project; ^nu $fingerprint_nu --manifest $fix.manifest --stamp-file .task/bayt/test.hash --update-stamp }

	let r = (run-check $fix --outs-only)
	assert ($r.exit == 10) $"a stamped consumer of a .bayt-less dep should answer 10: ($r.exit) ($r.stderr)"
	print "  ok\n"
}

# (4) BAYT_CACHE_ENABLED=false → cmd runs, no cache reads or writes.
def test_disabled_bypasses_entirely [] {
	print "test BAYT_CACHE_ENABLED=false bypasses cache..."
	let fix = (make-fixture)

	let result = with-env { BAYT_CACHE_DIR: $fix.cache, BAYT_CACHE_ENABLED: "false" } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $fix.manifest -- sh -c "echo bypassed > output.txt" } | complete
	}
	assert ($result.exit_code == 0) "bypass should still propagate cmd exit"
	# No shard dirs created — cache wasn't touched.
	let shards = (glob (cache-pat $fix.cache "*") | where { |p| ($p | path type) == "dir" })
	assert (($shards | is-empty)) "cache root should remain empty when disabled"
	print "  ok\n"
}

# Build a fake cache dir with N entries of `bytes_each` bytes apiece,
# mtimes set so entry-1 is oldest, entry-N is newest. Returns the cache
# root. Used by gc tests to set up deterministic eviction scenarios.
def make-fake-cache [n: int, bytes_each: int]: nothing -> path {
	let root = (mktemp -d)
	mkdir ($root | path join "ab")
	for i in 1..$n {
		let hash = $"abc($i)defabcdefabcdefabcdefabcdefabcdef"
		let entry = ($root | path join "ab" | path join $hash)
		mkdir ($entry | path join "outs")
		let blob = ($entry | path join "outs" | path join "blob")
		let stamp = $"2025-01-0($i) 00:00:00"
		"" | fill -w $bytes_each -c x | save -f $blob
		# Older index → older mtime.
		touch --modified --date $stamp $entry
	}
	$root
}

# Run cache.nu gc against a synthetic cache, returning the entry hashes
# that survived (sorted).
def gc-survivors [root: path, max_size: int, --if-due, --interval: string = "3600"]: nothing -> list<string> {
	let args = if $if_due { ["--if-due"] } else { [] }
	let r = (with-env { BAYT_CACHE_DIR: $root, BAYT_CACHE_MAX_SIZE: ($max_size | into string), BAYT_CACHE_GC_INTERVAL: $interval } {
		do { ^nu $cache_nu gc ...$args } | complete
	})
	assert ($r.exit_code == 0) $"gc failed: ($r.stderr)"
	ls ($root | path join "ab") | get name | each { |p| $p | path basename } | sort
}

# (6) gc must evict oldest-mtime entries first until total ≤ budget.
def test_gc_evicts_oldest_to_budget [] {
	print "test gc evicts oldest entries until under budget..."
	# 5 entries × 1MB ~= 5.2MB on disk (with dir overhead); budget 3MB
	# requires evicting the 3 oldest, leaving abc4 + abc5.
	let root = (make-fake-cache 5 1048576)
	let survivors = (gc-survivors $root 3145728)
	assert (($survivors | length) <= 3) $"too many survivors: ($survivors)"
	# Surviving entries must be the newest by mtime — abc4, abc5 at
	# minimum (we may keep abc3 if disk-overhead math leaves room).
	assert ("abc4defabcdefabcdefabcdefabcdefabcdef" in $survivors) "abc4 (newer) should survive"
	assert ("abc5defabcdefabcdefabcdefabcdefabcdef" in $survivors) "abc5 (newest) should survive"
	assert (not ("abc1defabcdefabcdefabcdefabcdefabcdef" in $survivors)) "abc1 (oldest) should be evicted"
	print "  ok\n"
}

# (7) gc under budget must be a no-op (don't touch anything).
def test_gc_noop_under_budget [] {
	print "test gc no-op when total is under budget..."
	let root = (make-fake-cache 3 1048576)   # ~3.2MB total
	let survivors = (gc-survivors $root 10485760)   # 10MB budget
	assert (($survivors | length) == 3) $"all 3 entries should survive: ($survivors)"
	print "  ok\n"
}

def test_gc_interval [] {
	print "test automatic gc throttles only completed scans..."
	let root = (make-fake-cache 2 8192)
	let stamp = ($root | path join "_gc_stamp")
	let invalid = (with-env { BAYT_CACHE_DIR: $root, BAYT_CACHE_GC_INTERVAL: "1h" } {
		do { ^nu $cache_nu gc --if-due } | complete
	})
	assert ($invalid.exit_code != 0 and ($invalid.stderr | str contains "BAYT_CACHE_GC_INTERVAL"))
	with-env { BAYT_CACHE_NO_GC: "true" } { gc-survivors $root 0 --if-due | ignore }
	assert not ($stamp | path exists)
	gc-survivors $root 1048576 --if-due | ignore
	let before = (ls -D $stamp | get 0.modified)
	assert equal (gc-survivors $root 0 --if-due --interval "" | length) 2
	assert equal (ls -D $stamp | get 0.modified) $before
	assert equal (gc-survivors $root 0 | length) 0

	for date in ["2025-01-01 00:00:00" "2099-01-01 00:00:00"] {
		let cache = (make-fake-cache 1 8192)
		let file = ($cache | path join "_gc_stamp")
		touch $file
		touch --modified --date $date $file
		assert equal (gc-survivors $cache 0 --if-due | length) 0
		let age = ((date now) - (ls -D $file | get 0.modified))
		assert ($age >= 0sec and $age < 1hr)
	}
	let cache = (make-fake-cache 1 8192)
	touch ($cache | path join "_gc_stamp")
	assert equal (gc-survivors $cache 0 --if-due --interval "0" | length) 0
	print "  ok"
}

# (9) On exact-match miss, lookup falls back to a similar cached entry
# (same project+target with overlapping inputs / metadata) and
# restores its outs as a warm starting state. The cmd then runs on
# top of that state — not skipped, just given a head start.
def test_warm_hit_restores_similar_entry [] {
	print "test --similar restores closest entry on exact miss..."
	let fix = (make-fixture)

	# First run with input "v1" → caches under K_v1.
	"v1" | save -f $fix.input
	run-cache $fix [sh -c "echo from-v1 > output.txt"] --similar

	let v1_entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" })
	assert ((($v1_entries | length) >= 1)) "v1 entry should be cached"

	# Change input to "v2" → exact-match miss, but the v1 entry shares
	# user/branch/day so similarity > 0. Wipe output.txt first so we
	# can tell whether the warm restore actually placed it back.
	"v2" | save -f $fix.input
	rm $fix.output

	# With --similar, cache.nu finds v1 as the closest entry, restores
	# it, then runs cmd which sees the warm v1 output before producing v2.
	let r = (run-cache $fix [sh -c "test -f output.txt && cat output.txt | tr -d '\\n' && echo ' SAW_WARM' && echo from-v2 > output.txt"] --similar)
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"
	assert ($r.stdout | str contains "SAW_WARM") "cmd should see warm-restored output before running"
	assert ($r.stdout | str contains "from-v1") "warm restore should have placed v1's output"
	assert ((open $fix.output | str trim) == "from-v2") "cmd should have run and produced v2"

	let final_entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" })
	assert ((($final_entries | length) >= 2)) "v2 entry should now be cached alongside v1"
	print "  ok\n"
}

# (11) BAYT_CACHE_DEBUG appends a structured trace per invocation;
# tests can read it and assert on the actual decisions cache.nu made.
# Verifies the debug record's shape AND that mode/status reflect the
# actual flag combination on each call.
def test_debug_log_records_decisions [] {
	print "test BAYT_CACHE_DEBUG records decisions for inspection..."
	let fix = (make-fixture)
	let log = ($fix.project | path join "debug.jsonl")

	# Three invocations covering MISS / HIT / WARM:
	"v1" | save -f $fix.input
	run-cache $fix [sh -c "echo from-v1 > output.txt"] --debug $log              # MISS run
	run-cache $fix [sh -c "echo from-v1 > output.txt"] --debug $log              # HIT run
	"v2" | save -f $fix.input
	run-cache $fix [sh -c "echo from-v2 > output.txt"] --similar --debug $log   # WARM (similar finds v1)

	let records = (read-debug-log $log)
	assert ((($records | length) == 3)) $"expected 3 records, got: ($records | length)"

	let r1 = ($records | get 0)
	let r2 = ($records | get 1)
	let r3 = ($records | get 2)

	assert ($r1.status == "MISS") $"first run should be MISS, got ($r1.status)"
	assert ($r1.mode == "run")     $"first run mode should be 'run', got ($r1.mode)"

	assert ($r2.status == "HIT")  $"second run should be HIT, got ($r2.status)"
	assert ($r2.mode == "run")    $"second run mode should be 'run', got ($r2.mode)"
	assert ($r2.key == $r1.key)   "exact-hit should reuse the same key"

	assert ($r3.status == "WARM")             $"third run should be WARM, got ($r3.status)"
	assert ($r3.mode == "run+similar")        $"third run mode should be 'run+similar', got ($r3.mode)"
	assert ($r3.key != $r1.key)                "WARM means a different key than the v1 entry"
	assert ($r3.warm_winner_score > 0)         "WARM score must be positive"
	assert ($r3.warm_candidate_count >= 1)     "WARM should report >=1 candidate considered"
	assert ($r3.warm_winner != null)           "WARM winner metadata should be populated"

	print "  ok\n"
}

# (12) When several candidates exist, scoring picks the one with the
# best metadata match. Three entries — A and C have my user/branch,
# B has someone else's — query input doesn't match any entry's
# content, so the difference is purely metadata.
#
# Score breakdown for each candidate (today's entries all share day):
#   A: my user (50) + my branch (30) + day (5) = 85
#   B: day (5)                                 = 5
#   C: my user (50) + my branch (30) + day (5) = 85
# A and C tie on score. The local-similar implementation breaks ties
# by glob order; tests assert "winner.user == me + winner.branch ==
# mine" without depending on which of A/C is picked.
def test_similarity_picks_closest_among_candidates [] {
	print "test similarity picks the closest candidate among many..."
	let fix = (make-fixture)
	let log = ($fix.project | path join "debug.jsonl")

	# Three distinct inputs → three distinct cache keys → three
	# distinct entries.
	"contentA" | save -f $fix.input
	run-cache $fix [sh -c "echo A > output.txt"] --user "me"    --branch "mine"
	"contentB" | save -f $fix.input
	run-cache $fix [sh -c "echo B > output.txt"] --user "other" --branch "theirs"
	"contentC" | save -f $fix.input
	run-cache $fix [sh -c "echo C > output.txt"] --user "me"    --branch "mine"

	# Query with input "Q" — no entry has this content, so exact-match
	# misses and similar fires.
	"contentQ" | save -f $fix.input
	rm -f $log
	run-cache $fix [sh -c "echo new > output.txt"] --user "me" --branch "mine" --similar --debug $log

	let records = (read-debug-log $log)
	assert ((($records | length) == 1)) $"expected 1 record, got ($records | length)"
	let r = ($records | first)

	assert ($r.status == "WARM") $"expected WARM, got ($r.status)"
	assert ($r.warm_candidate_count == 3) $"expected 3 candidates, got ($r.warm_candidate_count)"
	# Winner must have matched our user + branch — A or C, never B.
	assert ($r.warm_winner.user == "me")     $"winner user should be 'me', got ($r.warm_winner.user)"
	assert ($r.warm_winner.branch == "mine") $"winner branch should be 'mine', got ($r.warm_winner.branch)"
	# Score should reflect user 50 + branch 30 + day 5 = 85.
	assert ($r.warm_winner_score >= 85.0) $"winner score should be >=85, got ($r.warm_winner_score)"

	print "  ok\n"
}

# (10) WITHOUT --similar, an exact-miss does NOT restore any warm
# entry — the opt-in semantics matter. Same setup as above; cmd
# should NOT see any pre-existing output.txt.
def test_no_similar_flag_no_warm_restore [] {
	print "test no --similar flag -> no warm restore on miss..."
	let fix = (make-fixture)

	"v1" | save -f $fix.input
	run-cache $fix [sh -c "echo from-v1 > output.txt"]

	"v2" | save -f $fix.input
	rm $fix.output

	# Without --similar: pure miss, cmd runs from a clean workspace.
	let r = (run-cache $fix [sh -c "test ! -f output.txt && echo COLD && echo from-v2 > output.txt"])
	assert ($r.exit == 0) $"unexpected exit: ($r.exit)"
	assert ($r.stdout | str contains "COLD") "without --similar, cmd should see no pre-restored output"
	print "  ok\n"
}

# (8) Unresolvable manifest (file missing, malformed JSON, etc.) must
# bypass the cache, run the cmd raw, propagate its exit code, and
# never write a cache entry. Regression cover for the host-side
# `just sayt build` failure where resolve-manifest's underlying
# `open <manifest>` would error before gradle even ran. The narrower
# "missing literal in srcs" case is now warned + skipped by
# fingerprint.nu's compute-fingerprint itself; bypass is the broader fallback
# for anything resolve-manifest can't make sense of.
def test_unresolvable_manifest_bypasses [] {
	print "test unresolvable manifest bypasses cache..."
	let fix = (make-fixture)
	# Manifest path doesn't exist — resolve-manifest's `open` errors,
	# the try-catch in cache.nu's main run catches it and routes to
	# the bypass branch.
	let bogus_manifest = ($fix.project | path join "does-not-exist.json")

	let result = with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $bogus_manifest -- sh -c "echo BYPASSED && exit 0" } | complete
	}
	assert ($result.exit_code == 0) $"expected bypass + exit 0, got: ($result.exit_code)"
	assert ($result.stdout | str contains "BYPASSED") "cmd should run on bypass"
	let entries = (try { glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" } } catch { [] })
	assert (($entries | is-empty)) "bypass should NOT write a cache entry"
	print "  ok\n"
}

# (5) failed cmd must NOT publish a cache entry (storing on failure
# would let bad outputs satisfy future hits).
def test_failed_cmd_does_not_pollute_cache [] {
	print "test failed cmd does not pollute cache..."
	let fix = (make-fixture)

	let r = (run-cache $fix [sh -c "echo partial > output.txt; exit 7"])
	assert ($r.exit == 7) $"failure exit should propagate: ($r.exit)"
	# Should be no published entry. _tmp may exist (mktemp scratch);
	# the real entries live in <shard>/<hash>/ dirs.
	let entries = (
		glob (cache-pat $fix.cache "*/*")
		| where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") }
	)
	assert (($entries | is-empty)) "no entry should be published for a failed cmd"
	print "  ok\n"
}

# Gap 1: state.cache: true stores state.globs (honoring state.exclude separately
# from outs.exclude) and restores them on hit without polluting outs.
def test_state_cache_stores_and_restores_with_exclude [] {
	print "test state.cache: true stores and restores state honoring state.exclude..."
	let fix = (make-fixture)
	{
		name: "build"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["bin/app"], exclude: []}
		state: {globs: [".gobuildcache/**/*"], exclude: [".gobuildcache/.shared/**"], cache: true}
		chainedDeps: []
		cmds: []
	} | to json | save -f $fix.manifest

	let r1 = (run-cache $fix [sh -c "mkdir -p bin .gobuildcache/ab .gobuildcache/.shared && echo bin > bin/app && echo active > .gobuildcache/ab/entry && echo pool > .gobuildcache/.shared/dead"])
	assert ($r1.exit == 0) $"initial run failed: ($r1.exit)"

	let entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	assert (($entries | length) == 1) "expected one entry"
	let stored = (open (($entries | first) | path join "outs.manifest.json") | get path)
	assert ("bin/app" in $stored) $"outs should be stored: ($stored)"
	assert (".gobuildcache/ab/entry" in $stored) $"cached state should be stored: ($stored)"
	assert (not (".gobuildcache/.shared/dead" in $stored)) $"excluded .shared must not be stored: ($stored)"

	rm -rf ($fix.project | path join "bin") ($fix.project | path join ".gobuildcache")
	let r2 = (run-cache $fix [sh -c "test -f bin/app && test -f .gobuildcache/ab/entry && echo BOTH_RESTORED"] --full)
	assert ($r2.exit == 0) $"full restore failed: ($r2.exit)"
	assert (not ($r2.stdout | str contains "BOTH_RESTORED")) "--full skips cmd after restoring"
	assert (($fix.project | path join "bin" "app") | path exists)
	assert (($fix.project | path join ".gobuildcache" "ab" "entry") | path exists)
	assert (not (($fix.project | path join ".gobuildcache" ".shared" "dead") | path exists))
	print "  ok\n"
}

# prepare-deps must NOT drop stamps for a dep whose state has cache: true
# when that mounted state is absent on disk.
def test_check_ignores_missing_cached_dep_state [] {
	print "test check ignores missing state for state.cache: true dep..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	{
		name: "build"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["bin/app"], exclude: []}
		state: {globs: [".gobuildcache/**/*"], exclude: [], cache: true}
		chainedDeps: []
		cmds: []
	} | to json | save -f ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}]
		cmds: []
	} | to json | save -f $fix.manifest

	mkdir ($fix.project | path join "bin")
	"app\n" | save -f ($fix.project | path join "bin" "app")
	let build_fp = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($build_fp.exit_code == 0) $build_fp.stderr
	run-cache $fix [sh -c "echo out > output.txt"] --full
	rm ($fix.project | path join "output.txt")

	let r = (do { cd $fix.project; with-env { BAYT_CACHE_DIR: $fix.cache } { ^nu $cache_nu check --manifest $fix.manifest --stamp-file ".task/bayt/test.hash" } } | complete)
	assert ($r.exit_code == 0) $"check failed: ($r.stderr)"
	assert (($fix.project | path join ".task" "bayt" "build.hash") | path exists) "state.cache: true dep stamp must NOT be dropped"
	print "  ok\n"
}

# Gap 2: restore-dep-states restores missing state.cache: true dep state via
# .task/bayt/<dep>.hash during both `cache run` and `cache restore-deps`.
def test_restore_dep_states_on_run_and_cli [] {
	print "test restore-dep-states restores upstream state on run and restore-deps..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	let build_manifest = ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "build"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["bin/app"], exclude: []}
		state: {globs: [".gobuildcache/ab/*"], exclude: [], cache: true}
		chainedDeps: []
		cmds: []
	} | to json | save -f $build_manifest
	{
		name: "integrate"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}]
		cmds: []
		cache: {full: false, similar: false, remote: "deps-only"}
	} | to json | save -f $fix.manifest

	# Build stores bin/app + .gobuildcache/ab/obj in cache and stamps build.hash.
	let b = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $build_manifest -- sh -c "mkdir -p bin .gobuildcache/ab && echo app > bin/app && echo cached_obj > .gobuildcache/ab/obj" } | complete
	})
	assert ($b.exit_code == 0) $b.stderr
	let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($st.exit_code == 0) $st.stderr

	# Simulate FROM :build container runtime: BuildKit mount is gone (.gobuildcache missing),
	# while build.hash + .bayt/bayt.build.json are on disk.
	rm -rf ($fix.project | path join ".gobuildcache")
	let r = (run-cache $fix [sh -c "test -f .gobuildcache/ab/obj && cat .gobuildcache/ab/obj"])
	assert ($r.exit == 0) $"integrate run failed: ($r.exit)"
	assert ($r.stdout | str contains "cached_obj") "integrate should see restored build state before running"
	# On local FS, deps-only preserves local target caching (2 entries); remote
	# deps-only skips integrate's remote GET/PUT (covered in test_remote_mode_policies_and_validation).
	let entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	assert (($entries | length) == 2) $"expected local FS to keep integrate target caching under deps-only, got: ($entries)"

	# Also verify standalone `cache.nu restore-deps --manifest ...`.
	rm -rf ($fix.project | path join ".gobuildcache")
	let cli = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $fix.manifest } | complete
	})
	assert ($cli.exit_code == 0) $cli.stderr
	assert (($fix.project | path join ".gobuildcache" "ab" "obj") | path exists) "restore-deps CLI should restore state"
	print "  ok\n"
}

# Gap 4: multi-cmd target only stores target-level outs/state on the final cmd.
def test_multicmd_stores_target_payload_on_final_cmd_only [] {
	print "test multi-cmd stores target outs/state only on final cmd..."
	let fix = (make-fixture)
	{
		name: "test"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["out/final.txt"], exclude: []}
		state: {globs: [".gobuildcache/ab/*"], exclude: [], cache: true}
		chainedDeps: []
		cmds: [
			{name: "step1", do: "echo step1", srcs: {globs: [], exclude: []}}
			{name: "step2", do: "echo step2", srcs: {globs: [], exclude: []}}
		]
	} | to json | save -f $fix.manifest

	let s1 = (run-cache $fix [sh -c "mkdir -p out .gobuildcache/ab && echo premature > out/final.txt && echo s > .gobuildcache/ab/entry"] --cmd-name step1)
	assert ($s1.exit == 0)
	let entries1 = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	assert (($entries1 | is-empty)) $"non-final cmd must not store cache entries: ($entries1)"

	let s2 = (run-cache $fix [sh -c "echo final > out/final.txt"] --cmd-name step2)
	assert ($s2.exit == 0)
	let entries2 = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	assert (($entries2 | length) == 1)
	let all_paths = ($entries2 | each { |e| open ($e | path join "outs.manifest.json") | get path } | flatten)
	assert ("out/final.txt" in $all_paths)
	assert (".gobuildcache/ab/entry" in $all_paths)
	print "  ok\n"
}

# Multi-cmd --full: on a clean checkout when step2 inputs change while step1
# inputs stay identical, step1 must NOT skip via an empty hit and must still
# generate the intermediate file that step2 consumes.
def test_multicmd_full_runs_nonfinal_when_final_changes [] {
	print "test multi-cmd --full runs non-final cmd on clean checkout when final inputs change..."
	let fix = (make-fixture)
	"v1\n" | save -f ($fix.project | path join "step2.txt")
	{
		name: "build"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["out/final.txt"], exclude: []}
		state: {globs: []}
		chainedDeps: []
		cmds: [
			{name: "prep", do: "prep", srcs: {globs: [], exclude: []}}
			{name: "compile", do: "compile", srcs: {globs: ["step2.txt"], exclude: []}}
		]
	} | to json | save -f $fix.manifest

	let p1 = (run-cache $fix [sh -c "mkdir -p out && echo inter_v1 > out/inter.txt"] --full --cmd-name prep)
	assert ($p1.exit == 0)
	let c1 = (run-cache $fix [sh -c "cat out/inter.txt > out/final.txt"] --full --cmd-name compile)
	assert ($c1.exit == 0)

	# Clean checkout + only final cmd's input changed -> prep must still run so compile sees out/inter.txt.
	rm -rf ($fix.project | path join "out")
	"v2\n" | save -f ($fix.project | path join "step2.txt")
	let p2 = (run-cache $fix [sh -c "mkdir -p out && echo inter_v2 > out/inter.txt"] --full --cmd-name prep)
	assert ($p2.exit == 0)
	assert (($fix.project | path join "out" "inter.txt") | path exists) "non-final cmd must run and produce intermediate output"
	let c2 = (run-cache $fix [sh -c "test -f out/inter.txt && cp out/inter.txt out/final.txt"] --full --cmd-name compile)
	assert ($c2.exit == 0)
	assert ((open ($fix.project | path join "out" "final.txt") | str trim) == "inter_v2")
	print "  ok\n"
}

# restore-dep-states restores ONLY declared state (honoring state.exclude)
# and uses <dep>.<last_cmd>.hash when the dep is multi-cmd, without clobbering
# downstream-modified outs like bin/app.
def test_restore_dep_states_filters_state_only_and_multicmd_stamp [] {
	print "test restore-dep-states restores state-only with exclude and multi-cmd final stamp..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	"step1\n" | save -f ($fix.project | path join "one.txt")
	"step2\n" | save -f ($fix.project | path join "two.txt")
	let build_manifest = ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "build"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["bin/app"], exclude: []}
		state: {globs: [".gobuildcache/**/*"], exclude: [".gobuildcache/skip/**"], cache: true}
		chainedDeps: []
		cmds: [
			{name: "prep", do: "prep", srcs: {globs: ["one.txt"], exclude: []}}
			{name: "compile", do: "compile", srcs: {globs: ["two.txt"], exclude: []}}
		]
	} | to json | save -f $build_manifest
	{
		name: "integrate"
		project: "test_proj"
		dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: [], exclude: []}
		state: {globs: []}
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}]
		cmds: []
		cache: {full: false, similar: false, remote: "readwrite"}
	} | to json | save -f $fix.manifest

	let s1 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $build_manifest --cmd prep -- sh -c "echo prep" } | complete
	})
	assert ($s1.exit_code == 0) $s1.stderr
	let s2 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $build_manifest --cmd compile -- sh -c "mkdir -p bin .gobuildcache/ab .gobuildcache/skip && echo upstream > bin/app && echo cached > .gobuildcache/ab/obj && echo skipped > .gobuildcache/skip/noise" } | complete
	})
	assert ($s2.exit_code == 0) $s2.stderr
	# Stamp target-wide build.hash (matches final cmd's target-wide cache key).
	let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($st.exit_code == 0) $st.stderr

	# Downstream replaces bin/app and lacks .gobuildcache; restore-deps must
	# recover .gobuildcache/ab/obj without overwriting downstream's bin/app or
	# materializing excluded paths.
	rm -rf ($fix.project | path join ".gobuildcache")
	"downstream\n" | save -f ($fix.project | path join "bin" "app")
	let cli = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $fix.manifest } | complete
	})
	assert ($cli.exit_code == 0) $cli.stderr
	assert ((open ($fix.project | path join ".gobuildcache" "ab" "obj") | str trim) == "cached") "state should restore from multi-cmd final stamp"
	assert (not (($fix.project | path join ".gobuildcache" "skip" "noise") | path exists)) "excluded state must not restore"
	assert ((open ($fix.project | path join "bin" "app") | str trim) == "downstream") "dep ordinary out must not overwrite downstream artifact"

	# Changing an input owned ONLY by non-final cmd `prep` (one.txt) must
	# invalidate final cmd `compile`'s cache entry and update restored state.
	"step1_v2\n" | save -f ($fix.project | path join "one.txt")
	let s2_v2 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $build_manifest --cmd compile --full -- sh -c "echo COMPILE_V2; mkdir -p bin .gobuildcache/ab && echo upstream_v2 > bin/app && echo cached_v2 > .gobuildcache/ab/obj" } | complete
	})
	assert ($s2_v2.exit_code == 0) $s2_v2.stderr
	assert ($s2_v2.stdout | str contains "COMPILE_V2") "editing non-final cmd srcs must invalidate final cmd cache key"
	let st2 = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($st2.exit_code == 0) $st2.stderr
	"stale\n" | save -f ($fix.project | path join ".gobuildcache" "ab" "obj")
	let cli2 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $fix.manifest } | complete
	})
	assert ($cli2.exit_code == 0) $cli2.stderr
	assert ((open ($fix.project | path join ".gobuildcache" "ab" "obj") | str trim) == "cached_v2") "new snapshot key must restore over stale files on disk"
	print "  ok\n"
}

# Two deps sharing one cache dir must each restore their own snapshot by key;
# excluded-only files must not suppress restore; deleting state files must
# re-trigger restore even if the marker exists.
def test_restore_dep_states_tracks_snapshot_keys_and_excludes [] {
	print "test restore-dep-states tracks per-dep snapshot keys and ignores excluded-only files..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	"a1\n" | save -f ($fix.project | path join "a.txt")
	"b1\n" | save -f ($fix.project | path join "b.txt")
	let ma = ($fix.project | path join ".bayt" "bayt.dep_a.json")
	let mb = ($fix.project | path join ".bayt" "bayt.dep_b.json")
	for d in [{m: $ma, name: "dep_a", src: "a.txt", file: ".gobuildcache/aa/obj_a"} {m: $mb, name: "dep_b", src: "b.txt", file: ".gobuildcache/bb/obj_b"}] {
		{
			name: $d.name, project: "test_proj", dir: "",
			srcs: {globs: [$d.src], exclude: []},
			outs: {globs: [], exclude: []},
			state: {globs: [".gobuildcache/**/*"], exclude: [".gobuildcache/skip/**"], cache: true},
			chainedDeps: [], cmds: [],
		} | to json | save -f $d.m
		rm -rf ($fix.project | path join ".gobuildcache")
		let r = (with-env { BAYT_CACHE_DIR: $fix.cache } {
			do { cd $fix.project; ^nu $cache_nu run --manifest $d.m -- sh -c $"mkdir -p .gobuildcache/aa .gobuildcache/bb && rm -rf .gobuildcache/* && mkdir -p ($d.file | path dirname) && echo ($d.name) > ($d.file)" } | complete
		})
		assert ($r.exit_code == 0) $r.stderr
		let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest $d.m --stamp-file $".task/bayt/($d.name).hash" --update-stamp } | complete)
		assert ($st.exit_code == 0) $st.stderr
	}

	{
		name: "integrate", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [
			{name: "dep_a", project: "test_proj", dir: ""}
			{name: "dep_b", project: "test_proj", dir: ""}
		],
		cmds: [],
	} | to json | save -f $fix.manifest

	# Excluded file alone must not suppress restore.
	rm -rf ($fix.project | path join ".gobuildcache")
	mkdir ($fix.project | path join ".gobuildcache" "skip")
	"noise\n" | save -f ($fix.project | path join ".gobuildcache" "skip" "noise")
	let r1 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $fix.manifest } | complete
	})
	assert ($r1.exit_code == 0) $r1.stderr
	assert ((open ($fix.project | path join ".gobuildcache" "aa" "obj_a") | str trim) == "dep_a") "dep_a must restore despite excluded noise file"
	assert ((open ($fix.project | path join ".gobuildcache" "bb" "obj_b") | str trim) == "dep_b") "dep_b sharing .gobuildcache must not be suppressed by dep_a"

	# Removing restored state files must re-trigger restore even with key markers present.
	rm -rf ($fix.project | path join ".gobuildcache")
	let r2 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $fix.manifest } | complete
	})
	assert ($r2.exit_code == 0) $r2.stderr
	assert (($fix.project | path join ".gobuildcache" "aa" "obj_a") | path exists) "deleted state files must restore even when marker remains"
	assert (($fix.project | path join ".gobuildcache" "bb" "obj_b") | path exists)
	print "  ok\n"
}

# Relative BAYT_CACHE_DIR must remain anchored to caller cwd during restore-deps
# even when the project dir sits in a subdirectory (dir != ".").
def test_restore_dep_states_relative_cache_dir [] {
	print "test restore-dep-states honors relative BAYT_CACHE_DIR across subdirs..."
	let fix = (make-fixture)
	let svc = ($fix.project | path join "apps" "svc")
	mkdir ($svc | path join ".bayt") ($svc | path join ".task" "bayt")
	"sub\n" | save -f ($svc | path join "input.txt")
	let build_manifest = ($svc | path join ".bayt" "bayt.build.json")
	let int_manifest = ($svc | path join ".bayt" "bayt.integrate.json")
	{
		name: "build", project: "svc", dir: "apps/svc",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: [".gobuildcache/ab/*"], exclude: [], cache: true},
		chainedDeps: [], cmds: [],
	} | to json | save -f $build_manifest
	{
		name: "integrate", project: "svc", dir: "apps/svc",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [{name: "build", project: "svc", dir: "apps/svc"}],
		cmds: [],
	} | to json | save -f $int_manifest

	# Populate via relative cache path ".rel-cache" from $fix.project cwd.
	let b = (with-env { BAYT_CACHE_DIR: ".rel-cache" } {
		do { cd $fix.project; ^nu -c $"cd '($svc)'; ^nu '($cache_nu)' run --manifest '.bayt/bayt.build.json' -- sh -c 'mkdir -p .gobuildcache/ab && echo rel_ok > .gobuildcache/ab/obj'" } | complete
	})
	assert ($b.exit_code == 0) $b.stderr
	let abs_from_svc = (do { cd $svc; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($abs_from_svc.exit_code == 0) $abs_from_svc.stderr
	# Move that cache to $fix.project/.rel-cache so caller cwd ($fix.project) != $svc.
	mv ($svc | path join ".rel-cache") ($fix.project | path join ".rel-cache")
	rm -rf ($svc | path join ".gobuildcache")

	let cli = (with-env { BAYT_CACHE_DIR: ".rel-cache" } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest "apps/svc/.bayt/bayt.integrate.json" } | complete
	})
	assert ($cli.exit_code == 0) $cli.stderr
	assert ((open ($svc | path join ".gobuildcache" "ab" "obj") | str trim) == "rel_ok") "relative BAYT_CACHE_DIR should anchor at caller cwd"
	print "  ok\n"
}

# Local FS backend must still perform target caching and local dep state
# restoration even when cache.remote is "none" or "deps-only".
def test_local_backend_keeps_caching_under_remote_policies [] {
	print "test local backend keeps caching under cache.remote none/deps-only..."
	for mode in ["none" "deps-only"] {
		let fix = (make-fixture)
		mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
		let build_manifest = ($fix.project | path join ".bayt" "bayt.build.json")
		{
			name: "build", project: "test_proj", dir: "",
			srcs: {globs: ["input.txt"], exclude: []},
			outs: {globs: ["bin/app"], exclude: []},
			state: {globs: [".gobuildcache/ab/*"], exclude: [], cache: true},
			chainedDeps: [], cmds: [],
		} | to json | save -f $build_manifest
		let b = (with-env { BAYT_CACHE_DIR: $fix.cache } {
			do { cd $fix.project; ^nu $cache_nu run --manifest $build_manifest -- sh -c "mkdir -p bin .gobuildcache/ab && echo app > bin/app && echo local_state > .gobuildcache/ab/obj" } | complete
		})
		assert ($b.exit_code == 0) $b.stderr
		let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
		assert ($st.exit_code == 0) $st.stderr

		{
			name: "test", project: "test_proj", dir: "",
			srcs: {globs: ["input.txt"], exclude: []},
			outs: {globs: ["output.txt"], exclude: []},
			state: {globs: []},
			chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
			cmds: [],
			cache: {full: true, similar: false, remote: $mode},
		} | to json | save -f $fix.manifest

		rm -rf ($fix.project | path join ".gobuildcache")
		let r1 = (run-cache $fix [sh -c "test -f .gobuildcache/ab/obj && echo local_ok > output.txt"] --full)
		assert ($r1.exit == 0) $"local ($mode) miss failed: ($r1.exit)"
		assert (($fix.project | path join ".gobuildcache" "ab" "obj") | path exists) $"local ($mode) must restore dep state"

		rm ($fix.output)
		let r2 = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; exit 99"] --full)
		assert ($r2.exit == 0) $"local ($mode) --full hit must skip cmd"
		assert (not ($r2.stdout | str contains "SHOULD_NOT_RUN"))
		assert ((open $fix.output | str trim) == "local_ok")
	}
	print "  ok\n"
}

# Malformed dep manifest metadata must fail loudly rather than swallowing errors.
def test_restore_dep_states_propagates_metadata_errors [] {
	print "test restore-dep-states propagates malformed dep metadata errors..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt")
	"not valid json {{{" | save -f ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "integrate", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
		cmds: [],
		cache: {full: false, similar: false, remote: "readwrite"},
	} | to json | save -f $fix.manifest

	let r = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $fix.manifest -- sh -c "echo SHOULD_NOT_PASS" } | complete
	})
	assert ($r.exit_code != 0) $"malformed dep manifest must fail loudly, got exit 0: ($r.stdout)"
	assert (not ($r.stdout | str contains "SHOULD_NOT_PASS"))
	print "  ok\n"
}

def test-bulk [url: string, root: string, log: string] {
	let fix = (make-fixture)
	let batch = ($root | path join pending)
	let runtime = ($cache_nu | path dirname)
	let bad = (with-env {BAYT_CACHE_BATCH: "relative", BAYT_CACHE_URL: $url} {
		do { ^nu $cache_nu publish --bulk } | complete
	})
	assert ($bad.exit_code != 0 and ($bad.stderr | str contains "absolute path"))
	let old = ("historical" | hash sha256)
	let fresh = ("fresh" | hash sha256)
	let denied = ("private" | hash sha256)
	let forgotten = ("forced" | hash sha256)
	let build = {||
		^nu $cache_nu run --manifest $fix.manifest --full --similar -- sh -ec 'echo old > output.txt; chmod +x output.txt; echo warm > state'
	}
	cd $fix.project
	open $fix.manifest | update name compile | update state {cache: true, globs: ["state"]} | to json | save -f $fix.manifest
	"" | save -f $log
	with-env {BAYT_CACHE_DIR: $fix.cache} { record-test $old }
	with-env {BAYT_CACHE_DIR: $fix.cache, BAYT_CACHE_BATCH: $batch, BAYT_CACHE_BRANCH: "producer", BAYT_CACHE_URL: $url} {
		do $build
		record-test $fresh
		record-test $forgotten
		forget-test $forgotten
		with-env {BAYT_CACHE_REMOTE: none} { record-test $denied }
		assert equal (open --raw $log) ""
		# Only the snapshot remains available when the publisher starts.
		rm output.txt state
		^nu $cache_nu gc --max-bytes 0
		^nu ($runtime | path join .. bayt.nu) cache publish --bulk --results-only
		assert equal (open --raw $log | lines | length) 1
		^nu ($runtime | path join bayt.nu) cache publish --bulk
	}
	let requests = (open --raw $log | lines)
	assert equal ($requests | where $it =~ '^PUT /cas/' | length) 2
	let reader = ($root | path join reader)
	with-env {BAYT_CACHE_URL: $url, BAYT_CACHE_BATCH: $reader, BAYT_CACHE_DIR: ($root | path join cold)} {
		let action = (ls ($batch | path join payloads) | first | get name | path basename)
		"" | save -f $log
		^nu $cache_nu prefetch $old $fresh $denied $forgotten $fresh $action
		assert not (test-passed $action)
		^nu $cache_nu run --manifest $fix.manifest --full -- sh -c 'exit 7'
		assert equal (open --raw state | str trim) "warm"
		rm output.txt state
		let requests = (open --raw $log | lines)
		assert equal ($requests | where $it =~ '^GET /ac/' | length) 5
		assert equal ($requests | where $it =~ '^GET /cas/' | length) 2
		assert not ($requests | any {|line| $line =~ '^PUT' })
		assert (test-passed $fresh)
		for key in [$old $denied $forgotten] { assert not (test-passed $key) }
		assert not (($reader | path join results) | path exists)
		let count = (open --raw $log | lines | length)
		restore-results [$fresh]
		with-env {BAYT_CACHE_ENABLED: "false"} { restore-results [$old] }
		with-env {BAYT_CACHE_REMOTE: "deps-only"} { restore-results [$old] }
		assert equal (open --raw $log | lines | length) $count
	}
	# Corrupt responses must not poison the batch or block a subsequent lookup.
	with-env {BAYT_CACHE_URL: $url, BAYT_CACHE_BATCH: $reader, BAYT_CACHE_DIR: ($root | path join cold)} {
		for body in [0x[fffe] '{"invalid":true}' '[{"path":"../escape"}]'] {
			let key = ($body | hash sha256)
			let slot = ($"bayt-ac-v2:($key)" | hash sha256)
			http put --content-type application/octet-stream $"($url)/ac/($slot)" ($body | into binary) | ignore
			restore-results [$key]
			assert not (test-passed $key)
			assert not (($reader | path join fetched $key) | path exists)
		}
	}
	# An ordinary client can skip the original command and warm a changed one.
	with-env {BAYT_CACHE_URL: $url, BAYT_CACHE_BRANCH: "other"} {
		^nu $cache_nu run --manifest $fix.manifest --full -- sh -c 'exit 7'
		assert equal (open --raw output.txt | str trim) "old"
		^sh -ec 'test -x output.txt'
		rm output.txt state
		"changed" | save -f input.txt
		let warm = (do { ^nu $cache_nu run --manifest $fix.manifest --full --similar -- sh -ec 'grep -qx warm state; grep -qx old output.txt; echo new > output.txt' } | complete)
		assert equal $warm.exit_code 0 $warm.stderr
		assert ($warm.stderr | str contains "BAYT_CACHE WARM")
		assert equal (open --raw output.txt | str trim) "new"
	}
	# Even a failing forced rerun must revoke a pending artifact publication.
	with-env {BAYT_CACHE_BATCH: ($root | path join forced), BAYT_CACHE_DIR: $fix.cache, BAYT_CACHE_URL: $url} {
		"force" | save -f input.txt
		do $build
		assert equal (ls ($root | path join forced payloads) | length) 1
		let failed = (with-env {BAYT_CACHE_ENABLED: "false"} {
			do { ^nu $cache_nu run --manifest $fix.manifest --full --similar -- sh -c 'exit 7' } | complete
		})
		assert equal $failed.exit_code 7
		"" | save -f $log
		^nu $cache_nu publish --bulk
		assert equal (open --raw $log) ""
	}
	# A 307 on one PUT leaves curl successful but the action incomplete.
	with-env {BAYT_CACHE_BATCH: ($root | path join rejected), BAYT_CACHE_DIR: $fix.cache, BAYT_CACHE_URL: $url} {
		"rejected" | save -f input.txt
		^nu $cache_nu run --manifest $fix.manifest --full --similar -- sh -ec 'printf redirect-this-blob > output.txt; echo valid > state'
		"" | save -f $log
		let rejected = (do { ^nu $cache_nu publish --bulk } | complete)
		assert ($rejected.exit_code != 0)
		assert ($rejected.stderr | str contains "accepted 1/2")
		assert not ((open --raw $log) | str contains "PUT /ac/")
	}
	# A file-free full target needs no test annotation. Its reader may
	# skip on the ordinary action, even without sharing the local cache.
	let lint = ($fix.project | path join lint.json)
	open $fix.manifest | update name lint | update outs.globs [] | update state {globs: []} | upsert cache {full: true} | to json | save -f $lint
	let pending = ($root | path join lint-batch)
	with-env {BAYT_CACHE_BATCH: $pending, BAYT_CACHE_URL: $url, BAYT_CACHE_DIR: $fix.cache} {
		"" | save -f $log
		^nu $cache_nu run --manifest $lint --full -- sh -c "exit 0"
		assert not ((open --raw $log) | str contains "PUT ")
		^nu $cache_nu publish --bulk --results-only
		assert equal (open --raw $log | lines | where $it =~ '^PUT /ac/' | length) 1
	}
	with-env {BAYT_CACHE_URL: $url, BAYT_CACHE_DIR: ($root | path join lint-cold)} {
		^nu $cache_nu run --manifest $lint --full -- sh -c 'exit 8'
		with-env {BAYT_CACHE_BATCH: ($root | path join second)} {
			^nu $cache_nu run --manifest $lint --full -- sh -c 'exit 9'
			^nu $cache_nu publish --manifest $lint
			assert not (($root | path join second results) | path exists)
			"unseen" | save -f input.txt
			let failed = (do { ^nu $cache_nu run --manifest $lint --full -- sh -c 'exit 6' } | complete)
			assert equal $failed.exit_code 6
			assert not (($root | path join second results) | path exists)
		}
	}
}

# cache.remote ("readwrite" | "deps-only" | "none") and runtime BAYT_CACHE_REMOTE
# override tested against a local mock bazel-remote HTTP server.
def test_remote_mode_policies_and_validation [] {
	print "test cache.remote policies and BAYT_CACHE_REMOTE runtime override..."
	let fix = (make-fixture)

	# Invalid BAYT_CACHE_REMOTE must fail loudly.
	let bad = (with-env { BAYT_CACHE_DIR: $fix.cache, BAYT_CACHE_REMOTE: "bogus" } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $fix.manifest -- sh -c "echo ok" } | complete
	})
	assert ($bad.exit_code != 0) "invalid BAYT_CACHE_REMOTE must fail loudly"
	assert ($bad.stderr | str contains "invalid remote cache mode")

	if (which python3 | is-empty) {
		print "  skipping HTTP mock (python3 missing)\n"
		return
	}

	let srv_dir = (mktemp -d)
	let port_file = ($srv_dir | path join "port")
	let log_file = ($srv_dir | path join "requests.log")
	let srv_py = ($srv_dir | path join "server.py")
	'import http.server, pathlib, sys
blobs = {}
ac = {}
log_path = pathlib.Path(sys.argv[2])
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def _log(self):
        with log_path.open("a") as f:
            f.write(f"{self.command} {self.path}\n")
    def do_HEAD(self):
        self._log()
        key = self.path.removeprefix("/cas/")
        code = 200 if (self.path.startswith("/cas/") and key in blobs) else 404
        self.send_response(code); self.send_header("Content-Length", "0"); self.end_headers()
    def do_PUT(self):
        self._log()
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if self.path.startswith("/cas/") and body == b"redirect-this-blob":
            self.send_response(307); self.send_header("Content-Length", "0"); self.end_headers()
            return
        if self.path.startswith("/cas/"): blobs[self.path.removeprefix("/cas/")] = body
        elif self.path.startswith("/ac/"): ac[self.path.removeprefix("/ac/")] = body
        self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers()
    def do_GET(self):
        self._log()
        data = blobs.get(self.path.removeprefix("/cas/")) if self.path.startswith("/cas/") else ac.get(self.path.removeprefix("/ac/"))
        if data is None:
            self.send_response(404); self.send_header("Content-Length", "0"); self.end_headers()
        else:
            self.send_response(200); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)
    def do_DELETE(self):
        self._log()
        if self.path.startswith("/cas/"):
            blobs.pop(self.path.removeprefix("/cas/"), None)
        self.send_response(200); self.send_header("Content-Length", "0"); self.end_headers()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
tmp_port = pathlib.Path(sys.argv[1] + ".tmp")
tmp_port.write_text(str(srv.server_address[1]))
tmp_port.replace(sys.argv[1])
srv.serve_forever()
' | save -f $srv_py

	let err_file = ($srv_dir | path join "stderr.log")
	let py_pid = (do {
		^sh -c $"python3 ($srv_py) ($port_file) ($log_file) >($err_file) 2>&1 & echo $!"
	} | str trim)
	for _ in 1..200 {
		if ($port_file | path exists) and ((open --raw $port_file | str trim) | is-not-empty) { break }
		sleep 50ms
	}
	if not ($port_file | path exists) {
		let srv_err = (try { open --raw $err_file } catch { "" })
		^kill $py_pid o> /dev/null e> /dev/null
		rm -rf $srv_dir
		error make { msg: $"mock bazel-remote failed to write port file: ($srv_err)" }
	}
	let port = (open --raw $port_file | str trim)
	let url = $"http://127.0.0.1:($port)"

	try {
		mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
		let build_manifest = ($fix.project | path join ".bayt" "bayt.build.json")
		{
			name: "build", project: "test_proj", dir: "",
			srcs: {globs: ["input.txt"], exclude: []},
			outs: {globs: ["bin/app"], exclude: []},
			state: {globs: [".gobuildcache/ab/*"], exclude: [], cache: true},
			chainedDeps: [], cmds: [],
		} | to json | save -f $build_manifest
		{
			name: "integrate", project: "test_proj", dir: "",
			srcs: {globs: ["input.txt"], exclude: []},
			outs: {globs: [], exclude: []},
			state: {globs: []},
			chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
			cmds: [],
			cache: {full: false, similar: false, remote: "none"},
		} | to json | save -f $fix.manifest

		# Seed build into remote server and stamp build.hash.
		let b = (with-env { BAYT_CACHE_URL: $url } {
			do { cd $fix.project; ^nu $cache_nu run --manifest $build_manifest -- sh -c "mkdir -p bin .gobuildcache/ab && echo app > bin/app && echo remote_obj > .gobuildcache/ab/obj" } | complete
		})
		assert ($b.exit_code == 0) $b.stderr
		let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
		assert ($st.exit_code == 0) $st.stderr
		let app_sha = (open --raw ($fix.project | path join "bin" "app") | hash sha256)
		let obj_sha = (open --raw ($fix.project | path join ".gobuildcache" "ab" "obj") | hash sha256)

		# 1. Default cache.remote: "none" on integrate makes ZERO HTTP calls.
		rm -rf ($fix.project | path join ".gobuildcache")
		"" | save -f $log_file
		let r_none = (with-env { BAYT_CACHE_URL: $url } {
			do { cd $fix.project; ^nu $cache_nu run --manifest $fix.manifest -- sh -c "test ! -d .gobuildcache && echo NO_REMOTE" } | complete
		})
		assert ($r_none.exit_code == 0) $r_none.stderr
		assert ($r_none.stdout | str contains "NO_REMOTE")
		assert ((open --raw $log_file | str trim) | is-empty) $"remote=none must make zero HTTP requests, got: (open --raw $log_file)"

		# 2. Evict bin/app blob from CAS, then verify runtime override BAYT_CACHE_REMOTE=deps-only
		#    restores ONLY state blobs (.gobuildcache/ab/obj) and never fetches bin/app.
		^curl --silent --fail -X DELETE $"($url)/cas/($app_sha)"
		"downstream_bin\n" | save -f ($fix.project | path join "bin" "app")
		rm -rf ($fix.project | path join ".gobuildcache")
		"" | save -f $log_file
		let r_deps = (with-env { BAYT_CACHE_URL: $url, BAYT_CACHE_REMOTE: "deps-only" } {
			do { cd $fix.project; ^nu $cache_nu run --manifest $fix.manifest -- sh -c "test -f .gobuildcache/ab/obj && cat .gobuildcache/ab/obj" } | complete
		})
		assert ($r_deps.exit_code == 0) $r_deps.stderr
		assert ($r_deps.stdout | str contains "remote_obj") "BAYT_CACHE_REMOTE=deps-only should restore dep state"
		assert ((open ($fix.project | path join "bin" "app") | str trim) == "downstream_bin") "dep ordinary out must not be overwritten"
		let reqs = (open --raw $log_file | lines)
		assert (($reqs | where { |l| $l | str starts-with "PUT " } | is-empty)) $"deps-only must not PUT: ($reqs)"
		assert (($reqs | where { |l| $l | str starts-with "GET /ac/" } | length) == 1) $"deps-only should GET exactly dep /ac/: ($reqs)"
		assert (($reqs | where { |l| $l == $"GET /cas/($obj_sha)" } | length) == 1) $"deps-only should fetch state blob: ($reqs)"
		assert (($reqs | where { |l| $l == $"GET /cas/($app_sha)" } | is-empty)) $"deps-only must not fetch ordinary out blob: ($reqs)"

		# 3. Brace-alternation state globs on bazel-remote restore all branches cleanly.
		let brace_manifest = ($fix.project | path join ".bayt" "bayt.brace.json")
		{
			name: "brace", project: "test_proj", dir: "",
			srcs: {globs: ["input.txt"], exclude: []},
			outs: {globs: ["bin/unused", "cache/skipdir/sub/f"], exclude: []},
			state: {globs: ["cache/{objects,index,skipdir}/**/*"], exclude: ["cache/{objects,index}/skip*", "cache/skipdir/"], cache: true},
			chainedDeps: [], cmds: [],
		} | to json | save -f $brace_manifest
		let brace_int = ($fix.project | path join ".bayt" "bayt.braceint.json")
		{
			name: "braceint", project: "test_proj", dir: "",
			srcs: {globs: ["input.txt"], exclude: []},
			outs: {globs: [], exclude: []},
			state: {globs: []},
			chainedDeps: [{name: "brace", project: "test_proj", dir: ""}],
			cmds: [],
			cache: {full: false, similar: false, remote: "deps-only"},
		} | to json | save -f $brace_int
		let br_run = (with-env { BAYT_CACHE_URL: $url } {
			do { cd $fix.project; ^nu $cache_nu run --manifest $brace_manifest -- sh -c "mkdir -p bin cache/objects cache/index cache/skipdir/sub && echo x > bin/unused && echo o > cache/objects/a && echo i > cache/index/b && echo s > cache/objects/skip_me && echo d > cache/skipdir/sub/f" } | complete
		})
		assert ($br_run.exit_code == 0) $br_run.stderr
		let br_st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.brace.json" --stamp-file ".task/bayt/brace.hash" --update-stamp } | complete)
		assert ($br_st.exit_code == 0) $br_st.stderr
		rm -rf ($fix.project | path join "cache")
		let br_res = (with-env { BAYT_CACHE_URL: $url } {
			do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $brace_int } | complete
		})
		assert ($br_res.exit_code == 0) $br_res.stderr
		assert ((open ($fix.project | path join "cache" "objects" "a") | str trim) == "o")
		assert ((open ($fix.project | path join "cache" "index" "b") | str trim) == "i")
		assert (not (($fix.project | path join "cache" "objects" "skip_me") | path exists))
		assert (not (($fix.project | path join "cache" "skipdir" "sub" "f") | path exists))
		test-bulk $url $srv_dir $log_file
	} catch { |err|
		^kill $py_pid o> /dev/null e> /dev/null
		rm -rf $srv_dir
		error make { msg: $err.msg }
	}
	^kill $py_pid o> /dev/null e> /dev/null
	rm -rf $srv_dir
	print "  ok\n"
}

# Editing a file excluded by non-final cmd `prep` but consumed by final cmd
# `compile` must invalidate `compile`'s target-wide cache key.
def test_multicmd_per_cmd_exclude_invalidates_final_cache_key [] {
	print "test multi-cmd per-cmd exclude preserves compile inputs in target key..."
	let fix = (make-fixture)
	"shared_v1\n" | save -f ($fix.project | path join "shared.txt")
	{
		name: "build", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: ["out/app.txt"], exclude: []},
		state: {globs: []},
		chainedDeps: [],
		cmds: [
			{name: "prep", do: "prep", srcs: {globs: ["input.txt", "shared.txt"], exclude: ["shared.txt"]}}
			{name: "compile", do: "compile", srcs: {globs: ["shared.txt"], exclude: []}}
		]
	} | to json | save -f $fix.manifest

	let r1 = (run-cache $fix [sh -c "mkdir -p out && cp shared.txt out/app.txt"] --full --cmd-name compile)
	assert ($r1.exit == 0)
	assert ((open ($fix.project | path join "out" "app.txt") | str trim) == "shared_v1")

	"shared_v2\n" | save -f ($fix.project | path join "shared.txt")
	let r2 = (run-cache $fix [sh -c "echo COMPILE_RERAN; mkdir -p out && cp shared.txt out/app.txt"] --full --cmd-name compile)
	assert ($r2.exit == 0)
	assert ($r2.stdout | str contains "COMPILE_RERAN") "editing shared.txt must miss even when excluded by prep"
	assert ((open ($fix.project | path join "out" "app.txt") | str trim) == "shared_v2")
	print "  ok\n"
}

# Brace-alternation state globs and excludes match identically on local restore.
def test_brace_globs_store_and_restore_state [] {
	print "test brace-alternation state globs store and restore locally..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	let dep_m = ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "build", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: ["cache/{objects,index}/*"], exclude: ["cache/{objects,index}/skip*"], cache: true},
		chainedDeps: [], cmds: [],
	} | to json | save -f $dep_m
	let int_m = ($fix.project | path join ".bayt" "bayt.integrate.json")
	{
		name: "integrate", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
		cmds: [],
	} | to json | save -f $int_m

	let b = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $dep_m -- sh -c "mkdir -p cache/objects cache/index && echo o1 > cache/objects/a && echo i1 > cache/index/b && echo x > cache/objects/skip_me" } | complete
	})
	assert ($b.exit_code == 0) $b.stderr
	let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($st.exit_code == 0) $st.stderr

	rm -rf ($fix.project | path join "cache")
	let r = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $int_m } | complete
	})
	assert ($r.exit_code == 0) $r.stderr
	assert ((open ($fix.project | path join "cache" "objects" "a") | str trim) == "o1")
	assert ((open ($fix.project | path join "cache" "index" "b") | str trim) == "i1")
	assert (not (($fix.project | path join "cache" "objects" "skip_me") | path exists))
	let marker = (open ($fix.project | path join ".task" "bayt" ".state-restored" "build.json"))
	assert (($marker.paths | length) == 2) $"expected 2 restored paths in marker, got: ($marker)"
	print "  ok\n"
}

# Multi-cmd wrapper `cache publish` publishes target-wide outs/state under the
# new target key when only a non-final command ran and the final cmd was skipped.
def test_multicmd_publish_skips_when_final_up_to_date [] {
	print "test multi-cmd cache publish writes new target snapshot when final cmd is skipped..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	"p1\n" | save -f ($fix.project | path join "one.txt")
	"c1\n" | save -f ($fix.project | path join "two.txt")
	let build_m = ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "build", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: ["bin/app"], exclude: []},
		state: {globs: [".gobuildcache/ab/*"], exclude: [], cache: true},
		chainedDeps: [],
		cmds: [
			{name: "prep", do: "prep", srcs: {globs: ["one.txt"], exclude: []}}
			{name: "compile", do: "compile", srcs: {globs: ["two.txt"], exclude: []}}
		]
	} | to json | save -f $build_m
	let int_m = ($fix.project | path join ".bayt" "bayt.integrate.json")
	{
		name: "integrate", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
		cmds: [],
	} | to json | save -f $int_m

	# Edit only non-final `prep` input (`one.txt`) which produces updated state while
	# final `compile` is up-to-date and skipped cleanly by go-task `status:`.
	"p2\n" | save -f ($fix.project | path join "one.txt")
	let prep_run = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu run --manifest $build_m --cmd prep -- sh -c "mkdir -p bin .gobuildcache/ab && echo app > bin/app && echo prep_v2_state > .gobuildcache/ab/obj" } | complete
	})
	assert ($prep_run.exit_code == 0) $prep_run.stderr

	let pub1 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu publish --manifest $build_m } | complete
	})
	assert ($pub1.exit_code == 0) $pub1.stderr
	assert ($pub1.stderr | str contains "BAYT_CACHE PUBLISH") $"publish should write missing entry: ($pub1.stderr)"

	# Second publish under unchanged inputs is a no-op.
	let pub2 = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu publish --manifest $build_m } | complete
	})
	assert ($pub2.exit_code == 0) $pub2.stderr
	assert (not ($pub2.stderr | str contains "BAYT_CACHE PUBLISH")) $"second publish should be a no-op: ($pub2.stderr)"

	let st = (do { cd $fix.project; ^nu $fingerprint_nu --manifest ".bayt/bayt.build.json" --stamp-file ".task/bayt/build.hash" --update-stamp } | complete)
	assert ($st.exit_code == 0) $st.stderr
	rm -rf ($fix.project | path join ".gobuildcache")
	let rest = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $int_m } | complete
	})
	assert ($rest.exit_code == 0) $rest.stderr
	assert ((open ($fix.project | path join ".gobuildcache" "ab" "obj") | str trim) == "prep_v2_state")
	print "  ok\n"
}

# Partial ORAS state restore failure must roll back already-moved files and
# avoid writing a `.state-restored/<dep>.json` marker.
def test_oras_partial_restore_rolls_back [] {
	print "test ORAS partial state restore rolls back moved files..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	let bin_dir = ($fix.project | path join "fake-bin")
	mkdir $bin_dir
	let fake_oras = ($bin_dir | path join "oras")
	"#!/bin/sh
cmd=\"$1\"
shift
if [ \"$cmd\" = \"manifest\" ] && [ \"$1\" = \"fetch\" ]; then
  exit 0
fi
if [ \"$cmd\" = \"pull\" ]; then
  out=\"\"
  while [ \"$#\" -gt 0 ]; do
    if [ \"$1\" = \"--output\" ]; then
      out=\"$2\"
      shift 2
    else
      shift
    fi
  done
  mkdir -p \"$out/state/a\" \"$out/state/b\"
  echo good > \"$out/state/a/ok.txt\"
  echo blocked > \"$out/state/b/blocked.txt\"
  exit 0
fi
exit 1
" | save -f $fake_oras
	let real_mise = (which mise | get -o 0.path | default "mise")
	let fake_mise = ($bin_dir | path join "mise")
	('#!/bin/sh
if [ "$1" = "tool-stub" ]; then
  case "$2" in
    *oras.toml|*oras.musl.toml)
      shift 2
      exec "__FAKE_ORAS__" "$@"
      ;;
  esac
fi
exec "__REAL_MISE__" "$@"
' | str replace "__FAKE_ORAS__" $fake_oras | str replace "__REAL_MISE__" $real_mise) | save -f $fake_mise
	^chmod +x $fake_oras $fake_mise

	# Pre-place a regular file at state/b so moving state/b/blocked.txt fails on mkdir.
	mkdir ($fix.project | path join "state")
	"not_a_dir\n" | save -f ($fix.project | path join "state" "b")

	let dep_m = ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "build", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: ["state/**/*"], exclude: [], cache: true},
		chainedDeps: [], cmds: [],
	} | to json | save -f $dep_m
	let dep_hash = ("deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef")
	$dep_hash | save -f ($fix.project | path join ".task" "bayt" "build.hash")

	let int_m = ($fix.project | path join ".bayt" "bayt.integrate.json")
	{
		name: "integrate", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
		cmds: [],
		cache: {full: false, similar: false, remote: "deps-only"},
	} | to json | save -f $int_m

	let new_path = ([$bin_dir] ++ $env.PATH)
	let r = (with-env { BAYT_CACHE_REGISTRY: "example.invalid/repo", PATH: $new_path } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $int_m } | complete
	})
	assert ($r.exit_code == 0) $r.stderr
	assert (not (($fix.project | path join "state" "a" "ok.txt") | path exists)) "partial ORAS restore must roll back already moved files"
	assert (not (($fix.project | path join ".task" "bayt" ".state-restored" "build.json") | path exists)) "failed partial restore must not write state-restored marker"
	assert ($r.stderr | str contains "partial state cleared")
	print "  ok\n"
}

# Helper to create a fake oras + mise stub pair on PATH outputting fixed state files.
def make-fake-oras-bin [dir: path]: nothing -> list<any> {
	let bin_dir = ($dir | path join "fake-bin")
	mkdir $bin_dir
	let fake_oras = ($bin_dir | path join "oras")
	"#!/bin/sh
cmd=\"$1\"
shift
if [ \"$cmd\" = \"manifest\" ] && [ \"$1\" = \"fetch\" ]; then
  exit 0
fi
if [ \"$cmd\" = \"pull\" ]; then
  out=\"\"
  while [ \"$#\" -gt 0 ]; do
    if [ \"$1\" = \"--output\" ]; then
      out=\"$2\"
      shift 2
    else
      shift
    fi
  done
  mkdir -p \"$out/state/a\"
  echo good > \"$out/state/a/ok.txt\"
  exit 0
fi
exit 1
" | save -f $fake_oras
	let real_mise = (which mise | get -o 0.path | default "mise")
	let fake_mise = ($bin_dir | path join "mise")
	('#!/bin/sh
if [ "$1" = "tool-stub" ]; then
  case "$2" in
    *oras.toml|*oras.musl.toml)
      shift 2
      exec "__FAKE_ORAS__" "$@"
      ;;
  esac
fi
exec "__REAL_MISE__" "$@"
' | str replace "__FAKE_ORAS__" $fake_oras | str replace "__REAL_MISE__" $real_mise) | save -f $fake_mise
	^chmod +x $fake_oras $fake_mise
	([$bin_dir] ++ $env.PATH)
}

# Within one multi-cmd run (`prep` -> `compile`) both cmds share an overlay
# token; once `compile` (or `publish`) finishes, the next incremental run where
# `prep` is skipped receives a fresh token so obsolete projections reset.
def test_multicmd_overlay_token_refreshes_when_first_skipped [] {
	print "test multi-cmd overlay token refreshes across incremental runs..."
	let fix = (make-fixture)
	"p1\n" | save -f ($fix.project | path join "one.txt")
	"c1\n" | save -f ($fix.project | path join "two.txt")
	{
		name: "build", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: ["out/app.txt"], exclude: []},
		state: {globs: [".gobuildcache/[0-9a-f][0-9a-f]/*"], exclude: [], cache: true},
		chainedDeps: [],
		cmds: [
			{name: "prep", do: "prep", srcs: {globs: ["one.txt"], exclude: []}}
			{name: "compile", do: "compile", srcs: {globs: ["two.txt"], exclude: []}}
		]
	} | to json | save -f $fix.manifest

	let p1 = (run-cache $fix [sh -c 'mkdir -p out; echo "$BAYT_CACHE_OVERLAY_TOKEN" > tok1.txt; echo app > out/app.txt'] --cmd-name prep)
	assert ($p1.exit == 0)
	let c1 = (run-cache $fix [sh -c 'echo "$BAYT_CACHE_OVERLAY_TOKEN" > tok2.txt'] --cmd-name compile)
	assert ($c1.exit == 0)
	let t1 = (open --raw ($fix.project | path join "tok1.txt") | str trim)
	let t2 = (open --raw ($fix.project | path join "tok2.txt") | str trim)
	assert ($t1 | is-not-empty)
	assert ($t1 == $t2) "cmds within one multi-cmd run must share BAYT_CACHE_OVERLAY_TOKEN"

	# Next incremental run skips `prep` and edits only `two.txt`: `compile` must get a new token.
	"c2\n" | save -f ($fix.project | path join "two.txt")
	let c2 = (run-cache $fix [sh -c 'echo "$BAYT_CACHE_OVERLAY_TOKEN" > tok3.txt'] --cmd-name compile)
	assert ($c2.exit == 0)
	let t3 = (open --raw ($fix.project | path join "tok3.txt") | str trim)
	assert ($t3 | is-not-empty)
	assert ($t3 != $t1) "next incremental run skipping first cmd must mint a new overlay token"

	# Running `prep` then `publish` (simulating `compile` skipped by go-task status)
	# must also clear the token file so a later `compile`-only run gets a fresh token.
	let p2 = (run-cache $fix [sh -c 'echo "$BAYT_CACHE_OVERLAY_TOKEN" > tok4.txt'] --cmd-name prep)
	assert ($p2.exit == 0)
	let t4 = (open --raw ($fix.project | path join "tok4.txt") | str trim)
	let pub = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu publish --manifest $fix.manifest } | complete
	})
	assert ($pub.exit_code == 0) $pub.stderr
	"c3\n" | save -f ($fix.project | path join "two.txt")
	let c3 = (run-cache $fix [sh -c 'echo "$BAYT_CACHE_OVERLAY_TOKEN" > tok5.txt'] --cmd-name compile)
	assert ($c3.exit == 0)
	let t5 = (open --raw ($fix.project | path join "tok5.txt") | str trim)
	assert ($t5 != $t4) "publish must clear overlay token before next compile-only run"
	print "  ok\n"
}

# Overlapping state globs must deduplicate before ORAS moves files so a second
# move of the same staged file does not fail and trigger rollback.
def test_oras_overlapping_state_globs_restore_cleanly [] {
	print "test ORAS overlapping state globs deduplicate before restore..."
	let fix = (make-fixture)
	mkdir ($fix.project | path join ".bayt") ($fix.project | path join ".task" "bayt")
	let new_path = (make-fake-oras-bin $fix.project)

	let dep_m = ($fix.project | path join ".bayt" "bayt.build.json")
	{
		name: "build", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: ["state/**/*", "state/a/*"], exclude: [], cache: true},
		chainedDeps: [], cmds: [],
	} | to json | save -f $dep_m
	"deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef" | save -f ($fix.project | path join ".task" "bayt" "build.hash")

	let int_m = ($fix.project | path join ".bayt" "bayt.integrate.json")
	{
		name: "integrate", project: "test_proj", dir: "",
		srcs: {globs: ["input.txt"], exclude: []},
		outs: {globs: [], exclude: []},
		state: {globs: []},
		chainedDeps: [{name: "build", project: "test_proj", dir: ""}],
		cmds: [],
		cache: {full: false, similar: false, remote: "deps-only"},
	} | to json | save -f $int_m

	let r = (with-env { BAYT_CACHE_REGISTRY: "example.invalid/repo", PATH: $new_path } {
		do { cd $fix.project; ^nu $cache_nu restore-deps --manifest $int_m } | complete
	})
	assert ($r.exit_code == 0) $r.stderr
	assert ((open ($fix.project | path join "state" "a" "ok.txt") | str trim) == "good")
	let marker = (open ($fix.project | path join ".task" "bayt" ".state-restored" "build.json"))
	assert (($marker.paths | length) == 1) $"expected 1 deduplicated path, got: ($marker)"
	print "  ok\n"
}

# Corrupt local entries (failed local-verify) must be quarantined and replaced
# cleanly by `cache publish` rather than skipping with a false PUBLISH log.
def test_publish_quarantines_corrupt_local_entry [] {
	print "test cache publish quarantines corrupt local entry and republishes..."
	let fix = (make-fixture)
	let r1 = (run-cache $fix [sh -c "echo fresh_out > output.txt"])
	assert ($r1.exit == 0)

	let stored_outs = (glob (cache-pat $fix.cache "*/*/outs/output.txt") --no-dir)
	assert (($stored_outs | length) == 1)
	rm ($stored_outs | first)

	let pub = (with-env { BAYT_CACHE_DIR: $fix.cache } {
		do { cd $fix.project; ^nu $cache_nu publish --manifest $fix.manifest } | complete
	})
	assert ($pub.exit_code == 0) $pub.stderr
	assert ($pub.stderr | str contains "corrupt entry quarantined")
	assert ($pub.stderr | str contains "BAYT_CACHE PUBLISH")

	rm $fix.output
	let hit = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; exit 99"] --full)
	assert ($hit.exit == 0) "republished entry must restore under --full"
	assert ((open $fix.output | str trim) == "fresh_out")
	print "  ok\n"
}

def test_cache_dir_with_wax_metacharacters_restores_status_and_gc [] {
	print "test cache paths with wax metacharacters restore, status, and gc cleanly..."
	let outer = (mktemp -d)
	let proj = ($outer | path join "alice (corp)" "proj[1]" "{a}")
	let cache = ($outer | path join "cache (corp)" "[1]" "{b}")
	mkdir $proj $cache
	"hello\n" | save -f ($proj | path join "input.txt")
	let fix = {
		manifest: ($proj | path join "manifest.json")
		input:    ($proj | path join "input.txt")
		output:   ($proj | path join "output.txt")
		project:  $proj
		cache:    $cache
	}
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: ["output.txt"], exclude: []}
		state: {globs: []}, chainedDeps: [], cmds: []
	} | to json | save -f $fix.manifest

	let st_empty = (with-env {BAYT_CACHE_DIR: $cache} { do { ^nu $cache_nu status } | complete })
	assert equal $st_empty.exit_code 0 $st_empty.stderr

	let r1 = (run-cache $fix [sh -c "echo saved > output.txt"] --full)
	assert equal $r1.exit 0
	rm $fix.output

	let r2 = (run-cache $fix [sh -c "echo SHOULD_NOT_RUN; exit 99"] --full)
	assert equal $r2.exit 0
	assert equal (open --raw $fix.output | str trim) "saved"

	let st_pop = (with-env {BAYT_CACHE_DIR: $cache} { do { ^nu $cache_nu status } | complete })
	let gc_pop = (with-env {BAYT_CACHE_DIR: $cache} { do { ^nu $cache_nu gc } | complete })
	rm -rf $outer
	assert equal $st_pop.exit_code 0 $st_pop.stderr
	assert equal $gc_pop.exit_code 0 $gc_pop.stderr
	print "  ok\n"
}

def test_outs_exclude_shallower_than_glob_prefix_and_literal_out [] {
	print "test outs.exclude filters shallower wildcard prefixes and literal outs..."
	let fix = (make-fixture)
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {
			globs: ["build/libs/**/*" "build/secret.txt" "app/[...slug]/page.js" "app/(auth)/page.js"]
			exclude: ["build/**/*.map" "build/secret.txt"]
		}
		state: {globs: []}, chainedDeps: [], cmds: []
	} | to json | save -f $fix.manifest

	let r = (run-cache $fix [sh -c "mkdir -p build/libs 'app/[...slug]' 'app/(auth)' && echo j > build/libs/a.jar && echo m > build/libs/a.map && echo s > build/secret.txt && echo slug > 'app/[...slug]/page.js' && echo auth > 'app/(auth)/page.js'"])
	assert equal $r.exit 0

	let entries = (glob (cache-pat $fix.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	let stored = (open --raw (($entries | first) | path join "outs.manifest.json") | from json | get path)
	rm -rf $fix.project $fix.cache
	assert ("build/libs/a.jar" in $stored) $"expected jar in ($stored)"
	assert ("app/[...slug]/page.js" in $stored) $"expected catch-all route in ($stored)"
	assert ("app/(auth)/page.js" in $stored) $"expected route-group out in ($stored)"
	assert (not ("build/libs/a.map" in $stored)) $"shallower exclude must drop map: ($stored)"
	assert (not ("build/secret.txt" in $stored)) $"exclude must drop literal out: ($stored)"
	print "  ok\n"
}

def test_readonly_outs_restore_and_corrupt_warm_entry_reports_miss [] {
	print "test read-only outs restore cleanly and corrupt warm entry logs MISS..."
	let fix = (make-fixture)
	"v1\n" | save -f $fix.input
	let r1 = (run-cache $fix [sh -c "echo readonly-v1 > output.txt && chmod 0444 output.txt"])
	assert equal $r1.exit 0

	# Overwrite read-only workspace file on exact hit.
	^chmod 0644 $fix.output
	"stale\n" | save -f $fix.output
	^chmod 0444 $fix.output
	let hit = (run-cache $fix [sh -c "exit 99"] --full)
	assert equal $hit.exit 0
	assert equal (open --raw $fix.output | str trim) "readonly-v1"

	# Corrupt the stored entry, switch input so exact misses and --similar picks it.
	let payloads = (glob (cache-pat $fix.cache "*/*/outs/**/*") --no-dir)
	^chmod 0644 ($payloads | first)
	"" | save -f ($payloads | first)
	"v2\n" | save -f $fix.input
	^chmod 0644 $fix.output
	rm $fix.output
	let log = ($fix.project | path join "debug.jsonl")
	let miss = (run-cache $fix [sh -c "echo fresh-v2 > output.txt"] --similar --debug $log)
	let rec = (read-debug-log $log | first)
	rm -rf $fix.project $fix.cache
	assert equal $miss.exit 0
	assert equal $rec.status "MISS" $"corrupt warm entry must report MISS, got ($rec.status)"
	print "  ok\n"
}

def test_unsafe_rel_path_allows_catchall_routes_and_blocks_traversal [] {
	print "test unsafe-rel-path? permits [...slug] and blocks traversal/rooted paths..."
	assert (not (unsafe-rel-path? "app/[...slug]/page.js"))
	assert (not (unsafe-rel-path? "chunks/a..b.js"))
	assert (unsafe-rel-path? "../escape.js")
	assert (unsafe-rel-path? ".../escape.js")
	assert (unsafe-rel-path? "..../escape.js")
	assert (unsafe-rel-path? "a/.../b.js")
	assert (unsafe-rel-path? "./a.js")
	assert (unsafe-rel-path? "a/../b.js")
	assert (unsafe-rel-path? 'a\..\b.js')
	assert (unsafe-rel-path? "/etc/passwd")
	assert (unsafe-rel-path? "C:/Windows/win.ini")
	assert (unsafe-rel-path? "")
	print "  ok\n"
}

def test_extensionless_manifest_and_json_stamp_in_cache [] {
	print "test cache run/check handles extensionless manifest and .json stamp..."
	let fix = (make-fixture)
	let extless = ($fix.project | path join "manifest_tmp")
	mv $fix.manifest $extless
	let fix = ($fix | upsert manifest $extless)
	let r = (run-cache $fix [sh -c "echo cached > output.txt"] --full)
	assert equal $r.exit 0
	rm $fix.output
	let chk = (with-env {BAYT_CACHE_DIR: $fix.cache} {
		do { cd $fix.project; ^nu $cache_nu check --manifest $extless --stamp-file .task/bayt/test.json --outs-only } | complete
	})
	let chk2 = (with-env {BAYT_CACHE_DIR: $fix.cache} {
		do { cd $fix.project; ^nu $cache_nu check --manifest $extless --stamp-file .task/bayt/test.json --outs-only } | complete
	})
	rm -rf $fix.project $fix.cache
	assert equal $chk.exit_code 10 $chk.stderr
	assert equal $chk2.exit_code 10 $chk2.stderr
	print "  ok\n"
}

def test_restore_preserves_conflicting_directory_and_anchored_excludes [] {
	print "test restore keeps existing directory on file-vs-dir conflict and preserves root-anchored excludes..."
	let fix = (make-fixture)
	"v1\n" | save -f $fix.input
	let r1 = (run-cache $fix [sh -c "echo file-v1 > output.txt"])
	assert equal $r1.exit 0

	# Replace output.txt with a directory holding an undeclared file; warm restore
	# must degrade to MISS without deleting the directory or its contents.
	rm $fix.output
	mkdir $fix.output
	"keep-me\n" | save -f ($fix.output | path join "precious.txt")
	"v2\n" | save -f $fix.input
	let log = ($fix.project | path join "debug.jsonl")
	let r2 = (run-cache $fix [sh -c "test -f output.txt/precious.txt"] --similar --debug $log)
	let rec = (read-debug-log $log | first)
	assert equal $r2.exit 0 "conflicting directory and its contents must survive warm restore"
	assert equal $rec.status "MISS" $"file-vs-dir conflict must degrade to MISS, got ($rec.status)"

	if $nu.os-info.name != "windows" {
		let shared = (mktemp -d)
		"shared-v0\n" | save -f ($shared | path join "out.txt")
		let fix_sym = (make-fixture)
		{
			name: "test", project: "test_proj", dir: ""
			srcs: {globs: ["input.txt"], exclude: []}
			outs: {globs: ["dist/out.txt"], exclude: []}
			state: {globs: []}, chainedDeps: [], cmds: []
		} | to json | save -f $fix_sym.manifest
		let rs1 = (run-cache $fix_sym [sh -c "mkdir -p dist && echo cached > dist/out.txt"] --full)
		assert equal $rs1.exit 0
		rm -rf ($fix_sym.project | path join "dist")
		^ln -s $shared ($fix_sym.project | path join "dist")
		let sym_log = ($fix_sym.project | path join "sym-debug.jsonl")
		let rs2 = (run-cache $fix_sym [sh -c "true"] --full --debug $sym_log)
		let sym_rec = (read-debug-log $sym_log | first)
		let shared_after = (open --raw ($shared | path join "out.txt"))
		rm -rf $fix_sym.project $fix_sym.cache $shared
		assert equal $rs2.exit 0
		assert equal $sym_rec.status "MISS" $"symlinked output dir outside workspace must MISS, got ($sym_rec.status)"
		assert equal $shared_after "shared-v0\n" "restore must not write through symlinked dir outside workspace"
	}

	# Root-anchored `/keep` must exclude root `keep` while keeping `build/keep`,
	# and basename excludes with parens (`foo(bar)`) or unclosed `[` must not break `wax`.
	let fix2 = (make-fixture)
	let slug_glob = if $nu.os-info.name == "windows" { [] } else { ['app/\[slug\]/*.js' 'app/\(auth\)/page.js'] }
	{
		name: "test", project: "test_proj", dir: ""
		srcs: {globs: ["input.txt"], exclude: []}
		outs: {globs: (["keep" "build/**/*" "build/{id}/**/*" "[ab].txt"] | append $slug_glob), exclude: ["/keep" "foo(bar)" "unclosed[" "build/sub/file"]}
		state: {globs: []}, chainedDeps: [], cmds: []
	} | to json | save -f $fix2.manifest
	let r3 = (run-cache $fix2 [sh -c "mkdir -p build 'build/{id}/sub' 'app/[slug]' 'app/(auth)' && echo root > keep && echo nested > build/keep && echo drop > 'build/foo(bar)' && echo keep_id > 'build/{id}/sub/file' && echo lit > '[ab].txt' && echo a > a.txt && echo b > b.txt && echo s > 'app/[slug]/item.js' && echo p > 'app/(auth)/page.js'"])
	assert equal $r3.exit 0
	let entries = (glob (cache-pat $fix2.cache "*/*") | where { |p| ($p | path type) == "dir" and not ($p | str contains "_tmp") })
	let stored = (open --raw (($entries | first) | path join "outs.manifest.json") | from json | get path)
	rm -rf $fix.project $fix.cache $fix2.project $fix2.cache
	assert ("build/keep" in $stored) $"root-anchored /keep must not drop build/keep: ($stored)"
	assert ("build/{id}/sub/file" in $stored) $"exclude build/sub/file must not prune build-id/sub/file: ($stored)"
	assert (not ("keep" in $stored)) $"root-anchored /keep must drop root keep: ($stored)"
	assert (not ("build/foo(bar)" in $stored)) $"paren basename exclude must drop foo-bar: ($stored)"
	for f in ["[ab].txt" "a.txt" "b.txt"] {
		assert ($f in $stored) $"bracket glob must preserve both literal and glob matches ($f): ($stored)"
	}
	if $nu.os-info.name != "windows" {
		assert ("app/[slug]/item.js" in $stored) $"escaped POSIX bracket glob must store app/[slug]/item.js: ($stored)"
		assert ("app/(auth)/page.js" in $stored) $"escaped literal wax pattern must store route-group page: ($stored)"
		let esc_dir = (mktemp -d)
		mkdir ($esc_dir | path join "dist/[slug]")
		"drop" | save ($esc_dir | path join "dist/[slug]/a.js")
		"drop2" | save ($esc_dir | path join "[slug].txt")
		"keep" | save ($esc_dir | path join "s.txt")
		let esc_kept = (do { cd $esc_dir; expand-globs ["**/*"] ['dist/\[slug\]/*.js' '\[slug\].txt'] | each { path relative-to $esc_dir } })
		rm -rf $esc_dir
		assert equal $esc_kept ["s.txt"]
	}

	let caret_dir = (mktemp -d)
	for f in ["a" "b" "c"] { $f | save ($caret_dir | path join $f) }
	mkdir ($caret_dir | path join "dist/cache")
	"cached" | save ($caret_dir | path join "dist/cache/data")
	let caret_kept = (do { cd $caret_dir; expand-globs ["*"] ["[^a]"] | each { path basename } })
	let slash_kept = (do { cd $caret_dir; expand-globs ["**/*"] ["a/**" "dist/**"] | each { path basename } | sort })
	let anc_excl = (do { cd $caret_dir; expand-globs ["dist/cache/**/*"] ["dist/cache"] })
	"nested-a" | save ($caret_dir | path join "dist/a")
	let dot_lit = (do { cd $caret_dir; expand-globs ["./a"] ["./a"] })
	let dot_anchored = (do { cd $caret_dir; expand-globs ["a" "dist/a"] ["./a"] | each { path relative-to $caret_dir } })
	rm -rf $caret_dir
	assert equal $caret_kept ["a"]
	assert equal $slash_kept ["a" "b" "c"]
	assert equal $anc_excl []
	assert equal $dot_lit []
	assert equal $dot_anchored [("dist" | path join "a")]
	print "  ok\n"
}

def test_unit_inputs [] {
	let fp = {inputs: {"test/a.ts": "a"}, hash_context: "ctx", unit_env: {}}
	let group = {name: suite, files: ["test/a.ts"], env: [], seeded: false}
	let key = (unit-keys $fp [$group])
	let scoped = {name: report, files: [], srcs: [".pronto/**" "test/mecha-*"], env: [], seeded: false}
	let roots = {|a, b, c| unit-keys ($fp | update inputs {"test/a.ts": $a, ".pronto/schema.sql": $b, "test/mecha-seed.sql": $c}) [$scoped $group] }
	let baseline = (do $roots a b c)
	assert equal $baseline.report (do $roots edit b c).report
	assert not equal $baseline.suite (do $roots edit b c).suite
	assert not equal $baseline.report (do $roots a edit c).report
	assert not equal $baseline.report (do $roots a b edit).report
	assert equal $key (unit-keys $fp [($group | update files ["./test/"])])
	assert error { unit-keys $fp [($scoped | insert exclude [test])] }
	assert error { unit-keys $fp [($group | update files [missing])] }
	assert error { unit-keys $fp [($group | update env [UNDECLARED])] }
}

def test_compiled_inputs [] {
	let root = (mktemp -d)
	do {
		cd $root
		mkdir .bayt
		let base = {project: app, dir: ".", outs: {globs: [], exclude: []}, state: {globs: []}, cmds: []}
		$base | merge {name: build, srcs: {globs: [program.txt], exclude: []}, chainedDeps: []} | to json | save .bayt/bayt.build.json
		$base | merge {name: test, srcs: {globs: ["*.txt"], exclude: []}, chainedDeps: [{name: build, project: app, dir: "."}]} | to json | save .bayt/bayt.test.json
		for path in [program.txt runtime.txt other.txt] { "a" | save $path }
		let groups = [
			{name: compiled, deps: false, exclude: [program.txt]}
			{name: scoped, deps: false, srcs: [runtime.txt]}
			{name: ordinary, files: [other.txt]}
		]
		let snapshot = {|arg|
			let resolved = (resolve-manifest .bayt/bayt.test.json | update unit_invocation [$arg])
			let fp = (manifest-fingerprint $resolved)
			{gate: $fp.hash, keys: (unit-keys $fp $groups)}
		}
		let before = (do $snapshot alpha)
		"longer" | save -f program.txt
		let edit = (do $snapshot alpha)
		assert not equal $before.gate $edit.gate
		assert not equal $before.keys.ordinary $edit.keys.ordinary
		for name in [compiled scoped] {
			assert equal ($before.keys | get $name) ($edit.keys | get $name)
		}
		"longer" | save -f other.txt
		let sibling = (do $snapshot alpha)
		let args = (do $snapshot beta)
		"longer" | save -f runtime.txt
		let runtime = (do $snapshot alpha)
		for name in [compiled scoped] {
			assert equal ($edit.keys | get $name) ($sibling.keys | get $name)
			assert not equal ($sibling.keys | get $name) ($args.keys | get $name)
			assert not equal ($sibling.keys | get $name) ($runtime.keys | get $name)
		}
	}
	rm -r $root
}
