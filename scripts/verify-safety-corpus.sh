#!/usr/bin/env sh
set -eu

# verify-safety-corpus.sh - safe-code contract corpus.
#
# The manifest pairs small TypeLisp fixtures with check/run expectations for the
# SPEC.md "Safe code: no undefined behavior" table.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-linux-entry.sh"
. "$ROOT/scripts/lib-source-location.sh"
. "$ROOT/scripts/lib-manifest.sh"
BOUNDED_POOL_LABEL=safety-corpus
. "$ROOT/scripts/lib-ci-gate-runner.sh"
. "$ROOT/scripts/lib-ci-timing.sh"

HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *)
        echo "safety corpus verification is unsupported on this host" >&2
        exit 1
        ;;
esac

GATE_FAIL_PREFIX='FAIL: '
. "$ROOT/scripts/lib-gate.sh"

SELF_TEST_ONLY=false
case "${1:-}" in
    --self-test) SELF_TEST_ONLY=true; shift ;;
    "") ;;
    *) fail "usage: scripts/verify-safety-corpus.sh [--self-test]" ;;
esac
[ "$#" -eq 0 ] || fail "unexpected arguments"

SAFETY_WORKERS=${TYPELISP_SAFETY_WORKERS:-4}
case "$SAFETY_WORKERS" in
    1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) ;;
    *) fail "invalid TYPELISP_SAFETY_WORKERS: $SAFETY_WORKERS (expected 1-8)" ;;
esac
SAFETY_CHECK_CHUNK_SIZE=${TYPELISP_SAFETY_CHECK_CHUNK_SIZE:-128}
SAFETY_RUN_CHUNK_SIZE=${TYPELISP_SAFETY_RUN_CHUNK_SIZE:-24}
SAFETY_JOB_CAP_MIB=448
SAFETY_POOL_BUDGET_MIB=$((SAFETY_WORKERS * SAFETY_JOB_CAP_MIB))

prepare_tools() {
    gate_compiler
    gate_compiler_absolute
    gate_require_compiler
    "$COMPILER" inspect embedded:stdlib.tlci > "$WORKDIR/embedded-stdlib.inspect" ||
        fail "cannot inspect the compiler's embedded stdlib TLCI image"
    grep -Eq '^image-classification: code-bearing[[:space:]]*$' "$WORKDIR/embedded-stdlib.inspect" ||
        fail "the safety corpus requires a code-bearing embedded stdlib TLCI image"
    # Run jobs fork from this shell and inherit the resolved archive path.
    stdlib_archive_resolve_triple "$STDLIB_ARCHIVE_TRIPLE" "$COMPILER"
    if [ "$HOST_OS" = linux ]; then
        RUNNER_AS=$(command -v as) || fail "missing assembler: as"
        RUNNER_LD=$(command -v ld) || fail "missing linker: ld"
    else
        RUNNER_AS=$COMPILER
        RUNNER_LD=$(command -v lld-link) || fail "missing linker: lld-link"
    fi
    RUNNER_AS=$(ci_gate_runner_tool "$RUNNER_AS") || fail "cannot resolve assembler path"
    RUNNER_LD=$(ci_gate_runner_tool "$RUNNER_LD") || fail "cannot resolve linker path"
    RUNNER_ARCHIVE=$(ci_gate_runner_path "$STDLIB_ARCHIVE_PATH") || fail "cannot resolve archive path"
    ci_timing_run native-runner build ci_gate_runner_build || fail "cannot build native gate runner"
}

MANIFEST=${TYPELISP_SAFETY_MANIFEST:-tests/safety/manifest.d}
if [ ! -d "$MANIFEST" ]; then
    echo "safety corpus manifest directory does not exist: $MANIFEST" >&2
    exit 1
fi

default_workdir=target/safety-corpus-verify
if [ "$SELF_TEST_ONLY" = true ]; then
    default_workdir=target/exp/safety-oracle-self-test
fi
WORKDIR=${TYPELISP_SAFETY_WORKDIR:-$default_workdir}
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
NORMALIZED_MANIFEST="$WORKDIR/manifest.normalized"
manifest_concat_dir "$MANIFEST" > "$NORMALIZED_MANIFEST"

BUILD_TARGET=linux-x86_64
TARGET_CFG_ARGS="--cfg linux --cfg unix --cfg target-linux --cfg os-linux"
if [ "$HOST_OS" = windows ]; then
    BUILD_TARGET=windows-x86_64
    TARGET_CFG_ARGS="--cfg windows --cfg target-windows --cfg os-windows"
fi

STDLIB_ARCHIVE_TRIPLE=x86_64-unknown-linux-gnu
[ "$HOST_OS" != windows ] || STDLIB_ARCHIVE_TRIPLE=x86_64-pc-windows-msvc
case "$WORKDIR" in
    /*) WORKDIR_ABS=$WORKDIR ;;
    *) WORKDIR_ABS=$ROOT/$WORKDIR ;;
esac

host_path() {
    if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1"
    else
        printf '%s\n' "$1"
    fi
}

DIAGNOSTIC_PATH_AWK='
    function rewrite_diagnostic_path(line, prefix, replacement,    slashed, search, at, next_byte, result) {
        slashed = line
        gsub(/\\/, "/", slashed)
        search = slashed
        if (prefix ~ /^[A-Za-z]:\//) {
            prefix = tolower(prefix)
            search = tolower(search)
        }
        while ((at = index(search, prefix)) > 0) {
            next_byte = at + length(prefix)
            match(substr(slashed, next_byte), /^[[:alnum:]_./-]*/)
            result = result substr(line, 1, at - 1) replacement substr(slashed, next_byte, RLENGTH)
            next_byte += RLENGTH
            line = substr(line, next_byte)
            slashed = substr(slashed, next_byte)
            search = substr(search, next_byte)
        }
        return result line
    }
    function normalize_diagnostic_paths(line) {
        if (line ~ /^  --> /) gsub(/\\/, "/", line)
        if (work_root != "") {
            line = rewrite_diagnostic_path(line, work_root "/source-only-stdlib/", "stdlib/")
            line = rewrite_diagnostic_path(line, work_root "/source-stdlib-cwd/stdlib/", "stdlib/")
            line = rewrite_diagnostic_path(line, work_root "/fixtures/tests/integration/", "tests/integration/")
        }
        if (repo_root != "") line = rewrite_diagnostic_path(line, repo_root "/", "")
        return line
    }
'

assert_contains() {
    file=$1
    needle=$2
    if ! grep -F -- "$needle" "$file" >/dev/null; then
        echo "expected substring: $needle" >&2
        echo "actual output:" >&2
        sed 's/^/  /' "$file" >&2 || true
        return 1
    fi
}

# An expected rejection is a normal checker exit with a structured diagnostic
# for the intended operation. In particular, a diagnostic followed by a signal
# is a compiler failure, not evidence that the checker rejected safely.
classify_check_status() {
    case "$1" in
        0|1) echo normal ;;
        124|125|126|127|130|137|143) echo infrastructure-resource-failure ;;
        *)
            if [ "$1" -gt 128 ]; then
                echo compiler-crash
            else
                echo infrastructure-resource-failure
            fi ;;
    esac
}

