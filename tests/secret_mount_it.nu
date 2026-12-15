use std/assert
use ../runtime/tools.nu [run-cue]

def main [] {
	let program = '
import (
  bayt "github.com/bonisoft3/bayt/core:bayt"
  "github.com/bonisoft3/bayt/stacks/sayt"
)
_project: bayt.#project & {
  name: "secret-check", dir: ".", activate: ""
  targets: check: {
    dockerfile: from: name: bayt.lock.images.busybox
    cmd: builtin: {
      shell: "sh"
      do: #"test -n "$DOCKER_AUTH_CONFIG" && test "$(cat /root/.docker/config.json)" = "$DOCKER_AUTH_CONFIG" && test -s /root/.docker/buildx/instances/probe"#
      dockerfile: inject: sayt.inject.cmd.builtin.dockerfile.inject
    }
  }
}
out: (bayt.#render & {project: _project, depManifests: {}})
'
	let bundle = ($program | run-cue export - -e out | from json)
	let probe = "FROM check AS probe\nRUN test ! -e /root/.docker/config.json && test ! -e /root/.docker/buildx/instances/probe"
	let fixture = mktemp -d
	mkdir ($fixture | path join ".bayt")
	$bundle.taskfile.root | to yaml | save ($fixture | path join ".bayt/Taskfile.yml")
	$bundle.taskfile.bayt_root | to yaml | save ($fixture | path join ".bayt/Taskfile.bayt.yml")
	$bundle.manifest.files.check | to json | save ($fixture | path join ".bayt/bayt.check.json")
	let result = with-env {CONFIG: "fixture", BUILDER: "probe", INSTANCE: "fixture"} {
		do {
			$"($bundle.docker.dockerfiles.check)\n($probe)\n" | ^docker buildx build --no-cache --target probe --output type=cacheonly --secret id=docker_config,env=CONFIG --secret id=buildx_builder,env=BUILDER --secret id=buildx_instance,env=INSTANCE -f - $fixture
		} | complete
	}
	rm -rf $fixture
	assert equal $result.exit_code 0 $result.stderr
}
