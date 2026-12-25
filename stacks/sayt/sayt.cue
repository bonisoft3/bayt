// stacks/sayt — sayt's verb conventions, expressed as a bayt stack.
//
// bayt is target-vocabulary-agnostic: a #project is a map of named
// targets with deps, srcs, outs, and output blocks. Sayt imposes
// the convention that projects expose ten canonical verbs (setup,
// doctor, build, test, launch, integrate, release, verify,
// generate, lint) with a fixed dep DAG and a few output-shape
// agreements.
//
// Sayt lives under bayt/stacks/ alongside the toolchain concept
// libraries (gradle, pnpm, mise) — it's "just another stack" from
// bayt's perspective. The sayt RUNTIME (plugins/sayt/, the nushell
// scripts and config.cue) doesn't depend on bayt at all; the
// runtime invokes generate.nu via .say.yaml's `generate`
// rulemap, and that's the only point where the two layers meet.
//
// This file exports two things:
//
//   1. The 10 verb fragments (sayt.setup, sayt.build, ...). Plain
//      struct values that project bayt.cue files unify into their
//      target map alongside toolchain-concept fragments from other
//      stacks. Sayt-side fields only — NO toolchain assumptions.
//
//   2. The standard sayt-verb mappings for common toolchain combos:
//      sayt.gradle, sayt.pnpm, sayt.npm, sayt.pnpmWorkspace. These are
//      complete bayt.#project shapes that wire the 10 verbs to a
//      specific toolchain stack — useful for projects that follow
//      the standard mapping. Projects with atypical mappings
//      compose the verb fragments + concept fragments directly.
//
// Usage — atypical project (composes concepts directly):
//
//   package my_service
//   import (
//       bayt "github.com/bonisoft3/bayt/core:bayt"
//       sayt "github.com/bonisoft3/bayt/stacks/sayt"
//       mise "github.com/bonisoft3/bayt/stacks/mise"
//   )
//
//   _proj: bayt.#project & {
//       dir: "services/my-service"
//       targets: {
//           "setup":   sayt.setup   & Mise.install
//           "build":   sayt.build   & Mise.exec & {cmd: do: "go build"}
//           ...
//       }
//   }
//
// Usage — standard-mapping project:
//
//   package my_service
//   import sayt "github.com/bonisoft3/bayt/stacks/sayt"
//
//   _proj: sayt.gradle & {
//       dir: "services/my-service"
//       targets: "release": skaffold: image: "gcr.io/proj/my-service"
//   }
package sayt

import (
	"list"
	"strings"

	"github.com/bonisoft3/bayt/core:bayt"
	// Capitalized aliases for the toolchain-stack imports so the
	// lowercase `gradle:` / `pnpm:` umbrella exports below don't
	// shadow them.
	Cargo "github.com/bonisoft3/bayt/stacks/cargo"
	Go "github.com/bonisoft3/bayt/stacks/go"
	Gradle "github.com/bonisoft3/bayt/stacks/gradle"
	Mise "github.com/bonisoft3/bayt/stacks/mise"
	Npm "github.com/bonisoft3/bayt/stacks/npm"
	Pnpm "github.com/bonisoft3/bayt/stacks/pnpm"
	Uv "github.com/bonisoft3/bayt/stacks/uv"
)

tools: taskTools: sayt: "sayt/sayt.nu"

// setup — toolchain install. Runs once when .mise.lock changes.
// `dockerfile: {}` so setup gets its own Dockerfile stage when srcs
// are declared — downstream targets inherit setup's installed
// toolchain via FROM-chain or COPY --from=<project>-setup.
setup: {
	deps: *[] | [...string]
	taskfile: run: "when_changed"
	dockerfile: {}
}

// doctor — environment check. No outputs, runs on demand.
doctor: {
	deps: *[] | [...string]
	taskfile: run: "always"
	vscode: group: kind: "none"
}

// build — primary artifact producer. Toolchain stack supplies the
// command and srcs. `sayt build` reaches the same cmd through the
// builtin engine (build.nu → vtr → tasks.json, OS-aware); the vscode
// emission is the sayt-facing artifact. `activate: string` is a hard
// requirement: a build/test target without an activate convention
// should fail generation rather than emit tasks that resolve tools
// off bare PATH.
// `deps` defaults through `_depsDefault` rather than carrying its own
// disjunction default directly. A stack that needs a wider default
// raises `_depsDefault`; unifying a second default onto `deps` itself
// would leave the disjunction with none and fail on concreteness.
build: {
	_depsDefault: *[":setup"] | [...string]
	deps:         *_depsDefault | [...string]
	taskfile:     {}
	dockerfile:   {}
	vscode: group: {kind: "build", isDefault: true}
	activate: string
}

// test — unit tests. Convention: produce JUnit-style XML at the
// stack's chosen path (gradle: build/test-results/...; pnpm:
// test-results/...). Toolchain stack sets outs.globs accordingly.
test: {
	deps:     *[":build"] | [...string]
	taskfile: {}
	vscode: group: {kind: "test", isDefault: true}
	activate: string
}

