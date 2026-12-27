#!/usr/bin/env nu
# cache.nu — content-addressable cache for bayt targets.
#
# Wrap a cmd with restore-before-run + store-after-success. Cache key
# comes from fingerprint.nu's compute-fingerprint applied to the same
# manifest as fingerprint.nu's hash-stamp — single source of truth.
#
# Modes (composable; opt-in via flags from gen_taskfile's _cacheWrap):
#   default         exact-match restore + always run cmd
#   --full          exact-match restore + skip cmd  (gradle daemon escape hatch)
#   --similar       on miss, restore closest entry as warm starting state
#
# Backend (env-selected, first match wins):
#   BAYT_CACHE_URL       buchgr/bazel-remote HTTP (start with --disable_http_ac_validation;
#                        bazel-remote handles S3/GCS/Azure/depot.dev chaining itself)
#   BAYT_CACHE_REGISTRY  ORAS OCI registry (`oras` CLI required)
#   (none)               local FS at $BAYT_CACHE_DIR ($XDG_CACHE_HOME/bayt
#                        on *nix, $LOCALAPPDATA/bayt on Windows, or
#                        ~/.cache/bayt fallback)
#
# Other env knobs:
#   BAYT_CACHE_TOKEN     auth bearer for bazel-remote
#   BAYT_CACHE_BATCH     job-private directory for deferred HTTP publication
#   BAYT_CACHE_ENABLED   "false" bypasses the wrap entirely
#   BAYT_CACHE_MAX_SIZE  local-FS GC budget in bytes (default 10GB)
#   BAYT_CACHE_NO_GC     "true" skips gc at end of generate-bayt
#   BAYT_CACHE_GC_INTERVAL
#                        seconds between the walks `gc --if-due` makes
#                        (default 3600; 0 = every call)
#   BAYT_CACHE_DEBUG     path; appends one JSON record per invocation
#                        with the cache decision (for tests + debugging)
#   BAYT_CACHE_BRANCH    used by --similar's metadata scoring
#
# The contract, and how this per-target cache composes with a tool's own
# per-task cache: SPEC.md#the-cache.

use ./fingerprint.nu [compact-entry, compute-fingerprint, environment-pairs, test-inputs, manifest-fingerprint, manifest-root, masks-dep-input, outs-present, prep-wax, resolve-manifest, write-stamp]
use ./ignore.nu [to-regex]
use ./tools.nu [run-curl, run-oras]

# ============================================================================
# Similarity scoring (used by every backend's lookup path)
# ============================================================================
#
# Each cache entry carries three records, one per concern:
#   metadata.json      — {user, branch, ts} scoring metadata (PUT time;
#                        user from $env.USER, branch from
#                        $env.BAYT_CACHE_BRANCH, ts current timestamp)
#   srcs.manifest.json — [{path, hash}] the inputs fingerprint.nu saw
#                        (hash flavor is mode-dependent: git blob hash
#                        or raw sha256) — feeds --similar scoring
#   outs.manifest.json — [{path, size, sha256}] the payload contract,
#                        verified before any restore
# Entries missing either manifest are quarantined on hit — the schema
# has no legacy mode.
#
# Lookup ranks candidates by weighted intersection. Weights are fixed
# constants — promoting them to a per-project DSL is cheap if real
# usage shows projects want different trade-offs.
const WEIGHT_FILE   = 1.0
const WEIGHT_BRANCH = 30.0
const WEIGHT_USER   = 50.0
const WEIGHT_DAY    = 5.0

def current-meta [project: string, target: string]: nothing -> record {
	{
		project: $project,
		target: $target,
		user: ($env.USER? | default ""),
		branch: ($env.BAYT_CACHE_BRANCH? | default ""),
		ts: (date now | format date "%+"),
	}
}

# Score one candidate against the current state. Higher = better
# starting point. Returns 0 for entries with zero overlap (no shared
# files, no shared user/branch, different day) — caller filters those
# out.
def similarity-score [current: record, entry_meta: record, entry_inputs: record]: nothing -> float {
	let file_score = (
		$current.inputs | columns | reduce --fold 0.0 { |path, acc|
			let cur = ($current.inputs | get $path)
			let other = ($entry_inputs | get -o $path)
			if $other == $cur { $acc + $WEIGHT_FILE } else { $acc }
		}
	)
	let user_score   = if ($current.user   != "") and ($entry_meta.user?   == $current.user)   { $WEIGHT_USER   } else { 0.0 }
	let branch_score = if ($current.branch != "") and ($entry_meta.branch? == $current.branch) { $WEIGHT_BRANCH } else { 0.0 }
	let day_score    = if ($current.ts | str substring 0..10) == (($entry_meta.ts? | default "") | str substring 0..10) { $WEIGHT_DAY } else { 0.0 }
	$file_score + $user_score + $branch_score + $day_score
}

# ============================================================================
# Backend selection
# ============================================================================

def batch-dir []: nothing -> string {
	let dir = ($env.BAYT_CACHE_BATCH? | default "")
	if ($dir | is-not-empty) {
		let absolute = if $nu.os-info.name == "windows" { $dir =~ '^(?:[A-Za-z]:[\\/]|[\\/]{2})' } else { $dir | str starts-with "/" }
		if not $absolute { error make {msg: "BAYT_CACHE_BATCH must be an absolute path"} }
	}
	$dir
}

def backend []: nothing -> string {
	if (batch-dir | is-not-empty) { return "local" }
	if (($env.BAYT_CACHE_URL?      | default "") | is-not-empty) { return "bazel" }
	if (($env.BAYT_CACHE_REGISTRY? | default "") | is-not-empty) { return "oras"  }
	"local"
}

const VALID_REMOTE_MODES = ["readwrite", "deps-only", "none"]

def cache-enabled []: nothing -> bool {
	($env.BAYT_CACHE_ENABLED? | default "true") != "false"
}

def is-remote-backend []: nothing -> bool {
	(backend) in ["bazel", "oras"]
}

# Validate BAYT_CACHE_REMOTE (if set) or manifest cache.remote. Fails loudly on
# unknown values so typos never silently degrade caching behavior.
def remote-mode [m: record = {}]: nothing -> string {
	let env_mode = ($env.BAYT_CACHE_REMOTE? | default "")
	let mode = if ($env_mode | is-not-empty) { $env_mode } else { ($m.cache?.remote? | default "readwrite") }
	if not ($mode in $VALID_REMOTE_MODES) {
		error make { msg: $"cache.nu: invalid remote cache mode '($mode)' \(expected readwrite, deps-only, or none\)" }
	}
	$mode
}

# Append one JSON record per cache.nu invocation to BAYT_CACHE_DEBUG
# (if set). Used by tests and "why didn't this hit?" investigations
# to inspect the actual cache decision rather than guess from timing.
# Best-effort: a write failure would only lose telemetry, never block
# the build, so any error is silently dropped.
def debug-log [record: record] {
	let path = ($env.BAYT_CACHE_DEBUG? | default "")
	if ($path | is-empty) { return }
	try {
		mkdir ($path | path dirname)
		$"($record | to json --raw)\n" | save --append $path
	} catch { }
}

