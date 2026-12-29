#!/usr/bin/env nu
# fingerprint_observes_test.nu — a target's fingerprint must move when the
# sources that go into its image change.
#
# Runs against the repo's own generated manifests, not a fixture. A fixture
# written from an assumption about manifest shape asserts the assumption: the
# file set of a synthetic view lives in `outs.globs` while `srcs.globs` is
# empty, and a target's real inputs can live entirely in `cmds[*].srcs` — so a
# hand-built manifest is exactly the wrong oracle here.
#
# Stability is not the property under test: a fingerprint that observes nothing
# is perfectly stable.
#
# A probe is a new untracked file where one can be placed — enumeration is
# `git ls-files -co`, so an untracked file counts. Where the input under test
# IS a tracked file, the probe appends and restores the saved bytes.
#
# The probes go into a private copy of the tree, never the shared one: another
# test fingerprinting the repository beside this one would list a probe and
# find it gone, or hash it between two of its own reads.

use std/assert

def repo-root []: nothing -> string {
  (^git rev-parse --show-toplevel | str trim)
}

# Copy working-tree bytes for tracked paths. Parallel suites create and remove
# untracked fixtures while this snapshot is being read.
def private-copy [root: string]: nothing -> string {
  let dir = (mktemp -d)
  # -C before -T: GNU tar applies a directory only to the names after it.
  # Windows can create no symlink the tree keeps, so there alone -h copies what
  # a link names; elsewhere the link stays one, as git enumerates it.
  let follow = if $nu.os-info.name == "windows" { ["-h"] } else { [] }
  do { cd $root; ^git ls-files --cached -z } | ^tar -C $root ...$follow --null -T - -cf - | ^tar -xf - -C $dir
  do { cd $dir; ^git init -q }
  $dir
}

def main [] {
  print "Running bayt/fingerprint observation tests...\n"

  # manifest, the file a change lands in, and what reaches it.
  let cases = [
    {
      manifest: "apps/truco/.bayt/bayt.integrate.json"
      probe:    "apps/truco/tests/__bayt_fp_probe__.ts"
      via:      "its own cmds[*].srcs"
    }
    {
      manifest: "plugins/omnishell/.bayt/bayt.bundle.json"
      probe:    "libraries/mecha/packages/client/__bayt_fp_probe__.ts"
      via:      "a cross-project :srcs view"
    }
    {
      manifest: "services/tracker/.bayt/bayt.ci.json"
      probe:    "services/tracker/src/main/kotlin/__bayt_fp_probe__.kt"
      via:      "a same-project :srcs view"
    }
    {
      manifest: "apps/truco/.bayt/bayt.database.json"
      probe:    "apps/truco/.bayt/Dockerfile.database"
      via:      "its own bayt view (the rendered recipe)"
    }
    {
      manifest: "apps/truco/.bayt/bayt.database.json"
      probe:    "apps/truco/.bayt/Taskfile.bayt.yml"
      via:      "its own bayt view (project-wide scaffolding)"
    }
    {
      manifest: "services/tracker/.bayt/bayt.ci.json"
      probe:    "libraries/pbtables/src/main/kotlin/__bayt_fp_probe__.kt"
      via:      "transitiveCrossDeps"
    }
    {
      manifest: "services/tracker/.bayt/bayt.ci.json"
      probe:    "plugins/bayt/runtime/__bayt_fp_probe__.nu"
      via:      "an additional_context directory"
    }
  ]

  let source = (repo-root)
  # No skip arm: the image scope and the context walk have no other coverage,
  # so a missing subject must fail rather than silently disarm the only guard.
  for m in ($cases | get manifest | uniq) {
    assert ($source | path join $m | path exists) $"($m) is missing - this suite is the only coverage for the image scope"
  }
  let root = (private-copy $source)

  try { for c in $cases { test_probe_moves_the_hash $root $c } } catch { |e| rm -rf $root; error make $e.rawvalue }
  rm -rf $root

  print "\nAll bayt/fingerprint observation tests passed!"
}

def fp [root: string, manifest: string]: nothing -> string {
  let fp_nu = ($root | path join "plugins/bayt/runtime/fingerprint.nu")
  let r = (do { cd $root; ^nu $fp_nu --manifest $manifest --all-cmds --quiet } | complete)
  if $r.exit_code != 0 {
    error make { msg: $"fingerprint failed for ($manifest): ($r.stderr)" }
  }
  $r.stdout | str trim
}

def test_probe_moves_the_hash [root: string, c: record] {
  let target = ($c.manifest | path basename)
  let probe = ($root | path join $c.probe)
  # An existing probe is a tracked file: append and put its bytes back. Only a
  # path that does not exist may be created and removed, or the restore would
  # delete a real file.
  let existing = ($probe | path exists)
  let saved = (if $existing { open --raw $probe } else { "" })
  let restore = { || if $existing { $saved | save -f $probe } else { rm -f $probe } }

  let before = (fp $root $c.manifest)
  $"($saved)# bayt fingerprint probe\n" | save -f $probe
  let after = (try { fp $root $c.manifest } catch { |e| do $restore; error make $e.rawvalue })
  do $restore

  assert ($before != $after) $"($target) did not observe ($c.probe) via ($c.via) — the hash licenses a skip it has not earned"
  print $"  PASS  ($target) observes ($c.probe) via ($c.via)"
}
