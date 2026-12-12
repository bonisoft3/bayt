#!/usr/bin/env nu
# Tests for generate.nu's pure helpers.
#
# Run with: nu generate_test.nu (from this directory).

use std/assert
use ./depot.nu [repo-of]
use ./generate.nu [scan-dir, _inject-runtime, _to-yaml, scan-projects, scan-ancestors, clear-bayt-dir, find-workspace-root, workspace-module, root-for, partition-scan, topo-schedule, run-schedule, check-dirs, custom-outputs, pass1, cross-runtime-dep-strings, regen-project]
use ../runtime/tools.nu [run-cue]

const bayt_dir_const = (path self | path dirname | path dirname)

def main [] {
	print "Running generate.nu tests...\n"
	test_custom_outputs

	test_repo_of_strips_a_plain_tag
	test_repo_of_keeps_a_ref_that_has_none
	test_repo_of_survives_a_templated_tag
	test_repo_of_survives_a_nested_default
	test_repo_of_keeps_a_registry_port
	test_repo_of_ignores_a_slash_inside_a_template
	test_scan_dir_answers_the_scan_s_spelling
	test_scan_dir_answers_dot_at_the_root
	test_scan_dir_leaves_a_posix_dir_alone
	test_scan_finds_projects_outside_a_repository
	test_scan_honours_git_excludes_in_a_work_tree
	test_inject_runtime_rewrites_the_published_image
	test_inject_runtime_climbs_out_of_a_nested_project
	test_inject_runtime_defaults_to_the_image_without_the_env
	test_inject_runtime_keeps_service_order
	test_clear_keeps_the_env_file
	test_scan_places_a_nested_rooted_project_where_it_sits
	test_scan_reads_a_rooted_project_from_its_bayt_cue
	test_root_walk_stops_at_cue_mod
	test_module_is_the_published_one
	test_module_walk_stops_at_the_workspace_root
	test_a_rooted_project_containing_here_is_the_root
	test_root_for_handles_windows_paths
	test_a_plain_project_runs_from_the_cue_mod_root
	test_a_rooted_cue_mod_root_is_rooted
	test_a_dir_where_the_project_sits_passes
	test_a_dir_elsewhere_fails_naming_both
	test_partition_keeps_a_nested_root_s_subtree_to_it
	test_partition_handles_windows_paths
	test_partition_marks_a_nested_root_in_the_index
	test_a_ref_to_a_nested_root_is_refused
	test_partition_passes_only_outermost_roots
	test_pass1_reads_sibling_bayt_json
	test_scan_ancestors_skips_siblings_and_stops_at_rooted
	test_scan_projects_fails_when_pronto_bayt_json_missing
	test_scan_skips_nested_cue_module
	test_cross_runtime_deps_resolve_buildless_through_depends_on
	test_bayt_project_directory_layout
	test_repo_of_slices_non_ascii_chars
	test_to_yaml_quotes_yaml11_booleans_and_dates_outside_block_scalars
	test_run_schedule_empty_is_noop
	test_scan_projects_handles_non_ascii_paths_in_git_repo
	if $nu.os-info.name != "windows" {
		test_symlinked_cwd_resolves_workspace_and_rooted_project
	}

	print "\nAll generate.nu tests passed!"
}

def check [label: string, ref: string, want: string] {
	assert equal (repo-of $ref) $want
	print $"  PASS  ($label)"
}

def test_repo_of_strips_a_plain_tag [] {
	check "plain tag" "bayt-guis_iris-build_bayt:latest" "bayt-guis_iris-build_bayt"
}

def test_repo_of_keeps_a_ref_that_has_none [] {
	check "untagged ref" "gcr.io/trash-362115/iris-database" "gcr.io/trash-362115/iris-database"
}

# The generated `image:` carries an uninterpolated `${BAYT_IMAGE_TAG:-latest}`.
# Cutting at the LAST colon lands inside that default and yields a repo ending
# in `:${BAYT_IMAGE_TAG`.
def test_repo_of_survives_a_templated_tag [] {
	check "templated tag" "${ORG:-o}.registry.example/${PROJ:-p}/bayt-x:${BAYT_IMAGE_TAG:-latest}" "${ORG:-o}.registry.example/${PROJ:-p}/bayt-x"
}

# A local image's tag defaults to the compose project, a default nested inside
# the first: the cut must skip both.
def test_repo_of_survives_a_nested_default [] {
	check "nested default" "bayt-x:${BAYT_IMAGE_TAG:-${COMPOSE_PROJECT_NAME}}" "bayt-x"
}

# Cutting at the FIRST colon instead takes the registry's port for a tag.
def test_repo_of_keeps_a_registry_port [] {
	check "registry port" "registry:5000/foo/bar:1.2.3" "registry:5000/foo/bar"
}

# A '/' inside a template is not a path separator, so it must not reset the
# search for the tag colon.
def test_repo_of_ignores_a_slash_inside_a_template [] {
	check "slash in template" "${R:-a/b}/img:${T:-latest}" "${R:-a/b}/img"
}

# The scan keys its rows by a forward-slash dir and a project is looked up by
# this, so a platform spelling its own paths differently misses every row —
# and the fallback that covers a miss cannot read a bayt.json-backed stub.
# Windows is that platform, and nothing else in this suite runs there.
def test_scan_dir_answers_the_scan_s_spelling [] {
	assert equal (scan-dir "apps\\shadcnui") "apps/shadcnui"
	print "  PASS  a windows dir answers in the scan's slashes"
}

def test_scan_dir_answers_dot_at_the_root [] {
	assert equal (scan-dir "") "."
	print "  PASS  the workspace root answers ."
}

