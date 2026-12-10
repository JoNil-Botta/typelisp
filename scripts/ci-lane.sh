#!/usr/bin/env sh
set -eu

# ci-lane.sh - the CI lanes of scripts/ci-gates.d/*.tsv (#7767 slice 2, D-C42).
#
#   scripts/ci-lane.sh check
#   scripts/ci-lane.sh setup LANE
#   scripts/ci-lane.sh fetch-api ENDPOINT OUT [JQ]
#   scripts/ci-lane.sh aggregate HOST DOWNLOADS JOBS ARTIFACTS DIGESTS OUT
#   scripts/ci-lane.sh finish HOST OUT
#   scripts/ci-lane.sh verify-start CI_VERIFY_ARGS...
#   scripts/ci-lane.sh verify-bootstrap-set
#   scripts/ci-lane.sh verify-finish
#   scripts/ci-lane.sh verify-stop
#
# check validates the affected-path fragments and checks the assignment
# against scripts/ci-verify.sh --list-gates of both hosts. Every gate has
# exactly one owning lane, every closure duplicate
# is declared, there are at most two lanes per host, and the self_compile
# ledger names the job that runs linux-self-compile-measurement.
#
# fetch-api writes one complete paginated response to OUT, transformed by JQ.
# It retries transient HTTP (429, 408, 5xx) and network failures, honoring a
# Retry-After header, and atomically publishes only a successful JSON document.
#
# setup prints a lane job's configuration as KEY=VALUE lines: the gates it
# owns (for scripts/ci-verify.sh --gates), whether it needs the Linux
# instruction-count tools, Linux debug tools, forced Intel SDE tools or runs
# the self_compile check, and its build-invariance worker count of four where
# that gate is planned.
#
# aggregate proves a host's required check. DOWNLOADS holds the downloaded
# lane envelopes, JOBS and ARTIFACTS are the run's all-attempt job and artifact
# listings, and DIGESTS has one `LANE<TAB>DIGEST` line per lane envelope. For
# each lane of HOST it binds the attempt that executed the lane job (completed
# successfully, or still running in this attempt after uploading its envelope,
# its last failable step), reads that attempt's envelope back
# against the trusted context (scripts/ci-compiler-artifact.sh verify), and
# requires its receipt to plan and pass exactly the lane's assigned gates and
# their closure. It then requires one checkout path (the converged compiler
# embeds it) and one converged-compiler identity across the lanes (and one
# compile-profile compiler where two lanes build it), records each lane's
# seed, and writes OUT/HOST.tsv, the merged ci-timing artifact with
# the complete-verification row, and OUT/coverage.json. A lane that consumed
# its sibling's bootstrap set (scripts/lib-ci-bootstrap-transport.sh) must
# carry a passing transported-proof receipt and name the set digest its
# sibling sealed as exported: in the sibling's executed attempt, or, when
# "Re-run failed jobs" re-ran the sibling after the consumer, in the
# consumer's attempt, whose ci-bootstrap artifact alone is then fetched and
# checked; at most one lane per host consumes. Anything else fails.
#
# finish runs in every lane job after its envelope upload. Once no lane of HOST
# is still running without its envelope (a lane uploads before it lists, so the
# last to finish sees every envelope), it prints ready=1, downloads each lane's
# executed-attempt envelope by id, requires the server's digest of the uploaded
# archive, and runs aggregate into OUT/proof. Otherwise it prints ready=0.
#
# The verify-* commands split a lane job's scripts/ci-verify.sh run over
# workflow steps, so the job can upload its bootstrap set while its other
# gates keep running. verify-start runs ci-verify.sh with CI_VERIFY_ARGS in
# the background (its own session on Linux), with its log, exit status and
# step summary under target/ci-verify-background. verify-bootstrap-set
# waits until the bootstrap-compiler gate has packed its set or left none,
# or ci-verify.sh has ended, and prints ready=1 only for a packed set; it
# never fails. verify-finish streams the log, waits for ci-verify.sh and
# exits with its status (failing when it ended without one). verify-stop
# kills a still-running ci-verify.sh and everything it started.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-ci-gates.sh"
GATES_DIR=$ROOT/scripts/ci-gates.d
AFFECTED_PATHS_DIR=$ROOT/scripts/ci-affected-paths.d
LANES_PER_HOST=2
BUILD_INVARIANCE=stage2-opt1-opt2-build-invariance
SELF_COMPILE=linux-self-compile-measurement
TAB=$(printf '\t')

lane_fail() {
    echo "[ci-lane] $*" >&2
    exit 1
}

usage() {
    sed -n '/^#   scripts/s/^# *//p' "$0" >&2
    exit 2
}

# Scratch beside the other CI tooling scratch, never removed by this script.
mkdir -p "$ROOT/target/exp"
LANE_WORK=$(mktemp -d "$ROOT/target/exp/ci-lane.XXXXXX")

# lane_inventory HOST: id, label and needs of the validated host table.
lane_inventory() {
    "$ROOT/scripts/ci-verify.sh" --list-gates "$1" > "$LANE_WORK/list-$1.tsv" || exit 1
    sed 1d "$LANE_WORK/list-$1.tsv" | cut -f 1,3,4
}

# lane_closure HOST ID,...: the planned gate IDs, in table order.
lane_closure() {
    "$ROOT/scripts/ci-verify.sh" --list-gates "$1" --gates "$2" > "$LANE_WORK/closure.tsv" || exit 1
    sed 1d "$LANE_WORK/closure.tsv" | cut -f 1
}

