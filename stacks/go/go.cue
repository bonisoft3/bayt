// stacks/go — Go toolchain concept library.
//
// Pure go concepts — no opinion about which target each lands on. A
// project unifies these fragments into its bayt targets.
//
// In-container, a `go env -w GOMODCACHE=$PWD/depsDir` stage preamble
// (persisted at /root/.config/go/env, inherited through FROM chains)
// points every go invocation at the project-local closure; commands
// stay plain exec-form. The host keeps go's default shared modcache.
package go

// Cache mounts at go's default cache paths — mounts inside a stage, the dev's
// real caches on the host (one command serves both). `scope: "global"`, shared
// like a dev machine's single GOMODCACHE/GOCACHE: safe because go verifies
// entries (go.sum, build-cache action-ID hashes).
_modCacheMount:   {type: "cache", target: "/root/go/pkg/mod", scope: "global", sharing: "shared"}
_buildCacheMount: {type: "cache", target: "/root/.cache/go-build", scope: "global", sharing: "shared"}

// The materialized module closure's project-local home.
depsDir: ".gomodcache"

// The materialized build-cache closure's project-local home (opt-in via bakeBuildCache).
buildCacheDir: ".gobuildcache"

// _twoPhase — mount-as-proxy download. Phase 1 (`download`) fills the
// mount; phase 2 (`materialize`, `network:"none"`) re-resolves against it
// as a file:// GOPROXY (`,direct` for misses) into the active GOMODCACHE,
// materializing exactly the current closure — not the mount's accrued
// versions. Both phases are RUN-only (`dockerfile.do`, see #cmd): they
// write go's root-user cache path via the mount, which has no host
// analogue (a host go auto-downloads into its own modcache). `_c`
// selects the module (`"-C it "` or `""`); materialize runs at `_prio + 1`.
_twoPhase: {
	_c:    string
	_prio: int
	cmd: "download": {
		priority: _prio
		dockerfile: {
			do:     *"env GOMODCACHE=\(_modCacheMount.target) go \(_c)mod download" | string
			mounts: [_modCacheMount]
		}
	}
	cmd: "materialize": {
		priority: _prio + 1
		dockerfile: {
			do:      *"env GOSUMDB=off GOPROXY=file://\(_modCacheMount.target)/cache/download,direct go \(_c)mod download" | string
			mounts:  [_modCacheMount]
			network: "none"
		}
	}
}

// Persists the project-local GOMODCACHE into the stage (go requires an
// absolute path; $PWD is the WORKDIR at preamble time).
_goEnvPreamble: "go-modcache": {
	line: "RUN mkdir -p /root/.config/go && echo \"GOMODCACHE=$PWD/\(depsDir)\" >> /root/.config/go/env"
}

