#!/usr/bin/env sh
set -eu

# Self-hosted REPL and LSP corpus runner for tests/public-tools/.
# Usage:
#   TYPELISP_BIN=./target/stage0/typelisp tests/public-tools/run-corpus.sh [repl|lsp] [fresh|batch|differential]

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
FIXTURE_ROOT="$ROOT/tests/public-tools"
WORKDIR="$ROOT/target/public-tools-corpus"

. "$ROOT/scripts/lib-linux-entry.sh"
. "$ROOT/scripts/lib-ci-timing.sh"
TAB=$(printf '\t')
CR=$(printf '\r')

HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *) HOST_OS=other ;;
esac

if [ -n "${TYPELISP_BIN:-}" ]; then
    COMPILER=$TYPELISP_BIN
else
    # Local-development fallback: fetch the published stage0 (CI passes TYPELISP_BIN).
    . "$ROOT/scripts/lib-stage0.sh"
    COMPILER=$(resolve_stage0_compiler "$ROOT") || exit 1
fi

case "$COMPILER" in
    /* | [A-Za-z]:[/\\]*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac

if [ ! -x "$COMPILER" ]; then
    echo "Compiler not found or not executable: $COMPILER" >&2
    exit 1
fi

MODE=${1:-all}
case "$MODE" in
    all | repl | lsp) ;;
    *)
        echo "usage: tests/public-tools/run-corpus.sh [repl|lsp] [fresh|batch|differential]" >&2
        exit 1
        ;;
esac
LSP_MODE=${2:-}
if [ -z "$LSP_MODE" ]; then
    if [ "$HOST_OS" = linux ]; then
        LSP_MODE=differential
    elif [ "$HOST_OS" = windows ]; then
        LSP_MODE=batch
    else
        LSP_MODE=fresh
    fi
fi
case "$LSP_MODE" in
    fresh | batch | differential) ;;
    *)
        echo "usage: tests/public-tools/run-corpus.sh [repl|lsp] [fresh|batch|differential]" >&2
        exit 1
        ;;
esac
if [ "$HOST_OS" != linux ] && [ "$LSP_MODE" = differential ]; then
    echo "LSP differential mode is supported only on Linux" >&2
    exit 1
fi
TIME_BIN=
if [ "$HOST_OS" = linux ] && [ -x /usr/bin/time ]; then
    TIME_BIN=/usr/bin/time
fi
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

failed=0
passed=0

record_pass() {
    printf '  PASS %s\n' "$1"
    passed=$((passed + 1))
}

record_fail() {
    printf '  FAIL %s\n' "$1"
    failed=$((failed + 1))
}

. "$FIXTURE_ROOT/lib-result-checks.sh"

report_corpus_result() {
    if [ -s "$2" ]; then
        record_fail "$1"
        sed 's/^/    - /' "$2"
    else
        record_pass "$1"
    fi
}

run_repl_fixture() {
    path=$1
    name=$2
    spec=$3
    case_id=${name%%/*}_${name#*/}
    out="$WORKDIR/$case_id.out"
    err="$WORKDIR/$case_id.err"
    errors="$WORKDIR/$case_id.errors"
    : > "$errors"

    code=0
    "$COMPILER" repl < "$path" > "$out" 2> "$err" || code=$?

    if [ ! -f "$spec" ]; then
        if [ "$code" -ne 0 ]; then
            printf 'expected exit 0, got %s\n' "$code" > "$errors"
        fi
        if [ -s "$err" ]; then
            printf 'expected empty stderr\n' >> "$errors"
        fi
    else
        check_corpus_result "$spec" "$out" "$err" "$code" "" "" "" "$HOST_OS" >> "$errors"
    fi
    : > "$WORKDIR/$case_id.done"
}

