use std/assert

const source = (path self | path dirname)
const sayt = ($source | path join ../../../sayt | path expand)
const runtime = (path self | path dirname | path join ../../runtime | path expand)

def test-stack-dependencies [] {
	let config = (open ($source | path join ../../.say.yaml) | get say.test.runner)
	let root = (mktemp -d)
	do {
		cd $root
		mkdir bayt/stacks/sayt sayt unrelated
		touch bayt/Dockerfile bayt/Dockerfile.runtime
		"adapter" | save bayt/stacks/sayt/leaf.nu
		"original" | save sayt/rulemap.nu
		cd bayt
		let key = {||
			'[{"name":"builtin","seeded":false}]' | ^nu -n --stdin ($runtime | path join cache.nu) unit-keys $config.root ...$config.srcs | from json | get builtin
		}
		let before = (do $key)
		"other" | save ../unrelated/another.nu
		assert equal $before (do $key)
		"edit" | save -f ../sayt/rulemap.nu
		assert not equal $before (do $key)
	}
	rm -r $root
}

def main [] {
	test-stack-dependencies
	let fixture = (mktemp -d --tmpdir-path ($source | path dirname))
	let app = ($fixture | path join "app")
	mkdir ($app | path join ".bayt") ($app | path join ".pronto/bayt")
	do {
		cd $app
		hide-env -i BAYT_CACHE_BATCH BAYT_CACHE_URL BAYT_CACHE_REGISTRY BAYT_CACHE_REMOTE BAYT_UNIT_KEYS BAYT_UNIT_GROUPS
		$env.BAYT_CACHE_DIR = ($fixture | path join "cache")
		$env.SAYT_VERBOSITY = "verbose"
		$env.BATTERY_SEED = "alpha"
		$env.BAYT_CACHE_ENABLED = "true"
		"{}" | save .pronto/bayt/project.json
		for name in [one two shared entry] { "a" | save $"($name).txt" }
		let rules = {
			builtin: {stop: false, cmds: []}
			suite: {unit: {target: "test-suite", files: ["entry.txt"]}, cmds: [{do: "print DELEGATED"}]}
			one: {unit: {files: ["one.txt"], outputs: ["report"], env: [MECHA_GENERATED_FUEL]}, cmds: [{do: "touch report; print FIRST"}]}
			two: {unit: {files: ["two.txt"], seeded: false, env: [CORTEX_FAST_GENERATED_FUEL]}, cmds: [{do: "if ('fail' | path exists) { exit 7 }; print SECOND"}]}
		}
		{say: {test: {jobs: 2, rulemap: $rules}}} | to yaml | save .bayt/checks.yaml
		{
			name: test, project: app, dir: ".", srcs: {globs: ["*.txt" ".bayt/checks.yaml"], exclude: [], env: [MECHA_GENERATED_FUEL CORTEX_FAST_GENERATED_FUEL SHARED_INPUT]}
			outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []
		} | to json | save .bayt/bayt.test.json
		let fp = $"nu '($runtime)/fingerprint.nu' --manifest .bayt/bayt.test.json --stamp-file .task/bayt/test.hash"
		let cmd = $'nu "($runtime)/cache.nu" run --manifest .bayt/bayt.test.json -- nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf test"'
		{version: "3", tasks: {"bayt:test": {dir: "..", status: [$fp], cmds: [
			$cmd, {defer: $"{{if not .EXIT_CODE}}($fp) --update-stamp{{end}}"}
		]}}} | to yaml | save .bayt/Taskfile.yml
		let cold = (run-test)
		assert ($cold.stdout | str contains FIRST) $cold.stdout
		assert ($cold.stdout | str contains SECOND) $cold.stdout
		let warm = (run-test)
		assert ($warm.stderr | str contains "up to date") $warm.stderr

		"b" | save -f entry.txt
		let edit = (run-test)
		assert ($edit.stdout | str contains DELEGATED) $edit.stdout
		for name in [one two] { assert ($edit.stderr | str contains $"HIT test/($name)") $edit.stderr }

		rm report
		let repaired = (run-test)
		assert ($repaired.stdout | str contains FIRST) $repaired.stderr
		assert ($repaired.stderr | str contains "HIT test/two") $repaired.stderr
		assert ("report" | path exists)
		assert ($repaired.stdout | str contains DELEGATED) $repaired.stdout
		assert not (".task/bayt/units" | path join ("suite" | hash sha256) | path exists)

		# A report from another run cannot be paired with a shared verdict.
		rm .task/bayt/test.hash (".task/bayt/units" | path join ("one" | hash sha256))
		let orphan = (run-test)
		assert ($orphan.stdout | str contains FIRST) $orphan.stderr

		# Only the success records travel between CI workspaces.
		mv .task/bayt/units ../units
		rm -rf .task $env.BAYT_CACHE_DIR
		mkdir .task/bayt
		mv ../units .task/bayt/units
		let restored = (run-test)
		for name in [one two] { assert ($restored.stderr | str contains $"HIT test/($name)") $restored.stderr }
		$env.BATTERY_SEED = "beta"
		let seeded = (run-test)
		assert ($seeded.stdout | str contains FIRST) $seeded.stdout
		assert ($seeded.stderr | str contains "HIT test/two") $seeded.stderr
		$env.MECHA_GENERATED_FUEL = "77"
		let mecha = (run-test)
		assert ($mecha.stdout | str contains FIRST) $mecha.stdout
		assert ($mecha.stderr | str contains "HIT test/two") $mecha.stderr
		$env.CORTEX_FAST_GENERATED_FUEL = "99"
		let cortex = (run-test)
		assert ($cortex.stdout | str contains SECOND) $cortex.stdout
		assert ($cortex.stderr | str contains "HIT test/one") $cortex.stderr
		$env.SHARED_INPUT = "edited"
		let both = (run-test)
		assert ($both.stdout | str contains FIRST) $both.stdout
		assert ($both.stdout | str contains SECOND) $both.stdout
		"b" | save -f two.txt
		touch fail
		for _ in 1..2 {
			let red = (run-test --fail)
			assert ($red.stderr | str contains "HIT test/one") $red.stderr
		}
		rm fail
		let retried = (run-test)
		assert ($retried.stdout | str contains SECOND) $retried.stdout
		assert ($retried.stderr | str contains "HIT test/one") $retried.stderr
		"b" | save -f shared.txt
		let shared = (run-test)
		assert ($shared.stdout | str contains FIRST) $shared.stdout
		assert ($shared.stdout | str contains SECOND) $shared.stdout
		touch fail
		with-env {BAYT_CACHE_ENABLED: "false"} { run-test --fail | ignore }
		run-test --fail | ignore
		rm fail
		run-test | ignore
		let forced = (with-env {BAYT_CACHE_ENABLED: "false"} { run-test })
		assert ($forced.stdout | str contains FIRST) $forced.stdout
		assert ($forced.stdout | str contains SECOND) $forced.stdout
		test-bayt-json
		test-direct
	}
	rm -rf $fixture
}

