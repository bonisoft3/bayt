use std/assert
use ../runtime/tools.nu [run-cue]

const root = (path self | path dirname | path dirname)

def check-producer [incremental: bool] {
	cd $root
	let task = (^mise which task | str trim)
	let program = '
import bayt "github.com/bonisoft3/bayt/core:bayt"
out: bayt.#render & {
  runtime: "bayt"
  depManifests: {}
  project: {
    name: "fixture", dir: ".", activate: ""
    targets: {
      producer: {
        taskfile: incremental: INCREMENTAL
        srcs: env: ["PROBE_MODE"]
        outs: globs: ["product"]
        cmd: builtin: {shell: "nu", do: #"($env.PROBE_MODE? | default "unset") | save -f product"#}
      }
      consumer: bayt.cache.full & {
        taskfile: {}
        deps: [":producer"]
        env: PROBE_MODE: "test"
        outs: globs: ["result"]
        cmd: builtin: {shell: "nu", do: "cp -f product result"}
      }
    }
  }
}'
	let bundle = ($program | str replace INCREMENTAL ($incremental | into string) | run-cue export - -e out | from json)
	let fixture = (mktemp -d)
	do {
		cd $fixture
		hide-env -i PROBE_MODE BAYT_CACHE_BATCH BAYT_CACHE_URL BAYT_CACHE_REGISTRY BAYT_CACHE_ENABLED
		$env.BAYT_CACHE_DIR = ($fixture | path join "cache")
		mkdir .bayt bayt
		cp -r ($root | path join runtime) bayt
		$bundle.taskfile.root | to yaml | save .bayt/Taskfile.yml
		$bundle.taskfile.bayt_root | to yaml | save .bayt/Taskfile.bayt.yml
		for name in [producer consumer] {
			$bundle.taskfile.files | get $name | to yaml | save $".bayt/Taskfile.($name).yaml"
			$bundle.manifest.files | get $name | to json | save $".bayt/bayt.($name).json"
		}
		let run = {||
			^$task --silent -t .bayt/Taskfile.yml bayt:consumer
			open --raw result
		}
		# The consumer still sees "test" in its if: gate after the caller unsets it.
		assert equal (with-env {PROBE_MODE: test} { do $run }) "test"
		assert equal (do $run) "unset"
		assert equal (".task/bayt/consumer.hash" | path exists) $incremental
		if not $incremental {
			# A stamp left over from an incremental build cannot vouch for this run.
			mkdir .task/bayt
			"stale" | save .task/bayt/producer.hash
			"stale" | save -f .task/bayt/consumer.hash
		}
		rm result
		assert equal (with-env {PROBE_MODE: test} { do $run }) "test"
		assert equal (".task/bayt/consumer.hash" | path exists) $incremental
	}
	rm -rf $fixture
}

def main [] {
	check-producer true
	check-producer false
}
