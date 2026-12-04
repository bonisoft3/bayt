# scoped_clamp_it.nu — guards the scoped mtime clamp in
# gen_compose.cue `_clampFlatten`: a nested-dir synthetic's flattened
# `FROM scratch` stage must have a REPRODUCIBLE digest (the identity that
# service-graph dedup and the registry cache key rely on).
#
# The deps are COPY'd into the flattened stage, after the consumer's clamp, so a
# change to a dep re-runs the consumer's COPYs but not its clamp: (4) asserts it.
#
# Only nested-dir projects exercise the scoping — the other integration tests
# build root projects (workdir == /monorepo), where `find /monorepo/<dir>`
# degenerates to the whole tree. Here a consumer at /monorepo/a/b pulls two deps
# under a shared parent /monorepo/x. Neither dep subtree nor /monorepo/x is in
# the consumer's clamp scope ({/monorepo, /monorepo/a} + the a/b walk); they must
# stay at EPOCH on their own via `COPY --from`, which preserves the dep stages'
# already-clamped mtimes even when the second copy merges into /monorepo/x.
# Asserts: (1) clamp on → digest identical across two builds with floated host
# mtimes; (2) clamp off (BAYT_CLAMP=0) → digests differ, proving the clamp (not
# SOURCE_DATE_EPOCH alone, set in both runs) is what makes it reproducible —
# i.e. the test isn't vacuous, and the toggle actually disables the clamp.
#
# Randomised names, so concurrent runs don't collide.

use mirror.nu [buildkitd-config]

const FE = "docker/dockerfile:1.27@sha256:4edf897a3ffa55b89f906fc8cc78afdb3f1834cc9c7083565e611a8a7d5fe99e"
const BB = "busybox:musl@sha256:03db190ed4c1ceb1c55d179a0940e2d71d42130636a780272629735893292223"

# One clamp RUN, mirroring _clampFlatten's emission (kept in sync by hand — the
# shape is what's under test, so drift here is a real signal, not noise).
def clampline [wd: string, anc: string]: nothing -> string {
  (r#'RUN if [ "${BAYT_CLAMP:-1}" != 0 ]; then mkdir -p /.bayt-clamp && find __WD__ -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a __WD__ /.bayt-clamp/w && rm -rf __WD__ && mv /.bayt-clamp/w __WD__; fi && rm -rf /.bayt-clamp && find __WD__ -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} + && touch -hd @${SOURCE_DATE_EPOCH:-0} __ANC__; fi'#
  | str replace --all "__WD__" $wd | str replace --all "__ANC__" $anc)
}
def dockerfile []: nothing -> string {
  let d1 = (clampline "/monorepo/x/dep1" "/monorepo /monorepo/x")
  let d2 = (clampline "/monorepo/x/dep2" "/monorepo /monorepo/x")
  let ab = (clampline "/monorepo/a/b"    "/monorepo /monorepo/a")
  $"# syntax=($FE)
FROM ($BB) AS dep1_ctxs
WORKDIR /monorepo/x/dep1
COPY --parents d1.txt d1-link ./
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
($d1)
FROM scratch AS dep1_srcs
COPY --from=dep1_ctxs /monorepo /monorepo

FROM ($BB) AS dep2_ctxs
WORKDIR /monorepo/x/dep2
COPY --parents d2.txt ./
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
($d2)
FROM scratch AS dep2_srcs
COPY --from=dep2_ctxs /monorepo /monorepo

FROM ($BB) AS ab_ctxs
WORKDIR /monorepo/a/b
COPY --parents f.txt own-link ./
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
($ab)
FROM scratch AS ab_srcs
COPY --from=ab_ctxs /monorepo /monorepo
COPY --from=dep1_srcs /monorepo /monorepo
COPY --from=dep2_srcs /monorepo /monorepo
"
}

def fresh-builder [bld: string]: nothing -> nothing {
  ^docker buildx create --name $bld --driver docker-container --buildkitd-config (buildkitd-config) o> /dev/null e> /dev/null
  ^docker buildx inspect --bootstrap $bld o> /dev/null e> /dev/null
}
def cleanup [bld: string, work: string]: nothing -> nothing {
  ^docker buildx rm $bld o> /dev/null e> /dev/null
  rm -rf $work
}
def fail [bld: string, work: string, msg: string] {
  cleanup $bld $work
  print $msg
  exit 1
}

# Build ab_srcs to an OCI layout (no rewrite-timestamp — the export must NOT
# normalise, or it would mask whether the in-image clamp worked) and return the
# manifest digest, the reproducible identity of the flattened synthetic.
# --no-cache forces the COPY to re-read the (touched) context, so a floating
# mtime actually reaches the layer instead of being hidden by content-keyed cache.
def build-digest [work: string, bld: string, out: string, clamp: string]: nothing -> string {
  (with-env {SOURCE_DATE_EPOCH: "0"} {
    ^docker buildx build --builder $bld --no-cache -f $"($work)/Dockerfile" --target ab_srcs --build-arg $"BAYT_CLAMP=($clamp)" --output $"type=oci,dest=($out),tar=false" $work o> /dev/null e> /dev/null
  })
  (open --raw $"($out)/index.json" | from json | get manifests.0.digest)
}

