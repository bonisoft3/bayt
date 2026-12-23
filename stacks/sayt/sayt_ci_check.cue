// sayt_ci_check.cue — guards on the ci RUN body.
package sayt

import "strings"

// The fixtures below carry a `:srcs` dep because ci requires one; it is
// incidental to the RUN-body invariants each one checks.

// --- C3: ci loads its closure file, never the user root — the closure is
// the exact fragment set the ci layer carries; the hand-authored root (and the
// federation root it includes) need not exist in-layer. Its inner stack is
// `${BKID_PROJECT}_<check>`: apart from the caller's launch stack and from
// other checkouts', torn down before (a crashed run's leftovers) and after.
_c3_both_do:       (ci & {name: "c3", project: "p", dir: "d", deps: [":integrate:srcs"]}).cmd.builtin.do
_c3_closure:       strings.Contains(_c3_both_do, "f=.bayt/compose.integrate.closure.yaml") & true
_c3_named:         strings.Contains(_c3_both_do, "p=\"${BKID_PROJECT}_integrate\"") & true
_c3_flatten:       strings.Contains(_c3_both_do, "docker compose -p \"$p\" --profile '*' -f \"$f\" config") & true
_c3_up:            strings.Contains(_c3_both_do, "docker compose -p \"$p\" --profile '*' -f \"$f\" up bayt") & true
_c3_down:          len(strings.Split(_c3_both_do, "-f \"$f\" down -v")) & 3
_c3_unnamed:       strings.Contains(_c3_both_do, "BKID_PROJECT is unset") & true
_c3_check_do:      (ci & {name: "c3", project: "p", dir: "d", deps: [":check-window:srcs"], #closure: "check-window", #check: "window"}).cmd.builtin.do
_c3_check_closure: strings.Contains(_c3_check_do, "f=.bayt/compose.check-window.closure.yaml") & true
_c3_check_named:   strings.Contains(_c3_check_do, "p=\"${BKID_PROJECT}_window\"") & true

// --- C2: ci loads the runtime closure via bake and runs `up --no-build` so
// compose never triggers a second local build pass.
_c2_both_do: (ci & {name: "c2", project: "p", dir: "d", deps: [":integrate:srcs"]}).cmd.builtin.do
_c2_no_bld:  strings.Contains(_c2_both_do, "up bayt --no-build ") & true
_c2_not_bld: strings.Contains(_c2_both_do, "up bayt --build") & false

// --- C4: the in-layer bake computes `bayt`'s transitive runtime services
// (depends_on, volumes_from, network_mode: service:*), marks only them
// `type=docker` via `buildx bake --load --print`, and passes that plan to
// `$bake -f -` without a second `--load` (depot appends a second output and
// fails with "multiple outputs currently unsupported"). Context-only stages stay
// cacheonly; unrelated union-closure targets are omitted. No bake HCL and no
// `[ -f … ]` fallback: depot-build names federated services (absent in a
// closure flatten), and bake.hcl's `target "release"` binds `tags = [IMAGE]`.
_c4_both_do:    (ci & {name: "c4", project: "p", dir: "d", deps: [":integrate:srcs"]}).cmd.builtin.do
_c4_strict:     strings.Contains(_c4_both_do, "set -e") & true
_c4_print_load: strings.Contains(_c4_both_do, "docker buildx bake --allow=fs.read=/monorepo -f - --load \"$@\" --print $t < \"$tmp/compose.yaml\" > \"$tmp/plan.json\"") & true
_c4_img_tag:    strings.Contains(_c4_both_do, "--set \"$s.tags=$tag\"") & true
_c4_bake_plan:  strings.Contains(_c4_both_do, "$bake -f - ") & true
_c4_no_dup_ld:  strings.Contains(_c4_both_do, "$bake -f - --load") & false
_c4_no_co:      strings.Contains(_c4_both_do, "--set \"*.output=type=cacheonly\"") & false
_c4_deps:       strings.Contains(_c4_both_do, "subsec == \"depends_on\"") & true
_c4_volumes:    strings.Contains(_c4_both_do, "subsec == \"volumes_from\"") & true
_c4_netmode:    strings.Contains(_c4_both_do, "subsec == \"network_mode\"") & true
_c4_no_hcl:     strings.Contains(_c4_both_do, ".hcl") & false