write_lsp_case_list() {
    cases=$1
    : > "$cases"
    lsp_dir="$FIXTURE_ROOT/lsp"
    if [ -d "$lsp_dir" ]; then
        for path in "$lsp_dir"/*.in.json; do
            [ -f "$path" ] || continue
            base=${path%.in.json}
            name="lsp/${path##*/}"
            printf '%s\t%s\t%s\t%s\n' "$path" "$name" public "$base.spec.json" >> "$cases"
        done
    fi

    selfhost_lsp_dir="$FIXTURE_ROOT/selfhost-lsp"
    if [ "$HOST_OS" = linux ] && [ -d "$selfhost_lsp_dir" ]; then
        for path in "$selfhost_lsp_dir"/*.linux.in "$selfhost_lsp_dir"/*.linux.in.json; do
            [ -f "$path" ] || continue
            case "$path" in
                *.linux.in.json) base=${path%.linux.in.json} ;;
                *.linux.in) base=${path%.linux.in} ;;
                *) continue ;;
            esac
            name="selfhost-lsp/${path##*/}"
            printf '%s\t%s\t%s\t%s\n' "$path" "$name" selfhost "$base.linux.spec.json" >> "$cases"
        done
    fi
}

prepare_lsp_case() {
    run_dir=$1
    path=$2
    name=$3
    kind=$4
    manifest=$5
    case_id=${name%%/*}_${name#*/}
    stdin_file="$run_dir/$case_id.in"
    errors="$run_dir/$case_id.errors"
    : > "$errors"

    fixture_key=$fixture_index
    case "$name" in
        lsp/reset-document-*) fixture_key=reset-document-shared ;;
        lsp/reset-compiler-state-*) fixture_key=reset-compiler-state-shared ;;
    esac
    tmpdir="$tmp_parent/$fixture_key"
    tmp_path="$native_tmp_parent/$fixture_key"
    tmp_uri="$tmp_parent_uri/$fixture_key"
    printf '%s\n' "$tmp_path" > "$run_dir/$case_id.tmp-path"
    printf '%s\n' "$tmp_uri" > "$run_dir/$case_id.tmp-uri"

    if [ "$kind" = public ]; then
        base=${path%.in.json}
        prep="$base.prep.sh"
        if [ -f "$prep" ]; then
            FIXTURE_TMP=$tmpdir FIXTURE_TMP_URI=$tmp_uri sh "$prep"
        fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$path" "$stdin_file" "$tmp_path" "$tmp_uri" \
        >> "$run_dir/inputs.tsv"

    if [ -n "$manifest" ]; then
        printf '%s\t%s\t%s\t%s\t%s\n' \
            "$case_id" "$native_run_dir/$case_id.in" "$native_run_dir/$case_id.out" \
            "$native_run_dir/$case_id.err" "$native_run_dir/$case_id.status" >> "$manifest"
        printf 'lsp-transcript-batch-result\t%s\n' "$case_id" >> "$run_dir/expected-results.tsv"
    fi
}

prepare_lsp_cases() {
    run_dir=$1
    cases=$2
    manifest=$3
    mkdir -p "$run_dir"
    tmp_parent="$lsp_fixture_parent/${run_dir##*/}"
    native_run_dir=$run_dir
    native_tmp_parent="$native_fixture_parent/${run_dir##*/}"
    tmp_parent_uri="$fixture_parent_uri/${run_dir##*/}"
    if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        native_run_dir=$(cygpath -m -a -l "$run_dir")
    fi
    if [ -n "$manifest" ]; then
        printf '%s\n' 'typelisp-lsp-transcript-batch-v1' > "$manifest"
        : > "$run_dir/expected-results.tsv"
    fi
    # Each reset seed/probe pair needs the same path in its separate sessions.
    set -- "$tmp_parent/reset-document-shared" "$tmp_parent/reset-compiler-state-shared"
    fixture_index=0
    while IFS="$TAB" read -r path name kind spec || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        fixture_index=$((fixture_index + 1))
        case "$name" in
            lsp/reset-document-* | lsp/reset-compiler-state-*) continue ;;
        esac
        set -- "$@" "$tmp_parent/$fixture_index"
    done < "$cases"
    mkdir -p -- "$@"
    : > "$run_dir/inputs.tsv"
    fixture_index=0
    while IFS="$TAB" read -r path name kind spec || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        fixture_index=$((fixture_index + 1))
        prepare_lsp_case "$run_dir" "$path" "$name" "$kind" "$manifest"
    done < "$cases"
    write_lsp_corpus_inputs "$run_dir/inputs.tsv"
}

