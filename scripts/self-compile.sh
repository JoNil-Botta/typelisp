#!/usr/bin/env sh
set -eu

# self-compile.sh - the main-relative self_compile gate (#9307, D-C15-9307).
#
# self_compile/compile_cli_opt1 is the Cachegrind Ir of the fixpoint compiler
# compiling src/main.tl at opt1. Its absolute value depends on the host, so no
# checked row carries it. Instead:
#
#   measure    The `linux-self-compile-measurement` gate: measure the compiler
#              and write a record with the value and its full measurement
#              identity (argv, cwd, env, procedure hash, compiler hash and the
#              environment reuse key).
#   check      PR CI, after measurement: gate the PR's own cost
#              M(T) - M(B), T the tested merge and B its first parent, at
#              TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM (5000) less the
#              class-M bound (1000). That bound is headroom: a landing may
#              add interaction A up to it, so an undeclared PR within the PR
#              window lands inside the ledger's landed window unless main's
#              cost moved between its base and its parent. M(B) is B's main
#              reference after API-verified provenance and an identical
#              identity, or B measured in place on this runner.
#   reference  Main push workflow: publish this commit's gate record.
#   ledger     Main push workflow: compare the landed merge with its PR's
#              report, classify it, and carry the cumulative account forward.
#   fallback   Internal: measure a base commit in place (run from a copy).
#
# perf/README.md (`self_compile`) is the user-facing contract.

SC_TOOL_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=${TYPELISP_SELF_COMPILE_ROOT:-$(CDPATH= cd -- "$SC_TOOL_DIR/.." && pwd)}
cd "$ROOT"
. "$SC_TOOL_DIR/lib-self-compile.sh"

SC_WAIT_SECONDS=${TYPELISP_SELF_COMPILE_WAIT_SECONDS:-1800}
SC_POLL_SECONDS=${TYPELISP_SELF_COMPILE_POLL_SECONDS:-60}
SC_JOB_SETTLE_SECONDS=120
SC_API_ATTEMPTS=3
SC_RETRY_DELAY=${TYPELISP_SELF_COMPILE_RETRY_DELAY:-10}
SC_WALK_LIMIT=${TYPELISP_SELF_COMPILE_WALK_LIMIT:-200}
# A ledger run measures at most this many merges of the reviewed gap list, and
# starts none after this many seconds, so the 240-minute job always finishes;
# later runs measure the rest.
SC_LISTED_MEASURE_LIMIT=6
SC_LISTED_DEADLINE_SECONDS=8400
SC_LEDGER_STARTED=$(date +%s)
SC_OUT=target/self-compile
SC_GATE_RECORD=$SC_OUT/measurement/record.tsv

usage() {
    cat <<'EOF'
usage:
  scripts/self-compile.sh measure --compiler PATH
  scripts/self-compile.sh check [--cached-base-only]  (GitHub Actions pull_request, Linux)
  scripts/self-compile.sh reference    (GitHub Actions push or dry run, Linux)
  scripts/self-compile.sh ledger --prepare  (validate records; output needs-tools)
  scripts/self-compile.sh ledger       (finish the prepared ledger)
  scripts/self-compile.sh --self-test

measure runs the self_compile measurement on PATH (the bootstrap fixpoint
compiler) and writes target/self-compile/measurement/record.tsv. Outside
GitHub-hosted Actions the record is `local` and is never gated or reused:
compare two local trees with the same-host delta in perf/README.md.
--cached-base-only checks an already published base reference once and defers
to the final check if none is usable. The final check may measure the base.
It waits only for a running reference job: a queued one falls back at once.
EOF
}

sc_fail() {
    sc_log "$*"
    exit 1
}

sc_in_actions() {
    [ "${GITHUB_ACTIONS:-}" = true ]
}

sc_summary() {
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        printf '%s\n' "$*" >> "$GITHUB_STEP_SUMMARY"
    fi
}

sc_annotate() {
    if sc_in_actions; then
        printf '::%s title=self_compile::%s\n' "$1" "$2"
    fi
}

sc_validate_seconds() {
    case "$2" in
        "" | *[!0-9]*) sc_fail "$1 must be a non-negative integer: $2" ;;
    esac
}

# sc_decimal DIGITS  ->  DIGITS without leading zeros. Shell arithmetic would
# read `060` as octal (and reject `08`), but sleep reads it as decimal.
sc_decimal() {
    _sd=${1#"${1%%[!0]*}"}
    printf '%s\n' "${_sd:-0}"
}

sc_validate_seconds TYPELISP_SELF_COMPILE_WAIT_SECONDS "$SC_WAIT_SECONDS"
sc_validate_seconds TYPELISP_SELF_COMPILE_POLL_SECONDS "$SC_POLL_SECONDS"
sc_validate_seconds TYPELISP_SELF_COMPILE_RETRY_DELAY "$SC_RETRY_DELAY"
SC_WAIT_SECONDS=$(sc_decimal "$SC_WAIT_SECONDS")
SC_POLL_SECONDS=$(sc_decimal "$SC_POLL_SECONDS")
SC_RETRY_DELAY=$(sc_decimal "$SC_RETRY_DELAY")
[ "$SC_WAIT_SECONDS" -le 1800 ] || sc_fail "TYPELISP_SELF_COMPILE_WAIT_SECONDS may not exceed 1800 (D-C15)"
case "$SC_TOLERANCE_PPM" in
    "" | *[!0-9]*) sc_fail "TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM must be a non-negative integer: $SC_TOLERANCE_PPM" ;;
esac
case "$SC_UNBUILDABLE_BASE_WALK_LIMIT" in
    "" | *[!0-9]* | 0*) sc_fail "TYPELISP_SELF_COMPILE_UNBUILDABLE_WALK_LIMIT must be a positive integer: $SC_UNBUILDABLE_BASE_WALK_LIMIT" ;;
esac
[ "$SC_TOLERANCE_PPM" -gt "$SC_CLASS_M_FAIL_PPM" ] ||
    sc_fail "TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM must exceed the class-M bound ($SC_CLASS_M_FAIL_PPM ppm): $SC_TOLERANCE_PPM"
sc_pr_gate_ppm_set

# --- identity ------------------------------------------------------------------

sc_first_line() {
    "$@" 2>/dev/null | sed -n '1{s/[[:space:]]*$//;p;}' || true
}

sc_procedure_hash() {
    for _sph_file in $SC_PROCEDURE_FILES; do
        [ -f "$_sph_file" ] || sc_fail "measurement procedure file missing: $_sph_file"
        printf '%s\t%s\n' "$_sph_file" "$(git hash-object -- "$_sph_file")"
    done | sha256sum | cut -c1-64
}

# The same hash for a commit's committed harness, from git objects.
sc_procedure_hash_at() {
    for _spha_file in $SC_PROCEDURE_FILES; do
        printf '%s\t%s\n' "$_spha_file" "$(git rev-parse "$1:$_spha_file" 2>/dev/null || echo missing)"
    done | sha256sum | cut -c1-64
}

sc_cpu_model() {
    if [ -r /proc/cpuinfo ]; then
        awk -F ': *' '/^model name/ { print $2; exit }' /proc/cpuinfo
    else
        echo unknown
    fi
}

sc_authority() {
    if sc_in_actions && [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ]; then
        echo hosted
    else
        echo local
    fi
}

# The reuse key of this host, plus recorded-but-unbound information.
sc_identity_lines() {
    sc_record_line key.image_os "${ImageOS:-unknown}"
    sc_record_line key.valgrind "$(sc_first_line valgrind --version)"
    sc_record_line key.as "$(sc_first_line as --version)"
    sc_record_line key.ld "$(sc_first_line ld --version)"
    sc_record_line key.workspace "$(pwd -P)"
    sc_record_line key.arch "${RUNNER_ARCH:-$(uname -m)}"
    sc_record_line info.image_version "${ImageVersion:-unknown}"
    sc_record_line info.cpu "$(sc_cpu_model)"
    sc_record_line info.kernel "$(uname -r)"
    sc_record_line info.valgrind_package "$(dpkg-query -W -f='${Version}' valgrind 2>/dev/null || echo unknown)"
    sc_record_line info.runner_environment "${RUNNER_ENVIRONMENT:-local}"
    sc_record_line authority "$(sc_authority)"
}

sc_run_lines() {
    sc_record_line run.repository "${GITHUB_REPOSITORY:-local}"
    sc_record_line run.id "${GITHUB_RUN_ID:-local}"
    sc_record_line run.attempt "${GITHUB_RUN_ATTEMPT:-local}"
    sc_record_line run.workflow_ref "${GITHUB_WORKFLOW_REF:-local}"
    sc_record_line run.event "${GITHUB_EVENT_NAME:-local}"
    sc_record_line run.job "${GITHUB_JOB:-local}"
    sc_record_line run.sha "${GITHUB_SHA:-local}"
}

# --- measure -------------------------------------------------------------------

