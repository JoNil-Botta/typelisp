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
# A background observer build (start_observer) must finish writing first.
trap '[ -z "${observer_pid:-}" ] || wait "$observer_pid" 2>/dev/null || :; rm -rf "$w"' EXIT
tab=$(printf '\t')
die() { echo "proof-ledger: $*" >&2; exit 1; }
jobs=${TYPELISP_PROOF_LEDGER_JOBS:-4}
case "$jobs" in
    1|2|3|4) ;;
    *) die "TYPELISP_PROOF_LEDGER_JOBS must be an integer from 1 to 4: $jobs" ;;
esac

# Noclobber creates the claim with O_EXCL in bash and dash. A regular builtin
# keeps a failed redirection non-fatal without forking a subshell, which is
# costly under MSYS2.
claim_task() {
    [ ! -e "$1" ] || return 1
    set -C
    _ct_rc=0
    true 2>/dev/null > "$1" || _ct_rc=$?
    set +C
    return "$_ct_rc"
}

# Run a worker function across up to $jobs parallel subshells. Each worker
# sees its own worker_slot, so it can reuse one scratch file per slot for
# intermediates instead of removing a file per task.
# Usage: run_parallel_workers WORKER_FN TASK_COUNT [ARGS...]
run_parallel_workers() {
    _rpw_fn=$1
    _rpw_count=$2
    shift 2
    [ "$_rpw_count" -gt 0 ] || return 0
    if [ "$jobs" -le 1 ] || [ "$_rpw_count" -le 1 ]; then
        worker_slot=0
        ( trap - EXIT; "$_rpw_fn" "$@" )
        return $?
    fi
    _rpw_workers=$jobs
    if [ "$_rpw_count" -lt "$_rpw_workers" ]; then
        _rpw_workers=$_rpw_count
    fi
    _rpw_pids=
    _rpw_i=0
    while [ "$_rpw_i" -lt "$_rpw_workers" ]; do
        worker_slot=$_rpw_i
        ( trap - EXIT; "$_rpw_fn" "$@" ) &
        _rpw_pids="$_rpw_pids $!"
        _rpw_i=$((_rpw_i + 1))
    done
    _rpw_status=0
    for _rpw_pid in $_rpw_pids; do
        wait "$_rpw_pid" || _rpw_status=1
    done
    return "$_rpw_status"
}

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

# Commit one profile's sorted, unique policy rows by declaring source.
# Print a row for each shard under profiles.d/ that this profile reaches,
# with the SHA-256 of that source's exact slice (or of the authority rows).
# DECLS holds the decl rows that assign each ID its declaring source.
# Usage: write_policy_slices DECLS ROWS PROFILE WORKDIR
write_policy_slices() {
    write_coverage_slices "$1" "$2" "$3" "$4" "$tool/roots.tl" > "$4.slices" || return 1
    awk -F '\t' -v OFS='\t' '
        $2 == "authority" { print "profiles.d/" $1, "profile", $3, $4; next }
        $5 != "-" { print "profiles.d/" $1, "profile", $3, $5 }
    ' "$4.slices"
}

# Assemble the per-profile slice rows into the profiles.d/ shard tree.
# Usage: write_policy_snapshot OUTDIR SLICE-ROWS...
write_policy_snapshot() (
    out=$1; shift
    sort "$@" > "$out.sorted"
    mkdir "$out/profiles.d"
    write_shard_files "$out.sorted" "$out"
)

write_policy_authority() (
    # Expose verbatim authority metadata and the distinct unresolved IDs.
    # Per-profile commitments also bind all owner-to-ID associations.
    awk -F '\t' '
        $1 == "authority" || $1 == "authority-columns" { print }
        $1 == "missing-policy" { print "missing-id\t" $4 }
    ' "$1"/*.rows | sort -u
)

# Usage: compare_snapshot TRACKED GENERATED MESSAGE [same]
# "same" means snapshot_trees_match already proved the trees equal, so only
# the regular-file check remains.
compare_snapshot() {
    [ -f "$1" ] && [ ! -L "$1" ] || die "$3: missing or nonregular file $1"
    [ "${4:-}" = same ] && return 0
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
    compare_snapshot "$1/authority.tsv" "$2/authority.tsv" 'boundary authority drift'
    check_snapshot_shards "$1" "$2" 'missing or orphan policy snapshot file' 'boundary projection drift'
}

