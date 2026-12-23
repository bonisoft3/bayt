#!/usr/bin/env nu
# sayt_ci_runtime_load_test.nu — verifies the emitted sayt.ci script selects
# only bayt's transitive runtime buildable services from flattened compose YAML,
# handles quoted names/comments/list depends_on/volumes_from/network_mode, and
# survives gen_taskfile's `sh -c "..."` quoting unchanged.

use std/assert
use ../runtime/tools.nu [run-cue]

const root = (path self | path dirname | path dirname)

def main [] {
	print "Running bayt/sayt-ci-runtime-load tests...\n"
	test_runtime_closure_selection
	print "\nAll bayt/sayt-ci-runtime-load tests passed!"
}

def test_runtime_closure_selection [] {
	cd $root
	let program = '
import (
	bayt "github.com/bonisoft3/bayt/core:bayt"
	sayt "github.com/bonisoft3/bayt/stacks/sayt"
)
out: bayt.#render & {
	runtime: "bayt"
	depManifests: {}
	project: {
		name: "fixture", dir: ".", activate: ""
		targets: {
			setup: {
				dockerfile: bayt.nubox
				cmd: builtin: do: "true"
			}
			ci: sayt.ci & {
				project: "fixture"
				dir: "."
				taskfile: incremental: false
				deps: [":setup:srcs"]
			}
		}
	}
}'
	let bundle = ($program | run-cue export - -e out | from json)
	let task_cmd = ($bundle.taskfile.files.ci.tasks.default.cmds | first)

	let tmp = (mktemp -d)
	try {
		let bin = ($tmp | path join "bin")
		let log = ($tmp | path join "log")
		mkdir $bin $log
		let compose_yaml = ($tmp | path join "compose.yaml")
		let fixture_yaml = r##'# top-level comment
name: fixture_integrate
services:
  # quoted alias and map depends_on
  "bayt":
    image: bayt-fixture-integrate:latest
    build:
      context: ..
      additional_contexts:
        fixture-setup: service:fixture-setup
        fixture-browser: service:fixture-browser
        lib_srcs: service:lib_srcs
    depends_on:
      'api':
        condition: service_healthy
      proxy:
        condition: service_started
      overlay-api:
        condition: service_started
    volumes_from:
      - "lake:ro"
      - container:external-sidecar
    network_mode: "service:netns"
  overlay-api:
    build:
      context: ..
  api:
    image: bayt-fixture-api:latest
    build:
      context: ..
      additional_contexts:
        libraries_mecha-database-image: service:libraries_mecha-database-image
    depends_on:
      - db
      - "redis-img"
  proxy:
    image: caddy:2
    depends_on:
      render:
        condition: service_started
  redis-img:
    image: redis:7
    depends_on:
      seed:
        condition: service_completed_successfully
  db:
    image: bayt-fixture-db:latest
    build:
      context: ..
  render:
    image: bayt-fixture-render:latest
    build:
      context: ..
  lake:
    image: bayt-fixture-lake:latest
    build:
      context: ..
  netns:
    image: bayt-fixture-netns:latest
    build:
      context: ..
  seed:
    image: bayt-fixture-seed:latest
    build:
      context: ..
  fixture-setup:
    build:
      context: ..
  fixture-browser:
    build:
      context: ..
  lib_srcs:
    build:
      context: ..
  libraries_mecha-database-image:
    build:
      context: ..
  fixture-test:
    build:
      context: ..
  fixture-build:
    build:
      context: ..
networks:
  default:
    name: fixture_default
'##
		$fixture_yaml | save -f $compose_yaml

		# Fake docker & depot binaries that record arguments and echo the fixture.
		let fake_docker = ($bin | path join "docker")
		(r##'#!/bin/sh
if [ "$1" = "compose" ]; then
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      config) cat "__COMPOSE__"; exit 0 ;;
      up) echo "UP $*" >> "__LOG__/calls"; exit 0 ;;
      down) echo "DOWN $*" >> "__LOG__/calls"; exit 0 ;;
    esac
    shift
  done
  exit 0