# sc_measure_into COMPILER RECORD ROLE
#   Measure the checkout's workload with COMPILER using the harness in the
#   working tree, then write RECORD. Shared by the gate and the fallback.
sc_measure_into() {
    _smi_compiler=$1
    _smi_record=$2
    _smi_role=$3
    case "$(uname -s)" in
        Linux*) ;;
        *) sc_fail "self_compile is measured on Linux only" ;;
    esac
    command -v valgrind >/dev/null 2>&1 ||
        sc_fail "valgrind is required to measure self_compile; install it (scripts/ci-host-tools.tsv)"
    case "$_smi_compiler" in
        /*) ;;
        *) _smi_compiler="$ROOT/$_smi_compiler" ;;
    esac
    [ -x "$_smi_compiler" ] || sc_fail "compiler is not executable: $_smi_compiler"
    # The harness clears the environment of the measured process itself; this
    # env -i only keeps the harness from inheriting CI variables.
    grep -F 'env -i LC_ALL=C "$VALGRIND"' scripts/measure-instruction-counts.sh >/dev/null ||
        sc_fail "the harness no longer runs Cachegrind under env -i LC_ALL=C; update the recorded env"
    env -i PATH="$PATH" HOME="${HOME:-}" LC_ALL=C \
        scripts/measure-instruction-counts.sh \
        --runs 1 \
        --self-compile-only \
        --opt-level 1 \
        --output "$SC_HARNESS_OUTPUT" \
        "$_smi_compiler" ||
        sc_fail "self_compile measurement failed"
    _smi_ir=$(awk -F '\t' '$1 == "self_compile" && $2 == "compile_cli_opt1" { print $3 }' \
        "$SC_HARNESS_OUTPUT/summary.tsv")
    sc_is_count "$_smi_ir" || sc_fail "no self_compile count in $SC_HARNESS_OUTPUT/summary.tsv"
    _smi_cg="$SC_HARNESS_OUTPUT/logs/$SC_HARNESS_LOG"
    [ -s "$_smi_cg" ] || sc_fail "missing Cachegrind output $_smi_cg"
    _smi_argv=$(sed -n 's/^cmd: //p' "$_smi_cg" | sed -n 1p)
    # Keep the Cachegrind output beside the record: the benchmark gate resets
    # the shared harness directory after this gate.
    mkdir -p "$(dirname -- "$_smi_record")"
    cp "$_smi_cg" "$(dirname -- "$_smi_record")/$_smi_role.cachegrind.out"
    [ -n "$_smi_argv" ] || sc_fail "no cmd: line in $_smi_cg"
    # argv[0] is the compiler path; its length does not affect the count
    # (perf/README.md) while the fixpoint may converge at stage3 or stage4.
    _smi_argv_normalized=$(printf '%s\n' "$_smi_argv" | awk '{ $1 = "<compiler>"; print }')
    _smi_commit=$(git rev-parse HEAD)
    _smi_tree=$(git rev-parse 'HEAD^{tree}')
    # The fixpoint compiler is stamped with its source commit; the record
    # binds that stamp to the measured commit.
    _smi_stamp=$("$_smi_compiler" --version 2>/dev/null | awk 'NR == 1 && $1 == "typelisp" { print $2 }')
    sc_is_sha "$_smi_stamp" || sc_fail "the measured compiler reports no build commit (--version)"
    [ "$_smi_stamp" = "$_smi_commit" ] ||
        sc_fail "the measured compiler was built from $_smi_stamp, not the checkout $_smi_commit"
    mkdir -p "$(dirname -- "$_smi_record")"
    {
        sc_record_line schema "$SC_RECORD_SCHEMA"
        sc_record_line metric "$SC_METRIC"
        sc_record_line ir_count "$_smi_ir"
        sc_record_line commit "$_smi_commit"
        sc_record_line tree "$_smi_tree"
        sc_record_line role "$_smi_role"
        sc_record_line argv "$_smi_argv"
        sc_record_line argv_normalized "$_smi_argv_normalized"
        sc_record_line cwd "$(pwd -P)"
        sc_record_line env LC_ALL=C
        sc_record_line procedure "$(sc_procedure_hash)"
        sc_record_line compiler_sha256 "$(sha256sum "$_smi_compiler" | cut -c1-64)"
        sc_record_line compiler_commit "$_smi_stamp"
        sc_identity_lines
        sc_run_lines
        sc_record_line measured_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$_smi_record"
    sc_log "measured $SC_METRIC $_smi_ir for $_smi_commit ($_smi_role) -> $_smi_record"
}

sc_cmd_measure() {
    _scm_compiler=
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --compiler)
                [ "$#" -ge 2 ] || sc_fail "missing value for --compiler"
                _scm_compiler=$2
                shift 2
                ;;
            *) usage >&2; exit 2 ;;
        esac
    done
    [ -n "$_scm_compiler" ] || { usage >&2; exit 2; }
    sc_measure_into "$_scm_compiler" "$SC_GATE_RECORD" gate
    if [ "$(sc_record_get "$SC_GATE_RECORD" authority)" != hosted ]; then
        sc_log "this record is local-absolute-unverified: absolute counts are"
        sc_log "environment-specific and only GitHub-hosted records are gated or"
        sc_log "reused. Measure base and branch back to back on this host and"
        sc_log "compare their delta instead (perf/README.md)."
    fi
    cat "$SC_GATE_RECORD"
}

# --- GitHub API ----------------------------------------------------------------
# Every call goes through these two functions; --self-test replaces them with
# fixture readers.

# sc_json_ok FILE  ->  succeeds when FILE holds one valid JSON document.
sc_json_ok() {
    jq -e . "$1" >/dev/null 2>&1
}

# sc_retry_delay_for ATTEMPT  ->  bounded exponential backoff (in seconds)
# from SC_RETRY_DELAY: SC_RETRY_DELAY * 2^(ATTEMPT-1), capped at 60s (or
# SC_RETRY_DELAY when larger). Zero disables sleeping (used in self-tests).
sc_retry_delay_for() {
    _srdf_delay=$SC_RETRY_DELAY
    if [ "$_srdf_delay" -le 0 ]; then
        printf '0\n'
        return 0
    fi
    _srdf_cap=60
    [ "$_srdf_delay" -le "$_srdf_cap" ] || _srdf_cap=$_srdf_delay
    _srdf_i=1
    while [ "$_srdf_i" -lt "$1" ] && [ "$_srdf_delay" -lt "$_srdf_cap" ]; do
        _srdf_delay=$((_srdf_delay * 2))
        _srdf_i=$((_srdf_i + 1))
    done
    [ "$_srdf_delay" -le "$_srdf_cap" ] || _srdf_delay=$_srdf_cap
    printf '%s\n' "$_srdf_delay"
}

sc_retry_sleep() {
    _srs_delay=$(sc_retry_delay_for "$1")
    [ "$_srs_delay" -le 0 ] || sleep "$_srs_delay"
}

sc_log_stderr_tail() {
    if [ -s "$2" ]; then
        sc_log "$1 stderr (tail):"
        tail -n 20 "$2" | sed 's/^/[self-compile]   /' >&2
    fi
}

# sc_api ENDPOINT OUT  ->  the response body in OUT, from the first successful
# attempt. Each attempt writes its own OUT.attempt-N.
sc_api() {
    _sa_try=1
    while :; do
        if gh api -H 'Accept: application/vnd.github+json' "$1" > "$2.attempt-$_sa_try" \
            2> "$2.attempt-$_sa_try.stderr" &&
            sc_json_ok "$2.attempt-$_sa_try"; then
            cp "$2.attempt-$_sa_try" "$2"
            return 0
        fi
        sc_log "gh api $1 failed (attempt $_sa_try/$SC_API_ATTEMPTS)"
        sc_log_stderr_tail "gh api $1" "$2.attempt-$_sa_try.stderr"
        [ "$_sa_try" -lt "$SC_API_ATTEMPTS" ] || return 1
        sc_retry_sleep "$_sa_try"
        _sa_try=$((_sa_try + 1))
    done
}

# sc_download_artifact ID DEST  ->  the artifact with that id, unpacked in DEST.
sc_download_artifact() {
    [ -n "$2" ] && [ "$2" != / ] || return 1
    _sda_try=1
    while :; do
        rm -rf -- "$2" "$2.zip"
        mkdir -p "$2" || return 1
        _sda_err="$2.attempt-$_sda_try.stderr"
        if gh api -H 'Accept: application/vnd.github+json' \
            "repos/$GITHUB_REPOSITORY/actions/artifacts/$1/zip" > "$2.zip" 2> "$_sda_err" &&
            unzip -q -o "$2.zip" -d "$2" 2>> "$_sda_err"; then
            return 0
        fi
        sc_log "downloading artifact $1 failed (attempt $_sda_try/$SC_API_ATTEMPTS)"
        sc_log_stderr_tail "artifact $1" "$_sda_err"
        if [ "$_sda_try" -ge "$SC_API_ATTEMPTS" ]; then
            rm -rf -- "$2" "$2.zip"
            return 1
        fi
        sc_retry_sleep "$_sda_try"
        _sda_try=$((_sda_try + 1))
    done
}

# sc_list_reference_runs COMMIT RESPONSE  ->  zero or present, or fails.
sc_list_reference_runs() {
    sc_api "repos/$GITHUB_REPOSITORY/actions/workflows/$(basename "$SC_REFERENCE_WORKFLOW")/runs?event=push&branch=main&head_sha=$1&per_page=50" "$2" &&
        sc_reference_runs_state "$2"
}

# sc_fetch_run_artifact KIND COMMIT JOB ARTIFACT DEST
#   Locate the newest push-to-main run of the reference workflow for COMMIT,
#   require JOB (in that run's latest attempt) to be completed, and download
#   ARTIFACT. Sets SC_RUN_STATUS to ok, queued, in_progress, absent, rejected or
#   api-error, SC_RUN_ID and SC_RUN_ATTEMPT, SC_JOB_CONCLUSION, and appends
#   reasons to DEST/reasons.
sc_fetch_run_artifact() {
    _sfra_kind=$1
    _sfra_commit=$2
    _sfra_job=$3
    _sfra_artifact=$4
    _sfra_dest=$5
    mkdir -p "$_sfra_dest"
    : > "$_sfra_dest/reasons"
    SC_RUN_ID=
    SC_RUN_ATTEMPT=
    SC_JOB_CONCLUSION=
    if ! _sfra_runs=$(sc_list_reference_runs "$_sfra_commit" "$_sfra_dest/runs.json"); then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: listing reference runs for $_sfra_commit failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! _sfra_sel=$(sc_select_reference_run "$_sfra_dest/runs.json" "$GITHUB_REPOSITORY" "$_sfra_commit"); then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: the reference runs listing for $_sfra_commit is not valid JSON" >> "$_sfra_dest/reasons"
        return 0
    fi
    if [ -z "$_sfra_sel" ]; then
        if [ "$_sfra_runs" = zero ]; then
            SC_RUN_STATUS=absent
            echo "$_sfra_kind: no push-to-main run of $SC_REFERENCE_WORKFLOW for $_sfra_commit" >> "$_sfra_dest/reasons"
        else
            SC_RUN_STATUS=rejected
            echo "$_sfra_kind: the run listing has no matching push-to-main run for $_sfra_commit" >> "$_sfra_dest/reasons"
        fi
        return 0
    fi
    SC_RUN_ID=$(printf '%s' "$_sfra_sel" | cut -f1)
    _sfra_runstatus=$(printf '%s' "$_sfra_sel" | cut -f3)
    if ! sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$SC_RUN_ID/jobs?filter=all&per_page=100" \
        "$_sfra_dest/jobs.json"; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: listing jobs of run $SC_RUN_ID failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! _sfra_jobstate=$(sc_job_latest "$_sfra_dest/jobs.json" "$_sfra_job"); then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: the jobs listing of run $SC_RUN_ID is not valid JSON" >> "$_sfra_dest/reasons"
        return 0
    fi
    SC_RUN_ATTEMPT=$(printf '%s' "$_sfra_jobstate" | cut -f1)
    _sfra_jobstatus=$(printf '%s' "$_sfra_jobstate" | cut -f2)
    SC_JOB_CONCLUSION=$(printf '%s' "$_sfra_jobstate" | cut -f3)
    if [ -z "$_sfra_jobstate" ] && [ "$_sfra_runstatus" = completed ]; then
        SC_RUN_STATUS=rejected
        echo "$_sfra_kind: completed run $SC_RUN_ID has no job '$_sfra_job'" >> "$_sfra_dest/reasons"
        return 0
    fi
    if [ -z "$_sfra_jobstate" ] || [ "$_sfra_jobstatus" != completed ]; then
        case "$_sfra_jobstatus" in
            in_progress) SC_RUN_STATUS=in_progress ;;
            *) SC_RUN_STATUS=queued ;;
        esac
        echo "$_sfra_kind: job '$_sfra_job' of run $SC_RUN_ID is ${_sfra_jobstatus:-not started}" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$SC_RUN_ID/artifacts?name=$_sfra_artifact&per_page=100" \
        "$_sfra_dest/artifacts.json"; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: listing artifacts of run $SC_RUN_ID failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! jq -e '.artifacts | type == "array"' "$_sfra_dest/artifacts.json" >/dev/null 2>&1; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: the artifacts listing of run $SC_RUN_ID is not valid JSON" >> "$_sfra_dest/reasons"
        return 0
    fi
    _sfra_id=$(sc_select_artifact "$_sfra_dest/artifacts.json" "$_sfra_artifact" "$SC_RUN_ID")
    if [ -z "$_sfra_id" ]; then
        SC_RUN_STATUS=rejected
        echo "$_sfra_kind: run $SC_RUN_ID has no unexpired $_sfra_artifact artifact" >> "$_sfra_dest/reasons"
        return 0
    fi
    if ! sc_download_artifact "$_sfra_id" "$_sfra_dest/artifact"; then
        SC_RUN_STATUS=api-error
        echo "$_sfra_kind: downloading $_sfra_artifact from run $SC_RUN_ID failed" >> "$_sfra_dest/reasons"
        return 0
    fi
    SC_RUN_STATUS=ok
}

# sc_resolve_reference COMMIT HEAD_RECORD DEST
#   SC_REF_STATUS: ok (DEST/record.tsv is a verified comparable reference),
#   queued, in_progress, absent, rejected or api-error, with DEST/reasons.
#   SC_REF_PROVEN_BUILDABLE: `yes` when the producing reference job succeeded
#   and published a structurally valid, provenance- and tree-verified hosted
#   record for COMMIT (even if rejected solely for measurement-identity
#   mismatch), else `no`.
sc_resolve_reference() {
    SC_REF_PROVEN_BUILDABLE=no
    sc_fetch_run_artifact reference "$1" "$SC_REFERENCE_JOB_NAME" "$SC_REFERENCE_ARTIFACT" "$3"
    SC_REF_STATUS=$SC_RUN_STATUS
    SC_REF_RUN=$SC_RUN_ID
    SC_REF_ATTEMPT=$SC_RUN_ATTEMPT
    [ "$SC_REF_STATUS" = ok ] || return 0
    if [ "$SC_JOB_CONCLUSION" != success ]; then
        SC_REF_STATUS=rejected
        echo "reference: job '$SC_REFERENCE_JOB_NAME' concluded $SC_JOB_CONCLUSION" >> "$3/reasons"
        return 0
    fi
    _srr_prov_ok=yes
    if ! _srr_prov_problems=$(sc_reference_record_provenance_check "$3/artifact/record.tsv" \
        "$GITHUB_REPOSITORY" "$SC_REF_RUN" "$SC_REF_ATTEMPT" "$1" gate); then
        _srr_prov_ok=no
        printf '%s\n' "$_srr_prov_problems" | sed 's/^/reference: /' >> "$3/reasons"
    fi
    if [ "$_srr_prov_ok" = yes ] && [ "$(sc_record_get "$3/artifact/record.tsv" tree)" != "$(sc_commit_tree "$1")" ]; then
        _srr_prov_ok=no
        echo "reference: record tree is not the tree of $1" >> "$3/reasons"
    fi
    if [ "$_srr_prov_ok" != yes ]; then
        SC_REF_STATUS=rejected
        return 0
    fi
    SC_REF_PROVEN_BUILDABLE=yes
    if ! _srr_diff=$(sc_records_comparable "$2" "$3/artifact/record.tsv"); then
        SC_REF_STATUS=rejected
        printf '%s\n' "$_srr_diff" | sed 's/^/reference: identity differs: /' >> "$3/reasons"
        return 0
    fi
    cp "$3/artifact/record.tsv" "$3/record.tsv"
}

sc_commit_tree() {
    git rev-parse "$1^{tree}"
}

sc_fetch_commit() {
    git cat-file -e "$1^{commit}" 2>/dev/null ||
        git fetch --no-tags --depth=1 origin "$1" >/dev/null 2>&1 ||
        sc_fail "cannot fetch commit $1"
}

sc_first_parent() {
    _sfp_c=$1
    git cat-file -e "$_sfp_c^{commit}" 2>/dev/null ||
        git fetch --no-tags --depth=1 origin "$_sfp_c" >/dev/null 2>&1 ||
        return 1
    _sfp_p=$(git cat-file -p "$_sfp_c" 2>/dev/null | sed -n 's/^parent //p' | sed -n 1p)
    sc_is_sha "$_sfp_p" || return 1
    git cat-file -e "$_sfp_p^{commit}" 2>/dev/null ||
        git fetch --no-tags --depth=1 origin "$_sfp_p" >/dev/null 2>&1 ||
        return 1
    printf '%s\n' "$_sfp_p"
}

# sc_verify_first_parent_ancestor CHILD ANCESTOR MAX_STEPS
#   Succeeds when ANCESTOR is reached from CHILD along first-parent links in
#   1..MAX_STEPS hops.
sc_verify_first_parent_ancestor() {
    _svfpa_cur=$1
    _svfpa_want=$2
    _svfpa_max=$3
    sc_is_sha "$_svfpa_want" || return 1
    _svfpa_step=0
    while [ "$_svfpa_step" -lt "$_svfpa_max" ]; do
        _svfpa_step=$((_svfpa_step + 1))
        _svfpa_cur=$(git rev-parse --verify -q "$_svfpa_cur^1" 2>/dev/null) || return 1
        [ "$_svfpa_cur" = "$_svfpa_want" ] && return 0
    done
    return 1
}

# sc_walk_unbuildable_base ORIG_BASE HEAD_COMMIT HEAD_REC OUT_REC WORK_DIR ROLE
#   Walks first-parent ancestors of ORIG_BASE up to SC_UNBUILDABLE_BASE_WALK_LIMIT
#   commits ONLY after ORIG_BASE had absent/rejected reference AND failed
#   in-place fallback. Returns 0 (sets SC_EFF_BASE, SC_EFF_SOURCE), 1 on
#   api-error (fail closed), or 3 if no buildable/referenceable ancestor was
#   found within the bound (sets SC_WALK_ERR).
sc_walk_unbuildable_base() {
    _swub_orig=$1
    _swub_head=$2
    _swub_hrec=$3
    _swub_out=$4
    _swub_work=$5
    _swub_role=$6
    _swub_limit=${SC_UNBUILDABLE_BASE_WALK_LIMIT:-5}
    _swub_cur=$_swub_orig
    _swub_step=0
    SC_EFF_BASE=
    SC_EFF_SOURCE=
    SC_WALK_ERR=
    sc_log "fallback measurement of $_swub_orig failed; walking first-parent ancestors (max $_swub_limit)"
    while [ "$_swub_step" -lt "$_swub_limit" ]; do
        _swub_step=$((_swub_step + 1))
        _swub_cur=$(sc_first_parent "$_swub_cur") || break
        _swub_rdir="$_swub_work/ancestor-$_swub_step"
        sc_resolve_reference "$_swub_cur" "$_swub_hrec" "$_swub_rdir"
        if [ "$SC_REF_STATUS" = api-error ]; then
            sed 's/^/  /' "$_swub_rdir/reasons" >&2
            SC_WALK_ERR="resolving reference for ancestor $_swub_cur failed (api-error)"
            return 1
        fi
        if [ "$SC_REF_STATUS" = ok ]; then
            cp "$_swub_rdir/record.tsv" "$_swub_out"
            SC_EFF_BASE=$_swub_cur
            SC_EFF_SOURCE="unbuildable-base ancestor $_swub_cur ($_swub_orig +$_swub_step) reference run $SC_REF_RUN attempt $SC_REF_ATTEMPT"
            sc_log "using ancestor $_swub_cur ($_swub_orig +$_swub_step): $SC_EFF_SOURCE"
            return 0
        elif [ "$SC_REF_PROVEN_BUILDABLE" = yes ]; then
            sc_log "ancestor $_swub_cur ($_swub_orig +$_swub_step) has a valid hosted reference with different identity; trying in-place fallback (will not skip)"
            if sc_run_fallback "$_swub_cur" "$_swub_head" "$_swub_out" "$_swub_role"; then
                SC_EFF_BASE=$_swub_cur
                SC_EFF_SOURCE="unbuildable-base ancestor $_swub_cur ($_swub_orig +$_swub_step) in-place fallback (reference $SC_REF_STATUS)"
                return 0
            fi
            SC_WALK_ERR="ancestor $_swub_cur has a valid hosted reference (identity mismatch) and fallback failed; refusing to skip buildable ancestor"
            return 3
        elif [ "$SC_REF_STATUS" = absent ] || [ "$SC_REF_STATUS" = rejected ]; then
            sc_log "ancestor $_swub_cur ($_swub_orig +$_swub_step) has no usable reference ($SC_REF_STATUS); trying in-place fallback"
            if sc_run_fallback "$_swub_cur" "$_swub_head" "$_swub_out" "$_swub_role"; then
                SC_EFF_BASE=$_swub_cur
                SC_EFF_SOURCE="unbuildable-base ancestor $_swub_cur ($_swub_orig +$_swub_step) in-place fallback (reference $SC_REF_STATUS)"
                return 0
            fi
        else
            sed 's/^/  /' "$_swub_rdir/reasons" >&2
            SC_WALK_ERR="ancestor $_swub_cur reference is $SC_REF_STATUS"
            return 3
        fi
    done
    SC_WALK_ERR="no buildable/referenceable first-parent ancestor of $_swub_orig within $_swub_limit commits"
    return 3
}

# --- in-place fallback -----------------------------------------------------------

# Run `fallback` from a copy of this tool: the checkout under it changes.
sc_run_fallback() {
    _srf_base=$1
    _srf_head=$2
    _srf_record=$3
    _srf_role=$4
    if [ "$#" -ge 5 ]; then
        _srf_seed=$5
    else
        _srf_seed=$_srf_base
    fi
    case "$_srf_record" in
        /*) _srf_record_path=$_srf_record ;;
        *) _srf_record_path=$ROOT/$_srf_record ;;
    esac
    _srf_tool=$(mktemp -d "${RUNNER_TEMP:-/tmp}/self-compile-tool.XXXXXX") ||
        sc_fail "cannot create a directory for the fallback tool copy"
    cp "$SC_TOOL_DIR/self-compile.sh" "$SC_TOOL_DIR/lib-self-compile.sh" \
        "$SC_TOOL_DIR/self-compile-self-test.sh" "$SC_TOOL_DIR/fetch-stage0.sh" "$_srf_tool/"
    _srf_rc=0
    # The measurement log goes to stderr: callers capture stdout as problem
    # text, and the result is the record file and the exit status.
    TYPELISP_SELF_COMPILE_ROOT=$ROOT sh "$_srf_tool/self-compile.sh" fallback \
        "$_srf_base" "$_srf_head" "$_srf_record_path" "$_srf_role" "$_srf_seed" >&2 || _srf_rc=$?
    rm -rf -- "$_srf_tool"
    return "$_srf_rc"
}

# fallback BASE HEAD RECORD ROLE [SEED_COMMIT]
#   Measure BASE on this runner at this path: set HEAD's target/ aside,
#   check out BASE, overlay HEAD's measurement harness (explicit in the
#   record's procedure), build BASE's own fixpoint compiler with BASE's
#   ci-verify and seeded from the newest stage0 release at or before
#   SEED_COMMIT (default BASE; for a local synthetic merge commit not on the
#   remote, callers pass its pushed base parent), measure it, and restore HEAD
#   and its target/.
sc_cmd_fallback() {
    [ "$#" -eq 4 ] || [ "$#" -eq 5 ] || { usage >&2; exit 2; }
    _scf_base=$1
    _scf_head=$2
    _scf_record=$3
    _scf_role=$4
    if [ "$#" -eq 5 ]; then
        _scf_seed_commit=$5
    else
        _scf_seed_commit=$_scf_base
    fi
    sc_is_sha "$_scf_base" || sc_fail "fallback base is not a commit id: $_scf_base"
    sc_is_sha "$_scf_head" || sc_fail "fallback head is not a commit id: $_scf_head"
    sc_is_sha "$_scf_seed_commit" || sc_fail "fallback seed commit is not a commit id: $_scf_seed_commit"
    [ "$(git rev-parse HEAD)" = "$_scf_head" ] || sc_fail "checkout is not at $_scf_head"
    git diff --quiet && git diff --cached --quiet ||
        sc_fail "tracked files changed during CI; refusing to switch the checkout"
    sc_fetch_commit "$_scf_base"
    _scf_hold=$(mktemp -d "${RUNNER_TEMP:-/tmp}/self-compile-hold.XXXXXX") ||
        sc_fail "cannot create a directory to hold the head's target/"
    _scf_status=0
    _scf_at_base=0
    _scf_moved=0
    _scf_restored=0
    # Restore the head checkout and its target/ whatever happens, including
    # termination: undo the harness overlay so the base checkout is clean,
    # return to the head, and put the head's target/ back.
    sc_fallback_restore() {
        [ "$_scf_restored" -eq 0 ] || return 0
        _scf_restored=1
        if [ "$_scf_at_base" -eq 1 ]; then
            # shellcheck disable=SC2086
            git checkout --quiet "$_scf_base" -- $SC_PROCEDURE_FILES ||
                sc_log "could not undo the harness overlay on $_scf_base"
        fi
        git -c advice.detachedHead=false checkout --quiet --detach "$_scf_head" || {
            sc_log "could not restore $_scf_head after the fallback"
            return 1
        }
        if [ "$_scf_moved" -eq 1 ]; then
            if [ -d target ]; then
                mv target "$_scf_hold/base-target"
            fi
            mv "$_scf_hold/head-target" target
        fi
    }
    trap 'sc_fallback_restore; exit 1' INT TERM HUP
    trap 'sc_fallback_restore' EXIT
    if [ -d target ]; then
        mv target "$_scf_hold/head-target"
        _scf_moved=1
    fi
    sc_log "fallback: measuring $_scf_base in place ($_scf_role), harness from $_scf_head"
    if git -c advice.detachedHead=false checkout --quiet --detach "$_scf_base"; then
        _scf_at_base=1
    else
        _scf_status=1
    fi
    if [ "$_scf_status" -eq 0 ]; then
        # Seed the base's bootstrap from a permanent generation built at or
        # before the base: the mutable stage0-latest may have been republished
        # from a newer commit whose stricter compiler cannot build it (#9823).
        _scf_seed=$ROOT/target/stage0/typelisp
        sc_log "fallback: seeding $_scf_base from the newest permanent stage0 at or before $_scf_seed_commit"
        sh "$SC_TOOL_DIR/fetch-stage0.sh" --at-commit "$_scf_seed_commit" "$ROOT/target/stage0" ||
            _scf_status=1
    fi
    if [ "$_scf_status" -eq 0 ]; then
        env -u TYPELISP_CI_TIMING TYPELISP_BIN="$_scf_seed" sh scripts/ci-verify.sh --gates bootstrap-fixpoint ||
            _scf_status=1
    fi
    # Overlay the head's harness after the base's own bootstrap, so the base
    # compiler is built entirely by the base's scripts.
    if [ "$_scf_status" -eq 0 ]; then
        # shellcheck disable=SC2086
        git checkout --quiet "$_scf_head" -- $SC_PROCEDURE_FILES || _scf_status=1
    fi
    if [ "$_scf_status" -eq 0 ]; then
        _scf_stage2=$(cat target/ci-verify-stage2.path 2>/dev/null || true)
        [ -n "$_scf_stage2" ] || _scf_status=1
    fi
    if [ "$_scf_status" -eq 0 ]; then
        ( sc_measure_into "$_scf_stage2" "$_scf_hold/record.tsv" "$_scf_role" ) || _scf_status=1
    fi
    sc_fallback_restore || sc_fail "could not restore the head checkout after the fallback"
    trap - INT TERM HUP EXIT
    [ "$_scf_status" -eq 0 ] || { rm -rf -- "$_scf_hold"; sc_fail "fallback measurement of $_scf_base failed; see the log above"; }
    _scf_msg=$(sc_record_validate "$_scf_hold/record.tsv" "$_scf_role") ||
        { rm -rf -- "$_scf_hold"; sc_fail "the fallback record is invalid: $_scf_msg"; }
    [ "$(sc_record_get "$_scf_hold/record.tsv" commit)" = "$_scf_base" ] ||
        { _scf_got=$(sc_record_get "$_scf_hold/record.tsv" commit); rm -rf -- "$_scf_hold"; sc_fail "the fallback measured $_scf_got, not $_scf_base"; }
    mkdir -p "$(dirname -- "$_scf_record")"
    cp "$_scf_hold/record.tsv" "$_scf_record"
    if [ -s "$_scf_hold/base-target/instruction-count-check/measure/logs/$SC_HARNESS_LOG" ]; then
        cp "$_scf_hold/base-target/instruction-count-check/measure/logs/$SC_HARNESS_LOG" \
            "$(dirname -- "$_scf_record")/$_scf_role.cachegrind.out"
    fi
    rm -rf -- "$_scf_hold"
}

# --- PR check ----------------------------------------------------------------------

sc_require_actions() {
    sc_in_actions || sc_fail "$1 runs in GitHub Actions only; locally, compare base and branch on one host (perf/README.md)"
    case "$(uname -s)" in
        Linux*) ;;
        *) sc_fail "$1 runs on Linux only" ;;
    esac
    [ -n "${GITHUB_REPOSITORY:-}" ] || sc_fail "GITHUB_REPOSITORY is not set"
}

sc_cmd_check() {
    _scc_cached=0
    case "$*" in
        '') ;;
        --cached-base-only) _scc_cached=1; SC_API_ATTEMPTS=1 ;;
        *) usage >&2; return 2 ;;
    esac
    sc_require_actions check
    _scc_pr=${TYPELISP_SELF_COMPILE_PR_NUMBER:-}
    _scc_event_head=${TYPELISP_SELF_COMPILE_PR_HEAD:-}
    case "$_scc_pr" in
        "" | *[!0-9]*) sc_fail "TYPELISP_SELF_COMPILE_PR_NUMBER is not a PR number: $_scc_pr" ;;
    esac
    sc_is_sha "$_scc_event_head" || sc_fail "TYPELISP_SELF_COMPILE_PR_HEAD is not a commit id"
    _scc_out=$SC_OUT/pr

    _scc_t=$(git rev-parse HEAD)
    [ "$_scc_t" = "${GITHUB_SHA:-}" ] || sc_fail "checkout $_scc_t is not GITHUB_SHA ${GITHUB_SHA:-}"
    _scc_parents=$(git cat-file -p HEAD | sed -n 's/^parent //p')
    [ "$(printf '%s\n' "$_scc_parents" | wc -l)" -eq 2 ] ||
        sc_fail "the tested commit $_scc_t is not a two-parent merge"
    _scc_b=$(printf '%s\n' "$_scc_parents" | sed -n 1p)
    _scc_h=$(printf '%s\n' "$_scc_parents" | sed -n 2p)
    [ "$_scc_h" = "$_scc_event_head" ] ||
        sc_fail "the tested merge's head parent $_scc_h is not the PR head $_scc_event_head"

    _scc_msg=$(sc_record_validate "$SC_GATE_RECORD" gate) ||
        sc_fail "no valid self_compile gate record: $_scc_msg (did linux-self-compile-measurement run?)"
    [ "$(sc_record_get "$SC_GATE_RECORD" commit)" = "$_scc_t" ] ||
        sc_fail "the gate record measured $(sc_record_get "$SC_GATE_RECORD" commit), not $_scc_t"
    [ "$(sc_record_get "$SC_GATE_RECORD" tree)" = "$(git rev-parse 'HEAD^{tree}')" ] ||
        sc_fail "the gate record's tree is not the tested tree"
    [ "$(sc_record_get "$SC_GATE_RECORD" authority)" = hosted ] ||
        sc_fail "the gate record is not from a GitHub-hosted runner"

    if [ -f "$_scc_out/result.tsv" ]; then
        _scc_msg=$(sc_pr_record_binding "$_scc_out" "$_scc_pr" "$_scc_h" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$GITHUB_REPOSITORY") ||
            sc_fail "invalid completed check: $_scc_msg"
        _scc_res_base=$(sc_record_get "$_scc_out/result.tsv" base)
        _scc_res_mb=$(sc_record_get "$_scc_out/result.tsv" merge_base 2>/dev/null || printf '%s' "$_scc_res_base")
        [ "$(sc_record_get "$_scc_out/result.tsv" merge)" = "$_scc_t" ] &&
            [ "$_scc_res_mb" = "$_scc_b" ] &&
            [ "$(sc_record_get "$_scc_out/base.tsv" tree)" = "$(sc_commit_tree "$_scc_res_base")" ] &&
            cmp -s "$SC_GATE_RECORD" "$_scc_out/head.tsv" ||
            sc_fail "completed check does not match the tested merge, base and measurement"
        [ "$(sc_record_get "$_scc_out/result.tsv" declaration_problems)" = - ] ||
            sc_fail "completed check has declaration problems"
        case "$(sc_record_get "$_scc_out/result.tsv" status)" in
            ok | declared-ok) sc_log "reusing the completed self_compile check"; return 0 ;;
            *) sc_fail "completed check did not pass" ;;
        esac
    fi

    if [ -f "$_scc_out/deferred.tsv" ]; then
        [ "$_scc_cached" = 0 ] || return 0
        rm "$_scc_out/deferred.tsv"
    else
        [ ! -e "$_scc_out" ] || sc_fail "$_scc_out already exists"
        mkdir -p "$_scc_out"
    fi
    cp "$SC_GATE_RECORD" "$_scc_out/head.tsv"
    if [ "$_scc_cached" = 1 ]; then
        if ! git cat-file -e "$_scc_b^{commit}" 2>/dev/null; then
            sc_defer_check "$_scc_out" "$_scc_b" base-commit-unavailable
            return 0
        fi
    else
        sc_fetch_commit "$_scc_b"
    fi

    # Declarations.
    _scc_own="$SC_DECLARATION_DIR/pr-$_scc_pr.tsv"
    git diff --name-status -M "$_scc_b" "$_scc_t" -- "$SC_DECLARATION_DIR" > "$_scc_out/declarations.diff"
    _scc_b_has_own=no
    git cat-file -e "$_scc_b:$_scc_own" 2>/dev/null && _scc_b_has_own=yes
    _scc_decl_problems=$(sc_declaration_diff_check "$_scc_pr" "$_scc_out/declarations.diff" "$_scc_b_has_own") ||
        true
    _scc_declared=none
    if [ -z "$_scc_decl_problems" ] && [ -f "$_scc_own" ]; then
        if ! _scc_declared=$(sc_declaration_parse "$_scc_own"); then
            _scc_decl_problems="malformed $_scc_own: $_scc_declared"
            _scc_declared=none
        fi
    fi

    # M(B): resolve once in the gate pool. Only the final check can wait.
    _scc_waited=0
    while :; do
        _scc_refdir="$_scc_out/reference-$_scc_waited"
        [ "$_scc_cached" = 0 ] || _scc_refdir="$_scc_out/reference-cached"
        sc_resolve_reference "$_scc_b" "$_scc_out/head.tsv" "$_scc_refdir"
        [ "$_scc_cached" = 0 ] || break
        _scc_delay=$(sc_reference_poll_delay "$SC_REF_STATUS" "$_scc_waited" \
            "$SC_WAIT_SECONDS" "$SC_POLL_SECONDS") || break
        sc_log "reference for $_scc_b is $SC_REF_STATUS; waiting ${_scc_delay}s"
        sleep "$_scc_delay"
        _scc_waited=$((_scc_waited + _scc_delay))
    done
    _scc_eff_b=$_scc_b
    if [ "$SC_REF_STATUS" = ok ]; then
        cp "$_scc_refdir/record.tsv" "$_scc_out/base.tsv"
        _scc_source="reference run $SC_REF_RUN attempt $SC_REF_ATTEMPT"
    elif [ "$_scc_cached" = 1 ]; then
        sc_defer_check "$_scc_out" "$_scc_b" "$SC_REF_STATUS"
        return 0
    elif [ "$SC_REF_STATUS" = api-error ]; then
        sc_log "no usable reference for $_scc_b ($SC_REF_STATUS):"
        sed 's/^/  /' "$_scc_refdir/reasons" >&2
        sc_fail "resolving reference for $_scc_b failed (api-error)"
    else
        sc_log "no usable reference for $_scc_b ($SC_REF_STATUS):"
        sed 's/^/  /' "$_scc_refdir/reasons" >&2
        if [ -f "$_scc_refdir/artifact/record.tsv" ]; then
            cp "$_scc_refdir/artifact/record.tsv" "$_scc_out/reference-rejected.tsv"
        fi
        _scc_orig_ref_status=$SC_REF_STATUS
        _scc_orig_ref_buildable=${SC_REF_PROVEN_BUILDABLE:-no}
        if sc_run_fallback "$_scc_b" "$_scc_t" "$_scc_out/base.tsv" base-fallback; then
            _scc_source="in-place fallback on this runner (reference $_scc_orig_ref_status)"
        elif [ "$_scc_orig_ref_buildable" = yes ]; then
            sc_fail "fallback measurement of $_scc_b failed (commit has a valid hosted reference that differs only in measurement identity; refusing to walk past buildable base)"
        elif [ "$_scc_orig_ref_status" = absent ] || [ "$_scc_orig_ref_status" = rejected ]; then
            if sc_walk_unbuildable_base "$_scc_b" "$_scc_t" "$_scc_out/head.tsv" "$_scc_out/base.tsv" \
                "$_scc_out/unbuildable-walk" base-fallback; then
                _scc_eff_b=$SC_EFF_BASE
                _scc_source=$SC_EFF_SOURCE
            else
                sc_fail "fallback measurement of $_scc_b failed: $SC_WALK_ERR"
            fi
        else
            sc_fail "fallback measurement of $_scc_b failed (reference $_scc_orig_ref_status)"
        fi
    fi
    # Whatever its source, M(base) must be a valid record of the effective
    # comparison base's commit and tree, measured with a compiler stamped with
    # that commit, comparable with M(T).
    _scc_msg=$(sc_record_validate "$_scc_out/base.tsv" gate base-fallback) ||
        sc_fail "invalid base measurement: $_scc_msg"
    [ "$(sc_record_get "$_scc_out/base.tsv" commit)" = "$_scc_eff_b" ] ||
        sc_fail "the base measurement is not of $_scc_eff_b"
    [ "$(sc_record_get "$_scc_out/base.tsv" tree)" = "$(sc_commit_tree "$_scc_eff_b")" ] ||
        sc_fail "the base measurement's tree is not the tree of $_scc_eff_b"
    [ "$(sc_record_get "$_scc_out/base.tsv" authority)" = hosted ] ||
        sc_fail "the base measurement is not from a GitHub-hosted runner"
    if [ -f "$_scc_out/reference-rejected.tsv" ] &&
        sc_record_validate "$_scc_out/reference-rejected.tsv" >/dev/null 2>&1 &&
        [ "$(sc_record_get "$_scc_out/reference-rejected.tsv" key.workspace)" = "$(sc_record_get "$_scc_out/base.tsv" key.workspace)" ]; then
        _scc_msg=$(sc_same_commit_binary "$_scc_out/reference-rejected.tsv" "$_scc_out/base.tsv") ||
            sc_fail "comparability failure: $_scc_msg"
    fi
    if ! _scc_diff=$(sc_records_comparable "$_scc_out/head.tsv" "$_scc_out/base.tsv"); then
        printf '%s\n' "$_scc_diff" >&2
        sc_fail "comparability failure: M(T) and M(B) have different measurement identities"
    fi

    # A harness change is explicit: the comparison base was measured with this PR's harness.
    _scc_procedure_change=no
    if [ "$(sc_procedure_hash_at "$_scc_eff_b")" != "$(sc_record_get "$_scc_out/head.tsv" procedure)" ]; then
        _scc_procedure_change=yes
    fi

    sc_gate_decide "$_scc_out/head.tsv" "$_scc_out/base.tsv" "$_scc_declared" > "$_scc_out/gate.tsv"
    _scc_status=$(sc_record_get "$_scc_out/gate.tsv" status)
    {
        sc_record_line schema "$SC_RESULT_SCHEMA"
        sc_record_line pr "$_scc_pr"
        sc_record_line head "$_scc_h"
        sc_record_line merge "$_scc_t"
        sc_record_line base "$_scc_eff_b"
        if [ "$_scc_eff_b" != "$_scc_b" ]; then
            sc_record_line merge_base "$_scc_b"
        fi
        sc_record_line m_merge "$(sc_record_get "$_scc_out/head.tsv" ir_count)"
        sc_record_line m_base "$(sc_record_get "$_scc_out/base.tsv" ir_count)"
        sc_record_line base_source "$_scc_source"
        sc_record_line reference_status "$SC_REF_STATUS"
        sc_record_line procedure_change "$_scc_procedure_change"
        cat "$_scc_out/gate.tsv"
        sc_record_line declaration_problems "${_scc_decl_problems:--}"
        sc_run_lines
    } > "$_scc_out/result.tsv.tmp"
    mv "$_scc_out/result.tsv.tmp" "$_scc_out/result.tsv"

    _scc_own_ir=$(sc_record_get "$_scc_out/gate.tsv" own)
    _scc_ppm=$(sc_record_get "$_scc_out/gate.tsv" own_ppm)
    _scc_routing=$(sc_record_get "$_scc_out/gate.tsv" routing)
    echo "[self-compile] $SC_METRIC main-relative check"
    echo "[self-compile]   tested merge T $_scc_t = base B $_scc_b + head H $_scc_h"
    if [ "$_scc_eff_b" != "$_scc_b" ]; then
        echo "[self-compile]   effective base A $_scc_eff_b (unbuildable merge base $_scc_b)"
    fi
    echo "[self-compile]   M(T) $(sc_record_get "$_scc_out/head.tsv" ir_count)"
    echo "[self-compile]   M(B) $(sc_record_get "$_scc_out/base.tsv" ir_count) from $_scc_source"
    echo "[self-compile]   own cost $(sc_signed "$_scc_own_ir") Ir ($_scc_ppm ppm); declared $_scc_declared; tolerance $SC_PR_GATE_PPM ppm"
    echo "[self-compile]   status $_scc_status; routing $_scc_routing"
    [ -f "$_scc_out/reference-rejected.tsv" ] &&
        echo "[self-compile]   rejected reference value, for comparison: $(sc_record_get "$_scc_out/reference-rejected.tsv" ir_count)"
    sc_summary "### self_compile own cost"
    sc_summary ""
    sc_summary "| | |"
    sc_summary "|---|---|"
    sc_summary "| tested merge T | \`$_scc_t\` (B \`$_scc_b\` + H \`$_scc_h\`) |"
    if [ "$_scc_eff_b" != "$_scc_b" ]; then
        sc_summary "| effective base A | \`$_scc_eff_b\` (unbuildable merge base \`$_scc_b\`) |"
    fi
    sc_summary "| M(T) | $(sc_record_get "$_scc_out/head.tsv" ir_count) |"
    sc_summary "| M(B) | $(sc_record_get "$_scc_out/base.tsv" ir_count), $_scc_source |"
    sc_summary "| own cost | $(sc_signed "$_scc_own_ir") Ir, $_scc_ppm ppm |"
    sc_summary "| declared | $_scc_declared |"
    sc_summary "| status | $_scc_status (tolerance $SC_PR_GATE_PPM ppm) |"
    sc_summary "| routing | $_scc_routing |"
    sc_summary "| harness change | $_scc_procedure_change |"
    if [ "$_scc_procedure_change" = yes ]; then
        echo "[self-compile]   this PR changes the measurement harness; M(B) was measured with it"
        sc_annotate warning "this PR changes the self_compile measurement harness (${SC_PROCEDURE_FILES}); reviewers assess the procedure change"
    fi
    _scc_rc=0
    if [ -n "$_scc_decl_problems" ]; then
        printf '%s\n' "$_scc_decl_problems" | sed 's/^/[self-compile] declaration: /' >&2
        sc_annotate error "declaration problems: $(printf '%s' "$_scc_decl_problems" | tr '\n' ';')"
        _scc_rc=1
    fi
    case "$_scc_status" in
        ok | declared-ok) ;;
        *)
            sc_annotate error "$_scc_status: own cost $(sc_signed "$_scc_own_ir") Ir ($_scc_ppm ppm) against $SC_PR_GATE_PPM ppm"
            _scc_rc=1
            ;;
    esac
    case "$_scc_routing" in
        non-routine) sc_annotate warning "own or declared cost above +5000 ppm: non-routine, needs a council disposition" ;;
        explain-improvement) sc_annotate warning "improvement beyond -5000 ppm: both reviewers must explain its source" ;;
    esac
    return "$_scc_rc"
}

sc_defer_check() {
    {
        sc_record_line base "$2"
        sc_record_line reference_status "$3"
    } > "$1/deferred.tsv"
    sc_log "deferring the self_compile check for $2 ($3)"
}

# --- reference ---------------------------------------------------------------------

sc_cmd_reference() {
    sc_require_actions reference
    _scr_out=$SC_OUT/reference
    _scr_msg=$(sc_record_validate "$SC_GATE_RECORD" gate) ||
        sc_fail "no valid self_compile gate record: $_scr_msg"
    [ "$(sc_record_get "$SC_GATE_RECORD" commit)" = "$(git rev-parse HEAD)" ] ||
        sc_fail "the gate record is not of the checkout"
    [ "$(sc_record_get "$SC_GATE_RECORD" authority)" = hosted ] ||
        sc_fail "a reference must come from a GitHub-hosted runner"
    mkdir -p "$_scr_out"
    cp "$SC_GATE_RECORD" "$_scr_out/record.tsv"
    if [ "${GITHUB_EVENT_NAME:-}" = push ]; then
        # Publish only what a consumer will accept from this job.
        _scr_problems=$(sc_reference_record_check "$_scr_out/record.tsv" "$_scr_out/record.tsv" \
            "$GITHUB_REPOSITORY" "${GITHUB_RUN_ID:-}" "${GITHUB_RUN_ATTEMPT:-}" \
            "$(git rev-parse HEAD)" gate) ||
            sc_fail "this push record would be rejected by consumers: $_scr_problems"
    else
        # A dry run publishes nothing a consumer accepts; prove that here.
        if sc_reference_record_check "$_scr_out/record.tsv" "$_scr_out/record.tsv" \
            "$GITHUB_REPOSITORY" "${GITHUB_RUN_ID:-}" "${GITHUB_RUN_ATTEMPT:-}" \
            "$(git rev-parse HEAD)" gate > "$_scr_out/dry-run-rejection.txt"; then
            sc_fail "a $GITHUB_EVENT_NAME record would be accepted as a reference"
        fi
        sc_log "dry run ($GITHUB_EVENT_NAME): consumers reject this record:"
        sed 's/^/  /' "$_scr_out/dry-run-rejection.txt" >&2
    fi
    sc_summary "### self_compile reference"
    sc_summary ""
    sc_summary "\`$(git rev-parse HEAD)\`: $(sc_record_get "$_scr_out/record.tsv" ir_count) Ir ($GITHUB_EVENT_NAME)"
    cat "$_scr_out/record.tsv"
}

# --- ledger ------------------------------------------------------------------------

# sc_fetch_pr_record COMMIT DEST
#   The merged PR's own CI result for COMMIT: its PR, final head H, that head's
#   latest successful CI run, and the run's self-compile-measurement artifact,
#   bound to each other. Writes DEST/pr.tsv, pr-head.tsv, pr-base.tsv, or
#   DEST/attribution-problem and fails.
sc_fetch_pr_record() {
    _sfpr_c=$1
    _sfpr_dest=$2
    mkdir -p "$_sfpr_dest/api"
    _sfpr_problem() {
        echo "$*" > "$_sfpr_dest/attribution-problem"
        return 1
    }
    sc_api "repos/$GITHUB_REPOSITORY/commits/$_sfpr_c/pulls" "$_sfpr_dest/api/pulls.json" ||
        { SC_LEDGER_INFRA="listing PRs of $_sfpr_c failed"; _sfpr_problem "API error listing PRs of $_sfpr_c"; return 1; }
    _sfpr_sel=$(sc_merged_prs "$_sfpr_dest/api/pulls.json" "$_sfpr_c")
    if [ -z "$_sfpr_sel" ]; then
        # GitHub can lose a merge's commit-to-PR association (#7851, c418b1041):
        # find the PR by the merge commit it records instead.
        _sfpr_scan_rc=0
        sc_scan_merged_prs "$_sfpr_c" "$_sfpr_dest/api" || _sfpr_scan_rc=$?
        case "$_sfpr_scan_rc" in
            0) _sfpr_sel=$(cat "$_sfpr_dest/api/merged-prs.tsv") ;;
            1)
                _sfpr_problem "no PR lists merge commit $_sfpr_c, and closed PRs did not reach its merge time within $SC_PR_SCAN_PAGES pages"
                return 1
                ;;
            *) SC_LEDGER_INFRA="listing closed PRs failed"; _sfpr_problem "API error listing closed PRs"; return 1 ;;
        esac
    fi
    [ -n "$_sfpr_sel" ] && [ "$(printf '%s\n' "$_sfpr_sel" | wc -l | tr -d ' ')" = 1 ] ||
        { _sfpr_problem "no single merged PR has merge commit $_sfpr_c"; return 1; }
    _sfpr_pr=$(printf '%s' "$_sfpr_sel" | cut -f1)
    _sfpr_h=$(printf '%s' "$_sfpr_sel" | cut -f2)
    sc_api "repos/$GITHUB_REPOSITORY/actions/workflows/$(basename "$SC_CI_WORKFLOW")/runs?event=pull_request&head_sha=$_sfpr_h&per_page=50" \
        "$_sfpr_dest/api/runs.json" ||
        { SC_LEDGER_INFRA="listing CI runs of $_sfpr_h failed"; _sfpr_problem "API error listing CI runs of $_sfpr_h"; return 1; }
    _sfpr_id=$(sc_select_pr_run "$_sfpr_dest/api/runs.json" "$GITHUB_REPOSITORY" "$_sfpr_h")
    [ -n "$_sfpr_id" ] || { _sfpr_problem "PR #$_sfpr_pr head $_sfpr_h has no successful CI run"; return 1; }
    sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$_sfpr_id/jobs?filter=all&per_page=100" \
        "$_sfpr_dest/api/jobs.json" ||
        { SC_LEDGER_INFRA="listing jobs of CI run $_sfpr_id failed"; _sfpr_problem "API error listing jobs of run $_sfpr_id"; return 1; }
    _sfpr_job_name=$SC_CI_JOB_NAME
    _sfpr_job=$(sc_job_latest "$_sfpr_dest/api/jobs.json" "$_sfpr_job_name")
    # Only a run with no CI lane jobs at all predates the lanes.
    if [ -z "$_sfpr_job" ] &&
        jq -e '[.jobs[] | select(.name | startswith("CI lane "))] | length == 0' "$_sfpr_dest/api/jobs.json" > /dev/null; then
        _sfpr_job_name=$SC_CI_LEGACY_JOB_NAME
        _sfpr_job=$(sc_job_latest "$_sfpr_dest/api/jobs.json" "$_sfpr_job_name")
    fi
    _sfpr_attempt=$(printf '%s' "$_sfpr_job" | cut -f1)
    [ "$(printf '%s' "$_sfpr_job" | cut -f2-3)" = "$(printf 'completed\tsuccess')" ] ||
        { _sfpr_problem "CI run $_sfpr_id: '$_sfpr_job_name' did not succeed in its latest attempt"; return 1; }
    sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$_sfpr_id/artifacts?name=$SC_MEASUREMENT_ARTIFACT&per_page=100" \
        "$_sfpr_dest/api/artifacts.json" ||
        { SC_LEDGER_INFRA="listing artifacts of CI run $_sfpr_id failed"; _sfpr_problem "API error listing artifacts of run $_sfpr_id"; return 1; }
    _sfpr_art=$(sc_select_artifact "$_sfpr_dest/api/artifacts.json" "$SC_MEASUREMENT_ARTIFACT" "$_sfpr_id")
    [ -n "$_sfpr_art" ] ||
        { _sfpr_problem "CI run $_sfpr_id has no unexpired $SC_MEASUREMENT_ARTIFACT artifact"; return 1; }
    sc_download_artifact "$_sfpr_art" "$_sfpr_dest/artifact" ||
        { SC_LEDGER_INFRA="downloading $SC_MEASUREMENT_ARTIFACT from run $_sfpr_id failed"; _sfpr_problem "download failed"; return 1; }
    _sfpr_a=$_sfpr_dest/artifact
    for _sfpr_f in result.tsv head.tsv base.tsv; do
        [ -f "$_sfpr_a/$_sfpr_f" ] || { _sfpr_problem "the PR artifact lacks $_sfpr_f"; return 1; }
    done
    _sfpr_bind_problems=$(sc_pr_record_binding "$_sfpr_a" "$_sfpr_pr" "$_sfpr_h" "$_sfpr_id" "$_sfpr_attempt" "$GITHUB_REPOSITORY") ||
        { _sfpr_problem "$_sfpr_bind_problems"; return 1; }
    cp "$_sfpr_a/result.tsv" "$_sfpr_dest/pr.tsv"
    cp "$_sfpr_a/head.tsv" "$_sfpr_dest/pr-head.tsv"
    cp "$_sfpr_a/base.tsv" "$_sfpr_dest/pr-base.tsv"
}

# sc_scan_merged_prs COMMIT DEST  ->  DEST/merged-prs.tsv, the merged PRs into
# main (`number<TAB>head`) whose recorded merge commit is COMMIT, from closed
# PRs listed newest-updated first back to a day before COMMIT's commit time:
# a PR is never last updated before it merged. Returns 1 when the listing does
# not reach that time within SC_PR_SCAN_PAGES pages, 2 on an API error.
sc_scan_merged_prs() {
    _ssmp_t=$(git log -1 --format=%ct "$1" 2>/dev/null) && sc_is_count "$_ssmp_t" || return 1
    _ssmp_since=$((_ssmp_t - 86400))
    : > "$2/merged-prs.all"
    _ssmp_page=1
    while [ "$_ssmp_page" -le "$SC_PR_SCAN_PAGES" ]; do
        _ssmp_json=$2/closed-prs-$_ssmp_page.json
        sc_api "repos/$GITHUB_REPOSITORY/pulls?state=closed&base=main&sort=updated&direction=desc&per_page=$SC_PR_SCAN_PER_PAGE&page=$_ssmp_page" \
            "$_ssmp_json" || return 2
        jq -e 'type == "array"' "$_ssmp_json" >/dev/null 2>&1 || return 2
        sc_merged_prs "$_ssmp_json" "$1" >> "$2/merged-prs.all"
        if sc_pr_page_ends "$_ssmp_json" "$SC_PR_SCAN_PER_PAGE" "$_ssmp_since"; then
            sort -u "$2/merged-prs.all" > "$2/merged-prs.tsv"
            return 0
        fi
        _ssmp_page=$((_ssmp_page + 1))
    done
    return 1
}

# sc_pr_record_binding DIR PR HEAD RUN ATTEMPT REPO
#   The PR artifact must describe that PR's final head, be produced by that
#   run attempt, and its records must measure its tested merge and base.
sc_pr_record_binding() {
    _sprb=$1
    _sprb_status=0
    _sprb_check() {
        if [ "$(sc_record_get "$_sprb/$1" "$2" 2>/dev/null || true)" != "$3" ]; then
            echo "$1 $2 is '$(sc_record_get "$_sprb/$1" "$2" 2>/dev/null || true)', expected '$3'"
            _sprb_status=1
        fi
    }
    _sprb_check result.tsv schema "$SC_RESULT_SCHEMA"
    _sprb_check result.tsv pr "$2"
    _sprb_check result.tsv head "$3"
    _sprb_check result.tsv run.id "$4"
    _sprb_check result.tsv run.attempt "$5"
    if ! sc_same_repository "$(sc_record_get "$_sprb/result.tsv" run.repository 2>/dev/null || true)" "$6"; then
        echo "result.tsv run.repository is '$(sc_record_get "$_sprb/result.tsv" run.repository 2>/dev/null || true)', expected '$6'"
        _sprb_status=1
    fi
    _sprb_check result.tsv run.event pull_request
    _sprb_check head.tsv commit "$(sc_record_get "$_sprb/result.tsv" merge 2>/dev/null || true)"
    _sprb_check base.tsv commit "$(sc_record_get "$_sprb/result.tsv" base 2>/dev/null || true)"
    _sprb_check head.tsv run.id "$4"
    _sprb_check head.tsv run.attempt "$5"
    if ! _sprb_m=$(sc_record_validate "$_sprb/head.tsv" gate); then echo "$_sprb_m"; _sprb_status=1; fi
    if ! _sprb_m=$(sc_record_validate "$_sprb/base.tsv"); then echo "$_sprb_m"; _sprb_status=1; fi
    return "$_sprb_status"
}

# sc_this_runner_record DEST LIKE  ->  the identity a measurement taken on
# this runner of the checkout would have, with LIKE's measured argv.
sc_this_runner_record() {
    [ "${TYPELISP_SELF_COMPILE_TOOLS_READY:-}" = true ] ||
        sc_fail "install the shared Linux instruction-count tools before probing the ledger runner"
    {
        sc_record_line schema "$SC_RECORD_SCHEMA"
        sc_record_line metric "$SC_METRIC"
        sc_record_line argv_normalized "$(sc_record_get "$2" argv_normalized)"
        sc_record_line cwd "$(pwd -P)"
        sc_record_line env LC_ALL=C
        sc_record_line procedure "$(sc_procedure_hash)"
        sc_identity_lines
    } > "$1"
}

# sc_ledger_measure_pair_here C P DEST
#   Measure C (the checkout) and P on this runner, keeping the records they
#   replace as *-reference.tsv. Returns 3 on a measurement failure.
sc_ledger_measure_pair_here() {
    if [ -f "$3/landed.tsv" ]; then
        cp "$3/landed.tsv" "$3/landed-reference.tsv"
    fi
    if [ -f "$3/parent.tsv" ]; then
        cp "$3/parent.tsv" "$3/parent-reference.tsv"
    fi
    env -u TYPELISP_BIN sh scripts/ci-verify.sh --gates linux-self-compile-measurement >&2 ||
        { echo "measuring $1 on the ledger runner failed" > "$3/measurement-problem"; return 3; }
    cp "$SC_GATE_RECORD" "$3/landed.tsv"
    sc_run_fallback "$2" "$1" "$3/parent.tsv" parent-fallback ||
        { echo "measuring $2 on the ledger runner failed" > "$3/measurement-problem"; return 3; }
}

# sc_ledger_pair_references C P DEST WORK
#   Validate C's reference and resolve P's comparable reference without probing
#   this runner. Sets SC_PAIR_SOURCE and SC_REF_STATUS. Returns 1 for an
#   infrastructure failure, 2 for provenance, or 4 when measurement is needed.
sc_ledger_pair_references() {
    _slp_c=$1
    _slp_p=$2
    _slp_dest=$3
    _slp_work=$4
    mkdir -p "$_slp_dest" "$_slp_work"
    sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/artifacts?name=$SC_REFERENCE_ARTIFACT&per_page=100" \
        "$_slp_work/this-run-artifacts.json" ||
        { SC_LEDGER_INFRA="listing this run's artifacts failed"; return 1; }
    _slp_art=$(sc_select_artifact "$_slp_work/this-run-artifacts.json" "$SC_REFERENCE_ARTIFACT" "$GITHUB_RUN_ID")
    [ -n "$_slp_art" ] ||
        { echo "this run has no $SC_REFERENCE_ARTIFACT artifact" > "$_slp_dest/provenance-problem"; return 2; }
    sc_download_artifact "$_slp_art" "$_slp_work/this-run" ||
        { SC_LEDGER_INFRA="downloading this run's reference failed"; return 1; }
    # This job needs the measurement job, but GitHub's jobs listing can still
    # show it unfinished for a few seconds (#9620): re-list until it reports a
    # conclusion, for at most SC_JOB_SETTLE_SECONDS.
    _slp_waited=0
    while :; do
        sc_api "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/jobs?filter=all&per_page=100" \
            "$_slp_work/this-run-jobs.json" ||
            { SC_LEDGER_INFRA="listing this run's jobs failed"; return 1; }
        _slp_job=$(sc_job_latest "$_slp_work/this-run-jobs.json" "$SC_REFERENCE_JOB_NAME")
        _slp_status=$(printf '%s' "$_slp_job" | cut -f2)
        _slp_conclusion=$(printf '%s' "$_slp_job" | cut -f3)
        if [ "$_slp_status" = completed ] && [ -n "$_slp_conclusion" ]; then
            break
        fi
        # Each wait is the poll interval, at least 1 s and at most the time
        # left, so the listings end at SC_JOB_SETTLE_SECONDS for any interval.
        _slp_step=$((SC_JOB_SETTLE_SECONDS - _slp_waited))
        [ "$_slp_step" -gt 0 ] || break
        [ "$SC_POLL_SECONDS" -ge "$_slp_step" ] || _slp_step=$SC_POLL_SECONDS
        [ "$_slp_step" -gt 0 ] || _slp_step=1
        sleep "$_slp_step"
        _slp_waited=$((_slp_waited + _slp_step))
    done
    [ "$_slp_status/$_slp_conclusion" = completed/success ] || {
        echo "this run's '$SC_REFERENCE_JOB_NAME' job did not succeed (last listed after ${_slp_waited}s: status ${_slp_status:-none}, conclusion ${_slp_conclusion:-none})" \
            > "$_slp_dest/provenance-problem"
        return 2
    }
    _slp_msg=$(sc_reference_record_check "$_slp_work/this-run/record.tsv" "$_slp_work/this-run/record.tsv" \
        "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID" "$(printf '%s' "$_slp_job" | cut -f1)" "$_slp_c" gate) ||
        { echo "$_slp_msg" > "$_slp_dest/provenance-problem"; return 2; }
    cp "$_slp_work/this-run/record.tsv" "$_slp_dest/landed.tsv"
    _slp_waited=0
    while :; do
        sc_resolve_reference "$_slp_p" "$_slp_dest/landed.tsv" "$_slp_work/parent-reference-$_slp_waited"
        _slp_delay=$(sc_reference_poll_delay "$SC_REF_STATUS" "$_slp_waited" \
            "$SC_WAIT_SECONDS" "$SC_POLL_SECONDS") || break
        sleep "$_slp_delay"
        _slp_waited=$((_slp_waited + _slp_delay))
    done
    if [ "$SC_REF_STATUS" = ok ]; then
        cp "$_slp_work/parent-reference-$_slp_waited/record.tsv" "$_slp_dest/parent.tsv"
        SC_PAIR_SOURCE="references (parent run $SC_REF_RUN)"
        return 0
    fi
    if [ "$SC_REF_STATUS" = api-error ]; then
        SC_LEDGER_INFRA="resolving the parent reference failed"
        return 1
    fi
    # No runner identity is needed until the workflow has installed its tools.
    return 4
}

# Continue the prepared pair after the shared package action has succeeded.
sc_ledger_pair_measure() {
    _slp_c=$1
    _slp_p=$2
    _slp_dest=$3
    _slp_work=$4
    _slp_orig_ref_status=$SC_REF_STATUS
    _slp_orig_ref_buildable=${SC_REF_PROVEN_BUILDABLE:-no}
    SC_EFF_PARENT=$_slp_p
    sc_this_runner_record "$_slp_work/this-runner.tsv" "$_slp_dest/landed.tsv"
    if sc_records_comparable "$_slp_dest/landed.tsv" "$_slp_work/this-runner.tsv" > "$_slp_work/runner-differences"; then
        if sc_run_fallback "$_slp_p" "$_slp_c" "$_slp_dest/parent.tsv" parent-fallback; then
            SC_PAIR_SOURCE="parent measured on the ledger runner (parent reference $_slp_orig_ref_status)"
            return 0
        fi
        if [ "$_slp_orig_ref_buildable" = yes ]; then
            echo "measuring $_slp_p on the ledger runner failed (parent has a valid hosted reference that differs only in measurement identity; refusing to walk past buildable parent)" > "$_slp_dest/measurement-problem"
            return 3
        fi
        if [ "$_slp_orig_ref_status" = absent ] || [ "$_slp_orig_ref_status" = rejected ]; then
            _slp_wrc=0
            sc_walk_unbuildable_base "$_slp_p" "$_slp_c" "$_slp_dest/landed.tsv" "$_slp_dest/parent.tsv" \
                "$_slp_work/unbuildable-walk" parent-fallback || _slp_wrc=$?
            if [ "$_slp_wrc" -eq 0 ]; then
                SC_EFF_PARENT=$SC_EFF_BASE
                SC_PAIR_SOURCE=$SC_EFF_SOURCE
                return 0
            elif [ "$_slp_wrc" -eq 1 ]; then
                SC_LEDGER_INFRA=$SC_WALK_ERR
                return 1
            fi
            echo "measuring $_slp_p on the ledger runner failed: $SC_WALK_ERR" > "$_slp_dest/measurement-problem"
            return 3
        fi
        echo "measuring $_slp_p on the ledger runner failed" > "$_slp_dest/measurement-problem"
        return 3
    else
        if sc_ledger_measure_pair_here "$_slp_c" "$_slp_p" "$_slp_dest"; then
            SC_PAIR_SOURCE="parent and commit measured on the ledger runner (reference not comparable here)"
            return 0
        fi
        if [ -f "$_slp_dest/landed.tsv" ] &&
            sc_record_validate "$_slp_dest/landed.tsv" >/dev/null 2>&1 &&
            [ "$(sc_record_get "$_slp_dest/landed.tsv" commit)" = "$_slp_c" ] &&
            sc_records_comparable "$_slp_dest/landed.tsv" "$_slp_work/this-runner.tsv" >/dev/null 2>&1; then
            if [ "$_slp_orig_ref_buildable" = yes ]; then
                echo "measuring $_slp_p on the ledger runner failed (parent has a valid hosted reference that differs only in measurement identity; refusing to walk past buildable parent)" > "$_slp_dest/measurement-problem"
                return 3
            fi
            if [ "$_slp_orig_ref_status" = absent ] || [ "$_slp_orig_ref_status" = rejected ]; then
                _slp_wrc=0
                sc_walk_unbuildable_base "$_slp_p" "$_slp_c" "$_slp_dest/landed.tsv" "$_slp_dest/parent.tsv" \
                    "$_slp_work/unbuildable-walk" parent-fallback || _slp_wrc=$?
                if [ "$_slp_wrc" -eq 0 ]; then
                    SC_EFF_PARENT=$SC_EFF_BASE
                    SC_PAIR_SOURCE="$SC_EFF_SOURCE (commit re-measured on the ledger runner)"
                    return 0
                elif [ "$_slp_wrc" -eq 1 ]; then
                    SC_LEDGER_INFRA=$SC_WALK_ERR
                    return 1
                fi
                echo "measuring $_slp_p on the ledger runner failed: $SC_WALK_ERR" > "$_slp_dest/measurement-problem"
                return 3
            fi
        fi
        return 3
    fi
}

# sc_fetch_pr_head PR_HEAD PR_NUM  ->  ensure PR_HEAD is available locally,
# falling back to refs/pull/<PR>/head when a bare-SHA fetch fails.
sc_fetch_pr_head() {
    _sfph_h=$1
    _sfph_pr=$2
    git cat-file -e "$_sfph_h^{commit}" 2>/dev/null && return 0
    if git fetch --no-tags origin "$_sfph_h" >/dev/null 2>&1 &&
        git cat-file -e "$_sfph_h^{commit}" 2>/dev/null; then
        return 0
    fi
    case "$_sfph_pr" in
        "" | *[!0-9]*) return 1 ;;
    esac
    git fetch --no-tags origin "refs/pull/$_sfph_pr/head" >/dev/null 2>&1 &&
        git cat-file -e "$_sfph_h^{commit}" 2>/dev/null
}

# sc_ledger_reproduce_head TARGET_COMMIT HEAD_COMMIT DEST BASE PR_HEAD PR_NUM TESTED_TREE
#   Measure the PR's tested merge T as DEST/rep-head.tsv in the landed identity:
#   reuse DEST/landed.tsv when TARGET_COMMIT has TESTED_TREE, otherwise rebuild
#   T with git merge-tree and measure it via sc_run_fallback seeded at BASE.
sc_ledger_reproduce_head() {
    _slrh_target=$1
    _slrh_head=$2
    _slrh_dest=$3
    _slrh_b=$4
    _slrh_h=$5
    _slrh_pr=$6
    _slrh_tt=$7
    _slrh_problem() {
        echo "$*" > "$_slrh_dest/reproduction-problem"
        return 1
    }
    if [ "$_slrh_tt" = "$(sc_commit_tree "$_slrh_target")" ]; then
        cp "$_slrh_dest/landed.tsv" "$_slrh_dest/rep-head.tsv"
        sc_record_line reproduction "T measured as the landed commit (same tree)" >> "$_slrh_dest/reproduction"
        return 0
    fi
    git cat-file -e "$_slrh_b^{commit}" 2>/dev/null ||
        git fetch --no-tags origin "$_slrh_b" >/dev/null 2>&1 ||
        { _slrh_problem "cannot fetch the tested base $_slrh_b"; return 1; }
    sc_fetch_pr_head "$_slrh_h" "$_slrh_pr" ||
        { _slrh_problem "cannot fetch the PR head $_slrh_h"; return 1; }
    _slrh_tree=$(git merge-tree --write-tree "$_slrh_b" "$_slrh_h" 2>/dev/null | sed -n 1p) ||
        { _slrh_problem "the tested merge of $_slrh_b and $_slrh_h does not rebuild cleanly"; return 1; }
    [ "$_slrh_tree" = "$_slrh_tt" ] ||
        { _slrh_problem "the rebuilt merge tree $_slrh_tree is not the tested tree $_slrh_tt"; return 1; }
    _slrh_t=$(GIT_AUTHOR_NAME=self-compile GIT_AUTHOR_EMAIL=self-compile@invalid \
        GIT_COMMITTER_NAME=self-compile GIT_COMMITTER_EMAIL=self-compile@invalid \
        git commit-tree "$_slrh_tree" -p "$_slrh_b" -p "$_slrh_h" -m "self-compile ledger: rebuilt tested merge") ||
        { _slrh_problem "could not record the rebuilt tested merge"; return 1; }
    sc_run_fallback "$_slrh_t" "$_slrh_head" "$_slrh_dest/rep-head.tsv" head-reproduction "$_slrh_b" ||
        { _slrh_problem "measuring the rebuilt tested merge on the ledger runner failed"; return 1; }
    sc_record_line reproduction "T rebuilt as $_slrh_t (tree $_slrh_tree)" >> "$_slrh_dest/reproduction"
}

# sc_ledger_reproduce C DEST WORK
#   The merged PR's T and B were measured in an identity that differs from the
#   landed pair's. Reproduce them on this runner in one identity with the pair
#   (re-measuring the pair here first when it is not of this runner): B in
#   place, and T as the landed commit when the trees are equal, otherwise
#   rebuilt with git merge-tree from B and the PR head and checked against the
#   recorded tested tree. Writes DEST/rep-head.tsv and DEST/rep-base.tsv, or
#   DEST/reproduction-problem and fails.
sc_ledger_reproduce() {
    _slr_c=$1
    _slr_dest=$2
    _slr_work=$3
    _slr_problem() {
        echo "$*" > "$_slr_dest/reproduction-problem"
        return 1
    }
    mkdir -p "$_slr_work" ||
        { _slr_problem "cannot create the reproduction work directory"; return 1; }
    sc_this_runner_record "$_slr_work/reproduce-runner.tsv" "$_slr_dest/landed.tsv" ||
        { _slr_problem "cannot describe this runner's identity"; return 1; }
    if ! sc_records_comparable "$_slr_dest/landed.tsv" "$_slr_work/reproduce-runner.tsv" >/dev/null; then
        sc_ledger_measure_pair_here "$_slr_c" "$(cat "$_slr_dest/parent")" "$_slr_dest" ||
            { _slr_problem "measuring the pair on the ledger runner failed"; return 1; }
        SC_PAIR_SOURCE="parent and commit measured on the ledger runner (to reproduce the PR comparison)"
        if sc_ledger_pr_comparable "$_slr_dest"; then
            return 0
        fi
    fi
    sc_ledger_reproduce_pr "$_slr_c" "$_slr_c" "$_slr_dest"
}

sc_ledger_pr_comparable() {
    sc_records_comparable "$1/pr-head.tsv" "$1/landed.tsv" >/dev/null &&
        sc_records_comparable "$1/pr-base.tsv" "$1/landed.tsv" >/dev/null
}

# sc_ledger_reproduce_pr TARGET CHECKOUT INPUTS
#   Reproduce the tested PR pair without altering the measured landed pair.
sc_ledger_reproduce_pr() {
    _slrp_dir=$3
    _slrp_b=$(sc_record_get "$_slrp_dir/pr.tsv" base) &&
        _slrp_merge_b=$(sc_record_get "$_slrp_dir/pr.tsv" merge_base 2>/dev/null || printf '%s' "$_slrp_b") &&
        _slrp_h=$(sc_record_get "$_slrp_dir/pr.tsv" head) &&
        _slrp_pr=$(sc_record_get "$_slrp_dir/pr.tsv" pr) &&
        _slrp_tt=$(sc_record_get "$_slrp_dir/pr-head.tsv" tree) &&
        sc_is_sha "$_slrp_b" && sc_is_sha "$_slrp_merge_b" && sc_is_sha "$_slrp_h" && sc_is_sha "$_slrp_tt" || {
            echo "the PR record lacks its tested base, head or tree" > "$_slrp_dir/reproduction-problem"
            return 1
        }
    sc_run_fallback "$_slrp_b" "$2" "$_slrp_dir/rep-base.tsv" base-fallback || {
        echo "measuring the tested base $_slrp_b on the ledger runner failed" > "$_slrp_dir/reproduction-problem"
        return 1
    }
    sc_ledger_reproduce_head "$1" "$2" "$_slrp_dir" "$_slrp_merge_b" "$_slrp_h" "$_slrp_pr" "$_slrp_tt"
}

# sc_ledger_attach_pr PR_DIR IN PARENT  ->  the merged PR's records in the
# entry inputs IN, with the merges between its tested base and PARENT.
sc_ledger_attach_pr() {
    cp "$1/pr.tsv" "$1/pr-head.tsv" "$1/pr-base.tsv" "$2/"
    _slap_b=$(sc_record_get "$2/pr.tsv" base)
    if git merge-base --is-ancestor "$_slap_b" "$3" 2>/dev/null; then
        git log --first-parent --format=%H "$_slap_b..$3" > "$2/merges-between"
    fi
}

# sc_ledger_binary_checks IN  ->  IN/binary-problem names every pair of held
# records whose compiler bytes disagree; sc_same_commit_binary applies only to
# one commit built with the same as/ld at the same workspace.
sc_ledger_binary_checks() {
    _slbc_records=
    for _slbc_kind in landed-reference landed parent-reference parent pr-head pr-base rep-head rep-base; do
        [ -f "$1/$_slbc_kind.tsv" ] && _slbc_records="$_slbc_records $_slbc_kind"
    done
    _slbc_rest=$_slbc_records
    for _slbc_one in $_slbc_records; do
        _slbc_rest=${_slbc_rest# }
        _slbc_rest=${_slbc_rest#"$_slbc_one"}
        for _slbc_two in $_slbc_rest; do
            if ! _slbc_msg=$(sc_same_commit_binary "$1/$_slbc_one.tsv" "$1/$_slbc_two.tsv"); then
                echo "$_slbc_one/$_slbc_two: $_slbc_msg" >> "$1/binary-problem"
            fi
        done
    done
}

# sc_ledger_walk_line COMMIT WORK  ->  one sc_chain_plan line for an ancestor,
# downloading its ledger artifact into WORK when there is one.
sc_ledger_walk_line() {
    _slwl_x=$1
    _slwl_dest=$2
    if ! git cat-file -e "$_slwl_x:$SC_REFERENCE_WORKFLOW" 2>/dev/null; then
        printf '%s\tno\tnone\tnone\tno\n' "$_slwl_x"
        return 0
    fi
    _slwl_checkpoint=no
    if [ -f "$SC_CHECKPOINT_FILE" ] && sc_account_valid "$SC_CHECKPOINT_FILE" "$_slwl_x"; then
        _slwl_checkpoint=yes
    fi
    sc_fetch_run_artifact ledger "$_slwl_x" "$SC_LEDGER_JOB_NAME" "$SC_LEDGER_ARTIFACT" "$_slwl_dest"
    _slwl_account=none
    _slwl_entry=missing
    case "$SC_RUN_STATUS" in
        absent) _slwl_entry=zero-run ;;
        queued | in_progress) _slwl_entry=pending ;;
        api-error) echo "reading the ledger of $_slwl_x failed" > "$_slwl_dest/api-error" ;;
        ok)
            _slwl_a=$_slwl_dest/artifact
            if [ "$(sc_record_get "$_slwl_a/producer.tsv" commit 2>/dev/null || true)" = "$_slwl_x" ] &&
                [ "$(sc_record_get "$_slwl_a/producer.tsv" run.id 2>/dev/null || true)" = "$SC_RUN_ID" ] &&
                [ "$(sc_record_get "$_slwl_a/producer.tsv" run.attempt 2>/dev/null || true)" = "$SC_RUN_ATTEMPT" ]; then
                if [ "$(sc_record_get "$_slwl_a/entry.tsv" commit 2>/dev/null || true)" = "$_slwl_x" ]; then
                    _slwl_entry=present
                fi
                if [ -f "$_slwl_a/account.tsv" ] && sc_account_valid "$_slwl_a/account.tsv" "$_slwl_x"; then
                    _slwl_account=complete
                fi
            fi
            ;;
    esac
    # A merge of the reviewed gap list without its own entry is reconstructed
    # by this ledger (sc_ledger_listed_entries).
    if [ "$_slwl_entry" != present ] && [ "$SC_RUN_STATUS" != api-error ] && sc_listed_gap "$_slwl_x"; then
        _slwl_entry=listed
    fi
    printf '%s\tyes\t%s\t%s\t%s\n' "$_slwl_x" "$_slwl_account" "$_slwl_entry" "$_slwl_checkpoint"
}

# sc_listed_gap COMMIT  ->  succeeds when the reviewed checkpoint lists COMMIT
# (`gap<TAB>commit<TAB>reference`): a merge whose push runs can no longer
# produce its ledger entry.
sc_listed_gap() {
    [ -f "$SC_CHECKPOINT_FILE" ] &&
        awk -F '\t' -v c="$1" '{ sub(/\r$/, "") } $1 == "gap" && $2 == c && NF >= 3 { f = 1 } END { exit !f }' \
            "$SC_CHECKPOINT_FILE"
}

# sc_ledger_listed_record KIND COMMIT CANDIDATE RUNNER DEST  ->  copies
#   CANDIDATE to DEST when it is a valid record of COMMIT comparable with this
#   runner's identity RUNNER.
sc_ledger_listed_record() {
    [ -f "$3" ] &&
        sc_record_validate "$3" gate parent-fallback >/dev/null &&
        [ "$(sc_record_get "$3" commit)" = "$2" ] &&
        [ "$(sc_record_get "$3" tree)" = "$(sc_commit_tree "$2")" ] &&
        sc_records_comparable "$3" "$4" >/dev/null &&
        cp "$3" "$5" &&
        echo "$1" > "$5.source"
}

# sc_ledger_listed_measure COMMIT HEAD DEST WORK  ->  measures COMMIT on this
#   runner when the run's budget allows; returns 3 when it does not. Prints
#   nothing on stdout: the caller's stdout is the ledger's problem text, so
#   the fallback's stage0 and build log goes to stderr.
sc_ledger_listed_measure() {
    _sllm_n=$(cat "$4/measured" 2>/dev/null || echo 0)
    if [ "$_sllm_n" -ge "$SC_LISTED_MEASURE_LIMIT" ] ||
        [ $(($(date +%s) - SC_LEDGER_STARTED)) -ge "$SC_LISTED_DEADLINE_SECONDS" ]; then
        return 3
    fi
    echo $((_sllm_n + 1)) > "$4/measured"
    sc_run_fallback "$1" "$2" "$3" parent-fallback >&2 || return 2
    echo "measured on the ledger runner" > "$3.source"
}

# sc_ledger_listed_entries PLAN HEAD WORK OUT
#   Each `listed` merge of the plan, oldest first, gets its entry: carried from
#   the newest accepted ledger artifact of the walk that uploaded it, with its
#   M(p) record, or rebuilt here. M(m) is m's own verified reference, else the
#   boundary its child's entry measured, else measured on this runner; M(m^1)
#   is the previous merge's record, else m^1's reference, else measured.
#   Attribution, comparability and the step follow the ordinary entry. Every listed entry is uploaded to OUT/listed so
#   the next run carries it. Prints a problem; returns 1 on API errors, 2 on
#   invalid evidence and 3 when the measurement budget ran out.
sc_ledger_listed_entries() (
    _slle_plan=$1
    _slle_head=$2
    _slle_work=$3/listed
    _slle_out=$4
    mkdir -p "$_slle_work" "$_slle_out/listed" || return 2
    [ "${TYPELISP_SELF_COMPILE_TOOLS_READY:-}" = true ] &&
        sc_this_runner_record "$_slle_work/runner.tsv" "$_slle_out/entry-inputs/landed.tsv" || {
            echo "the listed gap needs this runner's measurement identity"
            return 2
        }
    _slle_runner=$_slle_work/runner.tsv
    awk -F '\t' '$1 == "gap" || $1 == "listed" { print $1 " " $2 }' "$_slle_plan" > "$_slle_work/order"
    # Only artifacts the walk accepted (their producer is this commit's run
    # attempt) can carry a listed entry.
    _slle_walked=$(awk -F '\t' '$4 == "present" { print $1 }' "$_slle_out/walk.tsv")
    _slle_prev=
    _slle_prev_landed=
    while read -r _slle_kind _slle_m; do
        if [ "$_slle_kind" = gap ]; then
            _slle_prev=$_slle_m
            if [ "$_slle_m" = "$_slle_head" ]; then
                _slle_prev_landed=$_slle_out/entry-inputs/landed.tsv
            else
                _slle_prev_landed=$3/walk/$_slle_m/artifact/entry-inputs/landed.tsv
            fi
            continue
        fi
        _slle_d=$_slle_work/$_slle_m
        _slle_in=$_slle_d/inputs
        mkdir -p "$_slle_in" || return 2
        _slle_p=$(sc_first_parent "$_slle_m") || return 2
        _slle_carried=
        for _slle_x in $_slle_walked; do
            _slle_c=$3/walk/$_slle_x/artifact/listed/$_slle_m
            if [ -f "$_slle_c/entry.tsv" ] &&
                [ "$(sc_record_get "$_slle_c/entry.tsv" commit)" = "$_slle_m" ] &&
                [ "$(sc_record_get "$_slle_c/entry.tsv" parent)" = "$_slle_p" ] &&
                [ "$(sc_record_get "$_slle_c/landed.tsv" commit)" = "$_slle_m" ] &&
                [ "$(sc_record_get "$_slle_c/landed.tsv" ir_count)" = "$(sc_record_get "$_slle_c/entry.tsv" m_commit)" ]; then
                cp "$_slle_c/entry.tsv" "$_slle_d/entry.tsv" &&
                    cp "$_slle_c/landed.tsv" "$_slle_in/landed.tsv" || return 2
                if [ -f "$_slle_c/parent.tsv" ]; then
                    cp "$_slle_c/parent.tsv" "$_slle_in/parent.tsv" || return 2
                fi
                _slle_carried=$_slle_x
                break
            fi
        done
        if [ -z "$_slle_carried" ]; then
            sc_ledger_repair_parent "$_slle_m" /dev/null "$_slle_in" || return 2
            # M(m): its own reference first; a listed merge never measures what
            # its own run already published.
            sc_resolve_reference "$_slle_m" "$_slle_runner" "$_slle_d/reference"
            [ "$SC_REF_STATUS" != api-error ] || { echo "resolving the reference of $_slle_m failed"; return 1; }
            if [ "$SC_REF_STATUS" = ok ]; then
                cp "$_slle_d/reference/record.tsv" "$_slle_in/landed.tsv" &&
                    echo "reference (run $SC_REF_RUN)" > "$_slle_in/landed.tsv.source" || return 2
            else
                _slle_child=$(awk -v m="$_slle_m" 'found { print $2; exit } $2 == m { found = 1 }' "$_slle_work/order")
                _slle_cdir=$3/walk/$_slle_child/artifact
                [ "$_slle_child" != "$_slle_head" ] || _slle_cdir=$_slle_out
                if [ -n "$_slle_child" ] &&
                    [ "$(sc_record_get "$_slle_cdir/entry.tsv" parent 2>/dev/null || true)" = "$_slle_m" ] &&
                    [ "$(sc_record_get "$_slle_cdir/entry-inputs/parent.tsv" ir_count 2>/dev/null || true)" = "$(sc_record_get "$_slle_cdir/entry.tsv" m_parent 2>/dev/null || true)" ] &&
                    sc_ledger_listed_record "parent record of $_slle_child" "$_slle_m" \
                        "$_slle_cdir/entry-inputs/parent.tsv" "$_slle_runner" "$_slle_in/landed.tsv"; then
                    :
                else
                    _slle_rc=0
                    sc_ledger_listed_measure "$_slle_m" "$_slle_head" "$_slle_in/landed.tsv" "$_slle_work" || _slle_rc=$?
                    case "$_slle_rc" in
                        0) ;;
                        3)
                            echo "$(awk '$1 == "listed"' "$_slle_work/order" | wc -l | tr -d ' ') listed merges; the measurement budget of this run stopped at $_slle_m"
                            return 3
                            ;;
                        *) echo "could not measure the listed merge $_slle_m"; return 2 ;;
                    esac
                fi
            fi
            # M(m^1)
            if [ "$_slle_prev" = "$_slle_p" ] &&
                sc_ledger_listed_record "record of the previous merge" "$_slle_p" "$_slle_prev_landed" \
                    "$_slle_runner" "$_slle_in/parent.tsv"; then
                :
            else
                sc_resolve_reference "$_slle_p" "$_slle_runner" "$_slle_d/parent-reference"
                [ "$SC_REF_STATUS" != api-error ] || { echo "resolving the reference of $_slle_p failed"; return 1; }
                if [ "$SC_REF_STATUS" = ok ]; then
                    cp "$_slle_d/parent-reference/record.tsv" "$_slle_in/parent.tsv" &&
                        echo "reference (run $SC_REF_RUN)" > "$_slle_in/parent.tsv.source" || return 2
                else
                    _slle_rc=0
                    sc_ledger_listed_measure "$_slle_p" "$_slle_head" "$_slle_in/parent.tsv" "$_slle_work" || _slle_rc=$?
                    case "$_slle_rc" in
                        0) ;;
                        3) echo "the measurement budget of this run stopped at $_slle_p, the parent of $_slle_m"; return 3 ;;
                        *) echo "could not measure $_slle_p, the parent of $_slle_m"; return 2 ;;
                    esac
                fi
            fi
            # Attribution, reproduction and the entry, as for an ordinary merge.
            SC_LEDGER_INFRA=
            if sc_fetch_pr_record "$_slle_m" "$_slle_d/pr"; then
                sc_ledger_attach_pr "$_slle_d/pr" "$_slle_in" "$_slle_p" || return 2
            elif [ -n "$SC_LEDGER_INFRA" ]; then
                echo "$SC_LEDGER_INFRA"
                return 1
            else
                cp "$_slle_d/pr/attribution-problem" "$_slle_in/attribution-problem" 2>/dev/null || true
            fi
            if [ -f "$_slle_in/pr.tsv" ] && ! sc_ledger_pr_comparable "$_slle_in"; then
                sc_ledger_reproduce "$_slle_m" "$_slle_in" "$_slle_d/reproduce" >&2 ||
                    sc_log "could not reproduce the PR comparison of $_slle_m: $(cat "$_slle_in/reproduction-problem" 2>/dev/null)"
            fi
            sc_ledger_binary_checks "$_slle_in"
            {
                sc_ledger_entry "$_slle_in" || return 2
                sc_record_line pair_source "listed gap: M(m) $(cat "$_slle_in/landed.tsv.source"); M(p) $(cat "$_slle_in/parent.tsv.source")"
                if [ -f "$_slle_in/attribution-problem" ]; then
                    sc_record_line attribution_problem "$(cat "$_slle_in/attribution-problem")"
                fi
                if [ -f "$_slle_in/reproduction-problem" ]; then
                    sc_record_line reproduction_problem "$(cat "$_slle_in/reproduction-problem")"
                fi
                sc_record_line listed_run "${GITHUB_RUN_ID:-} attempt ${GITHUB_RUN_ATTEMPT:-}"
            } > "$_slle_d/entry.tsv"
        fi
        mkdir -p "$_slle_out/listed/$_slle_m" &&
            cp "$_slle_d/entry.tsv" "$_slle_out/listed/$_slle_m/entry.tsv" &&
            cp "$_slle_in/landed.tsv" "$_slle_out/listed/$_slle_m/landed.tsv" || return 2
        if [ -f "$_slle_in/parent.tsv" ]; then
            cp "$_slle_in/parent.tsv" "$_slle_out/listed/$_slle_m/parent.tsv" || return 2
        fi
        _slle_prev=$_slle_m
        _slle_prev_landed=$_slle_in/landed.tsv
    done < "$_slle_work/order"
)

# sc_ledger_backfill_child HEAD BASE M WORK
#   The effective-parent walk can skip real first parents. Count absences
#   on the actual interval before constructing M, and print its actual child.
#   Returns 1 on an API error and 2 on a continuity failure, with a diagnostic.
sc_ledger_backfill_child() (
    _slbc_child=$1
    _slbc_sha=$(sc_first_parent "$1") || return 2
    _slbc_found=
    while [ "$_slbc_sha" != "$2" ]; do
        _slbc_runs=$4/walk/$_slbc_sha/runs.json
        if [ -f "$_slbc_runs" ]; then
            _slbc_state=$(sc_reference_runs_state "$_slbc_runs") || _slbc_state=error
        else
            _slbc_runs=$4/range-$_slbc_sha.json
            _slbc_state=$(sc_list_reference_runs "$_slbc_sha" "$_slbc_runs") || _slbc_state=error
        fi
        case "$_slbc_state" in
            error) echo "listing push runs for $_slbc_sha failed"; return 1 ;;
            zero)
                [ "$_slbc_sha" = "$3" ] || {
                    echo "$3 and $_slbc_sha have no push runs"
                    return 2
                }
                _slbc_found=$_slbc_child
                ;;
            present)
                _slbc_match=$(sc_select_reference_run "$_slbc_runs" "$GITHUB_REPOSITORY" "$_slbc_sha") &&
                    [ -n "$_slbc_match" ] || {
                        echo "the push run listing does not match $_slbc_sha"
                        return 1
                    }
                ;;
        esac
        _slbc_child=$_slbc_sha
        _slbc_sha=$(sc_first_parent "$_slbc_sha") || return 2
    done
    [ -n "$_slbc_found" ] || { echo "no first-parent gap at $3"; return 2; }

    if [ "$_slbc_found" = "$1" ]; then
        # The preparation and pair paths may have checked this same SHA.
        for _slbc_dir in "$4"/pair/parent-reference-* "$4"/parent-ledger; do
            [ -d "$_slbc_dir" ] || continue
            _slbc_state=$(sc_reference_runs_state "$_slbc_dir/runs.json") || {
                echo "preparing the push run lookup for $3 failed"
                return 1
            }
            [ "$_slbc_state" = zero ] || { echo "$3 already had a push run"; return 2; }
        done
    fi
    printf '%s\n' "$_slbc_found"
)

# sc_ledger_backfill_entry M HEAD CHILD_ARTIFACT WORK
#   Reconstruct M with its actual parent and the same measured M that the
#   child's entry subtracts. The child's local or run-bound artifact supplies
#   the boundary count. Returns 1 on API errors and 2 on invalid evidence.
sc_ledger_backfill_entry() (
    _slbe_m=$1
    _slbe_head=$2
    _slbe_child=$3
    _slbe_work=$4
    _slbe_in=$_slbe_work/inputs
    mkdir -p "$_slbe_in" || return 2
    sc_ledger_repair_parent "$_slbe_m" /dev/null "$_slbe_in" || return 2
    _slbe_p=$SC_REPAIR_PARENT
    _slbe_ce=$_slbe_child/entry.tsv
    _slbe_cl=$_slbe_child/entry-inputs/landed.tsv
    _slbe_cp=$_slbe_child/entry-inputs/parent.tsv
    _slbe_producer=$_slbe_child/producer.tsv
    _slbe_c=$(sc_record_get "$_slbe_ce" commit) &&
        [ "$(sc_record_get "$_slbe_producer" commit)" = "$_slbe_c" ] &&
        [ "$(sc_record_get "$_slbe_producer" run.sha)" = "$_slbe_c" ] &&
        sc_same_repository "$(sc_record_get "$_slbe_producer" run.repository)" "$GITHUB_REPOSITORY" &&
        [ "$(sc_record_get "$_slbe_producer" run.event)" = push ] &&
        sc_same_workflow_ref "$(sc_record_get "$_slbe_producer" run.workflow_ref)" "$GITHUB_REPOSITORY" &&
        [ "$(sc_first_parent "$_slbe_c")" = "$_slbe_m" ] &&
        [ "$(sc_record_get "$_slbe_ce" parent)" = "$_slbe_m" ] &&
        _slbe_ir=$(sc_record_get "$_slbe_ce" m_parent) &&
        sc_is_count "$_slbe_ir" &&
        sc_record_validate "$_slbe_cl" gate >/dev/null &&
        [ "$(sc_record_get "$_slbe_cl" commit)" = "$_slbe_c" ] &&
        [ "$(sc_record_get "$_slbe_cl" tree)" = "$(sc_commit_tree "$_slbe_c")" ] &&
        [ "$(sc_record_get "$_slbe_cl" ir_count)" = "$(sc_record_get "$_slbe_ce" m_commit)" ] &&
        [ "$(sc_record_get "$_slbe_ce" step)" = "$(sc_bn sub "$(sc_record_get "$_slbe_cl" ir_count)" "$_slbe_ir")" ] || {
            echo "the child's entry does not establish a measured boundary at $_slbe_m"
            return 2
        }
    _slbe_source="parent record from $_slbe_c"
    if [ -f "$_slbe_cp" ]; then
        cp "$_slbe_cp" "$_slbe_in/landed.tsv" || return 2
    else
        [ "${TYPELISP_SELF_COMPILE_TOOLS_READY:-}" = true ] &&
            sc_run_fallback "$_slbe_m" "$_slbe_head" "$_slbe_in/landed.tsv" parent-fallback >&2 || {
                echo "could not measure $_slbe_m"
                return 2
            }
        _slbe_source="remeasured against the boundary recorded by $_slbe_c"
    fi
    sc_record_validate "$_slbe_in/landed.tsv" gate parent-fallback >/dev/null &&
        [ "$(sc_record_get "$_slbe_in/landed.tsv" commit)" = "$_slbe_m" ] &&
        [ "$(sc_record_get "$_slbe_in/landed.tsv" tree)" = "$(cat "$_slbe_in/tree.commit")" ] &&
        [ "$(sc_record_get "$_slbe_in/landed.tsv" ir_count)" = "$_slbe_ir" ] &&
        sc_records_comparable "$_slbe_in/landed.tsv" "$_slbe_cl" >/dev/null || {
            echo "the measurement of $_slbe_m disagrees with the child's boundary"
            return 2
        }

    SC_LEDGER_INFRA=
    if ! sc_fetch_pr_record "$_slbe_m" "$_slbe_work/pr"; then
        cat "$_slbe_work/pr/attribution-problem"
        [ -z "$SC_LEDGER_INFRA" ] || return 1
        return 2
    fi
    sc_ledger_attach_pr "$_slbe_work/pr" "$_slbe_in" "$_slbe_p" || return 2
    sc_records_comparable "$_slbe_in/pr-head.tsv" "$_slbe_in/pr-base.tsv" >/dev/null || {
        echo "the PR measurement records for $_slbe_m are incomparable"
        return 2
    }
    _slbe_d=$(sc_record_get "$_slbe_in/pr.tsv" declared_ppm) || return 2
    if [ "$_slbe_d" != none ] && ! printf '%s\n' "$_slbe_d" | awk '
        /^[+-]?[0-9]+(\.[0-9]+)?$/ { valid = 1 }
        END { exit !(valid && NR == 1) }
    '; then
        echo "invalid declaration for $_slbe_m"
        return 2
    fi
    sc_gate_decide "$_slbe_in/pr-head.tsv" "$_slbe_in/pr-base.tsv" "$_slbe_d" > "$_slbe_work/pr-gate.tsv" || return 2
    _slbe_gate=$(sc_record_get "$_slbe_work/pr-gate.tsv" status)
    case "$_slbe_gate" in
        ok | declared-ok) ;;
        *) echo "the PR declaration or window for $_slbe_m failed validation ($_slbe_gate)"; return 2 ;;
    esac
    [ "$(sc_record_get "$_slbe_in/pr.tsv" declaration_problems)" = - ] &&
        [ "$(sc_record_get "$_slbe_in/pr.tsv" status)" = "$_slbe_gate" ] || {
            echo "the PR result for $_slbe_m disagrees with its declaration or recomputed gate"
            return 2
        }

    sc_resolve_reference "$_slbe_p" "$_slbe_in/landed.tsv" "$_slbe_work/reference"
    case "$SC_REF_STATUS" in
        api-error) echo "resolving the reference for $_slbe_p failed"; return 1 ;;
        ok) cp "$_slbe_work/reference/record.tsv" "$_slbe_in/parent.tsv" || return 2 ;;
    esac
    if [ ! -f "$_slbe_in/parent.tsv" ] || ! sc_ledger_pr_comparable "$_slbe_in"; then
        [ "${TYPELISP_SELF_COMPILE_TOOLS_READY:-}" = true ] &&
            sc_this_runner_record "$_slbe_work/runner.tsv" "$_slbe_in/landed.tsv" &&
            sc_records_comparable "$_slbe_in/landed.tsv" "$_slbe_work/runner.tsv" >/dev/null || {
                echo "the ledger runner cannot reproduce the measurement identity of $_slbe_m"
                return 2
            }
        if [ ! -f "$_slbe_in/parent.tsv" ]; then
            sc_run_fallback "$_slbe_p" "$_slbe_head" "$_slbe_in/parent.tsv" parent-fallback >&2 || {
                echo "could not measure the first parent $_slbe_p of $_slbe_m"
                return 2
            }
        fi
        if ! sc_ledger_pr_comparable "$_slbe_in"; then
            sc_ledger_reproduce_pr "$_slbe_m" "$_slbe_head" "$_slbe_in" >&2 || {
                cat "$_slbe_in/reproduction-problem"
                return 2
            }
        fi
    fi
    sc_ledger_binary_checks "$_slbe_in"
    sc_ledger_entry "$_slbe_in" > "$_slbe_work/entry.tsv" || return 2
    case "$(sc_record_get "$_slbe_work/entry.tsv" outcome)" in
        ok | warning) ;;
        *) echo "$(sc_record_get "$_slbe_work/entry.tsv" outcome) for $_slbe_m ($(sc_record_get "$_slbe_work/entry.tsv" failures))"; return 2 ;;
    esac
    {
        sc_record_line pair_source "$_slbe_source"
        sc_record_line backfill_child "$_slbe_c"
        sc_record_line backfill_child_run "$(sc_record_get "$_slbe_producer" run.id)"
        sc_record_line backfill_child_attempt "$(sc_record_get "$_slbe_producer" run.attempt)"
    } >> "$_slbe_work/entry.tsv"
)

# sc_ledger_repair_entries ACCOUNT WORK OUT [HEAD_COMMIT]
#   An entry without an accounted step is replaced when its commit's ledger has
#   since been re-run and produced a complete entry. An entry whose step was
#   measured but whose own cost is missing is repaired here instead: missing
#   attribution by re-attributing its PR (sc_ledger_reattribute), and an
#   unreproduced comparability failure by reproducing its PR comparison in the
#   uploaded landed identity (sc_ledger_reproduce_repair).
sc_ledger_repair_entries() {
    _slre_head=${4:-$(git rev-parse HEAD)}
    cp "$1" "$3"
    for _slre_c in $(awk -F '\t' '$1 == "entry" && ($6 == "-" || $7 == "-") { print $2 }' "$1"); do
        _slre_dir=$2/repair-$_slre_c
        sc_fetch_run_artifact ledger "$_slre_c" "$SC_LEDGER_JOB_NAME" "$SC_LEDGER_ARTIFACT" "$_slre_dir"
        [ "$SC_RUN_STATUS" = ok ] || continue
        [ "$(sc_record_get "$_slre_dir/artifact/producer.tsv" commit 2>/dev/null || true)" = "$_slre_c" ] || continue
        [ "$(sc_record_get "$_slre_dir/artifact/producer.tsv" run.id 2>/dev/null || true)" = "$SC_RUN_ID" ] || continue
        [ "$(sc_record_get "$_slre_dir/artifact/producer.tsv" run.attempt 2>/dev/null || true)" = "$SC_RUN_ATTEMPT" ] || continue
        [ "$(sc_record_get "$_slre_dir/artifact/entry.tsv" commit 2>/dev/null || true)" = "$_slre_c" ] || continue
        sc_record_get "$_slre_dir/artifact/entry.tsv" step >/dev/null 2>&1 || continue
        _slre_entry=$_slre_dir/artifact/entry.tsv
        _slre_how="from its re-run"
        if ! sc_record_get "$_slre_entry" own >/dev/null 2>&1; then
            if [ "$(sc_record_get "$_slre_entry" attribution 2>/dev/null || true)" = missing ]; then
                sc_ledger_reattribute "$_slre_c" "$_slre_dir" || continue
                _slre_entry=$_slre_dir/reattributed/entry.tsv
                _slre_how="by re-attributing its PR"
            else
                case "$(sc_record_get "$_slre_entry" outcome 2>/dev/null || true)" in
                    comparability-failure | comparability-failure+numerical-failure)
                        sc_ledger_reproduce_repair "$_slre_c" "$_slre_head" "$_slre_dir" || continue
                        _slre_entry=$_slre_dir/reproduced/entry.tsv
                        _slre_how="by reproducing its PR comparison"
                        ;;
                    *)
                        continue
                        ;;
                esac
            fi
        fi
        sc_account_apply "$3" "$_slre_entry" > "$3.next"
        mv "$3.next" "$3"
        sc_log "repaired the ledger entry of $_slre_c $_slre_how"
    done
}

# sc_ledger_repair_parent COMMIT OLD_ENTRY INPUT_DIR
#   Populate INPUT_DIR/{commit,parent,tree.commit,tree.parent} (and git-parent
#   when OLD_ENTRY telescoped across unbuildable intermediate parent(s) to a
#   verified first-parent ancestor within SC_UNBUILDABLE_BASE_WALK_LIMIT) from
#   git objects, setting SC_REPAIR_PARENT.
sc_ledger_repair_parent() {
    _slrp_c=$1
    _slrp_old=$2
    _slrp_in=$3
    _slrp_git_p=$(git rev-parse --verify -q "$_slrp_c^1") || return 1
    _slrp_p=$_slrp_git_p
    _slrp_ep=$(sc_record_get "$_slrp_old" effective_parent 2>/dev/null || true)
    rm -f "$_slrp_in/git-parent"
    if [ -n "$_slrp_ep" ]; then
        sc_verify_first_parent_ancestor "$_slrp_git_p" "$_slrp_ep" "$SC_UNBUILDABLE_BASE_WALK_LIMIT" || return 1
        _slrp_old_gp=$(sc_record_get "$_slrp_old" git_parent 2>/dev/null || true)
        [ -z "$_slrp_old_gp" ] || [ "$_slrp_old_gp" = "$_slrp_git_p" ] || return 1
        _slrp_p=$_slrp_ep
        printf '%s\n' "$_slrp_git_p" > "$_slrp_in/git-parent"
    fi
    printf '%s\n' "$_slrp_c" > "$_slrp_in/commit"
    printf '%s\n' "$_slrp_p" > "$_slrp_in/parent"
    git rev-parse "$_slrp_c^{tree}" > "$_slrp_in/tree.commit" || return 1
    git rev-parse "$_slrp_p^{tree}" > "$_slrp_in/tree.parent" || return 1
    SC_REPAIR_PARENT=$_slrp_p
}

# sc_ledger_reproduce_repair COMMIT HEAD_COMMIT DIR  ->  DIR/reproduced/entry.tsv,
# COMMIT's entry recomputed from the pair and PR records its ledger run uploaded
# (DIR/artifact, already bound to that run), reproducing the PR comparison on
# this runner in the uploaded landed identity without altering landed.tsv or
# parent.tsv so step stays unchanged.
sc_ledger_reproduce_repair() {
    _slrr_c=$1
    _slrr_head=$2
    _slrr_dir=$3
    _slrr_old=$_slrr_dir/artifact/entry.tsv
    _slrr_art_in=$_slrr_dir/artifact/entry-inputs
    _slrr_in=$_slrr_dir/reproduced/inputs
    _slrr_work=$_slrr_dir/reproduced/work
    [ "${TYPELISP_SELF_COMPILE_TOOLS_READY:-}" = true ] || {
        sc_log "cannot repair $_slrr_c: measurement tools are not installed"
        return 1
    }
    case "$(sc_record_get "$_slrr_old" outcome 2>/dev/null || true)" in
        comparability-failure | comparability-failure+numerical-failure) ;;
        *) return 1 ;;
    esac
    [ "$(sc_record_get "$_slrr_old" attribution 2>/dev/null || true)" != missing ] || return 1
    for _slrr_f in landed.tsv parent.tsv pr.tsv pr-head.tsv pr-base.tsv; do
        [ -f "$_slrr_art_in/$_slrr_f" ] || return 1
    done
    mkdir -p "$_slrr_in" "$_slrr_work"
    for _slrr_f in landed-reference.tsv landed.tsv parent-reference.tsv parent.tsv pr.tsv pr-head.tsv pr-base.tsv; do
        if [ -f "$_slrr_art_in/$_slrr_f" ]; then
            cp "$_slrr_art_in/$_slrr_f" "$_slrr_in/"
        fi
    done
    sc_record_validate "$_slrr_in/landed.tsv" >/dev/null || return 1
    sc_record_validate "$_slrr_in/parent.tsv" >/dev/null || return 1
    sc_record_validate "$_slrr_in/pr-head.tsv" >/dev/null || return 1
    sc_record_validate "$_slrr_in/pr-base.tsv" >/dev/null || return 1
    # The commit, its verified parent, their trees and merges-between come from git.
    sc_ledger_repair_parent "$_slrr_c" "$_slrr_old" "$_slrr_in" || return 1
    _slrr_p=$SC_REPAIR_PARENT
    _slrr_b=$(sc_record_get "$_slrr_in/pr.tsv" base 2>/dev/null || true)
    _slrr_merge_b=$(sc_record_get "$_slrr_in/pr.tsv" merge_base 2>/dev/null || printf '%s' "$_slrr_b")
    _slrr_h=$(sc_record_get "$_slrr_in/pr.tsv" head 2>/dev/null || true)
    _slrr_pr=$(sc_record_get "$_slrr_in/pr.tsv" pr 2>/dev/null || true)
    _slrr_tt=$(sc_record_get "$_slrr_in/pr-head.tsv" tree 2>/dev/null || true)
    _slrr_tb=$(sc_record_get "$_slrr_in/pr-base.tsv" tree 2>/dev/null || true)
    sc_is_sha "$_slrr_b" && sc_is_sha "$_slrr_merge_b" && sc_is_sha "$_slrr_h" && sc_is_sha "$_slrr_tt" && sc_is_sha "$_slrr_tb" || return 1
    [ "$(sc_record_get "$_slrr_in/pr-base.tsv" commit)" = "$_slrr_b" ] || return 1
    [ "$(sc_record_get "$_slrr_in/pr-head.tsv" commit)" = "$(sc_record_get "$_slrr_in/pr.tsv" merge 2>/dev/null || true)" ] || return 1
    if git merge-base --is-ancestor "$_slrr_b" "$_slrr_p" 2>/dev/null; then
        git log --first-parent --format=%H "$_slrr_b..$_slrr_p" > "$_slrr_in/merges-between"
    fi
    sc_this_runner_record "$_slrr_work/runner.tsv" "$_slrr_in/landed.tsv" || return 1
    if ! sc_records_comparable "$_slrr_in/landed.tsv" "$_slrr_work/runner.tsv" >/dev/null; then
        sc_log "cannot repair $_slrr_c: this runner's measurement identity differs from its landed record"
        return 1
    fi
    if [ -f "$_slrr_art_in/rep-base.tsv" ] &&
        sc_record_validate "$_slrr_art_in/rep-base.tsv" >/dev/null &&
        [ "$(sc_record_get "$_slrr_art_in/rep-base.tsv" commit)" = "$_slrr_b" ] &&
        [ "$(sc_record_get "$_slrr_art_in/rep-base.tsv" tree)" = "$_slrr_tb" ] &&
        sc_records_comparable "$_slrr_art_in/rep-base.tsv" "$_slrr_in/landed.tsv" >/dev/null; then
        cp "$_slrr_art_in/rep-base.tsv" "$_slrr_in/rep-base.tsv"
    else
        sc_run_fallback "$_slrr_b" "$_slrr_head" "$_slrr_in/rep-base.tsv" base-fallback || {
            sc_log "cannot repair $_slrr_c: measuring tested base $_slrr_b failed"
            return 1
        }
    fi
    if ! sc_ledger_reproduce_head "$_slrr_c" "$_slrr_head" "$_slrr_in" "$_slrr_merge_b" "$_slrr_h" "$_slrr_pr" "$_slrr_tt"; then
        sc_log "cannot repair $_slrr_c: $(cat "$_slrr_in/reproduction-problem" 2>/dev/null)"
        return 1
    fi
    sc_ledger_binary_checks "$_slrr_in"
    {
        sc_ledger_entry "$_slrr_in"
        sc_record_line pair_source "$(sc_record_get "$_slrr_old" pair_source 2>/dev/null || true)"
        if sc_record_get "$_slrr_old" reconciliation >/dev/null 2>&1; then
            sc_record_line reconciliation "$(sc_record_get "$_slrr_old" reconciliation)"
        fi
        sc_record_line reproduced "ledger run ${GITHUB_RUN_ID:-} attempt ${GITHUB_RUN_ATTEMPT:-}"
    } > "$_slrr_dir/reproduced/entry.tsv"
    # The same pair records must give the same step.
    [ "$(sc_record_get "$_slrr_dir/reproduced/entry.tsv" commit 2>/dev/null || true)" = "$_slrr_c" ] &&
        [ "$(sc_record_get "$_slrr_dir/reproduced/entry.tsv" step 2>/dev/null || true)" = "$(sc_record_get "$_slrr_old" step)" ] &&
        sc_record_get "$_slrr_dir/reproduced/entry.tsv" own >/dev/null 2>&1
}

# sc_ledger_reattribute COMMIT DIR  ->  DIR/reattributed/entry.tsv, COMMIT's
# entry recomputed from the pair records its ledger run uploaded (DIR/artifact,
# already bound to that run) and its merged PR's record fetched now. Only an
# entry with `attribution missing` qualifies, and only when the PR's own
# comparison is comparable with the landed pair: a reproduction would need
# measuring, which the repair step never does.
sc_ledger_reattribute() {
    _slra_old=$2/artifact/entry.tsv
    _slra_in=$2/reattributed/inputs
    [ "$(sc_record_get "$_slra_old" attribution 2>/dev/null || true)" = missing ] || return 1
    mkdir -p "$_slra_in"
    for _slra_kind in landed-reference landed parent-reference parent; do
        if [ -f "$2/artifact/entry-inputs/$_slra_kind.tsv" ]; then
            cp "$2/artifact/entry-inputs/$_slra_kind.tsv" "$_slra_in/"
        fi
    done
    # The commit, its verified parent and their trees come from git, not the artifact.
    sc_ledger_repair_parent "$1" "$_slra_old" "$_slra_in" || return 1
    _slra_p=$SC_REPAIR_PARENT
    if ! sc_fetch_pr_record "$1" "$2/reattributed/pr"; then
        sc_log "cannot re-attribute $1: $(cat "$2/reattributed/pr/attribution-problem" 2>/dev/null)"
        return 1
    fi
    sc_ledger_attach_pr "$2/reattributed/pr" "$_slra_in" "$_slra_p"
    if ! sc_records_comparable "$_slra_in/pr-head.tsv" "$_slra_in/landed.tsv" >/dev/null ||
        ! sc_records_comparable "$_slra_in/pr-base.tsv" "$_slra_in/landed.tsv" >/dev/null; then
        sc_log "cannot re-attribute $1: its PR's measurement identity differs from the landed pair"
        return 1
    fi
    sc_ledger_binary_checks "$_slra_in"
    {
        sc_ledger_entry "$_slra_in"
        sc_record_line pair_source "$(sc_record_get "$_slra_old" pair_source 2>/dev/null || true)"
        if sc_record_get "$_slra_old" reconciliation >/dev/null 2>&1; then
            sc_record_line reconciliation "$(sc_record_get "$_slra_old" reconciliation)"
        fi
        sc_record_line reattributed "ledger run ${GITHUB_RUN_ID:-} attempt ${GITHUB_RUN_ATTEMPT:-}"
    } > "$2/reattributed/entry.tsv"
    # The same pair records must give the same step.
    [ "$(sc_record_get "$2/reattributed/entry.tsv" commit 2>/dev/null || true)" = "$1" ] &&
        [ "$(sc_record_get "$2/reattributed/entry.tsv" step 2>/dev/null || true)" = "$(sc_record_get "$_slra_old" step)" ] &&
        sc_record_get "$2/reattributed/entry.tsv" own >/dev/null 2>&1
}

# sc_account_has_repairable_comparability ACCOUNT  ->  succeeds when ACCOUNT
# carries an entry whose step was measured, whose own cost is missing, and
# whose outcome is an unreproduced comparability failure (alone or paired with
# numerical-failure from landed-gate-window).
sc_account_has_repairable_comparability() {
    awk -F '\t' '$1 == "entry" && ($5 == "comparability-failure" || $5 == "comparability-failure+numerical-failure") && $6 != "-" && $7 == "-" { found = 1; exit } END { exit found ? 0 : 1 }' "$1"
}

sc_cmd_ledger_prepare() {
    sc_require_actions ledger
    [ "${GITHUB_EVENT_NAME:-}" = push ] || sc_fail "the ledger runs on pushes to main"
    _scl_c=$(git rev-parse HEAD)
    [ "$_scl_c" = "${GITHUB_SHA:-}" ] || sc_fail "checkout is not GITHUB_SHA"
    _scl_p=$(git rev-parse HEAD^1)
    # The uploaded ledger holds only compact records; downloads stay in work.
    _scl_out=$SC_OUT/ledger
    _scl_work=$SC_OUT/ledger-work
    [ ! -e "$_scl_out" ] || sc_fail "$_scl_out already exists"
    [ ! -e "$_scl_work" ] || sc_fail "$_scl_work already exists"
    mkdir -p "$_scl_out/entry-inputs" "$_scl_work/walk"
    SC_LEDGER_INFRA=
    SC_PAIR_SOURCE=
    SC_REF_STATUS=
    SC_REF_PROVEN_BUILDABLE=no
    {
        sc_record_line commit "$_scl_c"
        sc_run_lines
    } > "$_scl_out/producer.tsv"

    # 1. This merge's entry.
    _scl_in=$_scl_out/entry-inputs
    printf '%s\n' "$_scl_c" > "$_scl_in/commit"
    printf '%s\n' "$_scl_p" > "$_scl_in/parent"
    git rev-parse "$_scl_c^{tree}" > "$_scl_in/tree.commit"
    git rev-parse "$_scl_p^{tree}" > "$_scl_in/tree.parent"
    _scl_outcome=
    _scl_detail=
    _scl_pair_rc=0
    sc_ledger_pair_references "$_scl_c" "$_scl_p" "$_scl_in" "$_scl_work/pair" || _scl_pair_rc=$?
    case "$_scl_pair_rc" in
        0 | 4) ;;
        1) _scl_outcome=infrastructure-failure; _scl_detail=$SC_LEDGER_INFRA ;;
        2) _scl_outcome=provenance-failure; _scl_detail=$(cat "$_scl_in/provenance-problem") ;;
        *) _scl_outcome=measurement-failure; _scl_detail=$(cat "$_scl_in/measurement-problem" 2>/dev/null || echo "pair measurement failed") ;;
    esac
    if [ -z "$_scl_outcome" ]; then
        if sc_fetch_pr_record "$_scl_c" "$_scl_work/pr"; then
            sc_ledger_attach_pr "$_scl_work/pr" "$_scl_in" "$_scl_p"
        elif [ -n "$SC_LEDGER_INFRA" ]; then
            _scl_outcome=infrastructure-failure
            _scl_detail=$SC_LEDGER_INFRA
        else
            cp "$_scl_work/pr/attribution-problem" "$_scl_in/attribution-problem" 2>/dev/null || true
        fi
    fi
    _scl_tools=no
    if [ "$_scl_pair_rc" -eq 4 ] || {
        [ -z "$_scl_outcome" ] && [ -f "$_scl_in/pr.tsv" ] && ! sc_ledger_pr_comparable "$_scl_in"
    }; then
        _scl_tools=yes
    fi
    if [ "$_scl_tools" = no ] && [ -z "$_scl_outcome" ] &&
        git cat-file -e "$_scl_p:$SC_REFERENCE_WORKFLOW" 2>/dev/null; then
        sc_fetch_run_artifact ledger "$_scl_p" "$SC_LEDGER_JOB_NAME" "$SC_LEDGER_ARTIFACT" "$_scl_work/parent-ledger"
        if [ "$SC_RUN_STATUS" = ok ] &&
            [ "$(sc_record_get "$_scl_work/parent-ledger/artifact/producer.tsv" commit 2>/dev/null || true)" = "$_scl_p" ] &&
            [ "$(sc_record_get "$_scl_work/parent-ledger/artifact/producer.tsv" run.id 2>/dev/null || true)" = "$SC_RUN_ID" ] &&
            [ "$(sc_record_get "$_scl_work/parent-ledger/artifact/producer.tsv" run.attempt 2>/dev/null || true)" = "$SC_RUN_ATTEMPT" ] &&
            [ -f "$_scl_work/parent-ledger/artifact/account.tsv" ] &&
            sc_account_valid "$_scl_work/parent-ledger/artifact/account.tsv" "$_scl_p"; then
            if sc_account_has_repairable_comparability "$_scl_work/parent-ledger/artifact/account.tsv"; then
                _scl_tools=yes
            fi
        else
            # Parent's ledger is pending, unavailable, or lacks a valid
            # account.tsv (so completion will wait for it or walk back to an
            # ancestor / checkpoint); request tools conservatively so any
            # repairable comparability-failure can be reproduced.
            _scl_tools=yes
        fi
    fi
    {
        sc_record_line pair_rc "$_scl_pair_rc"
        sc_record_line pair_source "${SC_PAIR_SOURCE:-}"
        sc_record_line reference_status "${SC_REF_STATUS:-}"
        sc_record_line reference_proven_buildable "${SC_REF_PROVEN_BUILDABLE:-no}"
        sc_record_line outcome "$_scl_outcome"
        sc_record_line detail "$_scl_detail"
        sc_record_line needs_tools "$_scl_tools"
    } > "$_scl_work/preparation.tsv"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        printf 'needs-tools=%s\n' "$_scl_tools" >> "$GITHUB_OUTPUT"
    fi
    sc_log "ledger records prepared; measurement tools needed: $_scl_tools"
}

sc_cmd_ledger() {
    sc_require_actions ledger
    [ "${GITHUB_EVENT_NAME:-}" = push ] || sc_fail "the ledger runs on pushes to main"
    _scl_out=$SC_OUT/ledger
    _scl_work=$SC_OUT/ledger-work
    if [ ! -f "$_scl_work/preparation.tsv" ]; then
        sc_cmd_ledger_prepare
    fi
    _scl_c=$(git rev-parse HEAD)
    _scl_p=$(git rev-parse HEAD^1)
    [ "$_scl_c" = "${GITHUB_SHA:-}" ] || sc_fail "checkout is not GITHUB_SHA"
    [ ! -e "$_scl_out/entry.tsv" ] || sc_fail "the prepared ledger has already been completed"
    [ "$(sc_record_get "$_scl_out/producer.tsv" commit)" = "$_scl_c" ] &&
        [ "$(sc_record_get "$_scl_out/producer.tsv" run.id)" = "$GITHUB_RUN_ID" ] &&
        [ "$(sc_record_get "$_scl_out/producer.tsv" run.attempt)" = "$GITHUB_RUN_ATTEMPT" ] ||
        sc_fail "ledger preparation belongs to another commit or run attempt"
    _scl_in=$_scl_out/entry-inputs
    _scl_outcome=$(sc_record_get "$_scl_work/preparation.tsv" outcome)
    _scl_detail=$(sc_record_get "$_scl_work/preparation.tsv" detail)
    _scl_pair_rc=$(sc_record_get "$_scl_work/preparation.tsv" pair_rc)
    SC_PAIR_SOURCE=$(sc_record_get "$_scl_work/preparation.tsv" pair_source)
    SC_REF_STATUS=$(sc_record_get "$_scl_work/preparation.tsv" reference_status)
    SC_REF_PROVEN_BUILDABLE=$(sc_record_get "$_scl_work/preparation.tsv" reference_proven_buildable 2>/dev/null || echo no)
    if [ "$(sc_record_get "$_scl_work/preparation.tsv" needs_tools)" = yes ]; then
        # This value is set only by the workflow's successful shared action.
        # Never predict valgrind's identity from a reference or package plan.
        [ "${TYPELISP_SELF_COMPILE_TOOLS_READY:-}" = true ] ||
            sc_fail "ledger measurement requires the successful shared Linux instruction-count tools action"
    fi
    _scl_eff_p=$_scl_p
    if [ "$_scl_pair_rc" -eq 4 ]; then
        _scl_pm_rc=0
        sc_ledger_pair_measure "$_scl_c" "$_scl_p" "$_scl_in" "$_scl_work/pair" || _scl_pm_rc=$?
        case "$_scl_pm_rc" in
            0) _scl_eff_p=$SC_EFF_PARENT ;;
            1) _scl_outcome=infrastructure-failure; _scl_detail=$SC_LEDGER_INFRA ;;
            *) _scl_outcome=measurement-failure; _scl_detail=$(cat "$_scl_in/measurement-problem" 2>/dev/null || echo "pair measurement failed") ;;
        esac
    fi
    if [ -z "$_scl_outcome" ] && [ "$_scl_eff_p" != "$_scl_p" ]; then
        printf '%s\n' "$_scl_p" > "$_scl_in/git-parent"
        printf '%s\n' "$_scl_eff_p" > "$_scl_in/parent"
        git rev-parse "$_scl_eff_p^{tree}" > "$_scl_in/tree.parent"
        if [ -f "$_scl_in/pr.tsv" ]; then
            rm -f "$_scl_in/merges-between"
            _scl_pr_b=$(sc_record_get "$_scl_in/pr.tsv" base)
            if git merge-base --is-ancestor "$_scl_pr_b" "$_scl_eff_p" 2>/dev/null; then
                git log --first-parent --format=%H "$_scl_pr_b..$_scl_eff_p" > "$_scl_in/merges-between"
            fi
        fi
    fi
    if [ -z "$_scl_outcome" ] && [ -f "$_scl_in/pr.tsv" ]; then
        if ! sc_ledger_pr_comparable "$_scl_in"; then
            sc_ledger_reproduce "$_scl_c" "$_scl_in" "$_scl_work/reproduce" ||
                sc_log "could not reproduce the PR comparison: $(cat "$_scl_in/reproduction-problem" 2>/dev/null)"
        fi
    fi
    if [ -z "$_scl_outcome" ]; then
        # After every re-measurement: one commit measured twice with the same
        # as/ld must have measured the same compiler bytes.
        sc_ledger_binary_checks "$_scl_in"
        sc_ledger_entry "$_scl_in" > "$_scl_out/entry.tsv"
        sc_record_line pair_source "$SC_PAIR_SOURCE" >> "$_scl_out/entry.tsv"
        if [ -f "$_scl_in/attribution-problem" ]; then
            sc_record_line attribution_problem "$(cat "$_scl_in/attribution-problem")" >> "$_scl_out/entry.tsv"
        fi
        if [ -f "$_scl_in/reproduction-problem" ]; then
            sc_record_line reproduction_problem "$(cat "$_scl_in/reproduction-problem")" >> "$_scl_out/entry.tsv"
        fi
        # A reconciliation stays explicit: c re-measured on this runner.
        if [ -f "$_scl_in/landed-reference.tsv" ]; then
            sc_record_line reconciliation \
                "M(c) reference $(sc_record_get "$_scl_in/landed-reference.tsv" ir_count), ledger runner $(sc_record_get "$_scl_in/landed.tsv" ir_count)" \
                >> "$_scl_out/entry.tsv"
        fi
        _scl_outcome=$(sc_record_get "$_scl_out/entry.tsv" outcome)
    else
        {
            sc_record_line schema "$SC_ENTRY_SCHEMA"
            sc_record_line commit "$_scl_c"
            sc_record_line parent "$_scl_p"
            sc_record_line outcome "$_scl_outcome"
            sc_record_line failures "$_scl_outcome"
            sc_record_line detail "$_scl_detail"
        } > "$_scl_out/entry.tsv"
    fi

    # 2. The cumulative account, from the nearest verified account, checkpoint
    #    or the anchor, through every merge since. When C's entry telescoped
    #    across unbuildable intermediate parent(s) to effective_parent A, step
    #    directly to A so sum.step remains exact without failing on A..P.
    _scl_chain=complete
    _scl_account_outcome=pending
    printf '%s\tyes\tself\tpresent\tno\n' "$_scl_c" > "$_scl_out/walk.tsv"
    _scl_i=0
    _scl_x=$_scl_eff_p
    _scl_plan=
    while [ "$_scl_i" -lt "$SC_WALK_LIMIT" ]; do
        _scl_i=$((_scl_i + 1))
        _scl_line=$(sc_ledger_walk_line "$_scl_x" "$_scl_work/walk/$_scl_x-0")
        _scl_waited=0
        if [ "$(printf '%s' "$_scl_line" | cut -f4-5)" = "$(printf 'zero-run\tno')" ] &&
            [ "$SC_WAIT_SECONDS" -gt 0 ]; then
            # Give a newly created run time to appear in the listing.
            _scl_waited=$SC_JOB_SETTLE_SECONDS
            [ "$_scl_waited" -le "$SC_WAIT_SECONDS" ] || _scl_waited=$SC_WAIT_SECONDS
            sleep "$_scl_waited"
            _scl_line=$(sc_ledger_walk_line "$_scl_x" "$_scl_work/walk/$_scl_x-$_scl_waited")
        fi
        # The parent's ledger usually finishes first; wait for it briefly.
        while [ "$_scl_i" -eq 1 ] && [ "$(printf '%s' "$_scl_line" | cut -f4)" = pending ] &&
            [ "$_scl_waited" -lt "$SC_WAIT_SECONDS" ]; do
            sleep "$SC_POLL_SECONDS"
            _scl_waited=$((_scl_waited + SC_POLL_SECONDS))
            _scl_line=$(sc_ledger_walk_line "$_scl_x" "$_scl_work/walk/$_scl_x-$_scl_waited")
            if [ "$(printf '%s' "$_scl_line" | cut -f4)" = zero-run ]; then
                # A run observed in an earlier poll cannot be a dropped push.
                _scl_line=$(printf '%s\n' "$_scl_line" | awk -F '\t' 'BEGIN { OFS = FS } { $4 = "missing"; print }')
            fi
        done
        if [ -d "$_scl_work/walk/$_scl_x-$_scl_waited" ]; then
            mv "$_scl_work/walk/$_scl_x-$_scl_waited" "$_scl_work/walk/$_scl_x"
        fi
        printf '%s\n' "$_scl_line" >> "$_scl_out/walk.tsv"
        _scl_plan=$(sc_chain_plan "$_scl_out/walk.tsv")
        case "$_scl_plan" in
            *"no account, checkpoint or anchor"*) ;;
            *) break ;;
        esac
        _scl_next=
        if [ -f "$_scl_work/walk/$_scl_x/artifact/entry.tsv" ]; then
            _scl_ep=$(sc_record_get "$_scl_work/walk/$_scl_x/artifact/entry.tsv" effective_parent 2>/dev/null || true)
            if [ -n "$_scl_ep" ] && sc_verify_first_parent_ancestor "$_scl_x" "$_scl_ep" "$((SC_UNBUILDABLE_BASE_WALK_LIMIT + 1))"; then
                _scl_next=$_scl_ep
            fi
        fi
        if [ -n "$_scl_next" ]; then
            _scl_x=$_scl_next
        else
            _scl_x=$(git rev-parse "$_scl_x^1" 2>/dev/null) || break
        fi
    done
    printf '%s\n' "$_scl_plan" > "$_scl_out/plan.tsv"
    _scl_plan_outcome=$(awk -F '\t' '$1 == "outcome" { print $2 ": " $3 }' "$_scl_out/plan.tsv")
    _scl_backfill=$(awk -F '\t' '$1 == "backfill" { print $2 }' "$_scl_out/plan.tsv")
    for _scl_marker in "$_scl_work"/walk/*/api-error; do
        [ -f "$_scl_marker" ] || continue
        if [ -n "$_scl_backfill" ] || [ "${_scl_plan_outcome#continuity-failure}" != "$_scl_plan_outcome" ]; then
            _scl_plan_outcome="infrastructure-failure: $(cat "$_scl_marker")"
        fi
    done
    if [ -z "$_scl_plan_outcome" ]; then
        _scl_kind=$(awk -F '\t' '$1 == "base" { print $2 }' "$_scl_out/plan.tsv")
        _scl_base=$(awk -F '\t' '$1 == "base" { print $3 }' "$_scl_out/plan.tsv")
        case "$_scl_kind" in
            account) cp "$_scl_work/walk/$_scl_base/artifact/account.tsv" "$_scl_work/account-base.tsv" ;;
            checkpoint) cp "$SC_CHECKPOINT_FILE" "$_scl_work/account-base.tsv" ;;
            anchor)
                _scl_c0=$(awk -F '\t' '$1 == "gap" { print $2; exit }' "$_scl_out/plan.tsv")
                if [ "$_scl_c0" = "$_scl_c" ]; then
                    _scl_c0_entry=$_scl_out/entry.tsv
                else
                    _scl_c0_entry=$_scl_work/walk/$_scl_c0/artifact/entry.tsv
                fi
                _scl_p0_ir=$(sc_record_get "$_scl_c0_entry" m_parent 2>/dev/null || true)
                if sc_is_count "$_scl_p0_ir"; then
                    sc_account_seed "$_scl_c0" "$_scl_base" "$_scl_p0_ir" > "$_scl_work/account-base.tsv"
                else
                    _scl_plan_outcome="continuity-failure: the anchor entry for $_scl_c0 has no seeded M(p0)"
                fi
                ;;
        esac
    fi
    if [ -z "$_scl_plan_outcome" ] && [ -n "$_scl_backfill" ]; then
        _scl_backfill_rc=0
        case "$_scl_outcome" in
            ok | warning) ;;
            *) _scl_plan_outcome="continuity-failure: current entry cannot extend a backfilled account" ;;
        esac
        if [ -z "$_scl_plan_outcome" ]; then
            _scl_child=$(sc_ledger_backfill_child "$_scl_c" "$_scl_base" "$_scl_backfill" "$_scl_work") || _scl_backfill_rc=$?
            if [ "$_scl_backfill_rc" -eq 0 ]; then
                _scl_child_artifact=$_scl_work/walk/$_scl_child/artifact
                [ "$_scl_child" != "$_scl_c" ] || _scl_child_artifact=$_scl_out
                _scl_problem=$(sc_ledger_backfill_entry "$_scl_backfill" "$_scl_c" "$_scl_child_artifact" "$_scl_work/backfill") ||
                    _scl_backfill_rc=$?
            else
                _scl_problem=$_scl_child
            fi
            case "$_scl_backfill_rc" in
                0) ;;
                1) _scl_plan_outcome="infrastructure-failure: backfill of $_scl_backfill: $_scl_problem" ;;
                *) _scl_plan_outcome="continuity-failure: backfill of $_scl_backfill: $_scl_problem" ;;
            esac
        fi
    fi
    _scl_listed=
    if [ -z "$_scl_plan_outcome" ] && awk -F '\t' '$1 == "listed" { f = 1 } END { exit !f }' "$_scl_out/plan.tsv"; then
        _scl_listed=yes
        _scl_listed_rc=0
        _scl_problem=$(sc_ledger_listed_entries "$_scl_out/plan.tsv" "$_scl_c" "$_scl_work" "$_scl_out") || _scl_listed_rc=$?
        case "$_scl_listed_rc" in
            0) ;;
            1) _scl_plan_outcome="infrastructure-failure: listed gap: $_scl_problem" ;;
            3) _scl_plan_outcome="pending: listed gap: $_scl_problem" ;;
            *) _scl_plan_outcome="continuity-failure: listed gap: $_scl_problem" ;;
        esac
    fi
    if [ -z "$_scl_plan_outcome" ]; then
        mkdir -p "$_scl_work/account-steps" "$_scl_work/repair"
        sc_ledger_repair_entries "$_scl_work/account-base.tsv" "$_scl_work/repair" "$_scl_work/account-steps/0.tsv" "$_scl_c"
        _scl_n=0
        for _scl_g in $(awk -F '\t' '$1 == "gap" || $1 == "listed" { print $2 }' "$_scl_out/plan.tsv"); do
            case "$_scl_g" in
                "$_scl_c") _scl_e=$_scl_out/entry.tsv ;;
                "$_scl_backfill") _scl_e=$_scl_work/backfill/entry.tsv ;;
                *)
                    _scl_e=$_scl_work/walk/$_scl_g/artifact/entry.tsv
                    [ ! -f "$_scl_work/listed/$_scl_g/entry.tsv" ] || _scl_e=$_scl_work/listed/$_scl_g/entry.tsv
                    ;;
            esac
            if [ -n "$_scl_backfill$_scl_listed" ] &&
                [ "$(sc_record_get "$_scl_e" parent 2>/dev/null || true)" != "$(sc_record_get "$_scl_work/account-steps/$_scl_n.tsv" last.commit)" ]; then
                _scl_plan_outcome="continuity-failure: entry $_scl_g does not follow the staged account"
                break
            fi
            sc_account_apply "$_scl_work/account-steps/$_scl_n.tsv" "$_scl_e" \
                > "$_scl_work/account-steps/$((_scl_n + 1)).tsv"
            _scl_n=$((_scl_n + 1))
        done
    fi
    if [ -z "$_scl_plan_outcome" ]; then
        _scl_account=$_scl_work/account-final.tsv
        _scl_sum=$_scl_work/summary-final.tsv
        sc_account_resolve "$_scl_work/account-steps/$_scl_n.tsv" "$SC_RESOLUTIONS_FILE" \
            > "$_scl_account"
        sc_account_summary "$_scl_account" > "$_scl_sum"
        if [ -n "$_scl_backfill" ]; then
            if ! sc_account_backfill_complete "$_scl_sum" || ! sc_account_valid "$_scl_account" "$_scl_c"; then
                _scl_plan_outcome="continuity-failure: the account with $_scl_backfill is incomplete or unresolved"
            elif ! _scl_state=$(sc_list_reference_runs "$_scl_backfill" "$_scl_work/backfill/final-runs.json"); then
                _scl_plan_outcome="infrastructure-failure: confirming the absence of a push run for $_scl_backfill failed"
            elif [ "$_scl_state" != zero ]; then
                _scl_plan_outcome="continuity-failure: a push run appeared for $_scl_backfill"
            else
                mkdir -p "$_scl_out/backfill"
                cp "$_scl_work/backfill/entry.tsv" "$_scl_work/backfill/inputs/"*.tsv "$_scl_out/backfill/"
            fi
        fi
        if [ -z "$_scl_plan_outcome" ]; then
            mv "$_scl_account" "$_scl_out/account.tsv"
            mv "$_scl_sum" "$_scl_out/summary.tsv"
            _scl_account_outcome=$(sc_account_outcome "$_scl_out/account.tsv")
        fi
    fi
    if [ -n "$_scl_plan_outcome" ]; then
        _scl_chain=$_scl_plan_outcome
    fi

    # 3. Outcome for D2: pending, ok, warning or a named failure class.
    case "$_scl_chain" in
        pending*) case "$_scl_outcome" in ok | warning) _scl_outcome=pending ;; esac ;;
        continuity-failure*) case "$_scl_outcome" in ok | warning) _scl_outcome=continuity-failure ;; esac ;;
        infrastructure-failure*) case "$_scl_outcome" in ok | warning) _scl_outcome=infrastructure-failure ;; esac ;;
    esac
    _scl_complete=no
    if [ "$_scl_chain" = complete ] &&
        [ "$(sc_record_get "$_scl_out/summary.tsv" complete 2>/dev/null || true)" = yes ]; then
        _scl_complete=yes
    fi
    {
        sc_record_line commit "$_scl_c"
        sc_record_line outcome "$_scl_outcome"
        sc_record_line complete "$_scl_complete"
        sc_record_line chain "$_scl_chain"
        sc_record_line account "$_scl_account_outcome"
        sc_record_line detail "${_scl_detail:--}"
    } > "$_scl_out/outcome.tsv"
    cat "$_scl_out/entry.tsv"
    if [ -f "$_scl_out/summary.tsv" ]; then
        cat "$_scl_out/summary.tsv"
    fi
    cat "$_scl_out/outcome.tsv"
    sc_summary "### self_compile ledger: \`$_scl_c\`"
    sc_summary ""
    sc_summary "outcome **$_scl_outcome**, complete $_scl_complete, account $_scl_account_outcome, chain $_scl_chain"
    sc_summary ""
    sc_summary '```'
    sc_summary "$(cat "$_scl_out/entry.tsv")"
    if [ -f "$_scl_out/summary.tsv" ]; then
        sc_summary "$(cat "$_scl_out/summary.tsv")"
    fi
    sc_summary '```'
    case "$_scl_outcome" in
        ok | pending) ;;
        warning) sc_annotate warning "ledger warning for $_scl_c: $(sc_record_get "$_scl_out/entry.tsv" warnings 2>/dev/null || true)" ;;
        *) sc_annotate error "ledger $_scl_outcome for $_scl_c"; return 1 ;;
    esac
    if [ "$_scl_account_outcome" = unresolved ]; then
        sc_annotate error "the cumulative account carries unresolved ledger failures"
        return 1
    fi
}