# Expand a list of glob patterns to a flat list of matched files.
# Used by every backend's put path. Empty patterns / no-matches yield
# []; malformed glob errors are swallowed (a rare case, not worth
# erroring the build over). Caller resolves files relative to cwd.
#
# `--no-dir` filters real directories but NOT symlinks-to-directories;
# Nuxt-style build trees can include those. The `path type == "file"`
# filter catches both — a file or a symlink-to-file.
# nu's glob parses `\` as an escape and `wax` treats `[*?\[\]{}()<>$]` as
# metacharacters, so escape the base directory while leaving `pat` unescaped.
def glob-pat [base: path, pat: string]: nothing -> string {
	let b = ($base | str replace -a '\' '/' | str replace -a -r '([*?\[\]{}()<>$])' '\$1')
	let p = ($pat | str replace -a '\' '/')
	if ($b | str ends-with "/") { $"($b)($p)" } else { $"($b)/($p)" }
}

def expand-braces [pat: string]: nothing -> list<string> {
	let m = ($pat | parse --regex '^(?<pre>(?:\\.|[^{}\\])*)\{(?<body>(?:\\.|[^{}\\])*,(?:\\.|[^{}\\])*)\}(?<post>.*)$')
	if ($m | is-empty) { return [$pat] }
	let r = $m.0
	$r.body | split row "," | each { |alt| expand-braces $"($r.pre)($alt)($r.post)" } | flatten
}

def normalize-dot-exclude [pat: string]: nothing -> string {
	let s = if $nu.os-info.name == "windows" { $pat | str replace -a '\' '/' } else { $pat }
	if ($s =~ '^(?:\./)+') {
		"/" + ($s | str replace -r '^(?:\./)+' '')
	} else {
		$s
	}
}

def wax-walk-prefix [pat: string]: nothing -> string {
	(prep-wax ($pat | str replace -r '^(?:\./)+' ''))
	| split row "/"
	| take while { |s| not ($s =~ '(?:^|[^\\])[*?\[{]') }
	| each { |s| ($s | str replace -a -r '\\(.)' '$1') + "/" }
	| str join
}

# Excludes are project-relative, while nu's `glob --exclude` matches relative to
# the pattern's literal prefix (`build/` in `build/**/*`). Rebase onto that
# prefix for walk-time pruning; `expand-globs` also filters expanded paths
# against the project-relative excludes directly so excludes with shallower
# prefixes or non-globbed literal outs never leak into cache entries.
def rebase-excludes [g: string, excludes: list<string>]: nothing -> list<string> {
	let prefix = (wax-walk-prefix $g)
	$excludes | each { |raw|
		let norm = (normalize-dot-exclude $raw)
		let e = ($norm | str trim --left --char '/')
		let anchored = ($norm | str starts-with "/") or ($e | str contains "/")
		if not $anchored {
			# Unanchored gitignore basename (`keep`) matches at any depth; `wax`
			# anchors plain `keep` to the walk root, so emit `**/keep` too.
			[$e $"**/($e)"]
		} else if ($prefix | is-empty) or ($e =~ '^\*\*($|/)') {
			[$e]
		} else if ($e | str starts-with $prefix) {
			[($e | str substring ($prefix | str length)..)]
		} else {
			let eprefix = (wax-walk-prefix $e)
			let erest = ($e | str substring ($eprefix | str length)..)
			if ($prefix | str starts-with $eprefix) and ($erest == "**" or ($erest | str starts-with "**/")) {
				[$erest]
			} else { [] }
		}
	}
	| flatten
	| where { |c| not ($c =~ '[\[\\]') }
	| each { |c| prep-wax ($c | str replace -r '/\*\*$' '/**/*') }
	| uniq
	| where { |w| try { glob "__bayt_wax_probe__" --no-dir --exclude [$w] | ignore; true } catch { false } }
}

def compile-exclude-rules [excludes: list<string>]: nothing -> record {
	if ($excludes | is-empty) { return {empty: true, any_re: "", dir_re: ""} }
	let rules = (
		$excludes
		| each { |e| expand-braces (normalize-dot-exclude $e) }
		| flatten
		| each { |e|
			let dir_only = ($e | str ends-with "/")
			let trimmed = ($e | str trim --right --char '/')
			if ($trimmed | is-empty) { null } else { {dir_only: $dir_only, re: (to-regex $trimmed)} }
		}
		| compact
	)
	if ($rules | is-empty) { return {empty: true, any_re: "", dir_re: ""} }
	{
		empty:  false
		any_re: ($rules | where { |r| not $r.dir_only } | get re | str join "|")
		dir_re: ($rules | get re | str join "|")
	}
}

def rel-excluded? [rel: string, rules: record]: nothing -> bool {
	if $rules.empty { return false }
	let segs = ($rel | split row "/")
	let n = ($segs | length)
	let anc_hit = if $n > 1 {
		1..($n - 1) | each { $in } | any { |k| (($segs | first $k | str join "/") =~ $rules.dir_re) }
	} else { false }
	let file_hit = if ($rules.any_re | is-empty) { false } else { $rel =~ $rules.any_re }
	$anc_hit or $file_hit
}

export def expand-globs [globs: list<string>, excludes: list<string>]: nothing -> list<string> {
	let cwd = (pwd)
	let norm_sep = { |s: string| if $nu.os-info.name == "windows" { $s | str replace -a '\' '/' } else { $s } }
	let rules = (compile-exclude-rules $excludes)
	let found = ($globs | each { |g|
		let norm = (do $norm_sep $g)
		let full = (($cwd | path join $g) | path expand --no-symlink)
		let lit = if (not ($norm =~ '[*?]')) and (($full | path type) == "file") { [$full] } else { [] }
		let glb = if ($norm =~ '[*?]') or ($norm =~ '\{[^{}]*,[^{}]*\}') {
			glob (prep-wax $norm) --no-dir --exclude (rebase-excludes $norm $excludes)
		} else if ($norm | str contains "[") or (($lit | is-empty) and ($nu.os-info.name != "windows") and ($norm | str contains '\')) {
			try { glob (prep-wax $norm) --no-dir --exclude (rebase-excludes $norm $excludes) } catch { [] }
		} else { [] }
		[...$lit ...$glb]
	} | flatten | uniq | where { |p| (($p | path expand --no-symlink | path type) == "file") })
	if $rules.empty {
		$found
	} else {
		$found | where { |p|
			let rel = (do $norm_sep ($p | path relative-to $cwd))
			not (rel-excluded? $rel $rules)
		}
	}
}

def path-matches-globs [rel: string, globs: list<string>, excludes: list<string> = []]: nothing -> bool {
	if ($globs | is-empty) { return false }
	let p = ($rel | str replace -a '\' '/' | str replace -r '^\./' '')
	let expanded_inc = ($globs | each { |g| expand-braces ((normalize-dot-exclude $g) | str trim --left --char '/') } | flatten)
	let inc_re = ($expanded_inc | each { |g| to-regex $g "docker" } | str join "|")
	if not ($p =~ $inc_re) { return false }
	not (rel-excluded? $p (compile-exclude-rules $excludes))
}

def expand-payload [
	outs_globs: list<string>,
	outs_exclude: list<string>,
	state_globs: list<string> = [],
	state_exclude: list<string> = [],
]: nothing -> list<string> {
	let out_files = (expand-globs $outs_globs $outs_exclude)
	let state_files = if ($state_globs | is-empty) { [] } else { expand-globs $state_globs $state_exclude }
	($out_files ++ $state_files | uniq)
}

# ============================================================================
# Local-FS backend
# ============================================================================

def local-root []: nothing -> path {
	# Resolution order:
	#   1. $BAYT_CACHE_DIR if set (explicit override)
	#   2. $XDG_CACHE_HOME/bayt if set (XDG-compliant *nix default)
	#   3. $LOCALAPPDATA/bayt if set (Windows-idiomatic; undefined on
	#      *nix and inside Linux containers, so the rung short-circuits
	#      there and resolution falls through to the XDG fallback)
	#   4. ~/.cache/bayt (XDG fallback — also the in-container default
	#      since BuildKit's bayt-cache mount lands at /root/.cache/bayt)
	let explicit = ($env.BAYT_CACHE_DIR? | default "")
	if ($explicit | is-not-empty) { return $explicit }
	let xdg = ($env.XDG_CACHE_HOME? | default "")
	if ($xdg | is-not-empty) { return ($xdg | path join "bayt") }
	let lad = ($env.LOCALAPPDATA? | default "")
	if ($lad | is-not-empty) { return ($lad | path join "bayt") }
	# Use $env.HOME (not $nu.home-dir) for stability across nu versions.
	# Windows path is handled by $LOCALAPPDATA above.
	$env.HOME | path join ".cache" "bayt"
}

# Exact test results are portable independently of the artifact store.
def test-entry [key: string]: nothing -> path {
	if $key !~ '^[0-9a-f]{64}$' { error make {msg: "invalid result fingerprint"} }
	(local-root) | path join tests $key
}

export def test-passed [key: string]: nothing -> bool {
	let marker = (test-entry $key | path join passed)
	($marker | path exists) and ((open --raw $marker) == $key)
}

export def record-test [key: string, --local] {
	write-stamp (test-entry $key | path join passed) $key
	if not $local and (batch-dir | is-not-empty) and (remote-mode) == "readwrite" {
		write-stamp (batch-dir | path join results $key) $key
	}
}

export def forget-test [key: string] {
	rm -rf (test-entry $key)
	forget-pending $key
}

def forget-pending [key: string] {
	if (batch-dir | is-not-empty) {
		for dir in [results payloads fetched] { rm -f (batch-dir | path join $dir $key) }
	}
}

# Local entry path, sharded by first 2 hash chars.
def local-entry [key: string]: nothing -> path {
	(local-root) | path join ($key | str substring 0..2) | path join $key
}

# Manifest keys are data, not paths: one spelling so an entry reads the same
# wherever it was written. Keys only — filesystem work stays native, since
# `path join` and `path dirname` parse separators rather than hand them to
# the OS.
def manifest-key [rel: string]: nothing -> string {
	$rel | str replace -a '\' '/'
}

def dst-inside-workspace? [cwd_exp: string, rel: string, --allow-dst-dir]: nothing -> bool {
	let cwd_segs = ($cwd_exp | path split)
	let dst = ($cwd_exp | path join $rel)
	let dst_ltype: any = ($dst | path expand --no-symlink | path type)
	if $dst_ltype == "dir" and (not $allow_dst_dir) {
		return false
	}
	if $dst_ltype == "symlink" {
		if not (($dst | path exists) and (($dst | path expand | path type) == "file")) {
			return false
		}
		let dst_segs = ($dst | path expand | path split)
		if not ((($dst_segs | length) >= ($cwd_segs | length)) and (($dst_segs | first ($cwd_segs | length)) == $cwd_segs)) {
			return false
		}
	}
	mut anc = ($dst | path dirname)
	while $anc != $cwd_exp and ($anc | str length) > ($cwd_exp | str length) {
		let ltype: any = ($anc | path expand --no-symlink | path type)
		if $ltype != null {
			if not (($anc | path exists) and (($anc | path expand | path type) == "dir")) {
				return false
			}
			let exp_segs = ($anc | path expand | path split)
			if not ((($exp_segs | length) >= ($cwd_segs | length)) and (($exp_segs | first ($cwd_segs | length)) == $cwd_segs)) {
				return false
			}
		}
		$anc = ($anc | path dirname)
	}
	true
}

# Copy every file under <outs_dir>/** matching optional include/exclude globs
# into the corresponding cwd path, creating parent dirs as needed. Missing
# <outs_dir> is a valid hit — that is what an empty outs list stores. Used by
# the local-FS restore paths (exact and warm). ok=false means the workspace was
# left without a partial restore in it; the caller treats that as a miss.
def restore-outs-from [outs_dir: path, include_globs: list<string> = [], exclude_globs: list<string> = []]: nothing -> record {
	if not ($outs_dir | path exists) { return {ok: true, paths: []} }
	let cwd = (pwd | path expand)
	# Canonicalize so symlink-resolved glob results stay relative to base.
	let base = ($outs_dir | path expand)
	let all_srcs = (glob (glob-pat $base "**/*") --no-dir | where { |p| (($p | path expand --no-symlink | path type) == "file") })
	let srcs = if ($include_globs | is-empty) { $all_srcs } else {
		$all_srcs | where { |src|
			let rel = (manifest-key ($src | path relative-to $base))
			path-matches-globs $rel $include_globs $exclude_globs
		}
	}
	# Preflight type and symlink-escape conflicts before mutating the workspace.
	for src in $srcs {
		let rel = ($src | path relative-to $base)
		if not (dst-inside-workspace? $cwd $rel) {
			return {ok: false, paths: []}
		}
	}
	mut rels = []
	mut i = 0
	for src in $srcs {
		let rel = (manifest-key ($src | path relative-to $base))
		let dst = ($cwd | path join ($src | path relative-to $base))
		let mkdir_err = (try { mkdir ($dst | path dirname); null } catch { |e| $e.msg })
		if $mkdir_err != null {
			for prev in ($srcs | first $i) { rm -f ($cwd | path join ($prev | path relative-to $base)) }
			print -e $"BAYT_CACHE warn: restore aborted mid-copy, outs cleared: ($mkdir_err)"
			return {ok: false, paths: []}
		}
		let copy_err = (try {
			if (($dst | path expand --no-symlink | path type) != null) { rm -f $dst }
			cp -f $src $dst
			null
		} catch { |e| $e.msg })
		if $copy_err != null {
			for prev in ($srcs | first ($i + 1)) { rm -f ($cwd | path join ($prev | path relative-to $base)) }
			print -e $"BAYT_CACHE warn: restore aborted mid-copy, outs cleared: ($copy_err)"
			return {ok: false, paths: []}
		}
		$rels ++= [$rel]
		$i = $i + 1
	}
	{ok: true, paths: $rels}
}

# Verify an entry against its outs.manifest.json: every recorded file
# present with matching size; BAYT_CACHE_VERIFY=full re-hashes content
# (one read pass — bitrot check). Both manifests are required — a
# failing or pre-schema entry degrades to a miss, never an error: the
# caller quarantines and reruns the cmd.
def local-verify [entry: path]: nothing -> bool {
	let mpath = ($entry | path join "outs.manifest.json")
	if not ($mpath | path exists) { return false }
	if not (($entry | path join "srcs.manifest.json") | path exists) { return false }
	let base = ($entry | path join "outs")
	let full = (($env.BAYT_CACHE_VERIFY? | default "") == "full")
	for r in (open --raw $mpath | from json) {
		let f = ($base | path join $r.path)
		if ($f | path type) != "file" { return false }
		if ((ls $f | first | get size | into int) != $r.size) { return false }
		if $full and ((open --raw $f | hash sha256) != $r.sha256) { return false }
	}
	true
}

# Restore from a local entry. Returns true on hit (restored) or false
# on entry-missing/corrupt (corrupt entries are quarantined so the
# next run doesn't re-trip). Errors during the copy itself bubble up
# to the caller's try/catch as warnings (broken cache shouldn't block
# the build).
def local-get [key: string, include_globs: list<string> = [], exclude_globs: list<string> = [], test: bool = false]: nothing -> record {
	let entry = if $test { test-entry $key } else { local-entry $key }
	if not ($entry | path exists) { return {hit: false, paths: []} }
	if not (local-verify $entry) {
		print -e $"BAYT_CACHE warn: corrupt entry quarantined: ($entry | path basename)"
		rm -rf $entry
		return {hit: false, paths: []}
	}
	let r = (restore-outs-from ($entry | path join "outs") $include_globs $exclude_globs)
	{hit: $r.ok, paths: $r.paths}
}

# Store an entry locally. Atomic via tempdir + rename. Skip on already-published
# verified entries (winner-takes-all race semantics); quarantine corrupt ones.
def local-put [key: string, e: record] {
	let test = ($e.test? | default false)
	if $e.compact { record-test $key --local=(not $e.share); return }
	let entry = if $test { test-entry $key } else { local-entry $key }
	if ($entry | path exists) {
		if (local-verify $entry) { return }
		print -e $"BAYT_CACHE warn: corrupt entry quarantined before publish: ($entry | path basename)"
		rm -rf $entry
	}

	let tmp_root = ((local-root) | path join "_tmp")
	mkdir $tmp_root
	let tmp = ($tmp_root | path join (random uuid))
	let outs_tmp = ($tmp | path join "outs")
	mkdir $outs_tmp

	let cwd = (pwd)
	# outs.manifest.json — the entry's own contract: {path, size, sha256}
	# per payload file, verified by local-verify before any restore.
	# metadata.json records what went IN (inputs, for --similar); this
	# records what must come OUT.
	mut rows = []
	for src in (expand-payload $e.outs $e.outs_exclude ($e.state? | default []) ($e.state_exclude? | default [])) {
		let rel = ($src | path relative-to $cwd)
		let dst = ($outs_tmp | path join $rel)
		mkdir ($dst | path dirname)
		cp $src $dst
		$rows = ($rows | append {
			path:   (manifest-key $rel),
			size:   (ls $src | first | get size | into int),
			sha256: (open --raw $src | hash sha256),
		})
	}
	$rows | to json | save -f ($tmp | path join "outs.manifest.json")
	($e.inputs | transpose path hash) | to json | save -f ($tmp | path join "srcs.manifest.json")
	cp $e.manifest ($tmp | path join "manifest.json")
	$e.meta | to json | save -f ($tmp | path join "metadata.json")

	mkdir ($entry | path dirname)
	# The path-exists check catches the common race; mv inside try
	# catches the narrow TOCTOU window where another writer publishes
	# between the check and the rename. On macOS, `mv tmp existing-dir`
	# would otherwise move tmp INSIDE existing-dir (silent corruption-
	# by-litter) instead of failing — wrapping in try makes either OS
	# safe. Loser cleans up its tempdir; winner's entry stands.
	if ($entry | path exists) {
		rm -rf $tmp
	} else {
		try { mv $tmp $entry } catch { rm -rf $tmp }
	}
}

# Walk every local entry, score against `current` meta, return the
# best match (with scoring details) if its score > 0. Used on
# exact-key miss to pick a warm starting state — gradle/cargo/etc.
# validate restored state on every invocation so a "close enough"
# entry is safe to restore (worst case: tool re-does more work than
# a perfect match would).
#
# Returns: { entry: path, score: float, candidate_count: int,
#            winner_meta: record } on hit, or null on no candidates.
def local-similar [current: record]: nothing -> any {
	let root = (local-root)
	if not ($root | path exists) { return null }
	let scored = (
		glob (glob-pat $root "*/*") --no-symlink --no-file
		| where { |p| ($p | path basename) != "_tmp" }
		| each { |entry|
			let meta_path = ($entry | path join "metadata.json")
			if not ($meta_path | path exists) { return null }
			let meta = (try { open --raw $meta_path | from json } catch { return null })
			# Different (project, target) entries share storage but
			# never share inputs in any meaningful way.
			if ($meta.project? | default "") != $current.project { return null }
			if ($meta.target?  | default "") != $current.target  { return null }
			let srcs_path = ($entry | path join "srcs.manifest.json")
			if not ($srcs_path | path exists) { return null }
			let entry_inputs = (try {
				open --raw $srcs_path | from json | each { |r| {$r.path: $r.hash} } | into record
			} catch { return null })
			{ entry: $entry, meta: $meta, score: (similarity-score $current $meta $entry_inputs) }
		}
		| where { |x| $x != null and $x.score > 0 }
		| sort-by score --reverse
	)
	if ($scored | is-empty) { null } else {
		let winner = ($scored | first)
		{
			entry: $winner.entry,
			score: $winner.score,
			candidate_count: ($scored | length),
			winner_meta: $winner.meta,
		}
	}
}

# ============================================================================
# buchgr/bazel-remote HTTP cache backend
#
# Split storage. Addressing payload by content stores and transfers a file
# shared by two entries once, the common case since most outs survive a
# rebuild, and keeps raw bytes where a single-blob entry would need an
# encoding wrapper.
#   /cas/<sha256>  one blob per payload file, addressed by its content
#   /ac/<key>      the entry: JSON [{path, size, sha256, exec}]
#
# The entry is not a REAPI ActionResult, so bazel-remote must run with
# `--disable_http_ac_validation`. The CAS half needs no such flag:
# bazel-remote validates uploads against the digest in the URL and rejects
# a mismatch, so a corrupted blob can never be stored under a good name.
#
#   bazel-remote --dir <path> --max_size <gb> --disable_http_ac_validation
#
# Eviction is bazel-remote's job (--max_size); cache.nu's gc subcommand is
# local-FS only and won't touch this backend. An entry whose blobs were
# evicted degrades to a miss.
# ============================================================================

def bazel-url []: nothing -> string { $env.BAYT_CACHE_URL? | default "" }

def bazel-headers []: nothing -> record {
	let token = ($env.BAYT_CACHE_TOKEN? | default "")
	if ($token | is-empty) { {} } else { { Authorization: $"Bearer ($token)" } }
}

# Entry address. Folds a format tag into the key so a client speaking a
# different entry format lands on its own slot and misses, rather than
# fetching a body it cannot parse. Re-hashed to stay 64 hex chars, which is
# what bazel-remote's URL parsing accepts.
def bazel-ac-key [key: string]: nothing -> string {
	$"bayt-ac-v2:($key)" | hash sha256
}

# Owner's exec bit. Tracked per file rather than the full mode because
# that is the only bit that changes how a restored artifact behaves —
# the same choice REAPI's OutputFile.is_executable makes.
def is-exec [f: path]: nothing -> bool {
	(ls -l $f | first | get mode | str substring 0..<3 | str contains "x")
}

# The messages at the leaves of an error tree. par-each wraps a failure
# in "Eval block failed with pipeline input", which names no cause.
def error-leaves [d: record]: nothing -> string {
	let inner = ($d.inner? | default [])
	if ($inner | is-empty) { $d.msg } else { $inner | each { |i| error-leaves $i } | str join "; " }
}

# A value in curl's config syntax.
def curl-quote [v: string]: nothing -> string {
	$"\"($v | str replace -a '\' '\\' | str replace -a '"' '\"')\""
}

# One curl run for many transfers, multiplexed over HTTP/2. The config file
# keeps the token out of argv, and curl does not forward it across a redirect
# to another host. --retry redoes a transfer the server answers with a
# transient status (408, 429, 500, 502, 503, 504) or a timeout, each on its
# own: a hosted cache drops an odd PUT under load, and that one 500 failed the
# whole build after its command had already passed. Every transfer here is
# safe to repeat — a GET or HEAD, or a PUT of a blob to its content address.
def bazel-curl [flags: list<string>, lines: list<string>]: nothing -> record {
	let auth = (bazel-headers | transpose name value | each { |h| $"header = (curl-quote $"($h.name): ($h.value)")" })
	let dir = (mktemp -d)
	let cfg = ($dir | path join "curl.cfg")
	$auth ++ $lines | str join "\n" | save -f $cfg
	let res = (do { run-curl --globoff --parallel --parallel-max 64 --silent --show-error --retry 3 ...$flags --config $cfg } | complete)
	rm -rf $dir
	$res
}

# A remote action may arrive as bytes or text. Only an actual empty
# JSON array can satisfy a file-free check.
def action-rows [body: any] {
	let rows = try { $body | into binary | decode utf-8 | from json --strict } catch { return null }
	if ($rows | describe) !~ '^(list|table)<' { return null }
	for row in $rows {
		if ($row | describe) !~ '^record' or (unsafe-rel-path? $row.path?) { return null }
		if ($row.sha256? | describe) != "string" or $row.sha256 !~ '^[0-9a-f]{64}$' { return null }
		if ($row.size? | describe) != "int" or $row.size < 0 { return null }
		if $row.exec? != null and ($row.exec | describe) != "bool" { return null }
	}
	$rows
}

export def "main prefetch" [...keys: string] {
	if (batch-dir | is-empty) or (bazel-url | is-empty) { error make {msg: "prefetch needs BAYT_CACHE_BATCH and BAYT_CACHE_URL"} }
	restore-results $keys
}

def fetched [key: string] {
	(batch-dir) | path join fetched $key
}

export def restore-results [keys: list] {
	if (batch-dir | is-empty) or (bazel-url | is-empty) or not (cache-enabled) or (remote-mode) != "readwrite" { return }
	let missing = ($keys | uniq | where {|k| not (test-passed $k) and not (fetched $k | path exists) })
	if ($missing | is-empty) { return }
	let dir = (mktemp -d)
	let lines = ($missing | each {|k| [
		$"url = (curl-quote $"(bazel-url)/ac/(bazel-ac-key $k)")"
		$"output = (curl-quote ($dir | path join $k))"
	] } | flatten)
	let res = (bazel-curl [--location --max-time 15 --write-out "%{exitcode} %{http_code} %{url}\n"] $lines)
	let responses = ($res.stdout | lines | parse "{exit} {code} {url}")
	let ok = ($responses | where {|r| $r.exit == "0" and $r.code == "200" } | get url)
	let errors = ($responses | where {|r| $r.code not-in ["200" "404"] } | get code | uniq)
	mut hits = 0
	for k in $missing {
		let file = ($dir | path join $k)
		if $"(bazel-url)/ac/(bazel-ac-key $k)" in $ok and ($file | path exists) {
			let rows = (action-rows (open --raw $file))
			if $rows == null { continue }
			if ($rows | is-empty) {
				record-test $k --local
			} else {
				write-stamp (fetched $k) ($rows | to json -r)
			}
			$hits += 1
		}
	}
	rm -rf $dir
	print -e $"BAYT_CACHE BULK restored ($hits)/($missing | length)"
	if $res.exit_code != 0 or ($errors | is-not-empty) or ($responses | any {|r| $r.exit != "0" }) {
		print -e $"BAYT_CACHE warn: incomplete lookup ($errors | str join ',') ($res.stderr | str trim) — uncached actions will run"
	}
}

def upload-batch [items: list, --blobs] {
	if ($items | is-empty) { return }
	let sink = if $nu.os-info.name == "windows" { "NUL" } else { "/dev/null" }
	let lines = ($items | each {|item| [
		$"url = (curl-quote $item.url)"
		$"upload-file = (curl-quote $item.file)"
		$"output = (curl-quote $sink)"
	] } | flatten)
	let flags = if $blobs { [--header "Content-Type: application/octet-stream"] } else { [--header "Content-Type: application/json" --max-time "30"] }
	let res = (bazel-curl ([--fail --write-out "%{exitcode} %{http_code}\n"] ++ $flags) $lines)
	let accepted = ($res.stdout | lines | where $it =~ '^0 2[0-9]{2}$' | length)
	if $res.exit_code != 0 or $accepted != ($items | length) {
		error make {msg: $"cache upload accepted ($accepted)/($items | length): ($res.stderr | str trim)"}
	}
}

# Queue references to immutable snapshots. A later target can overwrite the
# workspace before publication, including outputs shared with its dependencies.
def queue-payload [key: string, e: record] {
	if not $e.share or $e.compact or (batch-dir | is-empty) { return }
	let kind = if $e.test { "report" } else if ($e.similar? | default false) and $e.meta.scope? != null { "similar" } else { "regular" }
	write-stamp (batch-dir | path join payloads $key) $kind
}

def publish-batch [results_only: bool] {
	if not (cache-enabled) or (remote-mode) != "readwrite" { return }
	if (batch-dir | is-empty) or (bazel-url | is-empty) { error make {msg: "bulk publication needs BAYT_CACHE_BATCH and BAYT_CACHE_URL"} }
	let root = (batch-dir)
	let results = ($root | path join results)
	let payloads = ($root | path join payloads)
	let actions = ($root | path join actions)
	let empty = ($root | path join empty)
	mkdir $actions
	'[]' | save -f $empty
	mut entries = []
	mut blobs = []
	mut pointers = []
	if ($results | path exists) {
		for key in (ls $results | get name | path basename) {
			if (test-passed $key) and (open --raw ($results | path join $key)) == $key {
				$entries ++= [{url: $"(bazel-url)/ac/(bazel-ac-key $key)", file: $empty}]
			}
		}
	}
	if not $results_only and ($payloads | path exists) {
		for key in (ls $payloads | sort-by modified | get name | path basename) {
			if $key !~ '^[0-9a-f]{64}$' { error make {msg: "invalid pending fingerprint"} }
			let kind = (open --raw ($payloads | path join $key))
			let entry = if $kind == "report" { test-entry $key } else { local-entry $key }
			let base = ($entry | path join outs | path expand)
			let rows = (open --raw ($entry | path join outs.manifest.json) | from json | each {|r|
				if (unsafe-rel-path? $r.path) or not (dst-inside-workspace? $base $r.path) { error make {msg: "unsafe cached output"} }
				let src = ($base | path join $r.path)
				if (open --raw $src | hash sha256) != $r.sha256 { error make {msg: $"corrupt cached output ($key)"} }
				$r | upsert exec (is-exec $src)
			})
			$blobs ++= ($rows | each {|r| {sha256: $r.sha256, path: ($base | path join $r.path)} })
			let file = ($actions | path join $key)
			$rows | to json -r | save -f $file
			$entries ++= [{url: $"(bazel-url)/ac/(bazel-ac-key $key)", file: $file}]
			if $kind == "similar" and ($rows | is-not-empty) {
				let meta = (open --raw ($entry | path join metadata.json) | from json)
				let inputs = (open --raw ($entry | path join srcs.manifest.json) | from json | each {|r| {$r.path: $r.hash} } | into record)
				let pointer = ($actions | path join $"($key).pointer")
				{key: $key, meta: $meta, inputs: $inputs} | to json -r | save -f $pointer
				$pointers ++= (bazel-pointers $meta | each {|url| {url: $url, file: $pointer} })
			}
		}
	}
	bazel-upload "" $blobs
	upload-batch $entries
	upload-batch ($pointers | reverse | uniq-by url)
	print -e $"BAYT_CACHE BULK published ($entries | length)"
}

def bazel-fetch [stage: string, rows: list<record>]: nothing -> nothing {
	if ($rows | is-empty) { return }
	let lines = ($rows | each { |r| [
		$"url = (curl-quote $"(bazel-url)/cas/($r.sha256)")"
		$"output = (curl-quote ($stage | path join $r.path))"
	] } | flatten)
	let res = (bazel-curl [--fail --location --create-dirs] $lines)
	if $res.exit_code != 0 { error make { msg: $"cas fetch: ($res.stderr | str trim)" } }
}

# Uploads the blobs the CAS lacks: a HEAD pass finds them, since a blob left
# by an earlier build is the common case, then a PUT pass sends them. HEAD
# redirects stay unfollowed: a server that fronts object storage (depot)
# answers a present blob with a 303 to a URL presigned for GET only, where a
# HEAD draws 403. `upload-file` sends Content-Length, which bazel-remote's CAS
# handler needs to verify the digest.
def bazel-upload [cwd: string, rows: list<record>]: nothing -> nothing {
	let blobs = ($rows | uniq-by sha256)
	if ($blobs | is-empty) { return }
	let sink = (if $nu.os-info.name == "windows" { "NUL" } else { "/dev/null" })
	let probe = (bazel-curl [--head --write-out "%{http_code} %{url}\n"] ($blobs | each { |r| [
		$"url = (curl-quote $"(bazel-url)/cas/($r.sha256)")"
		$"output = (curl-quote $sink)"
	] } | flatten))
	if $probe.exit_code != 0 { error make { msg: $"cas probe: ($probe.stderr | str trim)" } }
	let present = ($probe.stdout | lines | parse "{code} {url}"
		| where { |l| ($l.code | into int) >= 200 and ($l.code | into int) < 400 }
		| each { |l| $l.url | split row "/" | last })
	let missing = ($blobs | where { |r| $r.sha256 not-in $present })
	if ($missing | is-empty) { return }
	upload-batch --blobs ($missing | each {|r|
		{url: $"(bazel-url)/cas/($r.sha256)", file: ($cwd | path join $r.path)}
	})
}

export def unsafe-rel-path? [p: any]: nothing -> bool {
	if ($p | describe) != "string" or ($p | is-empty) { return true }
	let norm = ($p | str replace -a '\' '/')
	if ($norm | str starts-with "/") or ($norm =~ '^[A-Za-z]:') { return true }
	if ($norm | split row "/" | any { |seg| ($seg | is-empty) or ($seg =~ '^\.+$') }) { return true }
	let anchor = ((pwd) | path expand --no-symlink)
	let a_segs = ($anchor | path split)
	let p_segs = ($anchor | path join $p | path expand --no-symlink | path split)
	not ((($p_segs | length) > ($a_segs | length)) and (($p_segs | first ($a_segs | length)) == $a_segs))
}

def bazel-get [key: string, include_globs: list<string> = [], exclude_globs: list<string> = []]: nothing -> record {
	let body = if (batch-dir | is-not-empty) and (fetched $key | path exists) {
		open --raw (fetched $key)
	} else {
		try { http get --headers (bazel-headers) --raw $"(bazel-url)/ac/(bazel-ac-key $key)" } catch { return {hit: false, paths: []} }
	}
	let rows = (action-rows $body)
	if $rows == null { return {hit: false, paths: []} }

	let rows = if ($include_globs | is-empty) { $rows } else {
		$rows | where { |r| path-matches-globs $r.path $include_globs $exclude_globs }
	}

	let cwd = (pwd | path expand)
	if ($rows | any { |r| not (dst-inside-workspace? $cwd $r.path --allow-dst-dir) }) {
		return {hit: false, paths: []}
	}
	# Fetch only what the workspace lacks. A warm worktree after an
	# unrelated edit differs in a handful of outs, so this is the
	# difference between refetching a payload and refetching nothing.
	let missing = ($rows | where { |r|
		let dst = ($cwd | path join $r.path)
		if (($dst | path expand --no-symlink | path type) != "file") { true } else { (open --raw $dst | hash sha256) != $r.sha256 }
	})

	# Stage, then publish: nothing enters the workspace until every blob has
	# arrived.
	let stage = (mktemp -d)
	let ok = try {
		bazel-fetch $stage $missing
		$missing | par-each { |r|
			let tmp = ($stage | path join $r.path)
			# bazel-remote rejects a blob whose stored size disagrees, but it
			# fronts S3/GCS and proxies to other caches, and a short read from
			# the chain behind it arrives as a valid response.
			if ((ls $tmp | first | get size | into int) != $r.size) {
				error make { msg: $"cas blob ($r.sha256) for ($r.path): size mismatch" }
			}
			if (($env.BAYT_CACHE_VERIFY? | default "") == "full") and ((open --raw $tmp | hash sha256) != $r.sha256) {
				error make { msg: $"cas blob ($r.sha256) for ($r.path): content mismatch" }
			}
		} | ignore
		true
	} catch { |e|
		print -e $"BAYT_CACHE warn: restore aborted, workspace untouched: (error-leaves $e.details)"
		false
	}
	if not $ok { rm -rf $stage; return {hit: false, paths: []} }

	# A landed `mv` cannot be undone, so recovery clears every declared out
	# rather than reconciling a partial mix. It assumes the cmd regenerates
	# an out that is absent — true of gradle, go and turbo; a tool that
	# trusts its own incremental state without checking output presence
	# would leave the hole, and the store that follows would publish it.
	let published = try {
		for r in $missing {
			let dst = ($cwd | path join $r.path)
			mkdir ($dst | path dirname)
			# POSIX `mv file dir` lands the file inside the directory and
			# raises nothing.
			let dst_ltype: any = ($dst | path expand --no-symlink | path type)
			if $dst_ltype == "dir" { rm -rf $dst } else if $dst_ltype != null { rm -f $dst }
			mv --force ($stage | path join $r.path) $dst
		}
		true
	} catch { |e|
		for r in $rows { rm -rf ($cwd | path join $r.path) }
		print -e $"BAYT_CACHE warn: restore aborted mid-publish, outs cleared: ($e.msg)"
		false
	}
	rm -rf $stage
	if not $published { return {hit: false, paths: []} }

	# Mode is not covered by the content digest, so a file skipped by the
	# digest check can carry a stale bit in either direction — and `save`
	# truncates in place, leaving a fetched file the mode it already had.
	if $nu.os-info.name != "windows" {
		for r in $rows {
			let p = ($cwd | path join $r.path)
			if ($r.exec? | default false) { ^chmod +x $p } else { ^chmod -x $p }
		}
	}
	{hit: true, paths: ($rows | get path)}
}

def bazel-put [key: string, e: record] {
	let cwd = (pwd)
	let files = (expand-payload $e.outs $e.outs_exclude ($e.state? | default []) ($e.state_exclude? | default []))
	# An empty outs list is a real entry, not a skip: it records "this ran
	# on these inputs", which is what --full consults.
	let rows = ($files | par-each { |f|
		{
			path:   (manifest-key ($f | path relative-to $cwd)),
			size:   (ls $f | first | get size | into int),
			sha256: (open --raw $f | hash sha256),
			exec:   (is-exec $f),
		}
	})
	# Every blob before the entry, never the reverse: the entry is what
	# makes the payload reachable, so publishing it first would expose a
	# key whose blobs a concurrent reader cannot fetch.
	bazel-upload $cwd $rows
	(http put --headers (bazel-headers) --content-type "application/json"
		$"(bazel-url)/ac/(bazel-ac-key $key)" ($rows | to json --raw))
}

# ============================================================================
# ORAS OCI registry backend
#
# Each entry pushed as an OCI artifact tagged <project>-<target>-<hash[0:16]>.
# Including project + target in the tag means a shared registry across
# many projects keeps entries human-browsable (the OCI tag list shows
# what's cached for what); the truncated content hash disambiguates
# different inputs to the same target. ORAS handles transport, manifest
# creation, content addressing on its own; we just shell out. Registry's
# GC policy (e.g. GCR's untagged-image cleanup) handles eviction.
# ============================================================================

def oras-ref [project: string, target: string, key: string]: nothing -> string {
	let short = ($key | str substring 0..16)
	# OCI tag charset: [a-zA-Z0-9._-], max 128. project + target both
	# already pass this constraint by bayt's own naming rules
	# (slash→underscore on dirs, alphanum verbs).
	$"($env.BAYT_CACHE_REGISTRY?):($project)-($target)-($short)"
}

def oras-get [project: string, target: string, key: string, include_globs: list<string> = [], exclude_globs: list<string> = []]: nothing -> record {
	if (which oras | is-empty) {
		error make { msg: "cache.nu: BAYT_CACHE_REGISTRY set but `oras` CLI not on PATH" }
	}
	let ref = (oras-ref $project $target $key)
	let exists = (do { run-oras manifest fetch $ref } | complete)
	if $exists.exit_code != 0 { return {hit: false, paths: []} }
	if ($include_globs | is-empty) {
		run-oras pull $ref --output .
		return {hit: true, paths: []}
	}
	let cwd = (pwd)
	let stage = (mktemp -d | path expand)
	let pull_res = try {
		run-oras pull $ref --output $stage
		{ok: true, err: ""}
	} catch { |e|
		{ok: false, err: $e.msg}
	}
	if not $pull_res.ok {
		rm -rf $stage
		error make { msg: $pull_res.err }
	}
	let pairs = (do { cd $stage; expand-globs $include_globs $exclude_globs } | each { |src|
		let rel = (manifest-key ($src | path relative-to $stage))
		{src: $src, rel: $rel, dst: ($cwd | path join ($src | path relative-to $stage))}
	})
	mut moved = []
	mut failed_msg = ""
	for p in $pairs {
		let step = try {
			mkdir ($p.dst | path dirname)
			if ($p.dst | path exists) and (($p.dst | path type) != "file") { rm -rf $p.dst }
			mv --force $p.src $p.dst
			{ok: true, err: ""}
		} catch { |e|
			{ok: false, err: $e.msg}
		}
		if not $step.ok {
			$failed_msg = $step.err
			break
		}
		$moved = ($moved | append $p.dst)
	}
	rm -rf $stage
	if not ($failed_msg | is-empty) {
		for dst in $moved { rm -rf $dst }
		print -e $"BAYT_CACHE warn: ORAS state restore aborted mid-publish, partial state cleared: ($failed_msg)"
		return {hit: false, paths: []}
	}
	{hit: true, paths: ($pairs | get rel)}
}

def oras-put [project: string, target: string, key: string, e: record] {
	if (which oras | is-empty) {
		error make { msg: "cache.nu: BAYT_CACHE_REGISTRY set but `oras` CLI not on PATH" }
	}
	let cwd = (pwd)
	let files = (expand-payload $e.outs $e.outs_exclude ($e.state? | default []) ($e.state_exclude? | default []) | each { |f| $f | path relative-to $cwd })
	if ($files | is-empty) { return }
	run-oras push (oras-ref $project $target $key) ...$files
}

# ============================================================================
# Backend dispatch
# ============================================================================

# A branch pointer preserves a branch's last warm build when another branch
# advances the shared pointer. Writers publish only after the exact AC entry.
def bazel-pointers [meta: record]: nothing -> list<string> {
	let branches = (["", $meta.branch] | uniq)
	$branches | each { |branch|
		let slot = (["bayt-similar-v1", $meta.scope, $branch] | to json --raw | hash sha256)
		$"(bazel-url)/ac/($slot)"
	}
}

def bazel-similar [current: record]: nothing -> any {
	let scored = (bazel-pointers $current | par-each { |url|
		try {
			let candidate = (http get --headers (bazel-headers) --raw $url | into binary | decode utf-8 | from json)
			if $candidate.meta.scope != $current.scope or $candidate.key !~ '^[0-9a-f]{64}$' { return null }
			{entry: $candidate.key, meta: $candidate.meta, score: (similarity-score $current $candidate.meta $candidate.inputs)}
		} catch { null }
	} | where score > 0 | uniq-by entry | sort-by score --reverse)
	if ($scored | is-empty) { return null }
	let best = ($scored | first)
	{entry: $best.entry, score: $best.score, candidate_count: ($scored | length), winner_meta: $best.meta}
}

# Backend dispatch.
#
# project + target are passed for ORAS tag construction and local-FS
# similarity scoping. Only local-FS persists `e.meta` (metadata.json
# beside the entry); bazel-remote and ORAS receive similarity pointers
# only when `--similar` is active.
def backend-get-result [project: string, target: string, key: string, include_globs: list<string> = [], exclude_globs: list<string> = []]: nothing -> record {
	match (backend) {
		"bazel" => (bazel-get $key $include_globs $exclude_globs)
		"oras"  => (oras-get  $project $target $key $include_globs $exclude_globs)
		_       => (local-get $key $include_globs $exclude_globs)
	}
}

def backend-get [m: record, key: string]: nothing -> bool {
	let test = ($m.cache?.test? | default false)
	if (compact-entry $m) and (backend) == "local" {
		if (remote-mode $m) == "readwrite" { restore-results [$key] }
		return (test-passed $key)
	}
	let hit = if $test and (backend) == "local" {
		(local-get $key [] [] true).hit
	} else {
		(backend-get-result $m.project $m.name $key).hit
	}
	let found = if not $hit and (batch-dir | is-not-empty) and (bazel-url | is-not-empty) and (remote-mode $m) == "readwrite" and (fetched $key | path exists) {
		(bazel-get $key).hit
	} else { $hit }
	$found and (not $test or (outs-present $m.outs.globs))
}

def backend-has [project: string, target: string, key: string]: nothing -> bool {
	match (backend) {
		"bazel" => (try { http get --headers (bazel-headers) --raw $"(bazel-url)/ac/(bazel-ac-key $key)" | is-not-empty } catch { false })
		"oras"  => {
			if (which oras | is-empty) {
				error make { msg: "cache.nu: BAYT_CACHE_REGISTRY set but `oras` CLI not on PATH" }
			}
			(do { run-oras manifest fetch (oras-ref $project $target $key) } | complete).exit_code == 0
		}
		_ => {
			let entry = (local-entry $key)
			if not ($entry | path exists) { return false }
			if (local-verify $entry) { return true }
			print -e $"BAYT_CACHE warn: corrupt entry quarantined: ($entry | path basename)"
			rm -rf $entry
			false
		}
	}
}

def backend-put [project: string, target: string, key: string, e: record] {
	if $e.test and not (outs-present $e.outs) {
		error make {msg: $"test ($target) did not produce its declared outputs"}
	}
	match (backend) {
		"bazel" => {
			bazel-put $key $e
			if ($e.similar? | default false) and (($e.outs | is-not-empty) or ($e.state? | default [] | is-not-empty)) {
				let candidate = ({key: $key, meta: $e.meta, inputs: $e.inputs} | to json --raw)
				for url in (bazel-pointers $e.meta) {
					http put --headers (bazel-headers) --content-type "application/json" $url $candidate | ignore
				}
			}
		}
		"oras"  => { oras-put  $project $target $key $e }
		_       => { local-put $key $e; queue-payload $key $e }
	}
}

# Find a "similar enough" cached entry to use as a warm starting
# state. Backend-specific:
#   * local-FS: walk all entries, score by weighted similarity
#   * bazel-remote: last successful entry on this branch and across branches
#   * ORAS: tag-listing-based enumeration (phase 3)
# Returns a record { entry, score, candidate_count, winner_meta } on
# hit, or null on no match. The structured shape supports debug
# tracing (BAYT_CACHE_DEBUG) without re-walking the cache.
def backend-similar [current: record]: nothing -> any {
	match (backend) {
		"local" => (local-similar $current)
		"bazel" => (bazel-similar $current)
		_ => null
	}
}

# Restore an entry's outs into the workspace from a backend-specific
# handle (a path for local-FS, a key for bazel/oras).
def backend-restore-from [handle: any]: nothing -> bool {
	match (backend) {
		"local" => {
			if (local-verify $handle) {
				(restore-outs-from ($handle | path join "outs")).ok
			} else {
				print -e $"BAYT_CACHE warn: corrupt entry quarantined: ($handle | path basename)"
				rm -rf $handle
				false
			}
		}
		"bazel" => (bazel-get $handle).hit
		_ => false
	}
}

# ============================================================================
# Run the wrapped cmd
# ============================================================================

# Run an external cmd, streaming its stdout/stderr live (no buffering),
# returning its exit code without blowing up the cache.nu process on
# non-zero exit.
#
# Three nushell quirks make this fiddly:
#   1. `do --ignore-errors { ^cmd }` zeros LAST_EXIT_CODE (treats the
#      ignored error as success), so we can't use it.
#   2. `^cmd | complete` captures stdout/stderr into a buffer — defeats
#      live progress for long-running cmds like gradle, so we can't
#      use it either.
#   3. `try { ^cmd } catch { }` keeps streaming AND preserves a non-zero
#      LAST_EXIT_CODE, BUT it does NOT reset LAST_EXIT_CODE if cmd
#      succeeded — it's an inherited value from the surrounding scope.
#      So if a *prior* `try { error make ... } catch { }` left
#      LAST_EXIT_CODE=1, a successful ^cmd inside try/catch leaves it
#      at 1 too, silently masking success as failure. Reset it to 0
#      first.
def run-cmd [cmd_args: list<string>]: nothing -> int {
	# nushell's --wrapped passes `--` through literally as the first
	# arg (unlike POSIX shells where the parser consumes it).
	let args = if ($cmd_args | length) > 0 and ($cmd_args | first) == "--" { $cmd_args | skip 1 } else { $cmd_args }
	if ($args | is-empty) { error make { msg: "cache.nu run: empty cmd (need '-- <cmd>')" } }
	$env.LAST_EXIT_CODE = 0
	try { ^($args | first) ...($args | skip 1) } catch { }
	$env.LAST_EXIT_CODE
}

# ============================================================================
# Subcommands
# ============================================================================

# A cross-project dep's runner is skipped where that project has no `.bayt`
# — right in a container, whose Dockerfile COPYs a dep's outs and never its
# `.bayt`, and wrong anywhere else. Either way the dep's outs must be on disk
# before this target runs, so a dep skipped where it should have built stops
# here instead of this target building on nothing. Not a cache concern, so
# BAYT_CACHE_ENABLED does not turn it off.
def assert-cross-deps-built [manifest: string]: nothing -> nothing {
	# An unreadable manifest is the bypass path's to report, not this check's.
	# Nothing else is read: the case this exists for is a dep whose .bayt, and
	# so whose manifest, is missing.
	let m = try { open --raw $manifest | from json } catch { return }
	let root = (manifest-root $manifest $m.dir)
	let missing = ($m.chainedDeps? | default []
		| where { |d| $d.dir != $m.dir and not ($d.name =~ "_(srcs|bayt)$") }
		| each { |d|
			let globs = ($d.outs?.globs? | default [] | where { |g| not ($g | str starts-with ".task/") })
			$d | upsert outs.globs $globs
		}
		| where { |d| not ($d.outs.globs | is-empty) }
		| where { |d|
			let dir = ($root | path join $d.dir)
			not (($dir | path exists) and (do { cd $dir; outs-present $d.outs.globs }))
		})
	if not ($missing | is-empty) {
		let names = ($missing | each { |d| $"($d.dir):($d.name)" } | str join ", ")
		error make { msg: $"cross deps left no outs: ($names). A dep is skipped where its project has no .bayt; if it should build here, that .bayt is missing." }
	}
}

# Restore missing `state.cache: true` state from same-project chainedDeps
# using `.task/bayt/<dep>.hash` already baked into the stage (e.g.
# `FROM :build` -> `integrate` at `compose up` runtime where BuildKit mounts
# are absent). Restores ONLY the dependency's declared state globs (minus
# state.exclude) so ordinary dep outs rebuilt downstream are never overwritten,
# and tracks restored snapshot keys per dep in `.task/bayt/.state-restored/<dep>.key`.
def restore-dep-states [manifest: string, m: record]: nothing -> nothing {
	let root = (manifest-root $manifest $m.dir)
	let dir = ($m.dir? | default "")
	# Anchor relative BAYT_CACHE_DIR before any `cd $base` changes cwd.
	let abs_local_root = (if (backend) == "local" { (local-root) | path expand } else { "" })
	let seen_names = ($m.chainedDeps? | default []
		| where { |d| $d.dir == $dir and not ($d.name =~ '_(srcs|bayt)$') }
		| each { |d| $d.name | str replace -r '_outs$' '' }
		| uniq)
	for name in $seen_names {
		let base = (if ($dir | is-empty) or ($dir == ".") { $root } else { $root | path join $dir })
		let dep = ($base | path join ".bayt" $"bayt.($name).json")
		if not ($dep | path exists) { continue }
		let dm = (open --raw $dep | from json)
		if not ($dm.state?.cache? | default false) { continue }
		let state_globs = ($dm.state?.globs? | default [])
		if ($state_globs | is-empty) { continue }
		let stamp = ($base | path join ".task" "bayt" $"($name).hash")
		if not ($stamp | path exists) { continue }
		let dep_key = (open $stamp | str trim)
		if ($dep_key | is-empty) { continue }
		let state_excludes = ($dm.state?.exclude? | default [])
		let marker = ($base | path join ".task" "bayt" ".state-restored" $"($name).json")
		let prev = (try { open --raw $marker | from json } catch { null })
		let already_restored = (
			$prev != null
			and ($prev.key? == $dep_key)
			and (($prev.paths? | default []) | all { |rel| ($base | path join $rel | path type) == "file" })
		)
		if $already_restored { continue }
		let get_env = (if ($abs_local_root | is-not-empty) { { BAYT_CACHE_DIR: $abs_local_root } } else { {} })
		let res = try {
			with-env $get_env {
				do { cd $base; backend-get-result $dm.project $dm.name $dep_key $state_globs $state_excludes }
			}
		} catch { |e|
			print -e $"BAYT_CACHE warn: dep state GET failed for ($name) \(($dep_key)\): ($e.msg) — falling through"
			{hit: false, paths: []}
		}
		if $res.hit {
			mkdir ($marker | path dirname)
			{key: $dep_key, paths: $res.paths} | to json --raw | save -f $marker
			print -e $"BAYT_CACHE RESTORE-DEP ($name) ($dep_key)"
		}
	}
}

def overlay-token-file [manifest: string, m_raw: record]: nothing -> path {
	let root = (manifest-root $manifest $m_raw.dir)
	let dir = ($m_raw.dir? | default "")
	let base = (if ($dir | is-empty) or ($dir == ".") { $root } else { $root | path join $dir })
	$base | path join ".task" "bayt" $".overlay-token.($m_raw.name)"
}

def clear-overlay-token [manifest: string, m_raw: record] {
	if ($m_raw.state?.cache? | default false) {
		rm -f (overlay-token-file $manifest $m_raw)
	}
}

def overlay-run-env [manifest: string, m_raw: record, cmd: string, runnable: list<record>]: nothing -> record {
	if not ($m_raw.state?.cache? | default false) { return {} }
	if (($env.BAYT_CACHE_OVERLAY_TOKEN? | default "") | is-not-empty) { return {} }
	if ($cmd | is-empty) or (($runnable | length) <= 1) {
		return { BAYT_CACHE_OVERLAY_TOKEN: (random uuid) }
	}
	let tok_file = (overlay-token-file $manifest $m_raw)
	let tok = if ($cmd == ($runnable | first | get name)) or (not ($tok_file | path exists)) {
		let fresh = (random uuid)
		mkdir ($tok_file | path dirname)
		$fresh | save -f $tok_file
		$fresh
	} else {
		open --raw $tok_file | str trim
	}
	{ BAYT_CACHE_OVERLAY_TOKEN: $tok }
}

def target-cache-spec [manifest: string, m_raw: record]: nothing -> record {
	try {
		# Resolve target-wide scope (unioning each command's independently filtered
		# inputs) since non-final cmds bail early and only the final/wrapper layer
		# publishes the target-wide outs + state.
		let resolved = (resolve-manifest $manifest "")
		if (masks-dep-input $resolved) {
			return {ok: false, msg: "target env masks an unstamped dependency input"}
		}
		let fp = (manifest-fingerprint $resolved)
		let cache_state = ($m_raw.state?.cache? | default false)
		{
			ok: true,
			key: $fp.hash,
			hash_context: $fp.hash_context,
			unit_context: $fp.unit_context?,
			unit_env: $fp.unit_env?,
			inputs: $fp.inputs,
			outs: $m_raw.outs.globs,
			outs_exclude: $m_raw.outs.exclude,
			state: (if $cache_state { $m_raw.state?.globs? | default [] } else { [] }),
			state_exclude: (if $cache_state { $m_raw.state?.exclude? | default [] } else { [] }),
			project: $m_raw.project,
			target: $m_raw.name,
		}
	} catch { |e|
		{ ok: false, msg: $e.msg }
	}
}

# `cache.nu restore-deps` — materialize upstream `state.cache: true` deps
# without running a wrapped command.
export def "main restore-deps" [
	--manifest: string                        # path to .bayt/bayt.<verb>.json
] {
	if ($manifest | is-empty) { error make { msg: "cache.nu restore-deps: --manifest required" } }
	remote-mode | ignore
	if not (cache-enabled) { return }
	let m = (open --raw $manifest | from json)
	let eff_mode = (remote-mode $m)
	if (is-remote-backend) and ($eff_mode == "none") { return }
	restore-dep-states $manifest $m
}

# `cache.nu publish` — publish target-wide outs/state if not already present under
# the target-wide key (used by multi-cmd wrappers when only non-final cmds ran).
export def "main publish" [
	--bulk
	--results-only
	--manifest: string                        # path to .bayt/bayt.<verb>.json
] {
	if $bulk and ($manifest | is-not-empty) { error make {msg: "publish expects either --bulk or --manifest"} }
	if $bulk { publish-batch $results_only; return }
	if $results_only { error make {msg: "--results-only requires --bulk"} }
	if ($manifest | is-empty) { error make { msg: "cache.nu publish: --manifest required" } }
	remote-mode | ignore
	if not ($manifest | path exists) { return }
	let m_raw = (open --raw $manifest | from json)
	clear-overlay-token $manifest $m_raw
	if not (cache-enabled) { return }
	let rmode = (remote-mode $m_raw)
	if (is-remote-backend) and ($rmode != "readwrite") { return }
	let spec = (target-cache-spec $manifest $m_raw)
	if not $spec.ok {
		print -e $"BAYT_CACHE bypass: ($spec.msg)"
		return
	}
	let test = ($m_raw.cache?.test? | default false)
	if (compact-entry $m_raw) and (backend) == "local" {
		if (test-passed $spec.key) { return }
	} else if not $test and (backend-has $spec.project $spec.target $spec.key) { return }
	backend-put $spec.project $spec.target $spec.key {
		test: $test, compact: (compact-entry $m_raw), share: ($rmode == "readwrite"),
		outs: $spec.outs,
		outs_exclude: $spec.outs_exclude,
		state: $spec.state,
		state_exclude: $spec.state_exclude,
		manifest: $manifest,
		meta: (current-meta $spec.project $spec.target),
		inputs: $spec.inputs,
	}
	print -e $"BAYT_CACHE PUBLISH ($spec.key)"
}

# `cache.nu run` — restore on hit, run cmd (or skip it under --full), store
# outs on success. A failed lookup or restore degrades to a miss; a failed
# store fails the target.
export def --wrapped "main run" [
	--manifest: string                        # path to .bayt/bayt.<verb>.json
	--cmd: string = ""                        # optional cmd name within manifest's cmds list
	--full                                    # on EXACT hit, skip cmd entirely (trust the restored outs)
	--similar                                 # on EXACT miss, restore closest cached entry as warm starting state
	...cmd_args                               # untyped: a typed `...string` rejects a bare keyword arg (`true`/`false`/`null`) at parse time
] {
	let cmd_args = ($cmd_args | each { into string })
	if ($manifest | is-empty) { error make { msg: "cache.nu run: --manifest required" } }
	assert-cross-deps-built $manifest
	# Validate BAYT_CACHE_REMOTE up front so typos fail loudly even when bypassed.
	remote-mode | ignore
	if not ($manifest | path exists) {
		print -e $"BAYT_CACHE bypass: manifest not found: ($manifest)"
		exit (run-cmd $cmd_args)
	}
	let m_raw = (open --raw $manifest | from json)
	let test = ($m_raw.cache?.test? | default false)
	if not (cache-enabled) {
		let forget = ($test or (compact-entry $m_raw)) and (backend) == "local"
		let spec = if $forget or (batch-dir | is-not-empty) or ($env.BAYT_UNIT_GROUPS? | is-not-empty) {
			target-cache-spec $manifest $m_raw
		} else { null }
		if $spec != null and $spec.ok {
			if $forget { forget-test $spec.key } else { forget-pending $spec.key }
			if $spec.target == "test" and ($env.BAYT_UNIT_GROUPS? | is-not-empty) and ($spec.outs | is-empty) and ($m_raw.state?.globs? | is-empty) {
				let keys = (unit-keys $spec ($env.BAYT_UNIT_GROUPS | from json))
				exit (with-env {BAYT_UNIT_KEYS: ($keys | to json -r)} { run-cmd $cmd_args })
			}
		}
		exit (run-cmd $cmd_args)
	}
	let rmode = (remote-mode $m_raw)
	let remote_backend = (is-remote-backend)
	let runnable = ($m_raw.cmds? | default [] | where { |c| ($c.do? | default null) != null })
	let env_ov = (overlay-run-env $manifest $m_raw $cmd $runnable)
	let is_final_cmd = (($cmd | is-empty) or ($runnable | is-empty) or (($runnable | last | get name) == $cmd))
	if $remote_backend and ($rmode == "none") {
		let exit_code = (with-env $env_ov { run-cmd $cmd_args })
		if $is_final_cmd { clear-overlay-token $manifest $m_raw }
		exit $exit_code
	}
	# Non-final commands of a multi-cmd target cannot store partial outputs and
	# must never be skipped by `--full` before later commands run; deps-only on
	# a remote backend likewise skips the target's own remote lookup/store.
	if ($remote_backend and ($rmode == "deps-only")) or (not $is_final_cmd) {
		restore-dep-states $manifest $m_raw
		let exit_code = (with-env $env_ov { run-cmd $cmd_args })
		if $is_final_cmd { clear-overlay-token $manifest $m_raw }
		exit $exit_code
	}

	# Resolving the manifest + computing the key requires every input
	# in the merkle chain to exist on disk: project srcs, the manifest
	# itself, and (critically) cross-project dep stamps at
	# `../../<dep>/.task/bayt/<n>.hash`. Inside docker these stamps are
	# COPYed in via the Dockerfile chain. On the host they only exist
	# after each dep has been built — `just sayt build` from a fresh
	# tree has none of them. compute-fingerprint errors loudly in that case;
	# the right response here is "no cache key → no cache lookup →
	# run cmd raw" (the cmd's own semantics handle the missing inputs).
	#
	# Resolve manifest, derive cache key + per-file input set + project
	# metadata. project + target identify the (project, verb) namespace;
	# inputs feeds similarity scoring on lookup; the merkle hash IS the
	# exact-match cache key. Bypass if any of these can't be computed
	# (host invocation with missing dep stamps, malformed manifest, …).
	let m_or_err = (target-cache-spec $manifest $m_raw)
	if not $m_or_err.ok {
		print -e $"BAYT_CACHE bypass: ($m_or_err.msg)"
		restore-dep-states $manifest $m_raw
		let exit_code = (with-env $env_ov { run-cmd $cmd_args })
		clear-overlay-token $manifest $m_raw
		exit $exit_code
	}
	let key           = $m_or_err.key
	let outs          = $m_or_err.outs
	let outs_exclude  = $m_or_err.outs_exclude
	let state         = $m_or_err.state
	let state_exclude = $m_or_err.state_exclude
	let project       = $m_or_err.project
	let target        = $m_or_err.target
	let scope         = ([$project, $target, $cmd, $outs, $outs_exclude, $state, $state_exclude, $nu.os-info.name, $nu.os-info.arch] | to json --raw | hash sha256)
	let meta          = (current-meta $project $target | insert scope $scope)
	let inputs        = $m_or_err.inputs

	# Three lookup phases:
	#   1. exact-match on content key
	#   2. similar-match on weighted intersection (warm starting state)
	#   3. cold (cmd runs from nothing)
	let exact_hit = try {
		backend-get $m_raw $key
	} catch { |e|
		print -e $"BAYT_CACHE warn: backend GET failed for ($key): ($e.msg) — falling through"
		false
	}

	# Warm-start lookup is opt-in via --similar. Without the flag,
	# behaviour collapses to "exact-match only" — the safe-but-low-
	# benefit shape that doesn't risk surprising the user.
	let try_similar = ($similar and not $test and not $exact_hit and ((backend) != "bazel" or ($outs | is-not-empty)))
	let warm_result = if $try_similar {
		try { backend-similar ($meta | insert inputs $inputs) } catch { null }
	} else { null }
	# try: a broken warm entry degrades to a cold miss, same contract
	# as the exact-hit path.
	let warm_hit = if $warm_result != null {
		try { backend-restore-from $warm_result.entry } catch { false }
	} else { false }

	let skip_exact = ($full or $test)
	let base_mode = if $skip_exact { "full" } else { "run" }
	let mode = if $similar { $base_mode + "+similar" } else { $base_mode }
	let status = if $exact_hit { "HIT" } else if $warm_hit { "WARM" } else { "MISS" }
	print -e $"BAYT_CACHE ($status) ($mode) ($key)"

	debug-log {
		ts: (date now | format date "%+"),
		project: $project,
		target: $target,
		key: $key,
		mode: $mode,
		status: $status,
		similar_attempted: $try_similar,
		warm_candidate_count: (if $warm_result != null { $warm_result.candidate_count } else { 0 }),
		warm_winner_score: (if $warm_result != null { $warm_result.score } else { 0.0 }),
		warm_winner: (if $warm_result != null {
			{
				user: ($warm_result.winner_meta.user? | default ""),
				branch: ($warm_result.winner_meta.branch? | default ""),
				ts: ($warm_result.winner_meta.ts? | default ""),
			}
		} else { null }),
	}

	if $exact_hit and $skip_exact {
		clear-overlay-token $manifest $m_raw
		exit 0
	}

	restore-dep-states $manifest $m_raw

	let command_env = if $target == "test" and ($env.BAYT_UNIT_GROUPS? | is-not-empty) and ($outs | is-empty) and ($m_raw.state?.globs? | is-empty) {
		let keys = (unit-keys $m_or_err ($env.BAYT_UNIT_GROUPS | from json))
		$env_ov | upsert BAYT_UNIT_KEYS ($keys | to json -r)
	} else { $env_ov }
	let exit_code = (with-env $command_env { run-cmd $cmd_args })
	clear-overlay-token $manifest $m_raw
	if $exit_code != 0 { exit $exit_code }

	if not $exact_hit {
		# PUT both on miss AND on warm-hit: warm-hit by definition
		# means our exact key wasn't in cache, so we want to record
		# this build's output under our key. No try/catch — silent
		# PUT failure means caching is broken for the user explicitly
		# opted into backend.
		backend-put $project $target $key {
			test: $test, compact: (compact-entry $m_raw), share: ($rmode == "readwrite"),
			outs: $outs,
			outs_exclude: $outs_exclude,
			state: $state,
			state_exclude: $state_exclude,
			manifest: $manifest,
			meta: $meta,
			inputs: $inputs,
			similar: $similar,
		}
	}
	exit 0
}

# `cache.nu check` — can this target be satisfied without running anything,
# its deps included? A cache.full target carries it as its task-level `if:`,
# which go-task evaluates before running the deps, so a yes skips the whole
# subgraph beneath the target. See CONTRIBUTING.md#the-cache-check.
#
# Exit 10 is yes: the outs are in place and the stamp holds the key. Exit 0 is
# no: go-task runs the deps, then the task. The `if:` tests for 10 alone, so
# any other exit, a crash included, also runs the task.
#
# The key is walked from manifests, trusting only the stamp of a dep with no
# manifest on disk: the deps have not run yet, so a stamp may predate an edit,
# and a dep with no manifest cannot run.
#
# By default the check never skips (it never exits 10): a consumer that
# misses needs the deps' state (vendor/, node_modules/), which no restore
# brings back, and rebuilding state is always correct. It first drops the
# stamp of every dep whose state is missing, while that can still be seen (a
# restore may write inside a state dir and fake its presence), then restores
# the outs, so the deps recompute their state over outs already in place.
# --outs-only is the optimization for a target nothing else depends on: only
# its outs matter, so a hit skips the whole subgraph.
export def "main check" [
	--manifest: string                        # path to .bayt/bayt.<verb>.json
	--stamp-file: string                      # the target's L0 stamp, cwd-relative
	--outs-only                               # a hit skips the deps (exit 10)
] {
	if ($manifest | is-empty) or ($stamp_file | is-empty) {
		error make { msg: "cache.nu check: --manifest and --stamp-file required" }
	}
	let satisfied = (if $outs_only { 10 } else { 0 })
	# Any dep that then runs may rewrite a restored out it shares a path
	# with. So without --outs-only the check never stamps: it restores the
	# outs now, for the deps to find in place, and the target's own `cache run
	# --full` restores them again after the deps, skips its cmd and stamps it.
	# A stamp from an earlier run would skip that second restore, so it goes
	# too whenever some dep is going to run.
	if not $outs_only {
		if (prepare-deps $manifest) { rm -f $stamp_file }
	}
	let resolved = (resolve-manifest $manifest)
	if $resolved.force { rm -f $stamp_file; exit 0 }
	if (masks-dep-input $resolved --before-deps) {
		if not $outs_only { rm -f $stamp_file }
		exit 0
	}
	let key = (manifest-fingerprint $resolved false false true).hash
	# resolve-manifest's outs carry state too; a restore brings back outs
	# only, so a target whose state is missing has to run to rebuild it.
	let present = { outs-present $resolved.outs }
	if ($stamp_file | path exists) and ((open --raw $stamp_file | str trim) == $key) and (do $present) {
		exit $satisfied
	}
	if not (cache-enabled) { exit 0 }

	let m = (open --raw $manifest | from json)
	let rmode = (remote-mode $m)
	if (is-remote-backend) and ($rmode != "readwrite") { exit 0 }
	let hit = try {
		backend-get $m $key
	} catch { |e|
		print -e $"BAYT_CACHE warn: backend GET failed for ($key): ($e.msg) — the task runs"
		false
	}
	if not ($hit and (do $present)) { exit 0 }
	# A task skipped by `if:` never reaches the defer that stamps it. Without
	# --outs-only the task is not skipped and its own run stamps it (above).
	if $outs_only { write-stamp $stamp_file $key }
	print -e $"BAYT_CACHE HIT check ($key)"
	exit $satisfied
}

# Whether go-task will run a dep's task: its `status:` check, evaluated the
# same way here (the dep's fingerprint, trusting its own deps' stamps, against
# its stamp, plus every out and state path present), from the dep's dir. A
# multi-cmd dep runs its per-cmd tasks, each gated by `<name>.<cmd>.hash`; a
# dep that is not incremental always runs.
def dep-runs [dep: string, base: string, name: string, dm: record]: nothing -> bool {
	if ($dm.taskfile?.incremental? | default true) == false { return true }
	let runnable = ($dm.cmds? | default [] | where { |c| ($c.do? | default null) != null })
	let gates = (if ($runnable | length) > 1 {
		$runnable | each { |c| {cmd: $c.name, stamp: $"($name).($c.name)"} }
	} else {
		[{cmd: "", stamp: $name}]
	})
	do {
		cd $base
		$gates | any { |g|
			let stamp = (".task" | path join "bayt" $"($g.stamp).hash")
			let r = (resolve-manifest $dep $g.cmd)
			not (($stamp | path exists)
				and (not (masks-dep-input $r))
				and (outs-present $r.outs)
				and ((open --raw $stamp | str trim) == (manifest-fingerprint $r false false false).hash))
		}
	}
}

# Walks the deps (transitively, from the manifests on disk) before any
# restore and answers whether any of them is going to run (dep-runs). A dep
# whose declared state is not all present also has its stamps deleted, so
# go-task reruns it: state is a presence check, and restored outs inside a
# state dir would otherwise pass it. `_srcs` and `_bayt` edges are static
# views with no runnable task behind them, so they are not followed; `_outs`
# is, since its go-task edge runs the producer.
def prepare-deps [manifest: string]: nothing -> bool {
	let root = (manifest-root $manifest (open --raw $manifest | from json).dir)
	mut queue = [($manifest | path expand)]
	mut seen = []
	mut runs = false
	while ($queue | is-not-empty) {
		let current = ($queue | first)
		$queue = ($queue | skip 1)
		if ($current in $seen) or (not ($current | path exists)) { continue }
		$seen = ($seen | append $current)
		let m = (open --raw $current | from json)
		for d in ($m.chainedDeps? | default [] | where { |d| not ($d.name =~ '_(srcs|bayt)$') }) {
			let base = (if ($d.dir | is-empty) or $d.dir == "." { $root } else { $root | path join $d.dir })
			let name = ($d.name | str replace -r '_outs$' '')
			let dep = ($base | path join ".bayt" $"bayt.($name).json")
			if not ($dep | path exists) { continue }
			# A cross-project dep runs through its `cross_*` runner, which skips
			# the whole subtree when the dep's project has no Taskfile.yml (a
			# docker stage carries its .bayt but not that file).
			if ($d.dir != ($m.dir? | default "")) and (not ($base | path join "Taskfile.yml" | path exists)) { continue }
			let dm = (open --raw $dep | from json)
			# outs-present is the stamp check's own presence rule (files only
			# for a wildcard, an optional bracket pattern always present). It
			# probes from the dep's dir, as the stamp check does: a rooted
			# pattern would carry the checkout path's own `[` into the match.
			# Mounted cache overlays (state.cache == true) are unmounted after
			# container RUN and must not drop stamps or force rebuilds.
			let state = (if ($dm.state?.cache? | default false) { [] } else { $dm.state?.globs? | default [] })
			if ($state | is-not-empty) and (not (do { cd $base; outs-present $state })) {
				# Exactly the dep's own stamps: the target's, plus one per cmd
				# with a `do` when there are several (the generator's per-cmd
				# tasks). A `<name>.*` glob would also take a dotted sibling's.
				let runnable = ($dm.cmds? | default [] | where { |c| ($c.do? | default null) != null })
				let per_cmd = (if ($runnable | length) > 1 { $runnable | each { |c| $"($name).($c.name)" } } else { [] })
				for st in ([$name] ++ $per_cmd) { rm -f ($base | path join ".task" "bayt" $"($st).hash") }
				print -e $"BAYT_CACHE state missing in ($name): its stamps dropped, it reruns"
				$runs = true
			} else if (dep-runs $dep $base $name $dm) {
				$runs = true
			}
			$queue = ($queue | append $dep)
		}
	}
	$runs
}

# A completed scan can be expensive even without evictions. Its stamp
# lives outside the */* entry glob. Concurrent cold starts may both scan.
export def "main gc" [
	--max-bytes: int = 10737418240            # default 10 GB
	--if-due                                  # walk only if the last walk is older than the interval
] {
	if (backend) != "local" { return }                       # remote backends self-manage
	# A queued publication still needs the immutable files under the local cache.
	if (batch-dir | is-not-empty) { return }
	if (($env.BAYT_CACHE_NO_GC? | default "") == "true") { return }
	let root = (local-root)
	if not ($root | path exists) { return }
	let stamp = ($root | path join "_gc_stamp")
	if $if_due {
		let raw = ($env.BAYT_CACHE_GC_INTERVAL? | default --empty "3600")
		if $raw !~ '^-?[0-9]+$' { error make {msg: "BAYT_CACHE_GC_INTERVAL must be an integer number of seconds"} }
		let interval = ($raw | into int) * 1sec
		if $interval > 0sec and ($stamp | path exists) {
			let age = ((date now) - (ls -D $stamp | get 0.modified))
			if $age >= 0sec and $age < $interval { return }
		}
	}

	# Budget is bytes (int). du returns filesize values; convert via
	# `into int` so arithmetic and comparisons work uniformly.
	let env_budget = ($env.BAYT_CACHE_MAX_SIZE? | default "")
	let budget = if ($env_budget | is-empty) { $max_bytes } else { $env_budget | into int }
	let entries = (
		glob (glob-pat $root "*/*") --no-symlink --no-file
		| where { |p| ($p | path basename) != "_tmp" }
		| each { |p|
			let rows = (du $p)
			{
				path: $p,
				size: (if ($rows | is-empty) { 0 } else { $rows | get apparent | math sum | into int }),
				mtime: (ls -D $p | get 0.modified)
			}
		}
	)
	let total = if ($entries | is-empty) { 0 } else { $entries | get size | math sum }
	if $total > $budget {
		let to_drop = ($entries | sort-by mtime | reduce --fold {acc: [], saved: 0} { |row, st|
			if (($total - $st.saved) <= $budget) { $st } else {
				{acc: ($st.acc | append $row), saved: ($st.saved + $row.size)}
			}
		})
		for row in $to_drop.acc { rm -rf $row.path }
		let n = ($to_drop.acc | length)
		let reclaimed = ($to_drop.saved | into filesize)
		print -e $"BAYT_CACHE gc: evicted ($n) entries, ($reclaimed) reclaimed"
	}
	touch $stamp
}

# `cache.nu status` — local-FS only quick view of size + entry count.
export def "main status" [] {
	if (backend) != "local" {
		print $"backend: (backend) — status only meaningful for local-FS"
		return
	}
	let root = (local-root)
	if not ($root | path exists) {
		print $"cache empty: ($root)"
		return
	}
	let entries = (glob (glob-pat $root "*/*") --no-symlink --no-file | where { |p| ($p | path basename) != "_tmp" })
	let total = if ($entries | is-empty) { 0 } else {
		$entries | each { |d| let rows = (du $d); if ($rows | is-empty) { 0 } else { $rows | get apparent | math sum | into int } } | math sum
	}
	print { root: $root, entries: ($entries | length), size: ($total | into filesize) }
}

# `cache.nu clear` — wipe local-FS cache. No prompts (regenerable by
# definition). No-op for remote backends (we don't own them).
export def "main clear" [] {
	if (backend) != "local" {
		print -e $"backend: (backend) — clear only supported for local-FS"
		return
	}
	let root = (local-root)
	if ($root | path exists) {
		rm -rf $root
		print $"cleared: ($root)"
	}
}

# An explicit workspace closure already contains the module replacements.
# Shared files invalidate every group. A private entrypoint belongs only to
# its declaring group, never to a helper shared between suites. Groups with
# explicit `srcs` compute a scoped fingerprint instead of inheriting `shared`.
export def "main unit-keys" [root: string, --exclude: string = "[]", ...sources: string] {
	let groups = ($in | from json)
	let base = ($root | path expand)
	let excludes = (["**/.task/**" "**/node_modules/**"] ++ ($exclude | from json))
	let default_groups = ($groups | where {|g| ($g.srcs? | is-empty) })
	let scoped_groups = ($groups | where {|g| ($g.srcs? | is-not-empty) })
	let default_keys = if ($default_groups | is-empty) { {} } else {
		let fp = (compute-fingerprint $sources $excludes false $base $base [] {} {} true)
		unit-keys $fp $default_groups
	}
	let scoped_keys = if ($scoped_groups | is-empty) { {} } else {
		mut fp_cache = {}
		mut out = {}
		for g in $scoped_groups {
			if ($g.exclude? | is-not-empty) { error make {msg: $"($g.name): choose unit.srcs or unit.exclude"} }
			let g_sources = ($g.srcs | append ($g.files? | default []) | uniq | sort)
			let cache_key = ($g_sources | to json -r)
			if $cache_key not-in $fp_cache {
				let g_fp = (compute-fingerprint $g_sources $excludes false $base $base [] {} {} true)
				$fp_cache = ($fp_cache | upsert $cache_key $g_fp)
			}
			$out = ($out | merge (unit-keys ($fp_cache | get $cache_key) [($g | reject srcs)]))
		}
		$out
	}
	$default_keys | merge $scoped_keys | to json -r
}

# Only partition files admitted by the gate, including its ignore rules.
def unit-files [inputs: record, paths: list<string>] {
	$paths | each {|path|
		let slash = if $nu.os-info.name == "windows" { $path | str replace -a '\' '/' } else { $path }
		let path = ($slash | str replace -r '^\./' '' | str trim --right --char '/')
		if $path in $inputs { return [$path] }
		let matches = ($inputs | columns | where {|p| $p | str starts-with $"($path)/" })
		if ($matches | is-empty) { error make {msg: $"unit input outside sources or empty: ($path)"} }
		$matches
	} | flatten | uniq
}

export def unit-keys [fp: record, groups: list] {
	let groups = ($groups | upsert files {|g| unit-files $fp.inputs ($g.files? | default []) })
	let private = ($groups | get files | flatten | group-by { $in })
	let rows = ($fp.inputs | transpose path digest)
	let shared_rows = ($rows | where {|row| $row.path not-in $private })
	let shared = ($shared_rows | to json -r | hash sha256)
	let filtered = ($groups | each {|g| $g.exclude? | default [] } | where {|patterns| $patterns | is-not-empty } | uniq | each {|patterns|
		let pattern = ($patterns | each {|glob| to-regex --literal-unclosed $glob } | str join "|")
		{($patterns | to json -r): ($shared_rows | where {|row| $row.path !~ $pattern } | to json -r | hash sha256)}
	} | into record)
	let settings = (test-inputs)
	let names = ($groups | each {|g| $g.env? | default [] } | flatten | uniq)
	let gate = ($fp.unit_env? | default {})
	let available = (($gate | columns) ++ $settings.options.name)
	let extra = ($names | where {|name| $name not-in $available })
	if $fp.unit_env? != null and ($extra | is-not-empty) {
		error make {msg: $"unit environment missing from test inputs: ($extra | str join ', ')"}
	}
	# Shared target inputs remain shared. Legacy rules retain all options.
	let shared_env = ($gate | columns | where {|name| $name not-in $names })
	$groups | where {|g| $g.target? == null } | each {|g|
		# A declared scope reads the whole gate snapshot, including paths
		# another rule listed as private. Unscoped checks stay conservative.
		let scope = if ($g.exclude? | is-not-empty) {
			if ($g.srcs? | is-not-empty) { error make {msg: $"($g.name): choose unit.srcs or unit.exclude"} }
			$filtered | get ($g.exclude | to json -r)
		} else if ($g.srcs? | is-empty) { $shared } else {
			let pattern = ($g.srcs | each {|glob| to-regex --literal-unclosed $glob } | str join "|")
			$rows | where {|row| $row.path =~ $pattern } | to json -r | hash sha256
		}
		let own = ($g.files | each {|path| [$path ($fp.inputs | get ([$path] | into cell-path))] })
		let selected = ($g.env? | default $available)
		let options = ($settings.options | where {|pair| $pair.name in $selected })
		let ambient = ($gate | transpose name digest | where {|pair| $pair.name in $shared_env or $pair.name in $selected })
		let direct = (environment-pairs ($extra | where {|name| $name in $selected }))
		let inputs = {seed: (if ($g.seeded? | default true) { $settings.seed }), options: $options, ambient: $ambient, direct: $direct}
		let context = if $g.deps? == false { $fp.unit_context } else { $fp.hash_context }
		{$g.name: ([$scope $context $inputs $own] | to json -r | hash sha256)}
	} | into record
}

def main [] {
	print "cache.nu — content-addressable cache for bayt targets"
	print ""
	print "Subcommands:"
	print "  run --manifest <path> [--cmd <name>] [--full] [--similar] -- <cmd...>"
	print "  prefetch <fingerprints...>"
	print "  publish --manifest <path> | --bulk [--results-only]"
	print "  gc [--max-bytes <N>] [--if-due]"
	print "  status"
	print "  clear"
	print ""
	print "Env: BAYT_CACHE_URL | BAYT_CACHE_REGISTRY | BAYT_CACHE_DIR (selects backend)"
	print "     BAYT_CACHE_TOKEN, BAYT_CACHE_BATCH, BAYT_CACHE_ENABLED, BAYT_CACHE_MAX_SIZE, BAYT_CACHE_NO_GC,"
	print "     BAYT_CACHE_GC_INTERVAL (seconds between `gc --if-due` walks, default 3600)"
}
