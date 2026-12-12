# generate.nu — walk the #render bundle and write every output file.
#
# Pure/impure split: CUE computes the full render (#render), this script
# reads the JSON output and writes files to disk.
#
# Usage (from a project directory containing bayt.cue):
#
#   bayt generate              # single project
#   bayt generate --recursive  # project + all cross-project deps
#   bayt generate --all        # every project in the workspace, topo order
#
# Or, referenced from sayt's auto-generation rulemap:
#
#   use ./generate.nu
#   generate [--recursive]
#
# bayt.cue MUST expose `project: <#project>`, declare `_baytProject: "<dir>"`,
# or sit beside a bayt.json that is the project value.
#
# Two-pass evaluation:
#   Pass 1: cue export ./bayt.cue -e project.targets --out json
#           Fast — no generators run. Extracts cross-project dep strings.
#   Pass 2: echo '{"depManifestsIn":{...}}' | cue export - [./bayt.cue] .bayt/render.cue -e _render --out json
#           Full render from the generated driver, with resolved dep
#           manifests injected via stdin.
#
# Every run walks up to the workspace root (cue.mod/ marker) and scans it;
# a project rooted at itself (dir ".") containing the cwd is the run's root
# instead. --recursive and --all topo-order the dep graph and regenerate
# leaf-first — parallel within dependency levels (see run-schedule) — and
# --all regenerates each nested root in a pass of its own.
#
# Files emitted, relative to the project's dir. ALL bayt-generated
# files live under `.bayt/` with the `<tool>.<target>.<ext>` convention.
# Tool roots (Taskfile.yml, compose.yaml, skaffold.yaml) are
# user-authored composition points — bayt never writes them; each
# hand-written root includes the .bayt/ fragments it wants.
#
#   .bayt/bayt.<n>.json                 per-target canonical manifest
#   .bayt/Taskfile.yml                  launch root for bayt-initiated `task -t`
#   .bayt/Taskfile.bayt.yml             bayt namespace (target + dep includes)
#   .bayt/Taskfile.<n>.yaml             per-target go-task include
#   .bayt/Dockerfile.<n>                per-target Dockerfile
#   .bayt/compose.yaml                  compose aggregate include
#   .bayt/compose.<n>.yaml              per-target compose include
#   .bayt/skaffold.<n>.yaml             per-target skaffold include
#   .bayt/bake.<n>.hcl                  per-target bake HCL
#   .bayt/vscode.<n>.json               per-target vscode task entries
#                                       (user concatenates into
#                                       .vscode/tasks.json; sayt lint
#                                       warns on drift — vscode's
#                                       tasks.json has no native include
#                                       so we don't touch it directly)
#
# Existing files are overwritten atomically (tmp + rename). The entire
# .bayt/ directory is rebuilt on every run so removed targets don't
# leave stale per-target files behind.

use ../runtime/tools.nu [run-cue, run-nu]
use ../runtime/ignore.nu [walk-scope]

const core_import = "github.com/bonisoft3/bayt/core:bayt"

# BAYT_TIMING=1 prints generate phase timings to stderr.
def print-timing [label: string, start: datetime] {
	if ($env.BAYT_TIMING? | default "") != "" {
		print -e $"BAYT_TIMING generate ($label): ((date now) - $start)"
	}
}

# The workspace's files, as git sees them in a work tree: tracked and
# untracked-but-not-ignored, under every exclude git honours. Where there is
# no work tree — a build context leaves .git out — the walk that honours the
# .gitignore files stands in. Any other git failure is fatal.
def workspace-files [workspace_root: string]: nothing -> list<string> {
	let in_repo = if (which git | is-empty) { false } else {
		let r = (do { cd $workspace_root; ^git rev-parse --is-inside-work-tree } | complete)
		if $r.exit_code == 0 { true } else if ($r.stderr | str contains "not a git repository") { false } else {
			error make {msg: $"bayt: git cannot read the workspace at ($workspace_root): ($r.stderr | str trim)"}
		}
	}
	if not $in_repo { return (walk-scope ($workspace_root | path expand) --no-git) }
	let listed = (do { cd $workspace_root; ^git ls-files -z --cached --others --exclude-standard } | complete)
	if $listed.exit_code != 0 {
		error make {msg: $"bayt: cannot list the workspace's files at ($workspace_root): ($listed.stderr | str trim)"}
	}
	if ($listed.stdout | describe) == "string" {
		$listed.stdout | split row (char nul) | where { |p| not ($p | is-empty) }
	} else {
		let bayt_sfx = ("/bayt.cue" | into binary)
		let mod_sfx = ("/cue.mod/module.cue" | into binary)
		let items = (
			$listed.stdout
			| bytes split 0x[00]
			| where { |b| ($b | bytes length) > 0 }
			| each { |b|
				# Prefix '/' so `decode utf-8` never strips a leading U+FEFF filename character as BOM.
				let padded = ([0x[2f] $b] | bytes collect)
				let s = (try { $padded | decode utf-8 } catch { "" })
				if (($s | encode utf-8) == $padded) {
					{ok: ($s | str substring 1..)}
				} else if ($b | bytes ends-with $bayt_sfx) or ($b | bytes ends-with $mod_sfx) {
					{bad: ($b | encode hex)}
				} else {
					null
				}
			}
			| compact
		)
		let bad = ($items | where { |it| "bad" in ($it | columns) })
		if ($bad | is-not-empty) {
			error make {msg: $"bayt: workspace manifest path is not valid UTF-8: (($bad | first).bad)"}
		}
		$items | each { |it| $it.ok }
	}
}