# Collect exactly one runtime sample for every successful production invocation.
# Keep diagnostics out of ledger stdout, and preserve the original error on failure.
total_allocated=0
allocation_limit=$((96 * 1024 * 1024 * 1024))
record_measure() {
    phase=$1
    sample_file=$2
    status=$3
    if [ "$status" -eq 0 ]; then
        # Require one complete sample. Surface unexpected stderr verbatim.
        if ! { IFS="$tab" read -r tag measured work allocated peak elapsed extra &&
               [ "$tag" = audit-cost ] && [ "$measured" = "$phase" ] &&
               [ -z "$extra" ] && ! IFS= read -r extra; } < "$sample_file"; then
            cat "$sample_file" >&2
            die "invalid accounting for $phase"
        fi
        for counter in "$work" "$allocated" "$peak" "$elapsed"; do
            case "$counter" in ''|*[!0-9]*) die "invalid $phase counter: $counter";; esac
        done
        total_allocated=$((total_allocated + allocated))
        [ "$total_allocated" -le "$allocation_limit" ] ||
            die "${allocation_cap:-production tool allocation cap} exceeded after $phase: $total_allocated bytes"
        printf '%s\t%s\t%s\t%s\t%s\n' "$phase" "$work" "$allocated" "$peak" "$elapsed" >> "${cost_log:-$w/costs}"
    else
        cat "$sample_file" >&2
        die "$phase failed"
    fi
}

measure() {
    phase=$1; shift
    status=0
    "$w/$phase$suffix" "$@" 2>"${measure_sample:-$w/sample}" || status=$?
    record_measure "$phase" "${measure_sample:-$w/sample}" "$status"
}

# Trees whose entries already match need one recursive diff instead of one
# per file (compare_snapshot ... same); a mismatch compares each file again
# for its message.
snapshot_trees_match() {
    diff -r -q -- "$1" "$2" > /dev/null 2>&1
}

build_tools_worker() {
    _btw_work=$1
    _btw_idx=0
    while IFS= read -r _btw_name; do
        _btw_idx=$((_btw_idx + 1))
        claim_task "$_btw_work/claim.$_btw_idx" || continue
        # The observer runs the compiler's checker once per configuration
        # and coverage group; optimizing it halves those runs for about 10 s
        # more build. The other tools gain nothing from it. The ledger,
        # census and coverage comparisons still check every observed fact.
        _btw_opt=0
        [ "$_btw_name" != observe ] || _btw_opt=2
        _btw_rc=0
        "$COMPILER" build "$tool/$_btw_name.tl" --stdlib-root stdlib --stdlib-root src --opt-level "$_btw_opt" -o "$w/$_btw_name$suffix" </dev/null >"$_btw_work/out.$_btw_idx" 2>&1 || _btw_rc=$?
        printf '%s\n' "$_btw_rc" > "$_btw_work/rc.$_btw_idx" || return 1
    done < "$_btw_work/tasks"
}

build_tools() {
    _bt_work=$w/build-work.$1
    rm -rf "$_bt_work"
    mkdir "$_bt_work"
    _bt_count=0
    : > "$_bt_work/tasks"
    for _bt_name do
        printf '%s\n' "$_bt_name" >> "$_bt_work/tasks"
        _bt_count=$((_bt_count + 1))
    done
    run_parallel_workers build_tools_worker "$_bt_count" "$_bt_work" || die 'tool build worker failed'
    _bt_idx=0
    for _bt_name do
        _bt_idx=$((_bt_idx + 1))
        [ -f "$_bt_work/rc.$_bt_idx" ] || die "missing build result for $_bt_name"
        if [ -s "$_bt_work/out.$_bt_idx" ]; then
            cat "$_bt_work/out.$_bt_idx" >&2
        fi
        read -r _bt_rc < "$_bt_work/rc.$_bt_idx"
        [ "$_bt_rc" -eq 0 ] || die "failed to build $tool/$_bt_name.tl"
    done
    rm -rf "$_bt_work"
}

# The optimized observer is the slowest build. With more than one job it
# builds in the background while the census and evidence checks run, and
# wait_observer joins it before the first observation.
observer_pid=
start_observer() {
    if [ "$jobs" -le 1 ]; then
        build_tools observe
        return
    fi
    ( trap - EXIT; build_tools observe ) > "$w/observer-build" 2>&1 &
    observer_pid=$!
}

