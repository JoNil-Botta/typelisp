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
    --verify-coverage:1|--regenerate-coverage:1|--emit-coverage:1) ;;
    *) echo "usage: $0 [--verify|--regenerate|--refresh-gaps|--policy FILE|--emit-ledger|--refresh-census SOURCE|--verify-coverage|--regenerate-coverage|--emit-coverage]" >&2; exit 2 ;;
esac
mkdir -p target/exp/stdlib-proof-ledger
w=$(mktemp -d target/exp/stdlib-proof-ledger/run.XXXXXXXX)
trap 'rm -rf "$w"' EXIT
tab=$(printf '\t')
die() { echo "proof-ledger: $*" >&2; exit 1; }

# Intersect sorted, unique row sets for a single target.
write_shared_rows() (
    shared=$1; shift
    cp "$1" "$shared"
    shift
    for rows do
        comm -12 "$shared" "$rows" > "$shared.next"
        mv "$shared.next" "$shared"
    done
)

write_policy_commitments() (
    for body in "$1"/*.rows; do
        profile=${body##*/}; profile=${profile%.rows}
        digest=$(sha256sum < "$body")
        count=$(wc -l < "$body")
        printf 'profile\t%s\t%d\t%s\n' "$profile" "$count" "${digest%% *}"
    done
)

write_policy_authority() (
    # Expose verbatim authority metadata and the distinct unresolved IDs.
    # Per-profile commitments also bind all owner-to-ID associations.
    awk -F '\t' '
        $1 == "authority" || $1 == "authority-columns" { print }
        $1 == "missing-policy" { print "missing-id\t" $4 }
    ' "$1"/*.rows | sort -u
)

compare_snapshot() {
    [ -f "$1" ] && [ ! -L "$1" ] || die "$3: missing or nonregular file $1"
    if ! diff -u "$1" "$2" > "$w/drift"; then
        sed -n '1,30p' "$w/drift" >&2
        die "$3: $1"
    fi
}

compare_snapshot_entries() {
    [ -d "$1" ] && [ ! -L "$1" ] || die "$3: missing or nonregular directory $1"
    (cd "$1" && find . -mindepth 1 -print) > "$w/tracked-paths"
    (cd "$2" && find . -mindepth 1 -print) > "$w/generated-paths"
    sort "$w/tracked-paths" > "$w/tracked-shards"
    sort "$w/generated-paths" > "$w/generated-shards"
    compare_snapshot "$w/tracked-shards" "$w/generated-shards" "$3"
}

check_policy_snapshot() {
    compare_snapshot_entries "$1" "$2" 'missing or orphan policy snapshot file'
    compare_snapshot "$1/authority.tsv" "$2/authority.tsv" 'boundary authority drift'
    compare_snapshot "$1/profiles.tsv" "$2/profiles.tsv" 'boundary projection drift'
}

# Collect exactly one runtime sample for every successful production invocation.
# Keep diagnostics out of ledger stdout, and preserve the original error on failure.
total_allocated=0
allocation_limit=$((96 * 1024 * 1024 * 1024))
measure() {
    phase=$1; shift
    if "$w/$phase$suffix" "$@" 2>"$w/sample"; then
        # Require one complete sample. Surface unexpected stderr verbatim.
        if ! { IFS="$tab" read -r tag measured work allocated peak elapsed extra &&
               [ "$tag" = audit-cost ] && [ "$measured" = "$phase" ] &&
               [ -z "$extra" ] && ! IFS= read -r extra; } < "$w/sample"; then
            cat "$w/sample" >&2
            die "invalid accounting for $phase"
        fi
        for counter in "$work" "$allocated" "$peak" "$elapsed"; do
            case "$counter" in ''|*[!0-9]*) die "invalid $phase counter: $counter";; esac
        done
        total_allocated=$((total_allocated + allocated))
        [ "$total_allocated" -le "$allocation_limit" ] ||
            die "production tool allocation cap exceeded after $phase: $total_allocated bytes"
        printf '%s\t%s\t%s\t%s\t%s\n' "$phase" "$work" "$allocated" "$peak" "$elapsed" >> "${cost_log:-$w/costs}"
    else
        cat "$w/sample" >&2
        die "$phase failed"
    fi
}

# Use the same recursive production source universe for checking and updating.
# Keep discovery separate from sort so traversal failures cannot be hidden.
list_census_sources() {
    find stdlib -type f -name '*.tl' ! -path '*/tests/*' -print > "$w/unsorted-paths" || die 'cannot list census sources'
    sort "$w/unsorted-paths" > "$w/source-paths"
}