# Single-pass CRLF-safe classifier for one `typelisp check --batch` stream.
# Meta rows are `row_order|case_id|mode|source|diagnostic_source|stderr_contains`.
# Each entry in BATCH_OUT is framed by line counts:
#   CHECK_BATCH_ENTRY|<index>|<status>|<out_lines>|<err_lines>|<path>
# followed by exact <out_lines> stdout lines and <err_lines> stderr lines,
# terminated by `CHECK_BATCH_END|<count>`.
classify_check_batch_stream() {
    _ccb_meta=$1
    _ccb_out=$2
    _ccb_err=$3
    _ccb_rc=$4
    _ccb_route=$5
    _ccb_rej=$6
    _ccb_label=$7
    _ccb_parity=${8:-}

    _ccb_status=$(classify_check_status "$_ccb_rc")
    if [ "$_ccb_status" != normal ]; then
        show_stream_if_nonempty stderr "$_ccb_err"
        echo "FAIL: batch chunk $_ccb_label $_ccb_status (exit $_ccb_rc)" >&2
        return 1
    fi
    if [ "$_ccb_rc" -ne 0 ]; then
        show_stream_if_nonempty stdout "$_ccb_out"
        show_stream_if_nonempty stderr "$_ccb_err"
        echo "FAIL: batch chunk $_ccb_label check --batch failed with exit $_ccb_rc" >&2
        return 1
    fi
    if [ -s "$_ccb_err" ]; then
        show_stream_if_nonempty stderr "$_ccb_err"
        echo "FAIL: batch chunk $_ccb_label emitted unexpected batch stderr" >&2
        return 1
    fi

    : > "$_ccb_rej"
    if [ -n "$_ccb_parity" ]; then
        : > "$_ccb_parity"
    fi
    awk -v meta_file="$_ccb_meta" \
        -v route="$_ccb_route" \
        -v rej_file="$_ccb_rej" \
        -v parity_file="$_ccb_parity" \
        -v label="$_ccb_label" \
        -v repo_root="${ROOT_HOST:-}" \
        -v work_root="${WORKDIR_HOST:-}" "$DIAGNOSTIC_PATH_AWK"'
        function fail_entry(msg, out_n, err_n,    k) {
            if (rej_file != "") close(rej_file)
            if (out_n > 0) {
                print "stdout:" > "/dev/stderr"
                for (k = 1; k <= out_n; k++) print "  " out_buf[k] > "/dev/stderr"
            }
            if (err_n > 0) {
                print "stderr:" > "/dev/stderr"
                for (k = 1; k <= err_n; k++) print "  " err_buf[k] > "/dev/stderr"
            }
            print "FAIL: " msg > "/dev/stderr"
            failed = 1
            exit 1
        }
        function classify_status(c) {
            if (c == 0 || c == 1) return "normal"
            if (c == 124 || c == 125 || c == 126 || c == 127 || c == 130 || c == 137 || c == 143)
                return "infrastructure-resource-failure"
            if (c > 128) return "compiler-crash"
            return "infrastructure-resource-failure"
        }
        function same_path(actual, expected) {
            return actual == expected ||
                (length(actual) > length(expected) &&
                 substr(actual, length(actual) - length(expected)) == "/" expected)
        }
        function diag_finish() {
            if (d_is_error && !d_primary) d_malformed = 1
            if (d_is_error && d_intended && d_located) d_matched = 1
        }
        # A reviewed manifest row may name one exact legacy parse fallback.
        # Extra headers, even duplicates, require their own specific code.
        function parse_fallback_allowed(err_n, needle,    k, seen) {
            for (k = 1; k <= err_n; k++) {
                if (err_buf[k] ~ /^error\[E0100\]: / &&
                    (err_buf[k] != needle || ++seen > 1)) return 0
            }
            return 1
        }
        function classify_rejection(code, out_n, err_n, diag_src, needle,    k, line, loc, path, st) {
            st = classify_status(code)
            if (st != "normal") return st
            if (code == 0) return "accepted-invalid"
            if (out_n > 0) return "malformed-output"
            d_header = 0
            d_is_error = 0
            d_primary = 0
            d_located = 0
            d_intended = 0
            d_matched = 0
            d_malformed = 0
            d_wrong = 0
            for (k = 1; k <= err_n; k++) {
                line = err_buf[k]
                if (index(line, "__tl_tc_") > 0) d_wrong = 1
                if (line ~ /^(error|warning|note)(\[[A-Z][0-9]+\])?: /) {
                    diag_finish()
                    d_header = 1
                    d_is_error = (line ~ /^error(\[E[0-9][0-9][0-9][0-9]\])?: /)
                    if (line ~ /^error/ && !d_is_error) d_malformed = 1
                    d_primary = 0
                    d_located = 0
                    d_intended = (index(line, needle) > 0)
                    if (line ~ /^error\[E0200\]: /) d_wrong = 1
                } else if (line ~ /^  --> /) {
                    if (!d_header) d_malformed = 1
                    loc = substr(line, 7)
                    gsub(/\\/, "/", loc)
                    if (loc !~ /:[1-9][0-9]*:[1-9][0-9]*$/) d_malformed = 1
                    if (d_primary && needle ~ /:[1-9][0-9]*:[1-9][0-9]*$/ && same_path(loc, needle))
                        d_intended = 1
                    if (!d_primary) {
                        d_primary = 1
                        path = loc
                        if (diag_src !~ /:[1-9][0-9]*:[1-9][0-9]*$/)
                            sub(/:[0-9]+:[0-9]+$/, "", path)
                        d_located = same_path(path, diag_src)
                    }
                } else if (line ~ /^   = (help|note|label): /) {
                    if (!d_header) d_malformed = 1
                    if (index(line, needle) > 0) d_intended = 1
                } else if (line ~ /^ *([0-9]+ )?\|/) {
                    if (!d_header) d_malformed = 1
                } else if (line ~ /^$/) {
                    continue
                } else {
                    d_malformed = 1
                }
            }
            diag_finish()
            if (d_malformed) return "malformed-output"
            if (d_wrong || !d_matched || !parse_fallback_allowed(err_n, needle)) return "wrong-diagnostic"
            return "rejected-invalid"
        }
        function check_decoded(case_label, err_n, out_n,    k) {
            for (k = 1; k <= err_n; k++) {
                if (index(err_buf[k], "error[E0200]") > 0)
                    fail_entry(case_label " regressed to generic E0200; assign a specific code or update the taxonomy", out_n, err_n)
                if (index(err_buf[k], "__tl_tc_") > 0)
                    fail_entry(case_label " rendered an internal typecheck error transport instead of decoding it", out_n, err_n)
            }
        }
        # Arena brands and unsupported CTFE call symbols have per-compilation
        # IDs. Preserve names, kinds and equality by numbering on first use.
        function normalize_diagnostic_ids(line,    pattern, id, kind, normalized) {
            pattern = "arena-brand/(ordinary|atomic)#[0-9]+"
            if (line ~ /^error\[E0506\]: unsupported compile-time call .* resolved as /)
                pattern = "#[0-9]+"
            while (match(line, pattern)) {
                id = substr(line, RSTART, RLENGTH)
                kind = id
                sub(/#[0-9]+$/, "#", kind)
                if (!(id in diagnostic_ids)) diagnostic_ids[id] = ++diagnostic_id_count
                normalized = normalized substr(line, 1, RSTART - 1) kind diagnostic_ids[id]
                line = substr(line, RSTART + RLENGTH)
            }
            return normalized line
        }
        BEGIN {
            total = 0
            while ((getline mline < meta_file) > 0) {
                sub(/\r$/, "", mline)
                n = split(mline, f, "|")
                if (n < 6) {
                    print "FAIL: malformed batch meta row in " label > "/dev/stderr"
                    failed = 1
                    exit 1
                }
                m_order[total] = f[1]
                m_id[total] = f[2]
                m_mode[total] = f[3]
                m_src[total] = f[4]
                m_diag[total] = f[5]
                gsub(/\\/, "/", m_diag[total])
                # Reconstruct field 6 verbatim (in case stderr needle ever had more fields)
                needle_text = f[6]
                for (j = 7; j <= n; j++) needle_text = needle_text "|" f[j]
                m_needle[total] = needle_text
                total++
            }
            close(meta_file)
            if (total == 0) {
                print "FAIL: empty batch meta in " label > "/dev/stderr"
                failed = 1
                exit 1
            }

            for (i = 0; i < total; i++) {
                if ((getline hdr) <= 0)
                    fail_entry(label " truncated before entry " i " (" m_id[i] ")", 0, 0)
                sub(/\r$/, "", hdr)
                if (hdr !~ /^CHECK_BATCH_ENTRY\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|/)
                    fail_entry(label " malformed batch header at entry " i ": " hdr, 0, 0)
                split(hdr, hf, "|")
                if ((hf[2] + 0) != i)
                    fail_entry(label " entry index mismatch: expected " i ", got " hf[2], 0, 0)
                code = hf[3] + 0
                out_n = hf[4] + 0
                err_n = hf[5] + 0
                delete out_buf
                delete err_buf
                for (k = 1; k <= out_n; k++) {
                    if ((getline line) <= 0)
                        fail_entry(m_id[i] " truncated batch stdout", k - 1, 0)
                    sub(/\r$/, "", line)
                    out_buf[k] = line
                }
                for (k = 1; k <= err_n; k++) {
                    if ((getline line) <= 0)
                        fail_entry(m_id[i] " truncated batch stderr", out_n, k - 1)
                    sub(/\r$/, "", line)
                    err_buf[k] = normalize_diagnostic_paths(line)
                }

                cid = m_id[i]
                mode = m_mode[i]
                if (mode == "check-ok") {
                    obs = classify_status(code)
                    if (obs != "normal")
                        fail_entry(cid " " obs " (exit " code ")", out_n, err_n)
                    if (code != 0)
                        fail_entry(cid " rejected-valid (exit " code ")", out_n, err_n)
                    if (err_n != 0)
                        fail_entry(cid " expected empty check stderr", out_n, err_n)
                    if (out_n != 1 || out_buf[1] != "Type checking passed!")
                        fail_entry(cid " malformed-output: missing check success record", out_n, err_n)
                } else if (mode == "check-fail") {
                    obs = classify_rejection(code, out_n, err_n, m_diag[i], m_needle[i])
                    printf "%s\t%s\t%d\t%s\n", m_order[i], cid, code, obs >> rej_file
                    if (obs != "rejected-invalid")
                        fail_entry(cid " " obs " (exit " code "; expected located diagnostic: " m_needle[i] ")", out_n, err_n)
                    check_decoded(cid, err_n, out_n)
                } else if (mode == "check-ok-windows") {
                    if (code != 0)
                        fail_entry(cid " expected Windows-target check success (" route " stdlib), got " code, out_n, err_n)
                    if (err_n != 0)
                        fail_entry(cid " expected empty Windows-target check stderr (" route " stdlib)", out_n, err_n)
                } else if (mode == "check-fail-windows") {
                    if (code == 0)
                        fail_entry(cid " expected Windows-target check failure (" route " stdlib)", out_n, err_n)
                    found_needle = 0
                    for (k = 1; k <= err_n; k++) {
                        if (index(err_buf[k], m_needle[i]) > 0) {
                            found_needle = 1
                            break
                        }
                    }
                    if (!found_needle)
                        fail_entry(cid " Windows-target stderr did not match expectation (" route " stdlib): " m_needle[i], out_n, err_n)
                    if (!parse_fallback_allowed(err_n, m_needle[i]))
                        fail_entry(cid " emitted an unlisted E0100 (" route " stdlib)", out_n, err_n)
                    check_decoded(cid " (" route " stdlib)", err_n, out_n)
                } else {
                    fail_entry(cid " unexpected mode in check batch: " mode, out_n, err_n)
                }
                if (parity_file != "") {
                    printf "%s|exit|%d\n", cid, code >> parity_file
                    delete diagnostic_ids
                    diagnostic_id_count = 0
                    primary = 1
                    for (k = 1; k <= err_n; k++) {
                        line = err_buf[k]
                        # The excerpt and unlabelled caret are presentation.
                        # Keep every location and every text-bearing line.
                        if (line ~ /^ *[0-9]+ *\|/ || line ~ /^ *\|[ ^~]*$/) continue
                        if (line ~ /^(error|warning|note)(\[[A-Z][0-9]+\])?: /) primary = 1
                        kind = "stderr"
                        if (line ~ /^  --> / && primary) {
                            kind = "primary"
                            primary = 0
                        }
                        printf "%s|%s|%s\n", cid, kind, normalize_diagnostic_ids(line) >> parity_file
                    }
                }
            }

            if ((getline end_line) <= 0)
                fail_entry(label " missing CHECK_BATCH_END sentinel", 0, 0)
            sub(/\r$/, "", end_line)
            if (end_line != "CHECK_BATCH_END|" total)
                fail_entry(label " unexpected CHECK_BATCH_END sentinel: " end_line " (expected " total ")", 0, 0)
            if ((getline trailing) > 0)
                fail_entry(label " unexpected trailing line after CHECK_BATCH_END: " trailing, 0, 0)
            close(rej_file)
            if (parity_file != "") close(parity_file)
            exit 0
        }
    ' < "$_ccb_out"
}

require_check_parity() {
    awk -v label="$1" -v host_file="$2" '
        function mismatch(host, embedded) {
            print "FAIL: " label " host-embedded differs from interpreted host" > "/dev/stderr"
            print "  host:          " host > "/dev/stderr"
            print "  host-embedded: " embedded > "/dev/stderr"
            failed = 1
            exit 1
        }
        function improved_primary(host, embedded) {
            if (host !~ /^[^|]+\|primary\|  --> .+:1:1$/ ||
                embedded !~ /^[^|]+\|primary\|  --> .+:[1-9][0-9]*:[1-9][0-9]*$/ ||
                embedded ~ /:1:1$/) return 0
            sub(/:[0-9]+:[0-9]+$/, "", host)
            sub(/:[0-9]+:[0-9]+$/, "", embedded)
            return host == embedded
        }
        {
            if ((getline host < host_file) != 1) mismatch("<missing record>", $0)
            if (host != $0 && !improved_primary(host, $0)) mismatch(host, $0)
        }
        END {
            if (failed) exit 1
            if ((getline host < host_file) != 0) mismatch(host, "<missing record>")
        }
    ' < "$3"
}

run_case() {
    out=$1
    err=$2
    shift 2
    # Run the case once. A crash is a real bug, not a flake — do not retry it.
    set +e
    "$@" < /dev/null > "$out" 2> "$err"
    code=$?
    set -e
}

show_stream_if_nonempty() {
    label=$1
    file=$2
    if [ -s "$file" ]; then
        echo "$label:" >&2
        sed 's/^/  /' "$file" >&2 || true
    fi
}

# Drive every rejection oracle mutation directly through the production
# `classify_check_batch_stream` classifier using single-entry framed probes.
rejection_oracle_self_test() {
    oracle_dir="$WORKDIR/oracle-self-test"
    mkdir -p "$oracle_dir"
    oracle_out="$oracle_dir/oracle.out"
    oracle_err="$oracle_dir/oracle.err"
    oracle_meta="$oracle_dir/oracle.meta"
    oracle_stream="$oracle_dir/oracle.stream"
    oracle_batch_err="$oracle_dir/oracle.batch.err"
    oracle_rej="$oracle_dir/oracle.rej"
    : > "$oracle_out"
    : > "$oracle_batch_err"
    oracle_count=0
    oracle_probe() {
        _op_name=$1
        _op_code=$2
        _op_want=$3
        _op_source=$4
        _op_needle=$5
        _op_out_n=$(wc -l < "$oracle_out" | tr -d ' ')
        _op_err_n=$(wc -l < "$oracle_err" | tr -d ' ')
        printf '1|%s|check-fail|fixture.tl|%s|%s\n' \
            "$_op_name" "$_op_source" "$_op_needle" > "$oracle_meta"
        {
            printf 'CHECK_BATCH_ENTRY|0|%s|%s|%s|fixture.tl\n' \
                "$_op_code" "$_op_out_n" "$_op_err_n"
            cat "$oracle_out"
            cat "$oracle_err"
            printf 'CHECK_BATCH_END|1\n'
        } > "$oracle_stream"
        set +e
        classify_check_batch_stream \
            "$oracle_meta" "$oracle_stream" "$oracle_batch_err" 0 host \
            "$oracle_rej" "oracle-$_op_name" 2>/dev/null
        _op_rc=$?
        set -e
        _op_actual=$(awk -F '\t' 'NR == 1 { print $4 }' "$oracle_rej")
        [ "$_op_actual" = "$_op_want" ] || fail "oracle $_op_name: expected $_op_want, got $_op_actual"
        if [ "$_op_want" = rejected-invalid ]; then
            [ "$_op_rc" -eq 0 ] || fail "oracle $_op_name: production batch classifier rejected valid probe (exit $_op_rc)"
        else
            [ "$_op_rc" -ne 0 ] || fail "oracle $_op_name: production batch classifier accepted $_op_want probe"
        fi
        oracle_count=$((oracle_count + 1))
    }
    oracle_expect() {
        oracle_probe "$1" "$2" "$3" "${4:-fixture.tl}" 'intended move'
    }
    oracle_expect_needle() {
        oracle_probe "$1" "$2" "$3" fixture.tl "$4"
    }
    oracle_diagnostic() {
        printf 'error[E0214]: intended move\n  --> %s\n   |\n 3 | (consume value)\n   | ^\n' "$1" > "$oracle_err"
    }
    oracle_diagnostic fixture.tl:3:1
    oracle_expect located 1 rejected-invalid
    printf '  --> provider.tl:8:9\n   |\n   = label: expanded here\n' >> "$oracle_err"
    oracle_expect expansion-label 1 rejected-invalid
    printf 'error: intended move\n  --> fixture.tl:3:1\n' > "$oracle_err"
    oracle_expect macro-diagnostic-without-code 1 rejected-invalid
    oracle_diagnostic fixture.tl:3:1
    oracle_expect exact-location 1 rejected-invalid fixture.tl:3:1
    oracle_expect wrong-operation-location 1 wrong-diagnostic fixture.tl:4:1
    oracle_expect accepted 0 accepted-invalid
    oracle_expect diagnostic-then-segv 139 compiler-crash
    oracle_expect diagnostic-then-abort 134 compiler-crash
    oracle_expect timed-out 124 infrastructure-resource-failure
    oracle_expect killed 137 infrastructure-resource-failure
    oracle_expect not-executed 127 infrastructure-resource-failure
    oracle_expect unsupported-exit 2 infrastructure-resource-failure
    printf 'Segmentation fault\n' >> "$oracle_err"
    oracle_expect crash-text-with-exit-one 1 malformed-output
    oracle_diagnostic fixture.tl:3:1
    printf 'Type checking passed!\n' > "$oracle_out"
    oracle_expect contradictory-success 1 malformed-output
    : > "$oracle_out"
    oracle_diagnostic unrelated.tl:3:1
    oracle_expect wrong-source 1 wrong-diagnostic
    printf '  --> fixture.tl:3:1\n' >> "$oracle_err"
    oracle_expect secondary-is-not-primary 1 wrong-diagnostic
    oracle_diagnostic fixture.tl:0:0
    oracle_expect unlocated 1 malformed-output
    printf 'error[E0214]: intended move\n' > "$oracle_err"
    oracle_expect truncated 1 malformed-output
    printf 'error[E0103]: parse error\n  --> fixture.tl:3:1\n 3 | intended move\n' > "$oracle_err"
    oracle_expect source-echo-is-not-diagnostic 1 wrong-diagnostic
    printf 'error[E0103]: unrelated error\n  --> intended move.tl:3:1\n' > "$oracle_err"
    oracle_expect location-is-not-diagnostic 1 wrong-diagnostic 'intended move.tl'
    printf 'error[E0103]: unrelated error\n  --> fixture.tl:3:1\n  --> fixture.tl:9:2\n   |\n   = label: declared here\n' > "$oracle_err"
    oracle_expect_needle related-location 1 rejected-invalid fixture.tl:9:2
    oracle_expect_needle primary-location-is-not-diagnostic 1 wrong-diagnostic fixture.tl:3:1
    printf 'error[E0103]: one\n  --> fixture.tl:3:1\nerror[E0103]: two\n  --> other.tl:1:1\n  --> fixture.tl:9:2\n' > "$oracle_err"
    oracle_expect_needle related-location-other-diagnostic 1 wrong-diagnostic fixture.tl:9:2
    printf 'error[E0103]: parse error\n  --> fixture.tl:3:1\nerror[E0214]: intended move\n  --> other.tl:1:1\n' > "$oracle_err"
    oracle_expect mismatched-diagnostic-blocks 1 wrong-diagnostic
    printf 'error[E0100]: intended move\n  --> fixture.tl:3:1\n' > "$oracle_err"
    oracle_expect unlisted-parse-fallback 1 wrong-diagnostic
    oracle_expect_needle listed-parse-fallback 1 rejected-invalid 'error[E0100]: intended move'
    printf 'error[E0100]: intended move\n  --> fixture.tl:4:1\n' >> "$oracle_err"
    oracle_expect_needle extra-parse-fallback 1 wrong-diagnostic 'error[E0100]: intended move'
    printf 'error[E0200]: intended move\n  --> fixture.tl:3:1\n' > "$oracle_err"
    oracle_expect generic-taxonomy 1 wrong-diagnostic
    printf 'error[E0214]: intended move __tl_tc_transport\n  --> fixture.tl:3:1\n' > "$oracle_err"
    oracle_expect undecoded-transport 1 wrong-diagnostic
    : > "$oracle_err"
    oracle_expect empty 1 wrong-diagnostic
    oracle_diagnostic /absolute/root/fixture.tl:3:1
    oracle_expect absolute-path 1 rejected-invalid
    oracle_diagnostic 'C:\root\fixture.tl:3:1'
    oracle_expect windows-path 1 rejected-invalid
    # Exercise the actual subprocess status/stream capture as well as planted
    # observations. Disable core dumps for the deliberately aborted child.
    run_case "$oracle_out" "$oracle_err" sh -c '
        ulimit -c 0
        printf "error[E0214]: intended move\n  --> fixture.tl:3:1\n" >&2
        kill -ABRT $$
    ' 2> "$WORKDIR/oracle-subprocess-driver.err"
    oracle_expect subprocess-diagnostic-then-abort "$code" compiler-crash
    # Every converted production-source row retains its exact primary span.
    # Plant the expected diagnostic, then alter only its line or column.
    while IFS='|' read -r anchor_id anchor_mode anchor_source anchor_location anchor_needle; do
        case "$anchor_location" in @loc\{*) ;; *) continue ;; esac
        anchor_expected=$(resolve_source_locations "$anchor_location") || fail "$anchor_id invalid source anchor"
        anchor_column=${anchor_expected##*:}
        anchor_prefix=${anchor_expected%:*}
        anchor_line=${anchor_prefix##*:}
        anchor_path=${anchor_prefix%:*}
        for anchor_mutation in correct wrong-line wrong-column; do
            anchor_actual=$anchor_expected
            case "$anchor_mutation" in
                wrong-line) anchor_actual=$anchor_path:$((anchor_line + 1)):$anchor_column ;;
                wrong-column) anchor_actual=$anchor_path:$anchor_line:$((anchor_column + 1)) ;;
            esac
            printf 'error[E0206]: %s\n  --> %s\n' "$anchor_needle" "$anchor_actual" > "$oracle_err"
            anchor_want=wrong-diagnostic
            [ "$anchor_mutation" != correct ] || anchor_want=rejected-invalid
            oracle_probe "${anchor_id}_${anchor_mutation}" 1 "$anchor_want" "$anchor_expected" "$anchor_needle"
        done
    done < "$NORMALIZED_MANIFEST"
    echo "safety rejection oracle passed $oracle_count mutation/control cases"
}