# scan-projects runs ONE parallel `cue export` per bayt.cue and returns
# [{path, name, dir_rel, targets}] — the single CUE read behind the
# project index (name → dir), the topo schedule, and regen's pass 1.
# One read, not one per consumer: `cue export` costs ~40 ms here but the
# pass-2 render costs seconds, so keep work out of pass 2, not out of here.
export def scan-projects [workspace_root: string] {
	# Drop bayt's own package + stacks files and nested CUE modules that are
	# not this workspace's members (is-member), which belong to their own
	# workspace. Anchor repo-relative paths to workspace_root so downstream
	# `cue export` works from any cwd.
	let all_files = if $nu.os-info.name == "windows" {
		workspace-files $workspace_root | each { |p| $p | str replace --all '\' '/' }
	} else {
		workspace-files $workspace_root
	}
	let nested_mods = ($all_files
		| where ($it | str ends-with "/cue.mod/module.cue")
		| each { |p| $p | str replace --regex '/cue\.mod/module\.cue$' '' }
		| uniq
		| where { |m| not (is-member $workspace_root $m) }
	)
	let rel_paths = ($all_files
		| where ($it | str ends-with "/bayt.cue") or $it == "bayt.cue"
		| where not ($it | str starts-with "plugins/bayt/core/")
		| where not ($it | str starts-with "plugins/bayt/stacks/")
		| where { |p|
			let dir = if $p == "bayt.cue" { "." } else { $p | str replace --regex '/bayt\.cue$' '' }
			not ($nested_mods | any { |m| $dir == $m or ($dir | str starts-with $"($m)/") })
		}
		| each { |p| $workspace_root | path join $p }
	)
	# The cue stub installs on its first run; concurrent first runs race that
	# install and find it half-written ("http:cue.toml does not have an
	# executable named cue"), so one run comes before the par-each.
	run-cue version | ignore
	$rel_paths | par-each { |path| project-row $path $workspace_root } | compact
}

def _rel-native-under-ws [p: string, workspace_root: string]: nothing -> string {
	let fmt = { |r: string| if ($r | str trim) == "" { "." } else if $nu.os-info.name == "windows" { scan-dir $r } else { $r } }
	if ($p | path exists) and ($workspace_root | path exists) {
		let p_exp = ($p | path expand)
		let ws_exp = ($workspace_root | path expand)
		let phys = (try { $p_exp | path relative-to $ws_exp } catch { null })
		if $phys != null { return (do $fmt $phys) }
		let p_lex = ($p | path expand --no-symlink)
		let ws_lex = ($workspace_root | path expand --no-symlink)
		for cand in [
			[($p_lex) ($ws_lex)]
			[($p_lex) ($ws_exp)]
			[((($p_lex | path dirname | path expand) | path join ($p_lex | path basename))) ($ws_exp)]
		] {
			let rel = (try { ($cand | get 0) | path relative-to ($cand | get 1) } catch { null })
			if $rel != null { return (do $fmt $rel) }
		}
		return (do $fmt ($p_lex | path relative-to $ws_lex))
	}
	scan-dir ($p | path relative-to $workspace_root)
}

def _rel-under-ws [p: string, workspace_root: string]: nothing -> string {
	_rel-native-under-ws $p $workspace_root
}

def project-row [path: string, workspace_root: string] {
	let p = (read-project $path)
	if $p == null { null } else {
		# Dir "." roots a project at itself, wherever it sits; nested in
		# this workspace, it is placed where it sits, never at this root.
		let rooted = ($p.dir == ".")
		let dir_rel = if $rooted {
			_rel-under-ws ($path | path dirname) $workspace_root
		} else if ($p.dir | str trim) == "" { "." } else { $p.dir }
		{path: $path, name: $p.name, dir_rel: $dir_rel, targets: $p.targets, rooted: $rooted}
	}
}

# scan-ancestors reads only bayt.cue files on the ancestor chain from `here` up
# to `workspace_root`, stopping at the first rooted project: no sibling can
# contain `here`, and no outer ancestor can outrank a rooted inner one in root-for.
export def scan-ancestors [workspace_root: string, here: string] {
	let root_exp = ($workspace_root | path expand)
	let start_rel = (_rel-under-ws $here $workspace_root)
	mut dir = if $start_rel == "." { $root_exp } else { $root_exp | path join $start_rel }
	mut rows = []
	loop {
		let rel = (_rel-under-ws $dir $workspace_root)
		let skip = (($rel | str starts-with "plugins/bayt/core/") or $rel == "plugins/bayt/core" or ($rel | str starts-with "plugins/bayt/stacks/") or $rel == "plugins/bayt/stacks")
		let cue_path = if $rel == "." { $workspace_root | path join "bayt.cue" } else { $workspace_root | path join $rel "bayt.cue" }
		if (not $skip) and ($cue_path | path exists) {
			let row = (project-row $cue_path $workspace_root)
			if $row != null {
				$rows = ($rows | append $row)
				if $row.rooted { break }
			}
		}
		if $dir == $root_exp { break }
		let parent = ($dir | path dirname)
		if $parent == $dir { break }
		$dir = $parent
	}
	$rows
}

# read-split-project loads a project's pre-resolved JSON when present:
# `_baytProject: "<rel>"` pointing to a directory containing project.json and
# targets/<name>.json takes precedence over any sibling bayt.json.
def read-split-project [path: string]: nothing -> any {
	let dir = ($path | path dirname)
	let json_path = ($dir | path join "bayt.json")
	let lines = (open --raw $path | lines | each {|l| $l | str trim })
	let split = ($lines | where {|l| $l | str starts-with "_baytProject:" })
	if ($split | is-not-empty) {
		let rel = ($split | first | str replace "_baytProject:" "" | str trim | from json)
		let proj_dir = ($dir | path join $rel)
		let proj_file = ($proj_dir | path join "project.json")
		if not ($proj_file | path exists) {
			error make {msg: $"bayt: ($path) declares _baytProject: \"($rel)\" but ($proj_file) is missing"}
		}
		let base = (open --raw $proj_file | from json)
		let targets_dir = ($proj_dir | path join "targets")
		if not (($targets_dir | path exists) and (($targets_dir | path type) == "dir")) {
			error make {msg: $"bayt: ($path) declares _baytProject: \"($rel)\" but ($targets_dir) is missing"}
		}
		let targets = (
			ls $targets_dir
			| where {|e| $e.type == "file" and ($e.name | str ends-with ".json") }
			| sort-by name
			| reduce -f {} {|it, acc| $acc | insert ($it.name | path parse | get stem) (open --raw $it.name | from json) }
		)
		return ($base | upsert targets $targets)
	}
	if ($json_path | path exists) { return (open --raw $json_path | from json) }
	if ($lines | any {|l| $l == "_baytJson: true" }) {
		error make {msg: $"bayt: ($path) declares _baytJson: true but sibling ($json_path) is missing"}
	}
	null
}

# CUE resolves a file's imports in the module of the working directory, so a
# bayt.cue is evaluated from its own: a run inside one member module reaches
# projects of another.
def --wrapped cue-beside [bayt_cue: string, ...args]: any -> any {
	let input = $in
	cd ($bayt_cue | path expand | path dirname)
	$input | run-cue ...$args
}

# read-project reads the project a bayt.cue declares, or null for one that
# declares none. A sibling bayt.json or `_baytProject` dir is the project value
# itself — open it when present, failing loudly if a declared stub's JSON is missing.
def read-project [path: string]: nothing -> any {
	let pre = (read-split-project $path)
	if $pre != null { return $pre }
	let r = (do { cue-beside $path export bayt.cue -e '{name: project.name, dir: project.dir, targets: project.targets}' --out json } | complete)
	if $r.exit_code != 0 {
		# A bayt.cue with no `project` defines schemas (a stack or a
		# consumer's roster), not a project — skip it.
		if ($r.stderr | str contains 'reference "project" not found') { return null }
		error make {msg: $"bayt: project scan failed for ($path)\n($r.stderr)"}
	}
	$r.stdout | from json
}

# check-dirs holds each project a root generates to its declared dir: where
# its bayt.cue sits relative to that root. The dir is authored and never
# inferred, so a stale one fails here instead of writing a .bayt/ elsewhere.
export def check-dirs [rows: table, workspace_root: string] {
	for r in $rows {
		let at = (_rel-under-ws ($r.path | path dirname) $workspace_root)
		if $at != $r.dir_rel {
			error make {msg: $"bayt: ($r.name) declares dir ($r.dir_rel) but its bayt.cue sits at ($at) under ($workspace_root)"}
		}
	}
}

# partition-scan splits one root's scan: the projects it generates (local);
# the projects nested in it that are rooted at themselves, each generated in
# its own pass with its subtree (nested); and the index refs resolve against,
# which marks a nested root so a ref to it is refused by name.
export def partition-scan [scanned: table]: nothing -> record {
	let rooted = ($scanned | where {|r| $r.rooted and $r.dir_rel != "." })
	# By where each bayt.cue sits: a project below a nested root declares its
	# dir relative to that root, not to this one.
	let roots = ($rooted | each {|n| scan-dir ($n.path | str replace --all '\' '/' | path dirname) })
	let under = {|at|
		let at_norm = (scan-dir ($at | str replace --all '\' '/'))
		$roots | any {|n| $at_norm == $n or ($at_norm | str starts-with $"($n)/") }
	}
	let below = {|at|
		let at_norm = (scan-dir ($at | str replace --all '\' '/'))
		$roots | any {|n| $at_norm | str starts-with $"($n)/" }
	}
	let local = ($scanned | where {|r| not (do $under ($r.path | str replace --all '\' '/' | path dirname)) })
	# Only the outermost get a pass here; each generates its own nested roots.
	let nested = ($rooted | where {|r| not (do $below ($r.path | str replace --all '\' '/' | path dirname)) })
	let index = ($local | reduce -f {} { |row, acc| $acc | insert $row.name $row.dir_rel })
	let index = ($rooted | reduce -f $index { |row, acc| $acc | insert $row.name {rooted: $row.dir_rel} })
	{local: $local, nested: $nested, index: $index}
}

# dep-to-dir resolves a Bazel-style cross-project ref ("project:target")
# to a workspace-root-relative dir via the project index. Caller must
# have already filtered out same-project refs (leading `:`).
def dep-to-dir [dep: string, index: record] {
	let project = ($dep | split row ":" | first)
	let dir = ($index | get --optional $project)
	if $dir == null {
		error make {msg: $"bayt: cross-project ref ($dep) refers to unknown project '($project)' — known projects: (($index | columns | str join ', '))"}
	}
	# Rooted at itself, it has no siblings: its manifests state dir ".", its
	# own root, which a dependent here would read as this one.
	if ($dir | describe | str starts-with "record") {
		error make {msg: $"bayt: cross-project ref ($dep) names ($project), rooted at itself in ($dir.rooted) \(dir \".\"\); a project of another root cannot depend on it"}
	}
	$dir
}

# clear-bayt-dir empties a project's .bayt/ so removed targets leave no stale
# files, keeping .env: the one file there bayt never writes.
export def clear-bayt-dir [bayt_dir: string] {
	mkdir $bayt_dir
	ls -a $bayt_dir | where { |e| ($e.name | path basename) != ".env" } | each { |e| rm -rf $e.name } | ignore
}

# atomic-write writes `content` to `target` via a sibling tempfile then
# rename. mkdir-s the parent if needed. Accepts string content.
def atomic-write [target: string, content: string] {
	let parent = ($target | path dirname)
	mkdir $parent
	let tmp = $"($target).tmp"
	$content | save -f $tmp
	mv -f $tmp $target
}

# Rewrite the `bayt` build context from the published image to a
# compose-YAML-relative path when BAYT_RUNTIME_DIR is set (monorepo-dev
# mode). Unset, the image stays the default of `${BAYT_RUNTIME:-…}`: a
# rooted project's committed composes serve its own repository too, so the
# monorepo points them at its tree from the .bayt/.env its mirror leaves out.
#
# Operates on the record, not on the emitted text: the emitter folds a long
# scalar onto a `>-` continuation line, so a pattern expecting
# `bayt: docker-image://…` on one line matches nothing.
#
# Path points at `runtime/`, not the bayt project root — inner-bake
# FS only has /monorepo/plugins/bayt/runtime, so any broader context
# would hash differently outer-vs-inner and break the depot cache.
export def _inject-runtime [data: any, base: string]: nothing -> any {
	let runtime_dir = ($env.BAYT_RUNTIME_DIR? | default "")
	# base arrives with OS separators when generation runs on Windows —
	# normalize before splitting or the depth (and every ../ prefix)
	# comes out short.
	let depth = if ($base == "." or $base == "") { 0 } else { ($base | str replace --all '\' '/' | split row "/" | length) }
	let prefix = (0..$depth | each {|_| "../" } | str join "")
	let rel_path = $"($prefix)($runtime_dir)/runtime"
	if ($data | get -o services) == null { return $data }
	$data | update services {|d|
		$d.services | items {|name, svc|
			let ctx = ($svc | get -o build.additional_contexts.bayt)
			if $ctx != null and ($ctx | str starts-with "docker-image://") {
				let to = if ($runtime_dir | is-empty) { $"${BAYT_RUNTIME:-($ctx)}" } else { $rel_path }
				{$name: ($svc | update build.additional_contexts.bayt $to)}
			} else {
				{$name: $svc}
			}
		} | reduce --fold {} {|it, acc| $acc | merge $it}
	}
}

# Manifest twin of `_inject-runtime`: under --runtime the context a target
# COPYs --from is a directory in this tree, not the published image, so the
# manifest records the directory.
#
# Repo-root-relative, unlike the compose rewrite's `../`-prefixed form —
# fingerprint resolves manifest paths from the repo root.
def _inject-runtime-manifest [data: any]: nothing -> any {
	let runtime_dir = ($env.BAYT_RUNTIME_DIR? | default "")
	if ($runtime_dir | is-empty) { return $data }
	let ctxs = ($data | get -o dockerfile.preambleCopyContexts)
	if $ctxs == null { return $data }
	$data | update dockerfile.preambleCopyContexts { |it|
		$it.dockerfile.preambleCopyContexts | each { |c|
			if ($c | get -o image) != null and $c.name == "bayt" {
				$c | update image $"($runtime_dir)/runtime"
			} else { $c }
		}
	}
}


# Generated-from header, line 1 of every hash-comment file. JSON gets
# a field instead (no comment syntax).
def _hash-header       [c: string]: nothing -> string { "# @generated by bayt from bayt.cue — do not edit\n"  + $c }
def _slash-header      [c: string]: nothing -> string { "// @generated by bayt from bayt.cue — do not edit\n" + $c }
def _json-header  [d: any]: nothing -> any { {_generated_from: "@generated by bayt from bayt.cue — do not edit"} | merge $d }

# YAML 1.1 / yaml.v3 readers (go-task, compose, skaffold) decode unquoted
# booleans (`on`/`off`/`yes`/`no`/`y`/`n`), ISO dates, and sexagesimals (`12:34`)
# as non-strings unless emitted under YAML 1.1 rules.
export def _to-yaml [data: any]: nothing -> string {
	$data | to yaml --spec 1.1
}


export def custom-outputs [bundle: record]: nothing -> list<record> {
	let reserved = ["bayt.json" "Taskfile.yml" "Taskfile.bayt.yml" "compose.yaml" "compose.bayt.yaml" "compose.bayt.ports.yaml" "process-compose.yaml" "bake.hcl" "init.gradle.kts" "depot.hcl"]
	let generated = [
		...($bundle.manifest.files | columns | each { |n| $"bayt.($n).json" })
		...($bundle.taskfile.files | columns | each { |n| $"Taskfile.($n).yaml" })
		...($bundle.docker.dockerfiles | columns | each { |n| $"Dockerfile.($n)" })
		...($bundle.docker.compose.files | columns | each { |n| $"compose.($n).yaml" })
		...($bundle.skaffold.files | columns | each { |n| $"skaffold.($n).yaml" })
		...($bundle.vscode.files | columns | each { |n| $"vscode.($n).json" })
	]
	mut names = []
	mut outputs = []
	for entry in ($bundle.passthrough.files? | default []) {
		let name = $entry.name
		if not ($name =~ '^[A-Za-z0-9_-][A-Za-z0-9_.-]*\.(yaml|yml|json|toml|cue|txt)$') {
			error make {msg: $"bayt: invalid generated filename: ($name)"}
		}
		if $name in ($reserved ++ $generated ++ $names) {
			error make {msg: $"bayt: generated file collision: ($name)"}
		}
		let ext = $name | split row "." | last
		let body = match $ext {
			"yaml" | "yml" => { _hash-header (_to-yaml $entry.data) }
			"toml" => { _hash-header ($entry.data | to toml) }
			"json" => {
				let data = if ($entry.data | describe) =~ '^record' { _json-header $entry.data } else { $entry.data }
				$data | to json --indent 2
			}
			"cue" => {
				let raw = if ($entry.data | describe) == "string" { $entry.data } else { $entry.data | to json --indent 2 }
				_slash-header $raw
			}
			"txt" => {
				if ($entry.data | describe) != "string" { error make {msg: $"bayt: ($name) requires text"} }
				$entry.data
			}
		}
		$names = $names ++ [$name]
		$outputs = $outputs ++ [{name: $name, body: $body}]
	}
	$outputs
}

# write-bundle writes all output files for a pre-loaded render bundle.
# base — workspace-root-relative project dir (e.g. "path/to/project" or ".")
def write-bundle [bundle: record, base: string, --depot] {
	let ws = (pwd | str trim)
	let prefix = if $base == "." or $base == "" { "" } else { $"($base)/" }

	# Vendored-package handshake: consumers import the bayt CUE package
	# from their own repo (cue.mod), so a stale vendor evaluates old
	# templates under a new CLI and actively re-emits old shapes. The
	# launch-shim include is the marker; refuse to write stale output.
	let shim = ($bundle.taskfile | get -o root | get -o includes | get -o bayt | get -o taskfile | default "")
	if $shim != "./Taskfile.bayt.yml" {
		error make {msg: $"bayt: the imported bayt CUE package predates this CLI \(launch shim include resolves to '($shim)'\) — refresh the vendored plugins/bayt tree to match the installed bayt version"}
	}

	let custom = custom-outputs $bundle
	clear-bayt-dir $"($prefix).bayt"

	# --- canonical per-target manifests. Synthetics nest under
	# `.synthetics.{srcs,outs}`; uniq the nested srcs transitiveDeps (outs has none).
	for entry in ($bundle.manifest.files | transpose name data) {
		mut data = ($entry.data | update transitiveDeps {|it| $it.transitiveDeps | uniq})
		if (($data | get --optional synthetics | get --optional srcs) != null) {
			$data = ($data | update synthetics.srcs.transitiveDeps {|it| $it.synthetics.srcs.transitiveDeps | uniq})
		}
		atomic-write $"($prefix).bayt/bayt.($entry.name).json" (_json-header (_inject-runtime-manifest $data) | to json --indent 2)
	}

	# --- Taskfile (the project-root Taskfile.yml is user-authored)
	atomic-write $"($prefix).bayt/Taskfile.yml" (_hash-header (_to-yaml $bundle.taskfile.root))
	atomic-write $"($prefix).bayt/Taskfile.bayt.yml" (_hash-header (_to-yaml $bundle.taskfile.bayt_root))
	# Migration guard: a pre-0.28 generated project root includes the
	# aggregate at .bayt/Taskfile.yml — now the launch shim — silently
	# chaining host addresses to bayt:bayt:<n>. Warn loudly; the root is
	# user-authored, so bayt never rewrites it.
	let user_root = $"($prefix)Taskfile.yml"
	if ($user_root | path exists) and (open --raw $user_root | str contains "./.bayt/Taskfile.yml") {
		print -e $"bayt: ($user_root) includes ./.bayt/Taskfile.yml \(the launch shim, not the task aggregate) — point its bayt: include at ./.bayt/Taskfile.bayt.yml"
	}
	for entry in ($bundle.taskfile.files | transpose name data) {
		atomic-write $"($prefix).bayt/Taskfile.($entry.name).yaml" (_hash-header (_to-yaml $entry.data))
	}

	# --- Dockerfile
	for entry in ($bundle.docker.dockerfiles | transpose name body) {
		atomic-write $"($prefix).bayt/Dockerfile.($entry.name)" (_hash-header $entry.body)
	}

	# --- compose
	atomic-write $"($prefix).bayt/compose.yaml" (_hash-header (_to-yaml (_inject-runtime $bundle.docker.compose.root $base)))
	atomic-write $"($prefix).bayt/compose.bayt.yaml" (_hash-header (_to-yaml (_inject-runtime $bundle.docker.compose.bayt_root $base)))
	for entry in ($bundle.docker.compose.files | transpose name data) {
		atomic-write $"($prefix).bayt/compose.($entry.name).yaml" (_hash-header (_to-yaml (_inject-runtime $entry.data $base)))
	}
	if ($bundle.docker.compose.ports | is-not-empty) {
		atomic-write $"($prefix).bayt/compose.bayt.ports.yaml" (_hash-header (_to-yaml $bundle.docker.compose.ports))
	}

	# --- process-compose: one file per project, one process per host process.
	if ($bundle.processCompose.file.processes | is-not-empty) {
		atomic-write $"($prefix).bayt/process-compose.yaml" (_hash-header (_to-yaml $bundle.processCompose.file))
	}

	# --- skaffold
	# No project-root .bayt/skaffold.yaml is emitted. Cross-project graph
	# composition is user-owned: hand-write <project>/skaffold.yaml and
	# `requires:` whichever .bayt/skaffold.<n>.yaml fragments matter.
	for entry in ($bundle.skaffold.files | transpose name data) {
		atomic-write $"($prefix).bayt/skaffold.($entry.name).yaml" (_hash-header (_to-yaml $entry.data))
	}

	# --- vscode tasks (per-target, build/test only)
	# vscode's tasks.json has no native include mechanism; rather than
	# overwriting the user's hand-maintained .vscode/tasks.json, we
	# emit each task entry as its own .bayt/vscode.<target>.json. The
	# user merges them into .vscode/tasks.json (sayt lint warns on
	# drift). Only build and test are emitted — other targets (setup,
	# integrate, release, ...) don't fit vscode's build/test workflow.
	for entry in ($bundle.vscode.files | transpose name data) {
		atomic-write $"($prefix).bayt/vscode.($entry.name).json" (_json-header $entry.data | to json --indent 2)
	}

	# --- bake HCL
	# One bake HCL per project; its matrix names every federated target so
	# a bake positional selects which one builds. Emitted only when a
	# release target wants it.
	if ($bundle.bake.hcl? | is-not-empty) {
		atomic-write $"($prefix).bayt/bake.hcl" (_hash-header $bundle.bake.hcl)
	}

	# --- gradle init script (gradle-stack projects only)
	# Points gradle's local build cache at $BAYT_CACHE_DIR/gradle so
	# cache.nu's mount and gradle's cache share the same on-disk
	# store. Requires `org.gradle.caching=true` in the project's
	# gradle.properties for gradle to consult the cache.
	if ($bundle.manifest.projectManifest.gradleInit? | default false) {
	atomic-write $"($prefix).bayt/init.gradle.kts" (_slash-header 'settingsEvaluated {
    // Resolution mirrors cache.nu local-root:
    //   1. $BAYT_CACHE_DIR (explicit override)
    //   2. $XDG_CACHE_HOME/bayt (XDG Base Directory spec, *nix idiomatic)
    //   3. $LOCALAPPDATA/bayt (Windows-idiomatic, undefined on *nix)
    //   4. ~/.cache/bayt (XDG fallback — also lands at /root/.cache/bayt
    //      inside the BuildKit cache mount because user.home is /root)
    val cacheDir = System.getenv("BAYT_CACHE_DIR")
        ?: System.getenv("XDG_CACHE_HOME")?.let { "$it/bayt" }
        ?: System.getenv("LOCALAPPDATA")?.let { "$it/bayt" }
        ?: "${System.getProperty("user.home")}/.cache/bayt"
    buildCache {
        local {
            directory = file("$cacheDir/gradle")
        }
    }
}
')
	}

	# --- depot build selection
	let depot_opted = ($bundle.manifest.projectManifest.depot? | default false)
	if $depot or $depot_opted {
		if ($bundle.bake.depotHcl? | is-not-empty) {
			atomic-write $"($prefix).bayt/depot.hcl" (_hash-header $bundle.bake.depotHcl)
		}
	}

	for entry in $custom {
		atomic-write $"($prefix).bayt/($entry.name)" $entry.body
	}

	print $"bayt: wrote files for project ($bundle.manifest.projectManifest.name)"
}

# pass1 extracts the project.targets map from a bayt.cue.
# bayt_cue — path to bayt.cue (relative or absolute).
export def pass1 [bayt_cue: string] {
	let pre = (read-split-project $bayt_cue)
	if $pre != null { return ($pre | get targets) }
	let r = (do { cue-beside $bayt_cue export bayt.cue -e project.targets --out json } | complete)
	if $r.exit_code != 0 {
		print -e $"bayt: pass-1 failed for ($bayt_cue)"
		print -e $r.stderr
		exit 1
	}
	$r.stdout | from json
}

# pass2 runs the full render with depManifests injected via stdin.
# bayt_cue      — path to bayt.cue.
# dep_manifests — record keyed by dep string, value = target manifest JSON.
#
# The render entry lives in a generated driver (.bayt/render.cue), not
# in the user's bayt.cue: `-e` expressions can't reach import aliases,
# cue tags don't propagate into imported packages (cue-lang/cue#1530),
# and injected params must be declared SOMEWHERE — the driver is that
# somewhere, keeping user files free of render plumbing.
def write-render-driver [bayt_cue: string] {
	let pkg = (open --raw $bayt_cue | lines | where ($it | str starts-with "package ") | first | str replace "package " "")
	let driver = ($bayt_cue | path dirname | path join ".bayt" "render.cue")
	atomic-write $driver $"// @generated by bayt from bayt.cue — do not edit\npackage ($pkg)\n\nimport bayt_ \"($core_import)\"\n\n// Declared so a bayt.json project can inject the value via stdin —\n// file-mode identifier references only resolve against declarations.\nproject: _\ndepManifestsIn: {[string]: _}\nruntimeIn: *\"\" | string\nmoduleIn: *\"\" | string\n_render: \(bayt_.#render & {\"project\": project, depManifests: depManifestsIn, runtime: runtimeIn, module: moduleIn}\)\n"
}

def pass2 [bayt_cue: string, dep_manifests: record] {
	write-render-driver $bayt_cue
	let driver = ($bayt_cue | path dirname | path join ".bayt" "render.cue")
	# As in scan-projects: a sibling bayt.json or _baytProject dir is the project value — inject it
	# as `project` and render from the driver alone.
	let pre = (read-split-project $bayt_cue)
	let base = {depManifestsIn: $dep_manifests, runtimeIn: ($env.BAYT_RUNTIME_DIR? | default ""), moduleIn: (workspace-module ($bayt_cue | path dirname))}
	let r = if $pre != null {
		let inject = ($base | insert project $pre | to json --raw)
		(do { $inject | cue-beside $bayt_cue export - .bayt/render.cue -e _render --out json } | complete)
	} else {
		let inject = ($base | to json --raw)
		(do { $inject | cue-beside $bayt_cue export - bayt.cue .bayt/render.cue -e _render --out json } | complete)
	}
	rm -f $driver
	if $r.exit_code != 0 {
		print -e $"bayt: pass-2 failed for ($bayt_cue)"
		print -e $r.stderr
		exit 1
	}
	$r.stdout | from json
}

# cross-runtime-dep-strings — cross-project service refs in `compose.depends_on`
# resolved via the project index (`<proj>-<target>` -> `<proj>:<target>`,
# longest matching project prefix wins). Self-project and unknown overlay
# service names are excluded.
export def cross-runtime-dep-strings [targets: record, index: record, self_dir: string = ""]: nothing -> list<string> {
	let projects = ($index | columns | where { |p|
		let v = ($index | get $p)
		(($v | describe) == "string") and ($v != $self_dir)
	} | sort-by --reverse { |p| $p | str length })
	let dep_keys = ($targets | values | where { |t| $t != null } | each { |t|
		$t.compose?.depends_on? | default {} | columns
	} | flatten | uniq)
	$dep_keys | each { |k|
		let owner = ($projects | where { |p| $k | str starts-with $"($p)-" } | get -o 0)
		if $owner == null { null } else {
			let target = ($k | str substring (($owner | str length) + 1)..)
			if ($target | is-empty) { null } else { $"($owner):($target)" }
		}
	} | compact | uniq
}

# cross-dep-strings — unique cross-project refs from a targets record: deps,
# dockerfile.from.ref, and dockerfile.copy[].from.ref (+ defaultCopy). Feeds
# manifest loading and cycle detection; same-project (":"-prefixed) refs drop.
def cross-dep-strings [targets: record] {
	$targets | values | each {|t|
		let copies = (($t.dockerfile?.copy? | default [])
			| append ($t.dockerfile?.defaultCopy? | default {} | values | where {|c| $c != null}))
		[
			...($t.deps? | default [])
			($t.dockerfile?.from?.ref? | default "")
			...($copies | each {|c| $c.from?.ref? | default "" })
		]
	} | flatten | where {|r| ($r | is-not-empty) and not ($r | str starts-with ":")} | uniq
}

# load-dep-manifests loads .bayt/bayt.<target>.json for each cross-project
# dep. deps  — list of refs like ["libraries_logs:build"]
#       index — project-name → workspace-root-relative-dir map
#       workspace_root — absolute workspace root path
#       optional — list of refs that silently skip when their manifest
#                  file is absent (used for auto-derived `:srcs` variants
#                  that may not exist if the upstream target has no srcs)
#
# Resolve a dep ref to its manifest. The file is the SECOND ref segment; a
# third segment (srcs/outs) indexes into `.synthetics.<view>`:
#   "proj:foo"        → bayt.foo.json                (whole entry)
#   "proj:foo:srcs"   → bayt.foo.json .synthetics.srcs
#   "proj:foo:outs"   → bayt.foo.json .synthetics.outs
#   "proj:bayt"       → bayt.bayt.json
#
# Result is keyed by the ref string. A missing synthetic view (target has no
# srcs) is treated like a missing file: skipped if `optional`, else a hard error.
def load-dep-manifests [deps: list<string>, index: record, workspace_root: string, optional: list<string> = []] {
	mut result = {}
	for dep in $deps {
		let parts = ($dep | split row ":")
		let file_target = ($parts | get 1)
		let view = if ($parts | length) >= 3 { ($parts | get 2) } else { null }
		let dep_dir_rel = (dep-to-dir $dep $index)
		let manifest_path = if $dep_dir_rel == "." {
			$workspace_root | path join ".bayt" $"bayt.($file_target).json"
		} else {
			$workspace_root | path join $dep_dir_rel ".bayt" $"bayt.($file_target).json"
		}
		if not ($manifest_path | path exists) {
			if ($dep in $optional) { continue }
			error make {msg: $"bayt: dep manifest not found: ($manifest_path)\n  run `bayt generate` for ($dep_dir_rel) first, or use --recursive"}
		}
		let full = (open --raw $manifest_path | from json)
		let value = if $view == null {
			$full
		} else {
			let synth = ($full | get --optional synthetics)
			if $synth == null { null } else { $synth | get --optional $view }
		}
		if $value == null {
			if ($dep in $optional) { continue }
			error make {msg: $"bayt: synthetic view '($view)' not found in ($manifest_path) for ref ($dep)\n  the upstream target may not emit a '($view)' synthetic"}
		}
		$result = ($result | insert $dep $value)
	}
	$result
}

# srcs-variants takes a list of two-segment cross-project refs
# ("proj:target") and returns their `:srcs` synthetic variants
# ("proj:target:srcs"). Used by regen-project to auto-load synthetic
# manifests for every cross-project dep, so consumers can transitively
# walk `:srcs` closures without enumerating each one explicitly.
def srcs-variants [deps: list<string>] {
	$deps | where {|r| ($r | split row ":" | length) == 2 } | each {|r| $"($r):srcs" }
}

def resolve-workspace-and-here [from: string]: nothing -> record {
	let raw_root = (find-workspace-root $from)
	let root_exp = ($raw_root | path expand)
	let rel = (_rel-under-ws $from $raw_root)
	let here = if $rel == "." { $root_exp } else { $root_exp | path join $rel }
	{workspace_root: $root_exp, here: $here}
}

# workspace-module is the CUE module path a project is published under, which
# salts its default host ports (#project._portIdentity): the nearest
# `cue.mod/module.cue` at or above it, a published tree's own inside the
# monorepo as in its mirror, so a project generates the same ports in both.
# The `@vN` suffix is dropped: a major bump is no new project.
export def workspace-module [from: string] {
	# Resolve workspace from the caller's path before expanding symlinks so a
	# lexical link inside workspace A is not redirected into workspace B, while
	# keeping `dir` and `root` in the same expanded coordinate system.
	let ctx = (resolve-workspace-and-here $from)
	let root = $ctx.workspace_root
	mut dir = $ctx.here
	mut file = ($root | path join "cue.mod" "module.cue")
	loop {
		let own = ($dir | path join "cue.mod" "module.cue")
		if ($own | path exists) { $file = $own; break }
		if $dir == $root { break }
		let parent = ($dir | path dirname)
		if $parent == $dir { break }
		$dir = $parent
	}
	let found = (open --raw $file | parse --regex '(?m)^module:\s*"(?P<path>[^"]+)"')
	if ($found | is-empty) {
		error make {msg: $"bayt: no module path in ($file)"}
	}
	$found.0.path | str replace --regex '@v[0-9]+$' ''
}

# local-replaces lists the directories a module's `cue.mod/local-module.cue`
# replaces a dependency with, as written there.
def local-replaces [module: string]: nothing -> list<string> {
	let file = ($module | path join "cue.mod" "local-module.cue")
	if not ($file | path exists) { return [] }
	open --raw $file | parse --regex 'replaceWith:\s*"(?P<dir>\.\.?/[^"]*)"' | get dir
}

# is-member says whether the module nested at `inner`, relative to the module
# at `root`, belongs to its workspace: a local replace links the two, the root
# naming it or it naming a directory of the root's. Any other nested module is
# a workspace of its own.
export def is-member [root: string, inner: string]: nothing -> bool {
	let named = (local-replaces $root | each { |d| $d | str replace --regex '^\./' '' | str trim --right --char '/' })
	if $inner in $named { return true }
	let depth = ($inner | split row '/' | length)
	local-replaces ($root | path join $inner) | any { |d|
		let ups = ($d | split row '/' | take while { |s| $s == ".." } | length)
		$ups > 0 and $ups <= $depth
	}
}

# find-workspace-root walks up from `from` to the nearest directory containing
# cue.mod/, then on to each outer module that holds it as a member.
export def find-workspace-root [from: string] {
	for start in [($from | path expand --no-symlink) ($from | path expand)] {
		mut dir = $start
		mut root = ""
		loop {
			if ($dir | path join "cue.mod" | path exists) {
				if $root == "" {
					$root = $dir
				} else {
					let inner = ($root | path relative-to $dir | str replace --all '\' '/')
					if (is-member $dir $inner) { $root = $dir }
				}
			}
			let parent = ($dir | path dirname)
			if $parent == $dir { break }
			$dir = $parent
		}
		if $root != "" { return $root }
	}
	error make {msg: "bayt: could not find workspace root (no cue.mod/ found)"}
}

def _norm-real [p: string]: nothing -> string {
	if ($p | path exists) { scan-dir ($p | path expand) } else { scan-dir $p }
}

def _norm-in-ws [p: string, workspace_root: string]: nothing -> string {
	if ($p | path exists) and ($workspace_root | path exists) {
		let rel = (try { _rel-under-ws $p $workspace_root } catch { null })
		if $rel != null {
			return (if $rel == "." { "__ws__" } else { $"__ws__/($rel)" })
		}
	}
	_norm-real $p
}

# root-for picks the root a run from `here` belongs to: the innermost project
# rooted at itself (dir ".") that contains it, or else the cue.mod root, which
# is itself rooted when a project at it declares dir ".", as a mirror's root.
export def root-for [scanned: table, workspace_root: string, here: string]: nothing -> record {
	let here_norm = (_norm-in-ws $here $workspace_root)
	let containing = ($scanned
		| where {|r| $r.rooted }
		| each {|r| if ($nu.os-info.name == "windows") or not ($r.path | path exists) { $r.path | str replace --all '\' '/' | path dirname } else { $r.path | path dirname } }
		| where {|at|
			let at_norm = (_norm-in-ws $at $workspace_root)
			$here_norm == $at_norm or ($here_norm | str starts-with $"($at_norm)/")
		}
		| sort-by {|at| (_norm-in-ws $at $workspace_root) | str length })
	if ($containing | is-empty) {
		{root: $workspace_root, rooted: false}
	} else {
		{root: ($containing | last), rooted: true}
	}
}

# topo-schedule returns {order, edges}: workspace-root-relative project
# dirs in leaf-first (topological) order via post-order DFS, plus each
# dir's direct cross-project dep dirs (`edges: [{dir, deps}]` — a table,
# not a record, because dirs like "." are not safe record keys).
# Post-order puts every dep before its consumers in `order`;
# run-schedule derives its parallel levels from `edges`.
# roots — workspace-root-relative starting dirs ("." for root)
# scan  — scan-projects rows (targets feed the dep walk)
# index — project_name → dir map (resolves "project:target" refs)
export def topo-schedule [roots: list<string>, scan: table, index: record] {
	mut visiting: list<string> = []  # nodes on current DFS stack (cycle detection)
	mut done: list<string> = []      # post-order output (leaf-first)
	mut edges: list = []             # [{dir, deps}] — one row per visited node

	# dfs-visit is implemented via explicit stack to avoid Nushell recursion limits.
	# Each entry on the stack is either {dir: string, phase: "enter"} or
	# {dir: string, phase: "exit"}. Multiple roots share one `done` list,
	# so a project reached from several roots is scheduled exactly once.
	mut stack = ($roots | reverse | each { |r| {dir: $r, phase: "enter"} })

	while ($stack | length) > 0 {
		let top = ($stack | last)
		$stack = ($stack | take (($stack | length) - 1))

		if $top.phase == "exit" {
			# Post-order: add to done list when leaving a node.
			if not ($top.dir in $done) {
				$done = ($done | append $top.dir)
			}
			# Pop from visiting on exit.
			$visiting = ($visiting | where $it != $top.dir)
			continue
		}

		# phase == "enter"
		let current = $top.dir
		if $current in $done {
			continue
		}
		# Cycle: this node is already on the DFS stack — depending on it
		# again would close a loop. Surface a clear error pointing at the
		# offending dep chain.
		if $current in $visiting {
			let chain = (($visiting | str join " → ") + $" → ($current)")
			error make {msg: $"bayt: cross-project cycle detected: ($chain)"}
		}

		$visiting = ($visiting | append $current)
		# Push exit marker so we add this node to done after all deps.
		$stack = ($stack | append {dir: $current, phase: "exit"})

		# `first` errors on a dir absent from the scan — impossible via
		# index/dep resolution (both scan-derived); fail loud, not late.
		let row = ($scan | where dir_rel == $current | first)
		# Cross-project deps and cross-project `from` refs share one
		# vocabulary ("<project>:<target>") and one resolution path
		# (project_index → dir), so the cycle detector covers both.
		# Cross-project runtime `compose.depends_on` edges targeting known
		# bayt targets also order generation so buildless manifests exist first.
		let cdeps = (cross-dep-strings $row.targets)
		let rdeps = (cross-runtime-dep-strings $row.targets $index $current | where { |ref|
			let parts = ($ref | split row ":")
			let dep_dir = (dep-to-dir $ref $index)
			let target_name = ($parts | get 1)
			let dep_row = ($scan | where dir_rel == $dep_dir | get -o 0)
			($dep_row != null) and (($dep_row.targets | get -o $target_name) != null)
		})
		let dep_dirs = ($cdeps | append $rdeps | each { |dep| dep-to-dir $dep $index } | uniq)
		$edges = ($edges | append {dir: $current, deps: $dep_dirs})
		# Push deps in reverse order so the first dep is processed first.
		for d in ($dep_dirs | reverse) {
			if not ($d in $done) {
				$stack = ($stack | append {dir: $d, phase: "enter"})
			}
		}
	}

	{order: $done, edges: $edges}
}

# regen-project renders one project (pass 2, plus pass 1 when no
# pre-parsed targets came from the scan) and writes the bundle.
#
# Auto-loads `<proj>:<target>:srcs` synthetic manifests for every
# two-segment cross-project dep so transitive `:srcs` walking lands the
# upstream source closures without consumers enumerating them. Missing
# `:srcs` manifests (upstream target had no srcs) silently skip.
export def regen-project [bayt_cue: string, dir_rel: string, index: record, workspace_root: string, targets?: any, --depot] {
	let targets = if $targets == null { pass1 $bayt_cue } else { $targets }
	let cdeps = (cross-dep-strings $targets)
	let rdeps = (cross-runtime-dep-strings $targets $index $dir_rel)
	let auto_srcs = (srcs-variants $cdeps)
	let optional_deps = ($auto_srcs | append $rdeps | uniq)
	let all_deps = ($cdeps | append $optional_deps | uniq)
	mut dep_manifests = (load-dep-manifests $all_deps $index $workspace_root $optional_deps)
	mut attempted = $all_deps
	loop {
		let cur_attempted = $attempted
		let hop_refs = ($dep_manifests | values | where { |m| ($m.buildless? | default false) } | each { |m|
			let deps_map = ($m.compose?.depends_on? | default {})
			cross-runtime-dep-strings {_h: {compose: {depends_on: $deps_map}}} $index $dir_rel
		} | flatten | uniq | where { |r| not ($r in $cur_attempted) })
		if ($hop_refs | is-empty) { break }
		$attempted = ($attempted | append $hop_refs | uniq)
		let extra = (load-dep-manifests $hop_refs $index $workspace_root $hop_refs)
		$dep_manifests = ($dep_manifests | merge $extra)
	}
	let bundle = (pass2 $bayt_cue $dep_manifests)
	write-bundle $bundle $dir_rel --depot=$depot
}

# run-schedule regenerates every project in a topo-schedule, parallel
# WITHIN dependency levels (level = longest dep chain to a leaf, barrier
# between levels). Writes are per-project-dir and disjoint, but a
# consumer reads its deps' .bayt manifests — which write-bundle rm -rfs
# transiently — so only projects with no dep path between them may run
# concurrently.
export def run-schedule [schedule: record, scan: table, index: record, workspace_root: string, --depot] {
	# [{dir, lvl}] — a table, not a record ("." is not a safe record key).
	mut lvl_by_dir = []
	for d in $schedule.order {
		let deps = ($schedule.edges | where dir == $d | first | get deps)
		let seen = $lvl_by_dir # closures can't capture mut vars
		let lvl = ($deps | each { |x| ($seen | where dir == $x | first | get lvl) + 1 } | append 0 | math max)
		$lvl_by_dir = ($lvl_by_dir | append {dir: $d, lvl: $lvl})
	}
	if ($lvl_by_dir | is-empty) { return }
	for l in 0..($lvl_by_dir | get lvl | math max) {
		let batch = ($lvl_by_dir | where lvl == $l | get dir)
		let t = (date now)
		$batch | par-each { |dir_rel|
			let row = ($scan | where dir_rel == $dir_rel | first)
			regen-project $row.path $dir_rel $index $workspace_root $row.targets --depot=$depot
		} | ignore
		print-timing $"level ($l) [($batch | str join ' ')]" $t
	}
}

# Entry point.
const cache_nu = (path self | path dirname | path dirname | path join "runtime" "cache.nu")

export def main [--recursive (-r), --all, --runtime: string = "", --depot] {
	let effective = if ($runtime | is-empty) { ($env.BAYT_RUNTIME_DIR? | default "") } else { $runtime }
	with-env { BAYT_RUNTIME_DIR: $effective } { _main --recursive=$recursive --all=$all --depot=$depot }
}

# A workspace-relative dir spelled the way the scan spells it: its listing
# and a bayt.json's `dir` both answer in forward slashes, where the `path
# relative-to` this is given answers in the platform's own. Without it a
# project on Windows never matches its own scanned row, and the pass-1
# fallback below cannot read a bayt.json-backed stub.
export def scan-dir [rel: string]: nothing -> string {
	let slashed = ($rel | str replace --all '\' '/')
	if ($slashed | str trim) == "" { "." } else { $slashed }
}

def _main [--recursive (-r), --all, --depot] {
	if not $all and not ("bayt.cue" | path exists) {
		return
	}
	let ctx = (resolve-workspace-and-here (pwd))
	let workspace_root = $ctx.workspace_root
	let here = $ctx.here
	if not $all and not $recursive {
		let t0 = (date now)
		let anc = (scan-ancestors $workspace_root $here)
		let found = (root-for $anc $workspace_root $here)
		let project_rel = (_rel-under-ws $here $found.root)
		let bayt_cue = if $project_rel == "." { $found.root | path join "bayt.cue" } else { $found.root | path join $project_rel "bayt.cue" }
		let raw_self = ($anc | where {|r| ($r.path | path expand) == ($bayt_cue | path expand) } | get --optional 0)
		let self_row = if $raw_self == null { null } else if $raw_self.rooted {
			$raw_self | update dir_rel $project_rel
		} else { $raw_self }
		if $self_row != null and ((cross-dep-strings $self_row.targets) | is-empty) {
			check-dirs [($self_row | update path $bayt_cue)] $found.root
			print-timing scan $t0
			with-env {BAYT_RUNTIME_DIR: (if $found.rooted { "" } else { $env.BAYT_RUNTIME_DIR? | default "" })} {
				do {
					cd $found.root
					regen-project $bayt_cue $project_rel {} $found.root $self_row.targets --depot=$depot
				}
			}
			run-nu $cache_nu gc
			return
		}
		generate-root $found.root null --here=$here --rooted=$found.rooted --recursive=false --all=false --depot=$depot
		run-nu $cache_nu gc
		return
	}
	let scanned = (scan-projects $workspace_root)
	let found = (root-for $scanned $workspace_root $here)
	# The scan already covers the cue.mod root; a nested root scans its own.
	let given = if ($found.root | path expand) == ($workspace_root | path expand) { $scanned } else { null }
	generate-root $found.root $given --here=$here --rooted=$found.rooted --recursive=$recursive --all=$all --depot=$depot

	# Run cache GC at end of generation: regen happens after bayt.cue
	# edits, exactly when projects most likely have accumulated cache
	# cruft from the prior shape. NOT cheap — it `du`s every cache entry
	# to decide, seconds on a full cache, even when under budget. Opt-out
	# via BAYT_CACHE_NO_GC=true for CI / disk-pressured envs. Errors
	# propagate — silently swallowed GC means the cache fills until it
	# eats the disk.
	run-nu $cache_nu gc
}

# generate-root generates within one workspace root. A rooted project nested
# in it is its own root: kept out of this one's index and schedule, and under
# --all regenerated in place.
# A rooted root generates with no --runtime: its other checkouts have no
# monorepo bayt tree to point at.
def generate-root [workspace_root: string, scanned?: any, --here: string = "", --rooted, --recursive (-r), --all, --depot] {
	let eff_here = if ($here | is-empty) { pwd } else { $here }
	with-env {BAYT_RUNTIME_DIR: (if $rooted { "" } else { $env.BAYT_RUNTIME_DIR? | default "" })} {
		let t0 = (date now)
		let parts = (partition-scan (if $scanned == null { scan-projects $workspace_root } else { $scanned }))
		let scan = $parts.local
		check-dirs $scan $workspace_root
		let index = $parts.index
		print-timing scan $t0

		if $all {
			# A nested root is generated in its own pass, with its subtree; the
			# passes are independent roots.
			$parts.nested | par-each {|w|
				let root = ($workspace_root | path join $w.dir_rel)
				do { cd $root; generate-root $root --here=$root --rooted --all --depot=$depot }
			} | ignore
			# Every project in the workspace; works from any cwd inside it.
			cd $workspace_root
			let schedule = (topo-schedule ($scan | get dir_rel | uniq) $scan $index)
			run-schedule $schedule $scan $index $workspace_root --depot=$depot
		} else if $recursive {
			let project_rel = (_rel-under-ws $eff_here $workspace_root)

			# Work from workspace root so write-bundle's relative paths are correct.
			cd $workspace_root

			let schedule = (topo-schedule [$project_rel] $scan $index)
			run-schedule $schedule $scan $index $workspace_root --depot=$depot
		} else {
			# Single-project mode: cd to workspace_root so write-bundle's
			# relative paths (used by --runtime injection) are computed
			# against the right depth — same convention --recursive uses.
			let project_rel = (_rel-under-ws $eff_here $workspace_root)
			let bayt_cue = if $project_rel == "." { $workspace_root | path join "bayt.cue" } else { $workspace_root | path join $project_rel "bayt.cue" }
			cd $workspace_root
			# The row can be missing here (e.g. a gitignored dir escapes the
			# scan's listing); regen-project's pass 1 covers it.
			let row = ($scan | where dir_rel == $project_rel | get --optional 0)
			let tgts = if $row == null { null } else { $row.targets }
			regen-project $bayt_cue $project_rel $index $workspace_root $tgts --depot=$depot
		}

	}
}