fi
if [ "$1" = "buildx" ] && [ "$2" = "bake" ]; then
  echo "BUILDX $*" >> "__LOG__/calls"
  for a in "$@"; do
    if [ "$a" = "--print" ]; then
      echo '{"target":{}}'
      exit 0
    fi
  done
  exit 0
fi
echo "unexpected docker call: $*" >&2
exit 1
'## | str replace --all "__COMPOSE__" $compose_yaml | str replace --all "__LOG__" $log | save -f $fake_docker)
		^chmod +x $fake_docker

		let fake_depot = ($bin | path join "depot")
		(r##'#!/bin/sh
echo "DEPOT $*" >> "__LOG__/calls"
exit 0
'## | str replace --all "__LOG__" $log | save -f $fake_depot)
		^chmod +x $fake_depot

		let expected = ["api" "bayt" "db" "lake" "netns" "overlay-api" "render" "seed"]

		# Test without DEPOT_TOKEN (docker buildx bake path)
		rm -f ($log | path join "calls")
		with-env {
			PATH: ($env.PATH | prepend $bin)
			BKID_PROJECT: "fixture"
			BUILDKIT_SYNTAX: ""
			DEPOT_TOKEN: ""
			DEPOT_PROJECT_ID: ""
		} {
			let r = (do { ^sh -c $task_cmd } | complete)
			if $r.exit_code != 0 {
				error make {msg: $"buildx run failed (($r.exit_code)):\nstdout: ($r.stdout)\nstderr: ($r.stderr)"}
			}
		}
		let buildx_calls = (open --raw ($log | path join "calls") | lines)
		let print_line = ($buildx_calls | where {|l| $l starts-with "BUILDX " and ($l | str contains "--print") } | first)
		let bake_line = ($buildx_calls | where {|l| $l starts-with "BUILDX " and not ($l | str contains "--print") } | first)
		let up_line = ($buildx_calls | where {|l| $l starts-with "UP " } | first)

		let print_targets = ($print_line | split row "--print " | last | split row " " | sort)
		let bake_targets = ($bake_line | split row "-f - " | last | split row " " | sort)
		assert equal $print_targets $expected
		assert equal $bake_targets $expected
		assert ($print_line | str contains "--load --set overlay-api.tags=fixture_integrate-overlay-api --print")
		assert (not ($print_line | str contains "--set api.tags="))
		assert (not ($print_line | str contains "--set bayt.tags="))
		assert ($bake_line | str contains "-f - ")
		assert (not ($bake_line | str contains "--load"))
		assert (not ($bake_line | str contains "cacheonly"))
		assert ($up_line | str contains "bayt --no-build ")
		print "  PASS  buildx bake selects exact runtime buildable closure, tags imageless overlays, passes single --load via plan.json, and uses up --no-build"

		# Test with DEPOT_TOKEN (depot bake path)
		rm -f ($log | path join "calls")
		with-env {
			PATH: ($env.PATH | prepend $bin)
			BKID_PROJECT: "fixture"
			BUILDKIT_SYNTAX: ""
			DEPOT_TOKEN: "tok"
			DEPOT_PROJECT_ID: "proj123"
		} {
			let r = (do { ^sh -c $task_cmd } | complete)
			if $r.exit_code != 0 {
				error make {msg: $"depot run failed (($r.exit_code)):\nstdout: ($r.stdout)\nstderr: ($r.stderr)"}
			}
		}
		let depot_calls = (open --raw ($log | path join "calls") | lines)
		let depot_line = ($depot_calls | where {|l| $l starts-with "DEPOT " } | first)
		let depot_targets = ($depot_line | split row "-f - " | last | split row " " | sort)
		assert equal $depot_targets $expected
		assert ($depot_line | str contains "--project proj123")
		assert ($depot_line | str contains "-f - ")
		assert (not ($depot_line | str contains "--load"))
		assert (not ($depot_line | str contains "cacheonly"))
		print "  PASS  depot bake receives exact runtime buildable closure without duplicate --load"
	} catch {|e|
		rm -rf $tmp
		error make {msg: $e.msg}
	}
	rm -rf $tmp
}