# Verify CRLF-safe line-count framing and fail-closed batch mutations.
batch_framing_self_test() {
    bf_dir="$WORKDIR/batch-framing-self-test"
    mkdir -p "$bf_dir"
    bf_meta="$bf_dir/meta"
    bf_out="$bf_dir/out"
    bf_err="$bf_dir/err"
    bf_rej="$bf_dir/rej"
    : > "$bf_err"

    # Control: mixed check-ok + check-fail with CRLF line endings and a spoofed
    # header inside echoed source code (must be consumed as payload, not header).
    printf '1|ok_case|check-ok|ok.tl|ok.tl|-\n2|fail_case|check-fail|fail.tl|fail.tl:3:1|intended move\n' > "$bf_meta"
    printf 'CHECK_BATCH_ENTRY|0|0|1|0|ok.tl\r\nType checking passed!\r\nCHECK_BATCH_ENTRY|1|1|0|4|fail.tl\r\nerror[E0214]: intended move\r\n  --> C:\\repo\\fail.tl:3:1\r\n 3 | CHECK_BATCH_ENTRY|0|0|0|0|spoof.tl\r\n   | ^\r\nCHECK_BATCH_END|2\r\n' > "$bf_out"
    classify_check_batch_stream "$bf_meta" "$bf_out" "$bf_err" 0 host "$bf_rej" "self-test-crlf" "$bf_dir/host.parity" ||
        fail "batch framing self-test rejected valid CRLF framed stream"
    grep -Fq 'fail_case	1	rejected-invalid' "$bf_rej" ||
        fail "batch framing self-test did not record rejection row"

    # Mutation 1: missing CHECK_BATCH_END sentinel must fail.
    sed '$d' "$bf_out" > "$bf_dir/missing-end.out"
    if classify_check_batch_stream "$bf_meta" "$bf_dir/missing-end.out" "$bf_err" 0 host "$bf_rej" "self-test-missing-end" 2>/dev/null; then
        fail "batch framing self-test accepted stream without CHECK_BATCH_END"
    fi

    # Mutation 2: non-empty batch stderr must fail.
    printf 'unexpected noise\n' > "$bf_dir/noisy.err"
    if classify_check_batch_stream "$bf_meta" "$bf_out" "$bf_dir/noisy.err" 0 host "$bf_rej" "self-test-stderr" 2>/dev/null; then
        fail "batch framing self-test accepted non-empty batch stderr"
    fi

    # Mutation 3: compiler crash exit status must fail even if stream looks valid.
    if classify_check_batch_stream "$bf_meta" "$bf_out" "$bf_err" 139 host "$bf_rej" "self-test-crash" 2>/dev/null; then
        fail "batch framing self-test accepted crashed batch process"
    fi

    # Mutation 4: check-fail with contradictory stdout must fail.
    printf 'CHECK_BATCH_ENTRY|0|0|1|0|ok.tl\r\nType checking passed!\r\nCHECK_BATCH_ENTRY|1|1|1|2|fail.tl\r\nType checking passed!\r\nerror[E0214]: intended move\r\n  --> fail.tl:3:1\r\nCHECK_BATCH_END|2\r\n' > "$bf_dir/contradictory.out"
    if classify_check_batch_stream "$bf_meta" "$bf_dir/contradictory.out" "$bf_err" 0 host "$bf_rej" "self-test-contradictory" 2>/dev/null; then
        fail "batch framing self-test accepted check-fail with stdout"
    fi

    # Mutation 5: a valid file with a framed doctest advisory keeps batch stderr
    # empty and attributes the warning to that specific entry.
    printf '1|ok_doctest|check-ok|ok_doctest.tl|ok_doctest.tl|-\n' > "$bf_dir/adv.meta"
    printf 'CHECK_BATCH_ENTRY|0|0|1|2|ok_doctest.tl\nType checking passed!\nwarning: unnecessary unsafe block\n  --> ok_doctest.tl.doctest.0:1:22\nCHECK_BATCH_END|1\n' > "$bf_dir/adv.out"
    if classify_check_batch_stream "$bf_dir/adv.meta" "$bf_dir/adv.out" "$bf_err" 0 host "$bf_rej" "self-test-doctest-advisory" 2> "$bf_dir/adv.diag"; then
        fail "batch framing self-test accepted check-ok entry with framed advisory stderr"
    fi
    grep -Fq 'ok_doctest expected empty check stderr' "$bf_dir/adv.diag" ||
        fail "batch framing self-test did not attribute framed doctest advisory to ok_doctest"
    grep -Fq 'warning: unnecessary unsafe block' "$bf_dir/adv.diag" ||
        fail "batch framing self-test did not preserve framed doctest advisory text"

    # Both rejections satisfy the manifest oracle. The native-only message
    # change must still fail the production parity comparison.
    sed 's/intended move/intended move (native mutation)/' "$bf_out" > "$bf_dir/native.out"
    classify_check_batch_stream "$bf_meta" "$bf_dir/native.out" "$bf_err" 0 host-embedded \
        "$bf_rej" "self-test-parity" "$bf_dir/native.parity" ||
        fail "parity mutation failed the manifest oracle before comparison"
    if require_check_parity fail_case "$bf_dir/host.parity" "$bf_dir/native.parity" > "$bf_dir/parity.diff" 2>&1; then
        fail "batch framing self-test accepted native-only diagnostic divergence"
    fi
    assert_contains "$bf_dir/parity.diff" 'FAIL: fail_case host-embedded differs from interpreted host'

    # Both spans satisfy the file-only oracle. The Windows spelling of the
    # same repo-relative path must agree in the header and both locations.
    printf '1|span_case|check-fail|tests/fail.tl|stdlib/fail.tl|cannot read import tests/fail.tl\n' > "$bf_dir/span.meta"
    printf 'CHECK_BATCH_ENTRY|0|1|0|5|tests/fail.tl\r\nerror[E0301]: cannot read import tests/fail.tl\r\n  --> stdlib/fail.tl:1:1\r\n   | ^\r\n  --> tests/fail.tl:9:9\r\n   |         ^ in expansion of macro `example` invoked here\r\nCHECK_BATCH_END|1\r\n' > "$bf_dir/span-host.out"
    printf 'CHECK_BATCH_ENTRY|0|1|0|5|tests/fail.tl\nerror[E0301]: cannot read import c:\\repo\\tests\\fail.tl\n  --> c:\\repo\\scratch\\source-only-stdlib\\fail.tl:9:9\n   |         ^^^^^^\n  --> c:\\repo\\tests\\fail.tl:9:9\n   |         ^ in expansion of macro `example` invoked here\nCHECK_BATCH_END|1\n' > "$bf_dir/span-native.out"
    (
        ROOT_HOST=C:/repo
        WORKDIR_HOST=C:/repo/scratch
        classify_check_batch_stream "$bf_dir/span.meta" "$bf_dir/span-host.out" "$bf_err" 0 host \
            "$bf_rej" self-test-span "$bf_dir/span-host.parity" &&
        classify_check_batch_stream "$bf_dir/span.meta" "$bf_dir/span-native.out" "$bf_err" 0 host-embedded \
            "$bf_rej" self-test-span "$bf_dir/span-native.parity"
    ) || fail "parity span control failed the manifest oracle before comparison"
    require_check_parity span_case "$bf_dir/span-host.parity" "$bf_dir/span-native.parity" ||
        fail "batch framing self-test rejected primary span improvement"
    if require_check_parity span_case "$bf_dir/span-native.parity" "$bf_dir/span-host.parity" > "$bf_dir/span.diff" 2>&1; then
        fail "batch framing self-test accepted native-only primary span degradation"
    fi
    assert_contains "$bf_dir/span.diff" 'FAIL: span_case host-embedded differs from interpreted host'

    echo "safety batch framing self-test passed (CRLF + 7 mutations)"
}