# Build ab_srcs twice on `bld` with host mtimes bumped in between (simulating a
# fresh checkout whose mtimes float). Returns [d1, d2].
def two-builds [work: string, bld: string, clamp: string]: nothing -> list<string> {
  let d1 = (build-digest $work $bld $"($work)/oci-($clamp)-1" $clamp)
  sleep 1sec
  ^touch -h $"($work)/f.txt" $"($work)/d1.txt" $"($work)/d2.txt" $"($work)/d1-link" $"($work)/own-link"
  let d2 = (build-digest $work $bld $"($work)/oci-($clamp)-2" $clamp)
  [$d1, $d2]
}

def main [] {
  let id = (random chars --length 8 | str lowercase)
  let work = (mktemp -d)
  "hello-a-b\n"    | save -f $"($work)/f.txt"
  "dep1-payload\n" | save -f $"($work)/d1.txt"
  "dep2-payload\n" | save -f $"($work)/d2.txt"
  ^ln -s d1.txt $"($work)/d1-link"
  ^ln -s f.txt $"($work)/own-link"
  (dockerfile) | save -f $"($work)/Dockerfile"
  let bld = $"scoped-clamp-($id)"
  fresh-builder $bld

  # (1) clamp on → reproducible despite floated host mtimes, two un-walked dep
  #     subtrees, and a shared non-ancestor intermediate (/monorepo/x)
  let on = (two-builds $work $bld "1")
  print $"clamp on : ($on.0) | ($on.1)"
  if $on.0 != $on.1 {
    fail $bld $work "FAIL scoped_clamp: clamp on but digests differ — a floating mtime survived the scoped walk (unclamped ancestor or dep-subtree drift)."
  }

  # (2) clamp off → digests must diverge, else the test is vacuous.
  let off = (two-builds $work $bld "0")
  print $"clamp off: ($off.0) | ($off.1)"
  if $off.0 == $off.1 {
    fail $bld $work "FAIL scoped_clamp: clamp off yet digests match — test is vacuous (host mtimes not floating, or export normalised them)."
  }

  # (3) dot-root (`WORKDIR /monorepo/.` and `BAYT_DIR=./`) build cleanly under
  #     normalized copy-up, and both `_srcs` (multiline file + directory `user.*`
  #     xattrs) and `_outs` (`copyUp: false`) preserve extended attributes.
  (r##'# syntax=__FE__
FROM __BB__ AS dot_ctxs
WORKDIR /monorepo/.
COPY --parents f.txt ./
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
RUN if [ "${BAYT_CLAMP:-1}" != 0 ]; then mkdir -p /.bayt-clamp && find /monorepo -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a /monorepo /.bayt-clamp/w && rm -rf /monorepo && mv /.bayt-clamp/w /monorepo; fi && rm -rf /.bayt-clamp && find /monorepo -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} +; fi
FROM scratch AS dot_srcs
COPY --from=dot_ctxs /monorepo /monorepo

FROM __BB__ AS arg_ctxs
ARG BAYT_DIR=./
WORKDIR /monorepo
WORKDIR ./${BAYT_DIR}
COPY --parents f.txt ./
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
RUN if [ "${BAYT_CLAMP:-1}" != 0 ]; then { w=$(pwd); mkdir -p /.bayt-clamp && find "$w" -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a "$w" /.bayt-clamp/w && rm -rf "$w" && mv /.bayt-clamp/w "$w"; fi && rm -rf /.bayt-clamp; } && find /monorepo/${BAYT_DIR} -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} + && { d=$(dirname /monorepo/${BAYT_DIR}); while [ "$d" != / ]; do touch -hd @${SOURCE_DATE_EPOCH:-0} "$d" || exit; d=$(dirname "$d"); done; }; fi
FROM scratch AS arg_srcs
COPY --from=arg_ctxs /monorepo /monorepo

FROM __BB__ AS src_seed
WORKDIR /monorepo/a/b
RUN mkdir -p sub && printf 'src\n' > sub/multi.txt && setfattr -n user.bayt -v "$(printf 'first\n# file: /bad')" sub/multi.txt && setfattr -n user.dir -v dir-ok sub

