#!/usr/bin/env sh
# Architecture ratchet (#11294). Each row of scripts/arch-ratchet.tsv
# (name<TAB>comma-separated globs<TAB>#tracker) names retiring files whose
# summed net LOC (git diff --numstat additions - deletions) between the base
# commit and HEAD must be <= 0. The base is HEAD^1 of a GitHub pull_request
# merge checkout, else the merge-base with origin/$GITHUB_BASE_REF (default
# origin/main), or HEAD^1 when HEAD is on that base. Every glob must match a
# tracked file at HEAD, so a rename or delete needs a reviewed table edit; a
# growth exception is likewise a reviewed table edit. Fails closed.
# usage: scripts/check-arch-ratchet.sh [--self-test]
set -eu
SCRIPT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/${0##*/}
ROOT=${ARCH_RATCHET_ROOT:-$(CDPATH= cd -- "$(dirname -- "$SCRIPT")/.." && pwd)}
TABLE=scripts/arch-ratchet.tsv
TAB=$(printf '\t')
die() { echo "check-arch-ratchet: $*" >&2; exit 1; }
g() { git -C "$ROOT" "$@"; }

check() {
    head=$(g rev-parse --verify -q HEAD) || die "cannot resolve HEAD in $ROOT"
    if [ "${GITHUB_EVENT_NAME:-}" = pull_request ] && [ "${GITHUB_SHA:-}" = "$head" ] &&
       g rev-parse --verify -q HEAD^2 > /dev/null; then
        base=$(g rev-parse --verify -q HEAD^1) || die "cannot resolve HEAD^1"
    else
        ref=origin/${GITHUB_BASE_REF:-main}
        base=$(g merge-base "$ref" "$head") || die "cannot compute merge-base of $ref and HEAD"
        if [ "$base" = "$head" ]; then
            base=$(g rev-parse --verify -q HEAD^1) || die "HEAD is on $ref and has no HEAD^1"
        fi
    fi
    echo "check-arch-ratchet: base $base .. HEAD $head"
    g cat-file blob "$head:$TABLE" > "$WORK/table" || die "cannot read $TABLE at HEAD"
    g ls-tree -r --name-only "$head" > "$WORK/tracked" || die "cannot list tracked files at HEAD"
    awk -F '\t' -v table="$TABLE" '
        function fail(m) { print "check-arch-ratchet: " table ":" FNR ": " m > "/dev/stderr"; bad = 1; exit 1 }
        FNR == 1 { if ($0 != "name\tglobs\ttracker") fail("header must be name<TAB>globs<TAB>tracker"); next }
        {
            if (NF != 3 || $1 !~ /^[a-z0-9-]+$/ || $3 !~ /^#[0-9]+$/ ||
                $2 !~ /^[A-Za-z0-9_.*\/-]+(,[A-Za-z0-9_.*\/-]+)*$/ || $2 ~ /(^|,|\/)\.\.?(\/|,|$)/)
                fail("malformed row (name<TAB>glob,glob<TAB>#N): " $0)
            if (seen[$1]++) fail("duplicate row: " $1)
            rows++
        }
        END { if (bad) exit 1; if (!rows) fail("no rows") }
    ' "$WORK/table" || die "invalid $TABLE"
    status=0
    while IFS=$TAB read -r name globs tracker; do
        [ "$name" = name ] && continue
        set -f
        old_ifs=$IFS
        IFS=,
        # shellcheck disable=SC2086 # split the comma-separated globs
        set -- $globs
        IFS=$old_ifs
        set +f
        for glob; do
            awk -v glob="$glob" 'BEGIN { r = glob; gsub(/\./, "\\.", r); gsub(/\*/, ".*", r); r = "^" r "$" }
                $0 ~ r { found = 1; exit } END { exit !found }' "$WORK/tracked" ||
                die "$name: $glob matches no tracked file at HEAD; drop that path from $TABLE"
        done
        g diff --numstat --no-renames --no-ext-diff --no-textconv "$base" "$head" -- "$@" > "$WORK/numstat" ||
            die "cannot diff $base..$head"
        net=$(awk -F '\t' '$1 !~ /^[0-9]+$/ || $2 !~ /^[0-9]+$/ { print "binary: " $3; exit 1 }
            { net += $1 - $2 } END { print net + 0 }' "$WORK/numstat") || die "$name: cannot count $net"
        echo "$name ($tracker): net $net LOC"
        if [ "$net" -gt 0 ]; then
            echo "check-arch-ratchet: FAIL: $name grew by +$net net LOC; shrink it (see $tracker)" >&2
            status=1
        fi
    done < "$WORK/table"
    [ "$status" -eq 0 ] || exit 1
    echo "check-arch-ratchet: passed"
}

# st_case <name> <0|1> <output pattern>: run the gate on the fixture repo.
st_case() {
    rc=0
    ARCH_RATCHET_ROOT=$WORK/repo GITHUB_EVENT_NAME= GITHUB_BASE_REF= sh "$SCRIPT" > "$WORK/out" 2>&1 || rc=$?
    grep -q -- "$3" "$WORK/out" && [ "$rc" -eq "$2" ] || { cat "$WORK/out" >&2; die "self-test $1 failed (exit $rc)"; }
    echo "self-test: ok $1"
}

self_test() {
    export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
        GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
    r=$WORK/repo
    lines() { awk -v n="$2" 'BEGIN { for (i = 1; i <= n; i++) print "(line " i ")" }' > "$r/$1"; }
    commit() { git -C "$r" add -A && git -C "$r" commit -q -m "$1"; }
    mkdir -p "$r/scripts" && git -C "$r" init -q
    printf 'name\tglobs\ttracker\nold\ta.tl,sub/b*.tl\t#1\n' > "$r/$TABLE"
    mkdir -p "$r/sub" && lines a.tl 10 && lines sub/b1.tl 10 && lines c.tl 10
    commit base && git -C "$r" update-ref refs/remotes/origin/main HEAD
    git -C "$r" checkout -q -b work
    lines a.tl 8 && lines c.tl 50 && commit shrink
    st_case shrink-passes 0 'old (#1): net -2 LOC'
    lines a.tl 11 && lines sub/b1.tl 12 && commit grow
    st_case growth-fails 1 'FAIL: old grew by +3 net LOC; shrink it (see #1)'
    git -C "$r" checkout -q origin/main -- . && git -C "$r" rm -q -f sub/b1.tl && commit delete
    st_case missing-glob-fails 1 'sub/b\*.tl matches no tracked file at HEAD; drop that path'
    printf 'name\tglobs\ttracker\nold\ta.tl\t1\n' > "$r/$TABLE" && commit malformed
    st_case malformed-row-fails 1 'malformed row'
    git -C "$r" checkout -q -B main origin/main && lines a.tl 12 && commit on-base &&
        git -C "$r" update-ref refs/remotes/origin/main HEAD
    st_case head-on-base-uses-parent 1 'old grew by +2'
    echo "check-arch-ratchet: self-test passed"
}

mkdir -p "$ROOT/target/exp" || die "cannot create $ROOT/target/exp"
WORK=$(mktemp -d "$ROOT/target/exp/arch-ratchet.XXXXXX") || die "cannot create a work directory"
trap 'rm -rf -- "$WORK"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
case ${1-} in
    --self-test) [ "$#" -eq 1 ] || die "usage: $0 [--self-test]"; self_test ;;
    '') check ;;
    *) die "usage: $0 [--self-test]" ;;
esac