run_lsp_fresh_cases() {
    run_dir=$1
    cases=$2
    while IFS="$TAB" read -r path name kind spec || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        case_id=${name%%/*}_${name#*/}
        set +e
        if [ -n "$TIME_BIN" ]; then
            "$TIME_BIN" -f '%e\t%M' -o "$run_dir/$case_id.time" \
                "$COMPILER" lsp < "$run_dir/$case_id.in" \
                > "$run_dir/$case_id.out" 2> "$run_dir/$case_id.err"
            code=$?
        else
            "$COMPILER" lsp < "$run_dir/$case_id.in" \
                > "$run_dir/$case_id.out" 2> "$run_dir/$case_id.err"
            code=$?
        fi
        set -e
        printf '%s\n' "$code" > "$run_dir/$case_id.status"
    done < "$cases"
}

run_lsp_batch_cases() {
    run_dir=$1
    manifest="$run_dir/manifest.tsv"
    compiler_manifest="$native_run_dir/${manifest##*/}"
    batch_stdout="$run_dir/results.tsv"
    batch_stderr="$run_dir/batch.stderr"
    batch_status=0
    if [ -n "$TIME_BIN" ]; then
        if "$TIME_BIN" -f '%e\t%M' -o "$run_dir/batch.time" \
            "$COMPILER" lsp --transcript-batch "$compiler_manifest" \
            --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
            > "$batch_stdout" 2> "$batch_stderr"; then
            :
        else
            batch_status=$?
        fi
    else
        if "$COMPILER" lsp --transcript-batch "$compiler_manifest" \
            --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
            > "$batch_stdout" 2> "$batch_stderr"; then
            :
        else
            batch_status=$?
        fi
    fi
    if [ "$batch_status" -ne 0 ]; then
        echo "LSP transcript batch exited $batch_status" >&2
        sed 's/^/  /' "$batch_stderr" >&2 || true
        return "$batch_status"
    fi
    if [ -s "$batch_stderr" ]; then
        echo "LSP transcript batch wrote unexpected process stderr" >&2
        sed 's/^/  /' "$batch_stderr" >&2 || true
        return 1
    fi
    if ! cmp -s "$run_dir/expected-results.tsv" "$batch_stdout"; then
        echo "LSP transcript batch result rows were missing, duplicated, reordered, or extra" >&2
        diff -u "$run_dir/expected-results.tsv" "$batch_stdout" >&2 || true
        return 1
    fi
}

finish_lsp_phase() {
    ci_timing_set_now_ms
    elapsed=$((CI_TIMING_NOW_MS - phase_start))
    printf '[public-tools] %s %s elapsed_ms=%s\n' "$1" "$2" "$elapsed"
    ci_timing_record_elapsed "$1" "$2" "$elapsed" 0
}

report_lsp_fresh_memory() {
    run_dir=$1
    if [ -n "$TIME_BIN" ]; then
        awk -F '\t' '
            BEGIN { max = 0 }
            $2 + 0 > max { max = $2 + 0 }
            END { printf "[public-tools] LSP fresh max_child_peak_rss_kib=%d\n", max }
        ' "$run_dir"/*.time
    fi
}

report_lsp_batch_memory() {
    run_dir=$1
    if [ -n "$TIME_BIN" ] && [ -f "$run_dir/batch.time" ]; then
        awk -F '\t' '
            { printf "[public-tools] LSP batch child_elapsed_s=%s peak_rss_kib=%s\n", $1, $2 }
        ' "$run_dir/batch.time"
    fi
}