FROM __BB__ AS src_ctxs
WORKDIR /monorepo/a/b
COPY --from=src_seed --parents /monorepo/a/b/sub /
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
RUN if [ "${BAYT_CLAMP:-1}" != 0 ]; then mkdir -p /.bayt-clamp && find /monorepo/a/b -exec getfattr -dh {} + > /.bayt-clamp/x && if [ ! -s /.bayt-clamp/x ]; then cd / && cp -a /monorepo/a/b /.bayt-clamp/w && rm -rf /monorepo/a/b && mv /.bayt-clamp/w /monorepo/a/b; fi && rm -rf /.bayt-clamp && find /monorepo/a/b -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} + && touch -hd @${SOURCE_DATE_EPOCH:-0} /monorepo /monorepo/a; fi
FROM scratch AS src_flat
COPY --from=src_ctxs /monorepo /monorepo

FROM __BB__ AS prod
WORKDIR /monorepo/a/b
RUN mkdir -p out && echo bin > out/app && setfattr -n user.bayt -v preserved out/app

FROM __BB__ AS outs_ctxs
WORKDIR /monorepo/a/b
COPY --from=prod --parents /monorepo/a/b/out/app /
ARG SOURCE_DATE_EPOCH
ARG BAYT_CLAMP=1
RUN if [ "${BAYT_CLAMP:-1}" != 0 ]; then find /monorepo/a/b -exec touch -hd @${SOURCE_DATE_EPOCH:-0} {} + && touch -hd @${SOURCE_DATE_EPOCH:-0} /monorepo /monorepo/a; fi
FROM scratch AS outs_flat
COPY --from=outs_ctxs /monorepo /monorepo

FROM __BB__ AS verify_xattr
COPY --from=dot_srcs /monorepo/f.txt /tmp/dot.txt
COPY --from=arg_srcs /monorepo/f.txt /tmp/arg.txt
COPY --from=src_flat /monorepo /monorepo
COPY --from=outs_flat /monorepo /monorepo
RUN exp_multi=$(printf '# file: /monorepo/a/b/sub/multi.txt\nuser.bayt="first\n# file: /bad"') && [ "$(getfattr -dh /monorepo/a/b/sub/multi.txt)" = "$exp_multi" ] && getfattr -n user.dir /monorepo/a/b/sub | grep -q 'user.dir="dir-ok"' && getfattr -n user.bayt /monorepo/a/b/out/app | grep -q 'user.bayt="preserved"' && [ -z "$(getfattr -dh /tmp/dot.txt)" ]
'## | str replace --all "__FE__" $FE | str replace --all "__BB__" $BB) | save -f $"($work)/Dockerfile.extra"
  let extra = (with-env {SOURCE_DATE_EPOCH: "0"} {
    do { ^docker buildx build --builder $bld --no-cache -f $"($work)/Dockerfile.extra" --target verify_xattr $"--output=type=cacheonly" $work } | complete
  })
  if $extra.exit_code != 0 {
    fail $bld $work $"FAIL scoped_clamp: dot-root or _outs xattr preservation failed:\n($extra.stderr)"
  }

  # (4) a dep's content changes → the consumer's clamp RUN stays cached (the dep
  #     reaches ab_srcs after it), and the flattened tree holds the new content.
  let seed = (with-env {SOURCE_DATE_EPOCH: "0"} {
    do { ^docker buildx build --builder $bld -f $"($work)/Dockerfile" --target ab_srcs --output type=cacheonly $work } | complete
  })
  if $seed.exit_code != 0 {
    fail $bld $work $"FAIL scoped_clamp: seed build before dep-only edit failed:\n($seed.stderr)"
  }
  "dep1-changed\n" | save -f $"($work)/d1.txt"
  let rebuild = (with-env {SOURCE_DATE_EPOCH: "0"} {
    do { ^docker buildx build --builder $bld --progress=plain -f $"($work)/Dockerfile" --target ab_srcs --output $"type=local,dest=($work)/ab-after" $work } | complete
  })
  if $rebuild.exit_code != 0 {
    fail $bld $work $"FAIL scoped_clamp: rebuild after dep-only change failed:\n($rebuild.stderr)"
  }
  let clamp_lines = ($rebuild.stderr | lines | where {|l| $l =~ '\[ab_ctxs \d+/\d+\] RUN' })
  if ($clamp_lines | is-empty) {
    fail $bld $work $"FAIL scoped_clamp: missing ab_ctxs RUN line in build output:\n($rebuild.stderr)"
  }
  let clamp_vertex = ($clamp_lines | first | parse --regex '^(?<v>#\d+) ' | get v.0)
  let cached = ($rebuild.stderr | lines | any {|l| $l == $"($clamp_vertex) CACHED" })
  if not $cached {
    fail $bld $work $"FAIL scoped_clamp: a dep-only change re-ran the consumer's clamp:\n($rebuild.stderr)"
  }
  if (open --raw $"($work)/ab-after/monorepo/x/dep1/d1.txt") != "dep1-changed\n" {
    fail $bld $work "FAIL scoped_clamp: the flattened tree lost the dep's new content."
  }

  cleanup $bld $work
  print "PASS scoped_clamp: nested-dir flatten digest reproducible under scoped clamp; floats without it; a dep change leaves the clamp cached"
  exit 0
}
