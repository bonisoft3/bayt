# fingerprint.nu — content fingerprint of src patterns. One command,
# additive flags. Inputs come from --manifest and/or positional paths
# (both unioned).
#
# INPUT
#   --manifest <p> [--cmd <c>]   pull srcs/excludes/outs from a bayt
#                                .bayt/bayt.<n>.json. --cmd scopes to
#                                that cmd's effective srcs.
#   --exclude <list>             comma-separated glob excludes
#   --outs <list>                comma-separated existence-probe globs
#                                (checked in check mode only)
#   <paths>...                   positional path/glob args
#
# OUTPUT
#   (default)        per-file rows, TSV: `<sha256>\t<path>`. With
#                    --docker: `<sha256>\t<mode>\t<u>:<g>\t<mtime>\t
#                    <size>[\t<xattr>]\t<path>` (xattr column only
#                    when a reader is on PATH).
#   --docker         fold mode/uid/mtime/size/xattr into both the
#                    rolled-up hash and the per-file rows. Without
#                    --docker the hash is content-only — two stamps
#                    for two audiences (go-task vs docker layer cache).
#   --json           NDJSON per file; with -q, one-line `{"hash":...}`.
#   -q | --quiet     just the rolled-up hash.
#
# STAMP OPS (silent stdout; --docker selects the hash flavor stamped)
#   --stamp-file <p>     check: exit 0 on match + --outs present, else 1.
#   --update-stamp       requires --stamp-file. Writes atomically.

# A pattern is a glob when it carries any wildcard metachar. `[` covers the
# bracket-class idiom bayt emits for optional single files (`[m]ise.toml`,
# `gradle/lib[s].versions.toml`); classing those as literals drops them from
# every fingerprint, since a literal must exist on disk to count.
def is-glob [p: string]: nothing -> bool {
  ($p | str contains "*") or ($p | str contains "?") or ($p =~ '\\\[') or ($p =~ '\[[!^]?\]?[^/\]]*\]')
}

use ./tools.nu [libc-flavor, run-cue]
use ./ignore.nu [to-regex, walk-scope, enumerate-scopes, enumerate-scopes-isolated]

# Platform identity folded into every hash. Stops an arm64-mac stamp
# from being trusted on an amd64-linux host when a worktree is cross-
# mounted or shared. Matches Bazel's exec-platform action-key idea.
export def platform-key []: nothing -> string {
  let host = sys host
  let arch = (uname | get machine)
  let flavor = (libc-flavor)
  let flavor_part = if ($flavor | is-empty) { "" } else { $"-($flavor)" }
  let major = ($host.os_version | split row "." | first)
  $"($host.name)-($major)-($arch)($flavor_part)"
}

# Returns the first available xattr-reading CLI (`getfattr` on Linux,
# `xattr` on macOS), or "" if neither is on PATH.
def xattr-tool []: nothing -> string {
  if (not (which getfattr | is-empty)) { return "getfattr" }
  if (not (which xattr | is-empty)) { return "xattr" }
  ""
}

# Returns the file's xattrs as record<name, value>, or {} when none.
# Precondition: tool != "". getfattr's `name="value"` form is unquoted;
# xattr's raw value passes through.
def read-xattrs [tool: string, path: string]: nothing -> record {
  if $tool == "getfattr" {
    let r = (do -i { ^getfattr -d --absolute-names $path } | complete)
    if $r.exit_code != 0 { return {} }
    $r.stdout
    | lines
    | where { |l| not ($l | str starts-with "#") and not ($l | is-empty) }
    | reduce --fold {} { |line, acc|
        let eq = ($line | str index-of "=")
        if $eq < 0 { return $acc }
        let n = ($line | str substring 0..($eq - 1))
        let v = ($line | str substring ($eq + 1)..)
        let unquoted = if ($v | str starts-with '"') and ($v | str ends-with '"') {
          $v | str substring 1..(($v | str length) - 2)
        } else { $v }
        $acc | insert $n $unquoted
      }
  } else {
    let r = (do -i { ^xattr $path } | complete)
    if $r.exit_code != 0 { return {} }
    $r.stdout
    | lines
    | where { |l| not ($l | is-empty) }
    | reduce --fold {} { |n, acc|
        let v = (do -i { ^xattr -p $n $path } | complete)
        $acc | insert $n ($v.stdout | str trim)
      }
  }
}

# Deterministic flat form of an xattr record: keys sorted, entries as
# `name="value"`, joined by `;`. Empty record → "". Same bytes feed
# both the rolled-up hash and the TSV column so they can't drift.
def format-xattrs [x: record]: nothing -> string {
  $x | transpose name value | sort-by name | each { |it| $"($it.name)=\"($it.value)\"" } | str join ";"
}

# The repository a tree sits in, so its ignore rules compose from the top as
# the tree's own walk would; the tree itself where git cannot answer (the build
# container has no .git).
def tree-root [dir: string]: nothing -> string {
  if (which git | is-empty) { return $dir }
  let top = (do -i { ^git -C $dir rev-parse --show-toplevel } | complete)
  if $top.exit_code != 0 { return $dir }
  $top.stdout | str trim | path expand
}

# A checkout may bind an input to a public :srcs view outside the
# portable project. Match actual files after per-command exclusions.
def local-sources [project: string, files: list<string>] {
  let local = ($project | path join bayt.local.json)
  if not ($local | path exists) { return [] }
  open --raw $local | from json | get srcs | each { |dep|
    let pattern = ($dep.inputs | each { |g| to-regex $g docker } | str join "|")
    if ($pattern | is-empty) { error make { msg: $"fingerprint: empty inputs in ($local)" } }
    if ($files | any { |f| $f =~ $pattern }) {
      let dir = ($project | path join $dep.dir | path expand)
      let manifest = ($dir | path join .bayt $"bayt.($dep.target).json")
      let view = (open --raw $manifest | from json | get synthetics.srcs)
      if $view.visibility != "public" {
        error make { msg: $"fingerprint: private source view in ($manifest)" }
      }
      let roots = ($view.outs.globs | where { |p| not (is-glob $p) } | each { |p| $dir | path join $p | path expand })
      {manifest: $manifest, view: "srcs", dir: $view.dir, roots: $roots}
    }
  } | uniq
}

# compute-fingerprint — file enumeration + hashing in one pass.
# Returns {hash, inputs}; shapes depend on `docker`:
#
#   docker=false: hash = sha256 over `platform-key\n<dep hashes>\n<sorted file
#                 hashes>`. inputs = record<path, sha256>.
#   docker=true:  hash = sha256 over `platform-key\n<dep hashes>\n<sorted per-file
#                 rows>`, where each row carries sha256, mode,
#                 user:group, mtime (ns), size, xattr (flattened by
#                 format-xattrs; empty trailing field when a reader is
#                 on PATH but file has none — still hashed for
#                 stability). inputs = record<path, record{sha256,
#                 mode, user, group, mtime, size, [xattr: record]}>.
#                 The xattr sub-record is structured so JSON dumps
#                 emit nested objects rather than serialized strings.
#
# Missing literal paths print a warning, not an error: host invocations have
# no cross-project dep stamps until docker COPY chains land them.
# Load the on-disk stat memo from .task/bayt/index (JSON format).
export def load-index [root: string]: nothing -> record {
  let f = ($root | path expand | path join ".task/bayt/index")
  if ($f | path exists) {
    try { open --raw $f | from json } catch { {} }
  } else { {} }
}