count_and_validate_manifest() {
    awk -F '|' '
        !/^#/ && NF {
            if (NF != 5 || $1 == "" || seen[$1]++) invalid = 1
            count++
        }
        END { if (invalid) exit 1; print count + 0 }
    ' "$1"
}

# Verify fragment-directory loading fails closed on missing/empty/stray/nested/
# invalid/symlink entries, preserves LC_ALL=C order and LF normalization, and
# rejects cross-fragment duplicate IDs or malformed rows.
manifest_dir_self_test() {
    md_dir="$WORKDIR/manifest-dir-self-test"
    mkdir -p "$md_dir"
    md_out="$md_dir/out.manifest"
    md_err="$md_dir/err.txt"

    expect_md_fail() {
        _md_label=$1
        _md_target=$2
        _md_expected=$3
        if manifest_concat_dir "$_md_target" > "$md_out" 2> "$md_err"; then
            fail "manifest-dir self-test unexpectedly passed: $_md_label"
        fi
        if [ -s "$md_out" ]; then
            fail "manifest-dir self-test emitted stdout on failure: $_md_label"
        fi
        assert_contains "$md_err" "$_md_expected" ||
            fail "manifest-dir self-test wrong diagnostic for $_md_label"
    }

    expect_md_fail missing-dir "$md_dir/does-not-exist" "manifest directory does not exist"

    mkdir -p "$md_dir/empty.d"
    expect_md_fail empty-dir "$md_dir/empty.d" "manifest directory is empty"

    mkdir -p "$md_dir/stray.d"
    printf 'ok_a|check-ok|fixture_a.tl|-|-\n' > "$md_dir/stray.d/a.manifest"
    printf 'stray\n' > "$md_dir/stray.d/README.txt"
    expect_md_fail stray-file "$md_dir/stray.d" "unexpected non-.manifest entry"

    mkdir -p "$md_dir/nested.d/sub"
    printf 'ok_a|check-ok|fixture_a.tl|-|-\n' > "$md_dir/nested.d/a.manifest"
    printf 'ok_b|check-ok|fixture_b.tl|-|-\n' > "$md_dir/nested.d/sub/b.manifest"
    expect_md_fail nested-dir "$md_dir/nested.d" "unexpected non-.manifest entry"

    mkdir -p "$md_dir/dot.d"
    printf 'ok_a|check-ok|fixture_a.tl|-|-\n' > "$md_dir/dot.d/.manifest"
    expect_md_fail dot-manifest "$md_dir/dot.d" "invalid manifest filename"

    if [ "$HOST_OS" = linux ]; then
        mkdir -p "$md_dir/symlink.d"
        ln -s "$md_dir/stray.d/a.manifest" "$md_dir/symlink.d/link.manifest"
        expect_md_fail symlink-entry "$md_dir/symlink.d" "non-regular entry"
    fi

    # Ordered concatenation, CRLF stripping, and missing trailing newline safety.
    mkdir -p "$md_dir/ordered.d"
    printf 'second|check-ok|fixture_b.tl|-|-\r\n' > "$md_dir/ordered.d/b.manifest"
    printf 'first|check-ok|fixture_a.tl|-|-' > "$md_dir/ordered.d/a.manifest"
    manifest_concat_dir "$md_dir/ordered.d" > "$md_dir/ordered.combined"
    printf 'first|check-ok|fixture_a.tl|-|-\nsecond|check-ok|fixture_b.tl|-|-\n' > "$md_dir/ordered.expected"
    cmp "$md_dir/ordered.combined" "$md_dir/ordered.expected" ||
        fail "manifest-dir self-test ordering or LF normalization mismatch"
    md_count=$(count_and_validate_manifest "$md_dir/ordered.combined") ||
        fail "manifest-dir self-test rejected valid combined fragments"
    [ "$md_count" -eq 2 ] || fail "manifest-dir self-test counted $md_count of 2 rows"

    # Cross-fragment duplicate IDs must fail validation.
    mkdir -p "$md_dir/dup.d"
    printf 'dup_id|check-ok|fixture_a.tl|-|-\n' > "$md_dir/dup.d/a.manifest"
    printf 'dup_id|check-ok|fixture_b.tl|-|-\n' > "$md_dir/dup.d/b.manifest"
    manifest_concat_dir "$md_dir/dup.d" > "$md_dir/dup.combined"
    if count_and_validate_manifest "$md_dir/dup.combined" >/dev/null; then
        fail "manifest-dir self-test accepted cross-fragment duplicate case ID"
    fi

    # Malformed field count must fail validation.
    mkdir -p "$md_dir/bad-nf.d"
    printf 'bad_row|check-ok|fixture_a.tl|-\n' > "$md_dir/bad-nf.d/a.manifest"
    manifest_concat_dir "$md_dir/bad-nf.d" > "$md_dir/bad-nf.combined"
    if count_and_validate_manifest "$md_dir/bad-nf.combined" >/dev/null; then
        fail "manifest-dir self-test accepted row with NF != 5"
    fi

    # Validate the live safety manifest directory rows as well.
    md_live_count=$(count_and_validate_manifest "$NORMALIZED_MANIFEST") ||
        fail "manifest-dir self-test found malformed or duplicate row in $MANIFEST"
    [ "$md_live_count" -gt 0 ] || fail "manifest-dir self-test found 0 rows in $MANIFEST"
    echo "safety manifest directory self-test passed ($md_live_count live rows)"
}

