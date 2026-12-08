// go_check.cue — dogfood check for the stacks/go fragments.
package go

import (
	"list"
	"strings"
)

// The file kinds go compiles beyond .go. A host that has the assembly or
// cgo sources on disk builds green while the key ignores them, so the
// gap only surfaces as a missing function body in a container.
// Fixtures live beside each package, so the testdata glob must be `**/`-rooted.
_testFileKinds: (test.srcs.defaultGlobs["go-testdata"] & {glob: _}).glob & "**/testdata/**"

_buildFileKinds: {
	let declared = [for k, _ in build.srcs.defaultGlobs {k}]
	for k, want in {"go-src": "**/*.go", "go-asm": "**/*.[sS]", "go-c": "**/*.c", "go-h": "**/*.h"} {
		(k): {
			// A missing default glob is incomplete, not a conflict, so the
			// name is asserted against the declared set, not by lookup.
			"declared": list.Contains(declared, k) & true
			"glob":     (build.srcs.defaultGlobs[k] & {glob: _}).glob & want
		}
	}
}

_buildCacheDirPin: buildCacheDir & ".gobuildcache"

// Binary-only services must not pay the GOCACHE layer size unless they opt in.
_defaultBuildCmds:      [for k, _ in build.cmd {k}] & ["builtin"]
_defaultBuildPreambles: [for k, _ in build.dockerfile.defaultPreamble {k}] & ["go-modcache"]

_bakedBuildParam: (#build & {bakeBuildCache: true}).out
_bakedBuildFrag:  build & bakeBuildCache

_bakedBuildCheck: {
	for label, b in {"param": _bakedBuildParam, "frag": _bakedBuildFrag} {
		(label): {
			hasTestCompile:      list.Contains([for k, _ in b.cmd {k}], "test-compile") & true
			testCompilePrio:     b.cmd["test-compile"].priority & 1
			testCompileMounts:   b.cmd["test-compile"].dockerfile.mounts & [_buildCacheMount]
			hasPreamble:         list.Contains([for k, _ in b.dockerfile.defaultPreamble {k}], "go-buildcache") & true
			preamblePrio:        b.dockerfile.defaultPreamble["go-buildcache"].priority & 1
			preambleSetsGocache:     strings.Contains(b.dockerfile.defaultPreamble["go-buildcache"].line, "GOCACHE=%s/.gobuildcache") & true
			preambleSetsProg:        strings.Contains(b.dockerfile.defaultPreamble["go-buildcache"].line, "GOCACHEPROG=/root/.config/go/gocacheprog") & true
			preambleDisablesGoenv:   strings.Contains(b.dockerfile.defaultPreamble["go-buildcache"].line, "GOENV=off") & true
			preambleUnsetsCrossArch: strings.Contains(b.dockerfile.defaultPreamble["go-buildcache"].line, "unset GOOS GOARCH") & true
			epilogueStripsProg:      strings.Contains(b.dockerfile.epilogue[0], "sed -i '/^GOCACHEPROG=/d' /root/.config/go/env") & true
			liftsTestsExclude:       b.srcs.defaultExclude["go-tests"] & null
		}
	}
}

// Flock-safe Go cache mounts share concurrently; overlay's active projection stays target-locked.
_goMountsShared: {
	mod:           _modCacheMount.sharing & "shared"
	build:         _buildCacheMount.sharing & "shared"
	overlayScope:  _overlayActiveMount.scope & "target"
	overlayLocked: _overlayActiveMount.sharing & "locked"
}

// Default Go.build excludes **/*_test.go (so test edits don't re-key build),
// while keeping **/testdata/** included (production packages may import testdata).
_defaultBuildExcludesTests:  (build.srcs.defaultExclude["go-tests"] & {glob: _}).glob & "**/*_test.go"
_defaultBuildNoTestdataExcl: build.srcs.defaultExclude & {["go-testdata"]: _|_}

// Opt-in cacheOverlay keeps shared /root/.cache/go-build and projects target-locked .gobuildcache via state.cache: true.
_overlayBuildParam: (#build & {cacheOverlay: true}).out
_overlayBuildFrag:  build & cacheOverlay
_overlayBuildCheck: {
	for label, o in {"param": _overlayBuildParam, "frag": _overlayBuildFrag} {
		(label): {
			cmdMountTarget:          o.cmd.builtin.dockerfile.mounts & [_buildCacheMount]
			dfMountTarget:           o.dockerfile.mounts & [_overlayActiveMount]
			stateCache:              o.state.cache & true
			stateGlobs:              o.state.globs & [".gobuildcache/[0-9a-f][0-9a-f]/*"]
			hasPreamble:             list.Contains([for k, _ in o.dockerfile.defaultPreamble {k}], "go-buildcache") & true
			preambleOverlayArg:      strings.Contains(o.dockerfile.defaultPreamble["go-buildcache"].line, "-overlay ") & true
			preambleDisablesGoenv:   strings.Contains(o.dockerfile.defaultPreamble["go-buildcache"].line, "GOENV=off") & true
			preambleUnsetsCrossArch: strings.Contains(o.dockerfile.defaultPreamble["go-buildcache"].line, "unset GOOS GOARCH") & true
			epilogueStripsProg:      strings.Contains(o.dockerfile.epilogue[0], "sed -i '/^GOCACHEPROG=/d' /root/.config/go/env") & true
			keepsTestsExclude:       (o.srcs.defaultExclude["go-tests"] & {glob: _}).glob & "**/*_test.go"
		}
	}
}

// Standalone cacheOverlay fragment and compileTests companion.
_standaloneOverlayState: cacheOverlay.state.cache & true
_compileTestsCheck: {
	cmd:   compileTests.cmd.builtin.do & "go test -exec true ./..."
	globs: (compileTests.srcs.defaultGlobs["go-test"] & {glob: _}).glob & "**/*_test.go"
}

_vetCheck: {
	testGlob:     (vet.srcs.defaultGlobs["go-test"] & {glob: _}).glob & "**/*_test.go"
	testdataGlob: (vet.srcs.defaultGlobs["go-testdata"] & {glob: _}).glob & "**/testdata/**"
}
