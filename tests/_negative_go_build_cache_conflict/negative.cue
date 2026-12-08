// Go.#build.out must also reject conflicting bakeBuildCache + cacheOverlay.
package negative_go_build_cache_conflict

import Go "github.com/bonisoft3/bayt/stacks/go"

out: (Go.#build & {
	bakeBuildCache: true
	cacheOverlay:   true
}).out