def test-bayt-json [] {
	let fixture = (mktemp -d --tmpdir-path ($source | path dirname))
	let app = ($fixture | path join "cli")
	mkdir ($app | path join ".bayt")
	do {
		cd $app
		hide-env -i BAYT_CACHE_BATCH BAYT_CACHE_URL BAYT_CACHE_REGISTRY BAYT_CACHE_REMOTE BAYT_UNIT_KEYS BAYT_UNIT_GROUPS
		$env.BAYT_CACHE_DIR = ($fixture | path join "cache")
		$env.SAYT_VERBOSITY = "verbose"
		$env.BAYT_CACHE_ENABLED = "true"
		"{}" | save bayt.json
		"a" | save main.txt
		{say: {test: {do: "print CLI_OK"}}} | to yaml | save .bayt/checks.yaml
		{
			name: test, project: cli, dir: ".", srcs: {globs: ["*.txt" ".bayt/checks.yaml"], exclude: []}
			outs: {globs: [], exclude: []}, state: {globs: []}, chainedDeps: [], cmds: []
		} | to json | save .bayt/bayt.test.json
		let fp = $"nu '($runtime)/fingerprint.nu' --manifest .bayt/bayt.test.json --stamp-file .task/bayt/test.hash"
		let cmd = $'nu "($runtime)/cache.nu" run --manifest .bayt/bayt.test.json -- nu -I "($sayt)" -c "use ($source)/task-leaf.nu; task-leaf test"'
		{version: "3", tasks: {"bayt:test": {dir: "..", status: [$fp], cmds: [
			$cmd, {defer: $"{{if not .EXIT_CODE}}($fp) --update-stamp{{end}}"}
		]}}} | to yaml | save .bayt/Taskfile.yml
		let cold = (run-test)
		assert ($cold.stdout | str contains CLI_OK) $cold.stdout
		mv .task/bayt/units ../units
		rm -rf .task $env.BAYT_CACHE_DIR
		mkdir .task/bayt
		mv ../units .task/bayt/units
		let hit = (run-test)
		assert ($hit.stderr | str contains "HIT test/builtin") $hit.stderr
	}
	rm -rf $fixture
}

