#!/bin/sh
set -eu
export LC_ALL=C
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
tool=tools/stdlib-safety-audit
mode=${1:---verify}
case "$mode:$#" in
    --verify:0|--verify:1|--regenerate:1|--refresh-gaps:1|--policy:2) ;;
    *) echo "usage: $0 [--verify|--regenerate|--refresh-gaps|--policy FILE]" >&2; exit 2 ;;
esac
mkdir -p target/exp/stdlib-proof-ledger
w=$(mktemp -d target/exp/stdlib-proof-ledger/run.XXXXXXXX)
trap 'rm -rf "$w"' EXIT
tab=$(printf '\t')
die() { echo "proof-ledger: $*" >&2; exit 1; }

# Each shard has the same header. cat/sort retain duplicates for the validator.
collect() {
    directory=$1
    expected=$2
    for f in "$tool/$directory"/*.tsv; do
        IFS= read -r header < "$f" || die "missing header: $f"
        [ "$header" = "$expected" ] || die "wrong header: $f"
        tail -n +2 "$f"
    done
}
collect rows.d "$(printf 'owner\tclass\tdisposition\tpreconditions\tpostconditions\tcaller_obligations\tissue')" > "$w/rows"
collect evidence.d "$(printf 'owner\trisk\tpositive\tadversarial')" > "$w/evidence"
collect identities.d "$(printf 'owner\tgenerator\titem\tspecialization')" > "$w/identities"
# The mechanics gap stays open while a root set and primitive policy are partial.
{ echo 'JoNil-Botta/typelisp#7463'; cut -f7 "$w/rows"; } > "$w/issue-fields"
sed '/^-$/d' "$w/issue-fields" | sort -u > "$w/required-issues"
if [ "$mode" = --refresh-gaps ]; then
    while IFS= read -r issue; do
        case "$issue" in JoNil-Botta/typelisp#*) ;; *) die "invalid repository: $issue";; esac
        number=${issue#*#}
        case "$number" in ''|*[!0-9]*|0*) die "invalid issue: $issue";; esac
        state=$(gh issue view "$number" --repo JoNil-Botta/typelisp --json state --jq .state)
        [ "$state" = OPEN ] || die "$issue has state $state"
    done < "$w/required-issues"
    mv "$w/required-issues" "$tool/open-gaps.txt"
    exit 0
fi
diff -u "$tool/open-gaps.txt" "$w/required-issues" || die 'refresh open gaps'

. "$ROOT/scripts/lib-stage0.sh"
suffix=$(stage0_host_exe_suffix)
if [ -n "${TYPELISP_BIN:-}" ]; then
    COMPILER=$TYPELISP_BIN
else
    COMPILER=$(stage0_compiler_path "$ROOT")
fi
gate_compiler_absolute
gate_require_compiler
for name in configs observe graph verify policy; do
    "$COMPILER" build "$tool/$name.tl" --stdlib-root stdlib --stdlib-root src --opt-level 0 -o "$w/$name$suffix" >&2
done

# Evidence is an exact inline test or an exact source line in the reviewed tree.
# Field components are separated by |. Check paths before any file access.
check_evidence() {
    value=$1
    [ "$value" != - ] || return 0
    IFS='|' read -r kind path selector variant extra <<END
$value
END
    case "$path" in */../*|*/./*|*//*|*\\*|*/..|*/.) die "invalid evidence path: $path";; esac
    [ -n "$selector" ] && [ -z "$extra" ] || die "invalid evidence ID: $value"
    case "$kind:$path" in
      inline:stdlib/*.tl)
        case "$variant" in linux-*|windows-*) ;; *) die "invalid inline-test target: $value";; esac
        case "${variant#*-}" in ''|*[!0-9]*|0[0-9]*) die "invalid inline-test matrix ID: $value";; esac
        inline_mask=${variant#*-}
        [ "$inline_mask" -lt "$variants" ] || die "unknown configuration: $value"
        set_cfg_args "$inline_mask"
        # The cfg arguments are selected only from the fixed matrix below.
        # shellcheck disable=SC2086
        "$COMPILER" test --list --include-slow --include-ignored --exact "$selector" --target "${variant%-*}-x86_64" $cfg_args --stdlib-root stdlib "$path" > "$w/list"
        # --exact filters names; also require the declaration's owning path.
        matched=0
        while IFS= read -r listed; do
            case "$listed" in "$selector $path:"*) matched=$((matched+1));; esac
        done < "$w/list"
        [ "$matched" -eq 1 ] || die "unresolved inline evidence: $value"
        ;;
      fixture:tests/integration/*|fixture:tests/safety/*|gate:scripts/*.sh)
        [ -z "$variant" ] && grep -Fxq -- "$selector" "$path" || die "unresolved exact evidence line: $value" ;;
      *) die "unsupported evidence: $value";;
    esac
}
# Production rows are in stable bit order, evidence-only rows have no bit.
production_flags=
variants=1
while IFS="$tab" read -r usage flag; do
    [ "$usage" = production ] || continue
    case "$flag" in ''|*[!a-z0-9-]*) die "invalid cfg name: $flag";; esac
    production_flags="$production_flags $flag"
    variants=$((variants*2))
done < "$tool/configuration.tsv"
set_cfg_args() {
    bit=1
    cfg_args=
    for flag in $production_flags; do
        if [ $(( $1 & bit )) -ne 0 ]; then cfg_args="$cfg_args --cfg $flag"; fi
        bit=$((bit*2))
    done
}
while IFS="$tab" read -r owner risk positive adversarial; do
    check_evidence "$positive"
    check_evidence "$adversarial"
done < "$w/evidence"

mkdir "$w/profiles"
find stdlib -type f -name '*.tl' ! -path '*/tests/*' -print > "$w/source-paths"
while IFS= read -r path; do
    "$w/configs$suffix" "$path" "$tool/configuration.tsv"
done < "$w/source-paths" > "$w/predicates"
: > "$w/matrix"
: > "$w/all"
policy=${2:-tools/public-language-surface/policy.tsv}
[ "$mode" != --policy ] || [ -f "$policy" ] || die "missing policy $policy"
for target in linux windows; do
    mask=0
    while [ "$mask" -lt "$variants" ]; do
        key=$target-$mask
        set_cfg_args "$mask"
        set --
        # The observer takes predicate names and constructs cfgs using the compiler.
        for arg in $cfg_args; do
            [ "$arg" = --cfg ] || set -- "$@" "$arg"
        done
        "$w/observe$suffix" "$tool/roots.tl" "$target" "$@" > "$w/raw"
        sort -u "$w/raw" > "$w/events"
        group=
        for sample in "$w/profiles"/*.events; do
            [ -f "$sample" ] || continue
            if cmp -s "$sample" "$w/events"; then group=${sample##*/}; group=${group%.events}; break; fi
        done
        if [ -z "$group" ]; then
            group=$key
            cp "$w/events" "$w/profiles/$group.events"
            "$w/graph$suffix" "$w/events" > "$w/reach"
            sort -u "$w/events" "$w/reach" > "$w/profiles/$group.graph"
            cat "$w/profiles/$group.graph" >> "$w/all"
        fi
        printf 'configuration\t%s\t%s\t%s\t%s\n' "$key" "$target" "${*:-none}" "$group" >> "$w/matrix"
        mask=$((mask+1))
    done