read_census_source() {
    measure configs "$1" "$tool/configuration.tsv" > "$w/raw-census" || die "cannot read census source: $1"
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

. "$ROOT/scripts/lib-stdlib-proof-coverage.sh"
case "$mode" in
    --verify-coverage|--regenerate-coverage|--emit-coverage)
        for name in observe graph policy coverage; do
            "$COMPILER" build "$tool/$name.tl" --stdlib-root stdlib --stdlib-root src --opt-level 0 -o "$w/$name$suffix" >&2
        done
        check_production_coverage "$mode"
        exit 0
        ;;
esac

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
        number=$(SELECTOR="$selector" awk '
            { sub(/\r$/, "") }
            $0==ENVIRON["SELECTOR"] {n++; line=NR}
            END {if(n==1) print line}
        ' "$path")
        [ -n "$number" ] || die "missing or ambiguous evidence line: $value"
        witness=$path
        if [ "$kind" = fixture ]; then
            anchors="$w/sites/$path"
            if [ ! -f "$anchors" ]; then
                mkdir -p "$(dirname "$anchors")"
                measure anchors "$path" > "$anchors" || die "unreadable fixture: $path"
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
policy=${2:-tools/public-language-surface/policy.tsv}
snapshot=$tool/policy.d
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
        measure observe "$tool/roots.tl" "$target" "$@" > "$w/raw"
        sort -u "$w/raw" > "$w/events"
        group=
        for sample in "$w/profiles"/*.events; do
            [ -f "$sample" ] || continue
            if cmp -s "$sample" "$w/events"; then group=${sample##*/}; group=${group%.events}; break; fi
        done
        if [ -z "$group" ]; then
            group=$key
            cp "$w/events" "$w/profiles/$group.events"
            measure graph "$w/events" > "$w/reach"
            sort -u "$w/events" "$w/reach" > "$w/profiles/$group.graph"
        fi
        printf 'configuration\t%s\t%s\t%s\t%s\n' "$key" "$target" "${*:-none}" "$group" >> "$w/matrix"
        mask=$((mask+1))
    done
done
measure observe "$tool/roots.tl" linux > "$w/repeat"
sort -u "$w/repeat" > "$w/repeat.sorted"
cmp "$w/profiles/linux-0.events" "$w/repeat.sorted" || die "nondeterministic checked facts"
sort -mu "$w/profiles"/*.graph > "$w/union"
measure verify "$w/union" "$w/rows" "$w/evidence" "$tool/open-gaps.txt" "$w/identities" > "$w/proofs"
# Factor each representative graph by target. Identical configurations on
# either target already use the same representative in the matrix.
write_profiles() {
    for platform in linux windows; do
        set -- "$w/profiles/$platform"-*.graph
        [ -f "$1" ] || continue
        write_shared_rows "$w/$platform.shared" "$@"
        printf 'shared\t%s\n' "$platform"
        cat "$w/$platform.shared"
    done
    for graph in "$w/profiles"/*.graph; do
        key=${graph##*/}; key=${key%.graph}; platform=${key%-*}
        printf 'profile\t%s\t%s\n' "$key" "$platform"
        comm -23 "$graph" "$w/$platform.shared"
    done
}

# Decode the serialized sections. cmp checks both ordering and multiplicity,
# so a fact duplicated between the shared section and delta also fails.
check_profiles() (
    encoded=$1; matrix=$2; graphs=$3; expected_union=$4
    decoded=$(mktemp -d "$w/decoded.XXXXXXXX")
    awk -F '\t' -v dir="$decoded" '
        $1 == "configuration" { print > (dir "/matrix"); next }
        $1 == "proofs" { exit }
        $1 == "shared" || $1 == "profile" {
            if (out != "") close(out)
            if ($1 == "shared") {
                if (NF != 2 || $2 !~ /^(linux|windows)$/ || shared[$2]++) exit 1
            } else {
                if (NF != 3 || $2 !~ /^(linux|windows)-[0-9]+$/ ||
                    !($3 in shared) || index($2, $3 "-") != 1 || profile[$2]++) exit 1
                used[$3] = 1
                print $2 "\t" $3 > (dir "/refs")
            }
            out = dir "/" $2
            printf "%s", "" > out
            next
        }
        out != "" { print > out }
        END { for (target in shared) if (!(target in used)) exit 1 }
    ' "$encoded" || die 'invalid shared/profile section'
    cmp "$matrix" "$decoded/matrix" || die 'configuration mapping differs'
    cut -f5 "$matrix" | sort -u > "$decoded/expected"
    cut -f1 "$decoded/refs" | sort > "$decoded/found"
    cmp "$decoded/expected" "$decoded/found" || die 'missing or extra profile'
    while IFS="$tab" read -r profile shared; do
        sort -m "$decoded/$shared" "$decoded/$profile" > "$decoded/$profile.graph"
    done < "$decoded/refs"
    while IFS="$tab" read -r tag config platform flags profile; do
        cmp "$decoded/$profile.graph" "$graphs/$profile.graph" || die "profile differs for $config"
    done < "$matrix"
    sort -mu "$decoded"/*.graph > "$decoded/union"
    cmp "$expected_union" "$decoded/union" || die 'profile union differs'
)

{
    printf 'schema\tstdlib-proof-ledger-v2\nscope\tchecked-import-closure\t%s/roots.tl\n' "$tool"
    cat "$w/matrix"
    write_profiles
    printf 'proofs\tpartial\n'
    sort -u "$w/proofs"
} > "$w/ledger"
check_profiles "$w/ledger" "$w/matrix" "$w/profiles" "$w/union"
[ -f "$policy" ] || die "missing public language policy: $policy"
mkdir "$w/policy-rows" "$w/policy-commitments"
for profile in "$w/profiles/"*.graph; do
    group=${profile##*/}
    measure policy "$profile" "$policy" > "$w/join"
    sort -u "$w/join" > "$w/policy-rows/${group%.graph}.rows"