compare_lsp_differential_cases() {
    fresh_dir=$1
    batch_dir=$2
    cases=$3
    while IFS="$TAB" read -r path name kind spec || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        case_id=${name%%/*}_${name#*/}
        errors="$batch_dir/$case_id.errors"
        IFS= read -r fresh_tmp_path < "$fresh_dir/$case_id.tmp-path"
        IFS= read -r fresh_tmp_uri < "$fresh_dir/$case_id.tmp-uri"
        IFS= read -r batch_tmp_path < "$batch_dir/$case_id.tmp-path"
        IFS= read -r batch_tmp_uri < "$batch_dir/$case_id.tmp-uri"
        for stream in out err status; do
            fresh="$fresh_dir/$case_id.$stream"
            batch="$batch_dir/$case_id.$stream"
            if [ ! -f "$fresh" ] || [ ! -f "$batch" ]; then
                printf 'differential %s result missing\n' "$stream" >> "$errors"
                continue
            fi
            fresh_normal="$fresh_dir/$case_id.$stream.normalized"
            batch_normal="$batch_dir/$case_id.$stream.normalized"
            normalize_lsp_differential_stream \
                "$fresh" "$fresh_normal" "$fresh_tmp_path" "$fresh_tmp_uri"
            normalize_lsp_differential_stream \
                "$batch" "$batch_normal" "$batch_tmp_path" "$batch_tmp_uri"
            if ! cmp -s "$fresh_normal" "$batch_normal"; then
                printf 'fresh-vs-batch %s mismatch\n' "$stream" >> "$errors"
            fi
        done
    done < "$cases"
}

check_lsp_cases() {
    run_dir=$1
    cases=$2
    check_list="$run_dir/checks.tsv"
    : > "$check_list"
    while IFS="$TAB" read -r path name kind spec || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        case_id=${name%%/*}_${name#*/}
        out="$run_dir/$case_id.out"
        err="$run_dir/$case_id.err"
        status="$run_dir/$case_id.status"
        errors="$run_dir/$case_id.errors"
        IFS= read -r tmp_path < "$run_dir/$case_id.tmp-path"
        IFS= read -r tmp_uri < "$run_dir/$case_id.tmp-uri"
        if [ ! -f "$out" ] || [ ! -f "$err" ] || [ ! -f "$status" ]; then
            printf 'missing transcript result file\n' >> "$errors"
            : > "$out"
            : > "$err"
            code=255
        else
            code=
            IFS= read -r code < "$status" || :
            code=${code%"$CR"}
            case "$code" in
                '' | *[!0-9]*)
                    printf 'malformed transcript status: %s\n' "$code" >> "$errors"
                    code=255
                    ;;
            esac
        fi
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$spec" "$out" "$err" "$code" "$tmp_path" "$tmp_uri" "$errors" >> "$check_list"
    done < "$cases"
    check_lsp_corpus_results "$check_list" "$HOST_OS"
    while IFS="$TAB" read -r path name kind spec || [ -n "$path" ]; do
        [ -n "$path" ] || continue
        case_id=${name%%/*}_${name#*/}
        report_corpus_result "$name" "$run_dir/$case_id.errors"
    done < "$cases"
}

write_repl_cases() {
    repl_dir="$FIXTURE_ROOT/repl"
    if [ -d "$repl_dir" ]; then
        for path in "$repl_dir"/*.in; do
            [ -f "$path" ] || continue
            case "$path" in
                *.linux.in) continue ;;
            esac
            base=${path%.in}
            printf '%s\t%s\t%s\n' "$path" "repl/${path##*/}" "$base.spec.json"
        done
        if [ "$HOST_OS" = linux ]; then
            for path in "$repl_dir"/*.linux.in; do
                [ -f "$path" ] || continue
                base=${path%.linux.in}
                printf '%s\t%s\t%s\n' "$path" "repl/${path##*/}" "$base.linux.spec.json"
            done
        fi
    fi
}

run_repl_shard() {
    while IFS="$TAB" read -r path name spec <&3; do
        run_repl_fixture "$path" "$name" "$spec" 3<&-
    done 3< "$1"
}

run_repl_corpus() {
    repl_cases="$WORKDIR/repl-cases.tsv"
    write_repl_cases > "$repl_cases"
    repl_shard=0
    # Every fixture uses a separate REPL process. .load reads checked-in files
    # and evaluations create their own temporary directories.
    while IFS="$TAB" read -r path name spec; do
        printf '%s\t%s\t%s\n' "$path" "$name" "$spec" >> "$WORKDIR/repl-shard-$repl_shard"
        repl_shard=$(((repl_shard + 1) % 4))
    done < "$repl_cases"
    repl_pids=
    for shard in "$WORKDIR"/repl-shard-*; do
        [ -f "$shard" ] || continue
        (run_repl_shard "$shard") &
        repl_pids="$repl_pids $!"
    done
    repl_worker_failed=0
    for worker in $repl_pids; do
        wait "$worker" || repl_worker_failed=1
    done
    while IFS="$TAB" read -r path name spec; do
        case_id=${name%%/*}_${name#*/}
        if [ -f "$WORKDIR/$case_id.done" ]; then
            report_corpus_result "$name" "$WORKDIR/$case_id.errors"
        else
            record_fail "$name"
            echo "    - no REPL result"
        fi
    done < "$repl_cases"
    [ "$repl_worker_failed" -eq 0 ]
}