# lane_check: validate the assignment and write $LANE_WORK/cells.tsv
# (host, id, owner, declared duplicate lanes or -, label; table order) and
# $LANE_WORK/lanes.tsv (host, lane, owned IDs, planned IDs; comma lists).
lane_check() {
    ci_affected_paths_load "$AFFECTED_PATHS_DIR" > "$LANE_WORK/affected-paths.tsv" || exit 1
    ci_gates_load "$GATES_DIR" > "$LANE_WORK/gates-full.tsv" || exit 1
    lane_inventory linux > "$LANE_WORK/linux.inv"
    lane_inventory windows > "$LANE_WORK/windows.inv"
    awk -F '\t' -v max="$LANES_PER_HOST" '
        function fail(message) {
            print "ci-gates.d: " message > "/dev/stderr"
            bad = 1
            exit 1
        }
        { sub(/\r$/, "") }
        FILENAME == ARGV[1] || FILENAME == ARGV[2] {
            host = (FILENAME == ARGV[1] ? "linux" : "windows")
            on[host, $1] = 1
            order[host, ++rows[host]] = $1
            label[host, $1] = $2
            if (labels[host, $2]++) fail("duplicate " host " gate label: " $2)
            next
        }
        {
            if (NF != 13) fail("row " FNR ": expected 13 fields")
            if (seen[$1]++) fail("row " FNR ": gate assigned twice: " $1)
            if (!on["linux", $1] && !on["windows", $1]) fail("row " FNR ": unknown gate: " $1)
            for (c = 10; c <= 11; c++) {
                host = (c == 10 ? "linux" : "windows")
                if ($c == "-") {
                    if (on[host, $1]) fail("row " FNR ": " $1 " runs on " host " but no lane owns it")
                    continue
                }
                if (!on[host, $1]) fail("row " FNR ": " $1 " does not run on " host ": " $c)
                n = split($c, part, "+")
                dups = "-"
                for (k = 1; k <= n; k++) {
                    tok = part[k]
                    rep = 0
                    if (substr(tok, length(tok)) == "!") { rep = 1; tok = substr(tok, 1, length(tok) - 1) }
                    if (tok !~ ("^" host "-[1-9]$")) fail("row " FNR ": invalid " host " lane: " part[k])
                    if (used[$1, host, tok]++) fail("row " FNR ": " $1 " names lane " tok " twice")
                    if (k > 1) dups = (dups == "-" ? tok : dups "," tok)
                    else if (rep) fail("row " FNR ": " $1 " marks its owning lane as a repeat")
                    else owns[host, tok] = 1
                    # `LANE!`: the lane requests the gate itself instead of
                    # reaching it through the needs of a gate it owns, for a
                    # proof that must run on every runner of the host.
                    if (rep) repeat[host, $1] = (repeat[host, $1] == "" ? tok : repeat[host, $1] "," tok)
                    if (!((host, tok) in lane)) { lane[host, tok] = 1; lanes[host]++ }
                }
                owner[host, $1] = part[1]
                dup[host, $1] = dups
            }
        }
        END {
            if (bad) exit 1
            for (h = 1; h <= 2; h++) {
                host = (h == 1 ? "linux" : "windows")
                if (lanes[host] > max) fail("more than " max " " host " lanes")
                for (key in lane) {
                    split(key, part, SUBSEP)
                    if (part[1] == host && !owns[host, part[2]]) fail("lane " part[2] " owns no gate")
                }
                for (k = 1; k <= rows[host]; k++) {
                    id = order[host, k]
                    if (!seen[id]) fail("unassigned gate: " id)
                    print host "\t" id "\t" owner[host, id] "\t" dup[host, id] "\t" label[host, id] "\t" (repeat[host, id] == "" ? "-" : repeat[host, id])
                }
            }
        }' "$LANE_WORK/linux.inv" "$LANE_WORK/windows.inv" "$LANE_WORK/gates-full.tsv" > "$LANE_WORK/cells.tsv" || exit 1
    : > "$LANE_WORK/lanes.tsv"
    for _lc_host in linux windows; do
        for _lc_lane in $(awk -F '\t' -v h="$_lc_host" '$1 == h { print $3 }' "$LANE_WORK/cells.tsv" | sort -u); do
            _lc_owned=$(awk -F '\t' -v h="$_lc_host" -v l="$_lc_lane" '$1 == h && $3 == l { print $2 }' "$LANE_WORK/cells.tsv" | paste -sd, -)
            _lc_repeat=$(awk -F '\t' -v h="$_lc_host" -v l="$_lc_lane" '$1 == h && index("," $6 ",", "," l ",") { print $2 }' "$LANE_WORK/cells.tsv" | paste -sd, -)
            _lc_requested=$(printf '%s\n%s\n' "$_lc_owned" "$_lc_repeat" | tr ',' '\n' | grep -v '^$' | LC_ALL=C sort -u | paste -sd, -)
            lane_closure "$_lc_host" "$_lc_requested" > "$LANE_WORK/planned"
            awk -F '\t' -v h="$_lc_host" -v l="$_lc_lane" '$1 == h && $3 != l && index("," $4 ",", "," l ",") { print $2 }' \
                "$LANE_WORK/cells.tsv" | LC_ALL=C sort > "$LANE_WORK/declared"
            printf '%s\n' "$_lc_owned" | tr ',' '\n' | LC_ALL=C sort > "$LANE_WORK/owned-sorted"
            LC_ALL=C sort "$LANE_WORK/planned" | LC_ALL=C comm -23 - "$LANE_WORK/owned-sorted" > "$LANE_WORK/needed"
            if ! cmp -s "$LANE_WORK/declared" "$LANE_WORK/needed"; then
                echo "ci-gates.d: lane $_lc_lane runs exactly these unowned needs; declare them as +$_lc_lane:" >&2
                sed 's/^/  /' "$LANE_WORK/needed" >&2
                echo "ci-gates.d: lane $_lc_lane declares:" >&2
                sed 's/^/  /' "$LANE_WORK/declared" >&2
                exit 1
            fi
            printf '%s\t%s\t%s\t%s\t%s\n' "$_lc_host" "$_lc_lane" "$_lc_owned" "$(paste -sd, - < "$LANE_WORK/planned")" "$_lc_requested" >> "$LANE_WORK/lanes.tsv"
        done
    done
    # The self_compile ledger attributes a merge to the job that ran the
    # measurement and uploaded its artifact (scripts/lib-self-compile.sh).
    _lc_sc_lane=$(awk -F '\t' -v id="$SELF_COMPILE" '$1 == "linux" && $2 == id { print $3 }' "$LANE_WORK/cells.tsv")
    if [ -n "$_lc_sc_lane" ]; then
        _lc_sc_job=$(. "$ROOT/scripts/lib-self-compile.sh" && printf '%s\n' "$SC_CI_JOB_NAME")
        [ "$_lc_sc_job" = "CI lane $_lc_sc_lane" ] ||
            lane_fail "$SELF_COMPILE runs in CI lane $_lc_sc_lane, but SC_CI_JOB_NAME names '$_lc_sc_job'"
    fi
}

# Both jobs use the tested merge and its first parent from a depth-2 checkout.
# Keep the validated full assignment when the PR diff cannot be read or
# includes a path without required coverage in the affected map.
lane_scope() {
    [ "${GITHUB_EVENT_NAME:-}" = pull_request ] || return 0
    _scope_base=$(git rev-parse --verify HEAD^1 2>/dev/null) || return 0
    git -c core.quotePath=true diff --no-relative --no-ext-diff --no-textconv \
        --name-only --no-renames "$_scope_base" HEAD -- > "$LANE_WORK/changed" || return 0
    # Only independent, source-free self-tests can be omitted. Retain gates
    # that participate in the dependency graph so the closure stays valid.
    if ! awk -F '\t' '
        { sub(/\r$/, "") }
        FILENAME == ARGV[1] {
            if ($12 == "-" && $1 ~ /-self-tests?$/) meta[$1] = 1
            if ($6 != "-") needed[$1] = 1
            if ($5 != "-") {
                needed[$1] = 1
                n = split($5, ids, ",")
                for (i = 1; i <= n; i++) {
                    sub(/@.*/, "", ids[i])
                    needed[ids[i]] = 1
                }
            }
            next
        }
        FILENAME == ARGV[2] {
            if ($1 == "@always") next
            pattern = "^" $1 "$"
            gsub(/\./, "\\.", pattern)
            gsub(/\*/, ".*", pattern)
            if ($2 != "-") covered[pattern] = 1
            n = split($2 "," $3, ids, ",")
            for (i = 1; i <= n; i++) {
                if (ids[i] == "*" || ids[i] in meta) {
                    patterns[pattern] = 1
                    break
                }
            }
            next
        }
        /^"|^(scripts|\.github|perf)\// { full = 1; exit }
        {
            if ($0 == "") next
            for (pattern in patterns) if ($0 ~ pattern) { full = 1; exit }
            for (pattern in covered) if ($0 ~ pattern) next
            full = 1
            exit
        }
        END { if (!full) for (id in meta) if (!(id in needed)) print id }
    ' "$LANE_WORK/gates-full.tsv" "$LANE_WORK/affected-paths.tsv" "$LANE_WORK/changed" > "$LANE_WORK/skip"; then
        return 0
    fi
    [ -s "$LANE_WORK/skip" ] || return 0

    if ! awk -F '\t' -v OFS='\t' '
        FILENAME == ARGV[1] { skip[$1] = 1; next }
        {
            for (col = 3; col <= 5; col++) {
                n = split($col, ids, ",")
                kept = ""
                for (i = 1; i <= n; i++)
                    if (!(ids[i] in skip)) kept = (kept == "" ? ids[i] : kept "," ids[i])
                if (kept == "") exit 1
                $col = kept
            }
            print
        }
    ' "$LANE_WORK/skip" "$LANE_WORK/lanes.tsv" > "$LANE_WORK/scoped-lanes.tsv"; then
        return 0
    fi
    awk -F '\t' 'FILENAME == ARGV[1] { skip[$1] = 1; next } !($2 in skip)' \
        "$LANE_WORK/skip" "$LANE_WORK/cells.tsv" > "$LANE_WORK/scoped-cells.tsv"
    mv "$LANE_WORK/scoped-lanes.tsv" "$LANE_WORK/lanes.tsv"
    mv "$LANE_WORK/scoped-cells.tsv" "$LANE_WORK/cells.tsv"
}

