#!/usr/bin/env nu

use core/generate.nu

# --runtime <path>: workspace-rooted path to bayt's source tree.
# Generated compose embeds a relative path to bayt-runtime instead of
# the default `${BAYT_RUNTIME:-docker-image://…}`.
# --depot: emit .bayt/depot.hcl for every project, not just the
# `#project.depot` opt-ins.
def "main generate" [--recursive (-r), --all, --runtime: string = "", --depot] {
	generate --recursive=$recursive --all=$all --runtime $runtime --depot=$depot
}

# Signature mirrors runtime/cache.nu's `main run` because nu spread args
# are positional — `--manifest` etc. wouldn't survive forwarding through
# `...$args`.
def --wrapped "main cache run" [
	--manifest: string
	--cmd: string = ""
	--full
	--similar
	...cmd_args                               # untyped: a typed `...string` rejects a bare keyword arg (`true`/`false`/`null`) at parse time
] {
	use runtime/cache.nu
	let raw = if ($cmd_args | length) > 0 and ($cmd_args | first) == "--" { $cmd_args | skip 1 } else { $cmd_args }
	let inner = ($raw | each {|a| $a | into string })
	cache main run --manifest $manifest --cmd $cmd --full=$full --similar=$similar -- ...$inner
}

def --wrapped "main microcheck" [checker: string, ...args] {
	use runtime/tools.nu [run-microcheck]
	run-microcheck $checker ...$args
}

def "main cache check" [--manifest: string, --stamp-file: string, --outs-only] {
	use runtime/cache.nu
	cache main check --manifest $manifest --stamp-file $stamp_file --outs-only=$outs_only
}

def "main cache prefetch" [...keys: string] {
	use runtime/cache.nu
	cache main prefetch ...$keys
}

def "main cache publish" [--manifest: string, --bulk, --results-only] {
	use runtime/cache.nu
	cache main publish --manifest $manifest --bulk=$bulk --results-only=$results_only
}

def "main cache gc" [--max-bytes: int = 10737418240] {
	use runtime/cache.nu
	cache main gc --max-bytes $max_bytes
}

def "main cache status" [] {
	use runtime/cache.nu
	cache main status
}

def "main cache clear" [] {
	use runtime/cache.nu
	cache main clear
}

# Stamp mode writes; check mode is silent (exit 0=match, 1=miss).
def "main fingerprint" [
	--manifest: string = ""
	--cmd: string = ""
	--stamp-file: string = ""
	--update-stamp
] {
	use runtime/fingerprint.nu
	fingerprint --manifest $manifest --cmd $cmd --stamp-file $stamp_file --update-stamp=$update_stamp
}