# Plan all manifest cases into parallel pool jobs:
#   - check-depth-NN: the 3 slow depth-255..257 fixtures, queued first so they
#     never tail-straggle
#   - run-compile-NN -> run-exec-NN: compile --batch + assemble/link/exec chunks
#   - check-win-src-01 / check-win-emb-01: Windows-target source & embedded routes
#   - check-host-NN: remaining check-ok / check-fail chunks
plan_safety_pool() {
    JOBS_DIR="$WORKDIR/jobs"
    RUN_DIR="$WORKDIR/run"
    mkdir -p "$JOBS_DIR" "$RUN_DIR" "$WORKDIR_ABS/run-embedded" \
        "$WORKDIR_ABS/embedded-stdlib-cwd" "$WORKDIR_ABS/source-stdlib-cwd/stdlib"
    POOL_QUEUE="$JOBS_DIR/pool.queue"
    : > "$POOL_QUEUE"

    # Pass 1: validate every manifest row, resolve any @loc{...} anchors, verify
    # source files exist, and emit one resolved manifest for deterministic chunking.
    RESOLVED_MANIFEST="$WORKDIR/manifest.resolved"
    : > "$RESOLVED_MANIFEST"
    row_order=0
    while IFS='|' read -r case_id mode source expected_code stderr_contains || [ -n "$case_id" ]; do
        case "$case_id" in
            "" | \#*) continue ;;
        esac
        [ -n "$mode" ] || fail "$case_id missing mode"
        [ -n "$source" ] || fail "$case_id missing source"
        [ -f "$source" ] || fail "$case_id source does not exist: $source"
        case "$mode" in
            check-ok | check-ok-windows)
                diagnostic_source=$source
                ;;
            check-fail)
                [ -n "$stderr_contains" ] && [ "$stderr_contains" != "-" ] ||
                    fail "$case_id check-fail missing stderr expectation"
                diagnostic_source=$source
                if [ "$expected_code" != "-" ]; then
                    diagnostic_source=$expected_code
                    case "$diagnostic_source" in
                        *'@loc{'*)
                            diagnostic_source=$(resolve_source_locations "$diagnostic_source") ||
                                fail "$case_id invalid diagnostic location"
                            ;;
                    esac
                fi
                ;;
            check-fail-windows)
                [ -n "$stderr_contains" ] && [ "$stderr_contains" != "-" ] ||
                    fail "$case_id check-fail-windows missing stderr expectation"
                diagnostic_source=$source
                ;;
            run-exit)
                diagnostic_source=$expected_code
                ;;
            run-trap)
                [ -n "$stderr_contains" ] && [ "$stderr_contains" != "-" ] ||
                    fail "$case_id run-trap missing stderr expectation"
                diagnostic_source=$expected_code
                ;;
            *)
                fail "$case_id has unknown safety corpus mode: $mode"
                ;;
        esac
        row_order=$((row_order + 1))
        printf '%s|%s|%s|%s|%s|%s\n' \
            "$row_order" "$case_id" "$mode" "$source" "$diagnostic_source" "$stderr_contains" \
            >> "$RESOLVED_MANIFEST"
    done < "$NORMALIZED_MANIFEST"

    ROOT_HOST=$(host_path "$ROOT")
    WORKDIR_HOST=$(host_path "$WORKDIR_ABS")
    RUN_DIR_HOST=$(host_path "$WORKDIR_ABS/run")
    EMBEDDED_RUN_DIR_HOST=$(host_path "$WORKDIR_ABS/run-embedded")
    JOBS_DIR_HOST=$(host_path "$WORKDIR_ABS/jobs")

    awk -F '|' \
        -v jobs_dir="$JOBS_DIR" \
        -v root_host="$ROOT_HOST" \
        -v run_dir_host="$RUN_DIR_HOST" \
        -v embedded_run_dir_host="$EMBEDDED_RUN_DIR_HOST" \
        -v build_target="$BUILD_TARGET" \
        -v check_chunk_size="$SAFETY_CHECK_CHUNK_SIZE" \
        -v run_chunk_size="$SAFETY_RUN_CHUNK_SIZE" \
        -v cap="$SAFETY_JOB_CAP_MIB" \
        -v queue="$POOL_QUEUE" '
        function safe_name(s,    out) {
            out = s
            gsub(/[/\\:]/, "_", out)
            return out
        }
        function emit_job(name, needs) {
            if (needs == "") needs = "-"
            print name "|" cap "|" needs >> queue
        }
        {
            order = $1
            cid = $2
            mode = $3
            src = $4
            diag = $5
            needle = $6
            if (mode == "check-ok" || mode == "check-fail") {
                if (cid == "region_type_depth_255_loan_reject" ||
                    cid == "lifetime_shape_depth_256_check" ||
                    cid == "lifetime_shape_depth_257_reject") {
                    depth_n++
                    depth_rows[depth_n] = $0
                    depth_srcs[depth_n] = src
                } else {
                    host_n++
                    host_rows[host_n] = $0
                    host_srcs[host_n] = src
                }
            } else if (mode == "check-ok-windows" || mode == "check-fail-windows") {
                win_n++
                win_rows[win_n] = $0
                win_srcs[win_n] = src
            } else if (mode == "run-exit" || mode == "run-trap") {
                run_n++
                run_ids[run_n] = cid
                run_modes[run_n] = mode
                run_srcs[run_n] = src
                run_codes[run_n] = diag
                run_needles[run_n] = needle
            }
        }
        END {
            # 1. Slow depth-255..257 fixtures first (one per job).
            for (i = 1; i <= depth_n; i++) {
                job = sprintf("check-depth-%02d", i)
                print depth_rows[i] > (jobs_dir "/" job ".meta")
                print root_host "/" depth_srcs[i] > (jobs_dir "/" job ".list")
                close(jobs_dir "/" job ".meta")
                close(jobs_dir "/" job ".list")
                emit_job(job, "-")
            }

            # 2. Run compile --batch + assemble/link/exec chunks.
            run_chunks = int((run_n + run_chunk_size - 1) / run_chunk_size)
            for (c = 1; c <= run_chunks; c++) {
                cjob = sprintf("run-compile-%02d", c)
                ejob = sprintf("run-exec-%02d", c)
                start = (c - 1) * run_chunk_size + 1
                end = c * run_chunk_size
                if (end > run_n) end = run_n
                for (i = start; i <= end; i++) {
                    sname = safe_name(run_ids[i])
                    src = root_host "/" run_srcs[i]
                    stem = run_dir_host "/" sname
                    embedded_stem = embedded_run_dir_host "/" sname
                    if (build_target == "windows-x86_64") {
                        print src "|" stem ".obj|" stem ".s" > (jobs_dir "/" cjob ".list")
                        print src "|" embedded_stem ".obj|" embedded_stem ".s" > (jobs_dir "/" cjob ".embedded.list")
                    } else {
                        print src "|" stem ".s" > (jobs_dir "/" cjob ".list")
                        print src "|" embedded_stem ".s" > (jobs_dir "/" cjob ".embedded.list")
                    }
                    print run_ids[i] "|" run_modes[i] "|" stem "|" run_codes[i] "|" run_needles[i] > (jobs_dir "/" ejob ".meta")
                }
                close(jobs_dir "/" cjob ".list")
                close(jobs_dir "/" cjob ".embedded.list")
                close(jobs_dir "/" ejob ".meta")
                emit_job(cjob, "-")
                emit_job(ejob, cjob)
            }

            # 3. Windows-target source and embedded stdlib check batches.
            if (win_n > 0) {
                sjob = "check-win-src-01"
                ejob = "check-win-emb-01"
                for (i = 1; i <= win_n; i++) {
                    print win_rows[i] > (jobs_dir "/" sjob ".meta")
                    print win_srcs[i] > (jobs_dir "/" sjob ".list")
                    print win_rows[i] > (jobs_dir "/" ejob ".meta")
                    print root_host "/" win_srcs[i] > (jobs_dir "/" ejob ".list")
                }
                close(jobs_dir "/" sjob ".meta")
                close(jobs_dir "/" sjob ".list")
                close(jobs_dir "/" ejob ".meta")
                close(jobs_dir "/" ejob ".list")
                emit_job(sjob, "-")
                emit_job(ejob, "-")
            }

            # 4. Remaining host check-ok / check-fail chunks, LPT-sorted so
            # compiler-importing and larger chunks start before light chunks.
            host_chunks = int((host_n + check_chunk_size - 1) / check_chunk_size)
            for (c = 1; c <= host_chunks; c++) {
                job = sprintf("check-host-%02d", c)
                start = (c - 1) * check_chunk_size + 1
                end = c * check_chunk_size
                if (end > host_n) end = host_n
                w = 0
                for (i = start; i <= end; i++) {
                    print host_rows[i] > (jobs_dir "/" job ".meta")
                    print root_host "/" host_srcs[i] > (jobs_dir "/" job ".list")
                    src_file = host_srcs[i]
                    while ((getline fline < src_file) > 0) {
                        w += length(fline) + 1
                        if (fline ~ /\(import[[:space:]]+compiler_/) {
                            w += 50000
                        } else if (fline ~ /\(import[[:space:]]+stdlib\./) {
                            w += 1000
                        } else if (fline ~ /\(import[[:space:]]/) {
                            w += 500
                        }
                    }
                    close(src_file)
                }
                close(jobs_dir "/" job ".meta")
                close(jobs_dir "/" job ".list")
                host_job[c] = job
                host_weight[c] = w
                host_emitted[c] = 0
            }
            for (rank = 1; rank <= host_chunks; rank++) {
                best = 0
                for (c = 1; c <= host_chunks; c++) {
                    if (host_emitted[c]) continue
                    if (best == 0 || host_weight[c] > host_weight[best]) {
                        best = c
                    }
                }
                host_emitted[best] = 1
                emit_job(host_job[best], "-")
            }

            printf "%d|%d|%d\n", depth_n + host_n, win_n, run_n > (jobs_dir "/plan.counts")
            close(jobs_dir "/plan.counts")
        }
    ' "$RESOLVED_MANIFEST"
}

prepare_interpreted_stdlib() (
    # Byte-equivalent source modules can use the embedded catalog (#8765).
    # The trailing non-prose comment keeps this scratch copy on the interpreter.
    cd "$ROOT/stdlib"
    find . -name '*.tl' -type f -exec sh -e -c '
        destination=$1
        shift
        for source do
            mkdir -p "$destination/${source%/*}"
            { cat "$source" && printf "\n;; safety corpus interpreter control\n"; } > "$destination/$source"
        done
    ' sh "$WORKDIR_ABS/source-stdlib-cwd/stdlib" {} +
)

prepare_integration_root() (
    # --stdlib-root resolves both fixture imports and stdlib suffixes.
    # Keep names such as process_runtime.tl from shadowing the embedded copy.
    mkdir -p "$WORKDIR_ABS/fixtures/tests"
    cp -R "$ROOT/tests/integration" "$WORKDIR_ABS/fixtures/tests"
    cd "$ROOT/stdlib"
    find . -name '*.tl' -type f -exec sh -e -c '
        destination=$1
        shift
        for source do
            if [ -f "$destination/$source" ]; then
                rm "$destination/$source"
            fi
        done
    ' sh "$WORKDIR_ABS/fixtures/tests/integration" {} +
)

prepare_source_only_stdlib() (
    # Some corpus fixtures import modules the standalone payload omits. Give
    # the native route only those disk sources, without shadowing the payload.
    mkdir -p "$WORKDIR_ABS/source-only-stdlib"
    sed -n 's,.*"\.\./stdlib/\([^"]*\.tl\)".*,\1,p' \
        "$ROOT/src/compiler_embedded_stdlib_payload.tl" |
        LC_ALL=C sort > "$WORKDIR_ABS/embedded-sources"
    grep -Fxq core_macros.tl "$WORKDIR_ABS/embedded-sources" ||
        fail "cannot identify the embedded stdlib source inventory"
    cd "$ROOT/stdlib"
    find . -name '*.tl' -type f | sed 's,^\./,,' |
        LC_ALL=C sort > "$WORKDIR_ABS/stdlib-sources"
    LC_ALL=C comm -23 "$WORKDIR_ABS/stdlib-sources" "$WORKDIR_ABS/embedded-sources" > "$WORKDIR_ABS/source-only-sources"
    while IFS= read -r source; do
        destination="$WORKDIR_ABS/source-only-stdlib/$source"
        mkdir -p "$(dirname -- "$destination")"
        cp "$source" "$destination"
    done < "$WORKDIR_ABS/source-only-sources"
)

run_host_batch() (
    route=$1
    command=$2
    list=$3
    shift 3
    unset TYPELISP_STDLIB_ROOT
    if [ "$route" = host ]; then
        cd "$WORKDIR_ABS/source-stdlib-cwd" || exit 1
        set -- --stdlib-root "$WORKDIR_ABS/source-stdlib-cwd/stdlib" "$@"
    else
        cd "$WORKDIR_ABS/embedded-stdlib-cwd" || exit 1
        set -- --stdlib-root "$WORKDIR_ABS/source-only-stdlib" "$@"
    fi
    exec "$COMPILER" "$command" --batch "$list" --no-prebuilt-stdlib \
        --stdlib-root "$ROOT/src" --stdlib-root "$WORKDIR_ABS/fixtures/tests/integration" "$@"
)

run_check_batch_job() {
    _job=$1
    _route=$2
    _meta="$JOBS_DIR/$_job.meta"
    _stem="$JOBS_DIR/$_job"
    if [ "$_route" = host-embedded ]; then
        _stem="$_stem.embedded"
    fi
    _out="$_stem.stdout"
    _err="$_stem.stderr"
    _rej="$_stem.rejections"
    _parity=
    _list_host="$JOBS_DIR_HOST/$_job.list"
    _rc=0
    set +e
    case "$_route" in
        host | host-embedded)
            _parity="$_stem.parity"
            run_host_batch "$_route" check "$_list_host" < /dev/null > "$_out" 2> "$_err"
            _rc=$?
            ;;
        source)
            "$COMPILER" check --batch "$_list_host" \
                --target windows-x86_64 \
                --stdlib-root "$ROOT/stdlib" \
                --stdlib-root "$ROOT/src" \
                --stdlib-root "$ROOT/tests/integration" \
                < /dev/null > "$_out" 2> "$_err"
            _rc=$?
            ;;
        embedded)
            (
                cd "$WORKDIR_ABS/embedded-stdlib-cwd" &&
                exec "$COMPILER" check --batch "$_list_host" \
                    --target windows-x86_64
            ) < /dev/null > "$_out" 2> "$_err"
            _rc=$?
            ;;
        *)
            echo "FAIL: unknown check batch route: $_route" >&2
            return 1
            ;;
    esac
    set -e
    classify_check_batch_stream "$_meta" "$_out" "$_err" "$_rc" "$_route" "$_rej" "$_job ($_route)" "$_parity" || return 1
    if [ "$_route" = host-embedded ]; then
        require_check_parity "$_job" "$JOBS_DIR/$_job.parity" "$_parity" || return 1
    else
        mv "$_rej" "$JOBS_DIR/$_job.rejections.tsv"
    fi
    _count=$(wc -l < "$_meta" | tr -d ' ')
    printf '%s\n' "$_count" > "$JOBS_DIR/$_job.checked"
}