def run-test [--fail] {
	let result = (do { ^nu --no-config-file -I $sayt -c $"use ($source)/bayt-task.nu; bayt-task test" } | complete)
	assert equal ($result.exit_code != 0) $fail $result.stderr
	$result
}


def test-direct [] {
	mkdir fixture/nested fixture-extra docs
	"a" | save fixture/nested/app.txt
	"a" | save fixture-extra/shared.txt
	"a" | save docs/index.md
	let config = {
		runner: {module: ($source | path join "rules.nu"), root: ".", srcs: ["*.txt" "fixture/**" "fixture-extra/**" "docs/**"], exclude: ["docs/**/*.md"], entrypoints: '^[a-z]+\.txt$'}
		rules: [
			{name: first, unit: {seeded: false, env: [FIXTURE_MODE], files: [fixture]}, cmds: [{do: "print one.txt"}]}
			{name: second, unit: {seeded: true}, cmds: [{do: "print two.txt"}]}
			{name: checkout, cmds: [{do: "print ALWAYS"}]}
		]
	}
	{say: {test: $config, integrate: $config}} | to json | save config.json
	let run = {|verb|
		let code = ($"use ($sayt)/rulemap.nu run-rules; " + 'cd app; run-rules (open config.json) ' + $verb)
		let result = (do { cd ..; ^nu --no-config-file -I $sayt -c $code } | complete)
		assert equal $result.exit_code 0 $result.stderr
		$result
	}
	let budget = {|verb, fuel, changed|
		{seed: alpha, fuel: $fuel, changed: $changed} | to json | save -f budget.json
		with-env {BAYT_UNIT_TRACE: $env.PWD, BAYT_UNIT_BUDGET: ($env.PWD | path join budget.json)} { do $run $verb }
	}
	let limited = (do $budget test 0 [fixture/nested/app.txt])
	assert ($limited.stdout | str contains one.txt) $limited.stdout
	assert ($limited.stdout | str contains ALWAYS)
	assert not ($limited.stdout | str contains two.txt)
	assert ($limited.stderr | str contains deferred) $limited.stderr
	# A deferred rule must miss when the full gate follows.
	let cold = (with-env {BAYT_UNIT_TRACE: $env.PWD} { do $run test })
	let plan = ($cold.stderr | lines | where $it =~ '^BAYT_PLAN ' | first | str replace "BAYT_PLAN " "" | from json)
	assert equal $plan.units.0.files [one.txt]
	assert equal $plan.units.0.size medium
	let events = {|result| $result.stderr | lines | where $it =~ '^BAYT_UNIT ' | each {|line| $line | str replace "BAYT_UNIT " "" | from json } }
	assert equal (do $events $cold | get outcome) [hit pass pass]
	let exact = (do $budget test 0 [])
	assert equal (do $events $exact | get outcome) [hit hit pass]
	assert (do $events $cold | all {|e| $e.ms >= 0 })
	open config.json | upsert say.test.rules.0.size enormous | to json | save -f config.json
	let warm = (with-env {BAYT_UNIT_TRACE: $env.PWD} { do $run test })
	assert equal (do $events $warm | get outcome) [hit hit pass]
	assert ($warm.stderr | str contains enormous)
	assert ($cold.stdout | str contains two.txt) $cold.stdout
	$env.HOST_GENERATED_FUEL = "45"
	let options = (do $run test)
	assert ($options.stderr | str contains "HIT test/first") $options.stderr
	assert ($options.stdout | str contains two.txt) $options.stdout
	$env.FIXTURE_MODE = "new"
	let mode = (do $run test)
	assert ($mode.stdout | str contains one.txt) $mode.stdout
	assert ($mode.stderr | str contains "HIT test/second") $mode.stderr
	"c" | save -f one.txt
	let changed = (do $run test)
	assert ($changed.stdout | str contains one.txt) $changed.stdout
	assert ($changed.stderr | str contains "HIT test/second") $changed.stderr
	assert ($changed.stdout | str contains ALWAYS) $changed.stdout
	"b" | save -f docs/index.md
	let docs = (do $run test)
	assert ($docs.stderr | str contains "HIT test/first") $docs.stderr
	assert ($docs.stderr | str contains "HIT test/second") $docs.stderr
	"b" | save -f fixture/nested/app.txt
	let fixture = (do $run test)
	assert ($fixture.stdout | str contains one.txt) $fixture.stdout
	assert ($fixture.stderr | str contains "HIT test/second") $fixture.stderr
	"b" | save -f fixture-extra/shared.txt
	let shared = (do $run test)
	assert ($shared.stdout | str contains one.txt) $shared.stdout
	assert ($shared.stdout | str contains two.txt) $shared.stdout
	# Five units go to the mandatory checkout. The remaining five
	# must admit exactly one of two medium integration rules.
	let partial = (do $budget integrate 10 [fixture-neighbour/change])
	let outcomes = (do $events $partial | get outcome)
	assert equal ($outcomes | sort) [deferred pass pass]
	let rest = (do $budget integrate 10 [])
	assert equal (do $events $rest | get outcome | sort) [hit pass pass]
	"reset" | save -f fixture-extra/shared.txt
	let cold_int = (do $run integrate)
	assert ($cold_int.stdout | str contains one.txt) $cold_int.stdout
	assert ($cold_int.stdout | str contains two.txt) $cold_int.stdout
	assert ($cold_int.stdout | str contains ALWAYS) $cold_int.stdout
	assert (".task/bayt/integrate-units" | path exists)
	let warm_int = (do $run integrate)
	assert (not ($warm_int.stdout | str contains one.txt)) $warm_int.stdout
	assert (not ($warm_int.stdout | str contains two.txt)) $warm_int.stdout
	assert ($warm_int.stdout | str contains ALWAYS) $warm_int.stdout
	assert ($warm_int.stderr | str contains "HIT integrate/first") $warm_int.stderr
	assert ($warm_int.stderr | str contains "HIT integrate/second") $warm_int.stderr
	let forced_int = (with-env {BAYT_CACHE_ENABLED: "false"} { do $run integrate })
	assert ($forced_int.stdout | str contains one.txt) $forced_int.stdout
	assert ($forced_int.stdout | str contains two.txt) $forced_int.stdout

	# Per-rule unit.srcs isolates rules from unrelated edits, and BAYT_CACHE_DIR/tests
	# reuses successes across wiped .task/ and revision bounces.
	"x" | save -f scoped.txt
	"y" | save -f other.txt
	let scoped_config = {
		runner: {module: ($source | path join "rules.nu"), root: ".", srcs: ["*.txt"], entrypoints: '^[a-z]+\.txt$'}
		rules: [
			{name: scoped, unit: {seeded: false, srcs: ["scoped.txt"]}, cmds: [{do: "print SCOPED_RUN"}]}
			{name: unscoped, unit: {seeded: false}, cmds: [{do: "print UNSCOPED_RUN"}]}
		]
	}
	{say: {test: $scoped_config}} | to json | save scoped-config.json
	let run_scoped = {
		let code = ($"use ($sayt)/rulemap.nu run-rules; " + 'cd app; run-rules (open scoped-config.json) test')
		let result = (do { cd ..; ^nu --no-config-file -I $sayt -c $code } | complete)
		assert equal $result.exit_code 0 $result.stderr
		$result
	}
	let s_cold = (do $run_scoped)
	assert ($s_cold.stdout | str contains SCOPED_RUN) $s_cold.stdout
	assert ($s_cold.stdout | str contains UNSCOPED_RUN) $s_cold.stdout
	"y2" | save -f other.txt
	let s_other = (do $run_scoped)
	assert ($s_other.stderr | str contains "HIT test/scoped") $s_other.stderr
	assert ($s_other.stdout | str contains UNSCOPED_RUN) $s_other.stdout
	# Wipe .task/ and verify BAYT_CACHE_DIR/tests/<key>/passed restores scoped & unscoped.
	rm -rf .task
	assert (($env.BAYT_CACHE_DIR | path join "tests") | path exists)
	let s_restored = (do $run_scoped)
	assert ($s_restored.stderr | str contains "HIT test/scoped") $s_restored.stderr
	assert ($s_restored.stderr | str contains "HIT test/unscoped") $s_restored.stderr
	# Changing scoped.txt misses scoped; reverting hits again via content-addressed store.
	"x2" | save -f scoped.txt
	let s_miss = (do $run_scoped)
	assert ($s_miss.stdout | str contains SCOPED_RUN) $s_miss.stdout
	"x" | save -f scoped.txt
	let s_bounce = (do $run_scoped)
	assert ($s_bounce.stderr | str contains "HIT test/scoped") $s_bounce.stderr
}
