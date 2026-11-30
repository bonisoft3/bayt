#!/usr/bin/env nu
# Tests for Go's GOCACHEPROG materialization proxy extracted from stacks/go/go.cue:
#   - cold wrapper bootstrap through GOENV (must set GOENV=off to avoid recursion
#     and unset cross-compile vars so helper compiles for builder host)
#   - materializes active build closure (including subkeys) into GOCACHE
#   - zero accretion across builds when building a smaller package set
#   - plain disk GOCACHE ($PWD/.gobuildcache, GOCACHEPROG unset) hits baked cache
#     without recompiling once upstream is gone

use std/assert
use ../runtime/tools.nu [run-cue]

const bayt_root = (path self | path dirname | path join "..")

def main [] {
	if (which go | is-empty) {
		error make { msg: "go_bake_build_cache_test: go CLI is required on PATH" }
	}
	print "Running Go bakeBuildCache GOCACHEPROG tests...\n"

	let tmp = (mktemp -d)
	let cfg_dir = ($tmp | path join "go-cfg")
	let mod_dir = ($tmp | path join "mod")
	let upstream_dir = ($tmp | path join "upstream")
	mkdir $cfg_dir $mod_dir ($mod_dir | path join "pkg1") ($mod_dir | path join "pkg2") $upstream_dir

	# Extract both _goCacheProgSource and _goBuildCachePreambleLine from stacks/go/go.cue
	# so tests exercise the exact generated wrapper script and Go program.
	let src = (do { cd $bayt_root; run-cue export -e _goCacheProgSource --out text ./stacks/go })
	let preamble = (do { cd $bayt_root; run-cue export -e _goBuildCachePreambleLine --out text ./stacks/go })

	"module gocacheprog\n\ngo 1.24\n" | save -f ($cfg_dir | path join "go.mod")
	($src | str replace -a "/root/.cache/go-build" $upstream_dir) | save -f ($cfg_dir | path join "gocacheprog.go")

	let wrapper_raw = ($preamble
		| split row "cat <<'EOF' > /root/.config/go/gocacheprog\n"
		| get 1
		| split row "\nEOF\n"
		| get 0)
	let wrapper = ($cfg_dir | path join "gocacheprog")
	($wrapper_raw
		| str replace -a "/root/.config/go" $cfg_dir
		| str replace -a "/root/.cache/go-build" $upstream_dir) | save -f $wrapper
	^chmod +x $wrapper

	"module example.com/bakebuildcachetest\n\ngo 1.24\n" | save -f ($mod_dir | path join "go.mod")
	"package pkg1\n\nfunc One() int { return 1 }\n" | save -f ($mod_dir | path join "pkg1" "pkg1.go")
	"package pkg1\n\nimport \"testing\"\n\nfunc TestOne(t *testing.T) { if One() != 1 { t.Fatal(One()) } }\n" | save -f ($mod_dir | path join "pkg1" "pkg1_test.go")
	"package pkg2\n\nfunc Two() int { return 2 }\n" | save -f ($mod_dir | path join "pkg2" "pkg2.go")

	let gc_boot = ($tmp | path join "gc-boot")
	let gc1 = ($tmp | path join "gc1")
	let gc2 = ($tmp | path join "gc2")
	let goenv_file = ($cfg_dir | path join "env")
	$"GOCACHE=($gc_boot)\nGOCACHEPROG=($wrapper)\n" | save -f $goenv_file

	# Cold bootstrap + foreign-target cross-compile via GOENV file:
	# verifies GOENV=off stops recursive wrapper invocation and unsetting
	# GOOS/GOARCH produces a runnable host helper binary.
	let target_os = "linux"
	let target_arch = if (^go env GOHOSTOS | str trim) == "linux" and (^go env GOHOSTARCH | str trim) == "amd64" { "arm64" } else { "amd64" }
	let boot = (do {
		cd $mod_dir
		hide-env -i GOCACHE GOCACHEPROG
		with-env { GOENV: $goenv_file, GOWORK: "off", GOOS: $target_os, GOARCH: $target_arch } {
			^go build ./pkg2
		}
	} | complete)
	assert ($boot.exit_code == 0) $"cold bootstrap cross-compile failed: ($boot.stderr)"
	assert (($cfg_dir | path join "gocacheprog.bin") | path exists) "cold bootstrap must produce gocacheprog.bin"

	# Reset upstream pool for deterministic closure-size comparisons below.
	rm -rf $upstream_dir
	mkdir $upstream_dir

	# Build 1: pkg1 + pkg2 -> upstream and gc1 match
	let b1 = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc1, GOCACHEPROG: $wrapper, GOWORK: "off" } {
			^go test -exec true ./...
		}
	} | complete)
	assert ($b1.exit_code == 0) $"build 1 failed: ($b1.stderr)"

	let pat1 = (($gc1 | path join "[0-9a-f][0-9a-f]" "*") | str replace -a '\' '/')
	let pat_up = (($upstream_dir | path join "[0-9a-f][0-9a-f]" "*") | str replace -a '\' '/')
	let files1 = (glob $pat1 --no-dir)
	let up1 = (glob $pat_up --no-dir)
	assert (($files1 | length) > 0) "build 1 should materialize active cache files"
	assert (($files1 | length) == ($up1 | length)) $"build 1 gc1 (($files1 | length)) should match upstream (($up1 | length))"

	# Build 2: pkg1 only into fresh gc2 against warm upstream_dir -> smaller closure, zero accretion from pkg2
	let b2 = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc2, GOCACHEPROG: $wrapper, GOWORK: "off" } {
			^go test -exec true ./pkg1
		}
	} | complete)
	assert ($b2.exit_code == 0) $"build 2 failed: ($b2.stderr)"

	let pat2 = (($gc2 | path join "[0-9a-f][0-9a-f]" "*") | str replace -a '\' '/')
	let files2 = (glob $pat2 --no-dir)
	let up2 = (glob $pat_up --no-dir)
	assert (($files2 | length) > 0) "build 2 should materialize pkg1 cache files"
	assert (($files2 | length) < ($files1 | length)) $"build 2 gc2 (($files2 | length)) should be smaller than build 1 gc1 (($files1 | length))"
	assert (($up2 | length) >= ($up1 | length)) "upstream pool should retain prior entries"

	# Runtime verification without GOCACHEPROG and with upstream_dir removed:
	# run with normal cache reads (no gocacheverify=1, -vet=off so vet.cfg does
	# not list pkg1.go on Go 1.24) and assert neither pkg1 nor pkg1.test is
	# recompiled while linking consumes their baked archives from gc2.
	rm -rf $upstream_dir
	let rt = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc2, GOCACHEPROG: "", GOWORK: "off" } {
			^go test -vet=off -x -v ./pkg1
		}
	} | complete)
	assert ($rt.exit_code == 0) $"runtime go test failed: ($rt.stderr)"
	assert ($rt.stdout | str contains "PASS: TestOne")
	assert (not ($rt.stderr | str contains "/compile ")) $"expected zero compile invocations, got:\n($rt.stderr)"
	assert (not ($rt.stderr | str contains "pkg1.go")) $"pkg1.go should not be recompiled:\n($rt.stderr)"
	assert (not ($rt.stderr | str contains "pkg1_test.go")) $"pkg1_test.go should not be recompiled:\n($rt.stderr)"
	assert ($rt.stderr | str contains "packagefile example.com/bakebuildcachetest/pkg1=") $"expected linker to consume baked pkg1 archive:\n($rt.stderr)"
	assert ($rt.stderr | str contains "packagefile example.com/bakebuildcachetest/pkg1.test=") $"expected linker to consume baked pkg1.test archive:\n($rt.stderr)"

	rm -rf $tmp
	print "All Go bakeBuildCache GOCACHEPROG tests passed!"
}
