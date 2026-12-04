#!/bin/sh
set -eu
export LC_ALL=C
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
tool=tools/stdlib-safety-audit
census=$tool/census.d
mode=${1:---verify}
case "$mode:$#" in
    --verify:0|--verify:1|--regenerate:1|--refresh-gaps:1|--policy:2|--emit-ledger:1|--refresh-census:2) ;;
    *) echo "usage: $0 [--verify|--regenerate|--refresh-gaps|--policy FILE|--emit-ledger|--refresh-census SOURCE]" >&2; exit 2 ;;
esac
mkdir -p target/exp/stdlib-proof-ledger
w=$(mktemp -d target/exp/stdlib-proof-ledger/run.XXXXXXXX)
trap 'rm -rf "$w"' EXIT
tab=$(printf '\t')
die() { echo "proof-ledger: $*" >&2; exit 1; }

# Use the same recursive production source universe for checking and updating.
# Keep discovery separate from sort so traversal failures cannot be hidden.
list_census_sources() {
    find stdlib -type f -name '*.tl' ! -path '*/tests/*' -print > "$w/unsorted-paths" || die 'cannot list census sources'
    sort "$w/unsorted-paths" > "$w/source-paths"
}

read_census_source() {
    "$w/configs$suffix" "$1" "$tool/configuration.tsv" > "$w/raw-census" || die "cannot read census source: $1"
    # A predicate may occur multiple times in one source. The census records
    # each distinct atom and its disposition once.
    sort -u "$w/raw-census" > "$w/source-census"
}