// launch — dev-loop container. HMR-enabled where the toolchain
// supports it (compose develop.watch).
//
// deps default `:build` (the whole tree): a FROM-chaining launch inherits
// it and emits no COPY; a fresh-base launch that runs the app from the
// source tree needs it in full, so it must not narrow to `:build:outs`.
launch: {
	deps: *[":build"] | [...string]
	compose: up: true
	dockerfile: {}
	// bayt-dev profile auto-fires on `skaffold dev`. Projects opt
	// into cluster-side dev by including .bayt/skaffold.launch.yaml
	// from their own <project>/skaffold.yaml. Image identity lives
	// in the project's bayt.cue (project-local concern); the stack
	// just seeds the activation rule + dockerfile path that all
	// launch targets share.
	//
	// tagPolicy.gitCommit.variant: AbbrevCommitSha sidesteps
	// skaffold's default Tags variant, which uses `git describe
	// --tags` and on a monorepo with prefixed tags (`<dir>/vX`) returns
	// a slash-containing tag. Skaffold then normalizes `/` to `_` and
	// warns about the substitution. AbbrevCommitSha (7-char commit
	// hash) is deterministic, monorepo-tag-agnostic, and fine for
	// dev-loop image tags.
	skaffold: profiles: "bayt-dev": {
		activation: [{command: "dev"}]
		build: {
			artifact: docker: dockerfile:  ".bayt/Dockerfile.launch"
			tagPolicy: gitCommit: variant: "AbbrevCommitSha"
		}
	}
}

// integrate — docker-compose integration tests. taskfile: {} so
// bayt can emit Taskfile.integrate.yaml — needed when projects opt
// into bayt.incremental for the in-container task chain to short-
// circuit on stamps.
//
// No `dockerfile.secrets` default: with the compose-spec map shape,
// keys accumulate under unification so a stack-level default would
// be unremovable by consumers. Projects that need build-time
// secrets declare them explicitly per-target.
integrate: bayt.cache.defaultNone & {
	deps:     *[":build"] | [...string]
	taskfile: {}
	compose:  {up: true, manual: true}
}

// release — shippable image. Bake produces the registry-bound image;
// skaffold's bayt-{build,run} profiles wrap it for skaffold's two
// release-adjacent CLI commands:
//
//   bayt-build — auto-fires on `skaffold build`. Used by goreleaser's
//                hooks (verify pass with --push=false, then publish
//                with default push). No deploy semantics — just the
//                image build pipeline.
//   bayt-run   — auto-fires on `skaffold run`. Same artifact, plus
//                manifests + test/verify hooks for cluster-side
//                deploy. Forward-looking: production deploys still
//                go through Crossplane today, so projects that don't
//                use `skaffold run` opt out via `bayt-run: null`.
//
// Projects share build artifact configs between the two via a hidden
// `_releaseBuild:` field on the target.
release: {
	// deps default `:build`: a FROM-chaining release inherits it (no COPY);
	// a release on a fresh packaging base that COPYs from build must narrow
	// to `:build:outs`, else it bulk-ships the source tree into the image.
	deps:       *[":build"] | [...string]
	dockerfile: {}
	// Each profile is `*(struct) | null` so projects can opt out via
	// `skaffold: profiles: "<name>": null`. Without the disjunction
	// default, a project's null would clash with the struct
	// activation rule and fail unification.
	//
	// tagPolicy.gitCommit.variant: AbbrevCommitSha for the same
	// monorepo-tag reason bayt-dev avoids it (see launch above).
	// goreleaser-driven releases override it with an explicit
	// `--tag={{ .Version }}`; this just covers the manual `skaffold
	// build` verification path.
	skaffold: profiles: {
		"bayt-build": *{
			activation: [{command: "build"}]
			build: tagPolicy: gitCommit: variant: "AbbrevCommitSha"
		} | null
		"bayt-run": *{
			activation: [{command: "run"}]
			build: tagPolicy: gitCommit: variant: "AbbrevCommitSha"
		} | null
	}
	// Empty here; a project sets `bake: image: "<registry ref>"` to opt this
	// release into the bake.hcl build recipe (gen_bake).
	bake: {}
}

// verify — e2e + load + screenshot tests, run in preview (k8s).
verify: {
	deps: *[":release"] | [...string]
	outs: globs: ["build/verify-results/**/*"]
	taskfile: {}
}

// generate — regenerate config-derived files; outputs committed.
// Standalone host task, never a dep: config inputs (bayt.cue) stay
// out of image layers, so in-container regeneration cannot exist.
// srcs live off the fragment — sayt.generate also bases custom
// generate-shaped targets with their own srcs (xproto's descriptor).
generate: {
	deps:     *[] | [...string]
	taskfile: {}
}

// Config inputs of the rulemap verbs — bayt.cue plus every form
// load-config reads (.say.{cue,yaml,yml,json,toml,nu}, listed out:
// git pathspecs have no brace expansion). Bracket-glob: each optional.
configSrcs: srcs: globs: [
	"[b]ayt.cue",
	"[.]say.cue",
	"[.]say.yaml",
	"[.]say.yml",
	"[.]say.json",
	"[.]say.toml",
	"[.]say.nu",
]

// lint — static checks. Always runs (no cache); fast enough that
// short-circuiting doesn't pay.
lint: {
	deps: *[] | [...string]
	taskfile: run: "always"
}