def test_scan_dir_leaves_a_posix_dir_alone [] {
	assert equal (scan-dir "apps/truco") "apps/truco"
	print "  PASS  a posix dir is unchanged"
}

# _inject-runtime's failure mode is silent: a rewrite that does not happen
# leaves the published image as the build context, which builds fine and
# looks intentional. Nothing downstream notices, so the behaviour is pinned
# here rather than trusted.
def _svc [ctx: string]: nothing -> record {
	{services: {a: {build: {additional_contexts: {bayt: $ctx, other: "service:x"}}}}}
}
const IMG = "docker-image://bonitao/bayt-runtime:1.0.1@sha256:e0f4"

def test_inject_runtime_rewrites_the_published_image [] {
	print "test the published image becomes a relative runtime path..."
	# `../` even at the root: the compose file sits in `.bayt/`, so every
	# path climbs out of that before the repo-relative part.
	let got = (with-env {BAYT_RUNTIME_DIR: "plugins/bayt"} { _inject-runtime (_svc $IMG) "." })
	assert equal $got.services.a.build.additional_contexts.bayt "../plugins/bayt/runtime"
	# Siblings are left alone: the rewrite is keyed on the context name.
	assert equal $got.services.a.build.additional_contexts.other "service:x"
}

# One `../` per path segment plus one for the project's own .bayt dir; the
# compose file resolves its contexts relative to itself, not the repo root.
def test_inject_runtime_climbs_out_of_a_nested_project [] {
	print "test the relative path climbs out of a nested project..."
	let got = (with-env {BAYT_RUNTIME_DIR: "plugins/bayt"} { _inject-runtime (_svc $IMG) "libraries/logs" })
	assert equal $got.services.a.build.additional_contexts.bayt "../../../plugins/bayt/runtime"
}

# Unset is the published path, overridable at compose time: a rooted
# project's composes serve its own repository, which has no runtime tree,
# and the monorepo, whose .bayt/.env names one through BAYT_RUNTIME.
def test_inject_runtime_defaults_to_the_image_without_the_env [] {
	print "test an unset BAYT_RUNTIME_DIR keeps the image as BAYT_RUNTIME's default..."
	let got = (with-env {BAYT_RUNTIME_DIR: ""} { _inject-runtime (_svc $IMG) "." })
	assert equal $got.services.a.build.additional_contexts.bayt $"${BAYT_RUNTIME:-($IMG)}"
	assert equal $got.services.a.build.additional_contexts.other "service:x"
}

# A scan that asked git alone came back empty outside a work tree, and every
# cross-project ref then failed as an unknown project naming no cause; the act
# replay's build context, which leaves .git out, was such a place.
def test_scan_finds_projects_outside_a_repository [] {
	print "test the scan walks a workspace that is no work tree..."
	let dir = (mktemp -d)
	mkdir ($dir | path join app) ($dir | path join dist/app)
	"dist/\n" | save ($dir | path join .gitignore)
	for d in [app, dist/app] { _project $dir $d }
	let got = (_scanned $dir)
	assert equal $got ["app"]
}

# In a work tree the scan is git's own listing, so every exclude git honours
# still holds: a scratch copy of a project under .git/info/exclude would
# otherwise join the index under a name another project already has.
def test_scan_honours_git_excludes_in_a_work_tree [] {
	print "test the scan keeps git's excludes in a work tree..."
	let dir = (mktemp -d)
	^git -C $dir init -q
	mkdir ($dir | path join app) ($dir | path join scratch/app)
	"scratch/\n" | save --append ($dir | path join .git/info/exclude)
	for d in [app, scratch/app] { _project $dir $d }
	let got = (_scanned $dir)
	assert equal $got ["app"]
}

def _project [root: string, d: string] {
	"" | save ($root | path join $d bayt.cue)
	{name: ($d | str replace "/" "_"), dir: $d, targets: {}} | to json | save ($root | path join $d bayt.json)
}