done
"$w/observe$suffix" "$tool/roots.tl" linux > "$w/repeat"
sort -u "$w/repeat" > "$w/repeat.sorted"
cmp "$w/profiles/linux-0.events" "$w/repeat.sorted" || die "nondeterministic checked facts"
sort -u "$w/all" > "$w/union"
"$w/verify$suffix" "$w/union" "$w/rows" "$w/evidence" "$tool/open-gaps.txt" "$w/identities" > "$w/proofs"
{
    printf 'schema\tstdlib-proof-ledger-v1\nscope\tchecked-import-closure\t%s/roots.tl\n' "$tool"
    cat "$w/matrix"
    sort -u "$w/predicates"
    for profile in "$w/profiles"/*.graph; do
        group=${profile##*/}; group=${group%.graph}
        printf 'profile\t%s\n' "$group"
        cat "$profile"
    done
    printf 'proofs\tpartial\n'
    sort -u "$w/proofs"
} > "$w/ledger"
if [ -f "$policy" ]; then
    : > "$w/authority"
    for profile in "$w/profiles"/*.graph; do
        "$w/policy$suffix" "$profile" "$policy" > "$w/join"
        # A compact pin of authority metadata suffices: checked graph bytes
        # already pin the owner, edge, configuration and observed ID relations.
        grep -E '^(authority|authority-columns|missing-policy)[[:space:]]' "$w/join" >> "$w/authority"
        if [ "$mode" = --policy ]; then
            group=${profile##*/}; printf 'profile\t%s\n' "${group%.graph}"
            sort -u "$w/join"
        fi
    done
    sort -u "$w/authority" > "$w/policy.snapshot.tsv"
    if [ "$mode" = --regenerate ]; then
        mv "$w/policy.snapshot.tsv" "$tool/policy.snapshot.tsv"
    elif [ "$mode" = --verify ]; then
        if [ -f "$tool/policy.snapshot.tsv" ]; then
            diff -u "$tool/policy.snapshot.tsv" "$w/policy.snapshot.tsv" || die "boundary authority drift"
        else
            echo 'proof-ledger: authority present, awaiting first reviewed projection' >&2
        fi
    fi
elif [ -f "$tool/policy.snapshot.tsv" ]; then
    die "missing pinned public language policy"
else
    echo 'proof-ledger: boundary authority pending (#7069), operation safety unclassified' >&2
fi
case "$mode" in
    --policy) exit 0 ;;
    --regenerate) mv "$w/ledger" "$tool/ledger.tsv" ;;
    --verify) diff -u "$tool/ledger.tsv" "$w/ledger" || die "checked ledger drift" ;;
esac
if [ "$mode" = --verify ]; then
    . "$ROOT/scripts/lib-stdlib-proof-ledger-tests.sh"
fi
echo "proof-ledger: checked all $((2*variants)) configurations" >&2