# Atomically update .task/bayt/index with new or modified file entries.
def update-index [root: string, entries: record]: nothing -> nothing {
  if ($entries | is-empty) { return }
  let dir = ($root | path expand | path join ".task/bayt")
  mkdir $dir
  let f = ($dir | path join "index")
  let current = if ($f | path exists) { try { open --raw $f | from json } catch { {} } } else { {} }
  let merged = ($current | merge $entries)
  let tmp = (mktemp --tmpdir-path $dir "index.XXXXXX")
  $merged | to json | save -f $tmp
  mv -f $tmp $f
}

def merge-dirty [dirty: record, root_exp: string, updates: record]: nothing -> record {
  if ($updates | is-empty) { return $dirty }
  let cp = ([$root_exp] | into cell-path)
  let prev = ($dirty | get -o $cp | default {})
  $dirty | upsert $cp ($prev | merge $updates)
}

def flush-indexes [dirty: record]: nothing -> nothing {
  for g in ($dirty | transpose root entries) {
    update-index $g.root $g.entries
  }
}

def get-root-index [indexes: record, root: string, fallback: record = {}]: nothing -> record {
  let r = ($root | path expand)
  let cp = ([$r] | into cell-path)
  let hit = ($indexes | get -o $cp)
  if $hit != null {
    {index: $hit, indexes: $indexes}
  } else {
    let loaded = if not ($fallback | is-empty) { $fallback } else { load-index $r }
    {index: $loaded, indexes: ($indexes | upsert $cp $loaded)}
  }
}

