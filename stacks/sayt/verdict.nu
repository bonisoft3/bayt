use ../../runtime/cache.nu [test-passed record-test forget-test restore-results]
use ../../runtime/fingerprint.nu write-stamp

export def rule-keys [roots: record, rules: list, verb: string, platform: string, args: list, config: record] {
	let keys = ($rules | where {|r| $r.name in $roots } | each {|r|
		let key = ([($roots | get $r.name) $verb $platform $args $config.args? ($r | reject -o size)] | to json -r | hash sha256)
		{$r.name: $key}
	} | into record)
	if ($env.BAYT_CACHE_DIR? | is-not-empty) {
		restore-results ($rules | where {|r| $r.name in $keys and $r.unit?.target? == null and ($r.unit?.outputs? | is-empty) } | each {|r| $keys | get $r.name })
	}
	$keys
}

def observed [rule: record, started: datetime, outcome: string] {
	let ms = (((date now) - $started) // 1ms)
	print -e ("BAYT_UNIT " + ({name: $rule.name, ms: $ms, outcome: $outcome} | to json -r))
}

export def cached [keys: record, verb: string, rule: record, run: closure, --trace, --probe] {
	let started = (date now)
	# A delegated suite has one verdict, owned by its target.
	if $rule.unit?.target? != null {
		if $probe { return false }
		return (do $run $rule)
	}
	let key = ($keys | get -o ([$rule.name] | into cell-path))
	let dir = if $verb == "integrate" { "integrate-units" } else { "units" }
	let stamp = ($env.PWD | path join .task bayt $dir ($rule.name | hash sha256))
	# A shared verdict carries no report bytes. Only the matching local
	# stamp associates the current reports with this execution.
	let reports = ($rule.unit?.outputs? | default [])
	let shared = ($reports | is-empty) and ($env.BAYT_CACHE_DIR? | is-not-empty)
	let enabled = $env.BAYT_CACHE_ENABLED? != "false"
	if not $enabled and not $probe {
		rm -f $stamp
		if $shared and $key != null { forget-test $key }
	}
	let local = ($stamp | path exists) and ((open --raw $stamp) == $key)
	let present = {|| $reports | all {|file| $file | path exists } }
	let hit = $enabled and $key != null and ($local or ($shared and (test-passed $key))) and (do $present)
	if $probe { return $hit }
	if $hit {
		if not $local { write-stamp $stamp $key }
		if $trace { observed $rule $started hit }
		print -e $"BAYT_CACHE HIT ($verb)/($rule.name)"
		return 0
	}
	if ($reports | is-not-empty) { rm -f $stamp }
	let code = (do $run $rule)
	if $code == 0 {
		if not (do $present) { error make {msg: $"($rule.name) did not produce ($reports | str join ', ')"} }
		if $enabled and $key != null {
			write-stamp $stamp $key
			if $shared { record-test $key }
		}
	}
	if $trace { observed $rule $started (if $code == 0 { "pass" } else { "fail" }) }
	$code
}
