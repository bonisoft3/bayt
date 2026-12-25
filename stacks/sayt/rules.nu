use rulemap.nu [execute-rules]
use verdict.nu [rule-keys cached]

const stack = (path self | path dirname)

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
			let files = if $cfg.entrypoints? == null { [] } else {
				$r.cmds | get do | str join " " | split row " "
				| where {|arg| $arg =~ $cfg.entrypoints }
				| each {|arg| $arg | path expand | path relative-to ($cfg.root | path expand) | str replace -a '\' '/' }
			}
			$r.unit | upsert name $r.name | upsert files ($files ++ ($r.unit.files? | default []))
		})
		let exclude = if ($cfg.exclude? | is-empty) { [] } else { ["--exclude" ($cfg.exclude | to json -r)] }
		$request | to json -r | ^$nu.current-exe --no-config-file --stdin ($stack | path join ../../runtime/cache.nu) unit-keys $cfg.root ...$exclude ...$cfg.srcs | from json
	}
	rule-keys $roots $groups $verb $platform $args $config
}

export def run-cached [config: record, verb: string, args: list] {
	let prepare = {|rules, platform, argv, run|
		let keys = (unit-keys $config $rules $verb $platform $argv)
		{|rule| hide-env -i BAYT_UNIT_KEYS BAYT_UNIT_GROUPS; cached $keys $verb $rule $run }
	}
	execute-rules ($config | upsert moduleDirs (($config.moduleDirs? | default []) | append $stack)) $verb $args $prepare
}

def main [] {
	let request = ($in | from json)
	run-cached $request.config $request.verb $request.args
}
