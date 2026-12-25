use tools.nu [run-mise run-mise-live verbosity]
use auto-bayt.nu

# go-task's own children print past sayt's helpers, so quiet logs the whole run.
def --wrapped run-task [...args] {
	if (verbosity) != "quiet" {
		run-mise exec -- task ...$args
	} else {
		let code = (run-mise-live exec -- task ...$args)
		if $code != 0 { exit $code }
	}
}

export def --wrapped main [target: string, --generate, ...args] {
	let files = if (".pronto/bayt/project.json" | path exists) {
		open .pronto/bayt/project.json | get -o files | default {} | columns | each { |f| $".bayt/($f)" }
	} else if ("bayt.json" | path exists) {
		open bayt.json | get -o files | default {} | columns | each { |f| $".bayt/($f)" }
	} else { [] }
	let tasks = [".bayt/Taskfile.yml" ".bayt/Taskfile.bayt.yml" $".bayt/Taskfile.($target).yaml"] | append (if $generate { [".bayt/Taskfile.generate.yaml"] } else { [] })
	if ($files | append $tasks | any { |f| not ($f | path exists) }) { auto-bayt }
	if $generate and $target != "generate" {
		with-env {SAYT_TASK_ARGS: "[]", BAYT_INVOCATION: "{}"} {
			run-task -t .bayt/Taskfile.yml bayt:generate
		}
	}
	let arguments = ($args | each { into string })
	# A generate with no args and no config flags is the run its dependents
	# make, task-leaf hiding its platform in both: it keeps their stamp and
	# cache key ({}), or each would rerun the other.
	let as_dep = $target == "generate" and ($arguments | is-empty) and not ($env | columns | any { str starts-with "SAY_GENERATE_ARGS_" })
	let invocation = if $as_dep { {} } else { {manifest: ($".bayt/bayt.($target).json" | path expand), value: {args: $arguments, platform: ($env.SAYT_PLATFORM? | default "")}} }
	if $target == "test" and ((".pronto/bayt/project.json" | path exists) or ("bayt.json" | path exists)) and (".bayt/checks.yaml" | path exists) {
		let rules = ({builtin: {}} | merge (open .bayt/checks.yaml | get say.test | get -o rulemap | default {}))
		let reports = ($rules | values | each {|r| $r.unit?.outputs? | default [] } | flatten)
		if ($reports | any {|file| not ($file | path exists) }) { rm -f .task/bayt/test.hash }
		$env.BAYT_UNIT_GROUPS = ($rules | transpose name rule | where {|r| $r.rule != null } | each {|r|
			$r.rule.unit? | default {} | upsert name $r.name
		} | to json -r)
	}
	with-env {SAYT_TASK_VERB: ($target | str replace -r "-action$" ""), SAYT_TASK_ARGS: ($arguments | to json --raw), BAYT_INVOCATION: ($invocation | to json --raw)} {
		run-task -t .bayt/Taskfile.yml $"bayt:($target)"
	}
}