// Two-phase GOCACHE materialization proxy (cmd/go/internal/cache protocol).
// Plain `cp -a /root/.cache/go-build` copies accrued entries from prior
// commits; `find -newer` misses hits inside cmd/go's 1h mtimeInterval window
// and transitive subkeys (`srcfiles`, `stdout`, `link-stdout`, `_cgo_install.h`,
// generated objdir files) that checkCacheForBuild skips touching when an outer
// package action hits. Running as GOCACHEPROG during build RUNs against the
// global mount copies only the current build's get-hit (plus transitive
// subkeys) and put-written entries into $GOCACHE, then epilogue strips
// GOCACHEPROG so runtime containers (`FROM :build`) read plain disk GOCACHE.
_goCacheProgSource: #"""
	package main

	import (
		"bufio"
		"crypto/sha256"
		"encoding/hex"
		"encoding/json"
		"fmt"
		"io"
		"os"
		"path/filepath"
		"strconv"
		"strings"
		"time"
	)

	const (
		hashSize  = 32
		entrySize = 175
	)

	type request struct {
		ID       int64  `json:"ID"`
		Command  string `json:"Command"`
		ActionID []byte `json:"ActionID,omitempty"`
		OutputID []byte `json:"OutputID,omitempty"`
		BodySize int64  `json:"BodySize,omitempty"`
	}

	type response struct {
		ID            int64      `json:"ID"`
		Err           string     `json:"Err,omitempty"`
		KnownCommands []string   `json:"KnownCommands,omitempty"`
		Miss          bool       `json:"Miss,omitempty"`
		OutputID      []byte     `json:"OutputID,omitempty"`
		Size          int64      `json:"Size,omitempty"`
		Time          *time.Time `json:"Time,omitempty"`
		DiskPath      string     `json:"DiskPath,omitempty"`
	}

	func initCacheDir(dir string, ignore bool) error {
		for i := range 256 {
			if err := os.MkdirAll(filepath.Join(dir, fmt.Sprintf("%02x", i)), 0o777); err != nil {
				return err
			}
		}
		if ignore {
			if err := os.WriteFile(filepath.Join(dir, ".gitignore"), []byte("*\n"), 0o666); err != nil {
				return err
			}
		}
		return nil
	}

	func entryPath(dir, hexID, suffix string) string {
		return filepath.Join(dir, hexID[:2], hexID+"-"+suffix)
	}

	func subkey(parent []byte, desc string) []byte {
		h := sha256.New()
		h.Write([]byte("subkey:"))
		h.Write(parent)
		h.Write([]byte(desc))
		return h.Sum(nil)
	}

	func readEntry(dir, hexID string) (out []byte, hexOut string, size int64, tm time.Time, raw []byte, outPath string, ok bool) {
		b, err := os.ReadFile(entryPath(dir, hexID, "a"))
		if err != nil || len(b) != entrySize || b[entrySize-1] != '\n' {
			return nil, "", 0, time.Time{}, nil, "", false
		}
		f := strings.Fields(string(b))
		if len(f) != 5 || f[0] != "v1" || f[1] != hexID {
			return nil, "", 0, time.Time{}, nil, "", false
		}
		hexOut = f[2]
		out, err = hex.DecodeString(hexOut)
		if err != nil || len(out) != hashSize {
			return nil, "", 0, time.Time{}, nil, "", false
		}
		size, err = strconv.ParseInt(f[3], 10, 64)
		if err != nil || size < 0 {
			return nil, "", 0, time.Time{}, nil, "", false
		}
		ns, err := strconv.ParseInt(f[4], 10, 64)
		if err != nil || ns < 0 {
			return nil, "", 0, time.Time{}, nil, "", false
		}
		outPath = entryPath(dir, hexOut, "d")
		info, err := os.Stat(outPath)
		if err != nil || info.IsDir() || info.Size() != size {
			return nil, "", 0, time.Time{}, nil, "", false
		}
		return out, hexOut, size, time.Unix(0, ns), b, outPath, true
	}

	func writeAtomic(dst string, data []byte) error {
		f, err := os.CreateTemp(filepath.Dir(dst), ".p*")
		if err != nil {
			return err
		}
		tmp := f.Name()
		_, err = f.Write(data)
		if err == nil {
			err = f.Chmod(0o666)
		}
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			os.Remove(tmp)
			return err
		}
		return os.Rename(tmp, dst)
	}

	func copyOutput(src, dst string, size int64) error {
		if info, err := os.Stat(dst); err == nil && !info.IsDir() && info.Size() == size {
			return nil
		}
		in, err := os.Open(src)
		if err != nil {
			return err
		}
		defer in.Close()
		f, err := os.CreateTemp(filepath.Dir(dst), ".p*")
		if err != nil {
			return err
		}
		tmp := f.Name()
		n, err := io.Copy(f, in)
		if err == nil && n != size {
			err = io.ErrShortWrite
		}
		if err == nil {
			err = f.Chmod(0o666)
		}
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			os.Remove(tmp)
			return err
		}
		return os.Rename(tmp, dst)
	}

	func materializeOne(upstreamDir, localDir, hexID string) (out []byte, size int64, tm time.Time, localOutPath string, ok bool, err error) {
		if out, _, size, tm, _, outPath, ok := readEntry(localDir, hexID); ok {
			return out, size, tm, outPath, true, nil
		}
		out, hexOut, size, tm, raw, upOutPath, ok := readEntry(upstreamDir, hexID)
		if !ok {
			return nil, 0, time.Time{}, "", false, nil
		}
		localOutPath = entryPath(localDir, hexOut, "d")
		if err := copyOutput(upOutPath, localOutPath, size); err != nil {
			return nil, 0, time.Time{}, "", false, err
		}
		if err := writeAtomic(entryPath(localDir, hexID, "a"), raw); err != nil {
			return nil, 0, time.Time{}, "", false, err
		}
		return out, size, tm, localOutPath, true, nil
	}

	func materializeSubkeys(upstreamDir, localDir string, actionID []byte) error {
		for _, desc := range []string{"stdout", "link-stdout", "_cgo_install.h"} {
			sk := hex.EncodeToString(subkey(actionID, desc))
			if _, _, _, _, _, err := materializeOne(upstreamDir, localDir, sk); err != nil {
				return err
			}
		}
		sfKey := hex.EncodeToString(subkey(actionID, "srcfiles"))
		_, _, _, sfPath, ok, err := materializeOne(upstreamDir, localDir, sfKey)
		if err != nil || !ok {
			return err
		}
		list, err := os.ReadFile(sfPath)
		if err != nil {
			return err
		}
		for name := range strings.SplitSeq(string(list), "\n") {
			if name != "" && !strings.HasPrefix(name, "./") {
				sk := hex.EncodeToString(subkey(actionID, name))
				if _, _, _, _, _, err := materializeOne(upstreamDir, localDir, sk); err != nil {
					return err
				}
			}
		}
		return nil
	}

	func storeEntry(dir, hexID, hexOut string, rawEntry, body []byte) (string, error) {
		outPath := entryPath(dir, hexOut, "d")
		if info, err := os.Stat(outPath); err != nil || info.IsDir() || info.Size() != int64(len(body)) {
			if err := writeAtomic(outPath, body); err != nil {
				return "", err
			}
		}
		if err := writeAtomic(entryPath(dir, hexID, "a"), rawEntry); err != nil {
			return "", err
		}
		return outPath, nil
	}

	func main() {
		localDir := os.Getenv("GOCACHE")
		if localDir == "" || localDir == "off" {
			fmt.Fprintln(os.Stderr, "gocacheprog: GOCACHE must be set")
			os.Exit(1)
		}
		upstreamDir := "\#(_buildCacheMount.target)"
		if len(os.Args) > 1 && os.Args[1] != "" {
			upstreamDir = os.Args[1]
		}
		if err := initCacheDir(upstreamDir, false); err != nil {
			fmt.Fprintf(os.Stderr, "gocacheprog: init upstream %s: %v\n", upstreamDir, err)
			os.Exit(1)
		}
		if err := initCacheDir(localDir, true); err != nil {
			fmt.Fprintf(os.Stderr, "gocacheprog: init local %s: %v\n", localDir, err)
			os.Exit(1)
		}

		bw := bufio.NewWriter(os.Stdout)
		enc := json.NewEncoder(bw)
		send := func(res response) {
			if err := enc.Encode(res); err != nil {
				os.Exit(1)
			}
			if err := bw.Flush(); err != nil {
				os.Exit(1)
			}
		}

		send(response{ID: 0, KnownCommands: []string{"get", "put", "close"}})

		dec := json.NewDecoder(bufio.NewReader(os.Stdin))
		for {
			var req request
			if err := dec.Decode(&req); err != nil {
				if err == io.EOF {
					return
				}
				fmt.Fprintf(os.Stderr, "gocacheprog: decode req: %v\n", err)
				os.Exit(1)
			}
			switch req.Command {
			case "get":
				hexID := hex.EncodeToString(req.ActionID)
				out, size, tm, localOutPath, ok, err := materializeOne(upstreamDir, localDir, hexID)
				if err != nil {
					send(response{ID: req.ID, Err: err.Error()})
					continue
				}
				if ok {
					if err := materializeSubkeys(upstreamDir, localDir, req.ActionID); err != nil {
						send(response{ID: req.ID, Err: err.Error()})
						continue
					}
					send(response{ID: req.ID, OutputID: out, Size: size, Time: &tm, DiskPath: localOutPath})
					continue
				}
				send(response{ID: req.ID, Miss: true})

			case "put":
				var body []byte
				if req.BodySize > 0 {
					if err := dec.Decode(&body); err != nil {
						send(response{ID: req.ID, Err: err.Error()})
						continue
					}
				}
				if int64(len(body)) != req.BodySize {
					send(response{ID: req.ID, Err: fmt.Sprintf("body size mismatch: got %d want %d", len(body), req.BodySize)})
					continue
				}
				hexID := hex.EncodeToString(req.ActionID)
				hexOut := hex.EncodeToString(req.OutputID)
				raw := fmt.Appendf(nil, "v1 %s %s %20d %20d\n", hexID, hexOut, req.BodySize, time.Now().UnixNano())
				if _, err := storeEntry(upstreamDir, hexID, hexOut, raw, body); err != nil {
					send(response{ID: req.ID, Err: err.Error()})
					continue
				}
				localOutPath, err := storeEntry(localDir, hexID, hexOut, raw, body)
				if err != nil {
					send(response{ID: req.ID, Err: err.Error()})
					continue
				}
				send(response{ID: req.ID, DiskPath: localOutPath})

			case "close":
				send(response{ID: req.ID})
				return

			default:
				send(response{ID: req.ID, Err: "unknown command: " + req.Command})
			}
		}
	}
	"""#

_goBuildCachePreambleLine: #"""
	RUN <<'GOCACHEPROG'
	set -eu
	mkdir -p /root/.config/go "$PWD/\#(buildCacheDir)"
	printf '*\n' > "$PWD/\#(buildCacheDir)/.gitignore"
	printf 'GOCACHE=%s/\#(buildCacheDir)\nGOCACHEPROG=/root/.config/go/gocacheprog\n' "$PWD" >> /root/.config/go/env
	cat <<'EOF' > /root/.config/go/go.mod
	module gocacheprog

	go 1.24
	EOF
	cat <<'EOF' > /root/.config/go/gocacheprog.go
	\#(_goCacheProgSource)
	EOF
	cat <<'EOF' > /root/.config/go/gocacheprog
	#!/bin/sh
	set -eu
	if [ ! -x /root/.config/go/gocacheprog.bin ]; then
		(unset GOOS GOARCH GOARM GOAMD64 GO386 GOARM64 && cd /root/.config/go && GOENV=off CGO_ENABLED=0 GOCACHE=\#(_buildCacheMount.target) GOCACHEPROG= GOFLAGS= GOWORK=off go build -o "/root/.config/go/gocacheprog.bin.$$" gocacheprog.go)
		mv -f "/root/.config/go/gocacheprog.bin.$$" /root/.config/go/gocacheprog.bin
	fi
	exec /root/.config/go/gocacheprog.bin "$@"
	EOF
	chmod +x /root/.config/go/gocacheprog
	GOCACHEPROG
	"""#

_goBuildCacheEpilogueLine: "RUN sed -i '/^GOCACHEPROG=/d' /root/.config/go/env && rm -f /root/.config/go/gocacheprog /root/.config/go/gocacheprog.bin /root/.config/go/gocacheprog.go /root/.config/go/go.mod"

// bakeBuildCache — opt-in GOCACHE layer materialization for two-phase
// (`build` -> `run`) integrate targets where `docker compose up` runs `go test`
// without BuildKit's `--mount=type=cache`. Off by default so binary-only
// services do not pay the layer size. Pre-warms test and vet archives via
// `go test -exec true ./...` (without running tests or caching testlogs) and
// persists `GOCACHE=$PWD/.gobuildcache` in `/root/.config/go/env` so downstream
// `FROM :build` stages inherit the warm closure automatically.
bakeBuildCache: {
	srcs: defaultExclude: "go-tests": null
	cmd: "test-compile": {
		priority: 1
		do:       *"go test -exec true ./..." | string
		dockerfile: mounts: [_buildCacheMount]
	}
	dockerfile: {
		defaultPreamble: "go-buildcache": {
			priority: 1
			line:     _goBuildCachePreambleLine
		}
		epilogue: *[_goBuildCacheEpilogueLine] | [...string]
	}
}

// modDownload — the root module's closure as a real image layer (the
// `deps` target), reachable by runtime containers and cold builders.
// Rides the setup chain, so monorepo-wide setup churn re-keys it; the
// warm mount re-materializes without network. go.sum pins every artifact
// → digest-stable. Emits the closure at depsDir.
modDownload: _twoPhase & {
	_c:    ""
	_prio: -1
	srcs: defaultGlobs: {
		"go-mod": *{glob: "go.mod"} | null
		"go-sum": *{glob: "go.sum"} | null
	}
	dockerfile: defaultPreamble: _goEnvPreamble
	outs: globs:                 ["\(depsDir)/**/*"]
}

// #build — `go build`, with optional `bakeBuildCache` (OCI-layer GOCACHE).
// Manifests are compile inputs, so they key this stage directly; the closure
// itself arrives from the `:deps:outs` view. Excludes `**/*_test.go` by
// default so test-only edits do not invalidate build; `**/testdata/**` stays
// included because production packages may import fixtures from testdata.
_bakeBuildCache: bakeBuildCache

#build: {
	let _bake = bakeBuildCache
	bakeBuildCache: *false | bool
	out: {
		// go compiles more than .go: a package can implement a go declaration in
		// assembly, and a cgo package carries c and h beside it. Leaving them out
		// builds on a host that has them on disk while keying the target without
		// them, so the miss only surfaces in a container.
		srcs: {
			defaultGlobs: {
				"go-src": *{glob: "**/*.go"} | null
				"go-asm": *{glob: "**/*.[sS]"} | null
				"go-c":   *{glob: "**/*.c"} | null
				"go-h":   *{glob: "**/*.h"} | null
				"go-mod": *{glob: "go.mod"} | null
				"go-sum": *{glob: "go.sum"} | null
				...
			}
			defaultExclude: {
				"go-tests": *{glob: "**/*_test.go"} | null
				...
			}
			...
		}
		cmd: {
			"builtin": {
				do: *"go build" | string
				dockerfile: {
					mounts: [_buildCacheMount]
					...
				}
				...
			}
			...
		}
		dockerfile: {
			defaultPreamble: {
				_goEnvPreamble
				...
			}
			...
		}
		if _bake {
			_bakeBuildCache
		}
		...
	}
}

build: (#build).out

// compileTests — standalone `go test -exec true ./...` companion fragment
// for multi-shard `integrate` topologies (pre-warms test/vet archives once
// before parallel shards start, without polluting `:build` with `*_test.go`).
compileTests: {
	srcs: defaultGlobs: {
		"go-test":     *{glob: "**/*_test.go"} | null
		"go-testdata": *{glob: "**/testdata/**"} | null
	}
	cmd: "builtin": {
		do: *"go test -exec true ./..." | string
		dockerfile: mounts: [_buildCacheMount]
	}
	dockerfile: defaultPreamble: _goEnvPreamble
}

// test — `go test ./...`. it/ is its own module, so the walk never
// descends into it.
test: {
	// `**/testdata/**`: a project is a module and its fixtures sit beside
	// each package, not at the module root. The shallow glob staged none of
	// them, and only a container notices — on a host the files are there
	// whether or not the target declares them.
	srcs: defaultGlobs: {
		"go-test":     *{glob: "**/*_test.go"} | null
		"go-testdata": *{glob: "**/testdata/**"} | null
	}
	cmd: "builtin": {
		do: *"go test ./..." | string
		dockerfile: mounts: [_buildCacheMount]
	}
}

// integrationTest — `go -C it test ./...`. it/ is its own module (nested
// go.mod): units stay hermetic (no flags/tags) and the daemon-needing
// tree (testcontainers) lives in it/go.mod, off the service's graph. The
// stage inherits build's GOMODCACHE=.gomodcache (service closure only),
// so it two-phases the it/ closure before the tests run.
integrationTest: _twoPhase & {
	_c:    "-C it "
	_prio: -2
	srcs: defaultGlobs: {
		"go-it": *{glob: "it/**/*"} | null
	}
	cmd: "builtin": {
		do: *"go -C it test ./..." | string
		dockerfile: mounts: [_buildCacheMount]
	}
}

vet: {
	srcs: defaultGlobs: {
		"go-test":     *{glob: "**/*_test.go"} | null
		"go-testdata": *{glob: "**/testdata/**"} | null
	}
	cmd: "builtin": do: *"go vet ./..." | string
}

run: cmd: "builtin": do: *"go run ." | string