lane_host() {
    case "$1" in
        linux-[1-9]) printf 'linux\n' ;;
        windows-[1-9]) printf 'windows\n' ;;
        *) lane_fail "invalid lane: $1" ;;
    esac
}

lane_field() {
    awk -F '\t' -v l="$1" -v f="$2" '$2 == l { print $f; found = 1 } END { exit found ? 0 : 1 }' "$LANE_WORK/lanes.tsv" ||
        lane_fail "scripts/ci-gates.d assigns no gate to lane $1"
}

lane_setup() {
    _ls_host=$(lane_host "$1")
    lane_check
    lane_scope
    _ls_owned=$(lane_field "$1" 5)
    _ls_planned=$(lane_field "$1" 4)
    _ls_tools=0
    for _ls_gate in $(awk -F '\t' -v h="$_ls_host" '!/^#/ && $1 == "valgrind" && ($2 == "all" || $2 == h) { print $3 }' \
        "$ROOT/scripts/ci-host-tools.tsv" | tr ',' ' '); do
        case ",$_ls_planned," in *",$_ls_gate,"*) _ls_tools=1 ;; esac
    done
    _ls_debug_tools=0
    for _ls_gate in $(awk -F '\t' -v h="$_ls_host" '!/^#/ && ($1 == "GDB" || $1 == "DWARF verification tools") && ($2 == "all" || $2 == h) { print $3 }' \
        "$ROOT/scripts/ci-host-tools.tsv" | tr ',' ' '); do
        case ",$_ls_planned," in *",$_ls_gate,"*) _ls_debug_tools=1 ;; esac
    done
    _ls_sde_tools=0
    case ",$_ls_planned," in
        *,stage2-sde-fallback-*) _ls_sde_tools=1 ;;
    esac
    _ls_self_compile=0
    case ",$_ls_planned," in *",$SELF_COMPILE,"*) _ls_self_compile=1 ;; esac
    # The catalog reservation covers the measured four-worker pool.
    _ls_workers=
    case ",$_ls_planned," in
        *",$BUILD_INVARIANCE,"*) _ls_workers=4 ;;
    esac
    printf 'lane=%s\ngates=%s\ninstruction_tools=%s\ndebug_tools=%s\nsde_tools=%s\nself_compile=%s\nbuild_invariance_workers=%s\n' \
        "$1" "$_ls_owned" "$_ls_tools" "$_ls_debug_tools" "$_ls_sde_tools" "$_ls_self_compile" "$_ls_workers"
}

# fetch-api retries; CI_LANE_API_ATTEMPTS, CI_LANE_API_RETRY_DELAYS and
# CI_LANE_API_MAX_RETRY_AFTER are overridable so tests never sleep.
LANE_API_ATTEMPTS=${CI_LANE_API_ATTEMPTS:-5}
LANE_API_RETRY_DELAYS=${CI_LANE_API_RETRY_DELAYS:-2 4 8 16}
LANE_API_MAX_RETRY_AFTER=${CI_LANE_API_MAX_RETRY_AFTER:-60}

lane_api_retryable() {
    _lar_err=$1 _lar_out=$2
    if grep -Eq '^gh: (.* \(HTTP 429\)|HTTP 429)$' "$_lar_err"; then
        return 0
    fi
    if grep -Eq '^gh: (.* \(HTTP 403\)|HTTP 403)$' "$_lar_err"; then
        if grep -Eiq \
            'secondary rate limit|rate limit exceeded|api rate limit|abuse detection|retry-after:|x-ratelimit-remaining:[[:space:]]*0|too many requests|try again later|please wait a few minutes|temporarily unavailable' \
            "$_lar_err" "$_lar_out" 2>/dev/null; then
            return 0
        fi
        return 1
    fi
    if grep -Eq '^gh: (.* \(HTTP 408\)|HTTP 408)$' "$_lar_err"; then
        return 0
    fi
    if grep -Eq '^gh: (.* \(HTTP 4[0-9]{2}\)|HTTP 4[0-9]{2})$' "$_lar_err"; then
        return 1
    fi
    _lar_transport='connection reset by peer|connection refused|i/o timeout|TLS handshake timeout|timeout awaiting response headers|context deadline exceeded|temporary failure in name resolution'
    grep -Eq \
        -e '^gh: (.* \(HTTP 5[0-9]{2}\)|HTTP 5[0-9]{2})$' \
        -e '^(gh: )?(Get|Post|Patch|Delete) "https?://[^"]+": (EOF$|unexpected EOF$|.*('"$_lar_transport"'))' \
        "$_lar_err"
}

# lane_api_retry_after ERR OUT: the bounded Retry-After seconds, or nothing.
lane_api_retry_after() {
    _lara_raw=$(awk '
        {
            line = $0
            sub(/\r$/, "", line)
            lower = tolower(line)
            if (lower ~ /^[[:space:]]*retry-after[[:space:]]*:/) {
                sub(/^[^:]*:[[:space:]]*/, "", line)
                sub(/[[:space:]]+$/, "", line)
                value = line
            }
        }
        END { if (value != "") print value }
    ' "$1" "$2" 2>/dev/null || true)
    [ -n "$_lara_raw" ] || return 0
    case "$_lara_raw" in
        *[!0-9]*)
            _lara_target=$(date -u -d "$_lara_raw" +%s 2>/dev/null || true)
            _lara_now=$(date -u +%s 2>/dev/null || true)
            case "$_lara_target:$_lara_now" in '' | :* | *:) return 0 ;; esac
            case "$_lara_target$_lara_now" in *[!0-9]*) return 0 ;; esac
            _lara_raw=$((_lara_target - _lara_now))
            ;;
    esac
    case "$_lara_raw" in '' | *[!0-9]*) return 0 ;; esac
    [ "$_lara_raw" -gt 0 ] || return 0
    if [ "$_lara_raw" -gt "$LANE_API_MAX_RETRY_AFTER" ]; then
        printf '%s\n' "$LANE_API_MAX_RETRY_AFTER"
    else
        printf '%s\n' "$_lara_raw"
    fi
}