# The scan's project names, with the workspace removed whether it answers or throws.
def _scanned [dir: string]: nothing -> list<string> {
	let got = (try { scan-projects $dir | get name } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	rm -rf $dir
	$got
}

# The record is rebuilt service by service, so order is not free. Emitted
# order is the diff a reviewer reads.
def test_inject_runtime_keeps_service_order [] {
	print "test rebuilding the record preserves service order..."
	let d = {services: {zeta: {build: {additional_contexts: {bayt: $IMG}}}, alpha: {image: "x"}, mid: {build: {additional_contexts: {bayt: $IMG}}}}}
	let got = (with-env {BAYT_RUNTIME_DIR: "plugins/bayt"} { _inject-runtime $d "." })
	assert equal ($got.services | columns) ["zeta", "alpha", "mid"]
}

# .bayt/.env is the monorepo's own file (MONOREPO=service): regeneration
# rebuilds everything around it and never touches it.
def test_clear_keeps_the_env_file [] {
	print "test clearing .bayt keeps .env and drops the rest..."
	let dir = (mktemp -d | path join .bayt)
	mkdir ($dir | path join sub)
	"MONOREPO=service\n" | save ($dir | path join .env)
	"x" | save ($dir | path join compose.yaml)
	"x" | save ($dir | path join sub/stale.json)
	clear-bayt-dir $dir
	let left = (ls -a $dir | get name | path basename | sort)
	rm -rf ($dir | path dirname)
	assert equal $left [".env"]
}

def _rooted [root: string, d: string] {
	mkdir ($root | path join $d)
	"" | save ($root | path join $d bayt.cue)
	{name: ($d | str replace -a "/" "_"), dir: ".", targets: {}} | to json | save ($root | path join $d bayt.json)
}

# Nested in the monorepo, a project rooted at itself declares dir "."; the
# outer scan places it where it sits, so nothing of it is written at the
# root's .bayt/.
def test_scan_places_a_nested_rooted_project_where_it_sits [] {
	print "test the outer scan places a nested rooted project by location..."
	let dir = (mktemp -d)
	mkdir ($dir | path join app)
	_project $dir app
	_rooted $dir apps/ws
	let rows = (try { scan-projects $dir } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	rm -rf $dir
	assert equal ($rows | sort-by name | select name dir_rel rooted) [
		{name: app, dir_rel: app, rooted: false}
		{name: apps_ws, dir_rel: apps/ws, rooted: true}
	]
}

# A project with no bayt.json is read by file-mode export; its dir roots it.
def test_scan_reads_a_rooted_project_from_its_bayt_cue [] {
	print "test the scan reads a rooted project from its bayt.cue..."
	let dir = (mktemp -d)
	mkdir ($dir | path join apps/ws)
	'project: {name: "apps_ws", dir: ".", targets: {}}' | save ($dir | path join apps/ws bayt.cue)
	let rows = (try { scan-projects $dir } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	rm -rf $dir
	assert equal ($rows | select name dir_rel rooted) [{name: apps_ws, dir_rel: apps/ws, rooted: true}]
}






# A scan row; `at` is where its bayt.cue sits, which a project below a nested
# root does not declare (its dir is relative to that root).
def _row [name: string, dir_rel: string, rooted: bool, at?: string] {
	{path: $"/w/($at | default $dir_rel)/bayt.cue", name: $name, dir_rel: $dir_rel, targets: {}, rooted: $rooted}
}

# A project below a nested root belongs to that root: generated against this
# one, its paths would be the monorepo's, not its own checkout's.
def test_partition_keeps_a_nested_root_s_subtree_to_it [] {
	print "test a nested root's subtree stays out of this root's schedule..."
	let got = (partition-scan [(_row root "." false) (_row ws apps/ws true) (_row svc svc false apps/ws/svc) (_row lib libs/x false)])
	assert equal ($got.local | get name) [root lib]
	assert equal ($got.nested | get dir_rel) [apps/ws]
}

# The index marks a nested root, so a ref to it is refused by name rather
# than reported as unknown.
def test_partition_marks_a_nested_root_in_the_index [] {
	print "test the index marks a nested root..."
	let got = (partition-scan [(_row root "." false) (_row ws apps/ws true) (_row svc svc false apps/ws/svc)])
	assert equal $got.index {root: ".", ws: {rooted: apps/ws}}
}

def test_partition_handles_windows_paths [] {
	print "test partition-scan handles windows paths..."
	let scanned = [
		{path: 'D:\w\bayt.cue', name: "root", dir_rel: ".", targets: {}, rooted: false}
		{path: 'D:\w\apps\ws\bayt.cue', name: "ws", dir_rel: "apps/ws", targets: {}, rooted: true}
		{path: 'D:\w\apps\ws\svc\bayt.cue', name: "svc", dir_rel: "svc", targets: {}, rooted: false}
	]
	let got = (partition-scan $scanned)
	assert equal ($got.local | get name) [root]
	assert equal ($got.nested | get dir_rel) [apps/ws]
}

# A project rooted at itself has no siblings: its manifests state dir ".",
# its own root, which a dependent here would read as this root.
def test_a_ref_to_a_nested_root_is_refused [] {
	print "test a ref to a nested root is refused..."
	let app = {path: "/w/app/bayt.cue", name: app, dir_rel: app, targets: {build: {deps: ["ws:build"]}}, rooted: false}
	let parts = (partition-scan [$app (_row ws apps/ws true)])
	let got = (try { topo-schedule [app] $parts.local $parts.index; "scheduled" } catch {|e| $e.rendered | ansi strip })
	assert str contains $got "ws:build names ws, rooted at itself in apps/ws"
}

# A root nested in a nested root is generated by the outer one's pass; this
# root starts only the outermost, or the inner would be generated twice.
def test_partition_passes_only_outermost_roots [] {
	print "test only the outermost nested roots get a pass..."
	let got = (partition-scan [(_row root "." false) (_row ws apps/ws true) (_row inner apps/ws/inner true)])
	assert equal ($got.nested | get name) [ws]
	assert equal ($got.local | get name) [root]
}

# The walk reads no bayt.cue: it stops at the nearest cue.mod, and the scan
# from there says which root a run belongs to.
def test_root_walk_stops_at_cue_mod [] {
	print "test the root walk stops at the nearest cue.mod..."
	let dir = (mktemp -d)
	mkdir ($dir | path join cue.mod) ($dir | path join plugins/bayt/core)
	"package bayt\n#x: #MapAsList\n" | save ($dir | path join plugins/bayt/core bayt.cue)
	let got = (find-workspace-root ($dir | path join plugins/bayt/core))
	rm -rf $dir
	assert equal $got $dir
}

# A project's ports are salted with the module it is published under, a member
# module's own, so its mirror, whose root module that is, generates the same
# ones; a major bump is no new project.
def test_module_is_the_published_one [] {
	print "test the port module is the member module's, else the workspace's..."
	let dir = (mktemp -d)
	mkdir ($dir | path join cue.mod) ($dir | path join apps/m/cue.mod) ($dir | path join apps/m/sub) ($dir | path join apps/plain)
	'module: "example.org"\n' | save ($dir | path join cue.mod module.cue)
	'deps: "github.com/acme/m@v2": replaceWith: "./apps/m"\n' | save ($dir | path join cue.mod local-module.cue)
	'module: "github.com/acme/m@v2"\n' | save ($dir | path join apps/m/cue.mod module.cue)
	let mirrored = (workspace-module ($dir | path join apps/m/sub))
	let plain = (workspace-module ($dir | path join apps/plain))
	rm -rf $dir
	assert equal $mirrored "github.com/acme/m"
	assert equal $plain "example.org"
}

# The walk compared an expanded directory to an unexpanded root, so a relative
# or symlinked path (macOS's /var is /private/var) never met the root and took
# an enclosing module's, moving every default port.
def test_module_walk_stops_at_the_workspace_root [] {
	print "test the module walk stops at the workspace root..."
	let outer = (mktemp -d)
	let ws = ($outer | path join ws)
	mkdir ($outer | path join cue.mod) ($ws | path join cue.mod) ($ws | path join apps/plain)
	'module: "github.com/enclosing/x"\n' | save ($outer | path join cue.mod module.cue)
	'module: "example.org"\n' | save ($ws | path join cue.mod module.cue)
	let relative = (do { cd $ws; workspace-module "apps/plain" })
	let absolute = (workspace-module ($ws | path join apps/plain))
	rm -rf $outer
	assert equal $relative "example.org"
	assert equal $absolute "example.org"
}

# Run from inside a project rooted at itself, under an outer cue.mod, the run
# is that project's own root.
def test_a_rooted_project_containing_here_is_the_root [] {
	print "test a rooted project containing here is the root..."
	let scanned = [(_row root "." false) (_row ws apps/ws true) (_row inner apps/ws/inner true)]
	assert equal (root-for $scanned /w /w/apps/ws/src) {root: /w/apps/ws, rooted: true}
	assert equal (root-for $scanned /w /w/apps/ws/inner) {root: /w/apps/ws/inner, rooted: true}
}

def test_root_for_handles_windows_paths [] {
	print "test root-for handles windows paths..."
	let scanned = [
		{path: 'D:\w\apps\ws\bayt.cue', name: "ws", dir_rel: "apps/ws", targets: {}, rooted: true}
	]
	assert equal (root-for $scanned 'D:\w' 'D:\w\apps\ws\src') {root: 'D:/w/apps/ws', rooted: true}
	assert equal (root-for $scanned 'D:\w' 'D:\w\apps\ws') {root: 'D:/w/apps/ws', rooted: true}
	let scanned_posix = [
		{path: 'D:/w/apps/ws/bayt.cue', name: "ws", dir_rel: "apps/ws", targets: {}, rooted: true}
	]
	assert equal (root-for $scanned_posix 'D:\w' 'D:\w\apps\ws\src') {root: 'D:/w/apps/ws', rooted: true}
}

def test_a_plain_project_runs_from_the_cue_mod_root [] {
	print "test a plain project runs from the cue.mod root..."
	let scanned = [(_row root "." false) (_row ws apps/ws true) (_row lib libs/x false)]
	assert equal (root-for $scanned /w /w/libs/x) {root: /w, rooted: false}
}

# A mirror's root: the cue.mod and the rooted project in one directory.
def test_a_rooted_cue_mod_root_is_rooted [] {
	print "test a cue.mod root holding a rooted project is rooted..."
	let scanned = [{path: "/w/bayt.cue", name: app, dir_rel: ".", targets: {}, rooted: true}]
	assert equal (root-for $scanned /w /w) {root: /w, rooted: true}
}

# A dir is authored, never inferred; checked against where its bayt.cue sits,
# so a stale one fails here instead of writing a .bayt/ somewhere else.
def test_a_dir_where_the_project_sits_passes [] {
	print "test declared dirs matching their places pass..."
	check-dirs [(_row root "." false) (_row lib libs/x false) (_row ws apps/ws true)] /w
}

def test_a_dir_elsewhere_fails_naming_both [] {
	print "test a declared dir elsewhere fails, naming both..."
	let got = (try { check-dirs [(_row sub apps/ws/sub false sub)] /w; "passed" } catch {|e| $e.rendered | ansi strip })
	assert str contains $got "sub declares dir apps/ws/sub but its bayt.cue sits at sub"
}


def test_custom_outputs [] {
	let bundle = {
		manifest: {files: {build: {}}}
		taskfile: {files: {build: {}}}
		docker: {dockerfiles: {}, compose: {files: {}}}
		skaffold: {files: {}}
		vscode: {files: {}}
		passthrough: {files: [
			{name: "say.yaml", data: {say: {lint: {do: "task lint"}}}}
			{name: "settings.json", data: {enabled: true}}
			{name: "message.txt", data: "exact bytes"}
		]}
	}
	let emitted = custom-outputs $bundle
	assert equal ($emitted.0.body | from yaml) $bundle.passthrough.files.0.data
	assert equal ($emitted.1.body | from json) {_generated_from: "@generated by bayt from bayt.cue — do not edit", enabled: true}
	assert equal $emitted.2.body "exact bytes"
	for name in ["../say.yaml" "/say.yaml" "Taskfile.build.yaml" "compose.yaml" "depot.hcl"] {
		let rejected = try {
			custom-outputs ($bundle | update passthrough.files [{name: $name, data: {}}])
			false
		} catch { true }
		assert $rejected $"accepted ($name)"
	}
	let repeated = try {
		custom-outputs ($bundle | update passthrough.files [$bundle.passthrough.files.0 $bundle.passthrough.files.0])
		false
	} catch { true }
	assert $repeated "accepted duplicate custom filenames"
	print "  PASS custom outputs preserve data and reject path escapes and collisions"
}

def test_pass1_reads_sibling_bayt_json [] {
	print "test pass1 reads sibling bayt.json directly..."
	let dir = (mktemp -d)
	{targets: {test: {cmd: "echo ok"}}} | to json | save ($dir | path join "bayt.json")
	'@extern(embed)
package fixture
data: _ @embed(file="bayt.json")
' | save ($dir | path join "bayt.cue")
	let got = (pass1 ($dir | path join "bayt.cue"))
	rm -rf $dir
	assert equal $got {test: {cmd: "echo ok"}}
}

# Single-project leaf generation walks only ancestors up to the first rooted
# project: sibling bayt.cue files (even invalid ones) and outer roots beyond a
# nested root are never evaluated.
def test_scan_ancestors_skips_siblings_and_stops_at_rooted [] {
	print "test scan-ancestors ignores siblings and stops at first rooted ancestor..."
	let dir = (mktemp -d)
	mkdir ($dir | path join cue.mod) ($dir | path join apps/leaf) ($dir | path join apps/broken) ($dir | path join apps/ws/sub)
	"" | save ($dir | path join bayt.cue)
	{name: "root", dir: "", targets: {}} | to json | save ($dir | path join bayt.json)
	_project $dir apps/leaf
	_rooted $dir apps/ws
	"" | save ($dir | path join apps/ws/sub bayt.cue)
	{name: "sub", dir: "sub", targets: {}} | to json | save ($dir | path join apps/ws/sub bayt.json)
	"not valid cue {" | save ($dir | path join apps/broken bayt.cue)

	let leaf_anc = (try { scan-ancestors $dir ($dir | path join apps/leaf) } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	let nested_anc = (try { scan-ancestors $dir ($dir | path join apps/ws/sub) } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	rm -rf $dir

	assert equal ($leaf_anc | get name) ["apps_leaf", "root"]
	assert equal (root-for $leaf_anc $dir ($dir | path join apps/leaf)) {root: $dir, rooted: false}
	assert equal ($nested_anc | get name) ["sub", "apps_ws"]
	assert equal (root-for $nested_anc $dir ($dir | path join apps/ws/sub)) {root: ($dir | path join apps/ws | str replace --all '\' '/'), rooted: true}
}

def test_scan_projects_fails_when_pronto_bayt_json_missing [] {
	print "test scan-projects fails on pronto stub missing bayt.json and skips schema-only bayt.cue..."
	let dir = (mktemp -d)
	mkdir ($dir | path join cue.mod) ($dir | path join apps/app) ($dir | path join apps/schema)
	"package schema\n#Foo: string\n" | save ($dir | path join apps/schema bayt.cue)
	let skipped = (try { scan-projects ($dir | path join apps/schema) } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	assert equal $skipped []

	"package app\n\n_baytJson: true\n" | save ($dir | path join apps/app bayt.cue)
	let failed = (try {
		scan-projects $dir
		false
	} catch {|e|
		$e.rendered | str contains "is missing"
	})
	rm -rf $dir
	assert $failed "expected scan-projects to fail when pronto bayt.cue lacks sibling bayt.json"
}

def test_scan_skips_nested_cue_module [] {
	print "test scan-projects skips nested cue.mod modules while keeping the workspace's members..."
	let dir = (mktemp -d)
	mkdir ($dir | path join cue.mod) ($dir | path join apps/a/cue.mod) ($dir | path join exp/tmpl/cue.mod) ($dir | path join exp/tmpl/sub)
	'module: "example.com/root@v0"' | save ($dir | path join cue.mod module.cue)
	mkdir ($dir | path join apps/up/cue.mod)
	'deps: "example.com/a@v0": replaceWith: "./apps/a"' | save ($dir | path join cue.mod local-module.cue)
	'module: "example.com/up@v0"' | save ($dir | path join apps/up/cue.mod module.cue)
	'deps: "example.com/lib@v0": replaceWith: "../../lib"' | save ($dir | path join apps/up/cue.mod local-module.cue)
	"" | save ($dir | path join apps/up bayt.cue)
	{name: "apps_up", dir: "apps/up", targets: {}} | to json | save ($dir | path join apps/up bayt.json)
	'module: "example.com/a@v0"' | save ($dir | path join apps/a/cue.mod module.cue)
	"" | save ($dir | path join apps/a bayt.cue)
	{name: "apps_a", dir: "apps/a", targets: {}} | to json | save ($dir | path join apps/a bayt.json)
	'module: "example.com/tmpl@v0"' | save ($dir | path join exp/tmpl/cue.mod module.cue)
	"" | save ($dir | path join exp/tmpl bayt.cue)
	{name: "tmpl", dir: ".", targets: {}} | to json | save ($dir | path join exp/tmpl bayt.json)
	"" | save ($dir | path join exp/tmpl/sub bayt.cue)
	{name: "sub", dir: "sub", targets: {}} | to json | save ($dir | path join exp/tmpl/sub bayt.json)

	let rows = (try { scan-projects $dir } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	rm -rf $dir
	assert equal ($rows | get name | sort) ["apps_a" "apps_up"]
}

# Cross-project runtime `compose.depends_on` edges must resolve their target
# manifests in regen-project and topo-schedule so buildless intermediaries are
# omitted from Compose additional_contexts and depot.hcl while buildable targets
# behind them are preserved.
def test_cross_runtime_deps_resolve_buildless_through_depends_on [] {
	print "test cross-project compose.depends_on resolves buildless services..."
	let idx = {app: "apps/app", foo: "libs/foo", foo_bar: "libs/foo_bar"}
	let got_refs = (cross-runtime-dep-strings {
		integrate: {
			compose: {
				depends_on: {
					"foo_bar-db": {condition: "service_started"}
					"app-self": {condition: "service_started"}
					"overlay-external": {condition: "service_started"}
				}
			}
		}
	} $idx "apps/app")
	assert equal $got_refs ["foo_bar:db"]

	let dir = (mktemp -d | path expand)
	let bayt_dir = $bayt_dir_const
	mkdir ($dir | path join "cue.mod") ($dir | path join "plugins") ($dir | path join "apps" "backproj") ($dir | path join "apps" "dbproj") ($dir | path join "apps" "consumer")
	"module: \"example.org/ws\"\nlanguage: version: \"v0.18.0\"\ndeps: \"github.com/bonisoft3/bayt@v0\": {v: \"v0.0.0\", default: true}\n" | save ($dir | path join "cue.mod" "module.cue")
	"deps: \"github.com/bonisoft3/bayt@v0\": replaceWith: \"./plugins/bayt\"\n" | save ($dir | path join "cue.mod" "local-module.cue")
	if $nu.os-info.name == "windows" {
		cp -r $bayt_dir ($dir | path join "plugins" "bayt")
	} else {
		^ln -s $bayt_dir ($dir | path join "plugins" "bayt")
	}

	try {
		"package backproj\n" | save ($dir | path join "apps" "backproj" "bayt.cue")
		{
			name: "backproj", dir: "apps/backproj",
			targets: {
				api: {
					cmd: {builtin: {do: "true"}}
					dockerfile: {from: {name: "busybox:1.36"}}
					compose: {up: true}
				}
			}
		} | to json | save ($dir | path join "apps" "backproj" "bayt.json")

		"package dbproj\n" | save ($dir | path join "apps" "dbproj" "bayt.cue")
		{
			name: "dbproj", dir: "apps/dbproj",
			targets: {
				db: {
					dockerfile: {from: null}
					compose: {
						up: true
						image: "postgres:18"
						depends_on: {"backproj-api": {condition: "service_started"}}
					}
				}
			}
		} | to json | save ($dir | path join "apps" "dbproj" "bayt.json")

		"package consumer\n" | save ($dir | path join "apps" "consumer" "bayt.cue")
		{
			name: "consumer", dir: "apps/consumer",
			targets: {
				integrate: {
					cmd: {builtin: {do: "true"}}
					dockerfile: {from: {name: "busybox:1.36"}}
					compose: {
						up: true
						depends_on: {"dbproj-db": {condition: "service_started"}}
					}
				}
			}
		} | to json | save ($dir | path join "apps" "consumer" "bayt.json")

		let scanned = (scan-projects $dir)
		let parts = (partition-scan $scanned)
		let sched = (topo-schedule ["apps/consumer"] $parts.local $parts.index)
		# backproj must come before dbproj, and dbproj before consumer.
		assert equal $sched.order ["apps/backproj" "apps/dbproj" "apps/consumer"]

		do {
			cd $dir
			for d in $sched.order {
				let row = ($parts.local | where dir_rel == $d | first)
				regen-project $row.path $d $parts.index $dir $row.targets --depot
			}
		}

		let comp = (open ($dir | path join "apps" "consumer" ".bayt" "compose.integrate.yaml"))
		let ctx = ($comp.services."consumer-integrate".build.additional_contexts? | default {})
		assert (($ctx | get -o "dbproj-db") == null) $"buildless cross-project runtime dep must not appear in additional_contexts: ($ctx)"
		assert equal ($ctx | get -o "backproj-api") "service:backproj-api"
		let depot = (open --raw ($dir | path join "apps" "consumer" ".bayt" "depot.hcl"))
		assert (not ($depot | str contains '"dbproj-db"')) $"depot.hcl must exclude cross-project buildless service: ($depot)"
		assert ($depot | str contains '"consumer-integrate"')
	} catch {|e|
		rm -rf $dir
		error make {msg: ($e.rendered? | default $e.msg)}
	}
	rm -rf $dir
}

def test_bayt_project_directory_layout [] {
	print "test _baytProject directory layout reassembles project.json + targets/*.json..."
	let dir = (mktemp -d)
	mkdir ($dir | path join cue.mod) ($dir | path join apps/split/.pronto/bayt/targets)
	'module: "example.com/root@v0"' | save ($dir | path join cue.mod module.cue)
	"package split\n\n_baytProject: \".pronto/bayt\"\n" | save ($dir | path join apps/split bayt.cue)
	{name: "stale", dir: "apps/split", targets: {legacy: {cmd: {builtin: {do: "echo stale"}}}}} | to json | save ($dir | path join apps/split bayt.json)
	{name: "split", dir: "apps/split"} | to json | save ($dir | path join apps/split/.pronto/bayt/project.json)
	{cmd: {builtin: {do: "echo test"}}} | to json | save ($dir | path join apps/split/.pronto/bayt/targets/test.json)
	let rows = (try { scan-projects $dir } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	let targets = (try { pass1 ($dir | path join apps/split bayt.cue) } catch {|e| rm -rf $dir; error make {msg: $e.msg} })
	rm -rf ($dir | path join apps/split/.pronto/bayt/targets)
	let missing_targets = (try { scan-projects $dir; false } catch {|e| $e.rendered | str contains "targets" })
	mkdir ($dir | path join apps/split/.pronto/bayt/targets)
	rm -rf ($dir | path join apps/split/.pronto/bayt/project.json)
	let failed = (try { scan-projects $dir; false } catch {|e| $e.rendered | str contains "is missing" })
	rm -rf $dir
	assert equal ($rows | get name) ["split"]
	assert equal ($targets | columns) ["test"]
	assert $missing_targets "expected scan-projects to fail when _baytProject lacks targets/"
	assert $failed "expected scan-projects to fail when _baytProject lacks project.json"
}

# `split chars` yields a char index while `str substring` indexes UTF-8 bytes;
# multi-byte characters before `:` cut mid-codepoint or too early under byte slicing.
def test_repo_of_slices_non_ascii_chars [] {
	check "non-ascii template" "${ORG:-café}/img:${T:-latest}" "${ORG:-café}/img"
	check "non-ascii repo" "régistry:5000/café/app:1.0" "régistry:5000/café/app"
}

# Nushell's YAML 1.2 emitter leaves YAML 1.1 booleans and ISO-8601 dates
# unquoted, which yaml.v3 / YAML 1.1 consumers (go-task, compose, skaffold)
# decode as bool or time.Time. Block scalars must stay untouched.
def test_to_yaml_quotes_yaml11_booleans_and_dates_outside_block_scalars [] {
	print "test _to-yaml quotes YAML 1.1 booleans and ISO-8601 dates outside block scalars..."
	let doc = {
		on: "yes"
		off: "NO"
		y: "n"
		date: "2026-12-02"
		ts: "2026-12-02T12:26:17Z"
		ts_off: "2026-12-02 12:26:17.25+02:00"
		sexagesimal: "12:34"
		seq: ["On" "Off" "2026-12-02" "12:34" "http://127.0.0.1:8080" "plain"]
		indented_block: "  something\non: yes\n"
		items: [
			{cmd: "if yes\n  on\n  2026-12-02\nfi\n", on: "yes"}
			"line1\n\nyes\n2026-12-02\n"
			"  seq_indented\non: yes\n"
		]
		real_bool: true
	}
	let y = (_to-yaml $doc)
	assert ($y | str contains '"on": "yes"') $y
	assert ($y | str contains '"off": "NO"') $y
	assert ($y | str contains '"y": "n"') $y
	assert ($y | str contains 'date: "2026-12-02"') $y
	assert ($y | str contains 'ts: "2026-12-02T12:26:17Z"') $y
	assert ($y | str contains 'ts_off: "2026-12-02 12:26:17.25+02:00"') $y
	assert ($y | str contains '- "On"') $y
	assert ($y | str contains '- "2026-12-02"') $y
	assert ($y | str contains '- http://127.0.0.1:8080') $y
	assert ($y | str contains '- plain') $y
	assert ($y | str contains "      on\n      2026-12-02\n") $"block scalar body must not be rewritten:\n($y)"
	assert ($y | str contains "  yes\n  2026-12-02\n") $"sequence block scalar body must not be rewritten:\n($y)"
	assert ($y | str contains "    something\n  on: yes\n") $"|2 block scalar body must not be rewritten:\n($y)"
	assert ($y | str contains "  \"on\": \"yes\"") $"sibling key after compact list block scalar must be quoted:\n($y)"
	assert ($y | str contains "real_bool: true") $y
	let parsed = ($y | from yaml)
	assert equal $parsed $doc
	assert equal ($y | from yaml --spec 1.1) $doc
	assert equal $parsed.indented_block "  something\non: yes\n"
	assert equal $parsed.items.2 "  seq_indented\non: yes\n"
	assert equal ((_to-yaml "  something\non: yes\n") | from yaml) "  something\non: yes\n"

	let plain = {version: "3", tasks: {build: {cmds: ["echo ok"], silent: true}}}
	assert equal (_to-yaml $plain) ($plain | to yaml)
}

def test_run_schedule_empty_is_noop [] {
	print "test run-schedule handles an empty schedule..."
	run-schedule {order: [], edges: []} [] {} /w
}

def test_scan_projects_handles_non_ascii_paths_in_git_repo [] {
	print "test scan-projects reads non-ascii project dirs in git work trees..."
	let dir = (mktemp -d)
	^git -C $dir init -q
	let empty_blob = ("" | ^git -C $dir hash-object -w --stdin | str trim)
	([($"100644 ($empty_blob) 0\t" | into binary) 0x[ff fe 0a]] | bytes collect) | ^git -C $dir update-index --index-info
	if $nu.os-info.name != "windows" {
		"not a manifest\n" | save ($dir | path join 'notes\bayt.cue')
	}
	mkdir ($dir | path join "apps/café") ($dir | path join "\u{feff}bom")
	_project $dir "apps/café"
	_project $dir "\u{feff}bom"
	let got = (_scanned $dir)
	if ($dir | path exists) { rm -rf $dir }
	assert equal ($got | sort) ["apps_café" "\u{feff}bom"]

	let dir2 = (mktemp -d)
	^git -C $dir2 init -q
	let empty_blob2 = ("" | ^git -C $dir2 hash-object -w --stdin | str trim)
	# A non-UTF-8 manifest path must fail loudly instead of silently dropping a project.
	([($"100644 ($empty_blob2) 0\t" | into binary) 0x[ff fe] ("/bayt.cue\n" | into binary)] | bytes collect) | ^git -C $dir2 update-index --index-info
	let bad = (try { _scanned $dir2; "passed" } catch { |e| $e.rendered | ansi strip })
	rm -rf $dir2
	assert str contains $bad "not valid UTF-8"

	# Verify rendered VS Code multi-cmd joiners deliver literal scripts to child shells.
	const core_dir = (path self | path dirname)
	let v3_task = (do { cd $core_dir; run-cue export . -e '_v3_vs.files.build.tasks[0]' } | from json)
	let shim_dir = (mktemp -d)
	let rec_script = ($shim_dir | path join "rec.nu")
	'def --wrapped main [...xs] { (($xs | to json -r) + (char nl)) | save --append $env.V3_SHIM_LOG }' | save $rec_script
	if $nu.os-info.name != "windows" {
		let log_file = ($shim_dir | path join "calls.log")
		$"#!/bin/sh\nexec '($nu.current-exe)' --no-config-file '($rec_script)' nu \"$@\"\n" | save ($shim_dir | path join "nu")
		^chmod +x ($shim_dir | path join "nu")
		let posix_r = (with-env {PATH: ([$shim_dir] ++ $env.PATH), V3_SHIM_LOG: $log_file} { ^sh ...$v3_task.args | complete })
		assert equal $posix_r.exit_code 0 $posix_r.stderr
		assert equal (open --raw $log_file | str trim | from json) ["nu" "-c" "print $env.FOO"]
		assert equal ($posix_r.stdout | str trim) $"don’t ‛x (^uname | str trim)"
	}
	if (which pwsh | is-not-empty) {
		let ps_log = ($shim_dir | path join "ps_calls.log")
		let pwsh_r = if $nu.os-info.name == "windows" {
			$"@\"($nu.current-exe)\" --no-config-file \"($rec_script)\" nu %*\r\n" | save -f ($shim_dir | path join "nu.cmd")
			$"@\"($nu.current-exe)\" --no-config-file \"($rec_script)\" sh %*\r\n" | save -f ($shim_dir | path join "sh.cmd")
			let cur_p = if (($env.Path | describe) == "string") { $env.Path | split row (char esep) } else { $env.Path }
			with-env {Path: ([$shim_dir ...$cur_p] | str join (char esep)), V3_SHIM_LOG: $ps_log} { ^pwsh -NoProfile ...$v3_task.windows.args | complete }
		} else {
			$"#!/bin/sh\nexec '($nu.current-exe)' --no-config-file '($rec_script)' nu \"$@\"\n" | save -f ($shim_dir | path join "nu")
			$"#!/bin/sh\nexec '($nu.current-exe)' --no-config-file '($rec_script)' sh \"$@\"\n" | save -f ($shim_dir | path join "sh")
			^chmod +x ($shim_dir | path join "nu") ($shim_dir | path join "sh")
			with-env {PATH: ([$shim_dir] ++ $env.PATH), V3_SHIM_LOG: $ps_log} { ^pwsh -NoProfile ...$v3_task.windows.args | complete }
		}
		assert equal $pwsh_r.exit_code 0 $pwsh_r.stderr
		assert equal (open --raw $ps_log | lines | each { from json }) [["nu" "-c" "print $env.FOO"] ["sh" "-c" "echo don’t ‛x `uname`"]]
	}
	rm -rf $shim_dir
}

def test_symlinked_cwd_resolves_workspace_and_rooted_project [] {
	print "test symlinked working directories resolve workspace and rooted roots..."
	let outer = (mktemp -d)
	let real_ws = ($outer | path join "real_ws")
	mkdir ($real_ws | path join "cue.mod") ($real_ws | path join "apps/ws/sub")
	_rooted $real_ws "apps/ws"
	let link_sub = ($outer | path join "link_sub")
	^ln -s ($real_ws | path join "apps/ws/sub") $link_sub
	let real_ws_exp = ($real_ws | path expand)
	let expected_root = ($real_ws | path join "apps/ws" | path expand)
	let ws = (find-workspace-root $link_sub)
	let scanned = (scan-projects $real_ws_exp)
	let found = (root-for $scanned $real_ws_exp $link_sub)
	let ws_exp = ($ws | path expand)
	let found_exp = ($found.root | path expand)

	# A symlink inside workspace A pointing into workspace B must resolve workspace A
	# and validate both rooted and non-rooted linked projects without path-parent errors,
	# while an in-workspace alias resolves to the target project's real output depth.
	let ws_a = ($outer | path join "ws_a")
	let ws_b = ($outer | path join "ws_b")
	mkdir ($ws_a | path join "cue.mod") ($ws_a | path join "apps/team/service") ($ws_b | path join "cue.mod") ($ws_b | path join "sub")
	'module: "example.org/a"\n' | save ($ws_a | path join "cue.mod/module.cue")
	'module: "example.org/b"\n' | save ($ws_b | path join "cue.mod/module.cue")
	_rooted $ws_b "sub"
	_project $ws_a "apps/team/service"
	^ln -s ($ws_b | path join "sub") ($ws_a | path join "link")
	^ln -s ($ws_a | path join "apps/team/service") ($ws_a | path join "shortcut")
	let mod_from_link = (do { cd ($ws_a | path join "link"); workspace-module (pwd) })
	let anc_link = (scan-ancestors $ws_a ($ws_a | path join "link"))
	check-dirs $anc_link $ws_a
	let root_link = (root-for $anc_link $ws_a ($ws_a | path join "link"))
	let anc_alias = (scan-ancestors $ws_a ($ws_a | path join "shortcut"))
	check-dirs $anc_alias $ws_a
	let bs_mirror_dir = ($ws_a | path join 'nested\app')
	mkdir ($bs_mirror_dir | path join "cue.mod")
	'module: "example.org/bs-mirror"\n' | save ($bs_mirror_dir | path join "cue.mod/module.cue")
	let mod_from_bs = (workspace-module $bs_mirror_dir)
	rm -rf $outer
	assert equal $ws_exp $real_ws_exp
	assert $found.rooted
	assert equal $found_exp $expected_root
	assert equal $mod_from_link "example.org/a"
	assert equal ($anc_link | first | get dir_rel) "link"
	assert $root_link.rooted
	assert equal ($anc_alias | first | get dir_rel) "apps/team/service"
	assert equal $mod_from_bs "example.org/bs-mirror"
}