wait_observer() {
    [ -n "$observer_pid" ] || return 0
    _wo_rc=0
    wait "$observer_pid" || _wo_rc=$?
    observer_pid=
    cat "$w/observer-build" >&2
    [ "$_wo_rc" -eq 0 ] || die "failed to build $tool/observe.tl"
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

census_worker() {
    _cw_work=$1
    _cw_idx=0
    while IFS= read -r _cw_path; do
        _cw_idx=$((_cw_idx + 1))
        claim_task "$_cw_work/claim.$_cw_idx" || continue
        _cw_tag=$((100000 + _cw_idx))
        _cw_rc=0
        "$w/configs$suffix" "$_cw_path" "$tool/configuration.tsv" </dev/null > "$_cw_work/raw.$worker_slot" 2> "$_cw_work/sample.$_cw_tag" || _cw_rc=$?
        if [ "$_cw_rc" -eq 0 ]; then
            # A predicate may occur multiple times in one source. The census records
            # each distinct atom and its disposition once.
            sort -u "$_cw_work/raw.$worker_slot" > "$_cw_work/tree/${_cw_path#stdlib/}.tsv" || return 1
        fi
        printf '%s\n' "$_cw_rc" > "$_cw_work/rc.$_cw_tag" || return 1
    done < "$w/source-paths"
}

check_census() {
    list_census_sources
    [ -s "$w/source-paths" ] || die 'empty stdlib source census'
    sed "s|^stdlib/|$census/|; s|$|.tsv|" "$w/source-paths" > "$w/expected-shards-unsorted"
    sort "$w/expected-shards-unsorted" > "$w/expected-shards"
    find "$census" ! -type d -print > "$w/unsorted-paths" || die 'cannot list census shards'
    sort "$w/unsorted-paths" > "$w/actual-shards"
    diff -u "$w/expected-shards" "$w/actual-shards" || die 'missing or orphan census shard'
    _cc_work=$w/census-work
    rm -rf "$_cc_work"
    mkdir "$_cc_work"
    # Workers write each census at its shard path below tree, so one recursive
    # diff compares them all; a mismatch diffs each file again for its message.
    _cc_count=0
    set --
    while IFS= read -r _cc_path; do
        _cc_shard=$census/${_cc_path#stdlib/}.tsv
        [ -f "$_cc_shard" ] && [ ! -L "$_cc_shard" ] || die "expected regular census shard: $_cc_shard"
        _cc_dir=$_cc_work/tree/${_cc_path#stdlib/}
        set -- "$@" "${_cc_dir%/*}"
        _cc_count=$((_cc_count + 1))
    done < "$w/source-paths"
    mkdir -p -- "$@" || die 'cannot create census work tree'
    run_parallel_workers census_worker "$_cc_count" "$_cc_work" || die 'census worker failed'
    _cc_same=
    if diff -r -q --strip-trailing-cr -- "$census" "$_cc_work/tree" > /dev/null 2>&1; then _cc_same=same; fi
    _cc_idx=0
    set --
    while IFS= read -r _cc_path; do
        _cc_idx=$((_cc_idx + 1))
        _cc_tag=$((100000 + _cc_idx))
        _cc_shard=$census/${_cc_path#stdlib/}.tsv
        _cc_generated=$_cc_work/tree/${_cc_path#stdlib/}.tsv
        [ -f "$_cc_work/rc.$_cc_tag" ] || die "cannot read census source: $_cc_path"
        read -r _cc_rc < "$_cc_work/rc.$_cc_tag"
        record_measure configs "$_cc_work/sample.$_cc_tag" "$_cc_rc"
        [ -f "$_cc_generated" ] || die "census drift: $_cc_shard"
        if [ -z "$_cc_same" ]; then
            diff -u --strip-trailing-cr "$_cc_shard" "$_cc_generated" 2>&1 || die "census drift: $_cc_shard"
        fi
        set -- "$@" "$_cc_generated"
    done < "$w/source-paths"
    [ -n "$_cc_same" ] || die "census drift: $census"
    cat -- "$@" > "$w/census-rows" || die 'cannot read census rows'
    rm -rf "$_cc_work"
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
    if [ "$mode" = --refresh-census ]; then
        build_tools configs
        source=$2
        list_census_sources
        grep -Fxq -- "$source" "$w/source-paths" || die "not a production stdlib source: $source"
        read_census_source "$source"
        shard=$census/${source#stdlib/}.tsv
        mkdir -p "$(dirname "$shard")"
        mv -T "$w/source-census" "$shard"
        exit 0
    fi
    start_observer
    case "$mode" in
        --verify-coverage|--regenerate-coverage|--emit-coverage)
            build_tools configs graph policy coverage
            ;;
        --verify)
            build_tools configs anchors graph verify policy coverage
            ;;
        *)
            build_tools configs anchors graph verify policy
            ;;
    esac
    check_census
fi

. "$ROOT/scripts/lib-stdlib-proof-coverage.sh"
case "$mode" in
    --verify-coverage|--regenerate-coverage|--emit-coverage)
        wait_observer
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
        case "$issue" in JoNil/typelisp#*|JoNil-Botta/typelisp#*) ;; *) die "invalid repository: $issue";; esac
        number=${issue#*#}
        case "$number" in ''|*[!0-9]*|0*) die "invalid issue: $issue";; esac
        state=$(gh issue view "$number" --repo JoNil/typelisp --json state --jq .state)
        [ "$state" = OPEN ] || die "$issue has state $state"
    done < "$w/required-issues"
    mv "$w/required-issues" "$tool/open-gaps.txt"
    exit 0
fi
diff -u "$tool/open-gaps.txt" "$w/required-issues" || die 'refresh open gaps'

# Manifest membership identifies the executable fixture. Within one fixture,
# two opposing claims must resolve to different assertion sites.
awk -F '|' '!/^#/ && $4 ~ /^tests\/integration\/.*\.tl$/ {print $4}' tests/integration/manifest.d/*.manifest > "$w/fixture-paths"
awk -F '|' '!/^#/ && $3 ~ /^tests\/safety\/.*\.tl$/ {print $3}' tests/safety/manifest.d/*.manifest >> "$w/fixture-paths"
mkdir "$w/sites" "$w/inline-lists"
validate_inline_evidence() {
    [ "$value" = "inline|$path|$selector|$variant" ] || die "invalid evidence ID: $value"
    case "$variant" in linux-*|windows-*) ;; *) die "invalid inline-test target: $value";; esac
    case "${variant#*-}" in ''|*[!0-9]*|0[0-9]*) die "invalid inline-test matrix ID: $value";; esac
    inline_mask=${variant#*-}
    [ "$inline_mask" -lt "$variants" ] || die "unknown configuration: $value"
}
query_inline_list() {
    _qil_path=$1
    _qil_variant=$2
    _qil_out=$3
    _qil_err=$4
    set_cfg_args "${_qil_variant#*-}"
    # The cfg arguments are selected only from the fixed matrix below.
    # shellcheck disable=SC2086
    "$COMPILER" test --list --include-slow --include-ignored --target "${_qil_variant%-*}-x86_64" $cfg_args --stdlib-root stdlib "$_qil_path" </dev/null > "$_qil_out" 2> "$_qil_err"
}
inline_list_worker() {
    _ilw_work=$1
    _ilw_idx=0
    while IFS='|' read -r _ilw_path _ilw_variant; do
        _ilw_idx=$((_ilw_idx + 1))
        claim_task "$_ilw_work/claim.$_ilw_idx" || continue
        _ilw_rc=0
        query_inline_list "$_ilw_path" "$_ilw_variant" "$_ilw_work/out.$_ilw_idx" "$_ilw_work/err.$_ilw_idx" || _ilw_rc=$?
        printf '%s\n' "$_ilw_rc" > "$_ilw_work/rc.$_ilw_idx" || return 1
    done < "$w/inline-pairs"
}
# A fixture request is every fixture value check_evidence reads a result for,
# in the order check_pair visits them. Other values reach the same check
# before any result is read.
is_fixture_request() {
    case "$path" in */../*|*/./*|*//*|*\\*|*/..|*/.) return 1;; esac
    [ -n "$selector" ] && [ -z "$extra" ] || return 1
    case "$kind:$path" in
        fixture:tests/integration/*.tl|fixture:tests/safety/*.tl) ;;
        *) return 1 ;;
    esac
    [ "$value" = "$kind|$path|$selector" ]
}
fixture_results_in_order=0
prewarm_evidence() {
    : > "$w/inline-pairs.raw"
    : > "$w/fixture-requests"
    while IFS="$tab" read -r _pie_owner _pie_risk _pie_pos _pie_adv; do
        for value in "$_pie_pos" "$_pie_adv"; do
            [ "$value" != - ] || continue
            IFS='|' read -r kind path selector variant extra <<END
$value
END
            if is_fixture_request; then
                printf '%s|%s\n' "$path" "$selector" >> "$w/fixture-requests"
            fi
            [ "$kind" = inline ] || continue
            case "$path" in */../*|*/./*|*//*|*\\*|*/..|*/.) die "invalid evidence path: $path";; esac
            [ -n "$selector" ] && [ -z "$extra" ] || die "invalid evidence ID: $value"
            case "$kind:$path" in
                inline:stdlib/*.tl)
                    validate_inline_evidence
                    printf '%s|%s\n' "$path" "$variant" >> "$w/inline-pairs.raw"
                    ;;
                *) die "unsupported evidence: $value" ;;
            esac
        done
    done < "$w/evidence"
    sort -u "$w/inline-pairs.raw" > "$w/inline-pairs"
    _pie_work=$w/inline-work
    rm -rf "$_pie_work"
    mkdir "$_pie_work"
    _pie_count=0
    while IFS='|' read -r _pie_path _pie_variant; do
        mkdir -p "$(dirname "$w/inline-lists/$_pie_variant/$_pie_path.list")"
        _pie_count=$((_pie_count + 1))
    done < "$w/inline-pairs"
    run_parallel_workers inline_list_worker "$_pie_count" "$_pie_work" || die 'inline test list worker failed'
    _pie_idx=0
    while IFS='|' read -r _pie_path _pie_variant; do
        _pie_idx=$((_pie_idx + 1))
        [ -f "$_pie_work/rc.$_pie_idx" ] || die "missing inline test list result: $_pie_path ($_pie_variant)"
        if [ -s "$_pie_work/err.$_pie_idx" ]; then
            cat "$_pie_work/err.$_pie_idx" >&2
        fi
        read -r _pie_rc < "$_pie_work/rc.$_pie_idx"
        [ "$_pie_rc" -eq 0 ] || die "inline test list failed: $_pie_path ($_pie_variant)"
        mv "$_pie_work/out.$_pie_idx" "$w/inline-lists/$_pie_variant/$_pie_path.list"
    done < "$w/inline-pairs"
    rm -rf "$_pie_work"
    resolve_fixture_evidence "$w/fixture-requests" "$w/fixture-evidence"
}
anchors_worker() {
    _aw_work=$1
    _aw_idx=0
    while IFS= read -r _aw_path; do
        _aw_idx=$((_aw_idx + 1))
        claim_task "$_aw_work/claim.$_aw_idx" || continue
        _aw_rc=0
        "$w/anchors$suffix" "$_aw_path" </dev/null > "$w/sites/$_aw_path" 2> "$_aw_work/sample.$_aw_idx" || _aw_rc=$?
        printf '%s\n' "$_aw_rc" > "$_aw_work/rc.$_aw_idx" || return 1
    done < "$_aw_work/tasks"
}
# Resolve the fixture requests in REQUESTS (path|selector lines) with one pass
# over the fixtures and one over their anchors instead of two processes per
# request. Each RESULTS line is state|number|path|selector|site, where state
# is - (no unique evidence line), nocode, site, registered or unregistered.
# Anchors are measured once per fixture, as the lazy per-request lookup did.
resolve_fixture_evidence() {
    _rfe_requests=$1
    _rfe_results=$2
    _rfe_work=$w/anchors-work
    rm -rf "$_rfe_work"
    mkdir "$_rfe_work"
    awk -F '|' '!seen[$1]++ { print $1 }' "$_rfe_requests" > "$_rfe_work/sources"
    set --
    while IFS= read -r _rfe_path; do
        # A fixture awk cannot read has no evidence line, as before.
        if [ -f "$_rfe_path" ] && [ -r "$_rfe_path" ]; then
            set -- "$@" "$_rfe_path"
        fi
    done < "$_rfe_work/sources"
    # Without a readable fixture awk must not read standard input.
    [ "$#" -gt 0 ] || set -- /dev/null
    awk -v requests="$_rfe_requests" -v resolved="$_rfe_work/resolved" '
        BEGIN {
            while ((status = getline request < requests) > 0) {
                split(request, part, "|")
                count++
                request_path[count] = part[1]
                selector[count] = part[2]
                by_path[part[1]] = by_path[part[1]] " " count
            }
            if (status < 0) exit 1
        }
        { sub(/\r$/, "") }
        {
            ids = split(by_path[FILENAME], id, " ")
            for (i = 1; i <= ids; i++) {
                if ($0 == selector[id[i]]) { hits[id[i]]++; line[id[i]] = FNR }
            }
        }
        END {
            for (i = 1; i <= count; i++) {
                if (hits[i] == 1) {
                    print line[i]
                    if (!anchored[request_path[i]]++) print request_path[i] > resolved
                } else {
                    print ""
                }
            }
            close(resolved)
        }
    ' "$@" > "$_rfe_work/numbers" || die 'cannot read fixture evidence lines'
    [ -f "$_rfe_work/resolved" ] || : > "$_rfe_work/resolved"
    : > "$_rfe_work/tasks"
    set --
    _rfe_count=0
    while IFS= read -r _rfe_path; do
        [ ! -f "$w/sites/$_rfe_path" ] || continue
        printf '%s\n' "$_rfe_path" >> "$_rfe_work/tasks"
        set -- "$@" "$w/sites/${_rfe_path%/*}"
        _rfe_count=$((_rfe_count + 1))
    done < "$_rfe_work/resolved"
    [ "$#" -eq 0 ] || mkdir -p -- "$@"
    run_parallel_workers anchors_worker "$_rfe_count" "$_rfe_work" || die 'anchors worker failed'
    _rfe_idx=0
    while IFS= read -r _rfe_path; do
        _rfe_idx=$((_rfe_idx + 1))
        [ -f "$_rfe_work/rc.$_rfe_idx" ] || die "missing anchors result for $_rfe_path"
        read -r _rfe_rc < "$_rfe_work/rc.$_rfe_idx"
        record_measure anchors "$_rfe_work/sample.$_rfe_idx" "$_rfe_rc"
    done < "$_rfe_work/tasks"
    awk -v registered="$w/fixture-paths" -v numbers="$_rfe_work/numbers" -v sites="$w/sites/" '
        BEGIN {
            while ((status = getline path < registered) > 0) fixture[path] = 1
            if (status < 0) exit 1
        }
        {
            if ((getline number < numbers) <= 0) exit 1
            split($0, part, "|")
            path = part[1]
            state = "-"
            site = ""
            if (number != "") {
                if (!(path in loaded)) {
                    loaded[path] = 0
                    file = sites path
                    while ((status = getline row < file) > 0) anchor[path, ++loaded[path]] = row
                    if (status < 0) exit 1
                    close(file)
                }
                code = 0
                n = 0
                split("", seen)
                for (i = 1; i <= loaded[path]; i++) {
                    split(anchor[path, i], field)
                    if (field[1] == number) {
                        code = 1
                        if (field[2] && !seen[field[2]]++) { n++; site = field[2] }
                    }
                }
                if (!code) state = "nocode"
                else if (n == 1) state = "site"
                else { site = ""; state = (path in fixture) ? "registered" : "unregistered" }
            }
            print state "|" number "|" $0 "|" site
        }
    ' "$_rfe_requests" > "$_rfe_results" || die 'cannot resolve fixture evidence'
    rm -rf "$_rfe_work"
}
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
        validate_inline_evidence
        inline_cache=$w/inline-lists/$variant/$path.list
        if [ ! -f "$inline_cache" ]; then
            mkdir -p "$(dirname "$inline_cache")"
            if ! query_inline_list "$path" "$variant" "$inline_cache.tmp" "$w/inline-err"; then
                cat "$w/inline-err" >&2
                die "inline test list failed: $path ($variant)"
            fi
            if [ -s "$w/inline-err" ]; then
                cat "$w/inline-err" >&2
            fi
            mv "$inline_cache.tmp" "$inline_cache"
        fi
        # Match the exact selector and require the declaration's owning path.
        matched=0
        while IFS= read -r listed; do
            case "$listed" in "$selector $path:"*)
                matched=$((matched+1))
                # The same public test name may refer to two cfg-specific
                # declarations. Retain the listed path and declaration line.
                witness=${listed%%" ["*}
                ;;
            esac
        done < "$inline_cache"
        [ "$matched" -eq 1 ] || die "unresolved inline evidence: $value"
        ;;
      fixture:tests/integration/*.tl|fixture:tests/safety/*.tl|gate:scripts/*.sh)
        [ "$value" = "$kind|$path|$selector" ] || die "invalid evidence ID: $value"
        if [ "$kind" = fixture ]; then
            # The evidence loop reads its prewarmed results in order from fd 3;
            # any other caller resolves its one request on demand.
            if [ "$fixture_results_in_order" -eq 0 ]; then
                printf '%s|%s\n' "$path" "$selector" > "$w/fixture-request"
                resolve_fixture_evidence "$w/fixture-request" "$w/fixture-result"
                exec 3< "$w/fixture-result"
            fi
            IFS='|' read -r state number resolved_path resolved_selector site <&3 ||
                die "unresolved fixture evidence: $value"
            [ "$fixture_results_in_order" -eq 1 ] || exec 3<&-
            [ "$resolved_path|$resolved_selector" = "$path|$selector" ] ||
                die "fixture evidence resolved out of order: $value"
            [ -n "$number" ] || die "missing or ambiguous evidence line: $value"
            witness=$path
            [ "$state" != nocode ] || die "no source expression at evidence line: $value"
            [ "$state" != unregistered ] || die "unregistered fixture without assertion: $value"
        else
            number=$(SELECTOR="$selector" awk '
                { sub(/\r$/, "") }
                $0==ENVIRON["SELECTOR"] {n++; line=NR}
                END {if(n==1) print line}
            ' "$path")
            [ -n "$number" ] || die "missing or ambiguous evidence line: $value"
            witness=$path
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
prewarm_evidence
fixture_results_in_order=1
while IFS="$tab" read -r owner risk positive adversarial; do
    check_pair "$positive" "$adversarial"
done < "$w/evidence" 3< "$w/fixture-evidence"
fixture_results_in_order=0

observe_worker() {
    _ow_work=$1
    _ow_idx=0
    while IFS='|' read -r _ow_key _ow_target _ow_mask; do
        _ow_idx=$((_ow_idx + 1))
        claim_task "$_ow_work/claim.$_ow_idx" || continue
        set_cfg_args "$_ow_mask"
        set --
        # The observer takes predicate names and constructs cfgs using the compiler.
        for _ow_arg in $cfg_args; do
            [ "$_ow_arg" = --cfg ] || set -- "$@" "$_ow_arg"
        done
        _ow_rc=0
        "$w/observe$suffix" "$tool/roots.tl" "$_ow_target" "$@" </dev/null > "$_ow_work/raw.$worker_slot" 2> "$_ow_work/$_ow_key.sample" || _ow_rc=$?
        if [ "$_ow_rc" -eq 0 ]; then
            sort -u "$_ow_work/raw.$worker_slot" > "$_ow_work/$_ow_key.events" || return 1
        fi
        printf '%s\n' "$_ow_rc" > "$_ow_work/$_ow_key.rc" || return 1
    done < "$_ow_work/tasks"
}

graph_worker() {
    _gw_work=$1
    _gw_idx=0
    while IFS= read -r _gw_group; do
        _gw_idx=$((_gw_idx + 1))
        claim_task "$_gw_work/claim.$_gw_idx" || continue
        _gw_rc=0
        "$w/graph$suffix" "$w/profiles/$_gw_group.events" </dev/null > "$_gw_work/reach.$worker_slot" 2> "$_gw_work/$_gw_group.sample" || _gw_rc=$?
        if [ "$_gw_rc" -eq 0 ]; then
            sort -u "$w/profiles/$_gw_group.events" "$_gw_work/reach.$worker_slot" > "$_gw_work/$_gw_group.graph" || return 1
        fi
        printf '%s\n' "$_gw_rc" > "$_gw_work/$_gw_group.rc" || return 1
    done < "$w/unique-groups"
}

policy_worker() {
    _pw_work=$1
    _pw_idx=0
    while IFS= read -r _pw_group; do
        _pw_idx=$((_pw_idx + 1))
        claim_task "$_pw_work/claim.$_pw_idx" || continue
        _pw_rc=0
        "$w/policy$suffix" "$w/profiles/$_pw_group.graph" "$policy" </dev/null > "$_pw_work/join.$worker_slot" 2> "$_pw_work/$_pw_group.sample" || _pw_rc=$?
        if [ "$_pw_rc" -eq 0 ]; then
            sort -u "$_pw_work/join.$worker_slot" > "$_pw_work/$_pw_group.rows" || return 1
            if [ "$mode" != --policy ]; then
                write_policy_slices "$w/owners" "$_pw_work/$_pw_group.rows" \
                    "$_pw_group" "$_pw_work/$_pw_group.split" > "$_pw_work/$_pw_group.shard-rows" || return 1
                rm -rf "$_pw_work/$_pw_group.split" "$_pw_work/$_pw_group.split.slices" || return 1
            fi
        fi
        printf '%s\n' "$_pw_rc" > "$_pw_work/$_pw_group.rc" || return 1
    done < "$_pw_work/tasks"
}

wait_observer
mkdir "$w/profiles"
: > "$w/matrix"
policy=${2:-tools/public-language-surface/policy.tsv}
snapshot=$tool/policy.d
[ "$mode" != --policy ] || [ -f "$policy" ] || die "missing policy $policy"
_obs_work=$w/observe-work
mkdir "$_obs_work"
: > "$_obs_work/tasks"
_obs_count=0
for target in linux windows; do
    mask=0
    while [ "$mask" -lt "$variants" ]; do
        printf '%s-%s|%s|%s\n' "$target" "$mask" "$target" "$mask" >> "$_obs_work/tasks"
        _obs_count=$((_obs_count + 1))
        mask=$((mask + 1))
    done
done
printf 'repeat|linux|0\n' >> "$_obs_work/tasks"
_obs_count=$((_obs_count + 1))
run_parallel_workers observe_worker "$_obs_count" "$_obs_work" || die 'observe worker failed'
# One digest pass names, for each configuration in matrix order, the first
# configuration with the same digest. Equal facts have equal digests, so the
# first one of a digest starts a new group and every later one is compared
# with it by cmp. A digest collision falls back to scanning every group.
write_observe_representatives() {
    set --
    while IFS='|' read -r _owr_key _owr_target _owr_mask; do
        # A failed observation has no facts; the matrix loop reports it.
        [ "$_owr_key" = repeat ] || [ ! -f "$_obs_work/$_owr_key.events" ] ||
            set -- "$@" "$_owr_key.events"
    done < "$_obs_work/tasks"
    : > "$_obs_work/digests"
    if [ "$#" -gt 0 ]; then
        (cd "$_obs_work" && sha256sum -- "$@") > "$_obs_work/digests" || die 'cannot digest observed facts'
    fi
    awk -v OFS="$tab" '
        { key = $2; sub(/^\*/, "", key); sub(/[.]events$/, "", key) }
        !($1 in first) { first[$1] = key }
        { print key, first[$1] }
    ' "$_obs_work/digests" > "$_obs_work/representatives" || die 'cannot group observed facts'
}
write_observe_representatives
: > "$w/unique-groups"
_obs_unique_count=0
exec 3< "$_obs_work/representatives"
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
        [ -f "$_obs_work/$key.rc" ] || die "missing observe result for $key"
        read -r _obs_rc < "$_obs_work/$key.rc"
        record_measure observe "$_obs_work/$key.sample" "$_obs_rc"
        IFS="$tab" read -r _obs_digest_key _obs_first <&3 || die "missing observe digest for $key"
        [ "$_obs_digest_key" = "$key" ] || die "observe digest order differs at $key"
        group=
        if [ "$_obs_first" != "$key" ]; then
            if cmp -s "$w/profiles/$_obs_first.events" "$_obs_work/$key.events"; then
                group=$_obs_first
            else
                for sample in "$w/profiles"/*.events; do
                    [ -f "$sample" ] || continue
                    if cmp -s "$sample" "$_obs_work/$key.events"; then group=${sample##*/}; group=${group%.events}; break; fi
                done
            fi
        fi
        if [ -z "$group" ]; then
            group=$key
            cp "$_obs_work/$key.events" "$w/profiles/$group.events"
            printf '%s\n' "$group" >> "$w/unique-groups"
            _obs_unique_count=$((_obs_unique_count + 1))
        fi
        printf 'configuration\t%s\t%s\t%s\t%s\n' "$key" "$target" "${*:-none}" "$group" >> "$w/matrix"
        mask=$((mask+1))
    done