run_compile_batch_job() {
    _job=$1
    _route=$2
    _name=$_job
    if [ "$_route" = host-embedded ]; then
        _name="$_job.embedded"
    fi
    _out="$JOBS_DIR/$_name.stdout"
    _err="$JOBS_DIR/$_name.stderr"
    _list_host="$JOBS_DIR_HOST/$_name.list"
    if [ "$BUILD_TARGET" = windows-x86_64 ]; then
        set -- --windows-coff-plan "$JOBS_DIR_HOST/$_name.plan"
    else
        set --
    fi
    set +e
    # shellcheck disable=SC2086
    run_host_batch "$_route" compile "$_list_host" \
        "$@" \
        --target "$BUILD_TARGET" \
        $TARGET_CFG_ARGS \
        --stdlib-root "$ROOT/tests/safety" \
        < /dev/null > "$_out" 2> "$_err"
    _rc=$?
    set -e
    if [ "$_rc" -ne 0 ]; then
        show_stream_if_nonempty stdout "$_out"
        show_stream_if_nonempty stderr "$_err"
        echo "FAIL: $_job ($_route) compile --batch failed with exit $_rc" >&2
        return 1
    fi
    if [ "$BUILD_TARGET" = windows-x86_64 ]; then
        # Publish one validated artifact row per runtime row for the dependent job.
        awk -f "$ROOT/scripts/validate-windows-coff-plan.awk" \
            "$JOBS_DIR/$_name.list" "$JOBS_DIR/$_name.plan" > "$JOBS_DIR/$_name.artifacts" ||
            fail "$_job ($_route) produced an invalid Windows COFF batch plan"
    fi
}

