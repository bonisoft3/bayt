#!/usr/bin/env nu
# Tests for Go's GOCACHEPROG -overlay extracted directly from stacks/go/go.cue:
#   - same-device os.Link (nlink == 2) between upstream pool and active [0-9a-f][0-9a-f]/*
#   - zero accretion across builds when packages shrink
#   - Gap 3 pre-seeding into upstream pool from pre-restored active files
#   - mutable 175-byte action (-a) replacement when ActionID maps to a new OutputID
#   - plain disk GOCACHE ($PWD/.gobuildcache, GOCACHEPROG unset) hits baked cache without recompiling

use std/assert
use ../runtime/tools.nu [run-cue]

const bayt_root = (path self | path dirname | path join "..")

def main [] {
	if (which go | is-empty) {
		error make { msg: "go_cache_overlay_test: go CLI is required on PATH" }
	}
	print "Running Go GOCACHEPROG -overlay tests...\n"

	let tmp = (mktemp -d)
	let prog_dir = ($tmp | path join "prog")
	let mod_dir = ($tmp | path join "mod")
	let shared_dir = ($tmp | path join "shared")
	mkdir $prog_dir $mod_dir ($mod_dir | path join "pkg1") ($mod_dir | path join "pkg2") $shared_dir

	# Extract _goCacheProgSource from stacks/go/go.cue so tests exercise the
	# exact Go program embedded in the stack.
	let src = (do { cd $bayt_root; run-cue export -e _goCacheProgSource --out text ./stacks/go })
	"module gocacheprog\n\ngo 1.24\n" | save -f ($prog_dir | path join "go.mod")
	$src | save -f ($prog_dir | path join "main.go")
	let prog_bin = ($prog_dir | path join "gocacheprog")
	let build_prog = (do { cd $prog_dir; with-env { CGO_ENABLED: "0", GOENV: "off", GOCACHEPROG: "", GOWORK: "off" } { ^go build -o $prog_bin main.go } } | complete)
	assert ($build_prog.exit_code == 0) $"building gocacheprog failed: ($build_prog.stderr)"

	"module example.com/overlaytest\n\ngo 1.24\n" | save -f ($mod_dir | path join "go.mod")
	"package pkg1\n\nfunc One() int { return 1 }\n" | save -f ($mod_dir | path join "pkg1" "pkg1.go")
	"package pkg1\n\nimport \"testing\"\n\nfunc TestOne(t *testing.T) { if One() != 1 { t.Fatal(One()) } }\n" | save -f ($mod_dir | path join "pkg1" "pkg1_test.go")
	"package pkg2\n\nfunc Two() int { return 2 }\n" | save -f ($mod_dir | path join "pkg2" "pkg2.go")

	let gc_dir = ($mod_dir | path join ".gobuildcache")

	# Helper to wrap gocacheprog -overlay <shared_dir>
	let wrapper = ($tmp | path join "gocacheprog-wrap")
	$"#!/bin/sh\nexec ($prog_bin) -overlay ($shared_dir)\n" | save -f $wrapper
	^chmod +x $wrapper

	# Build 1: multi-invocation target run sharing one BAYT_CACHE_OVERLAY_TOKEN.
	# Two sequential Go invocations (./pkg1 then ./pkg2) plus parallel calls must
	# keep BOTH packages' active entries without mid-target resets.
	let b1a = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc_dir, GOCACHEPROG: $wrapper, GOWORK: "off", BAYT_CACHE_OVERLAY_TOKEN: "run-1" } {
			^go test -exec true ./pkg1
		}
	} | complete)
	assert ($b1a.exit_code == 0) $"build 1a failed: ($b1a.stderr)"
	let pkg1_active = (glob (($gc_dir | path join "[0-9a-f][0-9a-f]" "*-d") | str replace -a '\' '/') --no-dir)

	let b1b = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc_dir, GOCACHEPROG: $wrapper, GOWORK: "off", BAYT_CACHE_OVERLAY_TOKEN: "run-1" } {
			^go test -exec true ./pkg2
		}
	} | complete)
	assert ($b1b.exit_code == 0) $"build 1b failed: ($b1b.stderr)"
	let both_active = (glob (($gc_dir | path join "[0-9a-f][0-9a-f]" "*-d") | str replace -a '\' '/') --no-dir)
	assert ($pkg1_active | all { |p| $p in $both_active }) "second Go invocation under same BAYT_CACHE_OVERLAY_TOKEN must retain pkg1 entries"

	# Parallel invocations under the same token must serialize overlay init cleanly.
	let par = ([./pkg1 ./pkg2] | par-each { |pkg|
		do {
			cd $mod_dir
			with-env { GOENV: "off", GOCACHE: $gc_dir, GOCACHEPROG: $wrapper, GOWORK: "off", BAYT_CACHE_OVERLAY_TOKEN: "run-1-par" } {
				^go test -exec true $pkg
			}
		} | complete
	})
	assert ($par | all { |r| $r.exit_code == 0 }) $"parallel overlay invocations failed: ($par | get stderr)"

	let pat_active = (($gc_dir | path join "[0-9a-f][0-9a-f]" "*") | str replace -a '\' '/')
	let pat_shared = (($shared_dir | path join "[0-9a-f][0-9a-f]" "*") | str replace -a '\' '/')
	let active1 = (glob $pat_active --no-dir)
	let shared1 = (glob $pat_shared --no-dir)
	assert (($active1 | length) > 0) "build 1 should project active cache files"
	assert (($active1 | length) == ($shared1 | length)) $"build 1 active (($active1 | length)) should match shared (($shared1 | length))"

	# Verify hardlink (inode sharing) on -d blobs and independent copies on mutable -a records on Unix.
	if $nu.os-info.name != "windows" {
		let d_sample = ($active1 | where { |p| $p | str ends-with "-d" } | first)
		let rel = ($d_sample | path relative-to $gc_dir)
		let peer = ($shared_dir | path join $rel)
		assert ($peer | path exists) "matching shared entry must exist"
		let inode_cmd = if $nu.os-info.name == "macos" { [stat -f "%i:%l"] } else { [stat -c "%i:%h"] }
		let s_a = (do { ^($inode_cmd | first) ...($inode_cmd | skip 1) $d_sample } | complete)
		let s_b = (do { ^($inode_cmd | first) ...($inode_cmd | skip 1) $peer } | complete)
		assert equal ($s_a.stdout | str trim) ($s_b.stdout | str trim)
		assert (($s_a.stdout | str trim | split row ":" | last | into int) >= 2) "nlink must be >= 2 for -d blobs"

		let a_sample = ($active1 | where { |p| $p | str ends-with "-a" } | first)
		let a_stat = (do { ^($inode_cmd | first) ...($inode_cmd | skip 1) $a_sample } | complete)
		assert equal ($a_stat.stdout | str trim | split row ":" | last | into int) 1 "mutable -a action records must not share an inode with shared pool"
	}

	# Build 2: pkg1 only with a NEW token -> active closure shrinks (zero accretion from pkg2), shared retains all.
	let b2 = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc_dir, GOCACHEPROG: $wrapper, GOWORK: "off", BAYT_CACHE_OVERLAY_TOKEN: "run-2" } {
			^go test -exec true ./pkg1
		}
	} | complete)
	assert ($b2.exit_code == 0) $"build 2 failed: ($b2.stderr)"
	let active2 = (glob $pat_active --no-dir)
	let shared2 = (glob $pat_shared --no-dir)
	assert (($active2 | length) < ($active1 | length)) $"build 2 active (($active2 | length)) should be smaller than build 1 (($active1 | length))"
	assert (($shared2 | length) >= ($shared1 | length)) "shared pool should retain prior entries"
	let leftover_tmps = (
		(glob (($shared_dir | path join "[0-9a-f][0-9a-f]" ".p*") | str replace -a '\' '/') --no-dir)
		++ (glob (($gc_dir | path join "[0-9a-f][0-9a-f]" ".p*") | str replace -a '\' '/') --no-dir)
		++ (if (($gc_dir | path join ".overlay.lock") | path exists) { [($gc_dir | path join ".overlay.lock")] } else { [] })
	)
	assert ($leftover_tmps | is-empty) $"preseed/projection must leave zero temp/lock files, found: ($leftover_tmps)"

	# Gap 3: Pre-seed a fresh upstream dir from restored active files via new token.
	rm -rf $shared_dir
	mkdir $shared_dir
	let b3 = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc_dir, GOCACHEPROG: $wrapper, GOWORK: "off", BAYT_CACHE_OVERLAY_TOKEN: "run-3" } {
			^go test -exec true ./pkg1
		}
	} | complete)
	assert ($b3.exit_code == 0) $"build 3 preseed failed: ($b3.stderr)"
	let shared3 = (glob $pat_shared --no-dir)
	assert (($shared3 | length) >= ($active2 | length)) "preseed must retain warm entries in shared pool"

	# Mutable 175-byte action (-a) replacement: two puts for the same ActionID
	# with different OutputIDs must replace the projected -a record rather than
	# skipping it due to matching 175-byte file size.
	let replace_gc = ($tmp | path join "replace-gc")
	let replace_up = ($tmp | path join "replace-up")
	mkdir $replace_gc $replace_up
	let act_b64 = ("0123456789abcdef0123456789abcdef" | encode base64)
	let out1_b64 = ("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" | encode base64)
	let out2_b64 = ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" | encode base64)
	let wire_reqs = [
		({ID: 1, Command: "put", ActionID: $act_b64, OutputID: $out1_b64, BodySize: 3} | to json -r)
		('"' + ("one" | encode base64) + '"')
		({ID: 2, Command: "put", ActionID: $act_b64, OutputID: $out2_b64, BodySize: 3} | to json -r)
		('"' + ("two" | encode base64) + '"')
		({ID: 3, Command: "close"} | to json -r)
	] | str join "\n"
	let wire_res = ($wire_reqs + "\n" | with-env { GOENV: "off", GOCACHE: $replace_gc } { ^$prog_bin -overlay $replace_up } | complete)
	assert ($wire_res.exit_code == 0) $"wire test failed: ($wire_res.stderr)"
	let act_hex = ("0123456789abcdef0123456789abcdef" | into binary | encode hex | str lowercase)
	let out2_hex = ("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" | into binary | encode hex | str lowercase)
	let projected_act = (open --raw ($replace_gc | path join ($act_hex | str substring 0..<2) $"($act_hex)-a") | decode utf-8)
	assert ($projected_act | str contains $out2_hex) $"projected action record must update to second OutputID ($out2_hex), got: ($projected_act)"

	# Runtime test without GOCACHEPROG and without shared_dir (container runtime simulation):
	# normal cache reads (-vet=off so vet.cfg doesn't list pkg1.go on Go 1.24) must
	# link baked archives from gc_dir with zero /compile invocations.
	rm -rf $shared_dir
	let rt = (do {
		cd $mod_dir
		with-env { GOENV: "off", GOCACHE: $gc_dir, GOCACHEPROG: "", GOWORK: "off" } {
			^go test -vet=off -x -v ./pkg1
		}
	} | complete)
	assert ($rt.exit_code == 0) $"runtime go test failed: ($rt.stderr)"
	assert ($rt.stdout | str contains "PASS: TestOne")
	assert (not ($rt.stderr | str contains "/compile ")) $"expected zero compile invocations, got:\n($rt.stderr)"
	assert (not ($rt.stderr | str contains "pkg1.go")) $"pkg1.go should not be recompiled:\n($rt.stderr)"
	assert (not ($rt.stderr | str contains "pkg1_test.go")) $"pkg1_test.go should not be recompiled:\n($rt.stderr)"
	assert ($rt.stderr | str contains "packagefile example.com/overlaytest/pkg1=") $"expected linker to consume baked pkg1 archive:\n($rt.stderr)"
	assert ($rt.stderr | str contains "packagefile example.com/overlaytest/pkg1.test=") $"expected linker to consume baked pkg1.test archive:\n($rt.stderr)"

	rm -rf $tmp
	print "All Go GOCACHEPROG -overlay tests passed!"
}