# The depot bake group as a leaf set for sayt/plan: one row per leaf carrying
# where the build phase pushes it and the fingerprint of its source closure.
#
# Fail open, per leaf: one that will not hash gets an empty fingerprint, which
# sayt/plan treats as a miss and builds. Erroring the whole plan instead would
# turn one unhashable leaf into a full rebuild of the closure.
def "main depot-plan" [
	--plan: string              # evaluated Bake JSON file
	--out: string = ""           # write here instead of stdout
] {
	use core/depot.nu [depot-targets]
	use runtime/fingerprint.nu [closure-hash-try, resolve-manifest, scope-list]
	use runtime/ignore.nu [enumerate-scopes-isolated]
	let evaluated = (open --raw $plan | from json)
	let targets = (depot-targets $evaluated)
	let planned = ($targets | each { |t|
		let entry = (try {
			let r = (resolve-manifest $t.manifest "" "" true)
			let existing = (scope-list $r false true false | where { |s|
				not ($s | is-empty) and (($r.root | path join $s | path type) == "dir")
			})
			{resolved: $r, existing: $existing}
		} catch { |err|
			let rendered = ($err.rendered? | default $err.msg)
			print -e $"bayt depot-plan: ($t.target) will not fingerprint: ($rendered)"
			null
		})
		$t | insert plan $entry
	})
	# Enumerate scopes once per workspace root rather than once per leaf: the
	# leaves of one group name mostly the same directories, and each scope's
	# listing or walk error is retained so no scope is walked twice.
	let trees_by_root = ($planned
		| where { |t| $t.plan != null }
		| group-by { |t| $t.plan.resolved.root }
		| transpose root group
		| each { |g|
			let scopes = ($g.group | each { |t| $t.plan.existing } | flatten | uniq)
			{$g.root: (enumerate-scopes-isolated $g.root $scopes)}
		}
		| into record)

	# Arguments for closure-hash:
	# cmd="", docker=false, view="", all_cmds=true (image scope), walk=false (trust stamps)
	#
	# closure-hash-try retains newly hashed file entries across workspace and
	# local source roots in memory without rewriting .task/bayt/index per closure.
	mut cur_tbr = $trees_by_root
	mut cur_indexes = {}
	mut memo = {}
	mut results = []
	for t in $planned {
		if $t.plan == null {
			$results ++= [{
				target: $t.target
				repo:   $t.repo
				fingerprint: ""
			}]
		} else {
			let cur_memo = $memo
			let cur_idx = $cur_indexes
			let cur_trees = $cur_tbr
			let res = (try {
				closure-hash-try $t.manifest "" false $cur_memo "" true false {} null $t.plan.resolved $cur_idx $cur_trees
			} catch { |err|
				{ok: false, err: ($err.rendered? | default $err.msg), hash: "", memo: $cur_memo, indexes: $cur_idx, trees_by_root: $cur_trees}
			})
			$memo = $res.memo
			$cur_indexes = $res.indexes
			$cur_tbr = $res.trees_by_root
			if not $res.ok {
				# Fail open: a per-leaf failure must stay a per-leaf empty hash so sayt/plan
				# builds it, rather than aborting the walk for the whole group.
				print -e $"bayt depot-plan: ($t.target) will not fingerprint: ($res.err)"
			}
			$results ++= [{
				target: $t.target
				repo:   $t.repo
				fingerprint: (if $res.ok { $res.hash } else { "" })
			}]
		}
	}
	let out_json = ($results | to json --raw)
	if ($out | is-empty) {
		print $out_json
	} else {
		# --out because stdout is shared: a launcher that prints its own line
		# before this one turns the result into something no caller can parse,
		# and the caller cannot tell that from a leaf set.
		$out_json | save -f $out
	}
}

# The key for "this exact input closure already passed": a target's source
# closure folded with the pipeline files that decide how it is exercised.
#
# The pipeline belongs in the key here and NOT in an image fingerprint: this
# gates a test RESULT, which a workflow edit can change, where an image
# fingerprint gates CONTENT, which the workflow never enters.
#
# Emits nothing when either half fails. A caller reads empty as "no stamp",
# so the work runs — only a positive hash can license a skip.
def "main run-stamp" [
	--manifest: string = ""      # the exercising target's .bayt/bayt.<n>.json
	--out: string = ""           # write here instead of stdout (see depot-plan)
	...pipeline: string          # workflow files, repo-root-relative
] {
	if ($manifest | is-empty) {
		error make { msg: "bayt run-stamp: --manifest is required" }
	}
	let fp_nu = ($env.FILE_PWD | path join "runtime" "fingerprint.nu")
	let closure = (do { ^$nu.current-exe $fp_nu --manifest $manifest --all-cmds --quiet } | complete)
	if $closure.exit_code != 0 {
		print -e $"bayt run-stamp: closure will not fingerprint: ($closure.stderr)"
		return
	}
	# Hashed from the cwd, where the pipeline paths are rooted; the manifest
	# half is rooted at its own project.
	let pipe = (do { ^$nu.current-exe $fp_nu --quiet ...$pipeline } | complete)
	if $pipe.exit_code != 0 {
		print -e $"bayt run-stamp: pipeline will not fingerprint: ($pipe.stderr)"
		return
	}
	let key = ($"($closure.stdout | str trim)\n($pipe.stdout | str trim)" | hash sha256)
	if ($out | is-empty) { print $key } else { $key | save -f $out }
}

def "main where" [target: string = "root"] {
	use runtime/where.nu resolve
	resolve $target
}

def main [] {
	print (help main)
}