# --- self-test ---------------------------------------------------------------------

. "$SC_TOOL_DIR/self-compile-self-test.sh"

case "${1:-}" in
    measure) shift; sc_cmd_measure "$@" ;;
    check) shift; sc_cmd_check "$@" ;;
    reference) shift; sc_cmd_reference "$@" ;;
    ledger)
        shift
        case "$*" in
            --prepare) sc_cmd_ledger_prepare ;;
            "") sc_cmd_ledger ;;
            *) usage >&2; exit 2 ;;
        esac
        ;;
    fallback) shift; sc_cmd_fallback "$@" ;;
    --self-test)
        # The fixtures assume every TYPELISP_* knob is at its default. The
        # guard re-executes once: a value holding a `TYPELISP_X=` line names
        # no variable that env -u could remove.
        _sc_knobs=$(env | sed -n 's/^\(TYPELISP_[A-Za-z0-9_]*\)=.*/\1/p')
        if [ -n "$_sc_knobs" ] && [ -z "${SC_SELF_TEST_KNOBS_CLEARED:-}" ]; then
            # shellcheck disable=SC2046
            exec env $(printf -- '-u %s ' $_sc_knobs) SC_SELF_TEST_KNOBS_CLEARED=1 \
                sh "$SC_TOOL_DIR/self-compile.sh" --self-test
        fi
        sc_self_test
        ;;
    -h | --help) usage ;;
    *) usage >&2; exit 2 ;;
esac