run_lsp_phase() {
    phase=$1
    phase_dir="$WORKDIR/lsp-$phase"
    phase_manifest=
    if [ "$phase" = batch ]; then phase_manifest="$phase_dir/manifest.tsv"; fi
    ci_timing_set_now_ms
    phase_start=$CI_TIMING_NOW_MS
    prepare_lsp_cases "$phase_dir" "$lsp_cases" "$phase_manifest"
    finish_lsp_phase "lsp-$phase" preparation

    ci_timing_set_now_ms
    phase_start=$CI_TIMING_NOW_MS
    case "$phase" in
        fresh) run_lsp_fresh_cases "$phase_dir" "$lsp_cases" ;;
        batch) run_lsp_batch_cases "$phase_dir" ;;
    esac
    finish_lsp_phase "lsp-$phase" compiler
    case "$phase" in
        fresh) report_lsp_fresh_memory "$phase_dir" ;;
        batch) report_lsp_batch_memory "$phase_dir" ;;
    esac
}

cleanup_lsp_root() {
    if [ -n "$lsp_fixture_parent" ]; then rm -rf -- "$lsp_fixture_parent"; fi
}

run_lsp_corpus() {
    lsp_cases="$WORKDIR/lsp-cases.tsv"
    write_lsp_case_list "$lsp_cases"
    case_count=$(wc -l < "$lsp_cases")
    if [ "$case_count" -eq 0 ]; then
        echo "LSP corpus found no fixtures" >&2
        exit 1
    fi

    lsp_fixture_parent=
    trap cleanup_lsp_root EXIT
    trap 'exit 1' HUP INT TERM
    lsp_fixture_parent=$(mktemp -d "${TMPDIR:-/tmp}/typelisp-lsp-fixtures.XXXXXX")
    if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        native_fixture_parent=$(cygpath -m -a -l "$lsp_fixture_parent")
    else
        native_fixture_parent=$(CDPATH= cd -- "$lsp_fixture_parent" && pwd -P)
    fi
    corpus_require_literal_path "$native_fixture_parent"
    fixture_parent_uri=$(file_uri_for_path "$native_fixture_parent")
    case "$LSP_MODE" in
        fresh)
            echo "[public-tools] LSP fresh mode: $case_count process(es)"
            run_lsp_phase fresh
            ;;
        batch)
            echo "[public-tools] LSP batch mode: 1 process for $case_count session(s)"
            run_lsp_phase batch
            ;;
        differential)
            echo "[public-tools] LSP differential mode: $case_count fresh + 1 batch process(es)"
            run_lsp_phase fresh
            run_lsp_phase batch
            ;;
    esac
    ci_timing_set_now_ms
    phase_start=$CI_TIMING_NOW_MS
    if [ "$LSP_MODE" = differential ]; then
        compare_lsp_differential_cases "$WORKDIR/lsp-fresh" "$WORKDIR/lsp-batch" "$lsp_cases"
    fi
    check_lsp_cases "$phase_dir" "$lsp_cases"
    finish_lsp_phase "lsp-$LSP_MODE" validation

    ci_timing_set_now_ms
    phase_start=$CI_TIMING_NOW_MS
    cleanup_lsp_root
    lsp_fixture_parent=
    trap - EXIT HUP INT TERM
    finish_lsp_phase "lsp-$LSP_MODE" cleanup
}

case "$MODE" in
    all)
        run_repl_corpus
        run_lsp_corpus
        ;;
    repl)
        run_repl_corpus
        ;;
    lsp)
        run_lsp_corpus
        ;;
esac

total=$((passed + failed))
printf '\n%s/%s passed\n' "$passed" "$total"
[ "$failed" -eq 0 ]