check_census() {
    list_census_sources
    [ -s "$w/source-paths" ] || die 'empty stdlib source census'
    sed "s|^stdlib/|$census/|; s|$|.tsv|" "$w/source-paths" > "$w/expected-shards-unsorted"
    sort "$w/expected-shards-unsorted" > "$w/expected-shards"
    find "$census" ! -type d -print > "$w/unsorted-paths" || die 'cannot list census shards'
    sort "$w/unsorted-paths" > "$w/actual-shards"
    diff -u "$w/expected-shards" "$w/actual-shards" || die 'missing or orphan census shard'
    : > "$w/census-rows"
    while IFS= read -r path; do
        shard=$census/${path#stdlib/}.tsv
        [ -f "$shard" ] && [ ! -L "$shard" ] || die "expected regular census shard: $shard"
        read_census_source "$path"
        diff -u --strip-trailing-cr "$shard" "$w/source-census" || die "census drift: $shard"
        cat "$w/source-census" >> "$w/census-rows"
    done < "$w/source-paths"
    sort "$w/census-rows" > "$w/census"
}

if [ "$mode" != --refresh-gaps ]; then
    . "$ROOT/scripts/lib-stage0.sh"
    suffix=$(stage0_host_exe_suffix)
    if [ -n "${TYPELISP_BIN:-}" ]; then
        COMPILER=$TYPELISP_BIN
    else
        COMPILER=$(stage0_compiler_path "$ROOT")
    fi
    gate_compiler_absolute
    gate_require_compiler
    "$COMPILER" build "$tool/configs.tl" --stdlib-root stdlib --stdlib-root src --opt-level 0 -o "$w/configs$suffix" >&2
    if [ "$mode" = --refresh-census ]; then
        source=$2
        list_census_sources
        grep -Fxq -- "$source" "$w/source-paths" || die "not a production stdlib source: $source"
        read_census_source "$source"
        shard=$census/${source#stdlib/}.tsv
        mkdir -p "$(dirname "$shard")"
        mv -T "$w/source-census" "$shard"
        exit 0
    fi
    check_census
fi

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

for name in anchors observe graph verify policy; do
    "$COMPILER" build "$tool/$name.tl" --stdlib-root stdlib --stdlib-root src --opt-level 0 -o "$w/$name$suffix" >&2
done

# Manifest membership identifies the executable fixture. Within one fixture,
# two opposing claims must resolve to different assertion sites.
awk -F '|' '!/^#/ && $4 ~ /^tests\/integration\/.*\.tl$/ {print $4}' tests/integration/manifest.d/*.manifest > "$w/fixture-paths"
awk -F '|' '!/^#/ && $3 ~ /^tests\/safety\/.*\.tl$/ {print $3}' tests/safety/manifest.d/*.manifest >> "$w/fixture-paths"
mkdir "$w/sites"
check_evidence() {
    value=$1
    witness=-
    site=
    [ "$value" != - ] || return 0
    IFS='|' read -r kind path selector variant extra <<END
$value
END
    case "$path" in */../*|*/./*|*//*|*\\*|*/..|*/.) die "invalid evidence path: $path";; esac
    [ -n "$selector" ] && [ -z "$extra" ] || die "invalid evidence ID: $value"
    case "$kind:$path" in
      inline:stdlib/*.tl)
        [ "$value" = "inline|$path|$selector|$variant" ] || die "invalid evidence ID: $value"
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
            case "$listed" in "$selector $path:"*)
                matched=$((matched+1))
                # The same public test name may refer to two cfg-specific
                # declarations. Retain the listed path and declaration line.
                witness=${listed%%" ["*}
                ;;
            esac
        done < "$w/list"
        [ "$matched" -eq 1 ] || die "unresolved inline evidence: $value"
        ;;
      fixture:tests/integration/*.tl|fixture:tests/safety/*.tl|gate:scripts/*.sh)
        [ "$value" = "$kind|$path|$selector" ] || die "invalid evidence ID: $value"
        number=$(SELECTOR="$selector" awk '$0==ENVIRON["SELECTOR"] {n++; line=NR} END {if(n==1) print line}' "$path")
        [ -n "$number" ] || die "missing or ambiguous evidence line: $value"
        witness=$path
        if [ "$kind" = fixture ]; then
            anchors="$w/sites/$path"
            if [ ! -f "$anchors" ]; then
                mkdir -p "$(dirname "$anchors")"
                "$w/anchors$suffix" "$path" > "$anchors" || die "unreadable fixture: $path"
            fi
            site=$(awk -v line="$number" '$1==line {code=1; if ($2 && !seen[$2]++) {n++; site=$2}}
                END {if (!code) exit 1; if (n==1) print site}' "$anchors") || die "no source expression at evidence line: $value"
            [ -n "$site" ] || grep -Fxq -- "$path" "$w/fixture-paths" || die "unregistered fixture without assertion: $value"
        else
            # Only commands checking a result or failing a gate are anchors.
            printf '%s\n' "$selector" | grep -Eq '^[[:space:]]*(\*\)[[:space:]]+)?(assert_[[:alnum:]_]+|check_[[:alnum:]_]+|cmp|fail)[[:space:]]+[^[:space:]#]' || die "expected gate assertion: $value"
            # A command-shaped line inside a here-document or multiline
            # string is data. Inserting invalid shell syntax there still parses.
            shell=sh
            case "$(head -n 1 "$path")" in *bash) shell=bash ;; esac
            "$shell" -n "$path" || die "invalid gate script: $path"
            awk -v line="$number" 'NR==line {print ") ) )"} {print}' "$path" > "$w/probe.sh"
            if "$shell" -n "$w/probe.sh" 2>/dev/null; then die "inert gate assertion: $value"; fi
            site=$number
        fi
        ;;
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
check_pair() {
    check_evidence "$1"
    first=$witness
    first_site=$site
    check_evidence "$2"
    if [ "$first" != - ] && [ "$first" = "$witness" ]; then
        [ -n "$first_site" ] && [ -n "$site" ] && [ "$first_site" != "$site" ] ||
            die "opposing claims require distinct witnesses: $1 / $2"
    fi
}
while IFS="$tab" read -r owner risk positive adversarial; do
    check_pair "$positive" "$adversarial"
done < "$w/evidence"

mkdir "$w/profiles"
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
    for profile in "$w/profiles"/*.graph; do
        group=${profile##*/}; group=${group%.graph}
        printf 'profile\t%s\n' "$group"
        cat "$profile"
    done
    printf 'proofs\tpartial\n'
    sort -u "$w/proofs"
} > "$w/ledger"
if [ -f "$policy" ]; then
    for profile in "$w/profiles"/*.graph; do
        group=${profile##*/}
        printf 'profile\t%s\n' "${group%.graph}"
        "$w/policy$suffix" "$profile" "$policy" > "$w/join" || exit 1
        sort -u "$w/join"
    done > "$w/policy.snapshot.tsv"
    case "$mode" in
        --policy) cat "$w/policy.snapshot.tsv" ;;
        --regenerate) mv "$w/policy.snapshot.tsv" "$tool/policy.snapshot.tsv" ;;
        --verify|--emit-ledger)
            diff -u "$tool/policy.snapshot.tsv" "$w/policy.snapshot.tsv" || die "boundary projection drift"
            ;;
    esac
elif [ -f "$tool/policy.snapshot.tsv" ]; then
    die "missing pinned public language policy"
else
    echo 'proof-ledger: boundary authority pending (#7069), operation safety unclassified' >&2
fi
case "$mode" in
    --policy) exit 0 ;;
    --regenerate) mv "$w/ledger" "$tool/ledger.tsv" ;;
    --verify|--emit-ledger) diff -u "$tool/ledger.tsv" "$w/ledger" || die "checked ledger drift" ;;
esac
if [ "$mode" = --verify ]; then
    . "$ROOT/scripts/lib-stdlib-proof-ledger-tests.sh"
fi
if [ "$mode" = --emit-ledger ]; then
    # Preserve the full legacy stream for census consumers, at the same
    # section boundary as before. Both inputs passed strict verification.
    awk -v census="$w/census" '
        !emitted && /^profile\t/ {
            while ((status = getline row < census) > 0) print row
            if (status < 0) exit 1
            close(census)
            emitted=1
        }
        { print }
    ' "$w/ledger"
fi
echo "proof-ledger: checked all $((2*variants)) configurations" >&2
