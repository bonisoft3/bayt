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

// Flock-safe Go cache mounts share concurrently even when project-scoped or global.
_goMountsShared: {
	mod:   _modCacheMount.sharing & "shared"
	build: _buildCacheMount.sharing & "shared"
}

// Default Go.build excludes **/*_test.go (so test edits don't re-key build),
// while keeping **/testdata/** included (production packages may import testdata).
_defaultBuildExcludesTests:  (build.srcs.defaultExclude["go-tests"] & {glob: _}).glob & "**/*_test.go"
_defaultBuildNoTestdataExcl: build.srcs.defaultExclude & {["go-testdata"]: _|_}

_compileTestsCheck: {
	cmd:   compileTests.cmd.builtin.do & "go test -exec true ./..."
	globs: (compileTests.srcs.defaultGlobs["go-test"] & {glob: _}).glob & "**/*_test.go"
}

_vetCheck: {
	testGlob:     (vet.srcs.defaultGlobs["go-test"] & {glob: _}).glob & "**/*_test.go"
	testdataGlob: (vet.srcs.defaultGlobs["go-testdata"] & {glob: _}).glob & "**/testdata/**"
}
