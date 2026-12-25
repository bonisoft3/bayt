# auto-bayt.nu — the auto-bayt generate rule: run bayt's generator for
# the current project. Nop when the project has no bayt.cue.
use tools.nu [run-nu, run-mise, compose-stub, mise-bin]

const _self_dir = (path self | path dirname)

# Older project-pinned Bayt releases flatten during generation.
# The docker CLI resolves `docker compose` from $DOCKER_CONFIG/cli-plugins
# ahead of the host dirs, so the shim pins the plugin without touching the
# real config. It lives under sayt's cache dir, keyed by the shim text itself
# (which embeds the resolved mise and compose-stub paths) so concurrent
# checkouts never share or overwrite each other's plugin: tmp dirs leak one
# copy per run and CI often mounts them noexec. docker execs the shim from
# whatever project dir the flatten cds into, so the shim must trust that cwd's
# mise config itself (see mise-trust in tools.nu). bayt's only docker use
# during generate is the daemon-less depot flatten (`compose config`), so auth
# and contexts aren't needed.
def pinned-compose-docker-config []: nothing -> string {
	let cache = if ((uname | get kernel-name) == "Darwin") {
		$env.HOME | path join "Library" "Caches" "sayt"
	} else {
		$env.XDG_CACHE_HOME? | default ($env.HOME | path join ".cache") | path join "sayt"
	}
	let mise = (mise-bin)
	let stub = (compose-stub)
	let body = $"#!/bin/sh\n'($mise)' trust -y -a -q\nexec '($mise)' tool-stub '($stub)' \"$@\"\n"
	let key = ($body | hash sha256 | str substring 0..<12)
	let cfg = ($cache | path join "docker-config" $key)
	let plugins = ($cfg | path join "cli-plugins")
	mkdir $plugins
	let shim = ($plugins | path join "docker-compose")
	if not (($shim | path exists) and ((open --raw $shim) == $body)) {
		let tmp = $"($shim).tmp-($nu.pid)-(random int 1000..9999)"
		$body | save -f $tmp
		^chmod +x $tmp
		mv -f $tmp $shim
	}
	$cfg
}

# Windows cli-plugins must be .exe — a shell shim cannot be loaded, so
# resolution stays host-side there. compose.toml does pin a windows binary;
# using it would mean placing the resolved .exe here, not a shim.
# Plain export, not a `main` subcommand — `--wrapped main` swallows every
# arg, so a subcommand spelling would never dispatch.
export def docker-env []: nothing -> record {
	if $nu.os-info.name == "windows" { return {} }
	{ DOCKER_CONFIG: (pinned-compose-docker-config) }
}

# A sibling checkout emits local runtime references; installed tools use the project's pins.
export def --wrapped main [...files] {
	if not ("bayt.cue" | path exists) { return }
	let sibling = ($_self_dir | path join ../../core/generate.nu | path expand)
	if ($sibling | path exists) and ($_self_dir | path join ../../../sayt/sayt.sh | path exists) {
		run-nu -I $_self_dir -c $"use ($sibling); generate --runtime plugins/bayt"
	} else {
		with-env (docker-env) { run-mise exec -- bayt generate }
	}
}