done
exec 3<&-
[ -f "$_obs_work/repeat.rc" ] || die 'missing observe result for repeat'
read -r _obs_rc < "$_obs_work/repeat.rc"
record_measure observe "$_obs_work/repeat.sample" "$_obs_rc"
cmp "$w/profiles/linux-0.events" "$_obs_work/repeat.events" || die "nondeterministic checked facts"
rm -rf "$_obs_work"
_gr_work=$w/graph-work
mkdir "$_gr_work"
run_parallel_workers graph_worker "$_obs_unique_count" "$_gr_work" || die 'graph worker failed'
while IFS= read -r group; do
    [ -f "$_gr_work/$group.rc" ] || die "missing graph result for $group"
    read -r _gr_rc < "$_gr_work/$group.rc"
    record_measure graph "$_gr_work/$group.sample" "$_gr_rc"
    mv "$_gr_work/$group.graph" "$w/profiles/$group.graph"
done < "$w/unique-groups"
rm -rf "$_gr_work"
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
    # Configurations sharing a profile compare the same pair of files; the
    # first configuration of a differing profile names the failure.
    checked=
    while IFS="$tab" read -r tag config platform flags profile; do
        case " $checked " in *" $profile "*) continue ;; esac
        cmp "$decoded/$profile.graph" "$graphs/$profile.graph" || die "profile differs for $config"
        checked="$checked $profile"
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
mkdir "$w/policy-rows" "$w/policy-commitments" "$w/policy-slices"
if [ "$mode" != --policy ]; then
    # Ownership needs only the decl rows, and every profile declares an ID in
    # the same source.
    awk -F '\t' '$1 == "decl"' "$w/union" > "$w/owners"
    [ -z "$(cut -f2,4 "$w/owners" | uniq | cut -f1 | uniq -d)" ] ||
        die 'checked ID declared in more than one source'