done
case "$mode" in
    --policy)
        for body in "$w/policy-rows/"*.rows; do
            group=${body##*/}
            printf 'profile\t%s\n' "${group%.rows}"
            cat "$body"
        done
        ;;
    *)
        write_policy_authority "$w/policy-rows" > "$w/policy-commitments/authority.tsv"
        write_policy_commitments "$w/policy-rows" > "$w/policy-commitments/profiles.tsv"
        if [ "$mode" = --regenerate ]; then
            mkdir -p "$snapshot"
            mv "$w/policy-commitments/"*.tsv "$snapshot/"
        else
            check_policy_snapshot "$snapshot" "$w/policy-commitments"
        fi
        ;;
esac
awk -F '\t' '
    {
        p=$1; n[p]++; work[p]+=$2; alloc[p]+=$3; ms[p]+=$5
        if ($2 > maxwork[p]) maxwork[p]=$2
        if ($3 > maxalloc[p]) maxalloc[p]=$3
        if ($4 > peak[p]) peak[p]=$4
    }
    END {
        for (p in n)
            printf "audit-cost %s processes=%d work=%.0f max_work=%.0f allocated_bytes=%.0f max_allocated_bytes=%.0f max_peak_live_bytes=%.0f tool_ms=%.0f\n",
                p, n[p], work[p], maxwork[p], alloc[p], maxalloc[p], peak[p], ms[p]
    }
' "$w/costs" >&2
echo "audit-cost production_tool_allocated_bytes=$total_allocated" >&2
write_ledger_snapshot() (
    mkdir "$w/ledger.d"
    awk -F '\t' -v dir="$w/ledger.d" '
        $1 == "shared" || $1 == "profile" {
            if (out != "") close(out)
            out = dir "/" $1 "-" $2 ".tsv"
            print > out
            print
            next
        }
        $1 == "proofs" { close(out); out = "" }
        out != "" { print > out; next }
        { print }
    ' "$w/ledger" > "$w/ledger-index.tsv"
)

if [ "$mode" != --policy ]; then
    write_ledger_snapshot
    case "$mode" in
        --regenerate)
            mkdir -p "$tool/ledger.d"
            for old in "$tool/ledger.d/"*.tsv; do
                [ -f "$old" ] || continue
                [ -f "$w/ledger.d/${old##*/}" ] || rm "$old"
            done
            mv "$w/ledger.d/"*.tsv "$tool/ledger.d/"
            mv "$w/ledger-index.tsv" "$tool/ledger.tsv"
            ;;
        --verify|--emit-ledger)
            compare_snapshot "$tool/ledger.tsv" "$w/ledger-index.tsv" 'checked ledger drift'
            compare_snapshot_entries "$tool/ledger.d" "$w/ledger.d" 'missing or orphan graph shard'
            while IFS= read -r name; do
                compare_snapshot "$tool/ledger.d/${name#./}" "$w/ledger.d/${name#./}" 'checked graph drift'
            done < "$w/generated-shards"
            ;;
    esac
fi
if [ "$mode" = --verify ]; then
    "$COMPILER" build "$tool/coverage.tl" --stdlib-root stdlib --stdlib-root src --opt-level 0 -o "$w/coverage$suffix" >&2
    check_production_coverage --verify-coverage
    . "$ROOT/scripts/lib-stdlib-proof-ledger-tests.sh"
fi
if [ "$mode" = --emit-ledger ]; then
    # The complete stream places the verified census before the first
    # shared graph section.
    awk -v census="$w/census" '
        !emitted && /^shared\t/ {
            while ((status = getline row < census) > 0) print row
            if (status < 0) exit 1
            close(census)
            emitted=1
        }
        { print }
    ' "$w/ledger"
fi
echo "proof-ledger: checked all $((2*variants)) configurations" >&2