verify_run_compile_parity() {
    _compile_job=$1
    _compile_stem="$JOBS_DIR/$_compile_job"
    for _suffix in '' .embedded; do
        awk -v repo_root="$ROOT_HOST" -v work_root="$WORKDIR_HOST" "$DIAGNOSTIC_PATH_AWK"'
            { sub(/\r$/, ""); print normalize_diagnostic_paths($0) }
        ' "$_compile_stem$_suffix.stderr" > "$_compile_stem$_suffix.compile-diagnostics" || return 1
    done
    if ! diff -u "$_compile_stem.compile-diagnostics" "$_compile_stem.embedded.compile-diagnostics"; then
        fail "$_compile_job host-embedded compile diagnostics differ from interpreted host"
    fi
    if [ "$BUILD_TARGET" = windows-x86_64 ]; then
        _source_outputs="$_compile_stem.artifacts"
        _embedded_outputs="$_compile_stem.embedded.artifacts"
    else
        _source_outputs="$_compile_stem.list"
        _embedded_outputs="$_compile_stem.embedded.list"
    fi
    while IFS='|' read -r _src _first _rest; do
        IFS='|' read -r _embedded_src _embedded_first _embedded_rest <&3 ||
            fail "$_compile_job missing host-embedded compile output for $_src"
        if [ "$BUILD_TARGET" = windows-x86_64 ]; then
            [ "$_first" = "$_embedded_first" ] ||
                fail "$_src host-embedded selected $_embedded_first, expected $_first"
            _first=${_rest%%|*}
            _embedded_first=${_embedded_rest%%|*}
        fi
        [ "$_src" = "$_embedded_src" ] && [ -s "$_first" ] && [ -s "$_embedded_first" ] ||
            fail "$_src missing a compile output ($_first, $_embedded_first)"
    done < "$_source_outputs" 3< "$_embedded_outputs"
}

