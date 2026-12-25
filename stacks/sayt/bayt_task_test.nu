use std/assert

const source = (path self | path dirname)
const sayt = ($source | path join ../../../sayt | path expand)
# Fixtures import bayt, which the directory above sayt's own module resolves.
const workspace = ($sayt | path dirname)
const fingerprint = (path self | path dirname | path join "../../runtime/fingerprint.nu" | path expand)

def main [] {
	# These read a rule's output to tell which rule ran; below verbose it goes to a log.
	$env.SAYT_VERBOSITY = "verbose"
	let fixture = mktemp -d --tmpdir-path $workspace
	mkdir ($fixture | path join ".bayt")
	{version: "3", tasks: {"bayt:generate": {dir: "..", cmds: ["nu generate.nu"]}, "bayt:action": {dir: "..", cmds: ["echo OLD_GRAPH"]}}} | to yaml | save ($fixture | path join ".bayt/Taskfile.yml")
	{version: "3", tasks: {"bayt:generate": {dir: "..", cmds: ["nu generate.nu"]}, "bayt:action": {dir: "..", cmds: ["echo NEW_GRAPH"]}}} | to yaml | save ($fixture | path join "next.yaml")
	'cp next.yaml .bayt/Taskfile.yml' | save ($fixture | path join "generate.nu")
	let result = (do {
		cd $fixture
		^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task action --generate"
	} | complete)
	assert equal $result.exit_code 0 $result.stderr
	assert ($result.stdout | str contains "NEW_GRAPH") $result.stdout
	assert not ($result.stdout | str contains "OLD_GRAPH") $result.stdout
	{say: {build: {do: "print BUILD_LEAF"}, test: {args: "default-value", do: "print LEAF"}}} | to yaml | save ($fixture | path join ".bayt/checks.yaml")
	{version: "3", tasks: {"bayt:build": {dir: "..", cmds: [$'nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf build"']}, "bayt:test": {dir: "..", deps: ["bayt:build"], cmds: [$'nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf test"']}}} | to yaml | save -f ($fixture | path join ".bayt/Taskfile.yml")
	let defaults = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test" } | complete)
	assert equal $defaults.exit_code 0 $defaults.stderr
	assert ($defaults.stdout | str contains "default-value") $defaults.stdout
	let explicit = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test override-value" } | complete)
	let platform = (do {
		cd $fixture
		{say: {build: {do: "print BUILD_LEAF"}, test: {rulemap: {other: {platform: "other", stop: true, cmds: [{do: "print OTHER_PLATFORM"}]}}}}} | to yaml | save -f .bayt/checks.yaml
		with-env {SAYT_PLATFORM: "other"} { ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test" }
	} | complete)
	assert equal $platform.exit_code 0 $platform.stderr
	assert ($platform.stdout | str contains "OTHER_PLATFORM") $platform.stdout
	rm -rf $fixture
	assert equal $explicit.exit_code 0 $explicit.stderr
	assert ($explicit.stdout | str contains "override-value") $explicit.stdout
	assert equal ($explicit.stdout | split row "override-value" | length) 2 $explicit.stdout
	assert not ($explicit.stdout | str contains "default-value") $explicit.stdout
	test_cached_invocations
	test_generate_invocation
	test_bare_generate_shares_the_dep_stamp
	test_missing_checks
	test_repairs_checks
	test_generation_uses_refreshed_rules
}

def test_cached_invocations [] {
	let fixture = mktemp -d --tmpdir-path $workspace
	mkdir ($fixture | path join ".bayt")
	{say: {test: {do: "print LEAF", rulemap: {other: {platform: "other", stop: true, cmds: [{do: "print OTHER"}]}}}}} | to yaml | save ($fixture | path join ".bayt/checks.yaml")
	{name: "test", dir: "", srcs: {globs: [".bayt/checks.yaml"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []} | to json | save ($fixture | path join ".bayt/bayt.test.json")
	let status = $"nu '($fingerprint)' --manifest .bayt/bayt.test.json --stamp-file .task/test.hash"
	{version: "3", tasks: {"bayt:test": {dir: "..", status: [$status], cmds: [$'nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf test"', {defer: $"($status) --update-stamp"}]}}} | to yaml | save ($fixture | path join ".bayt/Taskfile.yml")
	let first = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test first" } | complete)
	let changed = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test second" } | complete)
	let warm = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test second" } | complete)
	let platform = (do { cd $fixture; with-env {SAYT_PLATFORM: "other"} { ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test second" } } | complete)
	rm -rf $fixture
	for result in [$first $changed $warm $platform] { assert equal $result.exit_code 0 $result.stderr }
	assert ($first.stdout | str contains "first") $first.stdout
	assert ($changed.stdout | str contains "second") $changed.stdout
	assert ($warm.stderr | str contains "up to date") $warm.stderr
	assert ($platform.stdout | str contains "OTHER") $platform.stdout
}

# sayt always names a platform, so a bare `sayt generate` keyed apart from the
# generate `sayt build` runs first and each reran the other; generate's leaf
# hides the platform either way, so the two are one run.
def test_generate_invocation [] {
	let fixture = mktemp -d --tmpdir-path $workspace
	mkdir ($fixture | path join ".bayt")
	'print $"INVOCATION=($env.BAYT_INVOCATION)"' | save ($fixture | path join "show.nu")
	{version: "3", tasks: {"bayt:generate": {dir: "..", cmds: ["nu show.nu"]}, "bayt:test": {dir: "..", cmds: ["nu show.nu"]}}} | to yaml | save ($fixture | path join ".bayt/Taskfile.yml")
	let cases = [
		[target env args dep];
		[generate {SAYT_PLATFORM: "host"} [] true]
		[generate {SAYT_PLATFORM: "other"} [] true]
		[generate {SAYT_PLATFORM: "host"} [x] false]
		[generate {SAYT_PLATFORM: "host", SAY_GENERATE_ARGS_FORCE: "true"} [] false]
		[test {SAYT_PLATFORM: "host"} [] false]
	]
	let results = ($cases | each {|c|
		let r = (do { cd $fixture; with-env $c.env { ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task ($c.target) ($c.args | str join ' ')" } } | complete)
		$c | insert result $r
	})
	rm -rf $fixture
	for c in $results {
		assert equal $c.result.exit_code 0 $c.result.stderr
		let sent = ($c.result.stdout | lines | where { str starts-with "INVOCATION=" } | first | str replace "INVOCATION=" "" | from json)
		assert equal ($sent == {}) $c.dep $"($c.target) ($c.env | to json --raw) ($c.args): ($sent | to json --raw)"
	}
}

# End to end, both ways: a bare generate and the dependency's generate find
# each other's stamp up to date.
def test_bare_generate_shares_the_dep_stamp [] {
	let fixture = mktemp -d --tmpdir-path $workspace
	mkdir ($fixture | path join ".bayt")
	{say: {generate: {rulemap: {"auto-cue": null, "auto-gomplate": null, "auto-bayt": null, builtin: {stop: true, cmds: [{do: "print GENERATED"}]}}}}} | to yaml | save ($fixture | path join ".bayt/checks.yaml")
	{name: "generate", dir: "", srcs: {globs: [".bayt/checks.yaml"], exclude: []}, outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []} | to json | save ($fixture | path join ".bayt/bayt.generate.json")
	let status = $"nu '($fingerprint)' --manifest .bayt/bayt.generate.json --stamp-file .task/generate.hash"
	{version: "3", tasks: {"bayt:generate": {dir: "..", status: [$status], cmds: [$'nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf generate"', {defer: $"($status) --update-stamp"}]}}} | to yaml | save ($fixture | path join ".bayt/Taskfile.yml")
	let bare = {|| do { cd $fixture; with-env {SAYT_PLATFORM: "host"} { ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task generate" } } | complete }
	let dep = {|| do { cd $fixture; with-env {BAYT_INVOCATION: "{}"} { ^mise exec -- task -t .bayt/Taskfile.yml bayt:generate } } | complete }
	let first = (do $bare)
	let as_dep = (do $dep)
	let again = (do $bare)
	rm -rf $fixture
	for result in [$first $as_dep $again] { assert equal $result.exit_code 0 $result.stderr }
	assert ($first.stdout | str contains "GENERATED") $first.stdout
	assert ($as_dep.stderr | str contains "up to date") $as_dep.stderr
	assert ($again.stderr | str contains "up to date") $again.stderr
}

def test_missing_checks [] {
	let fixture = mktemp -d --tmpdir-path $workspace
	let result = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/task-leaf.nu; task-leaf test" } | complete)
	rm -rf $fixture
	assert not equal $result.exit_code 0
	assert ($result.stderr | str contains "missing .bayt/checks.yaml") $result.stderr
}

def test_repairs_checks [] {
	let fixture = mktemp -d --tmpdir-path $workspace
	let leaf = $'nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf test"'
	{
		name: ($fixture | path basename), dir: ".", activate: ""
		files: {"checks.yaml": {say: {test: {do: "print REPAIRED"}}}}
		targets: {test: {taskfile: {incremental: false}, cmd: {builtin: {shell: "exec", do: $leaf}}}}
	} | to json | save ($fixture | path join "bayt.json")
	'@extern(embed)
package fixture
import bayt "github.com/bonisoft3/bayt/core:bayt"
data: _ @embed(file="bayt.json")
project: bayt.#project & data
depManifestsIn: {[string]: _}
_render: bayt.#render & {project: project, depManifests: depManifestsIn}
' | save ($fixture | path join "bayt.cue")
	let first = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test" } | complete)
	assert equal $first.exit_code 0 $first.stderr
	rm ($fixture | path join ".bayt/checks.yaml")
	let repaired = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test" } | complete)
	rm -rf $fixture
	assert equal $repaired.exit_code 0 $repaired.stderr
	assert ($repaired.stdout | str contains "REPAIRED") $repaired.stdout
}

def test_generation_uses_refreshed_rules [] {
	let fixture = mktemp -d --tmpdir-path $workspace
	mkdir ($fixture | path join ".bayt")
	let rules = {"auto-cue": null, "auto-gomplate": null, "auto-bayt": null, builtin: {stop: false, cmds: [{do: "cp next.yaml .bayt/checks.yaml"}]}}
	{say: {generate: {rulemap: $rules}}} | to yaml | save ($fixture | path join ".bayt/checks.yaml")
	{say: {generate: {rulemap: ($rules | insert added {priority: 3, cmds: [{do: "print FRESH_GENERATOR"}]})}}} | to yaml | save ($fixture | path join "next.yaml")
	let result = (do { cd $fixture; ^nu -I $sayt -c $"use ($source)/task-leaf.nu; task-leaf generate" } | complete)
	rm -rf $fixture
	assert equal $result.exit_code 0 $result.stderr
	assert ($result.stdout | str contains "FRESH_GENERATOR") $result.stdout
}