lane_api_delay() {
    _lad_index=0 _lad_delay=0
    for _lad_value in $LANE_API_RETRY_DELAYS; do
        _lad_index=$((_lad_index + 1))
        _lad_delay=$_lad_value
        [ "$_lad_index" -lt "$1" ] || break
    done
    case "$_lad_delay" in '' | *[!0-9]*) lane_fail "invalid CI_LANE_API_RETRY_DELAYS: $LANE_API_RETRY_DELAYS" ;; esac
    printf '%s\n' "$_lad_delay"
}

lane_fetch_api() {
    [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage
    _lfa_endpoint=$1 _lfa_out=$2 _lfa_filter=${3:-.}
    case "$LANE_API_ATTEMPTS" in '' | *[!0-9]* | 0*) lane_fail "invalid CI_LANE_API_ATTEMPTS: $LANE_API_ATTEMPTS" ;; esac
    _lfa_dir=$(dirname "$_lfa_out")
    [ -d "$_lfa_dir" ] || lane_fail "fetch-api output directory does not exist: $_lfa_dir"
    _lfa_tmp=$_lfa_out.tmp.$$
    _lfa_attempt=1
    while :; do
        _lfa_body=$LANE_WORK/fetch-api.body
        _lfa_err=$LANE_WORK/fetch-api.err
        if gh api --paginate --slurp -H 'Accept: application/vnd.github+json' "$_lfa_endpoint" \
            > "$_lfa_body" 2> "$_lfa_err"; then
            if jq -e "$_lfa_filter" "$_lfa_body" > "$_lfa_tmp"; then
                mv "$_lfa_tmp" "$_lfa_out"
                return 0
            fi
            echo "[ci-lane] gh api $_lfa_endpoint returned no JSON document for the filter" >&2
            rm -f "$_lfa_tmp"
            return 1
        fi
        echo "[ci-lane] gh api $_lfa_endpoint failed (attempt $_lfa_attempt/$LANE_API_ATTEMPTS)" >&2
        if [ -s "$_lfa_err" ]; then
            tail -n 20 "$_lfa_err" | sed 's/^/[ci-lane]   /' >&2
        fi
        if ! lane_api_retryable "$_lfa_err" "$_lfa_body"; then
            rm -f "$_lfa_tmp"
            return 1
        fi
        [ "$_lfa_attempt" -lt "$LANE_API_ATTEMPTS" ] || { rm -f "$_lfa_tmp"; return 1; }
        _lfa_wait=$(lane_api_delay "$_lfa_attempt")
        _lfa_hint=$(lane_api_retry_after "$_lfa_err" "$_lfa_body")
        case "$_lfa_hint" in '' | *[!0-9]*) ;; *) [ "$_lfa_hint" -le "$_lfa_wait" ] || _lfa_wait=$_lfa_hint ;; esac
        echo "[ci-lane] waiting ${_lfa_wait}s before retrying gh api $_lfa_endpoint" >&2
        sleep "$_lfa_wait"
        _lfa_attempt=$((_lfa_attempt + 1))
    done
}

# The latest executed instance of a job: a "Re-run failed jobs" copy keeps
# the original start, completion and runner (scripts/lib-self-compile.sh).
LANE_JQ_EXECUTED='def executed(j):
    if (j|length) > 1 and j[-1].started_at != null and j[-1].started_at == j[-2].started_at and
       j[-1].completed_at == j[-2].completed_at and j[-1].runner_name == j[-2].runner_name
    then executed(j[:-1]) else j[-1] end;'