def expand-src-group [
  paths: list<string>
  excludes: list<string>
  root: string
  project: string
  trees: record
]: nothing -> list<string> {
  let gpaths = if $nu.os-info.name == "windows" {
    $paths | each {|p| $p | str replace -a '\' '/' }
  } else { $paths }
  let globs = ($gpaths | where { |p| is-glob $p })
  let plain = ($gpaths | where { |p| not (is-glob $p) })
  # A directory names its whole subtree, so it joins the glob side and the
  # ignore rules and excludes apply to what is under it. Only file literals
  # bypass them.
  let abs = { |p| $project | path join $p }
  let esc_lit = { |p: string| $p | str replace -a '\' '\\' | str replace -a '[' '\[' | str replace -a '*' '\*' | str replace -a '?' '\?' }
  let dirs = ($plain | where { |p| (do $abs $p | path type) == "dir" } | each { |p| $"((do $esc_lit $p))/**/*" })
  let bracket_dirs = ($globs | where { |p| (not ($p =~ '[*?]')) and ((do $abs $p | path type) == "dir") } | each { |p| $"((do $esc_lit $p))/**/*" })
  let literals = ($plain | where { |p| (do $abs $p | path type) != "dir" })
  let bracket_literals = ($globs | where { |p| (not ($p =~ '[*?]')) and ((do $abs $p | path type) in ["file" "symlink"]) })
  let present_literals = (($literals | where { |p| (do $abs $p | path type) in ["file" "symlink"] }) ++ $bracket_literals)
  let missing = ($literals | where { |p| (do $abs $p | path type) not-in ["file" "symlink"] })
  if not ($missing | is-empty) {
    let n = ($missing | length)
    let names = ($missing | str join ', ')
    print -e $"fingerprint: skipping ($n) missing literal paths: ($names)"
  }

  # One enumeration whether or not git is installed, so the input set is a
  # function of the tree alone — see ignore.nu for why it reads only the tracked
  # ignore files.
  #
  # Literals bypass it: the Merkle-chain dep stamps live under the gitignored
  # `.task/`, and filtering them would break the chain.
  let root_exp = ($root | path expand)
  let proj_exp = ($project | path expand)
  let globs = ($globs ++ $dirs ++ $bracket_dirs)
  let matched = if ($globs | is-empty) { [] } else {
    let scope = if $proj_exp == $root_exp { "" } else { $proj_exp | path relative-to $root_exp }
    let res = (if ($globs | is-empty) { "" } else { $globs | each { |g| to-regex --literal-unclosed $g } | str join "|" })
    let exres = (if ($excludes | is-empty) { "" } else { $excludes | each { |g| to-regex ($g | str trim --left --char '/') } | str join "|" })
    # Enumerated once per scope per invocation (see enumerate-scopes); a scope
    # the plan did not foresee is walked here. `default` would not do: its
    # argument is evaluated eagerly, so it would walk every scope regardless.
    let planned = ($trees | get -o ([$scope] | into cell-path))
    let scoped = (if $planned == null { walk-scope $root_exp $scope } else { $planned })
    let entries = ($scoped
    | each { |p| if ($scope | is-empty) { $p } else { $p | str substring (($scope | str length) + 1).. } })
    let after_inc = (if ($res | is-empty) { $entries } else { $entries | where { |p| $p =~ $res } })
    if ($exres | is-empty) { $after_inc } else { $after_inc | where { |p| not ($p =~ $exres) } }
  }

  ($matched ++ $present_literals)
}

# CUE resolves imports against the nearest module, which can be above the
# project. Its replacements can differ from the tools Mise runs.
def cue-inputs [project: string] {
  mut base = $project
  loop {
    let mod = ($base | path join cue.mod module.cue)
    if ($mod | path exists) {
      let local = ($base | path join cue.mod local-module.cue)
      let version = (open --raw $mod | hash sha256)
      if not ($local | path exists) { return {hashes: [$version], trees: []} }
      let module = $base
      let cfg = (run-cue export $local --out json | from json)
      let trees = ($cfg.deps? | default {} | values | each { |dep|
        let path = $dep.replaceWith?
        if $path != null and $path =~ '^\.\.?/' {
          let dir = ($module | path join $path | path expand)
          if ($dir | path type) != "dir" { error make {msg: $"CUE replacement directory missing: ($dir)"} }
          $dir
        }
      })
      return {hashes: [$version (open --raw $local | hash sha256)], trees: $trees}
    }
    let parent = ($base | path dirname)
    if $parent == $base { return {hashes: [], trees: []} }
    $base = $parent
  }
}

def compute-fingerprint-pure [
  paths: list<string>
  excludes: list<string>
  docker: bool = false
  root: string = "."
  project: string = "."
  dep_hashes: list<string> = []
  index: record = {}
  trees: record = {}            # scope -> enumeration, built once per invocation
  explicit: bool = false        # a bound tool view already owns its dependencies
  indexes: record = {}          # root -> stat index, shared across closures and local sources
  dirty: record = {}            # root -> newly hashed stat entries awaiting top-level flush
  src_groups: list<record> = [] # optional per-command {paths, excludes} groups unioned independently
  memo: record = {}
  trees_by_root: record = {}
  unit_context: list<string> = []
]: nothing -> record {
  let root_exp = ($root | path expand)
  let proj_exp = ($project | path expand)
  let groups = if ($src_groups | is-empty) { [{paths: $paths, excludes: $excludes}] } else { $src_groups }
  let files = ($groups | each { |g| expand-src-group $g.paths $g.excludes $root $project $trees } | flatten | sort | uniq)
  if ($files | is-empty) {
    error make { msg: $"fingerprint: no files found for: ($paths | str join ' ')" }
  }

  let bindings = if not $explicit { local-sources $proj_exp $files } else { [] }
  let local = (dep-hashes $bindings false $memo false true {} $indexes $trees_by_root $dirty true)
  if not $local.ok { error make {msg: $local.err} }
  let cue = if (not $explicit) and ($files | any { |f| $f | str ends-with ".cue" }) {
    cue-inputs $proj_exp
  } else { {hashes: [], trees: []} }
  # A replacement covered by a source view must respect its exclusions.
  # Unrelated CUE replacements still contribute their own trees.
  let covered = ($bindings | each { |b| $b.roots } | flatten)
  let tools = ($cue.trees
    | uniq
    | sort
    | where { |dir| $dir not-in $covered }
    | each { |dir| {dir: $dir, root: (tree-root $dir)} })
  mut cur_indexes = $local.indexes
  mut cur_dirty = $local.dirty
  mut tool_hashes = ($cue.hashes ++ $local.hashes)
  for g in ($tools | group-by root | transpose root group) {
    let g_root = ($g.root | path expand)
    let planned = (enumerate-scopes $g_root ($g.group | each { |t| $t.dir | path relative-to $g_root }))
    for t in $g.group {
      let tfp = (compute-fingerprint-pure ["**/*"] [".task/**"] false $g_root $t.dir [] {} $planned true $cur_indexes $cur_dirty)
      $tool_hashes ++= [$tfp.hash]
      $cur_indexes = $tfp.indexes
      $cur_dirty = $tfp.dirty
    }
  }
  let dep_hashes = ($dep_hashes ++ $tool_hashes)

  let ri = (get-root-index $cur_indexes $root_exp $index)
  let idx = $ri.index
  $cur_indexes = $ri.indexes

  let assessed = ($files | par-each { |p|
    let full = ($proj_exp | path join $p)
    let key = (try { $full | path relative-to $root_exp } catch { $p })
    let s = (try { ls -D $full | first } catch { null })
    if ($s == null) {
      let h = (open --raw $full | hash sha256)
      {path: $p, hash: $h, dirty: false, key: $key, mtime: "", size: 0}
    } else if $s.type == "symlink" {
      let target = (ls -lD $full | first | get target)
      let content = if ($full | path expand | path type) == "file" { open --raw $full | hash sha256 } else { "" }
      let h = ([$target $content] | to json --raw | hash sha256)
      {path: $p, hash: $h, dirty: false, key: $key, mtime: "", size: 0}
    } else {
      let mtime = ($s.modified | format date '%s.%f')
      let size = ($s.size | into int)
      let cached = ($idx | get -o ([$key] | into cell-path))
      if ($cached != null and ($cached.mtime? == $mtime) and ($cached.size? == $size)) {
        {path: $p, hash: $cached.hash, dirty: false, key: $key, mtime: $mtime, size: $size}
      } else {
        let h = (open --raw $full | hash sha256)
        {path: $p, hash: $h, dirty: true, key: $key, mtime: $mtime, size: $size}
      }
    }
  })

  let dirty = ($assessed | where dirty)
  let updates = if ($dirty | is-empty) {
    {}
  } else {
    # `into record` builds in one pass; `reduce --fold` + `insert` keeps two
    # live Arc refs to the accumulator and clones it on every file.
    $dirty | each { |it| {$it.key: {mtime: $it.mtime, size: $it.size, hash: $it.hash}} } | into record
  }
  if not ($updates | is-empty) {
    $cur_indexes = ($cur_indexes | upsert ([$root_exp] | into cell-path) ($idx | merge $updates))
    $cur_dirty = (merge-dirty $cur_dirty $root_exp $updates)
  }

  let unique = ($assessed | select path hash | uniq-by path | sort-by path)

  if not $docker {
    let inputs = ($unique | each { |it| {$it.path: $it.hash} } | into record)
    let file_list = ($unique | get hash | str join "\n")
    let dep_list = ($dep_hashes | sort | str join "\n")
    let platform = (platform-key)
    let context = $"($platform)\n($dep_list)"
    let hash = ($"($context)\n($file_list)" | hash sha256)
    # A compiled rule consumes the materialized files, while the gate still
    # tracks producer hashes. Keep tool bindings and invocation on both.
    let unit_hash = ([$platform ($unit_context ++ $tool_hashes | sort)] | to json -r | hash sha256)
    return {hash: $hash, unit_context: $unit_hash, hash_context: ($context | hash sha256), inputs: $inputs, updates: $updates, indexes: $cur_indexes, dirty: $cur_dirty, memo: $local.memo, trees_by_root: $local.trees_by_root}
  }

  let xtool = (xattr-tool)
  # ls --long: mode/user/group/modified/size. mtime '%9f' is nanosecond
  # (BuildKit's snapshot diff hashes ns). user/group as resolved names — two
  # runs on the same image diff identically. Windows carries none of the
  # ownership trio, only a readonly bit; the substitutes keep the row shape
  # uniform and need not match another platform's, since platform-key already
  # scopes the hash.
  let windows = ($nu.os-info.name == "windows")
  let enriched = ($unique | each { |it|
    let full = ($project | path join $it.path)
    let info = (ls --long --directory $full | first)
    let mtime = ($info.modified | format date '%Y-%m-%dT%H:%M:%S.%9f')
    let size = ($info.size | into int)
    let base = {
      path:   $it.path
      sha256: $it.hash
      mode:   (if $windows { if $info.readonly { "ro" } else { "rw" } } else { $info.mode })
      user:   (if $windows { "-" } else { $info.user })
      group:  (if $windows { "-" } else { $info.group })
      mtime:  $mtime
      size:   $size
    }
    if ($xtool | is-empty) { $base } else { $base | insert xattr (read-xattrs $xtool $full) }
  })
  let file_list = ($enriched | each { |r|
    let x = ($r | get -o xattr)
    let xs = if $x == null { "" } else { format-xattrs $x }
    $"($r.sha256)\t($r.mode)\t($r.user):($r.group)\t($r.mtime)\t($r.size)\t($xs)"
  } | str join "\n")
  let dep_list = ($dep_hashes | sort | str join "\n")
  let hash = ($"(platform-key)\n($dep_list)\n($file_list)" | hash sha256)
  let inputs = ($enriched | each { |it| {$it.path: ($it | reject path)} } | into record)
  {hash: $hash, inputs: $inputs, updates: $updates, indexes: $cur_indexes, dirty: $cur_dirty, memo: $local.memo, trees_by_root: $local.trees_by_root}
}

export def compute-fingerprint [
  paths: list<string>
  excludes: list<string>
  docker: bool = false
  root: string = "."
  project: string = "."
  dep_hashes: list<string> = []
  index: record = {}
  trees: record = {}
  explicit: bool = false
  indexes: record = {}
]: nothing -> record {
  let res = (compute-fingerprint-pure $paths $excludes $docker $root $project $dep_hashes $index $trees $explicit $indexes {})
  flush-indexes $res.dirty
  $res
}

def parse-list [s: string]: nothing -> list<string> {
  if ($s | is-empty) { [] } else {
    $s | split row "," | each { |it| $it | str trim } | where { |it| not ($it | is-empty) }
  }
}

# Normalize a glob pattern for `wax`: POSIX slashes, literal route-group parens
# (`(auth)`), `<`/`>`/`$`, and literal single-token braces (`{id}`) while keeping
# `{a,b}` brace alternation intact.
export def prep-wax [p: string]: nothing -> string {
  let s = if $nu.os-info.name == "windows" { $p | str replace -a '\' '/' } else { $p }
  $s
  | str replace -a -r '\\([()<>$])|([()<>$])' '\$1$2'
  | str replace -a -r '\\\{([^{},]*)\\\}|\{([^{},]*)\}' '\{$1$2\}'
}

def is-valid-out [p: string]: nothing -> bool {
  ($p | path exists) and ((($p | path expand) | path type) in ["file" "dir"])
}

# True iff every glob in $pats resolves to ≥1 existing file or directory. Cheap
# existence probe — the `generates:`-style check without content hashing.
export def outs-present [pats: list<string>]: nothing -> bool {
  for p in $pats {
    let found = if (not ($p =~ '[*?]')) and (is-valid-out $p) {
      true
    } else if ($p =~ '[*?]') or ($p =~ '\{[^{}]*,[^{}]*\}') {
      not ((glob (prep-wax $p) --no-dir | where { |m| is-valid-out $m }) | is-empty)
    } else if ($p | str contains "[") {
      # Bracket-only pattern: the optional-file idiom. Zero matches is a
      # legitimate state (the file simply isn't part of this project), not
      # a missing output — probing it strictly would permanently fail the
      # status short-circuit of any target declaring an optional out.
      true
    } else if ($nu.os-info.name != "windows") and ($p | str contains '\') {
      not ((try { glob (prep-wax $p) --no-dir | where { |m| is-valid-out $m } } catch { [] }) | is-empty)
    } else {
      false
    }
    if not $found { return false }
  }
  true
}

# The synthetic views gen_bayt emits into a manifest's `synthetics` map. A
# `:X:<view>` dep is one of these, and never a file on disk.
const synthetic_views = ["srcs" "outs" "bayt"]

def dep-stamp-trusted? [d: record, docker: bool, all_cmds: bool, walk: bool]: nothing -> bool {
  let stamp = ($d.stamp? | default "")
  if (not $docker) and (not $all_cmds) and (not ($stamp | is-empty)) and ($stamp | path exists) {
    let manifest = ($d.manifest? | default "")
    (not $walk) or (not ($manifest | is-empty) and not ($manifest | path exists))
  } else { false }
}

# Task applies a consumer's env to its if: check but not to its deps.
# A masked input cannot be reconstructed until the producer stamps it.
export def masks-dep-input [target: record, --before-deps]: nothing -> bool {
  let assignments = $target.assignments
  if ($assignments | is-empty) { return false }
  mut pending = $target.deps
  mut seen = []
  while ($pending | is-not-empty) {
    let d = ($pending | first)
    $pending = ($pending | skip 1)
    if $d.view in ["srcs" "bayt"] or $d.manifest in $seen or not ($d.manifest | path exists) { continue }
    $seen = ($seen | append $d.manifest)
    let producer = (resolve-manifest $d.manifest)
    if not $before_deps and $producer.incremental and (dep-stamp-trusted? $d false false false) {
      if (open --raw $d.stamp | str trim | is-not-empty) { continue }
    }
    if ($producer.env_names | any {|name|
      if $nu.os-info.name == "windows" {
        ($assignments | get -o --ignore-case $name) != null
      } else { $name in $assignments }
    }) { return true }
    $pending = ($pending ++ $producer.deps)
  }
  false
}

def needs-own-walk [r: record]: nothing -> bool {
  if ($r.paths? == null) { return true }
  let proj = ($r.project | path expand)
  $r.paths | any { |p| (is-glob $p) or ((($proj | path join $p) | path type) == "dir") }
}

def own-walk-scopes [r: record]: nothing -> list<string> {
  let root_exp = ($r.root | path expand)
  let rel = { |d| if ($d | path expand) == $root_exp { "" } else {
    ($d | path expand) | path relative-to $root_exp } }
  let own = if (needs-own-walk $r) { [(do $rel $r.project)] } else { [] }
  let ctxs = (($r.contexts? | default []) | each { |d| do $rel ($root_exp | path join $d) })
  ($own ++ $ctxs) | uniq | where { |s| not ($s | is-empty) }
}

# Every scope a resolved target's step needs — its own project (when it has
# glob or directory inputs), its context directories, and each un-stamped
# direct dep's project — for ensure-root-scopes and batch callers (depot-plan)
# that enumerate several closures up front.
export def scope-list [r: record, docker: bool = false, all_cmds: bool = false, walk: bool = false]: nothing -> list<string> {
  let root_exp = ($r.root | path expand)
  let rel = { |d| if ($d | path expand) == $root_exp { "" } else {
    ($d | path expand) | path relative-to $root_exp } }
  let own = if (needs-own-walk $r) { [(do $rel $r.project)] } else { [] }
  let ctxs = (($r.contexts? | default []) | each { |d| do $rel ($root_exp | path join $d) })
  let deps = (($r.deps? | default [])
    | where { |d| not (dep-stamp-trusted? $d $docker $all_cmds $walk) }
    | each { |d| if $d.dir == "." { "" } else { $d.dir } })
  ($own ++ $ctxs ++ $deps) | uniq
}

# Ensure every non-root scope `r` reads is present under its own workspace root
# in `trees_by_root` (`{root: {trees, errors}}`). Top-level callers with Git
# available pre-batch 1-hop dep scopes in one `git ls-files` call; transitive
# steps and Git-free walks enumerate only `r`'s own required scopes so
# literal-only dependencies are never walked.
def ensure-root-scopes [
  r: record
  docker: bool
  all_cmds: bool
  walk: bool
  legacy_trees: any
  trees_by_root: record
]: nothing -> record {
  let root_exp = ($r.root | path expand)
  let root_cp = ([$root_exp] | into cell-path)
  let seeded = if ($legacy_trees != null) and not ($legacy_trees | is-empty) and (($trees_by_root | get -o $root_cp) == null) {
    $trees_by_root | upsert $root_cp {trees: $legacy_trees, errors: {}}
  } else {
    $trees_by_root
  }
  let required = (own-walk-scopes $r)
  if ($legacy_trees == null) and ($trees_by_root | is-empty) {
    let batch_want = if (which git | is-not-empty) {
      scope-list $r $docker $all_cmds $walk | where { |s| not ($s | is-empty) }
    } else {
      $required
    }
    let batch = (enumerate-scopes-isolated $root_exp $batch_want)
    let next_map = ($seeded | upsert $root_cp $batch)
    for s in $required {
      let err = ($batch.errors | get -o ([$s] | into cell-path))
      if $err != null { return {ok: false, err: $err, trees: $batch.trees, trees_by_root: $next_map} }
    }
    return {ok: true, err: "", trees: $batch.trees, trees_by_root: $next_map}
  }
  let entry = ($seeded | get -o $root_cp | default {trees: {}, errors: {}})
  for s in $required {
    let err = ($entry.errors | get -o ([$s] | into cell-path))
    if $err != null { return {ok: false, err: $err, trees: $entry.trees, trees_by_root: $seeded} }
  }
  let missing = ($required | where { |s|
    let cp = ([$s] | into cell-path)
    (($entry.trees | get -o $cp) == null) and (($entry.errors | get -o $cp) == null)
  })
  let updated = if ($missing | is-empty) {
    $entry
  } else {
    let batch = (enumerate-scopes-isolated $root_exp $missing)
    {
      trees: ($entry.trees | merge $batch.trees)
      errors: ($entry.errors | merge $batch.errors)
    }
  }
  let next_map = ($seeded | upsert $root_cp $updated)
  for s in $required {
    let err = ($updated.errors | get -o ([$s] | into cell-path))
    if $err != null { return {ok: false, err: $err, trees: $updated.trees, trees_by_root: $next_map} }
  }
  {ok: true, err: "", trees: $updated.trees, trees_by_root: $next_map}
}

export def closure-hash-try [
  manifest: string
  cmd: string
  docker: bool
  memo: record
  view: string = ""
  all_cmds: bool = false
  walk: bool = false
  index: record = {}
  trees: any = null
  resolved: any = null
  indexes: record = {}
  trees_by_root: record = {}
  dirty: record = {}
  bound: bool = false
]: nothing -> record {
  let base = if ($view | is-empty) { $manifest } else { $"($manifest)!($view)" }
  let base = if $bound { $"bound:($base)" } else { $base }
  let base = if $all_cmds { $"($base)+cmds" } else { $base }
  let key = if ($cmd | is-empty) { $base } else { $"($base)#($cmd)" }
  let key_cp = ([$key] | into cell-path)
  let hit = ($memo | get -o $key_cp)
  if $hit != null {
    return {
      ok: true
      err: ""
      hash: $hit
      memo: $memo
      index: $index
      indexes: $indexes
      dirty: $dirty
      trees_by_root: $trees_by_root
    }
  }

  let r = if $resolved != null {
    $resolved
  } else {
    let rr = (try { {ok: true, val: (resolve-manifest $manifest $cmd $view $all_cmds)} } catch { |err|
      {ok: false, err: ($err.rendered? | default $err.msg)}
    })
    if not $rr.ok {
      return {ok: false, err: $rr.err, hash: "", memo: $memo, index: $index, indexes: $indexes, dirty: $dirty, trees_by_root: $trees_by_root}
    }
    $rr.val
  }
  let prep = (try {
    let root_exp = ($r.root | path expand)
    let ri = (get-root-index $indexes $root_exp $index)
    let sr = (ensure-root-scopes $r $docker $all_cmds $walk $trees $trees_by_root)
    {ok: true, root_exp: $root_exp, ri: $ri, sr: $sr}
  } catch { |err|
    {ok: false, err: ($err.rendered? | default $err.msg)}
  })
  if not $prep.ok {
    return {ok: false, err: $prep.err, hash: "", memo: $memo, index: $index, indexes: $indexes, dirty: $dirty, trees_by_root: $trees_by_root}
  }
  let root_exp = $prep.root_exp
  let root_cp = ([$root_exp] | into cell-path)
  let ri = $prep.ri
  let sr = $prep.sr
  if not $sr.ok {
    return {ok: false, err: $sr.err, hash: "", memo: $memo, index: $ri.index, indexes: $ri.indexes, dirty: $dirty, trees_by_root: $sr.trees_by_root}
  }
  let dr = (try {
    dep-hashes $r.deps $docker $memo $all_cmds $walk {} $ri.indexes $sr.trees_by_root $dirty $bound
  } catch { |err|
    {ok: false, err: ($err.rendered? | default $err.msg), hashes: [], memo: $memo, indexes: $ri.indexes, dirty: $dirty, trees_by_root: $sr.trees_by_root}
  })
  if not $dr.ok {
    return {ok: false, err: $dr.err, hash: "", memo: $dr.memo, index: $ri.index, indexes: $dr.indexes, dirty: $dr.dirty, trees_by_root: $dr.trees_by_root}
  }
  let root_trees = (($dr.trees_by_root | get $root_cp).trees)
  let ctx_res = (try {
    {ok: true, ctx: (context-hashes $r.contexts $docker $root_exp {} $root_trees $dr.indexes $dr.dirty)}
  } catch { |err|
    {ok: false, err: ($err.rendered? | default $err.msg)}
  })
  if not $ctx_res.ok {
    return {ok: false, err: $ctx_res.err, hash: "", memo: $dr.memo, index: $ri.index, indexes: $dr.indexes, dirty: $dr.dirty, trees_by_root: $dr.trees_by_root}
  }
  let ctx = $ctx_res.ctx
  let tail = (try {
    let own = (compute-fingerprint-pure $r.paths $r.excludes $docker $root_exp $r.project ($dr.hashes ++ $ctx.hashes ++ $r.invocation) {} $root_trees $bound $ctx.indexes $ctx.dirty ($r.src_groups? | default []) $dr.memo $dr.trees_by_root)
    {ok: true, own: $own}
  } catch { |err|
    {ok: false, err: ($err.rendered? | default $err.msg)}
  })
  if not $tail.ok {
    let cur_root_idx = ($ctx.indexes | get $root_cp)
    return {ok: false, err: $tail.err, hash: "", memo: $dr.memo, index: $cur_root_idx, indexes: $ctx.indexes, dirty: $ctx.dirty, trees_by_root: $dr.trees_by_root}
  }
  let next_idx = ($tail.own.indexes | get $root_cp)
  {
    ok: true
    err: ""
    hash: $tail.own.hash
    memo: ($tail.own.memo | upsert $key_cp $tail.own.hash)
    index: $next_idx
    indexes: $tail.own.indexes
    dirty: $tail.own.dirty
    trees_by_root: $tail.own.trees_by_root
  }
}

# A target's fingerprint folds its deps' — see dep-hashes for where those come
# from.
#
# `memo` is threaded rather than closed over because nushell closures cannot
# mutate an outer binding. Keyed by manifest plus view, cmd and scope flavor —
# each selects a different file set from the same file, so a shared key would
# hand one scope another's hash. A diamond within one key is walked once.
export def closure-hash [
  manifest: string
  cmd: string
  docker: bool
  memo: record
  view: string = ""
  all_cmds: bool = false
  walk: bool = false
  index: record = {}
  trees: any = null
  resolved: any = null
  indexes: record = {}
  trees_by_root: record = {}
]: nothing -> record {
  let res = (closure-hash-try $manifest $cmd $docker $memo $view $all_cmds $walk $index $trees $resolved $indexes $trees_by_root {})
  if not $res.ok { error make { msg: $res.err } }
  flush-indexes $res.dirty
  $res
}

# The full key for a resolved manifest: its own inputs, chained to its deps'
# hashes and its context directories'. The L0 stamp and cache.nu's lookup both
# take it from here, so the two cannot disagree about what a target's key is.
#
# `walk` hashes the closure from manifests rather than trusting dep stamps. A
# caller that runs before go-task has run the deps needs it: a dep's stamp is
# only refreshed when the dep runs, so until then it can hold a hash from
# before an edit.
# A single read-only plan can pass its dependency memo to sibling targets
# with the same walk and Docker settings. Each target still hashes its own inputs.
export def manifest-fingerprint [r: record, docker: bool = false, all_cmds: bool = false, walk: bool = false, index: record = {}, trees: any = null, indexes: record = {}, trees_by_root: record = {}, --memo: record = {}]: nothing -> record {
  let root_exp = ($r.root | path expand)
  let root_cp = ([$root_exp] | into cell-path)
  let ri = (get-root-index $indexes $root_exp $index)
  # Once per invocation, above the fan-out: every dep below reads this.
  let sr = (ensure-root-scopes $r $docker $all_cmds $walk $trees $trees_by_root)
  if not $sr.ok { error make { msg: $sr.err } }
  let dr = (dep-hashes ($r.deps? | default []) $docker $memo $all_cmds $walk {} $ri.indexes $sr.trees_by_root {})
  if not $dr.ok { error make { msg: $dr.err } }
  let root_trees = (($dr.trees_by_root | get $root_cp).trees)
  let ctx = (context-hashes ($r.contexts? | default []) $docker $root_exp {} $root_trees $dr.indexes $dr.dirty)
  # The gate sees the full environment. Its groups reintroduce their own
  # keys after the shared sources and dependency hashes have been computed.
  let unit = ($r.unit_test? == true) and not $docker and not $all_cmds
  let invocation = if $unit { $r.unit_invocation? | default $r.invocation } else { $r.invocation? | default [] }
  let own = (compute-fingerprint-pure $r.paths $r.excludes $docker $root_exp $r.project ($dr.hashes ++ $ctx.hashes ++ $invocation) {} $root_trees false $ctx.indexes $ctx.dirty ($r.src_groups? | default []) $dr.memo $dr.trees_by_root ($ctx.hashes ++ $invocation))
  flush-indexes $own.dirty
  if $unit {
    let pairs = (environment-pairs ($r.env_names? | default []) ($r.assignments? | default {}))
    let keys = ($pairs | each {|pair| {($pair.0): ($pair | to json -r | hash sha256)} } | into record)
    return ($own | insert unit_env $keys | update hash ([$own.hash $keys (test-inputs)] | to json -r | hash sha256))
  }
  $own
}

# Hash each context directory over its own contents. Rooted AT the directory so
# the walk covers it and nothing else, while ignore rules still compose from the
# repo root.
def context-hashes [dirs: list<string>, docker: bool, root: string, index: record = {}, trees: record = {}, indexes: record = {}, dirty: record = {}]: nothing -> record {
  mut cur_indexes = $indexes
  mut cur_dirty = $dirty
  mut hashes = []
  for d in $dirs {
    let fp = (compute-fingerprint-pure ["**/*"] [] $docker $root ($root | path join $d) [] $index $trees false $cur_indexes $cur_dirty)
    $hashes ++= [$fp.hash]
    $cur_indexes = $fp.indexes
    $cur_dirty = $fp.dirty
  }
  {hashes: $hashes, indexes: $cur_indexes, dirty: $cur_dirty}
}

# Resolve each dep to its fingerprint. The stamp is a memo of that value, left
# by a `task` run go-task ordered ahead of this one; reading it keeps each
# target's sources walked once per invocation rather than once per dependent,
# which is what makes a per-target invocation model affordable on deep graphs.
#
# Only the narrow content flavor is memoized: a stamp records whichever scope
# wrote it, and every stamped call the generated Taskfiles emit is content-only
# and cmd-scoped.
def dep-hashes [nodes: list<record>, docker: bool, memo: record, all_cmds: bool = false, walk: bool = false, index: record = {}, indexes: record = {}, trees_by_root: record = {}, dirty: record = {}, bound: bool = false]: nothing -> record {
  if ($nodes | is-empty) { return {ok: true, err: "", hashes: [], memo: $memo, indexes: $indexes, dirty: $dirty, trees_by_root: $trees_by_root} }

  mut cur_memo = $memo
  mut cur_indexes = $indexes
  mut cur_dirty = $dirty
  mut cur_tbr = $trees_by_root
  mut hashes = []
  for d in $nodes {
    let cached = if (dep-stamp-trusted? $d $docker $all_cmds $walk) { open --raw $d.stamp | str trim } else { "" }
    if not ($cached | is-empty) {
      $hashes ++= [$cached]
    } else {
      if not ($d.manifest | path exists) {
        return {ok: false, err: $"fingerprint: dep manifest not found: ($d.manifest)", hashes: [], memo: $cur_memo, indexes: $cur_indexes, dirty: $cur_dirty, trees_by_root: $cur_tbr}
      }
      let res = (closure-hash-try $d.manifest "" $docker $cur_memo $d.view $all_cmds $walk {} null null $cur_indexes $cur_tbr $cur_dirty $bound)
      $cur_memo = $res.memo
      $cur_indexes = $res.indexes
      $cur_dirty = $res.dirty
      $cur_tbr = $res.trees_by_root
      if not $res.ok {
        return {ok: false, err: $res.err, hashes: [], memo: $cur_memo, indexes: $cur_indexes, dirty: $cur_dirty, trees_by_root: $cur_tbr}
      }
      $hashes ++= [$res.hash]
    }
  }
  {ok: true, err: "", hashes: $hashes, memo: $cur_memo, indexes: $cur_indexes, dirty: $cur_dirty, trees_by_root: $cur_tbr}
}

# resolve-manifest — concrete inputs from a .bayt/bayt.<n>.json: srcs, the
# manifest itself (always included, so any srcs/cmds/env/deps edit in bayt.cue
# flips the hash and every target — even srcs-less ones — gets a stable stamp),
# and the deps whose own fingerprints fold into this one.
#
# `chainedDeps` is one link of the Merkle chain, not a transitive closure — a
# dep two hops out appears only in the intermediate's own list. Folding each
# dep's fingerprint reaches the rest by recursion.
# --cmd selects a per-cmd entry: its srcs feed in and the stamp name
# picks up `.<cmd>`. The `stamp` field is informational only; callers
# pick the stamp path via --stamp-file.
# `../` hops from a project dir to the repo root: one per path segment. A
# "." segment is none: dir "." roots a project at itself.
def dir-hops [dir: string]: nothing -> int {
  $dir | path split | where { |s| not ($s | is-empty) and $s != "." } | length
}

# The project a manifest belongs to, anchored on the manifest rather than the
# cwd: a dep manifest is opened from wherever the consumer happens to be.
export def manifest-project [manifest: string]: nothing -> string {
  let mdir = ($manifest | path dirname | path expand)
  if ($mdir | path basename) == ".bayt" { $mdir | path dirname } else { $mdir }
}

# The repo root, from a manifest and the project dir it declares.
export def manifest-root [manifest: string, dir: string]: nothing -> string {
  (0..<(dir-hops $dir) | reduce --fold (manifest-project $manifest) { |_, acc| $acc | path dirname }) | path expand
}

# An unpinned local exploration reuses its last success until inputs change.
# Keep unset distinct from an explicit empty filter or fuel.
export def test-inputs [] {
  let seeds = (environment-pairs [BATTERY_SEED GITHUB_SHA] | into record)
  let explicit = ($seeds.BATTERY_SEED | default "")
  let seed = if ($explicit | is-empty) { $seeds.GITHUB_SHA | default "" } else { $explicit }
  let options = (environment-pairs [MECHA_GENERATED_FUEL CORTEX_FAST_GENERATED_FUEL HOST_GENERATED_FUEL HOST_BATTERY_PROFILE HOST_WORKERS CASE_FILTER MECHA_SQL_SOURCE NATIVE_Z3_VERSION]
    | each {|pair| {name: $pair.0, value: $pair.1} })
  {seed: $seed, options: $options}
}

# Task assigns defaults only when the caller did not supply a value.
export def environment-pairs [names: list<string>, defaults: record = {}] {
  ($names | each { |name|
    let value = if $nu.os-info.name == "windows" {
      $env | get -o --ignore-case $name | default ($defaults | get -o --ignore-case $name)
    } else {
      $env | get -o $name | default ($defaults | get -o $name)
    }
    [$name $value]
  })
}

export def resolve-manifest [manifest: string, cmd: string = "", view: string = "", all_cmds: bool = false]: nothing -> record {
  let file = (open --raw $manifest | from json)
  # A synthetic view is a manifest-shaped record inside its parent's
  # `synthetics` map, not a file of its own.
  let m = if ($view | is-empty) { $file } else {
    let syn = ($file.synthetics? | default {} | get -o $view)
    # `emitsSrcs: false` is the one reason a view is legitimately absent: the
    # target exports no sources, so a consumer's `:X:srcs` edge carries no
    # files. Any other absence is a generator bug.
    let syn = if $syn != null { $syn } else if $view == "srcs" and (($file.emitsSrcs? | default true) == false) {
      {name: $"($file.name)_($view)", dir: $file.dir, srcs: {globs: [], exclude: []}, outs: {globs: [], exclude: []}, chainedDeps: [], cmds: []}
    } else {
      error make { msg: $"fingerprint: ($manifest) has no synthetic view '($view)'" }
    }
    # `_outs` is a product of its parent target, so its input closure is the
    # producer's own. `srcs` and `bayt` are static file views whose file set
    # lives in `synthetics.<view>.outs` and whose chain is `transitiveDeps`.
    if $view == "outs" {
      $file | upsert name $syn.name
    } else {
      let same = (($syn.transitiveDeps? | default []) | each { |d| {name: $d, dir: $syn.dir} })
      let cross = (($syn.transitiveCrossDeps? | default []) | each { |d| {name: $d.name, dir: $d.dir} })
      {
        name:        $syn.name
        dir:         $syn.dir
        srcs:        $syn.outs
        outs:        {globs: [], exclude: []}
        state:       {globs: [], exclude: []}
        cmds:        []
        chainedDeps: ($same ++ $cross)
      }
    }
  }
  let is_static_view = ($view in ["srcs", "bayt"])
  let consumer_dir = $m.dir
  let hops = (dir-hops $consumer_dir)
  let up = (0..<$hops | each { "../" } | str join)
  # Anchored on the manifest, not the cwd: a dep manifest is opened from
  # wherever the consumer happens to be, and a cwd-derived root would resolve
  # that dep's own deps against the consumer's project.
  let project = (manifest-project $manifest)
  let root = (manifest-root $manifest $consumer_dir)
  # A `:X:srcs` dep names a synthetic view, which gen_bayt emits inside its
  # parent's manifest rather than as `bayt.X_srcs.json` — that file does not
  # exist. The views are a closed set and no target may take one of their
  # names, so the suffix decides, and the dep resolves to the parent file plus
  # the view to select from it.
  # The image scope walks the whole serialized graph, not just the next hop:
  # cross-project edges the Dockerfile COPYs from live in transitiveCrossDeps,
  # and the target's own bayt view enumerates the rendered files it COPYs in
  # (Dockerfile, compose fragment, Taskfiles).
  let _cross = (if $all_cmds and (not $is_static_view) {
    ($m.transitiveCrossDeps? | default [] | each { |d| {name: $d.name, dir: $d.dir} })
  } else { [] })
  let _own_bayt = (if $all_cmds and (not $is_static_view) and (($file.synthetics? | default {} | get -o "bayt") != null) {
    [{name: $"($file.name)_bayt", dir: $m.dir}]
  } else { [] })
  let dep_nodes = (($m.chainedDeps ++ $_cross ++ $_own_bayt) | each { |d|
    let base = (if ($d.dir | is-empty) or $d.dir == "." { $root } else { $"($root)/($d.dir)" })
    let view = ($synthetic_views | where { |v| $d.name | str ends-with $"_($v)" } | get -o 0 | default "")
    let owner = (if ($view | is-empty) { $d.name } else {
      $d.name | str substring ..<(($d.name | str length) - ($view | str length) - 1)
    })
    let stamp_target = (if $view == "outs" { $owner } else { $d.name })
    {
      manifest: $"($base)/.bayt/bayt.($owner).json"
      view:     $view
      # The dep's own scope, root-relative: plan-scopes enumerates each one
      # once for the whole invocation.
      dir:      $d.dir
      # The stamp keeps the dep's own name: it is a memo of this node, and the
      # parent's stamp is a different value. `_outs` maps to the producer's
      # stamp since the producer task is what materializes it on host.
      stamp:    $"($base)/.task/bayt/($stamp_target).hash"
    }
  })
  # A context the target COPYs --from is a build input. An image ref needs no
  # walk — it rides the manifest bytes, which are already hashed — but a
  # directory does: the path is fixed while its contents are not. It folds in
  # as its own hash rather than as a glob, because the srcs walk is rooted at
  # the project and a context lives outside it.
  let contexts = (if $all_cmds and (not $is_static_view) {
    ($file | get -o dockerfile.preambleCopyContexts | default [])
      | each { |c| $c | get -o image }
      | where { |i| $i != null and (not ($i | str contains ":")) and (($root | path join $i) | path type) == "dir" }
  } else { [] })

  let manifest_loc = (($manifest | path dirname | path expand) | path join ($manifest | path basename))
  let manifest_rel = ($manifest_loc | path relative-to $project)
  let manifest_path = if $nu.os-info.name == "windows" { $manifest_rel | str replace -a '\' '/' } else { $manifest_rel }
  let scope = if ($cmd | is-empty) {
    # Target-level and image-level scope union each cmd's independently filtered
    # srcs (preserving per-cmd excludes so an exclude on cmd A never masks
    # inputs of cmd B), plus the manifest file itself.
    let groups = (if ($m.cmds | is-empty) {
      [{paths: ([$manifest_path] ++ $m.srcs.globs), excludes: $m.srcs.exclude}]
    } else {
      [{paths: [$manifest_path], excludes: []}] ++ ($m.cmds | each { |c|
        {
          paths:    ($m.srcs.globs ++ $c.srcs.globs | uniq)
          excludes: ($m.srcs.exclude ++ $c.srcs.exclude | uniq)
        }
      })
    })
    {
      env: ($m.cmds | each { |c| $c.srcs.env? | default [] } | flatten)
      stamp_name: $m.name
      srcs:       ($m.srcs.globs   ++ ($m.cmds | each { |c| $c.srcs.globs }   | flatten) | uniq)
      excludes:   ($m.srcs.exclude ++ ($m.cmds | each { |c| $c.srcs.exclude } | flatten) | uniq)
      src_groups: $groups
    }
  } else {
    let entry = ($m.cmds | where name == $cmd | first)
    if $entry == null {
      error make { msg: $"fingerprint: cmd ($cmd) not found in manifest ($manifest)" }
    }
    {
      env: ($entry.srcs.env? | default [])
      stamp_name: $"($m.name).($cmd)"
      srcs:       $entry.srcs.globs
      excludes:   $entry.srcs.exclude
      src_groups: [{paths: ([$manifest_path] ++ $entry.srcs.globs), excludes: $entry.srcs.exclude}]
    }
  }
  let invocation = if $all_cmds or ($view | is-not-empty) { [] } else {
    let selected = ($env.BAYT_INVOCATION? | default '{}' | from json)
    if ($selected.manifest? | default "") in [($manifest | path expand) $manifest_loc] {
      [($selected.value | to json --raw | hash sha256)]
    } else { [] }
  }
  # Keep values out of manifests, per-file reports and the cache's source index.
  let names = (($m.srcs.env? | default []) ++ $scope.env | uniq | sort)
  let pairs = (environment-pairs $names ($m.env? | default {}))
  let ambient = if ($pairs | is-empty) { [] } else { [({env: $pairs} | to json -r | hash sha256)] }
  let test = ($m.name == "test" or ($m.cache?.test? | default false) or (compact-entry $m))
  {
    force: (($env.BAYT_CACHE_ENABLED? == "false") and (($invocation | is-not-empty) or ($test and not $all_cmds)))
    env_names: $names
    assignments: ($m.env? | default {})
    incremental: ($m.taskfile?.incremental? | default true)
    invocation: ($invocation ++ $ambient)
    unit_invocation: $invocation
    unit_test: ($m.name == "test" and ($view | is-empty) and not $all_cmds)
    stamp:      $".task/bayt/($scope.stamp_name).hash"
    # Ignore rules compose from the repo root down, and `up` is already the hop
    # count to it. Without this the project's own .gitignore would be the only
    # one applied, and the root's `**/.task/`, `dist` and friends would be missed.
    root:       $root
    project:    $project
    # Project-relative, so the spelling a caller used cannot change the hash:
    # the srcs walk finds this same file, and two spellings of it would survive
    # dedup and get hashed twice.
    paths:      ([$manifest_path] ++ $scope.srcs)
    deps:       $dep_nodes
    contexts:   $contexts
    excludes:   $scope.excludes
    src_groups: $scope.src_groups
    # state entries gate presence like outs when state.cache is false, and
    # never enter :outs. Mounted cache overlays (state.cache == true) are
    # unmounted at container runtime and must not fail status:.
    outs:       ($m.outs.globs ++ (if ($m.state?.cache? | default false) { [] } else { $m.state?.globs? | default [] }))
  }
}

# Union manifest (when present) and positional inputs into one record.
# Stamp path comes only from --stamp-file; manifest's `stamp` field is
# never auto-consumed, so bare --manifest just computes and prints.
def merge-inputs [
  manifest: string
  cmd: string
  paths: list<string>
  exclude: string
  outs: string
  stamp_file: string
  all_cmds: bool = false
]: nothing -> record {
  let cli_ex = (parse-list $exclude)
  let m = if ($manifest | is-empty) {
    # No manifest: positional paths are relative to the cwd and nothing above it
    # is in scope, so the cwd is the root.
    {paths: [], excludes: [], src_groups: [], outs: [], deps: [], contexts: [], root: ("." | path expand), project: ("." | path expand)}
  } else {
    resolve-manifest $manifest $cmd "" $all_cmds
  }
  let base_groups = ($m.src_groups? | default [] | each { |g|
    {paths: $g.paths, excludes: (($g.excludes ++ $cli_ex) | uniq)}
  })
  let merged_groups = if ($base_groups | is-empty) or ($paths | is-empty) {
    $base_groups
  } else {
    $base_groups ++ [{paths: $paths, excludes: $cli_ex}]
  }
  {
    stamp_file: $stamp_file
    root:       $m.root
    project:    $m.project
    assignments: ($m.assignments? | default {})
    deps:       $m.deps
    contexts:   $m.contexts
    invocation: ($m.invocation? | default [])
    unit_invocation: ($m.unit_invocation? | default [])
    env_names: ($m.env_names? | default [])
    force: ($m.force? | default false)
    unit_test: ($m.unit_test? | default false)
    paths:      (($m.paths ++ $paths) | uniq)
    excludes:   (($m.excludes ++ $cli_ex) | uniq)
    src_groups: $merged_groups
    outs:       (($m.outs ++ (parse-list $outs)) | uniq)
  }
}

# Print per-file rows; format chosen once from (docker, json).
def emit-rows [inputs: any, docker: bool, json: bool]: nothing -> nothing {
  let rows = if $docker {
    $inputs | transpose path attrs | each { |it| $it.attrs | insert path $it.path }
  } else {
    $inputs | transpose path sha256
  }
  for row in $rows {
    if $json {
      let out = if $docker { $row } else { {sha256: $row.sha256, path: $row.path} }
      print ($out | to json --raw)
    } else if $docker {
      let x = ($row | get -o xattr)
      let xs = if $x == null { "" } else { $"\t(format-xattrs $x)" }
      print $"($row.sha256)\t($row.mode)\t($row.user):($row.group)\t($row.mtime)\t($row.size)($xs)\t($row.path)"
    } else {
      print $"($row.sha256)\t($row.path)"
    }
  }
}

# One temp per writer, beside the stamp: the rename is only atomic within a
# filesystem, and a target reached through several dependents is stamped by
# several writers at once. They agree on the hash, so whichever rename lands
# last is right.
export def write-stamp [stamp_file: string, hash: string]: nothing -> nothing {
  let dir = ($stamp_file | path dirname)
  mkdir $dir
  let tmp = (mktemp --tmpdir-path $dir $"($stamp_file | path basename).XXXXXX")
  $hash | save -f $tmp
  mv -f $tmp $stamp_file
}

export def main [
  --manifest: string = ""
  --cmd: string = ""
  --exclude (-e): string = ""
  --outs (-o): string = ""
  --docker                       # docker-style: include mode/uid/mtime/size/xattr in hash + rows
  --json                         # structured output (NDJSON or one-line JSON with -q)
  --quiet (-q)                   # emit only the rolled-up hash
  --all-cmds                     # image scope: every cmd's srcs fold in too
  --stamp-file: string = ""      # check mode (silent, exit 0/1); + --update-stamp to write
  --update-stamp                 # write mode (atomic). Requires --stamp-file.
  ...paths: string
] {
  if $update_stamp and ($stamp_file | is-empty) {
    error make { msg: "fingerprint: --update-stamp requires --stamp-file" }
  }

  let merged = (merge-inputs $manifest $cmd $paths $exclude $outs $stamp_file $all_cmds)
  if ($merged.paths | is-empty) {
    error make { msg: "fingerprint: at least one path required (positional or --manifest)" }
  }

  if ($merged.stamp_file | is-not-empty) and ($merged.force or (
    not $docker and not $all_cmds and (masks-dep-input $merged)
  )) {
    rm -f $merged.stamp_file
    if $update_stamp { return }
    exit 1
  }
  let fp = (manifest-fingerprint $merged $docker $all_cmds)

  if not ($merged.stamp_file | is-empty) {
    if $update_stamp {
      write-stamp $merged.stamp_file $fp.hash
    } else {
      if not ($merged.stamp_file | path exists) { exit 1 }
      if not (outs-present $merged.outs) { exit 1 }
      let stored = (open --raw $merged.stamp_file | str trim)
      if $fp.hash != $stored { exit 1 }
    }
    return
  }

  if $quiet {
    if $json {
      print ({hash: $fp.hash} | to json --raw)
    } else {
      print $fp.hash
    }
  } else {
    emit-rows $fp.inputs $docker $json
  }
}

export def compact-entry [m: record]: nothing -> bool {
	(($m.cache?.full? | default false) or ($m.cache?.test? | default false)) and ($m.outs?.globs? | is-empty) and ($m.state?.globs? | is-empty)
}