run_exec_chunk_job() {
    _job=$1
    ci_timing_run "$_job" runtime env MSYS2_ARG_CONV_EXCL='*' "$CI_GATE_RUNNER" safety \
        "$JOBS_DIR_HOST/$_job.meta" "$JOBS_DIR_HOST/$_job.checked" \
        "$JOBS_DIR_HOST/run-compile-${_job#run-exec-}.artifacts" \
        "$RUNNER_AS" "$RUNNER_LD" "$RUNNER_ARCHIVE" 268435456
}

bounded_pool_run_job() {
    _bp_job=$1
    case "$_bp_job" in
        check-depth-* | check-host-*)
            run_check_batch_job "$_bp_job" host &&
                run_check_batch_job "$_bp_job" host-embedded
            ;;
        check-win-src-*)
            run_check_batch_job "$_bp_job" source
            ;;
        check-win-emb-*)
            run_check_batch_job "$_bp_job" embedded
            ;;
        run-compile-*)
            run_compile_batch_job "$_bp_job" host &&
                run_compile_batch_job "$_bp_job" host-embedded &&
                verify_run_compile_parity "$_bp_job"
            ;;
        run-exec-*)
            run_exec_chunk_job "$_bp_job"
            ;;
        *)
            echo "FAIL: unknown safety pool job: $_bp_job" >&2
            return 1
            ;;
    esac
}

source_location_self_test "$WORKDIR/source-location-self-test"
rejection_oracle_self_test
batch_framing_self_test
manifest_dir_self_test
if [ "$SELF_TEST_ONLY" = true ]; then
    exit 0
fi
prepare_tools
if [ "$HOST_OS" = linux ]; then
    # The safety runtime is bounded by its gate and uses an untimed child wait.
    sh scripts/verify-ci-gate-runner-entry.sh "$CI_GATE_RUNNER" "$WORKDIR_ABS/entry-probe" safety ""
fi
# wide_struct_literal_reject imports the generated wide-struct declarations.
awk -f tests/integration/wide_struct_literal_decls.awk > "$WORKDIR/wide_struct_literal_decls.tl"
mv "$WORKDIR/wide_struct_literal_decls.tl" tests/integration/wide_struct_literal_decls.tl
expected_cases=$(count_and_validate_manifest "$NORMALIZED_MANIFEST") || fail "infrastructure-resource-failure: malformed or duplicate manifest row"
[ "$expected_cases" -gt 0 ] || fail "infrastructure-resource-failure: manifest contains no cases"

# A local scripts/ci-affected.sh --run whose change is only tests/safety/*.tl
# fixtures runs the cases whose source is, or names, a changed fixture
# (scripts/lib-ci-local.sh). Any other change keeps the whole manifest.
. "$ROOT/scripts/lib-ci-local.sh"
if ci_local_scope_active &&
    ! grep -v -E '^tests/safety/[^/]+[.]tl$' "$TYPELISP_CI_LOCAL_SCOPE_PATHS" > /dev/null; then
    awk -F '|' '!/^#/ && NF { print $3 }' "$NORMALIZED_MANIFEST" | LC_ALL=C sort -u > "$WORKDIR/scope.sources"
    ci_local_scope_filter "$WORKDIR/scope.sources" "$WORKDIR/scope.selected"
    awk -F '|' 'NR == FNR { keep[$0] = 1; next } /^#/ || !NF || ($3 in keep)' \
        "$WORKDIR/scope.selected" "$NORMALIZED_MANIFEST" > "$WORKDIR/manifest.scoped"
    mv "$WORKDIR/manifest.scoped" "$NORMALIZED_MANIFEST"
    scoped_cases=$(count_and_validate_manifest "$NORMALIZED_MANIFEST") ||
        fail "infrastructure-resource-failure: malformed scoped manifest"
    echo "[safety-corpus] local changed-file scope: $scoped_cases of $expected_cases case(s); hosted CI runs the whole manifest"
    expected_cases=$scoped_cases
    if [ "$expected_cases" -eq 0 ]; then
        echo "safety corpus verification passed: the local change touches no safety case"
        exit 0
    fi
fi

plan_safety_pool
prepare_interpreted_stdlib
prepare_integration_root
prepare_source_only_stdlib
POOL_DIR="$WORKDIR/pool"
bounded_pool_init "$POOL_DIR" "$SAFETY_POOL_BUDGET_MIB" "$POOL_QUEUE" ||
    fail "infrastructure-resource-failure: failed to initialize safety worker pool"
job_count=$(wc -l < "$POOL_QUEUE" | tr -d ' ')
echo "[safety-corpus] pool: $job_count job(s), $SAFETY_WORKERS worker(s), $expected_cases case(s)"
bounded_pool_start "$POOL_DIR" "$SAFETY_WORKERS" ||
    fail "infrastructure-resource-failure: failed to start safety worker pool"
bounded_pool_join "$POOL_DIR" ||
    fail "safety corpus worker pool failed"

# Merge deterministic manifest-ordered rejections.tsv from all check chunks.
: > "$WORKDIR/rejections.tsv"
if ls "$JOBS_DIR"/*.rejections.tsv >/dev/null 2>&1; then
    cat "$JOBS_DIR"/*.rejections.tsv | LC_ALL=C sort -n -k1,1 | cut -f2- > "$WORKDIR/rejections.tsv"
fi

# Verify exact accounting across host checks, Windows-target source+embedded routes, and runs.
checked=0
win_src_checked=0
win_emb_checked=0
while IFS='|' read -r _qjob _qcap _qneeds; do
    case "$_qjob" in
        run-compile-*) continue ;;
    esac
    IFS= read -r _n < "$JOBS_DIR/$_qjob.checked" ||
        fail "infrastructure-resource-failure: missing count for $_qjob"
    case "$_n" in
        '' | *[!0-9]*) fail "infrastructure-resource-failure: invalid count for $_qjob" ;;
    esac
    case "$_qjob" in
        check-depth-* | check-host-* | run-exec-*)
            checked=$((checked + _n))
            ;;
        check-win-src-*)
            win_src_checked=$((win_src_checked + _n))
            checked=$((checked + _n))
            ;;
        check-win-emb-*)
            win_emb_checked=$((win_emb_checked + _n))
            ;;
    esac
done < "$POOL_QUEUE"

[ "$win_src_checked" -eq "$win_emb_checked" ] ||
    fail "infrastructure-resource-failure: Windows source/embedded route count mismatch ($win_src_checked vs $win_emb_checked)"
[ "$checked" -eq "$expected_cases" ] ||
    fail "infrastructure-resource-failure: executed $checked of $expected_cases cases"

if [ "$BUILD_TARGET" = windows-x86_64 ] && [ -f "$JOBS_DIR/run-compile-01.artifacts" ]; then
    awk -F '|' '
        $2 == "coff-object" { direct++ }
        $2 == "assembly" { fallback++ }
        END {
            printf "[safety-corpus] Windows COFF: %d assembler launches avoided, %d assembly fallbacks\n", direct, fallback
        }
    ' "$JOBS_DIR"/run-compile-*.artifacts
fi

echo "safety corpus verification passed for $checked case(s), with interpreted and host-embedded parity"