lane_aggregate() {
    [ "$#" -eq 6 ] || usage
    _la_host=$1 _la_downloads=$2 _la_jobs=$3 _la_artifacts=$4 _la_digests=$5 _la_out=$6
    case "$_la_host" in linux | windows) ;; *) lane_fail "invalid host: $_la_host" ;; esac
    [ "${GITHUB_ACTIONS:-}" = true ] || lane_fail 'aggregate runs only in GitHub Actions'
    case "${GITHUB_RUN_ID:-}:${GITHUB_RUN_ATTEMPT:-}" in
        *[!0-9:]* | :* | *:) lane_fail 'run id/attempt missing' ;;
    esac
    lane_check
    lane_scope
    mkdir -p "$_la_out"
    _la_lanes=$(awk -F '\t' -v h="$_la_host" '$1 == h { print $2 }' "$LANE_WORK/lanes.tsv")
    [ -n "$_la_lanes" ] || lane_fail "no $_la_host lanes"
    _la_parity_label=$(awk -F '\t' -v h="$_la_host" '$1 == h && $2 == "bootstrap-fixpoint" && $3 == h "-1" {print $5}' "$LANE_WORK/cells.tsv")
    [ -n "$_la_parity_label" ] || lane_fail "$_la_host-1 must own embedded parity"
    _la_bootstrap_label=$(awk -F '\t' -v h="$_la_host" '$1 == h && $2 == "bootstrap-compiler" {print $5; exit}' "$LANE_WORK/cells.tsv")
    [ -n "$_la_bootstrap_label" ] || lane_fail "no $_la_host bootstrap-compiler gate"
    : > "$LANE_WORK/proof-lanes.jsonl"
    : > "$LANE_WORK/timing-args"
    for _la_lane in $_la_lanes; do
        _la_job="CI lane $_la_lane"
        _la_state=$(jq -r --arg n "$_la_job" --argjson run "$GITHUB_RUN_ID" "$LANE_JQ_EXECUTED"'
            [.jobs[] | select(.name == $n and .run_id == $run)] | sort_by(.run_attempt)
            | if length == 0 or ([.[].run_attempt] | unique | length) != length then empty
              else executed(.) | [(.run_attempt | tostring), .status, (.conclusion // "")] | @tsv end' "$_la_jobs" | tr -d '\r')
        [ -n "$_la_state" ] || lane_fail "$_la_job has no single instance per attempt in this run"
        _la_attempt=$(printf '%s\n' "$_la_state" | cut -f 1)
        _la_status=$(printf '%s\n' "$_la_state" | cut -f 2-3)
        [ "$_la_status" = "completed${TAB}success" ] || { [ "$_la_status" = "in_progress$TAB" ] && [ "$_la_attempt" = "$GITHUB_RUN_ATTEMPT" ]; } ||
            lane_fail "$_la_job did not succeed in attempt $_la_attempt: $(printf '%s' "$_la_state" | cut -f 2-3 | tr '\t' ' ')"
        [ "$_la_attempt" -le "$GITHUB_RUN_ATTEMPT" ] || lane_fail "$_la_job attempt $_la_attempt is later than this run attempt"
        _la_name=ci-stage-envelope-$_la_lane-r$GITHUB_RUN_ID-a$_la_attempt
        _la_bundle=$_la_downloads/$_la_name
        [ -d "$_la_bundle" ] || lane_fail "missing envelope $_la_name for the attempt that executed $_la_job"
        _la_digest=$(awk -F '\t' -v l="$_la_lane" '$1 == l { print $2 }' "$_la_digests")
        "$ROOT/scripts/ci-compiler-artifact.sh" verify "$ROOT" "$_la_bundle" "$_la_host" "$_la_digest" \
            "$_la_jobs" "$_la_artifacts" "$_la_lane" "$_la_attempt" > "$_la_out/readback-$_la_lane.json" ||
            lane_fail "envelope readback failed for $_la_job attempt $_la_attempt"
        # The receipt must be this lane's assignment and its needs closure.
        lane_field "$_la_lane" 3 | tr ',' '\n' | LC_ALL=C sort > "$LANE_WORK/owned-$_la_lane"
        lane_field "$_la_lane" 4 | tr ',' '\n' > "$LANE_WORK/planned-$_la_lane"
        lane_field "$_la_lane" 5 | tr ',' '\n' | LC_ALL=C sort > "$LANE_WORK/requested-$_la_lane"
        cmp -s "$LANE_WORK/requested-$_la_lane" "$_la_bundle/lane/requested.txt" ||
            lane_fail "$_la_job requested gates other than the ones scripts/ci-gates.d assigns it"
        cmp -s "$LANE_WORK/planned-$_la_lane" "$_la_bundle/lane/plan.txt" ||
            lane_fail "$_la_job planned gates other than its assignment's needs closure"
        printf '%s\t%s\t%s\n' "$_la_lane" "$LANE_WORK/planned-$_la_lane" "$_la_bundle/lane/timing.tsv" >> "$LANE_WORK/timing-args"
        _la_role=$_la_bundle/roles/bootstrap-converged/manifest.json
        [ -f "$_la_role" ] || lane_fail "missing bootstrap proof for $_la_lane"
        _la_bootstrap=$(jq -c '.proof | {seed, parity_mode, stage2_sha256: .stage3_disk_record.producer_sha256, stage3_asm: .["stage3.s"]}' "$_la_role")
        if [ "$_la_lane" = "$_la_host-1" ]; then
            awk -F '\t' -v label="$_la_parity_label" -v host="$_la_host" '
                $1 == label && $2 == "stage2" && $3 == "parity" { count++; if (NF != 6 || $4 !~ /^[0-9]+$/ || $5 != "0" || $6 != host) exit 1 }
                END { if (count != 1) exit 1 }' "$_la_bundle/lane/timing.tsv" ||
                lane_fail "missing successful embedded parity receipt for $_la_lane"
        fi
        # A lane that consumed its sibling's set proved it on its own runner.
        if [ "$(cut -f 1 "$_la_bundle/lane/transport.tsv")" = transported ]; then
            awk -F '\t' -v label="$_la_bootstrap_label" -v host="$_la_host" '
                $1 == label && $2 == "stage3" && $3 == "transported-proof" { count++; if (NF != 6 || $4 !~ /^[0-9]+$/ || $5 != "0" || $6 != host) exit 1 }
                END { if (count != 1) exit 1 }' "$_la_bundle/lane/timing.tsv" ||
                lane_fail "missing successful transported bootstrap proof receipt for $_la_lane"
        fi
        jq -cn --arg lane "$_la_lane" --arg job "$_la_job" --argjson attempt "$_la_attempt" --arg digest "$_la_digest" \
            --argjson bootstrap "$_la_bootstrap" --rawfile owned "$LANE_WORK/owned-$_la_lane" --rawfile planned "$LANE_WORK/planned-$_la_lane" \
            --rawfile handoffs "$_la_bundle/lane/handoffs.tsv" --rawfile checkout "$_la_bundle/lane/checkout.txt" \
            --rawfile transport "$_la_bundle/lane/transport.tsv" --slurpfile toolchain "$_la_bundle/toolchain.json" '
            ($owned | split("\n") | map(select(length > 0))) as $o |
            ($planned | split("\n") | map(select(length > 0))) as $p |
            ($transport | rtrimstr("\n") | split("\t")) as $t |
            {lane: $lane, job: $job, attempt: $attempt, bundle_sha256: $digest, seed: $bootstrap.seed, bootstrap_parity: ($bootstrap|del(.seed)), checkout: ($checkout | rtrimstr("\n")),
             toolchain: $toolchain[0], transport: {role: $t[0], sibling: $t[1], set_sha256: $t[2]},
             owned: ($o | length), planned: ($p | length), duplicates: ($p - $o),
             handoffs: ($handoffs | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: {sha256: .[1]}}) | from_entries)}' \
            >> "$LANE_WORK/proof-lanes.jsonl"
    done
    # Every host gate passed in its owning lane: the readback proved each
    # receipt passes exactly its plan, and the plans cover the owners.
    awk -F '\t' -v h="$_la_host" '$1 == h { print $2 "\t" $3 "\t" $5 }' "$LANE_WORK/cells.tsv" > "$LANE_WORK/gates.tsv"
    while IFS=$TAB read -r _la_id _la_owner _la_label; do
        grep -qxF "$_la_id" "$LANE_WORK/planned-$_la_owner" 2>/dev/null ||
            lane_fail "$_la_id is not in the receipt of its owning lane $_la_owner"
    done < "$LANE_WORK/gates.tsv"
    jq -s '.' "$LANE_WORK/proof-lanes.jsonl" > "$LANE_WORK/proof-lanes.json"
    jq -e --arg host "$_la_host" '
        sort_by(.lane) |
        (map(.lane) == [$host+"-1",$host+"-2"]) and
        (map(.bootstrap_parity.parity_mode) == ["full","sibling"])' "$LANE_WORK/proof-lanes.json" >/dev/null ||
        lane_fail "embedded parity lane or sibling proof missing for $_la_host"
    # The converged compiler embeds its checkout path, so a host's lanes must
    # share one; a different path fails here rather than being masked.
    jq -e '[.[].checkout] | unique | length == 1' "$LANE_WORK/proof-lanes.json" > /dev/null || {
        jq -r '.[] | "[ci-lane]   \(.lane): checkout \(.checkout)"' "$LANE_WORK/proof-lanes.json" >&2
        lane_fail "checkout paths differ between $_la_host lanes; lanes on one host must share the workspace path"
    }
    # One converged compiler across lanes, whatever their seeds; a mismatch
    # is a determinism defect, never a reason to retry.
    jq -e '[.[] | select(.handoffs.converged) | .handoffs.converged.sha256] | length >= 1 and (unique | length) == 1' \
        "$LANE_WORK/proof-lanes.json" > /dev/null || {
        jq -r '.[] | "[ci-lane]   \(.lane): converged \(.handoffs.converged.sha256 // "none") seed \(.seed.sha256 // "none") toolchain \(.toolchain | tojson)"' \
            "$LANE_WORK/proof-lanes.json" >&2
        if jq -e '[.[].toolchain] | unique | length > 1' "$LANE_WORK/proof-lanes.json" > /dev/null; then
            lane_fail "stage2 identity differs between $_la_host lanes, which ran different native toolchains (runner image skew)"
        fi
        lane_fail "stage2 identity differs between $_la_host lanes: a determinism defect (do not re-run it away)"
    }
    # In a stage4 fallback the parity producer is still stage2, which is
    # distinct from the selected converged compiler checked above.
    jq -e '(map(.bootstrap_parity.stage2_sha256)|unique|length)==1 and
        (map(.bootstrap_parity.stage3_asm)|unique|length)==1' "$LANE_WORK/proof-lanes.json" >/dev/null ||
        lane_fail "stage2 producer or stage3.s differs between $_la_host lanes"
    # A consumed bootstrap set is the one its producing sibling sealed as
    # exported, in every attempt: the set digest names the set's contents
    # (stage1, the sysroot, the stage2 embedded stdlib and the fixpoint), so
    # nothing the consumer restored is left unbound. The checks above already
    # matched both lanes' stage2 producer, stage3.s and converged compiler. A
    # sibling that failed after exporting and "Re-run failed jobs" executed
    # again sealed a new export, whose stage1 differs whenever the stage0 seed
    # moved between the attempts. The consumer's set is then bound either to
    # that new export, when its contents are the same, or to the export the
    # sibling sealed in the consumer's own attempt (lane_bind_attempt_export);
    # otherwise the consumer must be re-run too.
    jq -e '[.[] | select(.transport.role == "transported")] | length <= 1' "$LANE_WORK/proof-lanes.json" > /dev/null ||
        lane_fail "both $_la_host lanes consumed a transported bootstrap; one must bootstrap"
    jq -r '. as $lanes | .[] | select(.transport.role == "transported") | . as $c |
        [$lanes[] | select(.lane == $c.transport.sibling)] | select(length == 1) | .[0] |
        select(.attempt > $c.attempt and (.transport | .role != "exported" or .sibling != $c.lane or .set_sha256 != $c.transport.set_sha256)) |
        [$c.lane, .lane, ($c.attempt | tostring), $c.transport.set_sha256, $c.bootstrap_parity.stage3_asm.sha256, ($c.handoffs.converged.sha256 // "")] | @tsv' \
        "$LANE_WORK/proof-lanes.json" | tr -d '\r' > "$LANE_WORK/attempt-exports.tsv"
    while IFS=$TAB read -r _la_consumer _la_sibling _la_bound_attempt _la_set _la_asm _la_conv; do
        lane_bind_attempt_export "$_la_jobs" "$_la_artifacts" "$_la_sibling" "$_la_bound_attempt" "$_la_set" "$_la_asm" "$_la_conv" || continue
        jq --arg lane "$_la_consumer" --argjson attempt "$_la_bound_attempt" --arg name "$(lane_attempt_export_name "$_la_sibling" "$_la_bound_attempt")" '
            map(if .lane == $lane then .transport.bound_export = {attempt: $attempt, artifact: $name} else . end)' \
            "$LANE_WORK/proof-lanes.json" > "$LANE_WORK/proof-lanes.bound" && mv "$LANE_WORK/proof-lanes.bound" "$LANE_WORK/proof-lanes.json"
    done < "$LANE_WORK/attempt-exports.tsv"
    jq -e '. as $lanes | all(.[] | select(.transport.role == "transported");
        . as $c | [$lanes[] | select(.lane == $c.transport.sibling)] | length == 1 and
        ((.[0].transport | .role == "exported" and .sibling == $c.lane and .set_sha256 == $c.transport.set_sha256) or
         ($c.transport.bound_export.attempt == $c.attempt and .[0].attempt > $c.attempt)))' \
        "$LANE_WORK/proof-lanes.json" > /dev/null || {
        jq -r '.[] | "[ci-lane]   \(.lane): bootstrap \(.transport.role) \(.transport.set_sha256)"' "$LANE_WORK/proof-lanes.json" >&2
        lane_fail "a $_la_host lane consumed a bootstrap set its sibling did not seal as exported"
    }
    jq -e '[.[] | select(.handoffs["compile-profile"]) | .handoffs["compile-profile"].sha256] | (unique | length) <= 1' \
        "$LANE_WORK/proof-lanes.json" > /dev/null ||
        lane_fail "compile-profile compiler identity differs between $_la_host lanes"
    lane_merge_timing "$_la_host" "$LANE_WORK/gates.tsv" "$LANE_WORK/timing-args" > "$_la_out/$_la_host.tsv"
    jq -n --arg host "$_la_host" --arg run "$GITHUB_RUN_ID" --argjson attempt "$GITHUB_RUN_ATTEMPT" \
        --arg commit "$(git rev-parse HEAD)" --arg tree "$(git rev-parse 'HEAD^{tree}')" \
        --arg head "$(jq -r .pull_request.head.sha "$GITHUB_EVENT_PATH")" --argjson gates "$(awk 'END { print NR }' "$LANE_WORK/gates.tsv")" \
        --slurpfile lanes "$LANE_WORK/proof-lanes.json" '
        {schema: "typelisp-ci-lane-coverage/1", host: $host, run_id: $run, attempt: $attempt, commit: $commit, tree: $tree, head: $head,
         gates: $gates, lanes: $lanes[0], checkout: $lanes[0][0].checkout, stage2_sha256: ($lanes[0] | map(select(.handoffs.converged)) | .[0].handoffs.converged.sha256),
         seeds: ($lanes[0] | map(.seed.sha256 // empty) | unique), status: "pass"}' > "$_la_out/coverage.json"
    echo "[ci-lane] $_la_host: $(awk 'END { print NR }' "$LANE_WORK/gates.tsv") gates passed in their owning lanes ($(printf '%s ' $_la_lanes)); one converged compiler"
    jq -r '.[] | select(.transport.role == "transported") | "[ci-lane] \(.lane) consumed \(.transport.sibling)'"'"'s bootstrap set \(.transport.set_sha256) and reproduced stage3.s and the converged compiler on its own runner"' \
        "$LANE_WORK/proof-lanes.json"
}

lane_finish() {
    [ "$#" -eq 2 ] || usage
    _lf_host=$1 _lf_out=$2 _lf_env=$LANE_WORK/envelopes _lf_try=1
    mkdir -p "$_lf_out" "$_lf_env"
    while :; do
        lane_fetch_api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs?filter=all&per_page=100" "$_lf_out/jobs.json" '{jobs: [.[].jobs[]]}'
        lane_fetch_api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?per_page=100" "$_lf_out/artifacts.json" '{artifacts: [.[].artifacts[]]}'
        # Each host lane's executed instance and that attempt's envelope.
        jq -r --arg p "CI lane $_lf_host-" --argjson run "$GITHUB_RUN_ID" --slurpfile arts "$_lf_out/artifacts.json" "$LANE_JQ_EXECUTED"'
            [.jobs[] | select(.run_id == $run and (.name | startswith($p)))] | group_by(.name)[] | sort_by(.run_attempt) | executed(.) |
            (.name | ltrimstr("CI lane ")) as $l | "ci-stage-envelope-\($l)-r\($run)-a\(.run_attempt)" as $n |
            [$arts[0].artifacts[] | select(.name == $n and .expired == false)] as $a |
            [$l, .run_attempt, .status, $n, (if ($a | length) == 1 then $a[0].id, $a[0].digest else "-", "-" end)] | @tsv' \
            "$_lf_out/jobs.json" | tr -d '\r' > "$_lf_out/lanes.tsv"
        awk -F '\t' -v a="$GITHUB_RUN_ATTEMPT" '$3 != "completed" && ($2 != a || $5 == "-") { print "[ci-lane] " $1 " is still running"; n++ }
            END { exit n ? 0 : 1 }' "$_lf_out/lanes.tsv" >&2 || break
        # A lane uploads before it lists; one more look covers listing lag.
        [ "$_lf_try" -eq 1 ] || { echo "[ci-lane] the last $_lf_host lane to finish aggregates" >&2; echo ready=0; return 0; }
        _lf_try=2
        sleep 30
    done
    echo ready=1
    # The aggregate reads this checkout as the reference bytes, so it must be
    # the tree the run checked out, not one its gates rewrote.
    git -C "$ROOT" diff --quiet HEAD -- src stdlib tests || lane_fail "tracked sources changed during the lane"
    . "$ROOT/scripts/lib-ci-bootstrap-transport.sh"
    : > "$_lf_out/digests.tsv"
    while IFS=$TAB read -r _lf_lane _lf_attempt _lf_status _lf_name _lf_id _lf_digest; do
        [ "$_lf_id" != - ] || continue
        _lf_dir=$_lf_env/$_lf_name
        mkdir -p "$_lf_dir"
        ci_bootstrap_transport_download "$_lf_id" "$_lf_dir" "$_lf_name" < /dev/null || lane_fail "could not download $_lf_name"
        [ "sha256:$(ci_bootstrap_transport_sha256 "$_lf_dir/set.zip")" = "$_lf_digest" ] ||
            lane_fail "$_lf_name differs from the archive its lane uploaded"
        rm -f "$_lf_dir/set.zip" "$_lf_dir/download.stderr" "$_lf_dir/unzip.stderr"
        printf '%s\t%s\n' "$_lf_lane" "$(ci_bootstrap_transport_sha256 "$_lf_dir/bundle.json")" >> "$_lf_out/digests.tsv"
    done < "$_lf_out/lanes.tsv"
    lane_aggregate "$_lf_host" "$_lf_env" "$_lf_out/jobs.json" "$_lf_out/artifacts.json" "$_lf_out/digests.tsv" "$_lf_out/proof" >&2
}

lane_attempt_export_name() {
    printf 'ci-bootstrap-%s-r%s-a%s\n' "$1" "$GITHUB_RUN_ID" "$2"
}

# lane_bind_attempt_export JOBS ARTIFACTS SIBLING ATTEMPT SET STAGE3_ASM CONVERGED
#   True when SIBLING executed in run attempt ATTEMPT (not as a re-run copy),
#   uploaded exactly one live ci-bootstrap-SIBLING-rRUN-aATTEMPT during that
#   job, and that set, fetched alone, passes the consumer's own unpack checks
#   (its SHA256SUMS, file set, slim layout and this checkout's HEAD and tree)
#   with content digest SET and sealed stage3.s and converged-compiler digests
#   STAGE3_ASM and CONVERGED, the identities every lane of the host matched.
#   Prints the reason it binds nothing.
lane_bind_attempt_export() {
    . "$ROOT/scripts/lib-ci-local.sh"
    . "$ROOT/scripts/lib-ci-bootstrap-transport.sh"
    _lbe_name=$(lane_attempt_export_name "$3" "$4")
    _lbe_id=$(jq -rn --arg job "CI lane $3" --arg name "$_lbe_name" --argjson run "$GITHUB_RUN_ID" --argjson attempt "$4" \
        --slurpfile jobs "$1" --slurpfile arts "$2" "$LANE_JQ_EXECUTED"'
        ([$jobs[0].jobs[] | select(.name == $job and .run_id == $run and .run_attempt <= $attempt)] | sort_by(.run_attempt)) as $js |
        [$arts[0].artifacts[] | select(.name == $name and .expired == false)] as $as |
        if ($js | length) == 0 or ([$js[].run_attempt] | unique | length) != ($js | length) or ($as | length) != 1 then empty
        else executed($js) as $j | $as[0] as $a |
          if $j.run_attempt == $attempt and $j.started_at != null and $j.completed_at != null and
             $a.workflow_run.id == $run and $a.workflow_run.head_sha == $j.head_sha and
             ($a.created_at | fromdateiso8601) >= ($j.started_at | fromdateiso8601) and
             ($a.created_at | fromdateiso8601) <= ($j.completed_at | fromdateiso8601) and
             ($a.id | type) == "number"
          then $a.id else empty end end' | tr -d '\r')
    case "$_lbe_id" in
        '' | *[!0-9]*)
            echo "[ci-lane] $3 sealed no bootstrap set export $_lbe_name in an executed attempt-$4 job" >&2
            return 1 ;;
    esac
    _lbe_dir=$LANE_WORK/attempt-export-$3-a$4
    rm -rf "$_lbe_dir" && mkdir -p "$_lbe_dir/download" || return 1
    ci_bootstrap_transport_download "$_lbe_id" "$_lbe_dir/download" "$_lbe_name" || return 1
    _lbe_sha=$(ci_bootstrap_transport_unpack "$ROOT" "$_lbe_dir/download" "$_lbe_dir/set") || {
        echo "[ci-lane] $_lbe_name fails the bootstrap set checks" >&2
        return 1
    }
    [ "$_lbe_sha" = "$5" ] || {
        echo "[ci-lane] $_lbe_name holds set $_lbe_sha, not the consumed $5" >&2
        return 1
    }
    _lbe_sealed=$_lbe_dir/set/set/sealed-outputs.sha256
    [ "$(ci_bootstrap_transport_sealed_digest "$_lbe_sealed" bootstrap-fixpoint/stage3.s)" = "$6" ] &&
        [ "$(ci_bootstrap_transport_sealed_digest "$_lbe_sealed" "bootstrap-fixpoint/$(cat "$_lbe_dir/set/set/converged")")" = "$7" ] || {
        echo "[ci-lane] $_lbe_name sealed a stage3.s or converged compiler other than the host's lanes" >&2
        return 1
    }
    echo "[ci-lane] consumed set $5 is $3's attempt-$4 export $_lbe_name; $3 re-ran later"
}

# lane_merge_timing HOST GATES ARGS: the host's ci-timing rows in table order,
# each gate's rows from its owning lane, the lanes' ungated rows first and one
# complete-verification row (the slowest lane's partial-verification time).
lane_merge_timing() {
    _lm_host=$1 _lm_args=$3
    _lm_lanes=
    set -- "$2"
    while IFS=$TAB read -r _lm_lane _lm_plan _lm_timing; do
        _lm_lanes="$_lm_lanes $_lm_lane"
        set -- "$@" "$_lm_plan" "$_lm_timing"
    done < "$_lm_args"
    awk -F '\t' -v host="$_lm_host" -v lanes="$_lm_lanes" '
        function fail(message) {
            print "[ci-lane] timing: " message > "/dev/stderr"
            bad = 1
            exit 1
        }
        BEGIN { count = split(lanes, lane, " ") }
        { sub(/\r$/, "") }
        FNR == 1 { file++ }
        file == 1 { order[++gates] = $1; owner[$1] = $2; label_of[$1] = $3; next }
        file % 2 == 0 { l = lane[file / 2]; planned_id[l, label_of[$1]] = $1; next }
        {
            l = lane[(file - 1) / 2]
            if (FNR == 1) {
                if ($0 != "gate\tcase_or_chunk\tphase\telapsed_ms\texit\thost") fail(l " header changed")
                next
            }
            if (NF != 6 || $6 != host) fail(l " row is not a " host " timing row: " $0)
            if ($1 == "ungated") { ungated[++u] = $0; next }
            if ($1 == "CI verification") {
                if ($2 != "all" || $3 != "partial-verification" || $4 !~ /^[0-9]+$/ || (l in partial))
                    fail(l " has an unexpected verification row: " $0)
                partial[l] = $4
                next
            }
            if (!((l, $1) in planned_id)) fail(l " has rows of a gate it did not plan: " $1)
            id = planned_id[l, $1]
            if (owner[id] != l) next
            rows[id, ++n[id]] = $0
            if ($2 == "all" && $3 == "gate" && $5 == "0") passed[id] = 1
        }
        END {
            if (bad) exit 1
            for (k = 1; k <= count; k++) if (!(lane[k] in partial)) fail(lane[k] " has no partial-verification row")
            print "gate\tcase_or_chunk\tphase\telapsed_ms\texit\thost"
            for (k = 1; k <= u; k++) print ungated[k]
            for (g = 1; g <= gates; g++) {
                id = order[g]
                if (!passed[id]) fail(id " has no passing gate row in its owning lane " owner[id])
                for (k = 1; k <= n[id]; k++) print rows[id, k]
            }
            longest = 0
            for (k = 1; k <= count; k++) if (partial[lane[k]] + 0 > longest) longest = partial[lane[k]] + 0
            print "CI verification\tall\tcomplete-verification\t" longest "\t0\t" host
        }' "$@"
}

LANE_BACKGROUND=$ROOT/target/ci-verify-background
LANE_TRANSPORT=$ROOT/target/ci-bootstrap-transport

lane_verify_running() {
    [ ! -e "$LANE_BACKGROUND/status" ] && [ -s "$LANE_BACKGROUND/pid" ] &&
        kill -0 "$(cat "$LANE_BACKGROUND/pid")" 2> /dev/null
}

lane_verify_start() {
    rm -rf "$LANE_BACKGROUND" "$LANE_TRANSPORT"
    mkdir -p "$LANE_BACKGROUND"
    : > "$LANE_BACKGROUND/log"
    : > "$LANE_BACKGROUND/summary.md"
    # Step-scoped workflow files end with this step; later steps relay them.
    GITHUB_STEP_SUMMARY=$LANE_BACKGROUND/summary.md
    GITHUB_OUTPUT=$LANE_BACKGROUND/output
    LANE_BACKGROUND_RUN='"$0" "$@" > "$LANE_BACKGROUND/log" 2>&1 < /dev/null
printf "%s\n" "$?" > "$LANE_BACKGROUND/status.tmp"
mv "$LANE_BACKGROUND/status.tmp" "$LANE_BACKGROUND/status"'
    export GITHUB_STEP_SUMMARY GITHUB_OUTPUT LANE_BACKGROUND
    if command -v setsid > /dev/null 2>&1; then
        setsid sh -c "$LANE_BACKGROUND_RUN" "$ROOT/scripts/ci-verify.sh" "$@" > /dev/null 2>&1 < /dev/null &
    else
        sh -c "$LANE_BACKGROUND_RUN" "$ROOT/scripts/ci-verify.sh" "$@" > /dev/null 2>&1 < /dev/null &
    fi
    printf '%s\n' "$!" > "$LANE_BACKGROUND/pid"
    echo "[ci-lane] scripts/ci-verify.sh runs in the background (pid $!); \"Finish CI verification\" shows its log"
}

lane_verify_bootstrap_set() {
    while [ ! -e "$LANE_TRANSPORT/ready" ] && [ ! -e "$LANE_TRANSPORT/none" ] && lane_verify_running; do
        sleep 1
    done
    if [ -e "$LANE_TRANSPORT/ready" ] && [ -s "$LANE_TRANSPORT/export/bootstrap-set.tar" ]; then
        echo "[ci-lane] bootstrap set packed: $(cat "$LANE_TRANSPORT/export/bootstrap-set.sha256")" >&2
        echo ready=1
    else
        echo "[ci-lane] no bootstrap set to upload" >&2
        echo ready=0
    fi
}

# Print the log from byte offset _lvf_shown on.
lane_verify_show() {
    _lvf_size=$(wc -c < "$LANE_BACKGROUND/log" | tr -d ' ')
    if [ "$_lvf_size" -gt "$_lvf_shown" ]; then
        tail -c +"$((_lvf_shown + 1))" "$LANE_BACKGROUND/log" | head -c "$((_lvf_size - _lvf_shown))"
        _lvf_shown=$_lvf_size
    fi
}

lane_verify_finish() {
    [ -s "$LANE_BACKGROUND/pid" ] || lane_fail 'scripts/ci-verify.sh was never started'
    _lvf_shown=0
    while lane_verify_running; do
        lane_verify_show
        sleep 5
    done
    lane_verify_show
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -s "$LANE_BACKGROUND/summary.md" ]; then
        cat "$LANE_BACKGROUND/summary.md" >> "$GITHUB_STEP_SUMMARY"
    fi
    _lvf_status=$(cat "$LANE_BACKGROUND/status" 2> /dev/null) || _lvf_status=
    case "$_lvf_status" in
        '' | *[!0-9]*) lane_fail 'scripts/ci-verify.sh ended without an exit status' ;;
    esac
    exit "$_lvf_status"
}

lane_verify_stop() {
    lane_verify_running || return 0
    _lvs_pid=$(cat "$LANE_BACKGROUND/pid")
    echo "[ci-lane] stopping scripts/ci-verify.sh (pid $_lvs_pid) and its processes"
    if [ -r "/proc/$_lvs_pid/winpid" ]; then
        taskkill //F //T //PID "$(cat "/proc/$_lvs_pid/winpid")" || :
    else
        kill -TERM -- "-$_lvs_pid" 2> /dev/null || kill -TERM "$_lvs_pid" 2> /dev/null || :
        sleep 5
        kill -KILL -- "-$_lvs_pid" 2> /dev/null || :
    fi
}

case "${1:-}" in
    verify-start)
        shift
        [ "$#" -ge 1 ] || usage
        lane_verify_start "$@"
        ;;
    verify-bootstrap-set)
        [ "$#" -eq 1 ] || usage
        lane_verify_bootstrap_set
        ;;
    verify-finish)
        [ "$#" -eq 1 ] || usage
        lane_verify_finish
        ;;
    verify-stop)
        [ "$#" -eq 1 ] || usage
        lane_verify_stop
        ;;
    check)
        [ "$#" -eq 1 ] || usage
        lane_check
        echo "[ci-lane] scripts/ci-gates.d assigns every gate of both hosts to exactly one lane"
        ;;
    setup)
        [ "$#" -eq 2 ] || usage
        lane_setup "$2"
        ;;
    fetch-api)
        shift
        lane_fetch_api "$@"
        ;;
    aggregate)
        shift
        lane_aggregate "$@"
        ;;
    finish)
        shift
        lane_finish "$@"
        ;;
    *) usage ;;
esac
