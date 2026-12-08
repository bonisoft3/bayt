// docker_compose_check.cue — exercises #dockerComposeGen, the largest
// emitter (couples Dockerfile text and compose.yaml). Tests cover:
// minimal emission, dep chain wiring via additional_contexts, secrets
// flowing into both build and the top-level secrets stanza, targets
// without a dockerfile being skipped, and develop.watch passthrough.
package bayt

import (
	"list"
	"strings"
)

// --- D1: a single target with a dockerfile block. The federation root
// (compose.bayt.yaml) lists the per-target file as an include with
// `required: false`. The per-target file holds one fully-qualified
// service ("<project>-<target>") with the standard build block.
_d1: #project & {
	name: "d1"
	dir:  "d1"
	targets: {
		"build": {
			srcs: globs: ["src/**"]
			outs: globs: ["target/d1"]
			cmd: "builtin": do: "cargo build"
			dockerfile: busybox
		}
	}
}
_d1_dc: (#dockerComposeGen & {project: _d1, depManifests: {}})
// The federation root (compose.bayt.yaml) is a flat list of every local
// parent fragment plus cross-project federation roots (none here);
// closures are sibling files, not unioned here.
_d1_dc: compose: bayt_root: include: [
	{path: "./compose.build.yaml", required: false},
]
_d1_dc: compose: files: build: services: "d1-build": build: context:    ".."
_d1_dc: compose: files: build: services: "d1-build": build: dockerfile: ".bayt/Dockerfile.build"
_d1_dc: compose: files: build: services: "d1-build": build: target:     "build"
// Depless target → no include (only services:).
_d1_dc: compose: files: build: {[!="services"]: _|_}
// A local image carries the compose project it runs under, so two checkouts'
// stacks never start each other's builds, and `latest` beside it; bake reads
// only `build.tags`, which the image leads.
_d1_dc: compose: files: build: services: "d1-build": image: "bayt-d1-build:${BAYT_IMAGE_TAG:-${COMPOSE_PROJECT_NAME}}"
_d1_dc: compose: files: build: services: "d1-build": build: tags: ["bayt-d1-build:${BAYT_IMAGE_TAG:-${COMPOSE_PROJECT_NAME}}", "bayt-d1-build:latest"]
// Under images:pull the name is a published one: registry-qualified, its tag
// the host's, and nothing tagged beside it to push.
_d1_pull:       _d1 & {bake: {cache: {type: "registry", registry: "reg.example/p", scope: "s"}, images: pull: true}}
_d1_pull_svc:   (#dockerComposeGen & {project: _d1_pull, depManifests: {}}).compose.files.build.services."d1-build"
_d1_pull_image: _d1_pull_svc.image & "reg.example/p/bayt-d1-build:${BAYT_IMAGE_TAG:-latest}"
_d1_pull_tags:  _d1_pull_svc.build.tags & ["reg.example/p/bayt-d1-build:${BAYT_IMAGE_TAG:-latest}"]

// --- D2: dep chain — build depends on setup, both have dockerfile
// blocks. The build service gets `additional_contexts: { d2-setup:
// service:d2-setup }` so its Dockerfile can `COPY --from=d2-setup`.
_d2: #project & {
	name: "d2"
	dir:  "d2"
	targets: {
		"setup": {
			cmd: "builtin": do: "true"
			dockerfile: nubox
		}
		"build": {
			deps: [":setup"]
			srcs: globs: ["**"]
			cmd: "builtin": do: "make"
			dockerfile: busybox
		}
	}
}
_d2_dc: (#dockerComposeGen & {project: _d2, depManifests: {}})
_d2_dc: compose: files: build: services: "d2-build": build: additional_contexts: "d2-setup": "service:d2-setup"
// Per-target files are fragments — services only, no include. Only
// compose.up targets get closure files (D18); other loads go through
// the federation root.
_d2_dc: compose: files: build: {[!="services"]: _|_}
_d2_dc: compose: files: setup: {[!="services"]: _|_}
_d2_dc: compose: files: {["build.closure"]: _|_}
_d2_dc: compose: files: {["setup.closure"]: _|_}

// --- D3: targets without a dockerfile block don't appear in the
// emitter output at all. A pure setup-only project produces an empty
// federation root and no per-target compose files.
_d3: #project & {
	name: "d3"
	dir:  "d3"
	targets: {
		"setup":  {cmd: "builtin": do: "true"}
		"doctor": {cmd: "builtin": do: "true"}
	}
}
_d3_dc: (#dockerComposeGen & {project: _d3, depManifests: {}})
_d3_dc: compose: files: {[_]: _|_}
_d3_dc: dockerfiles: {[_]: _|_}
// No targets → bayt_root has no `include` field (emitter only sets it
// when at least one entry exists).
_d3_dc: compose: bayt_root: {[!="services"]: _|_}

// --- D4: secrets flow through. A target declaring `secrets: <id>:
// null` on dockerfile gets both the BuildKit `--mount=type=secret`
// (via the cmd's mounts list) AND the per-file `secrets:` top-level
// stanza with the default file source `${BAYT_<UPPER_ID>_FILE}`.
_d4: #project & {
	name: "d4"
	dir:  "d4"
	targets: {
		"integrate": {
			srcs: globs: ["**"]
			cmd: "builtin": {
				do: "run-integration"
				dockerfile: mounts: [
					{type: "secret", id: "creds", required: true},
				]
			}
			dockerfile: busybox & {
				secrets: "creds": null
			}
		}
	}
}
_d4_dc: (#dockerComposeGen & {project: _d4, depManifests: {}})
_d4_dc: compose: files: integrate: services: "d4-integrate": build: secrets: ["creds"]
_d4_dc: compose: files: integrate: secrets: creds: file: "${BAYT_CREDS_FILE}"

// --- D5: develop.watch from the compose block passes through to the
// per-target service block.
_d5: #project & {
	name: "d5"
	dir:  "d5"
	targets: {
		"launch": {
			cmd: "builtin": do: "pnpm dev"
			dockerfile: nubox
			compose: develop: watch: [
				{action: "sync", path: "./", target: "/app", ignore: ["node_modules"]},
			]
		}
	}
}
_d5_dc: (#dockerComposeGen & {project: _d5, depManifests: {}})
_d5_dc: compose: files: launch: services: "d5-launch": develop: watch: [
	{action: "sync", path: "./", target: "/app", ignore: ["node_modules"]},
]

// --- D6: the user root (compose.yaml) wires short alias services that
// `extends:` the qualified services in the per-target compose files.
// Lets users `docker compose up <target>` without typing the qualifier.
// Each alias is profile-gated under its own name — bare `up` skips it
// (no duplicate next to the qualified service), naming it auto-activates
// the profile. A build-graph alias inherits the base's scale 0 (nothing
// to run); compose-block aliases re-arm with scale 1 (see D16).
_d6_dc: (#dockerComposeGen & {project: _d1, depManifests: {}})
_d6_dc: compose: root: include: [{path: "./compose.bayt.yaml", required: false}]
_d6_dc: compose: root: services: build: extends: {
	file:    "./compose.build.yaml"
	service: "d1-build"
}
_d6_dc: compose: root: services: build: profiles: ["build"]
_d6_dc: compose: root: services: build: {["scale"]: _|_}

// --- D7: dockerfile.entrypoint emits an `ENTRYPOINT [...]` line in
// exec form. Empty list (the default) emits nothing — verified by
// _d1's Dockerfile body not containing ENTRYPOINT.
_d7: #project & {
	name: "d7"
	dir:  "d7"
	targets: {
		"release": {
			cmd: "builtin": do: "true"
			dockerfile: scratch & {
				entrypoint: ["java", "-cp", "@/app/jib-classpath-file", "Main"]
			}
		}
	}
}
_d7_dc: (#dockerComposeGen & {project: _d7, depManifests: {}})
// String containment check on the emitted Dockerfile body.
_d7_body:           _d7_dc.dockerfiles.release
_d7_has_entrypoint: strings.Contains(_d7_body, #"ENTRYPOINT ["java", "-cp", "@/app/jib-classpath-file", "Main"]"#) & true

// --- D7b: exec-form arguments are JSON strings: a quote or a backslash in
// one is escaped, or the array is no JSON and Docker runs no such command.
_d7b: #project & {
	name: "d7b"
	dir:  "d7b"
	targets: {
		"release": {
			cmd: "builtin": do: "true"
			dockerfile: scratch & {
				entrypoint: ["sh", "-c", #"mkdir -p "/data/$B" && echo a\b"#]
				cmd:        [#"say "hi""#]
			}
		}
	}
}
_d7b_body:           (#dockerComposeGen & {project: _d7b, depManifests: {}}).dockerfiles.release
_d7b_has_entrypoint: strings.Contains(_d7b_body, #"ENTRYPOINT ["sh", "-c", "mkdir -p \"/data/$B\" && echo a\\b"]"#) & true
// CMD carries the project's activate tokens ahead of its own.
_d7b_has_cmd: strings.Contains(_d7b_body, #"CMD ["mise", "x", "--", "say \"hi\""]"#) & true

// --- D8: compose.runtime.healthcheck passes through verbatim to the
// per-target service block (bayt doesn't re-validate compose's
// healthcheck spec).
_d8: #project & {
	name: "d8"
	dir:  "d8"
	targets: {
		"launch": {
			cmd: "builtin": do: "envoy -c /etc/envoy.yaml"
			dockerfile: nubox
			compose: healthcheck: {
				test:     "curl http://localhost:18080/"
				interval: "40s"
				retries:  3
			}
		}
	}
}
_d8_dc: (#dockerComposeGen & {project: _d8, depManifests: {}})
_d8_dc: compose: files: launch: services: "d8-launch": healthcheck: {
	test:     "curl http://localhost:18080/"
	interval: "40s"
	retries:  3
}

// --- D9: synthetic-stage emission. `<n>_srcs`, `<n>_outs`, and
// `<n>_bayt` (each a clamped busybox `_ctxs` stage flattened into FROM
// scratch) are stages in Dockerfile.<n>. Containment-checked — exact
// equality is brittle across glob orderings.
_d9_srcs_body:  _d1_dc.dockerfiles.build
_d9_outs_body:  _d1_dc.dockerfiles.build
_d9_bayt_body:  _d1_dc.dockerfiles.build
_d9_srcs_stage: strings.Contains(_d9_srcs_body, "FROM scratch AS build_srcs") & true
_d9_outs_stage: strings.Contains(_d9_outs_body, "FROM scratch AS build_outs") & true
_d9_outs_from:  strings.Contains(_d9_outs_body, "COPY --from=d1-build") & true
// The clamp stage guards `_outs` digest stability: without it, build-time
// mtimes on the copied outs float the digest per build.
_d9_outs_clamp: strings.Contains(_d9_outs_body, "AS build_outs_ctxs") & true
_d9_bayt_stage: strings.Contains(_d9_bayt_body, "FROM scratch AS build_bayt") & true
// Scaffolding scope is the target's OWN files + the membership-stable
// roots — never a sibling target's taskfile/manifest (cache honesty).
_d9_bayt_scope: strings.Contains(_d9_bayt_body, "COPY --parents .bayt/compose.build.yaml .bayt/Dockerfile.build .bayt/bayt.build.json .bayt/Taskfile.yml .bayt/Taskfile.bayt.yml ./") & true
// Synthetic services all live in the parent fragment.
_d9_srcs_svc: _d1_dc.compose.files.build.services."d1-build_srcs".build.target & "build_srcs"
_d9_outs_svc: _d1_dc.compose.files.build.services."d1-build_outs".build.target & "build_outs"
_d9_bayt_svc: _d1_dc.compose.files.build.services."d1-build_bayt".build.target & "build_bayt"

// A cmd's srcs are its target's sources too: mise.install declares its
// manifests on the cmd alone, and a `:srcs` view without them handed a
// consumer a stage whose `mise install` installed nothing.
_d9_cmd: #project & {
	name: "d9c"
	dir:  "d9c"
	targets: setup: {
		cmd: "builtin": {do: "mise install", srcs: globs: ["[.]mise.toml"]}
		dockerfile: busybox
	}
}
_d9_cmd_srcs: strings.Contains((#dockerComposeGen & {project: _d9_cmd, depManifests: {}}).dockerfiles.setup, "COPY --parents [.]mise.toml ./") & true

// A target that is both a host process and a container publishes the port
// its host process moves by: launch starts it one way or the other, so the
// shared variable and default are not a clash.
_d9_dual: #project & {
	name: "d9d"
	dir:  "d9d"
	targets: web: {
		entrypoint: do: "web"
		dockerfile: busybox
		compose:    {}
		expose: http: {port: 8080, env: "PORT", publish: true}
	}
}
_d9_dual_ports: (#dockerComposeGen & {project: _d9_dual, depManifests: {}}).compose.ports.services["d9d-web"].ports & ["${WEB_HTTP_PORT:-\((_portDefault & {project: "d9d", target: "web", name: "http"}).out)}:8080"]

// A project rooted at `.` spells no directory segment in a view's COPY:
// `/monorepo/./x` under --parents pivots at `/./` and lands the file at `/x`,
// so a bkid runner's inner bake found none of the sources it was handed.
_d9_dot: #project & {
	name: "d9dot"
	dir:  "."
	targets: {
		db:  {srcs: globs: ["migrations/*.sql"], cmd: "builtin": do: "true", dockerfile: busybox}
		run: {deps: [":db:srcs"], cmd: "builtin": do: "true", dockerfile: busybox}
	}
}
_d9_dot_body: (#dockerComposeGen & {project: _d9_dot, depManifests: {}}).dockerfiles.run
_d9_dot_copy: strings.Contains(_d9_dot_body, "COPY --from=d9dot-db_srcs --parents /monorepo/migrations/*.sql /") & true
_d9_dot_none: strings.Contains(_d9_dot_body, "/./") & false
_d9_dot_clamp: strings.Contains(_d9_dot_body, "mkdir -p /.bayt-clamp && find /monorepo -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a /monorepo /.bayt-clamp/w && rm -rf /monorepo && mv /.bayt-clamp/w /monorepo; fi && rm -rf /.bayt-clamp") & true
_d9_dot_no_dot_rm: strings.Contains(_d9_dot_body, "rm -rf /monorepo/.") & false

// --- D10: `:x:bayt` ref consumer. A target depending on a
// scaffolding synth gets a bulk-COPY `--from=<proj>-<x>_bayt --link
// /monorepo /monorepo` in its Dockerfile — distinct from the per-glob
// workdir COPY emitted for plain `:foo` refs. The consumer's service
// wires the synth in additional_contexts, and the synth's own stage
// chains its deps' `_bayt` synths (self-contained transitive
// scaffolding).
_d10: #project & {
	name: "d10"
	dir:  "d10"
	targets: {
		"setup": {
			cmd: "builtin": do: "true"
			dockerfile: nubox
		}
		"integrate": {
			deps: [":setup"]
			srcs: globs: ["tests/**"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
		"ci": {
			deps: [":integrate:bayt"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
	}
}
_d10_dc: (#dockerComposeGen & {project: _d10, depManifests: {}})
// Bulk-copy pattern: /monorepo /monorepo, no --parents, no glob filter.
_d10_ci_body:          _d10_dc.dockerfiles.ci
_d10_ci_has_bulk_copy: strings.Contains(_d10_ci_body, "COPY --from=d10-integrate_bayt --link /monorepo /monorepo") & true
// Additional context wires the scaffolding synth on the consumer…
_d10_dc: compose: files: ci: services: "d10-ci": build: additional_contexts: "d10-integrate_bayt": "service:d10-integrate_bayt"
// …and the synth itself chains its dep's `_bayt` (setup) — stage COPY
// plus the matching context on the synth service.
_d10_int_body:   _d10_dc.dockerfiles.integrate
_d10_chain_copy: strings.Contains(_d10_int_body, "COPY --from=d10-setup_bayt /monorepo /monorepo") & true
_d10_dc: compose: files: integrate: services: "d10-integrate_bayt": build: additional_contexts: "d10-setup_bayt": "service:d10-setup_bayt"

// --- D11: synthetic _srcs / _outs inherit the parent target's
// cache-from / cache-to from #project.bake.cache (registry sugar),
// re-scoped to their own suffixed tag (`build_srcs` / `build_outs`) so
// they memoize separately instead of clobbering the parent `build` key.
// Selecting the emitted list forces a "field not found" error if no
// x-bake was emitted; the literal unification then pins the exact refs.
_d11: #project & {
	name: "d11"
	dir:  "d11"
	bake: cache: {type: "registry", registry: "reg.example/p", scope: "sc"}
	targets: {
		"build": {
			srcs: globs: ["src/**"]
			outs: globs: ["target/d11"]
			cmd: "builtin": do: "cargo build"
			dockerfile: busybox
		}
	}
}
_d11_dc: (#dockerComposeGen & {project: _d11, depManifests: {}})

// Parent target keeps the bare `-build` tag.
_d11_parent_from: _d11_dc.compose.files.build.services."d11-build".build."x-bake"."cache-from"
_d11_parent_from: [
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-build",
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE_FALLBACK:-unscoped}-build",
]

// Each synthetic's x-bake cache tag is keyed by its project-qualified service
// name (`d11-build_srcs`), so synthetics under a cache scope shared across
// projects each get a distinct tag. Synthetic services live in the PARENT
// fragment (files.build) and the bayt service in bayt_root — a selector on a
// nonexistent file key (e.g. files.build_srcs) is merely incomplete, which
// `cue eval` tolerates, so it would assert nothing.
_d11_srcs_from: _d11_dc.compose.files.build.services."d11-build_srcs".build."x-bake"."cache-from"
_d11_srcs_from: [
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-d11-build_srcs",
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE_FALLBACK:-unscoped}-d11-build_srcs",
]
_d11_outs_from: _d11_dc.compose.files.build.services."d11-build_outs".build."x-bake"."cache-from"
_d11_outs_from: [
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-d11-build_outs",
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE_FALLBACK:-unscoped}-d11-build_outs",
]
_d11_bayt_from: _d11_dc.compose.files.build.services."d11-build_bayt".build."x-bake"."cache-from"
_d11_bayt_from: [
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-d11-build_bayt",
	"type=registry,ref=reg.example/p:sc-${CACHE_SCOPE_FALLBACK:-unscoped}-d11-build_bayt",
]
_d11_bayt_to: _d11_dc.compose.files.build.services."d11-build_bayt".build."x-bake"."cache-to"
_d11_bayt_to: ["type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-d11-build_bayt,mode=max,image-manifest=true,oci-mediatypes=true,compression=zstd,compression-level=3"]

// cache-to mode: max for every synthetic — each flattens an unmodelled
// `_ctxs` intermediate (_srcs, _outs, _bayt) whose result mode=min drops.
_d11_srcs_to: _d11_dc.compose.files.build.services."d11-build_srcs".build."x-bake"."cache-to"
_d11_srcs_to: ["type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-d11-build_srcs,mode=max,image-manifest=true,oci-mediatypes=true,compression=zstd,compression-level=3"]
_d11_outs_to: _d11_dc.compose.files.build.services."d11-build_outs".build."x-bake"."cache-to"
_d11_outs_to: ["type=registry,ref=reg.example/p:sc-${CACHE_SCOPE:-unscoped}-d11-build_outs,mode=max,image-manifest=true,oci-mediatypes=true,compression=zstd,compression-level=3"]

// --- D12: a `:x:outs` dep on a target with empty outs.globs copies
// nothing: _outsEmit never emits the `<x>_outs` service, so an ungated
// COPY or `service:<x>_outs` context would dangle (compose/bake error).
// Same-project refs are also pre-filtered by _allEmit in _targetDeps;
// for cross-project entries (transitiveCrossDeps, not pre-filtered) the
// _depEdge gate is the only guard.
_d12: #project & {
	name: "d12"
	dir:  "d12"
	targets: {
		"producer": {
			srcs: globs: ["src/**"]
			cmd: "builtin": do: "make"
			dockerfile: busybox
		}
		"consumer": {
			deps: [":producer:outs"]
			srcs: globs: ["**"]
			cmd: "builtin": do: "make"
			dockerfile: busybox
		}
	}
}
_d12_dc: (#dockerComposeGen & {project: _d12, depManifests: {}})
// No producer_outs compose file (empty outs.globs → _outsEmit skips it).
_d12_dc: compose: files: {["producer_outs"]: _|_}
// Consumer Dockerfile carries no dep COPY for the inert ref.
_d12_no_copy: strings.Contains(_d12_dc.dockerfiles.consumer, "d12-producer_outs") & false
// Consumer service carries no dangling additional_contexts entry.
_d12_dc: compose: files: consumer: services: "d12-consumer": build: {["additional_contexts"]: {["d12-producer_outs"]: _|_}}

// --- D13: plain dep edges bulk-COPY the dep's workdir — every dep,
// regardless of what either end ships. The `:outs` interface shape is
// opt-in via an explicit `:x:outs` ref (D17), never inferred. Also the
// scale-gate feeder for D16/D18: launch runs (compose.up), build/setup
// are build stages.
_d13: #project & {
	name: "d13"
	dir:  "d13"
	targets: {
		"build": {
			srcs: globs: ["src/**"]
			outs: globs: ["dist/app"]
			cmd: "builtin": do: "make"
			dockerfile: busybox
		}
		"setup": {
			cmd: "builtin": do: "true"
			dockerfile: nubox
		}
		"launch": {
			deps: [":build", ":setup"]
			cmd: "builtin": do: "./dist/app"
			dockerfile: busybox
			compose: up: true
		}
		// A plain runtime service: a compose block, neither up nor manual —
		// the shape of the release-* infra siblings. Must run on bare `up`
		// (no scale field). D16 pins it.
		"serve": {
			cmd: "builtin": do: "./serve"
			dockerfile: busybox
			compose:    {}
		}
	}
}
_d13_dc:   (#dockerComposeGen & {project: _d13, depManifests: {}})
_d13_body: _d13_dc.dockerfiles.launch
// Both deps bulk-COPY their workdir; neither renders in the `:outs` shape.
_d13_build_bulk: strings.Contains(_d13_body, "COPY --from=d13-build --link") & true
_d13_setup_bulk: strings.Contains(_d13_body, "COPY --from=d13-setup --link") & true
_d13_no_outs:    strings.Contains(_d13_body, "d13-build_outs") & false
// Contexts point at the deps themselves, not an `_outs` synth.
_d13_dc: compose: files: launch: services: "d13-launch": build: additional_contexts: {"d13-build": "service:d13-build", "d13-setup": "service:d13-setup"}

// --- D15: dockerfile.add — pinned ADD stanzas. Remote emits
// `ADD --checksum=…` (with `--unpack` only when set); local emits a
// plain ADD. Lines land after the preamble.
_d15: #project & {
	name: "d15"
	dir:  "d15"
	targets: {
		"release": {
			cmd: "builtin": do: "true"
			dockerfile: busybox & {
				add: [
					{url: "https://example.com/model.gguf", sha256: "2e8040ceae7815abe0dcb3540b9995eaa1fa0d2ca9e797d0a635ae4433c68c2d", dest: "/app/models/model.gguf"},
					{url: "https://example.com/data.tar.gz", sha256: "95e3a3a2adeacd1b8dd704743c71eec8343dde472d3efe71101a62570c47cbbd", dest: "/data/", unpack: true},
					{src: "vendor/tools.tar.gz", dest: "/opt/tools/"},
					{url: "https://example.com/bin", checksum: "sha256:1111111111111111111111111111111111111111111111111111111111111111", dest: "/bin/bin"},
					{
						platforms: {
							amd64: {url: "https://example.com/tool_amd64.tar.gz", checksum: "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}
							arm64: {url: "https://example.com/tool_arm64.tar.gz", checksum: "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
						}
						dest:   "/usr/local/bin/tool"
						unpack: true
					},
				]
			}
		}
	}
}
_d15_dc:          (#dockerComposeGen & {project: _d15, depManifests: {}})
_d15_body:        _d15_dc.dockerfiles.release
_d15_remote:      strings.Contains(_d15_body, "ADD --checksum=sha256:2e8040ceae7815abe0dcb3540b9995eaa1fa0d2ca9e797d0a635ae4433c68c2d https://example.com/model.gguf /app/models/model.gguf") & true
_d15_unpack:      strings.Contains(_d15_body, "ADD --checksum=sha256:95e3a3a2adeacd1b8dd704743c71eec8343dde472d3efe71101a62570c47cbbd --unpack=true https://example.com/data.tar.gz /data/") & true
_d15_local:       strings.Contains(_d15_body, "ADD vendor/tools.tar.gz /opt/tools/") & true
_d15_checksum:    strings.Contains(_d15_body, "ADD --checksum=sha256:1111111111111111111111111111111111111111111111111111111111111111 https://example.com/bin /bin/bin") & true
_d15_multi_amd64: strings.Contains(_d15_body, "FROM scratch AS fetch_release_4_amd64\nADD --checksum=sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa --unpack=true https://example.com/tool_amd64.tar.gz /") & true
_d15_multi_arm64: strings.Contains(_d15_body, "FROM scratch AS fetch_release_4_arm64\nADD --checksum=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb --unpack=true https://example.com/tool_arm64.tar.gz /") & true
_d15_multi_sel:   strings.Contains(_d15_body, "FROM fetch_release_4_$TARGETARCH AS fetch_release_4") & true
_d15_multi_copy:  strings.Contains(_d15_body, "COPY --from=fetch_release_4 /tool /usr/local/bin/tool") & true

// --- D16: bare-`up` selection. A target runs iff it declares a compose
// block AND isn't manual (launch, the release-* siblings); build-graph
// stages and synthetics (_srcs/_outs/bayt) carry `scale: 0` — in the model
// (so `service:` contexts resolve, which profiles would break) but no
// container. Reuses _d13: launch has `compose.up`, serve is a plain runtime
// service (compose block, no up/manual), build/setup are stages.
_d16_build_scale: _d13_dc.compose.files.build.services."d13-build".scale & 0
_d16_setup_scale: _d13_dc.compose.files.setup.services."d13-setup".scale & 0
_d16_srcs_scale:  _d13_dc.compose.files.build.services."d13-build_srcs".scale & 0
_d16_outs_scale:  _d13_dc.compose.files.build.services."d13-build_outs".scale & 0
_d16_bayt_scale:  _d13_dc.compose.files.build.services."d13-build_bayt".scale & 0
// A compose-block target that is neither `up` nor `manual` runs at compose's
// default replica count (no scale field) — the release-* infra shape. Both
// launch (compose.up) and serve (bare compose block) qualify.
_d13_dc: compose: files: launch: services: "d13-launch": {["scale"]: _|_}
_d13_dc: compose: files: serve: services: "d13-serve":   {["scale"]: _|_}
// A `manual` compose target (integrate: a by-name harness) is scale: 0 AND
// carries no profile on the base — present in a profile-less `config` (so
// `service:` contexts resolve) but off the bare-`up` stack. The profile
// lives only on the root alias, at scale 1, so `docker compose up harness`
// still runs it. The unprofiled-base assertion is load-bearing: profiling
// the base would drop it from `config`, dangling every context edge.
_d16_harness_scale: _d17_dc.compose.files.harness.services."d17-harness".scale & 0
_d17_dc: compose: files: harness: services: "d17-harness": {["profiles"]: _|_}
_d16_harness_alias: _d17_dc.compose.root.services.harness.scale & 1
_d16_harness_aprof: _d17_dc.compose.root.services.harness.profiles & ["harness"]

// --- D17: closure files exist ONLY for `compose.up` targets —
// others and synthetics get none (the harness is up: its closure is
// asserted in D18; D16 uses it for scale gating).
_d17: #project & {
	name: "d17"
	dir:  "d17"
	targets: {
		"producer": {
			srcs: globs: ["src/**"]
			outs: globs: ["dist/lib"]
			cmd: "builtin": do: "make"
			dockerfile: busybox
		}
		"consumer": {
			deps: [":producer", ":producer:outs"]
			srcs: globs: ["**"]
			cmd: "builtin": do: "make"
			dockerfile: busybox
		}
		// By-name harness: `manual` closure entry — D16 asserts its
		// profile gating and alias re-arm; D18 its closure.
		"harness": {
			deps: [":producer"]
			srcs: globs: ["tests/**"]
			cmd: "builtin": do: "run-tests"
			dockerfile: busybox
			compose:    {up: true, manual: true}
		}
	}
	compose: includes: ["compose.overlay.yaml"]
}
_d17_dc: (#dockerComposeGen & {project: _d17, depManifests: {}})
// An explicit `:producer:outs` ref renders the glob COPY from the _outs
// synth (the plain-ref bulk COPY is D13).
_d17_outs: strings.Contains(_d17_dc.dockerfiles.consumer, "COPY --from=d17-producer_outs --parents /monorepo/d17/dist/lib /") & true
_d17_dc: compose: files: {["consumer.closure"]: _|_}
_d17_dc: compose: files: {["producer_srcs.closure"]: _|_}
_d17_dc: compose: files: {["producer_outs.closure"]: _|_}
_d17_dc: compose: files: {["_bayt.closure"]: _|_}

// --- D18: up closures. `compose.up` targets get
// compose.<n>.closure.yaml — a FLAT include of the manifest's
// upClosure (own + transitive fragments; the recursion happened
// at generate time in gen_bayt) plus #project.compose.includes, with an
// inline ungated short-name alias at scale 1 so `docker compose -f
// <closure> up <n>` works with no user root, federation root, or
// --profile flag. Non-up targets get none (D2/D17 assert absence).
_d18_launch_inc: _d13_dc.compose.files."launch.closure".include
_d18_launch_inc: [
	{path: "../../d13/.bayt/compose.launch.yaml", required: false},
	{path: "../../d13/.bayt/compose.build.yaml", required: false},
	{path: "../../d13/.bayt/compose.setup.yaml", required: false},
]
// The inline alias is the RESERVED `bayt` name (static across
// projects; never collides with overlay-defined short aliases).
_d18_launch_alias: _d13_dc.compose.files."launch.closure".services."bayt"
_d18_launch_alias: {
	extends: {file: "./compose.launch.yaml", service: "d13-launch"}
	scale:   1
}
_d13_dc: compose: files: "launch.closure": services: {["launch"]: _|_}
// Overlay project: the fragment set widens to the union of every
// local target's closure (overlay services reference fragments by
// hand-alias names bayt can't resolve, so exact reachability is
// opaque); the overlay itself appends last, relative to .bayt/.
_d18_harness_inc: _d17_dc.compose.files."harness.closure".include
_d18_harness_inc: [
	{path: "../../d17/.bayt/compose.producer.yaml", required: false},
	{path: "../../d17/.bayt/compose.consumer.yaml", required: false},
	{path: "../../d17/.bayt/compose.harness.yaml", required: false},
	{path: "../compose.overlay.yaml", required: false},
]

// --- D19: dockerfile.copy is additive — a defaultCopy entry and a
// consumer's own copy both render (framework first) instead of conflicting.
_d19: #project & {
	name: "d19"
	dir:  "d19"
	targets: {
		"launch": {
			cmd: "builtin": do: "serve"
			dockerfile: busybox & {
				defaultCopy: tool: {from: {name: "toolimg"}, srcs: ["/bin/tool"], dst: "/usr/local/bin/tool", chmod: "755"}
				copy: [{srcs: ["model.bin"], dst: "/model.bin"}]
			}
		}
	}
}
_d19_dc:        (#dockerComposeGen & {project: _d19, depManifests: {}})
_d19_body:      _d19_dc.dockerfiles.launch
_d19_has_tool:  strings.Contains(_d19_body, "/usr/local/bin/tool") & true
_d19_has_model: strings.Contains(_d19_body, "/model.bin") & true

// --- D20: the image-only cross-project edge. A producer that ships an
// image (launch/release: `outs: globs: []`) is deppable through its empty
// `:outs` view, and that edge federates and orders without copying: the
// producer's fragments reach the consumer's closure — so `up --no-build`
// resolves its service — while nothing COPYs a runtime image that has no
// /monorepo/<dir> to give. The plain-ref alternative is D13's bulk COPY.
_d20: #project & {
	name: "d20"
	dir:  "d20"
	targets: {
		"integrate": {
			deps: ["img:launch:outs"]
			srcs: globs: ["tests/**"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose:    {up: true, manual: true}
		}
	}
}
_d20_dc: (#dockerComposeGen & {project: _d20, depManifests: {
	"img:launch:outs": {
		name:                "launch_outs"
		project:             "img"
		dir:                 "img"
		visibility:          "public"
		outs:                {globs: [], exclude: []}
		transitiveCrossDeps: []
		upClosure:           ["img/.bayt/compose.launch.yaml", "img/.bayt/compose.build.yaml"]
	}
}})
_d20_body: _d20_dc.dockerfiles.integrate
// Neither the unemitted `_outs` synth nor the runtime image is copied.
// The trailing space is load-bearing: the consumer's own `_bayt` synth
// does chain the producer's `img-launch_bayt`, which is scaffolding.
_d20_no_outs_copy: strings.Contains(_d20_body, "img-launch_outs") & false
_d20_no_bulk_copy: strings.Contains(_d20_body, "COPY --from=img-launch ") & false
_d20_dc: compose: files: integrate: services: "d20-integrate": build: {["additional_contexts"]: {["img-launch_outs"]: _|_}}
// The federation half: the producer's own closure, verbatim from its
// manifest, joins the consumer's include list.
_d20_inc: _d20_dc.compose.files."integrate.closure".include
_d20_inc: [
	{path: "../../d20/.bayt/compose.integrate.yaml", required: false},
	{path: "../../img/.bayt/compose.launch.yaml", required: false},
	{path: "../../img/.bayt/compose.build.yaml", required: false},
]

// --- D21: a `:x:bayt` copy ref names the scaffolding synth, not the
// build stage. #qualifyRef discriminates on the view suffix; a suffix it
// has no case for falls through to the workdir name, so the COPY reads
// the build stage and the wrongness is silent — nothing dangles, the
// image just isn't the one asked for. The FROM-ref side is closed the
// other way: the schema rejects every view suffix
// (tests/_negative_from_view).
_d21: #project & {
	name: "d21"
	dir:  "d21"
	targets: {
		"setup": {
			cmd: "builtin": do: "true"
			dockerfile: nubox
		}
		"consumer": {
			cmd: "builtin": do: "true"
			dockerfile: busybox & {
				copy: [{from: {ref: ":setup:bayt"}, srcs: ["/monorepo/d21/.bayt"], dst: "/scaffold"}]
			}
		}
	}
}
_d21_dc:   (#dockerComposeGen & {project: _d21, depManifests: {}})
_d21_body: _d21_dc.dockerfiles.consumer
_d21_copy: strings.Contains(_d21_body, "COPY --from=d21-setup_bayt /monorepo/d21/.bayt /scaffold") & true
// The context that COPY needs is wired to the synth service, not d21-setup.
_d21_dc: compose: files: consumer: services: "d21-consumer": build: additional_contexts: "d21-setup_bayt": "service:d21-setup_bayt"

// --- D22: a copy-only `from.ref` earns closure membership. Miss this
// and the closure is unparseable — `service "X" declares unknown
// service "Y"` — in every consumer that includes the referencing
// service, not in the project that declared the edge.
_d22: #project & {
	name: "d22"
	dir:  "d22"
	targets: {
		"blobs": {
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
		"app": {
			// No `deps: [":blobs"]`: the copy is the only declaration.
			cmd: "builtin": do: "true"
			compose: up: true
			dockerfile: busybox & {
				copy: [{from: {ref: ":blobs"}, srcs: ["/opt/blobs"], dst: "/opt/blobs"}]
			}
		}
	}
}
_d22_dc: (#dockerComposeGen & {project: _d22, depManifests: {}})
_d22_dc: compose: files: app: services: "d22-app": build: additional_contexts: "d22-blobs": "service:d22-blobs"
// The definition the reference resolves against travels with it.
_d22_inc: _d22_dc.compose.files."app.closure".include
_d22_inc: [
	{path: "../../d22/.bayt/compose.app.yaml", required: false},
	{path: "../../d22/.bayt/compose.blobs.yaml", required: false},
]
// Membership must not become a dep edge: that also emits the
// dependency's workdir COPY, which the consumer never asked for.
_d22_no_bulk: strings.Contains(_d22_dc.dockerfiles.app, "COPY --from=d22-blobs /monorepo") & false

// Public aggregator forces evaluation of the hidden _d* bindings.
Tests: docker_compose: {
	d22:                 _d22_dc
	d22_inc:             _d22_inc
	d22_no_bulk:         _d22_no_bulk
	d19_tool:            _d19_has_tool
	d19_model:           _d19_has_model
	d23_linked:          _d23_linked
	d23_rename_plain:    _d23_rename_plain
	d23_incontext_plain: _d23_incontext_plain
	d23_parents_plain:   _d23_parents_plain
	d23_optout_plain:    _d23_optout_plain
	d1:                  _d1_dc
	d1_pull_image:       _d1_pull_image
	d1_pull_tags:        _d1_pull_tags
	d2:                  _d2_dc
	d3:                  _d3_dc
	d4:                  _d4_dc
	d5:                  _d5_dc
	d6:                  _d6_dc
	d7:                  _d7_dc
	d7_has_entrypoint:   _d7_has_entrypoint
	d8:                  _d8_dc
	d9_srcs_stage:       _d9_srcs_stage
	d9_outs_stage:       _d9_outs_stage
	d9_outs_from:        _d9_outs_from
	d9_outs_clamp:       _d9_outs_clamp
	d9_bayt_stage:       _d9_bayt_stage
	d9_bayt_scope:       _d9_bayt_scope
	d9_cmd_srcs:         _d9_cmd_srcs
	d9_dual_ports:       _d9_dual_ports
	d9_dot_copy:         _d9_dot_copy
	d9_dot_none:         _d9_dot_none
	d10:                 _d10_dc
	d10_has_bulk_copy:   _d10_ci_has_bulk_copy
	d10_chain_copy:      _d10_chain_copy
	d11_parent_from:     _d11_parent_from
	d11_srcs_from:       _d11_srcs_from
	d11_outs_from:       _d11_outs_from
	d11_bayt_from:       _d11_bayt_from
	d11_bayt_to:         _d11_bayt_to
	d11_srcs_to:         _d11_srcs_to
	d11_outs_to:         _d11_outs_to
	d12:                 _d12_dc
	d12_no_copy:         _d12_no_copy
	d13:                 _d13_dc
	d13_build_bulk:      _d13_build_bulk
	d13_setup_bulk:      _d13_setup_bulk
	d13_no_outs:         _d13_no_outs
	d15:                 _d15_dc
	d15_remote:          _d15_remote
	d15_unpack:          _d15_unpack
	d15_local:           _d15_local
	d16_build_scale:     _d16_build_scale
	d16_setup_scale:     _d16_setup_scale
	d16_srcs_scale:      _d16_srcs_scale
	d16_outs_scale:      _d16_outs_scale
	d16_bayt_scale:      _d16_bayt_scale
	d16_harness_scale:   _d16_harness_scale
	d16_harness_alias:   _d16_harness_alias
	d16_harness_aprof:   _d16_harness_aprof
	d17:                 _d17_dc
	d17_outs:            _d17_outs
	d18_launch_inc:      _d18_launch_inc
	d18_launch_alias:    _d18_launch_alias
	d18_harness_inc:     _d18_harness_inc
	d20:                 _d20_dc
	d20_no_outs_copy:    _d20_no_outs_copy
	d20_no_bulk_copy:    _d20_no_bulk_copy
	d20_inc:             _d20_inc
	d26_dot_inc:         _d26_dot_inc
	d26_dot_depth:       _d26_dot_depth
	d26_dot_prefix:      _d26_dot_prefix
	d26_empty_inc:       _d26_empty_inc
	d26_nested_inc:      _d26_nested_inc
}

// --- D23: `_copyLine`'s `--link` predicate, pinned shape by shape. See
// that function for why the flag belongs on one shape only; what matters
// here is that the flag reaches no compose field, so a widened predicate
// would surface as a reproducibility failure in an integration test rather
// than as anything a unit suite could see.
//
// Spelled out rather than derived from one another: unification conflicts
// on an override, so `base & {from: null}` is an error, not a variant.

// The only shape that gets the flag.
_d23_linked: (_copyLine & {
	c: {
		link: true, from: {name: "img"}, parents: false, srcs: ["/bin/busybox"], dst: "/bin/busybox", exclude: []
	}
}).out & "COPY --link --from=img /bin/busybox /bin/busybox"

// The three that do not. Asserting the whole line,
// not the absence of "--link": a flag that moved would pass a contains
// check against a substring that no longer appears in that position.
_d23_rename_plain: (_copyLine & {
	c: {
		link: true, from: {name: "img"}, parents: false, srcs: ["/bin/busybox"], dst: "/usr/bin/busybox", exclude: []
	}
}).out & "COPY --from=img /bin/busybox /usr/bin/busybox"

_d23_incontext_plain: (_copyLine & {
	c: {
		link: true, from: null, parents: false, srcs: ["busybox"], dst: "/bin/busybox", exclude: []
	}
}).out & "COPY busybox /bin/busybox"

_d23_parents_plain: (_copyLine & {
	c: {
		link: true, from: {name: "img"}, parents: true, srcs: ["/bin/busybox"], dst: "/bin/busybox", exclude: []
	}
}).out & "COPY --parents --from=img /bin/busybox /bin/busybox"

// `link: false` on the one eligible shape: the flag goes away.
_d23_optout_plain: (_copyLine & {
	c: {
		link: false, from: {name: "img"}, parents: false, srcs: ["/bin/busybox"], dst: "/bin/busybox", exclude: []
	}
}).out & "COPY --from=img /bin/busybox /bin/busybox"

// --- D24: a dependency waited on for health carries `restart: true`, so
// the dependent is recreated inside the `up` that recreates it and
// `--wait` waits on its new health. Stated per entry: a `service_started`
// entry is untouched, and an explicit `restart` on the entry wins.
_d24: #project & {
	name: "d24"
	dir:  "d24"
	targets: {
		"db": {
			cmd: "builtin": null
			dockerfile: busybox
			compose: up: true
		}
		"bus": {
			cmd: "builtin": null
			dockerfile: busybox
			compose: up: true
		}
		"app": {
			cmd: "builtin": null
			dockerfile: busybox
			compose: {
				up: true
				depends_on: {
					"d24-db": condition:  "service_healthy"
					"d24-bus": condition: "service_started"
					"d24-app-cache": {condition: "service_healthy", restart: false}
				}
			}
		}
	}
}
_d24_dc: (#dockerComposeGen & {project: _d24, depManifests: {}})
_d24_dc: compose: files: app: services: "d24-app": depends_on: {
	"d24-db":        {condition: "service_healthy", restart: true}
	"d24-bus":       {condition: "service_started"}
	"d24-app-cache": {condition: "service_healthy", restart: false}
}

// --- D25: empty develop.watch lists are omitted so Compose v5 schema
// validation does not reject empty watch blocks.
_d25: #project & {
	name: "d25"
	dir:  "d25"
	targets: {
		"launch": {
			cmd: "builtin": do: "pnpm dev"
			dockerfile: nubox
			compose: develop: watch: []
		}
	}
}
_d25_dc: (#dockerComposeGen & {project: _d25, depManifests: {}})
_d25_dc: compose: files: launch: services: "d25-launch": develop?: _|_

// --- D26: "." is a workspace-root project, so a closure in .bayt/ walks
// back one level. Empty root and nested projects retain their paths.
_d26_dot: #project & {
	name: "d26"
	dir:  "."
	targets: "launch": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		compose: up: true
	}
}
_d26_empty: #project & {
	name: "d26"
	dir:  ""
	targets: "launch": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		compose: up: true
	}
}
_d26_nested: #project & {
	name: "d26"
	dir:  "apps/demo"
	targets: "launch": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		compose: up: true
	}
}
_d26_dot_inc: (#dockerComposeGen & {project: _d26_dot, depManifests: {}}).compose.files."launch.closure".include & [
	{path: ".././.bayt/compose.launch.yaml", required: false},
]
_d26_dot_depth:  (#manifestGen & {project: _d26_dot, depManifests: {}})._depth & 0
_d26_dot_prefix: (#manifestGen & {project: _d26_dot, depManifests: {}})._dirPath & ""
_d26_empty_inc: (#dockerComposeGen & {project: _d26_empty, depManifests: {}}).compose.files."launch.closure".include & [
	{path: "../.bayt/compose.launch.yaml", required: false},
]
_d26_nested_inc: (#dockerComposeGen & {project: _d26_nested, depManifests: {}}).compose.files."launch.closure".include & [
	{path: "../../../apps/demo/.bayt/compose.launch.yaml", required: false},
]

// --- D27: a published port. Its fragment publishes nothing, so a closure
// (integrate's) keeps it private; the overlay compose.bayt.ports.yaml binds
// `${<var>:-<n>}`, and only the user root merges it, so what a person brings
// up publishes it. A bare `${<var>}` in the project's environment takes the
// same default.
_d27_door: {
	cmd: "builtin": do: "true"
	dockerfile: busybox
	expose: tls: {port: 8443, publish: environment: "DOOR_HOST_PORT"}
	compose: environment: ORIGIN: "${ORIGIN:-https://localhost:${DOOR_HOST_PORT}}"
}
_d27: #project & {
	name: "d27"
	dir:  "d27"
	targets: {
		"door": _d27_door
		"integrate": {
			deps: [":door"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose: up: true
		}
	}
}
_d27_port: (_hostDefault & {project: "d27", target: "door", name: "tls", port: {port: 8443}}).out
_d27_dc:   (#dockerComposeGen & {project: _d27, depManifests: {}})
_d27_dc: compose: files: door: services: "d27-door": environment: ORIGIN: "${ORIGIN:-https://localhost:${DOOR_HOST_PORT:-\(_d27_port)}}"
_d27_door_private: (_d27_dc.compose.files.door.services."d27-door".ports == _|_) & true
_d27_dc: compose: ports: services: "d27-door": ports: ["${DOOR_HOST_PORT:-\(_d27_port)}:8443"]
_d27_dc: compose: root: include: [{path: ["./compose.bayt.yaml", "./compose.bayt.ports.yaml"], required: false}]
_d27_dc: compose: files: "integrate.closure": include: [...close({path: string, required: false})]

// A project publishing nothing has no overlay, and its root includes the
// federation root alone.
_d27_private: #project & {
	name: "d27"
	dir:  "d27"
	targets: "door": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		expose: tls: port: 8443
		compose: {}
	}
}
_d27_private_dc: (#dockerComposeGen & {project: _d27_private, depManifests: {}})
_d27_private_dc: compose: ports: close({})
_d27_private_dc: compose: root: include: [{path: "./compose.bayt.yaml", required: false}]

// `publish: true` binds under the variable bayt derives, the one a host
// process's port of that name moves by.
_d27_derived: #project & {
	name: "d27"
	dir:  "d27"
	targets: "door": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		expose: tls: {port: 8443, publish: true}
		compose: environment: ORIGIN: "https://localhost:${DOOR_TLS_PORT}"
	}
}
_d27_derived_dc: (#dockerComposeGen & {project: _d27_derived, depManifests: {}})
_d27_derived_dc: compose: ports: services: "d27-door": ports: ["${DOOR_TLS_PORT:-\(_d27_port)}:8443"]
_d27_derived_dc: compose: files: door: services: "d27-door": environment: ORIGIN: "https://localhost:${DOOR_TLS_PORT:-\(_d27_port)}"

// `address` binds the published port on that host address alone: a service
// for whoever sits at the host, and for no one its network reaches. Its
// image's base publishes one platform, which the service runs as.
_d27_loopback: #project & {
	name: "d27"
	dir:  "d27"
	targets: "door": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		expose: tls:       {port: 8443, udp: true, publish: true, address: "127.0.0.1"}
		compose: platform: "linux/amd64"
	}
}
_d27_loopback_dc: (#dockerComposeGen & {project: _d27_loopback, depManifests: {}})
_d27_loopback_dc: compose: files: door: services: "d27-door": platform: "linux/amd64"
// An address is an IP literal: a host name, a port or a bare IPv6 one is refused.
_d27_v4:      (#port & {port: 1, address: "10.0.0.255"}).address & "10.0.0.255"
_d27_v6:      (#port & {port: 1, address: "[::1]"}).address & "[::1]"
_d27_name:    ((#port & {port: 1, address: "localhost"}).address == _|_) & true
_d27_v4_bad:  ((#port & {port: 1, address: "127.0.0.256"}).address == _|_) & true
_d27_v4_port: ((#port & {port: 1, address: "127.0.0.1:80"}).address == _|_) & true
_d27_v6_bare: ((#port & {port: 1, address: "::1"}).address == _|_) & true
_d27_loopback_dc: compose: ports: services: "d27-door": ports: ["127.0.0.1:${DOOR_TLS_PORT:-\(_d27_port)}:8443", "127.0.0.1:${DOOR_TLS_PORT:-\(_d27_port)}:8443/udp"]

// The repo's module path and the discriminator each move the default: two
// repos' projects of one name, or two that collide, separate.
_d27_id:      (_d27 & {_module: "example.org/repo"})._portIdentity & "example.org/repo/d27"
_d27_id_disc: (_d27 & {_module: "example.org/repo", discriminator: "ab12"})._portIdentity & "example.org/repo/d27/ab12"
_d27_salted:  (_hostDefault & {project: _d27_id, target: "door", name: "tls", port: {port: 8443}}).out != _d27_port & true

// --- D28: imageDir. A project laid out two ways (its own repository, and a
// workspace's) takes its in-image root from the environment its compose runs
// in: every stage declares the arg, every service passes it, and the clamp
// walks ancestors it cannot count at generate time. A monorepo image of a
// mirrored app at /monorepo would leave its siblings' relative paths
// (mise.local.toml's, the mode files' includes) naming nothing.
_d28: #project & {
	name:     "d28"
	dir:      "."
	imageDir: "${MODE:+apps/d28}"
	targets: {
		"setup": {
			srcs: globs: ["mise.toml"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
		"build": {
			deps: [":setup:srcs"]
			srcs: globs: ["src/**"]
			outs: globs: ["out/d28"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
	}
}
_d28_dc:    (#dockerComposeGen & {project: _d28, depManifests: {}})
_d28_body:  _d28_dc.dockerfiles.build
// Regression: `WORKDIR /monorepo/${BAYT_DIR}` with an empty BAYT_DIR recorded
// the working directory "/monorepo/", which Cloud Run hands on as PWD and
// nushell refuses, so the relative second WORKDIR is what BuildKit cleans.
_d28_arg:   strings.Contains(_d28_body, "AS build\nARG BAYT_DIR\nWORKDIR /monorepo\nWORKDIR ./${BAYT_DIR}\n") & true
_d28_dep:   strings.Contains(_d28_body, "COPY --from=d28-setup_srcs --parents /monorepo/${BAYT_DIR:+${BAYT_DIR}/}mise.toml /") & true
_d28_outs:  strings.Contains(_d28_body, "--parents /monorepo/${BAYT_DIR:+${BAYT_DIR}/}out/d28 /") & true
_d28_ctxs:  strings.Contains(_d28_body, "AS build_ctxs\nARG BAYT_DIR\nWORKDIR /monorepo\nWORKDIR ./${BAYT_DIR}\n") & true
_d28_ctxs_stage: strings.Split(strings.Split(_d28_body, "AS build_ctxs\n")[1], "FROM scratch AS build_srcs")[0]
_d28_copyup: strings.Contains(_d28_ctxs_stage, "{ w=$(pwd); mkdir -p /.bayt-clamp && find \"$w\" -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a \"$w\" /.bayt-clamp/w && rm -rf \"$w\" && mv /.bayt-clamp/w \"$w\"; fi && rm -rf /.bayt-clamp; } && find /monorepo/${BAYT_DIR} -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} +") & true
_d28_outs_xattr: strings.Contains(_d28_body, "AS build_outs_ctxs\nARG BAYT_DIR\nWORKDIR /monorepo\nWORKDIR ./${BAYT_DIR}\nCOPY --from=d28-build --parents /monorepo/${BAYT_DIR:+${BAYT_DIR}/}out/d28 /\nARG SOURCE_DATE_EPOCH\nARG BAYT_CLAMP=1\nRUN if [ \"${BAYT_CLAMP:-1}\" != 0 ]; then find /monorepo/${BAYT_DIR} -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} +") & true
_d28_clamp: strings.Contains(_d28_body, "&& { d=$(dirname /monorepo/${BAYT_DIR}); while [ \"$d\" != / ]; do touch -hd @${SOURCE_DATE_EPOCH:-0} \"$d\" || exit; d=$(dirname \"$d\"); done; }") & true
_d28_args:  [for s in ["d28-build", "d28-build_srcs", "d28-build_outs", "d28-build_bayt"] {_d28_dc.compose.files.build.services[s].build.args.BAYT_DIR}] & [for _ in [1, 2, 3, 4] {"${MODE:+apps/d28}"}]
// A project without one spells its dir.
_d28_static: strings.Contains(_d1_dc.dockerfiles.build, "ARG BAYT_DIR") & false

// --- D29: the federation root carries #project.compose.includes, as every
// closure does. It lists every fragment, and a fragment may name a service
// only an include declares: a replay reading the root failed on a runner's
// switched context that only the include's services defined.
_d29_inc:  _d17_dc.compose.bayt_root.include
_d29_last: _d29_inc[len(_d29_inc)-1] & {path: "../compose.overlay.yaml", required: false}

// --- D30: a target's own build args reach compose beside the frontend pin.
// They were dropped, so an arg a runner's RUN needed never reached it.
_d30: #project & {
	name: "d30"
	dir:  "d30"
	targets: "build": {
		cmd: "builtin": do: "true"
		dockerfile: busybox
		compose: build: args: MODE: "${MODE:-}"
	}
}
_d30_args: (#dockerComposeGen & {project: _d30, depManifests: {}}).compose.files.build.services."d30-build".build.args
_d30_mode: _d30_args.MODE & "${MODE:-}"
_d30_pin:  _d30_args.BUILDKIT_SYNTAX & #buildkitSyntax

// --- D31: unresolved disjunctions across >=4 image-copy entries or >=4 cmds
// hit evalv3's 2^N cross-product cap during list comprehensions and leave
// exported lists incomplete (only `cue export` catches it; `cue eval` passes).
_d31: #project & {
	name: "d31"
	dir:  "d31"
	targets: "dist": {
		dockerfile: {
			from: name: "example.com/base:1@sha256:0000000000000000000000000000000000000000000000000000000000000000"
			defaultPreamble: {
				"p1": copy: {from: name: "example.com/a:1@sha256:1111111111111111111111111111111111111111111111111111111111111111", srcs: ["/a"], dst: "/a"}
				"p2": copy: {from: name: "example.com/b:1@sha256:2222222222222222222222222222222222222222222222222222222222222222", srcs: ["/b"], dst: "/b"}
			}
			defaultCopy: {
				"c1": {from: name: "example.com/c:1@sha256:3333333333333333333333333333333333333333333333333333333333333333", srcs: ["/c"], dst: "/c"}
				"c2": {from: name: "example.com/d:1@sha256:4444444444444444444444444444444444444444444444444444444444444444", srcs: ["/d"], dst: "/d"}
			}
		}
		cmd: {
			"step1":   {priority: -3, shell: "sh", dockerfile: do: "echo 1"}
			"step2":   {priority: -2, shell: "sh", dockerfile: do: "echo 2"}
			"step3":   {priority: -1, dockerfile: {do: "echo 3", mounts: [{type: "cache", target: "/cache", scope: "global"}]}}
			"builtin": {shell: "sh", dockerfile: do: "echo 4"}
		}
	}
}
_d31_render: #render & {project: _d31, depManifests: {}}

// --- D29: a late `{srcs}` epilogue copy. The stage copies the file where the
// epilogue stands, after the cmd, as a raw line would; the target's `_srcs`
// view and its manifest view hold it too, so a tree assembled from views
// (CI's nested builds) carries what the late copy reads, and an edit to it
// moves the fingerprint. A raw line reaches neither.
_d29: #project & {
	name: "d29"
	dir:  "d29"
	targets: "setup": {
		cmd: "builtin": {do: "true", srcs: globs: ["a.toml"]}
		dockerfile: busybox
		dockerfile: epilogue: [{srcs: ["[l]ocal.toml"]}, "RUN true"]
	}
}
_d29_df: (#dockerComposeGen & {project: _d29, depManifests: {}}).dockerfiles.setup
_d29_late: strings.Contains(_d29_df, "bayt.setup.json ./.bayt/\nCOPY [l]ocal.toml ./\nRUN true\n") & true
_d29_ctxs: strings.Contains(_d29_df, "COPY --parents a.toml [l]ocal.toml ./") & true
_d29_view: list.Contains((#manifestGen & {project: _d29, depManifests: {}})._ownSrcGlobs.setup, "[l]ocal.toml") & true

// --- D32: a synthetic's chained deps are COPY'd into the flattened stage,
// after the clamp, never into `_ctxs`. A RUN's cache key covers every layer
// beneath it, so a dep COPY'd before the clamp re-ran it, and each
// consumer's clamp down the chain, whenever any ancestor's tree changed.
_d32: #project & {
	name: "d32"
	dir:  "d32"
	targets: {
		"setup": {
			srcs: globs: ["a.toml"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
		"build": {
			deps: [":setup"]
			srcs: globs: ["src/**"]
			cmd: "builtin": do: "true"
			dockerfile: busybox
		}
	}
}
_d32_df:              (#dockerComposeGen & {project: _d32, depManifests: {}}).dockerfiles.build
_d32_srcs:            strings.Contains(_d32_df, "FROM scratch AS build_srcs\nCOPY --from=build_ctxs /monorepo /monorepo\nCOPY --from=d32-setup_srcs /monorepo /monorepo\n") & true
_d32_bayt:            strings.Contains(_d32_df, "FROM scratch AS build_bayt\nCOPY --from=build_bayt_ctxs /monorepo /monorepo\nCOPY --from=d32-setup_bayt /monorepo /monorepo\n") & true
_d32_ctxs:            strings.Contains(_d32_df, "ARG BAYT_CLAMP=1\nRUN if") & true
_d32_ctxs_clean:      strings.Contains(strings.Split(_d32_df, "FROM scratch AS build_srcs")[0], "COPY --from=d32-setup_srcs") & false
_d32_bayt_ctxs_clean: strings.Contains(strings.Split(strings.Split(_d32_df, "FROM scratch AS build_srcs")[1], "FROM scratch AS build_bayt")[0], "COPY --from=d32-setup_bayt") & false

// --- D33: cache mount `sharing` defaults to the scope diagonal and accepts
// explicit overrides (`shared`/`locked`/`private`) for flock-safe toolchains.
_d33_target_def: (_mount & {m: {type: "cache", target: "/c", scope: "target", required: false}, project: "p", name: "t"}).out &
	"--mount=type=cache,target=/c,id=p-t:/c,sharing=locked"
_d33_proj_shared: (_mount & {m: {type: "cache", target: "/c", scope: "project", sharing: "shared", required: false}, project: "p", name: "t"}).out &
	"--mount=type=cache,target=/c,id=p:/c,sharing=shared"
_d33_global_locked: (_mount & {m: {type: "cache", target: "/c", scope: "global", sharing: "locked", required: false}, project: "p", name: "t"}).out &
	"--mount=type=cache,target=/c,id=/c,sharing=locked"

// --- D34: build-less compose-image target (`dockerfile.from == null` with no
// body/cmds + `compose.image` set) omits Dockerfile.<n>, build:, synthetics,
// pull_policy=build, additional_contexts, and depot-build Bake refs while
// keeping `image:` and runtime depends_on.
_d34: #project & {
	name: "d34"
	dir:  "d34"
	bake: images: pull: true
	targets: {
		"db": {
			dockerfile: from: null
			compose: {up: true, image: "postgres:18"}
		}
		"app": {
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose: {
				up: true
				depends_on: "d34-db": condition: "service_started"
			}
		}
		"integrate": {
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose: {
				up: true
				depends_on: "d34-db": condition: "service_started"
			}
		}
	}
}
_d34_dc:       (#dockerComposeGen & {project: _d34, depManifests: {}})
_d34_bake:     (#bakeGen & {project: _d34, depManifests: {}})
_d34_no_df:    _d34_dc.dockerfiles & {["db"]: _|_}
_d34_no_bayt:  _d34_dc.compose.files.db.services & {["d34-db_bayt"]: _|_}
_d34_no_build: _d34_dc.compose.files.db.services."d34-db" & {[!~"^(image|scale)$"]: _|_}
_d34_db_img:   _d34_dc.compose.files.db.services."d34-db".image & "postgres:18"
_d34_app_dep:  _d34_dc.compose.files.app.services."d34-app".depends_on."d34-db".condition & "service_started"
_d34_app_ctx:  _d34_dc.compose.files.app.services."d34-app".build & {additional_contexts?: {["d34-db"]: _|_}}
_d34_closure:  _d34_dc.compose.files."db.closure".services.bayt.extends.service & "d34-db"
_d34_bake_svc: _d34_bake._svc & {["db"]: _|_}
_d34_bake_rt:  list.Contains(_d34_bake._rtGroupNames, "d34-db") & false

// _d35: scratch target with Dockerfile directives (entrypoint, cmd, env, srcs,
// workdir, user, healthcheck, expose, or compose.build) stays buildable, and
// runtime Bake/Compose walks traverse through buildless intermediaries without
// emitting buildless services in _rtGroupNames or Bake _emit.
_d35: #project & {
	name: "d35"
	dir:  "d35"
	targets: {
		"api": {
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose: up: true
		}
		"proxy": {
			dockerfile: from: null
			compose: {
				up:    true
				image: "nginx:1.27"
				depends_on: "d35-api": condition: "service_started"
			}
			bake: image: "example.com/proxy"
		}
		"scratch_ep": {
			dockerfile: {
				from:       null
				entrypoint: ["/bin/app"]
				workdir:    "/app"
			}
			env: FOO: "bar"
			srcs: globs: ["bin/app"]
			compose: {
				up:    true
				image: "example.com/scratch-ep"
			}
			bake: image: "example.com/scratch-ep"
		}
		"integrate": {
			dockerfile: from: null
			compose: {
				up:    true
				image: "busybox:1.36"
				depends_on: "d35-proxy": condition: "service_started"
			}
		}
	}
}
_d35_dc:            (#dockerComposeGen & {project: _d35, depManifests: {}})
_d35_bake:          (#bakeGen & {project: _d35, depManifests: {}})
_d35_scratch_df:    _d35_dc.dockerfiles.scratch_ep
_d35_scratch_bld:   _d35_dc.compose.files.scratch_ep.services."d35-scratch_ep".build.target & "scratch_ep"
_d35_proxy_no_df:   _d35_dc.dockerfiles & {["proxy"]: _|_}
_d35_bake_emit_yes: _d35_bake._emit.scratch_ep.bake.image & "example.com/scratch-ep"
_d35_bake_emit_no:  _d35_bake._emit & {["proxy"]: _|_}
_d35_bake_rt_api:   list.Contains(_d35_bake._rtGroupNames, "d35-api") & true
_d35_bake_rt_no_p:  list.Contains(_d35_bake._rtGroupNames, "d35-proxy") & false
_d35_bake_rt_no_i:  list.Contains(_d35_bake._rtGroupNames, "d35-integrate") & false

// Build-through-buildless in compose additional_contexts: app -> proxy (buildless) -> api (buildable).
_d36: #project & {
	name: "d36"
	dir:  "d36"
	targets: {
		"api": {
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose: up: true
		}
		"proxy": {
			dockerfile: from: null
			compose: {
				up:    true
				image: "nginx:1.27"
				depends_on: "d36-api": condition: "service_started"
			}
		}
		"integrate": {
			cmd: "builtin": do: "true"
			dockerfile: busybox
			compose: {
				up: true
				depends_on: "d36-proxy": condition: "service_started"
			}
		}
	}
}
_d36_dc:         (#dockerComposeGen & {project: _d36, depManifests: {}})
_d36_bake:       (#bakeGen & {project: _d36, depManifests: {}})
_d36_int_ctx:    _d36_dc.compose.files.integrate.services."d36-integrate".build.additional_contexts."d36-api" & "service:d36-api"
_d36_int_no_p:   _d36_dc.compose.files.integrate.services."d36-integrate".build & {additional_contexts?: {["d36-proxy"]: _|_}}
_d36_bake_rt_ap: list.Contains(_d36_bake._rtGroupNames, "d36-api") & true
_d36_bake_rt_in: list.Contains(_d36_bake._rtGroupNames, "d36-integrate") & true
_d36_bake_rt_np: list.Contains(_d36_bake._rtGroupNames, "d36-proxy") & false

// Build refs (dockerfile.from.ref and dockerfile.copy[].from.ref) pointing at a
// buildless service resolve additional_contexts to `docker-image://<image>`.
_d37: #project & {
	name: "d37"
	dir:  "d37"
	targets: {
		"db": {
			dockerfile: from: null
			compose: {up: true, image: "postgres:18"}
		}
		"ext": {
			cmd: "builtin": do: "true"
			dockerfile: from: ref: ":db"
			compose: up: true
		}
		"app": {
			cmd: "builtin": do: "true"
			dockerfile: {
				busybox
				copy: [{from: {ref: ":db"}, srcs: ["/usr/bin/psql"], dst: "/usr/local/bin/"}]
			}
			compose: up: true
		}
	}
}
_d37_dc:       (#dockerComposeGen & {project: _d37, depManifests: {}})
_d37_ext_ctx:  _d37_dc.compose.files.ext.services."d37-ext".build.additional_contexts."d37-db" & "docker-image://postgres:18"
_d37_app_ctx:  _d37_dc.compose.files.app.services."d37-app".build.additional_contexts."d37-db" & "docker-image://postgres:18"
