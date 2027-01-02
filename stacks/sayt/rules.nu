use rulemap.nu [execute-rules]
use verdict.nu [rule-keys cached]

const stack = (path self | path dirname)

def entrypoints [cfg: record, r: record] {
	if $cfg.entrypoints? == null { [] } else {
		$r.cmds | get do | str join " " | split row " "
		| where {|arg| $arg =~ $cfg.entrypoints }
		| each {|arg| $arg | path expand | path relative-to ($cfg.root | path expand) | str replace -a '\' '/' }
	}
}

def unit-keys [config: record, rules: list, verb: string, platform: string, args: list] {
	let cfg = $config.runner?
	let leaf = ($cfg == null) and ($env.BAYT_UNIT_KEYS? != null)
	if $cfg == null and not $leaf { return {} }
	let groups = ($rules | where {|r| ($r.cmds? | is-not-empty) and ($leaf or $r.unit? != null) })
	if ($groups | is-empty) { return {} }
	let roots = if $leaf {
		$env.BAYT_UNIT_KEYS | from json
	} else {
		let request = ($groups | each {|r|
			let files = (entrypoints $cfg $r)
			$r.unit | upsert name $r.name | upsert files ($files ++ ($r.unit.files? | default []))
		})
		let exclude = if ($cfg.exclude? | is-empty) { [] } else { ["--exclude" ($cfg.exclude | to json -r)] }
		$request | to json -r | ^$nu.current-exe --no-config-file --stdin ($stack | path join ../../runtime/cache.nu) unit-keys $cfg.root ...$exclude ...$cfg.srcs | from json
	}
	rule-keys $roots $groups $verb $platform $args $config
}

const costs = {small: 1, medium: 5, large: 15, enormous: 60}

# Admit a seeded prefix so increasing fuel never drops a rule. Hits cost
# nothing. A missing verdict at execution still goes through the normal runner.
def deferred [units: list, budget: record, hits: list] {
	let fuel = $budget.fuel
	let changed = $budget.changed
	let seed = $budget.seed
	if ($fuel | describe) != int or $fuel < 0 { error make {msg: "expected nonnegative integer fuel"} }
	let misses = ($units | where {|u| $u.name not-in $hits } | each {|u|
		let paths = ($u.files ++ $u.inputs)
		let direct = ($paths | any {|p| $changed | any {|f| $f == $p or ($f | str starts-with $"($p)/") } })
		{
			name: $u.name, cost: ($costs | get $u.size)
			required: ($u.required or ($paths | is-empty) or $direct)
			rank: ([$seed $u.name] | to json -r | hash sha256)
		}
	})
	if ($misses | length) < 2 { return [] }
	mut remaining = $fuel
	mut skipped = []
	for u in ($misses | sort-by required rank --reverse) {
		$remaining -= $u.cost
		if not $u.required and $remaining < 0 { $skipped = ($skipped | append $u.name) }
	}
	$skipped
}

export def run-cached [config: record, verb: string, args: list] {
	let prepare = {|rules, platform, argv, run|
		let keys = (unit-keys $config $rules $verb $platform $argv)
		let trace = ($config.runner? != null and $env.BAYT_UNIT_TRACE? == $env.PWD)
		let limited = $config.runner? != null and $verb in [test integrate] and ($argv | is-empty) and ($env.BAYT_UNIT_BUDGET? | is-not-empty) and ($env.BAYT_CACHE_ENABLED? != "false")
		let skipped = if $trace or $limited {
			let candidates = ($rules | where {|r| ($r.cmds? | is-not-empty) and $r.unit?.target? == null })
			let units = ($candidates | each {|r|
				let size = ($r.size? | default medium)
				if $size not-in ($costs | columns) { error make {msg: $"($r.name): invalid test size ($size)"} }
				{
					name: $r.name, size: $size, priority: ($r.priority? | default 0)
					files: (entrypoints $config.runner $r)
					inputs: ($r.unit?.files? | default [])
					required: ($r.unit? == null or ($r.unit?.outputs? | is-not-empty) or ($r.stop? | default false))
				}
			})
			if $trace { print -e ("BAYT_PLAN " + ({verb: $verb, jobs: ($config.jobs? | default 1), units: $units} | to json -r)) }
			if $limited {
				let budget = (open --raw $env.BAYT_UNIT_BUDGET | from json)
				let hits = ($candidates | where {|r| cached $keys $verb $r $run --probe } | get -o name | default [])
				deferred $units $budget $hits
			} else { [] }
		} else { [] }
		{|rule|
			hide-env -i BAYT_UNIT_KEYS BAYT_UNIT_GROUPS BAYT_UNIT_TRACE BAYT_UNIT_BUDGET
			if $rule.name in $skipped {
				print -e ("BAYT_UNIT " + ({name: $rule.name, ms: 0, outcome: deferred} | to json -r))
				0
			} else {
				cached $keys $verb $rule $run --trace=$trace
			}
		}
	}
	execute-rules ($config | upsert moduleDirs (($config.moduleDirs? | default []) | append $stack)) $verb $args $prepare
}

def main [] {
	let request = ($in | from json)
	run-cached $request.config $request.verb $request.args
}