// ci — the bkid entry: sayt.inject's docker bridge plumbing and a
// bake-then-compose-up RUN body, in bayt's bkid image. Leaf projects supply
// `deps:` (source closure / scaffolding refs); override cmd.builtin.do for
// non-default flags. Its manifest's source closure is also what a CI run
// stamp hashes.
//
// Two-step shape:
//   1. Flatten the closure, walk `bayt`'s transitive runtime deps
//      (`depends_on`, `volumes_from`, `network_mode: service:<name>`), and
//      bake+load only those buildable services (`--load`, so context-only
//      stages stay cacheonly). `depot bake` runs when DEPOT_TOKEN is set.
//   2. `compose up bayt --no-build` runs the loaded stack.
ci: {
	inject
	project:  string
	activate: ""
	// The closure this runner brings up (.bayt/compose.<#closure>.closure.yaml)
	// and the check it is, which names the inner stack
	// `${BKID_PROJECT}_<#check>`. Definitions, so a consumer's package can
	// set them on a closed #target.
	#closure: *"integrate" | string
	#check:   *#closure | string
	let _proj = project
	let _closure = #closure
	let _check = #check

	// Sources reach this stage only through a `:srcs` dep: the per-run values
	// (image tag, cache scope, docker host) arrive as secrets, which buildkit
	// keeps out of cache keys. Without one, the RUN layer's key holds no source
	// content, so a warm cache replays it and reports success without running.
	// Anchored on the view segment, so a plain ref to a target whose name merely
	// ends in `srcs` doesn't satisfy it.
	deps: list.MatchN(>=1, =~"^[^:]*:[^:]+:srcs$")
	// Per suite: scaffolding whose sources are absent reopens that hole one
	// suite at a time. Membership normalizes the project segment the way
	// #qualifyRef does, so `:X:srcs` and `<project>:X:srcs` count as one ref;
	// the key is the sibling to add, spelled like the dep that wants it.
	_pairedSrcs: {
		let _ref = {
			for d in deps {
				let _p = strings.Split(d, ":")
				(d): {
					view: [if len(_p) >= 3 {_p[2]}, ""][0]
					qual: "\([if _p[0] == "" {_proj}, _p[0]][0]):\(_p[1])"
					sib:  "\(_p[0]):\(_p[1]):srcs"
				}
			}
		}
		let _have = [for d in deps if _ref[d].view == "srcs" {_ref[d].qual}]
		for d in deps if _ref[d].view == "bayt" {
			(_ref[d].sib): list.Contains(_have, _ref[d].qual) & true
		}
	}
	cmd: "builtin": {
		shell: "sh"
		// Pin the frontend via the `# syntax=` headline, not BUILDKIT_SYNTAX. On depot, that var
		// (env or build.args) is dropped on timeouts and the embedded fallback can't be disabled,
		// so it parses with the built-in frontend, which lacks COPY --parents → `unknown flag:
		// parents`. The `# syntax` directive lives in file content, so it survives. On regular
		// buildkit fallback IS disablable, but a non-embedded parser crashes under enough parallel
		// parsers — so inject the headline ONLY when $BUILDKIT_SYNTAX is set (sayt/depot pins it;
		// unset elsewhere keeps the crash-free embedded parser, which already supports --parents).
		// Per-file -exec (not {} +): busybox sed -i doesn't reset line numbers across files.
		// A build/run split never runs here: its build phase is a host `depot
		// bake` and its run phase a host `compose up` (sayt/depot).
		// The compose entry point is the closure file, NOT the user root: the
		// closure is the exact fragment set the layer carries (federation and
		// hand roots need not exist in-layer), and its inline `bayt` alias
		// (gen_compose's closure emitter) is ungated at scale 1. Every compose
		// invocation passes `--profile '*'` to materialize all profiles.
		// `docker buildx bake --load --print` rewrites `service:X` contexts to
		// `target:X` and marks only the runtime services `type=docker`, leaving
		// context-only stages cacheonly under both `depot bake` and `buildx
		// bake`; `up --no-build` then avoids a second local build pass that
		// would bypass Depot and export build-only contexts into dockerd.
		// The inner stack is torn down before (a crashed run's leftovers) and
		// after the up, whatever its verdict, under its own project name.
		let _do = #"""
			set -e
			if [ -n "$BUILDKIT_SYNTAX" ]; then
			  # depot frontend-pin workaround (full rationale in stacks/sayt/sayt.cue)
			  find /monorepo -path '*/.bayt/Dockerfile.*' -type f -exec sed -i "1i # syntax=$BUILDKIT_SYNTAX" {} \;
			fi
			[ -n "$BKID_PROJECT" ] || { echo "bkid: BKID_PROJECT is unset; sayt integrate names the inner stack" >&2; exit 1; }
			p="${BKID_PROJECT}_\#(_check)"
			f=.bayt/compose.\#(_closure).closure.yaml
			[ -n "$DEPOT_TOKEN" ] && bake="depot bake --project $DEPOT_PROJECT_ID" || bake="docker buildx bake"
			tmp=$(mktemp -d)
			trap 'rm -rf "$tmp"' EXIT
			docker compose -p "$p" --profile '*' -f "$f" config > "$tmp/compose.yaml"
			rt=$(awk '
			  /^ *(#|$)/ { next }
			  /^[^ ]/ {
			    sec = $1; sub(/:$/, "", sec); svc = ""; subsec = ""
			    if (sec == "name" && NF >= 2) { proj = $2; gsub(/^["\047]|["\047]$/, "", proj) }
			    next
			  }
			  sec == "services" && /^  [^ ]/ { svc = $1; sub(/:$/, "", svc); gsub(/^["\047]|["\047]$/, "", svc); subsec = ""; next }
			  sec == "services" && svc != "" && /^    [^ ]/ {
			    subsec = $1; sub(/:$/, "", subsec)
			    if (subsec == "build") b[svc] = 1
			    if (subsec == "image" && NF >= 2) {
			      v = $2; gsub(/^["\047]|["\047]$/, "", v)
			      if (v != "") img[svc] = 1
			    }
			    if (subsec == "network_mode" && NF >= 2) {
			      nm = $2; gsub(/^["\047]|["\047]$/, "", nm)
			      if (sub(/^service:/, "", nm)) d[svc] = d[svc] " " nm
			    }
			    next
			  }
			  sec == "services" && svc != "" && subsec == "depends_on" && /^      [^ ]/ {
			    dep = ($1 == "-" ? $2 : $1); sub(/:$/, "", dep); gsub(/^["\047]|["\047]$/, "", dep)
			    if (dep != "") d[svc] = d[svc] " " dep
			    next
			  }
			  sec == "services" && svc != "" && subsec == "volumes_from" && /^      - / {
			    dep = $2; gsub(/^["\047]|["\047]$/, "", dep)
			    if (dep != "" && dep !~ /^container:/) { sub(/:.*$/, "", dep); d[svc] = d[svc] " " dep }
			    next
			  }
			  END {
			    q[1] = "bayt"; seen["bayt"] = 1; h = 1; n = 1
			    while (h <= n) {
			      c = q[h++]
			      if (b[c]) {
			        if (!img[c] && proj == "") { print "bkid: compose config missing name for imageless service " c > "/dev/stderr"; exit 1 }
			        print (img[c] ? c : c " " proj "-" c)
			      }
			      m = split(d[c], a, " ")
			      for (i = 1; i <= m; i++) if (a[i] != "" && !seen[a[i]]) { seen[a[i]] = 1; q[++n] = a[i] }
			    }
			  }
			' "$tmp/compose.yaml")
			t=""
			set --
			while read -r s tag; do
			  [ -n "$s" ] || continue
			  t="$t $s"
			  [ -n "$tag" ] && set -- "$@" --set "$s.tags=$tag"
			done <<EOF
			$rt
			EOF
			if [ -n "$t" ]; then
			  docker buildx bake --allow=fs.read=/monorepo -f - --load "$@" --print $t < "$tmp/compose.yaml" > "$tmp/plan.json"
			  $bake -f - ${SAYT_NO_CACHE:+--no-cache --set "*.cache-from=" --set "*.cache-to="} ${SAYT_NO_CACHE_FROM:+--set "*.cache-from="} ${SAYT_NO_CACHE_TO:+--set "*.cache-to="} $t < "$tmp/plan.json"
			fi
			docker compose -p "$p" --profile '*' -f "$f" down -v --timeout 0 --remove-orphans
			s=0
			docker compose -p "$p" --profile '*' -f "$f" up bayt --no-build --abort-on-container-failure --exit-code-from bayt --remove-orphans --attach-dependencies || s=$?
			docker compose -p "$p" --profile '*' -f "$f" down -v --timeout 0 --remove-orphans
			exit "$s"
			"""#
		do: *_do | string
	}
	dockerfile: bayt.bkid
}

// =============================================================================
// Standard sayt-verb mappings — bayt.#project shapes that wire the
// verb fragments above to a specific toolchain stack.
//
// Use the umbrella matching your toolchain combo for the standard
// 5-line project setup. Compose verb + concept fragments directly
// when the standard mapping doesn't fit.
// =============================================================================

// sayt.gradle — pure-gradle project using mise as the toolchain
// executor. Project-local sources only — composite-build root files
// (root build.gradle.kts / settings.gradle.kts / gradle.properties /
// gradle/libs.versions.toml) belong to a separate workspace-root
// project that consumers wire in via `setup.deps:`.
gradle: bayt.#project & tools & {
	activate: *"mise x --" | string

	// Each target value is wrapped `*(...) | null` so a consuming
	// project can opt out by writing `targets: "<verb>": null` (e.g.
	// libraries that aren't deployed standalone null out release).
	// Without the disjunction default, the user's `null` would
	// conflict with the inherited concrete struct.
	targets: {
		"setup": *(Mise.install & {
			// Lift mise's manifest files (`.mise.toml`, `mise.lock`) into
			// target.srcs so the `:setup:srcs` / `:build:srcs` synthetic
			// scratch images include them. _srcs walks target.srcs only,
			// so without this any downstream consumer COPYing :build:srcs
			// runs `mise install` blind and resolves the wrong toolchain.
			srcs: globs: list.Concat([Gradle.setupSrcs.globs, Mise.installFiles.globs])
			// Outs unions target.srcs + mise's installFiles (the
			// effective set the stage stages) so cross-project
			// consumers depending on `:setup` get every file mise
			// install needed plus everything gradle build will. Stamp
			// piggybacks for the fingerprint Merkle short-circuit.
			// Whole-tree `**/*` here would balloon BuildKit's per-COPY
			// cache key.
			outs: globs: list.Concat([Gradle.setupSrcs.globs, Mise.installFiles.globs, [".task/bayt/setup.hash"]])
			taskfile: setup.taskfile
			deps:     setup.deps
			// Image preset is a per-target choice. Leaf setups compose
			// `bayt.nubox` explicitly; chained setups set `dockerfile:
			// from: ref: ...` and inherit the preset via FROM.
		}) | null
		"doctor": *(doctor & Mise.doctor) | null
		// Non-verb deps target, opt-in (default null): materializes the
		// wrapper dist + RO dep cache as layers on the setup chain
		// (Gradle.depsResolve). An adopting project writes
		// `"deps": {deps: [<its included builds>]}` and flips its
		// build's `dockerfile.from.ref` to ":deps" so the layers (and
		// the GRADLE_RO_DEP_CACHE env) ride the FROM chain. Default
		// stays null until the library projects wire their composite
		// includes.
		"deps": *null | (Gradle.depsResolve & Mise.exec & {
			deps: *[] | [...string]
			taskfile: run: "when_changed"
			dockerfile: from: ref: ":setup"
		})
		// build defaults to bayt.incremental so the Dockerfile RUN
		// invokes `task build:build`, which walks :setup:setup inside
		// the stage and installs the toolchain fresh via mise. Without
		// this, cross-stage COPY brings the workdir but not
		// /root/.local/share/mise/ where mise put the tools — direct
		// `mise x -- ./gradlew assemble` would then fail to find java.
		// Consumers can opt out with `dockerfile: incremental: false`.
		// from.ref is a default: deps-adopting projects flip it to
		// ":deps" so the RO cache + wrapper layers ride the chain.
		"build": *(build & Mise.exec & Gradle.assemble & bayt.incremental & {
			dockerfile: from: ref: *":setup" | string
		}) | null
		"test":   *(test & Mise.exec & Gradle.test) | null
		"launch": *(launch & Mise.exec & Gradle.run) | null
		// integrate defaults `dockerfile.from.ref: ":build"` — the
		// canonical FROM-chain for gradle projects. Brings in the
		// build stage's compiled classes + .task/bayt/build.hash so
		// the in-container task chain short-circuits. Projects that
		// need a different base (e.g. a busybox receipt stage) can
		// override at the project level — CUE unification can add to
		// the existing ref-arm but can't switch arms, so a project
		// wanting `from: name: "busybox"` needs to nullify and rebuild
		// the integrate target rather than just merge.
		//
		// preamble (socat install + docker --help warmup) lives at the
		// project level — bkid is project-specific (only services that
		// hit the docker socket from inside the test). Where a project's
		// `setup` preamble installs it, integrate reaches it via the
		// FROM-chain; no preamble default here.
		"integrate": *(integrate & Mise.exec & Gradle.integrationTest & {
			dockerfile: from: ref: ":build"
		}) | null
		// Release default = JibRelease (FROM-scratch deployable image
		// holding jib's pre-baked layers). The leaf provides the
		// upstream chain (release-artifact runs jibBuildTar via
		// GradleRelease, release-layers extracts the tarball) and the
		// scratch image's ENTRYPOINT/ENV/epilogue COPY.
		//
		// Sibling arm = GradleRelease for non-image gradle releases
		// (publish a JAR, ship a distTar, etc.). The leaf picks the
		// task and outs; bayt just emits a regular RUN-the-task stage.
		// CUE picks the arm by structural fit (JibRelease's
		// `dockerfile.from: null` distinguishes from the GradleRelease
		// arm's gradle cmd + per-task outs).
		"release":  *(release & Mise.exec & Gradle.JibRelease) | (release & Mise.exec & Gradle.GradleRelease) | null
		"verify":   *(verify & Mise.exec & Gradle.check) | null
		"generate": *(generate & configSrcs & {cmd: "builtin": do: *"bayt generate" | string}) | null
		"lint":     *(lint & {cmd: "builtin": do: *"sayt --script rulemap.nu lint" | string}) | null
	}
}

// sayt.go — pure-go project using mise as the toolchain executor,
// plus a non-verb `deps` target that materializes the module closure
// (Go.modDownload) as a layer on the setup chain. Setup churn re-keys
// the layer, and that's fine: the re-run hits the warm cache mount.
// `bakeBuildCache` opts `build` into materializing GOCACHE into
// `.gobuildcache` (OCI layer); `cacheOverlay` opts `build` into the
// shared-mount + cache.nu active-closure overlay (0 bytes in OCI layer).
#go: {
	let _bake = bakeBuildCache
	let _overlay = cacheOverlay
	bakeBuildCache: *false | bool
	cacheOverlay:   *false | bool
	out: bayt.#project & tools & {
		if _bake && _overlay {
			_conflict: error("sayt.#go: bakeBuildCache and cacheOverlay are mutually exclusive")
		}
		activate: *"mise x --" | string
		targets: {
			"setup": *(Mise.install & {
				srcs: globs: Mise.installFiles.globs
				outs: globs: list.Concat([Mise.installFiles.globs, [".task/bayt/setup.hash"]])
				taskfile: setup.taskfile
				deps:     setup.deps
			}) | null
			"doctor": *(doctor & Mise.doctor) | null
			"deps": *(Go.modDownload & Mise.exec & {
				deps: *[] | [...string]
				taskfile: run: "when_changed"
				dockerfile: from: ref: ":setup"
			}) | null
			// Consumers list `deps: [":setup", ":deps:outs", …]` themselves —
			// a second disjunction default here would collide with the build
			// fragment's. The `:outs` view COPYs the closure without a task
			// edge: in-container chains must not re-run the download, and on
			// the host go's native auto-download fills .gomodcache.
			"build": *(build & Mise.exec & (Go.#build & {"bakeBuildCache": _bake, "cacheOverlay": _overlay}).out & bayt.incremental & {
				dockerfile: from: ref: ":setup"
			}) | null
			"test":   *(test & Mise.exec & Go.test) | null
			"launch": *(launch & Mise.exec & Go.run) | null
			"integrate": *(integrate & Mise.exec & Go.integrationTest & {
				dockerfile: from: ref: ":build"
			}) | null
			// release carries no toolchain opinion: go deployables are image
			// shapes the leaf provides (FROM + epilogue COPY of the binary).
			"release":  *(release & Mise.exec) | null
			"verify":   *(verify & Mise.exec & Go.vet) | null
			"generate": *(generate & configSrcs & {cmd: "builtin": do: *"bayt generate" | string}) | null
			"lint":     *(lint & {cmd: "builtin": do: *"sayt --script rulemap.nu lint" | string}) | null
		}
	}
}

go: (#go).out

// sayt.uv — python project on uv, shaped like sayt.go: a non-verb
// `deps` target materializes the locked environment (Uv.sync) as a
// layer on the setup chain. Setup churn re-keys the layer, and that's
// fine — the re-run hits the warm cache mount.
// Layout is a project-level parameter, threaded into the fragments that
// name a directory. A leaf on a different layout writes
// `(sayt.#uv & {srcDir: "app"}).out` rather than restating a glob and a
// command per target and keeping them in agreement.
#uv: {
	srcDir:         *"src" | string
	unitDir:        *"tests/unit" | string
	integrationDir: *"tests/integration" | string
	out: bayt.#project & tools & {
		activate: *"mise x --" | string
		targets: {
			"setup": *(Mise.install & {
				srcs: globs: Mise.installFiles.globs
				outs: globs: list.Concat([Mise.installFiles.globs, [".task/bayt/setup.hash"]])
				taskfile: setup.taskfile
				deps:     setup.deps
			}) | null
			"doctor": *(doctor & Mise.doctor) | null
			"deps": *(Uv.sync & Mise.exec & {
				deps: *[] | [...string]
				taskfile: run: "when_changed"
				dockerfile: from: ref: ":setup"
			}) | null
			// FROM `:deps`, not `:setup`: chaining is the only form that
			// carries the venv with the interpreter its symlinks point at
			// (see Uv.sync). `_depsDefault` raises the same edge on the
			// host, where nothing chains; _u3 guards both.
			"build": *(build & Mise.exec & (Uv.#build & {"srcDir": srcDir}).out & {
				_depsDefault: [":setup", ":deps"]
				dockerfile: from: ref: ":deps"
			}) | null
			"test": *(test & Mise.exec & (Uv.#test & {"srcDir": srcDir, "unitDir": unitDir}).out) | null
			"integrate": *(integrate & Mise.exec & (Uv.#integrationTest & {"integrationDir": integrationDir}).out & {
				dockerfile: from: ref: ":build"
			}) | null
			// launch and release carry no toolchain opinion: a python
			// deployable is an image shape the leaf provides, and python has
			// no conventional entrypoint to default to. `Uv.toolEnv` is
			// explicit here because they compose no fragment carrying it.
			"launch":   *(launch & Mise.exec & {env: Uv.toolEnv}) | null
			"release":  *(release & Mise.exec & {env: Uv.toolEnv}) | null
			"verify":   *(verify & Mise.exec & {env: Uv.toolEnv}) | null
			"generate": *(generate & configSrcs & {cmd: "builtin": do: *"bayt generate" | string}) | null
			"lint":     *(lint & {cmd: "builtin": do: *"sayt --script rulemap.nu lint" | string}) | null
		}
	}
}

// The stock layout, for a project that wants it.
uv: (#uv).out

// sayt.cargo — Rust project on Cargo + mise, shaped like sayt.uv: a
// non-verb `deps` target pre-fetches the locked crate graph (Cargo.fetch)
// into the project's locked registry/git cache mounts (and seeds/publishes
// immutable `.crate` archives through the global `/cargo-crate-store`).
#cargo: {
	srcDir:         *"src" | string
	integrationDir: *"tests" | string
	out: bayt.#project & tools & {
		activate: *"mise x --" | string
		targets: {
			"setup": *(Mise.install & {
				srcs: globs: Mise.installFiles.globs
				outs: globs: list.Concat([Mise.installFiles.globs, [".task/bayt/setup.hash"]])
				taskfile: setup.taskfile
				deps:     setup.deps
			}) | null
			"doctor": *(doctor & Mise.doctor) | null
			"deps": *(Cargo.fetch & Mise.exec & {
				deps: *[] | [...string]
				taskfile: run: "when_changed"
				dockerfile: from: ref: ":setup"
			}) | null
			"build": *(build & Mise.exec & (Cargo.#build & {"srcDir": srcDir}).out & {
				_depsDefault: [":setup", ":deps"]
				dockerfile: from: ref: ":deps"
			}) | null
			"test": *(test & Mise.exec & (Cargo.#test & {"srcDir": srcDir}).out & {
				dockerfile: from: ref: ":build"
			}) | null
			"integrate": *(integrate & Mise.exec & (Cargo.#integrationTest & {"integrationDir": integrationDir}).out & {
				dockerfile: from: ref: ":build"
			}) | null
			"launch":   *(launch & Mise.exec) | null
			"release":  *(release & Mise.exec) | null
			"verify":   *(verify & Mise.exec & Cargo.clippy) | null
			"generate": *(generate & configSrcs & {cmd: "builtin": do: *"bayt generate" | string}) | null
			"lint":     *(lint & {cmd: "builtin": do: *"sayt --script rulemap.nu lint" | string}) | null
		}
	}
}

cargo: (#cargo).out

// sayt.pnpm — per-project Pnpm. Project-local sources only;
// workspace-root files (pnpm-lock.yaml, etc.) belong to a separate
// workspace-root project (see `sayt.pnpmWorkspace`) that consumers
// wire in via `setup.deps: ["workspaceroot:setup"]`.
pnpm: bayt.#project & tools & {
	activate: *"mise x --" | string

	// Each target is `*(...) | null` so consumers can opt out via
	// `targets: "<verb>": null` (see sayt.gradle for the rationale).
	targets: {
		"setup": *(Mise.install & Pnpm.install & {
			// Empty activate so each cmd controls its own prefix:
			// Mise.install runs `mise install` directly (no
			// `mise x --` wrap — `mise install` is mise's own CLI),
			// while pnpm install wraps via `mise x --` to resolve
			// the pnpm binary mise just installed.
			activate: ""
			// target.srcs is empty: mise's files live on its cmd's
			// srcs, pnpm's project package.json on its cmd's srcs.
			// Each cmd's COPY lands just before its RUN so editing
			// package.json doesn't bust the mise-install layer.
			// SHARP_IGNORE_GLOBAL_LIBVIPS=1: sharp 0.32.x (transitively
			// pulled by ipx, nuxt-image, etc.) detects homebrew/apt
			// libvips and tries to rebuild against it, triggering a
			// node-gyp compile that usually fails in dev environments.
			// Forcing the bundled libvips makes prebuild-install pick
			// the napi-v7 binary that works on any modern node.
			env: SHARP_IGNORE_GLOBAL_LIBVIPS: "1"
			// Image preset is a per-target choice. Leaf setups compose
			// `bayt.nubox` explicitly so downstream targets can
			// COPY --from=<project>-setup to inherit the pnpm store +
			// node tools mise installed. Chained setups inherit via FROM.
			taskfile: setup.taskfile
			deps:     setup.deps
			// Deleted node_modules must fail the status skip; pnpm's own
			// store is the cache, `pnpm install` the restore.
			state: globs: ["node_modules"]
		}) | null
		"doctor": *(doctor & Mise.doctor) | null
		"build": *(build & Mise.exec & Pnpm.build & {
			srcs: Pnpm.srcsBuild
			outs: globs: [".output/**/*"]
			// Chain build off setup so the pnpm/node toolchain (in
			// /root/.local/) and .task/bayt/setup.hash flow in via
			// FROM. Avoids re-running `pnpm install` and re-fingerprinting
			// setup inside the build stage's task chain.
			dockerfile: from: ref: ":setup"
		}) | null
		"test": *(test & Mise.exec & Pnpm.test & {
			srcs: Pnpm.srcsTest
			outs: globs: [
				"coverage/**/*",
				"test-results/**/*",
			]
		}) | null
		"launch": *(launch & Mise.exec & Pnpm.dev & {
			// Baseline hmr: sync the whole project tree, rebuild on
			// manifest/lockfile change. Projects refine by setting
			// their own hmr block (granular code/configs/assets/tools
			// /docs) — those defaults are concrete defaults so consumer
			// values fully replace them.
			hmr: {
				code:  *["./"] | [...string]
				tools: *["package.json", "pnpm-lock.yaml"] | [...string]
			}
		}) | null
		"integrate": *(integrate & Mise.exec & Pnpm.testInt & {
			srcs: Pnpm.srcsIntegrate
			// Chain integrate off build (inherits .task/bayt/build.hash
			// + the already-built artifacts via FROM, so the in-container
			// task chain's `::bayt:build` dep short-circuits).
			dockerfile: from: ref: ":build"
		}) | null
		"release": *(release & Mise.exec & {
			// Chain release off build so the artifact (.output/) and
			// node toolchain are present without re-running
			// `pnpm build`. Inherits build's base (nubox), which
			// is larger than ideal for production — projects that want
			// a minimal runtime image (e.g. node:slim + COPY .output)
			// override `dockerfile.from` per-target. Default cmd is
			// `true` (no-op): release is a packaging step whose RUN
			// command varies per service.
			cmd: "builtin": do:    *"true" | string
			dockerfile: from: ref: ":build"
		}) | null
		"verify":   *(verify & Mise.exec & Pnpm.testE2E) | null
		"generate": *(generate & configSrcs & {cmd: "builtin": do: *"bayt generate" | string}) | null
		"lint":     *(lint & {cmd: "builtin": do: *"sayt --script rulemap.nu lint" | string}) | null
	}
}

// sayt.npm — per-project npm, shaped like sayt.pnpm. Where sayt.pnpm
// pins build/test srcs and outs, these are defaults: npm projects are
// mostly standalone vite apps whose layout (dist/, an explicit source
// list) a leaf states once instead of opting out of the verb.
//
// Srcs sit in the framework-side `defaultGlobs`/`defaultExclude`,
// keyed by the glob itself, so a leaf's `globs`/`exclude` add to them
// and a leaf replaces one by nulling its key (`defaultGlobs: "**/*":
// null`). Outs are a default on the whole struct (`*{…} | _`): a leaf's
// `outs.globs` replaces it, its `outs.exclude` adds to it. A default on
// `globs` itself would collide with the schema's `*[]`.
npm: bayt.#project & tools & {
	activate: *"mise x --" | string

	targets: {
		"setup": *(Mise.install & Npm.install & {
			// Empty activate so each cmd controls its own prefix, as in
			// sayt.pnpm: `mise install` bare, npm ci through `mise x --`.
			activate: ""
			taskfile: setup.taskfile
			deps:     setup.deps
			// Deleted node_modules must fail the status skip; npm's
			// cache is the store, `npm ci` the restore.
			state: globs: ["node_modules"]
		}) | null
		"doctor": *(doctor & Mise.doctor) | null
		"build": *(build & Mise.exec & Npm.build & {
			srcs: (_npmSrcs & {in: Npm.srcsBuild}).out
			outs: *{globs: ["dist/**/*"]} | _
			// FROM setup: node_modules and the mise toolchain flow in
			// without re-running `npm ci`.
			dockerfile: from: ref: ":setup"
		}) | null
		"test": *(test & Mise.exec & Npm.test & {
			srcs: (_npmSrcs & {in: Npm.srcsTest}).out
			outs: *{globs: ["coverage/**/*", "test-results/**/*"]} | _
		}) | null
		"launch": *(launch & Mise.exec & Npm.dev & {
			// Baseline hmr, as sayt.pnpm's: sync the whole tree,
			// rebuild on manifest/lockfile change.
			hmr: {
				code:  *["./"] | [...string]
				tools: *["package.json", "package-lock.json"] | [...string]
			}
		}) | null
		"integrate": *(integrate & Mise.exec & Npm.testInt & {
			srcs: (_npmSrcs & {in: Npm.srcsIntegrate}).out
			dockerfile: from: ref: ":build"
		}) | null
		"release": *(release & Mise.exec & {
			// A no-op chained off build, as sayt.pnpm's: the packaging
			// step varies per project.
			cmd: "builtin": do:    *"true" | string
			dockerfile: from: ref: ":build"
		}) | null
		"verify":   *(verify & Mise.exec & Npm.testE2E) | null
		"generate": *(generate & configSrcs & {cmd: "builtin": do: *"bayt generate" | string}) | null
		"lint":     *(lint & {cmd: "builtin": do: *"sayt --script rulemap.nu lint" | string}) | null
	}
}

// _npmSrcs — a stacks/npm source set as sayt.npm's keyed defaults (see
// sayt.npm).
_npmSrcs: {
	in: {globs: [...string], exclude: [...string]}
	out: {
		defaultGlobs:   {for g in in.globs {(g): *{glob: g} | null}}
		defaultExclude: {for g in in.exclude {(g): *{glob: g} | null}}
	}
}

// sayt.pnpmWorkspace — the monorepo-root project that owns
// workspace-level pnpm state (pnpm-lock.yaml, pnpm-workspace.yaml,
// root package.json, root .mise.toml) plus a few cross-stack
// workspace files (gradle's libs.versions.toml, devserver's
// docker-bridge.sh) that consumers depend on.
pnpmWorkspace: bayt.#project & tools & {
	// No activate prefix — wrapping wsroot's cmds in `mise x --`
	// would resolve the ambient toolchain and blow up PATH for no
	// benefit (and on macOS with a large PATH, execvP fails with
	// "path too long" before it even runs).
	// Concrete (not `*"" | string`) so the default doesn't compete
	// with bayt.#project's `*"mise x --" | string` during unification.
	activate: ""
	dir:      *"" | string

	targets: {
		// wsroot's setup provisions the SHARED toolchain layer: its
		// `mise install` at the workspace root installs the root
		// .mise.toml tool set into the image layer, and every
		// consumer's setup FROM-chains this stage — so a consumer's
		// own hierarchical `mise install` finds the root tools
		// already installed and downloads only its project delta.
		// Demoting this back to a files-only no-op makes every
		// project re-download the full root union in its own stage.
		// The core toolchain layer: mise install of the root tool set
		// plus the cross-stack workspace files. Deliberately free of
		// pnpm state so JVM consumers' warm floors survive JS dep
		// churn — the JS half lives in setup-js below.
		"setup": setup & Mise.install & {
			let _srcs = srcs
			srcs: globs: list.Concat([
				Mise.installFiles.globs,
				[
					// JVM composite builds resolve catalog plugin via
					// ../../gradle/libs.versions.toml from depth-2
					// projects. Stage it here so JVM projects can
					// depend on workspaceroot:setup to get
					// /monorepo/gradle/libs.versions.toml in their
					// container.
					"gradle/libs.versions.toml",
					// docker-bridge.sh (the bridge to the host daemon) must be
					// present in any integrate container that wraps
					// its RUN with it. Staging it here means it
					// arrives via `COPY --from=workspaceroot-setup`
					// without an extra explicit dep on a devserver
					// project.
					"plugins/devserver/docker-bridge.sh",
				],
			])
			// Outs = srcs (so consumers get the exact files staged
			// here) + .task/bayt/setup.hash (so consumers'
			// fingerprint Merkle chain reads wsroot's stamp).
			// Whole-tree `**/*` here would pull the entire monorepo
			// into every consumer's stage, invalidating BuildKit's
			// per-COPY cache on any unrelated repo edit — a major
			// cache-blast-radius regression.
			outs: globs:                      list.Concat([_srcs.globs, [".task/bayt/setup.hash"]])
			env: SHARP_IGNORE_GLOBAL_LIBVIPS: "1"
			dockerfile: bayt.nubox
			// The cmd (from Mise.install) is `mise install` only —
			// consumers' setup stages own their real installs.
		}
		// The JS workspace layer over the toolchain: pnpm state plus
		// every member's package.json. Only pnpm-workspace consumers
		// (their setup FROM-chains and deps name :setup-js) pay for
		// JS dep churn.
		"setup-js": setup & {
			let _srcs = srcs
			dockerfile: from: ref: ":setup"
			srcs: globs: list.Concat([
				Pnpm.workspaceFiles.globs,
				[
					// Every workspace member's package.json. pnpm with
					// --frozen-lockfile validates the entire workspace
					// topology against the lockfile, even with --filter,
					// so every member listed in pnpm-workspace.yaml must
					// exist on disk. patchedDependencies also requires every
					// patch file referenced in pnpm-workspace.yaml on disk.
					// Staging them here means consumer projects' setup
					// targets get them via the FROM chain — no per-project
					// preamble COPYs needed (which would fail anyway, since
					// each project's build context is its own dir, not the
					// monorepo root). node_modules stays out via
					// .dockerignore (container) and the outs exclude below
					// (host CAS); srcs need neither — host fingerprinting is
					// git-scoped and never sees ignored trees.
					"**/package.json",
					"**/*.patch",
				],
			])
			outs: globs: _srcs.globs
			// The CAS put walks the filesystem (no git scoping): without
			// this exclude `**/package.json` sweeps vendored node_modules
			// manifests — huge entries, and a hash race against sibling
			// projects' concurrent pnpm installs.
			outs: exclude: ["**/node_modules/**"]
		}
	}
}