fi
_pol_work=$w/policy-work
mkdir "$_pol_work"
: > "$_pol_work/tasks"
_pol_count=0
for profile in "$w/profiles/"*.graph; do
    group=${profile##*/}
    printf '%s\n' "${group%.graph}" >> "$_pol_work/tasks"
    _pol_count=$((_pol_count + 1))
done
run_parallel_workers policy_worker "$_pol_count" "$_pol_work" || die 'policy worker failed'
while IFS= read -r group; do
    [ -f "$_pol_work/$group.rc" ] || die "missing policy result for $group"
    read -r _pol_rc < "$_pol_work/$group.rc"
    record_measure policy "$_pol_work/$group.sample" "$_pol_rc"
    mv "$_pol_work/$group.rows" "$w/policy-rows/$group.rows"
    [ "$mode" = --policy ] || mv "$_pol_work/$group.shard-rows" "$w/policy-slices/$group.rows"
done < "$_pol_work/tasks"
rm -rf "$_pol_work"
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
        write_policy_snapshot "$w/policy-commitments" "$w/policy-slices/"*.rows ||
            die 'cannot write policy snapshot'
        if [ "$mode" = --regenerate ]; then
            rm -rf "$snapshot"
            mv "$w/policy-commitments" "$snapshot"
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
# The index keeps the matrix, section headers and proofs. Each graph row goes
# to the shard of the source that declares its owner, under its section
# header, so independent modules change disjoint files. Stream order within
# a shard keeps sections in index order and rows sorted.
write_ledger_snapshot() (
    awk -F '\t' -v OFS='\t' -v root="$tool/roots.tl" -v rows="$w/ledger-rows" '
        FILENAME == ARGV[1] { owner[$2] = $4; next }
        $1 == "shared" || $1 == "profile" { section = $0; print; next }
        $1 == "proofs" { section = "" }
        section != "" {
            path = owner[$2]
            if (path == root) {
                name = root
                sub(/^.*\//, "", name)
                sub(/[.]tl$/, ".tsv", name)
            } else if (substr(path, 1, 7) == "stdlib/") name = substr(path, 8) ".tsv"
            else {
                printf "proof-ledger: graph row without a declaring source: %s\n", $0 > "/dev/stderr"
                exit 1
            }
            if (!((name, section) in started)) {
                started[name, section] = 1
                print name, section > rows
            }
            print name, $0 > rows
            next
        }
        { print }
    ' "$w/owners" "$w/ledger" > "$w/ledger-index.tsv" || exit 1
    sort -s -t "$tab" -k1,1 "$w/ledger-rows" > "$w/ledger-rows.sorted" || exit 1
    mkdir "$w/ledger.d"
    write_shard_files "$w/ledger-rows.sorted" "$w/ledger.d"
)

if [ "$mode" != --policy ]; then
    write_ledger_snapshot || die 'cannot write ledger snapshot'
    case "$mode" in
        --regenerate)
            rm -rf "$tool/ledger.d"
            mv "$w/ledger.d" "$tool/ledger.d"
            mv "$w/ledger-index.tsv" "$tool/ledger.tsv"
            ;;
        --verify|--emit-ledger)
            compare_snapshot "$tool/ledger.tsv" "$w/ledger-index.tsv" 'checked ledger drift'
            check_snapshot_shards "$tool/ledger.d" "$w/ledger.d" 'missing or orphan graph shard' 'checked graph drift'
            ;;
    esac
fi
if [ "$mode" = --verify ]; then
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
