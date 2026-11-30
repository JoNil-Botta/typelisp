#!/usr/bin/env sh
set -eu

# verify-selfhost-compile-manifest.sh - selfhost assembly compile manifest.
#
# The manifest lists TypeLisp sources to compile. This runner compiles each
# entry with an already-built TypeLisp compiler, then checks the generated
# assembly for the expected main-label policy and text markers. A `none` case is
# a mainless library module: it compiles with --no-entry (#7071), in chunks of
# its own after the executable cases, and must emit no entry label.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-ci-timing.sh"
. "$ROOT/scripts/lib-bounded-pool.sh"
. "$ROOT/scripts/lib-manifest.sh"
. "$ROOT/scripts/lib-build-invariance-batch.sh"
BOUNDED_POOL_LABEL=selfhost-compile

# --self-test-pool runs only the self-tests (the expectation checker on
# synthetic assembly, and the chunk pool with a fake compiler); every ordinary
# run also runs them before compiling the manifest.
SELF_TEST_POOL=0
case "${1:-}" in
    "") ;;
    --self-test-pool)
        SELF_TEST_POOL=1
        shift
        ;;
    *)
        echo "usage: scripts/verify-selfhost-compile-manifest.sh [--self-test-pool]" >&2
        exit 2
        ;;
esac
if [ "$#" -ne 0 ]; then
    echo "usage: scripts/verify-selfhost-compile-manifest.sh [--self-test-pool]" >&2
    exit 2
fi

HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *) ;;
esac

MANIFEST=${TYPELISP_COMPILE_MANIFEST:-src/compile_manifest.d}
WORKDIR=${TYPELISP_COMPILE_MANIFEST_WORKDIR:-target/selfhost-compile-manifest}
EXPECTATION_MODE=${TYPELISP_COMPILE_MANIFEST_EXPECTATION_MODE:-stage0}
# The batch driver scopes each entry's compile in its own arena region
# (compile-cli-run-batch-entries), so a chunk's peak memory is the heaviest
# single compile, not the sum of all entries. src/main.tl is always isolated
# into its own singleton chunk so it never shares a batch process with other
# entries, and library rows are distributed round-robin across chunks so heavy
# adjacent compiler modules (backend/regalloc/cli-driver) spread evenly across
# workers instead of forming a single straggler chunk. Using 8-entry chunks on
# both hosts keeps per-chunk memory safely inside the 4096 MiB cap on Windows
# while cutting Windows Job Object process-launch overhead and giving the
# 3-worker pool balanced chunks on Linux.
if [ -n "${TYPELISP_COMPILE_MANIFEST_BATCH_SIZE:-}" ]; then
    BATCH_CHUNK_SIZE=$TYPELISP_COMPILE_MANIFEST_BATCH_SIZE
else
    BATCH_CHUNK_SIZE=8
fi

case "$EXPECTATION_MODE" in
    stage0 | stage1) ;;
    *)
        echo "unknown compile manifest expectation mode: $EXPECTATION_MODE" >&2
        exit 1
        ;;
esac

case "$BATCH_CHUNK_SIZE" in
    "" | *[!0-9]*)
        echo "invalid compile manifest batch size: $BATCH_CHUNK_SIZE" >&2
        exit 1
        ;;
esac
if [ "$BATCH_CHUNK_SIZE" -lt 1 ]; then
    echo "invalid compile manifest batch size: $BATCH_CHUNK_SIZE" >&2
    exit 1
fi

# Chunks compile in a bounded pool (scripts/lib-bounded-pool.sh):
# TYPELISP_COMPILE_MANIFEST_WORKERS compiler processes at once (1-3, default
# 3), each under an enforced memory cap and timeout (a user cgroup on Linux, a
# Job Object on Windows), so at most workers x cap MiB of caps run
# concurrently. A chunk's peak is its heaviest entry's (see above), main.tl's;
# the cap leaves over 2x headroom above it while three capped chunks stay within
# a 16 GB hosted runner.
MANIFEST_POOL_WORKERS=${TYPELISP_COMPILE_MANIFEST_WORKERS:-3}
case "$MANIFEST_POOL_WORKERS" in
    1 | 2 | 3) ;;
    *)
        echo "invalid TYPELISP_COMPILE_MANIFEST_WORKERS: $MANIFEST_POOL_WORKERS (expected 1-3)" >&2
        exit 2
        ;;
esac
MANIFEST_POOL_CHUNK_CAP_MIB=4096
MANIFEST_POOL_JOB_TIMEOUT_SECONDS=900
# Internal: only the pool self-test turns enforcement off, on Windows, where
# the Job Object wrapper cannot launch its shell-script compiler.
MANIFEST_POOL_ENFORCE_CAPS=1
MANIFEST_POOL_DIR=
MANIFEST_POOL_PEAK_BYTES=0
MANIFEST_POOL_PEAK_LABEL=

MANIFEST_INPUT="$WORKDIR/compile-manifest.normalized.txt"
BATCH_INPUT="$WORKDIR/compile-batch.txt"
BATCH_LIBRARY_INPUT="$WORKDIR/compile-batch-library.txt"
BATCH_CHUNK_DIR="$WORKDIR/compile-batch-chunks"
COMPILER=
if [ "$SELF_TEST_POOL" -eq 0 ]; then
    if [ -n "${TYPELISP_BIN:-}" ]; then
        COMPILER=$TYPELISP_BIN
    else
        # Local-development fallback: fetch the published
        # self-hosted stage0 (CI always passes a compiler via TYPELISP_BIN).
        . "$ROOT/scripts/lib-stage0.sh"
        COMPILER=$(resolve_stage0_compiler "$ROOT") || exit 1
    fi

    if [ ! -f "$COMPILER" ]; then
        echo "typelisp compiler does not exist: $COMPILER" >&2
        exit 1
    fi

    if [ ! -d "$MANIFEST" ]; then
        echo "compile manifest directory does not exist: $MANIFEST" >&2
        exit 1
    fi

    rm -rf "$WORKDIR"
    mkdir -p "$WORKDIR"
    manifest_concat_dir "$MANIFEST" > "$MANIFEST_INPUT"
fi

GATE_FAIL_PREFIX='FAIL: '
. "$ROOT/scripts/lib-gate.sh"

run_with_heartbeat_capture() {
    heartbeat_label=$1
    heartbeat_stdout=$2
    heartbeat_stderr=$3
    shift 3

    "$@" > "$heartbeat_stdout" 2> "$heartbeat_stderr" &
    heartbeat_cmd_pid=$!
    (
        _hb_sleep_pid=
        trap '[ -z "$_hb_sleep_pid" ] || kill "$_hb_sleep_pid" 2>/dev/null || true; exit 0' TERM INT
        while kill -0 "$heartbeat_cmd_pid" 2>/dev/null; do
            sleep "${TYPELISP_COMPILE_MANIFEST_HEARTBEAT_SECONDS:-30}" &
            _hb_sleep_pid=$!
            wait "$_hb_sleep_pid" 2>/dev/null || true
            _hb_sleep_pid=
            if kill -0 "$heartbeat_cmd_pid" 2>/dev/null; then
                echo "[selfhost-compile] ${heartbeat_label} still running"
            fi
        done
    ) &
    heartbeat_pid=$!

    heartbeat_status=0
    wait "$heartbeat_cmd_pid" || heartbeat_status=$?
    kill "$heartbeat_pid" 2>/dev/null || true
    wait "$heartbeat_pid" 2>/dev/null || true
    return "$heartbeat_status"
}

compiler_batch_path() {
    path=$1
    if [ "$HOST_OS" = windows ] && command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$path"
    else
        printf '%s\n' "$path"
    fi
}

# A case's contains / not-contains / count-at-least directives are checked in
# one pass once its `end` is read. Collecting them costs no process:
# each directive becomes one row of the case's expectation file and one or two
# keys. At `end`, one `grep -F -f` keeps every assembly line that holds any key
# -- a needle, the bare symbol of a symbol needle, a main-label or `# TODO`
# marker, or a stage1 symbol-metadata row -- and one awk decides every
# directive from those lines. A per-directive grep cost a process and a full
# scan of the assembly per needle, which dominated this gate on Windows.
#
# The decisions are the per-directive ones, in order:
# - contains: a line contains the needle; else a line matches the needle's
#   symbol regex; else, in stage1 mode, the compact spelling that stage1
#   symbol metadata gives the needle's readable symbol.
# - not-contains: no line contains the needle, and neither fallback matches.
# - count-at-least: the needle's line count; if that is below the minimum, the
#   symbol regex's line count when it is positive, else (stage1) the summed
#   compact line counts.
# Every symbol regex requires its bare symbol literally (an abort helper's
# operand-thunk alternative has its own `tl_abort_thunk.` key), so keeping only the
# lines that hold a key never drops a line a regex would have matched;
# `expectation_add` refuses a needle for which that does not hold. Compact
# spellings are known only after the metadata is read, so that rare fallback
# rereads the assembly inside the same awk process.

# Set expectation_symbol to the bare symbol of a symbol needle, or to empty.
# The needle forms and their order are those of the symbol regexes below.
expectation_symbol_for() {
    expectation_symbol=
    case "$1" in
        match_nested) expectation_symbol=_match_ ;;
        .L_tl_*:)
            expectation_symbol=${1#.L_tl_}
            expectation_symbol=${expectation_symbol%:}
            ;;
        .L_tl_*) expectation_symbol=${1#.L_tl_} ;;
        _tl_*:)
            expectation_symbol=${1#_tl_}
            expectation_symbol=${expectation_symbol%:}
            ;;
        _tl_*) expectation_symbol=${1#_tl_} ;;
        call\ _tl_*) expectation_symbol=${1#call _tl_} ;;
        call\ .L_tl_*) expectation_symbol=${1#call .L_tl_} ;;
    esac
}

# Record one directive of the current case: KIND NEEDLE [MINIMUM].
expectation_add() {
    [ -n "$2" ] || fail "$case_id has an empty $1 needle"
    case "$2" in
        *"$EXPECTATION_TAB"*) fail "$case_id $1 needle contains a tab: [$2]" ;;
    esac
    printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}" >> "$case_expectations"
    printf '%s\n' "$2" >> "$case_expectation_keys"
    expectation_symbol_for "$2"
    case "$2" in
        match_nested | .L_tl_* | _tl_* | call\ _tl_* | call\ .L_tl_*)
            case "$expectation_symbol" in
                "" | *[!A-Za-z0-9_]*)
                    fail "$case_id $1 needle [$2] has symbol [$expectation_symbol]; symbol needles need a non-empty [A-Za-z0-9_] symbol"
                    ;;
            esac
            printf '%s\n' "$expectation_symbol" >> "$case_expectation_keys"
            case "$2" in
                "call _tl_oob_abort_at" | "call _tl_div_abort_at" | "call _tl_shift_abort_at" | "call _tl_panic_at")
                    printf '%s\n' "tl_abort_thunk." >> "$case_expectation_keys"
                    ;;
            esac
            ;;
    esac
}

expectation_case_begin() {
    case_expectations="$case_dir/expectations.tsv"
    case_expectation_keys="$case_dir/expectation-keys.txt"
    printf 'main:\n_tl_start:\n# TODO\ntypelisp-symbol\n#t\n' > "$case_expectation_keys"
    : > "$case_expectations"
}

# Check the current case: its assembly exists, has no `# TODO`, satisfies its
# main policy, and satisfies every recorded directive. The first failure is
# reported with the message the per-directive checks used.
expectation_case_check() {
    asm_path="$case_dir/$case_id.s"
    [ -f "$asm_path" ] || fail "$case_id batch compile did not produce assembly: $asm_path"
    candidates="$case_dir/expectation-lines.txt"
    grep_status=0
    grep -F -f "$case_expectation_keys" -- "$asm_path" > "$candidates" || grep_status=$?
    [ "$grep_status" -le 1 ] || fail "$case_id expectation scan failed (grep exited $grep_status)"
    verdict=$(awk \
        -v case_id="$case_id" \
        -v main_policy="$main_policy" \
        -v mode="$EXPECTATION_MODE" \
        -v asm_path="$asm_path" \
        -v directives="$case_expectations" \
        "$EXPECTATION_AWK" "$candidates") ||
        fail "$case_id expectation evaluation failed"
    [ -z "$verdict" ] || fail "$verdict"
}

EXPECTATION_TAB=$(printf '\t')
EXPECTATION_AWK='
function starts(s, p) { return substr(s, 1, length(p)) == p }
function ends(s, p) { return length(s) >= length(p) && substr(s, length(s) - length(p) + 1) == p }
function no_colon(s) { return ends(s, ":") ? substr(s, 1, length(s) - 1) : s }
function after_colon_colon(s,    at) {
    while ((at = index(s, "_u2etl_colon_colon")) > 0) s = substr(s, at + 18)
    return s
}
# The symbol regex, stage1 readable symbol and compact check form of needle i.
function derive(i,    s, sym, an, word, lead) {
    s = needle[i]
    an = "[A-Za-z0-9_]"
    word = "([^A-Za-z0-9_]|$)"
    lead = "(_tl_(" an "+_u2etl_colon_colon|" an "+_)?|tl_)"
    re[i] = ""
    thunk[i] = ""
    sym = ""
    if (s == "match_nested") { re[i] = "_match_"; sym = "_match_" }
    else if (starts(s, ".L_tl_") && ends(s, ":")) { sym = no_colon(substr(s, 7)); re[i] = "(_tl__u2eL_tl_" sym "|_tl_" sym "|\\.L_tl_" sym ")" }
    else if (starts(s, ".L_tl_")) { sym = substr(s, 7); re[i] = "(_tl__u2eL_tl_" sym "|_tl_" sym "|\\.L_tl_" sym ")" }
    else if (starts(s, "_tl_") && ends(s, ":")) { sym = no_colon(substr(s, 5)); re[i] = "^" lead sym ":$" }
    else if (starts(s, "_tl_")) { sym = substr(s, 5); re[i] = lead sym word }
    else if (starts(s, "call _tl_")) {
        sym = substr(s, 10)
        re[i] = "call[ \t\v\f\r]+" lead sym word
        # Located aborts call a local thunk for the same runtime helper, or a
        # shared operand thunk named by the first letter of the helper.
        if (sym ~ /^(oob_abort|div_abort|shift_abort|panic)_at$/) {
            thunk[i] = "tl_abort_thunk."
            re[i] = "call[ \t\v\f\r]+((" lead "|\\.L_tl_abort_tl_)" sym word "|tl_abort_thunk\\." substr(sym, 1, 1) "\\.)"
        }
    }
    else if (starts(s, "call .L_tl_")) { sym = substr(s, 12); re[i] = "call[ \t\v\f\r]+(_tl__u2eL_tl_" sym "|_tl_" sym "|\\.L_tl_" sym ")" }
    symbol[i] = sym
    readable[i] = ""
    form[i] = ""
    if (starts(s, ".L_tl_") && ends(s, ":")) { readable[i] = "_tl__u2e" substr(no_colon(s), 2); form[i] = "colon" }
    else if (starts(s, ".L_tl_")) { readable[i] = "_tl__u2e" substr(s, 2); form[i] = "word" }
    else if (starts(s, "_tl_") && ends(s, ":")) { readable[i] = "_tl_" after_colon_colon(no_colon(substr(s, 5))); form[i] = "colon" }
    else if (starts(s, "_tl_")) { readable[i] = "_tl_" after_colon_colon(substr(s, 5)); form[i] = "word" }
    else if (starts(s, "call _tl_")) { readable[i] = "_tl_" after_colon_colon(substr(s, 10)); form[i] = "call" }
    else if (starts(s, "call .L_tl_")) { readable[i] = "_tl__u2e" substr(s, 7); form[i] = "call" }
    else if (ends(s, ":")) { readable[i] = "_tl_" no_colon(s); form[i] = "colon" }
}
function compact_hit(line, j) {
    if (compact_form[j] == "colon") return index(line, compact_name[j] ":") > 0
    if (compact_form[j] == "call") return line ~ ("call[ \t\v\f\r]+" compact_name[j] "([^A-Za-z0-9_]|$)")
    return line ~ (compact_name[j] "([^A-Za-z0-9_]|$)")
}
function missing(i) { return case_id " assembly is missing expected text [" needle[i] "] in " mode " mode (assembly: " asm_path ")" }
BEGIN {
    n = 0
    while ((getline row < directives) > 0) {
        n++
        tab = index(row, "\t")
        kind[n] = substr(row, 1, tab - 1)
        rest = substr(row, tab + 1)
        tab = index(rest, "\t")
        needle[n] = substr(rest, 1, tab - 1)
        minimum[n] = substr(rest, tab + 1) + 0
        derive(n)
        lit[n] = 0
        rec[n] = 0
        if (mode == "stage1" && readable[n] != "") wanted[readable[n]] = 1
    }
    close(directives)
    todo = 0
    mains = 0
    starts_seen = 0
}
{
    line = $0
    if (index(line, "# TODO") > 0) todo = 1
    if (line == "main:") mains++
    if (line == "_tl_start:") starts_seen++
    if (mode == "stage1") {
        split(line, w, " ")
        if (w[1] == "#" && w[2] == "typelisp-symbol" && (w[4] in wanted)) compacts[w[4]] = compacts[w[4]] " " w[3]
        if (w[1] == "#t" && (w[3] in wanted)) compacts[w[3]] = compacts[w[3]] " " w[2]
    }
    for (i = 1; i <= n; i++) {
        if (index(line, needle[i]) > 0) lit[i]++
        if (re[i] != "" && (index(line, symbol[i]) > 0 || (thunk[i] != "" && index(line, thunk[i]) > 0)) && line ~ re[i]) rec[i]++
    }
}
END {
    if (todo) { print case_id " assembly still contains # TODO"; exit }
    if (main_policy == "exactly-one") {
        if (mains == 0 && mode == "stage1") {
            if (starts_seen != 1) { print case_id " expected exactly one stage1 _tl_start: entry fallback, found " starts_seen; exit }
        } else if (mains != 1) { print case_id " expected exactly one main: label, found " mains; exit }
    } else if (main_policy == "present") {
        if (mains == 0 && mode == "stage1") {
            if (starts_seen < 1) { print case_id " expected a main: label or stage1 _tl_start: entry fallback"; exit }
        } else if (mains < 1) { print case_id " expected a main: label"; exit }
    } else if (main_policy == "none") {
        if (mains != 0) { print case_id " expected no main: label, found " mains; exit }
        if (starts_seen != 0) { print case_id " expected no _tl_start: entry, found " starts_seen; exit }
    } else if (main_policy != "skip") { print case_id " has unknown main policy: " main_policy; exit }
    # The stage1 compact fallback, for directives the other routes left open.
    pairs = 0
    for (i = 1; i <= n; i++) {
        cnt[i] = 0
        open_i = (kind[i] == "contains" && lit[i] == 0 && rec[i] == 0) ||
            (kind[i] == "not-contains" && lit[i] == 0 && rec[i] == 0) ||
            (kind[i] == "count-at-least" && lit[i] < minimum[i] && rec[i] == 0)
        if (!open_i || mode != "stage1" || readable[i] == "" || !(readable[i] in compacts)) continue
        m = split(compacts[readable[i]], names, " ")
        for (k = 1; k <= m; k++) {
            pairs++
            compact_owner[pairs] = i
            compact_name[pairs] = names[k]
            compact_form[pairs] = form[i]
        }
    }
    if (pairs > 0) {
        while ((getline full < asm_path) > 0)
            for (j = 1; j <= pairs; j++)
                if (compact_hit(full, j)) cnt[compact_owner[j]]++
        close(asm_path)
    }
    for (i = 1; i <= n; i++) {
        if (kind[i] == "contains") {
            if (lit[i] == 0 && rec[i] == 0 && cnt[i] == 0) { print missing(i); exit }
        } else if (kind[i] == "not-contains") {
            if (lit[i] > 0) { print case_id " assembly contains forbidden text [" needle[i] "] in " mode " mode (assembly: " asm_path ")"; exit }
            if (rec[i] > 0 || cnt[i] > 0) { print case_id " assembly contains forbidden qualified text for [" needle[i] "] in " mode " mode (assembly: " asm_path ")"; exit }
        } else {
            count = lit[i]
            if (count < minimum[i]) count = rec[i] > 0 ? rec[i] : cnt[i]
            if (count < minimum[i]) { print case_id " assembly has " count " occurrence(s) of [" needle[i] "] in " mode " mode, expected at least " minimum[i] " (assembly: " asm_path ")"; exit }
        }
    }
}
'

prepare_compile_batch() {
    : > "$BATCH_INPUT"
    : > "$BATCH_LIBRARY_INPUT"
    rm -rf "$BATCH_CHUNK_DIR"
    mkdir -p "$BATCH_CHUNK_DIR"
    prep_case_id=
    prep_case_source=
    prep_case_mode=
    prep_case_dir=
    prep_requires_stage0_mode=

    while IFS='|' read -r kind a b c d e; do
        case "$kind" in
            ""|\#*) ;;
            case)
                [ -z "$prep_case_id" ] ||
                    fail "$prep_case_id has no end directive before case $a"
                prep_case_id=$a
                prep_case_source=$b
                prep_output_mode=$c
                prep_main_policy=$d
                prep_case_mode=$e
                [ "$prep_output_mode" = "assembly" ] || fail "$prep_case_id has unsupported output mode: $prep_output_mode"
                [ "$prep_case_mode" = "direct" ] || [ "$prep_case_mode" = "stage" ] || fail "$prep_case_id has unknown mode: $prep_case_mode"
                prep_case_dir="$WORKDIR/$prep_case_id"
                rm -rf "$prep_case_dir"
                mkdir -p "$prep_case_dir"
                if [ "$prep_case_mode" = "stage" ]; then
                    cp "$prep_case_source" "$prep_case_dir/$(basename "$prep_case_source")"
                fi
                prep_requires_stage0_mode=
                ;;
            requires-stage0-symbol)
                [ -n "$prep_case_id" ] || fail "requires-stage0-symbol appears before a case"
                ;;
            requires-stage0-mode)
                [ -n "$prep_case_id" ] || fail "requires-stage0-mode appears before a case"
                prep_requires_stage0_mode=$a
                ;;
            copy)
                [ -n "$prep_case_id" ] || fail "copy appears before a case"
                [ "$prep_case_mode" = "stage" ] || fail "$prep_case_id copy is only valid for staged cases"
                mkdir -p "$(dirname -- "$prep_case_dir/$b")"
                cp "$a" "$prep_case_dir/$b"
                ;;
            contains | not-contains | count-at-least) ;;
            lint-root)
                [ -n "$prep_case_id" ] || fail "lint-root appears before a case"
                [ -n "$a" ] || fail "$prep_case_id has an empty lint-root"
                ;;
            end)
                [ -n "$prep_case_id" ] || fail "end appears before a case"
                if [ "$EXPECTATION_MODE" = stage1 ] && [ -n "$prep_requires_stage0_mode" ]; then
                    fail "$prep_case_id declares a stage1 blocker in fail-closed CI: $prep_requires_stage0_mode"
                fi
                if [ "$prep_case_mode" = "stage" ]; then
                    prep_compile_source="$prep_case_dir/$(basename "$prep_case_source")"
                else
                    prep_compile_source="$ROOT/$prep_case_source"
                fi
                prep_batch_input=$BATCH_INPUT
                [ "$prep_main_policy" != none ] || prep_batch_input=$BATCH_LIBRARY_INPUT
                printf '%s|%s\n' \
                    "$(compiler_batch_path "$prep_compile_source")" \
                    "$(compiler_batch_path "$prep_case_dir/$prep_case_id.s")" >> "$prep_batch_input"
                prep_case_id=
                ;;
            *)
                fail "unknown manifest directive: $kind"
                ;;
        esac
    done < "$MANIFEST_INPUT"

    if [ -n "$prep_case_id" ]; then
        fail "manifest ended before case $prep_case_id had an end directive"
    fi

    split_compile_batch
}

# Split BATCH_INPUT, then BATCH_LIBRARY_INPUT, into BATCH_CHUNK_SIZE-entry
# chunk files numbered contiguously from 0. Any executable row compiling
# src/main.tl is isolated into its own singleton chunk first so the heaviest
# compiler build never shares a batch process with other entries. Library rows
# are distributed round-robin across chunks (and get a `.no-entry` marker,
# which manifest_compile_chunk turns into --no-entry) so adjacent heavy
# compiler modules spread evenly across workers instead of forming a straggler.
split_compile_batch() {
    _split_next=0
    if [ -s "$BATCH_INPUT" ]; then
        _split_isolated="$BATCH_CHUNK_DIR/.isolated-main.txt"
        _split_regular="$BATCH_CHUNK_DIR/.regular-exec.txt"
        awk -F '|' -v iso="$_split_isolated" -v reg="$_split_regular" '
            $1 ~ /(^|[\/\\])src[\/\\]main\.tl$/ { print $0 > iso; next }
            { print $0 > reg }
        ' "$BATCH_INPUT"
        if [ -s "$_split_isolated" ]; then
            split_compile_batch_rows "$_split_isolated" "$_split_next" "" 1 contiguous
            _split_next=$(find "$BATCH_CHUNK_DIR" -type f -name 'compile-batch.*.txt' | wc -l | tr -d ' ')
        fi
        if [ -s "$_split_regular" ]; then
            split_compile_batch_rows "$_split_regular" "$_split_next" "" "$BATCH_CHUNK_SIZE" contiguous
            _split_next=$(find "$BATCH_CHUNK_DIR" -type f -name 'compile-batch.*.txt' | wc -l | tr -d ' ')
        fi
        rm -f "$_split_isolated" "$_split_regular"
    fi
    if [ -s "$BATCH_LIBRARY_INPUT" ]; then
        split_compile_batch_rows "$BATCH_LIBRARY_INPUT" \
            "$_split_next" \
            no-entry "$BATCH_CHUNK_SIZE" round-robin
    fi
}

# ROWS FIRST-CHUNK MARKER CHUNK-SIZE MODE: split ROWS into chunks numbered from
# FIRST-CHUNK, creating `<chunk>.MARKER` beside each chunk when MARKER is not
# empty. MODE is `contiguous` or `round-robin`.
split_compile_batch_rows() {
    _split_rows_file=$1
    _split_first=$2
    _split_marker=$3
    _split_size=$4
    _split_mode=${5:-contiguous}
    _split_total=$(wc -l < "$_split_rows_file" | tr -d ' ')
    [ "$_split_total" -gt 0 ] || return 0
    _split_chunks=$(((_split_total + _split_size - 1) / _split_size))
    awk -v outdir="$BATCH_CHUNK_DIR" -v size="$_split_size" -v first="$_split_first" \
        -v marker="$_split_marker" -v mode="$_split_mode" -v nchunks="$_split_chunks" '
        {
            if (mode == "round-robin") {
                offset = (NR - 1) % nchunks
            } else {
                offset = int((NR - 1) / size)
            }
            chunk = first + offset
            path = sprintf("%s/compile-batch.%04d.txt", outdir, chunk)
            if (!opened[chunk]++) {
                if (marker != "") {
                    printf "" > (path "." marker)
                    close(path "." marker)
                }
            }
            print $0 >> path
            close(path)
        }
    ' "$_split_rows_file"
}

# Compile one chunk inside a pool worker. It touches no shared state: it leaves
# the compiler's status and, when CAP_MIB is set, the memory report of its
# bounded run in the chunk's own files, which manifest_settle_chunk reads back
# in chunk order.
manifest_compile_chunk() {
    _chunk=$1
    _chunk_index=$2
    _chunk_count=$3
    _chunk_cap=$4
    _chunk_label="batch compile manifest chunk $_chunk_index/$_chunk_count"
    : > "$_chunk.status"
    : > "$_chunk.memory"
    echo "[selfhost-compile] $_chunk_label"
    set -- "$COMPILER" compile --batch "$_chunk" --target linux-x86_64 \
        --cfg selfhost-compile-manifest \
        --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src"
    if [ -f "$_chunk.no-entry" ]; then
        set -- "$@" --no-entry
    fi
    if [ -n "$_chunk_cap" ]; then
        set -- "$ROOT/scripts/run-memory-bounded.sh" \
            --limit-mib "$_chunk_cap" --report "$_chunk.memory" \
            --timeout-seconds "$MANIFEST_POOL_JOB_TIMEOUT_SECONDS" -- "$@"
    fi
    set +e
    ci_timing_run "chunk-$_chunk_index" compile \
        run_with_heartbeat_capture "$_chunk_label" \
        "$_chunk.out" "$_chunk.err" "$@"
    _chunk_rc=$?
    set -e
    printf '%s\n' "$_chunk_rc" > "$_chunk.status"
}

# Account for one compiled chunk in the parent, in chunk order. A failing
# compile fails the gate with the chunk's output; a
# chunk stopped by its memory cap or timeout, or one that left no status, is a
# resource regression and fails the gate too.
manifest_settle_chunk() {
    _chunk=$1
    _chunk_index=$2
    _chunk_count=$3
    _chunk_cap=$4
    _chunk_label="batch compile manifest chunk $_chunk_index/$_chunk_count"
    if [ ! -s "$_chunk.status" ]; then
        fail "$_chunk_label left no compile status"
    fi
    _chunk_rc=$(cat "$_chunk.status")
    if [ -n "$_chunk_cap" ]; then
        if ! bounded_pool_read_report "$_chunk.memory" "$_chunk_rc" "$_chunk_cap" "$HOST_OS"; then
            echo "stderr:" >&2
            sed 's/^/  /' "$_chunk.err" >&2 || true
            fail "$_chunk_label $BOUNDED_POOL_REPORT_FAILURE" \
                "(reason=$BOUNDED_POOL_REPORT_REASON, cap $_chunk_cap MiB," \
                "timeout $MANIFEST_POOL_JOB_TIMEOUT_SECONDS s)"
        fi
        _chunk_peak=$BOUNDED_POOL_REPORT_PEAK
        if [ "$_chunk_peak" -gt "$MANIFEST_POOL_PEAK_BYTES" ]; then
            MANIFEST_POOL_PEAK_BYTES=$_chunk_peak
            MANIFEST_POOL_PEAK_LABEL="chunk-$_chunk_index"
        fi
    fi
    if [ "$_chunk_rc" -ne 0 ]; then
        echo "stdout:" >&2
        sed 's/^/  /' "$_chunk.out" >&2
        echo "stderr:" >&2
        sed 's/^/  /' "$_chunk.err" >&2
        fail "$_chunk_label exited $_chunk_rc in $EXPECTATION_MODE mode"
    fi
}

# Set the chunk file of pool job `chunk-N` (the file suffix counts from 0).
# Keep path formatting in this shell: workers and settlement need the same path
# several times, and command substitution would fork for each use on Windows.
manifest_chunk_path() {
    _manifest_chunk_number=$(($1 - 1))
    case $_manifest_chunk_number in
        ?) _manifest_chunk_number=000$_manifest_chunk_number ;;
        ??) _manifest_chunk_number=00$_manifest_chunk_number ;;
        ???) _manifest_chunk_number=0$_manifest_chunk_number ;;
    esac
    MANIFEST_CHUNK_PATH="$BATCH_CHUNK_DIR/compile-batch.$_manifest_chunk_number.txt"
}

# The pool's job callback (see lib-bounded-pool.sh). Timing rows go to a
# private file per job; manifest_merge_pool_timing publishes them in queue
# order, so the rows do not depend on scheduling.
bounded_pool_run_job() {
    _pool_job=$1
    _pool_cap=$2
    [ "$MANIFEST_POOL_ENFORCE_CAPS" -eq 1 ] || _pool_cap=
    case "$_pool_job" in
        chunk-[1-9]*) ;;
        *)
            echo "[selfhost-compile] pool job names no chunk: $_pool_job" >&2
            return 1
            ;;
    esac
    _pool_index=${_pool_job#chunk-}
    if ci_timing_enabled; then
        TYPELISP_CI_TIMING_FILE="$MANIFEST_POOL_DIR/timing/$_pool_job.tsv"
    fi
    manifest_chunk_path "$_pool_index"
    _pool_chunk_path=$MANIFEST_CHUNK_PATH
    manifest_compile_chunk "$_pool_chunk_path" \
        "$_pool_index" "$batch_chunk_count" "$_pool_cap" || return 1
    if [ -n "$_pool_cap" ] && ! bounded_pool_read_report \
        "$_pool_chunk_path.memory" \
        "$(cat "$_pool_chunk_path.status")" "$_pool_cap" "$HOST_OS"; then
        echo "[selfhost-compile] batch compile manifest chunk $_pool_index/$batch_chunk_count $BOUNDED_POOL_REPORT_FAILURE" \
            "(reason=$BOUNDED_POOL_REPORT_REASON, reported-exit=$BOUNDED_POOL_REPORT_EXIT_CODE)" >&2
        sed 's/^/  /' "$_pool_chunk_path.err" >&2 || true
        return 1
    fi
}

# Publish the jobs' private timing rows in chunk order. A passing pool requires
# a row from every job; a failing one still publishes what ran.
manifest_merge_pool_timing() {
    ci_timing_enabled || return 0
    while IFS='|' read -r _merge_job _merge_cap; do
        _merge_rows="$MANIFEST_POOL_DIR/timing/$_merge_job.tsv"
        if [ -s "$_merge_rows" ]; then
            cat "$_merge_rows" >> "$TYPELISP_CI_TIMING_FILE"
        elif [ "$1" = required ]; then
            fail "batch compile manifest pool job published no timing row: $_merge_job"
        fi
    done < "$WORKDIR/compile-batch-pool.queue"
}

manifest_order_dispatch() {
    _dispatch_sources="$WORKDIR/compile-batch-pool.sources"
    _dispatch_weights="$WORKDIR/compile-batch-pool.weights"
    _dispatch_rank="$WORKDIR/compile-batch-pool.rank"
    awk -F '|' '$1 == "case" { print $2 "|" $3 }' "$MANIFEST_INPUT" > "$_dispatch_sources"
    build_invariance_write_src_weights "$_dispatch_sources" "$_dispatch_weights" "$ROOT"
    awk -F '|' -v src="$_dispatch_sources" -v weights="$_dispatch_weights" \
        -v cap="$MANIFEST_POOL_CHUNK_CAP_MIB" '
        FILENAME == src { sources[$1] = $2; next }
        FILENAME == weights { loc[$1] = $2; next }
        FNR == 1 { ++chunk }
        {
            id = $2
            sub(/^.*[\/\\\\]/, "", id)
            sub(/\.s$/, "", id)
            cost = loc[sources[id]]
            total[chunk] += cost > 0 ? cost : 1
        }
        END {
            for (i = 1; i <= chunk; i++) print total[i] "|" i "|chunk-" i "|" cap
        }
    ' "$_dispatch_sources" "$_dispatch_weights" "$BATCH_CHUNK_DIR"/compile-batch.*.txt > "$_dispatch_rank"
    LC_ALL=C sort -t '|' -k1,1nr -k2,2n "$_dispatch_rank" |
        cut -d '|' -f 3,4 > "$WORKDIR/compile-batch-pool.dispatch"
}

run_compile_batch() {
    batch_chunk_count=$(find "$BATCH_CHUNK_DIR" -type f -name 'compile-batch.*.txt' | wc -l | tr -d ' ')
    if [ "$batch_chunk_count" -eq 0 ]; then
        fail "batch compile manifest has no chunks"
    fi
    _pool_budget=$((MANIFEST_POOL_WORKERS * MANIFEST_POOL_CHUNK_CAP_MIB))
    echo "[selfhost-compile] batch compile manifest ($batch_chunk_count chunk(s), size $BATCH_CHUNK_SIZE)"
    echo "[selfhost-compile] batch pool: $MANIFEST_POOL_WORKERS worker(s), $_pool_budget MiB of enforced caps at once"
    MANIFEST_POOL_DIR="$WORKDIR/compile-batch-pool"
    _pool_queue="$WORKDIR/compile-batch-pool.queue"
    : > "$_pool_queue"
    _queue_index=0
    for batch_chunk in "$BATCH_CHUNK_DIR"/compile-batch.*.txt; do
        [ -f "$batch_chunk" ] || fail "batch compile manifest chunk is missing: $batch_chunk"
        _queue_index=$((_queue_index + 1))
        manifest_chunk_path "$_queue_index"
        [ "$batch_chunk" = "$MANIFEST_CHUNK_PATH" ] ||
            fail "batch compile manifest chunks are not numbered contiguously: $batch_chunk"
        printf 'chunk-%s|%s\n' "$_queue_index" "$MANIFEST_POOL_CHUNK_CAP_MIB" >> "$_pool_queue"
    done
    manifest_order_dispatch
    bounded_pool_init "$MANIFEST_POOL_DIR" "$_pool_budget" "$WORKDIR/compile-batch-pool.dispatch" ||
        fail "batch compile manifest pool could not start"
    mkdir -p "$MANIFEST_POOL_DIR/timing"
    ci_timing_set_now_ms
    _pool_started=$CI_TIMING_NOW_MS
    bounded_pool_start "$MANIFEST_POOL_DIR" "$MANIFEST_POOL_WORKERS"
    if ! bounded_pool_join "$MANIFEST_POOL_DIR"; then
        manifest_merge_pool_timing available
        fail "batch compile manifest pool did not complete every chunk"
    fi
    ci_timing_set_now_ms
    _pool_wall_ms=$((CI_TIMING_NOW_MS - _pool_started))
    manifest_merge_pool_timing required
    _settle_index=0
    while IFS='|' read -r _settle_job _settle_cap; do
        _settle_index=$((_settle_index + 1))
        [ "$MANIFEST_POOL_ENFORCE_CAPS" -eq 1 ] || _settle_cap=
        manifest_chunk_path "$_settle_index"
        manifest_settle_chunk "$MANIFEST_CHUNK_PATH" \
            "$_settle_index" "$batch_chunk_count" "$_settle_cap"
    done < "$_pool_queue"
    if [ -n "$MANIFEST_POOL_PEAK_LABEL" ]; then
        echo "[selfhost-compile] batch pool compiled $batch_chunk_count chunk(s) in $_pool_wall_ms ms;" \
            "largest chunk peak $((MANIFEST_POOL_PEAK_BYTES / 1048576)) MiB ($MANIFEST_POOL_PEAK_LABEL)"
    else
        echo "[selfhost-compile] batch pool compiled $batch_chunk_count chunk(s) in $_pool_wall_ms ms"
    fi
}

# Expectation self-test: run every directive kind through
# expectation_case_check on small synthetic assemblies. Each fallback route
# (the symbol regex, and the stage1 compact spelling from symbol metadata) must
# decide at least one case that its absence would fail, and each kind must
# report its failure with the exact message. Runs before every ordinary run.
expectation_self_test_fail() {
    echo "FAIL: compile manifest expectation self-test: $*" >&2
    exit 1
}

# NAME MODE MAIN-POLICY EXPECT ASM DIRECTIVE...: EXPECT is `pass` or the
# failure message; ASM uses \n escapes; a DIRECTIVE is KIND|NEEDLE[|MINIMUM].
expectation_self_test_case() {
    _et_name=$1
    _et_mode=$2
    main_policy=$3
    _et_expect=$4
    _et_asm=$5
    shift 5
    case_id=$_et_name
    case_dir="$EXPECTATION_SELF_TEST_ROOT/$_et_name"
    mkdir -p "$case_dir"
    printf '%b' "$_et_asm" > "$case_dir/$_et_name.s"
    expectation_case_begin
    for _et_directive in "$@"; do
        _et_kind=${_et_directive%%|*}
        _et_rest=${_et_directive#*|}
        case "$_et_rest" in
            *'|'*) expectation_add "$_et_kind" "${_et_rest%|*}" "${_et_rest##*|}" ;;
            *) expectation_add "$_et_kind" "$_et_rest" ;;
        esac
    done
    _et_status=0
    ( EXPECTATION_MODE=$_et_mode; expectation_case_check ) \
        > "$case_dir/stdout" 2> "$case_dir/stderr" || _et_status=$?
    if [ "$_et_expect" = pass ]; then
        [ "$_et_status" -eq 0 ] ||
            expectation_self_test_fail "$_et_name should pass, got: $(cat "$case_dir/stderr")"
    else
        [ "$_et_status" -ne 0 ] || expectation_self_test_fail "$_et_name should fail with: $_et_expect"
        [ "$(cat "$case_dir/stderr")" = "FAIL: $_et_expect" ] ||
            expectation_self_test_fail "$_et_name: expected [FAIL: $_et_expect], got [$(cat "$case_dir/stderr")]"
    fi
}

expectation_self_test() {
    EXPECTATION_SELF_TEST_ROOT="$WORKDIR/expectation-self-test"
    rm -rf "$EXPECTATION_SELF_TEST_ROOT"
    at() { printf '%s assembly %s in %s mode (assembly: %s)' "$1" "$2" "$3" "$EXPECTATION_SELF_TEST_ROOT/$1/$1.s"; }
    base='main:\n    call _tl_mod_widget\n_tl_mod_widget:\n    ret\n'

    # contains: literal, symbol regex, stage1 compact, and a miss.
    expectation_self_test_case literal stage0 exactly-one pass "$base" 'contains|call _tl_mod_widget'
    expectation_self_test_case regex stage0 exactly-one pass "$base" 'contains|_tl_widget:' 'contains|call _tl_widget'
    compact='main:\n# typelisp-symbol _tl_g7 _tl_gadget\n_tl_g7:\n    call _tl_g7\n'
    expectation_self_test_case compact stage1 exactly-one pass "$compact" 'contains|_tl_gadget:' 'contains|call _tl_gadget'
    expectation_self_test_case compact_stage0 stage0 exactly-one \
        "$(at compact_stage0 "is missing expected text [_tl_gadget:]" stage0)" "$compact" 'contains|_tl_gadget:'
    expectation_self_test_case miss stage1 exactly-one \
        "$(at miss "is missing expected text [nothing here]" stage1)" "$base" 'contains|call _tl_mod_widget' 'contains|nothing here'

    expectation_self_test_case abort_direct stage0 exactly-one pass \
        'main:\n    call tl_panic_at\n' 'contains|call _tl_panic_at'
    expectation_self_test_case abort_thunk stage1 exactly-one pass \
        'main:\n    call .L_tl_abort_tl_panic_at\n' 'contains|call _tl_panic_at'
    expectation_self_test_case abort_operand_thunk stage1 exactly-one pass \
        'main:\n    call tl_abort_thunk.p.movq.raxC.rdi\n' 'contains|call _tl_panic_at'
    expectation_self_test_case abort_operand_thunk_other stage1 exactly-one \
        "$(at abort_operand_thunk_other "is missing expected text [call _tl_panic_at]" stage1)" \
        'main:\n    call tl_abort_thunk.o.movq.raxC.rdi\n' 'contains|call _tl_panic_at'
    expectation_self_test_case abort_thunk_uncalled stage1 exactly-one \
        "$(at abort_thunk_uncalled "is missing expected text [call _tl_panic_at]" stage1)" \
        'main:\n    call .L_tl_abort_tl_panic_at_other\n.L_tl_abort_tl_panic_at:\n    jmp tl_panic_at\n' 'contains|call _tl_panic_at'

    # not-contains: clean, literal hit, symbol-regex hit and compact hit.
    expectation_self_test_case absent stage1 exactly-one pass "$base" 'not-contains|call _tl_other'
    expectation_self_test_case forbidden stage1 exactly-one \
        "$(at forbidden "contains forbidden text [    ret]" stage1)" "$base" 'not-contains|    ret'
    expectation_self_test_case forbidden_regex stage0 exactly-one \
        "$(at forbidden_regex "contains forbidden qualified text for [_tl_widget:]" stage0)" "$base" 'not-contains|_tl_widget:'
    expectation_self_test_case forbidden_compact stage1 exactly-one \
        "$(at forbidden_compact "contains forbidden qualified text for [_tl_gadget:]" stage1)" "$compact" 'not-contains|_tl_gadget:'

    # count-at-least: literal, regex and compact counts, and a shortfall.
    twice='main:\n    call _tl_a_twice\n    call _tl_b_twice\n# typelisp-symbol _tl_t9 _tl_thrice\n    call _tl_t9\n    call _tl_t9 # again\n    call _tl_t9\n'
    expectation_self_test_case counted stage1 exactly-one pass "$twice" \
        'count-at-least|    call |5' 'count-at-least|call _tl_twice|2' 'count-at-least|call _tl_thrice|3'
    expectation_self_test_case short stage1 exactly-one \
        "$(printf '%s assembly has 2 occurrence(s) of [call _tl_twice] in stage1 mode, expected at least 3 (assembly: %s)' short "$EXPECTATION_SELF_TEST_ROOT/short/short.s")" \
        "$twice" 'count-at-least|call _tl_twice|3'

    # The case-level checks come first, in the per-directive order.
    expectation_self_test_case todo stage1 skip "todo assembly still contains # TODO" \
        'main:\n    # TODO: lower this\n' 'contains|nothing here'
    expectation_self_test_case two_mains stage1 exactly-one "two_mains expected exactly one main: label, found 2" \
        'main:\nmain:\n' 'contains|nothing here'
    expectation_self_test_case entry_fallback stage1 exactly-one pass '_tl_start:\n' 'contains|_tl_start:'
    expectation_self_test_case entry_stage0 stage0 present "entry_stage0 expected a main: label" '_tl_start:\n'
    expectation_self_test_case no_main stage1 none "no_main expected no main: label, found 1" "$base"
    expectation_self_test_case no_main_ok stage1 none pass '_tl_x:\n    ret\n' 'contains|ret'
    expectation_self_test_case no_entry stage1 none "no_entry expected no _tl_start: entry, found 1" '_tl_start:\n'
    echo "[selfhost-compile] expectation self-test passed"
}

# Pool self-test: drive run_compile_batch with a fake compiler and pin
# what the pooled route must keep from the serial one. Every job runs; timing
# rows are published in chunk order even when chunks finish out of order; a
# failing chunk fails the gate with its label and stderr while the other chunks
# still compile; and, where caps are enforced, a chunk past its timeout fails
# the gate instead of passing.
manifest_pool_self_test_fail() {
    echo "FAIL: compile manifest pool self-test: $*" >&2
    exit 1
}

# Run one scenario: NAME CHUNK_SIZE SOURCE... in its own directory, recording
# the gate's exit status, stdout and stderr there.
manifest_pool_self_test_run() {
    _st_name=$1
    BATCH_CHUNK_SIZE=$2
    shift 2
    WORKDIR="$MANIFEST_POOL_SELF_TEST_ROOT/$_st_name"
    BATCH_INPUT="$WORKDIR/compile-batch.txt"
    BATCH_LIBRARY_INPUT="$WORKDIR/compile-batch-library.txt"
    BATCH_CHUNK_DIR="$WORKDIR/compile-batch-chunks"
    mkdir -p "$BATCH_CHUNK_DIR"
    MANIFEST_INPUT="$WORKDIR/manifest.txt"
    : > "$MANIFEST_INPUT"
    : > "$BATCH_INPUT"
    : > "$BATCH_LIBRARY_INPUT"
    # A `lib:` source is a library (main-policy none) row.
    for _st_source in "$@"; do
        case "$_st_source" in
            lib:*) printf '%s|%s\n' "$WORKDIR/${_st_source#lib:}.tl" "$WORKDIR/${_st_source#lib:}.s" >> "$BATCH_LIBRARY_INPUT" ;;
            */*)
                mkdir -p "$(dirname -- "$WORKDIR/$_st_source.s")"
                printf '%s|%s\n' "$WORKDIR/$_st_source.tl" "$WORKDIR/$_st_source.s" >> "$BATCH_INPUT"
                ;;
            *) printf '%s|%s\n' "$WORKDIR/$_st_source.tl" "$WORKDIR/$_st_source.s" >> "$BATCH_INPUT" ;;
        esac
    done
    split_compile_batch
    TYPELISP_CI_TIMING=1
    TYPELISP_CI_TIMING_FILE="$WORKDIR/timing.tsv"
    TYPELISP_CI_TIMING_HOST=$HOST_OS
    TYPELISP_CI_TIMING_GATE=selfhost-compile-manifest-pool-self-test
    export TYPELISP_CI_TIMING TYPELISP_CI_TIMING_FILE TYPELISP_CI_TIMING_HOST TYPELISP_CI_TIMING_GATE
    : > "$TYPELISP_CI_TIMING_FILE"
    MANIFEST_SELF_TEST_LOG="$WORKDIR/finished.log"
    export MANIFEST_SELF_TEST_LOG
    : > "$MANIFEST_SELF_TEST_LOG"
    _st_status=0
    ( run_compile_batch ) > "$WORKDIR/stdout" 2> "$WORKDIR/stderr" || _st_status=$?
    printf '%s\n' "$_st_status" > "$WORKDIR/status"
}

manifest_pool_self_test_expect() {
    _st_dir="$MANIFEST_POOL_SELF_TEST_ROOT/$1"
    _st_want=$2
    _st_got=$(cat "$_st_dir/status")
    if [ "$_st_want" = pass ] && [ "$_st_got" -ne 0 ]; then
        sed 's/^/  /' "$_st_dir/stderr" >&2
        manifest_pool_self_test_fail "$1 exited $_st_got, expected success"
    fi
    if [ "$_st_want" = fail ] && [ "$_st_got" -eq 0 ]; then
        manifest_pool_self_test_fail "$1 passed, expected the gate to fail"
    fi
}

manifest_pool_self_test_stderr_has() {
    grep -F -- "$2" "$MANIFEST_POOL_SELF_TEST_ROOT/$1/stderr" >/dev/null ||
        manifest_pool_self_test_fail "$1 stderr lacks: $2"
}

manifest_pool_self_test() {
    _manifest_cost_gate=${TYPELISP_CI_TIMING_GATE:-}
    _manifest_cost_file=${TYPELISP_CI_TIMING_FILE:-}
    _manifest_cost_enabled=${TYPELISP_CI_TIMING:-0}
    _manifest_cost_host=${TYPELISP_CI_TIMING_HOST:-$HOST_OS}
    ci_timing_set_now_ms
    _manifest_fixture_started=$CI_TIMING_NOW_MS
    . "$ROOT/scripts/lib-bounded-completion-fixtures.sh"
    mkdir -p "$ROOT/target/exp/selfhost-compile-manifest-pool-self-test"
    MANIFEST_POOL_SELF_TEST_ROOT=$(mktemp -d "$ROOT/target/exp/selfhost-compile-manifest-pool-self-test/run.XXXXXX")
    (
        WORKDIR="$MANIFEST_POOL_SELF_TEST_ROOT/unclosed-case"
        mkdir -p "$WORKDIR"
        MANIFEST_INPUT="$WORKDIR/manifest"
        BATCH_INPUT="$WORKDIR/compile-batch.txt"
        BATCH_LIBRARY_INPUT="$WORKDIR/compile-batch-library.txt"
        BATCH_CHUNK_DIR="$WORKDIR/compile-batch-chunks"
        printf '%s\n' \
            'case|first|src/main.tl|assembly|exactly-one|direct' \
            'case|second|src/main.tl|assembly|exactly-one|direct' \
            end > "$MANIFEST_INPUT"
        if ( prepare_compile_batch ) > "$WORKDIR/stdout" 2> "$WORKDIR/stderr"; then
            manifest_pool_self_test_fail 'unclosed case passed'
        fi
        manifest_pool_self_test_stderr_has unclosed-case 'first has no end directive before case second'
    )
    # The fake compiler writes each entry's output (`library:` under
    # --no-entry, `main:` otherwise), sleeps 3 s for a source named `pause*`,
    # 30 s for `stall*`, fails `broken*`, and logs its chunk list once it
    # finishes.
    COMPILER="$MANIFEST_POOL_SELF_TEST_ROOT/fake-typelisp"
    cat > "$COMPILER" <<'FAKE'
#!/usr/bin/env sh
if [ "${1:-}" != compile ] || [ "${2:-}" != --batch ]; then
    echo "fake compiler: unexpected arguments: $*" >&2
    exit 2
fi
label='main:'
for arg in "$@"; do
    [ "$arg" != --no-entry ] || label='library:'
done
while IFS='|' read -r source output; do
    case "${source##*/}" in
        pause*) sleep 3 ;;
        stall*) sleep 30 ;;
    esac
    case "${source##*/}" in
        broken*)
            echo "fake compile failed: $source" >&2
            exit 7
            ;;
    esac
    printf '%s\n' "$label" > "$output"
done < "$3"
printf '%s\n' "${3##*/}" >> "$MANIFEST_SELF_TEST_LOG"
FAKE
    chmod +x "$COMPILER"
    EXPECTATION_MODE=stage1
    # Windows' Job Object wrapper cannot launch a shell script; the pool and its
    # settlement still run, only the cap and timeout are not enforced there.
    [ "$HOST_OS" != windows ] || MANIFEST_POOL_ENFORCE_CAPS=0

    # Two workers, three chunks. Chunk 1 pauses, so chunk 2 finishes first;
    # the published rows must still be chunk-1, chunk-2, chunk-3.
    MANIFEST_POOL_WORKERS=2
    manifest_pool_self_test_run order 2 pause-a b c d e
    manifest_pool_self_test_expect order pass
    for _st_output in pause-a b c d e; do
        [ -s "$MANIFEST_POOL_SELF_TEST_ROOT/order/$_st_output.s" ] ||
            manifest_pool_self_test_fail "order did not compile $_st_output"
    done
    [ "$(head -n 1 "$MANIFEST_POOL_SELF_TEST_ROOT/order/finished.log")" = compile-batch.0001.txt ] ||
        manifest_pool_self_test_fail "order: chunk 2 did not finish before chunk 1, so the scenario proves nothing"
    [ "$(awk -F '\t' '{ printf "%s ", $2 }' "$MANIFEST_POOL_SELF_TEST_ROOT/order/timing.tsv")" = "chunk-1 chunk-2 chunk-3 " ] ||
        manifest_pool_self_test_fail "order: timing rows are not one per chunk in chunk order"

    # Library rows follow the executable rows in chunks of their own, and only
    # those chunks compile with --no-entry.
    MANIFEST_POOL_WORKERS=2
    manifest_pool_self_test_run library 2 a b c lib:d lib:e
    manifest_pool_self_test_expect library pass
    for _st_output in a b c; do
        [ "$(cat "$MANIFEST_POOL_SELF_TEST_ROOT/library/$_st_output.s")" = main: ] ||
            manifest_pool_self_test_fail "library: executable row $_st_output compiled with --no-entry"
    done
    for _st_output in d e; do
        [ "$(cat "$MANIFEST_POOL_SELF_TEST_ROOT/library/$_st_output.s")" = library: ] ||
            manifest_pool_self_test_fail "library: library row $_st_output compiled without --no-entry"
    done
    [ "$(wc -l < "$MANIFEST_POOL_SELF_TEST_ROOT/library/timing.tsv" | tr -d ' ')" -eq 3 ] ||
        manifest_pool_self_test_fail "library: expected 3 chunks (two executable, one library)"

    # src/main.tl is isolated into its own singleton chunk first, and library
    # rows stripe round-robin across their chunks.
    MANIFEST_POOL_WORKERS=2
    manifest_pool_self_test_run isolate-main 2 a src/main b lib:l1 lib:l2 lib:l3 lib:l4
    manifest_pool_self_test_expect isolate-main pass
    [ "$(wc -l < "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0000.txt" | tr -d ' ')" -eq 1 ] ||
        manifest_pool_self_test_fail "isolate-main: src/main.tl chunk was not a singleton"
    grep -F 'src/main.tl|' "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0000.txt" >/dev/null ||
        manifest_pool_self_test_fail "isolate-main: chunk 0 does not hold src/main.tl"
    [ "$(wc -l < "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0001.txt" | tr -d ' ')" -eq 2 ] ||
        manifest_pool_self_test_fail "isolate-main: remaining exec rows did not pack together"
    grep -F 'l1.tl|' "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0002.txt" >/dev/null &&
        grep -F 'l3.tl|' "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0002.txt" >/dev/null &&
        grep -F 'l2.tl|' "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0003.txt" >/dev/null &&
        grep -F 'l4.tl|' "$MANIFEST_POOL_SELF_TEST_ROOT/isolate-main/compile-batch-chunks/compile-batch.0003.txt" >/dev/null ||
        manifest_pool_self_test_fail "isolate-main: library rows were not striped round-robin"

    # One worker is the serial route.
    MANIFEST_POOL_WORKERS=1
    manifest_pool_self_test_run serial 2 a b c
    manifest_pool_self_test_expect serial pass
    [ "$(wc -l < "$MANIFEST_POOL_SELF_TEST_ROOT/serial/timing.tsv" | tr -d ' ')" -eq 2 ] ||
        manifest_pool_self_test_fail "serial: expected 2 timing rows"

    # A failing chunk fails the gate with its label and the compiler's stderr;
    # the chunks after it still ran.
    MANIFEST_POOL_WORKERS=2
    manifest_pool_self_test_run broken 1 a broken-b c
    manifest_pool_self_test_expect broken fail
    manifest_pool_self_test_stderr_has broken "batch compile manifest chunk 2/3 exited 7 in stage1 mode"
    manifest_pool_self_test_stderr_has broken "fake compile failed:"
    [ -s "$MANIFEST_POOL_SELF_TEST_ROOT/broken/c.s" ] ||
        manifest_pool_self_test_fail "broken: the chunk after the failing one did not compile"

    # A chunk past its timeout is a bound stop, not a pass.
    if [ "$MANIFEST_POOL_ENFORCE_CAPS" -eq 1 ]; then
        MANIFEST_POOL_JOB_TIMEOUT_SECONDS=2
        manifest_pool_self_test_run stall 1 a stall-b
        manifest_pool_self_test_expect stall fail
        manifest_pool_self_test_stderr_has stall "batch compile manifest chunk 2/2 was stopped by its bound (reason=timeout"
        MANIFEST_POOL_JOB_TIMEOUT_SECONDS=900
    fi

    # The worker count is validated before anything runs.
    for _st_workers in 0 4 x; do
        _st_status=0
        TYPELISP_COMPILE_MANIFEST_WORKERS=$_st_workers sh "$ROOT/scripts/verify-selfhost-compile-manifest.sh" \
            --self-test-pool > /dev/null 2>&1 || _st_status=$?
        [ "$_st_status" -eq 2 ] ||
            manifest_pool_self_test_fail "TYPELISP_COMPILE_MANIFEST_WORKERS=$_st_workers exited $_st_status, expected 2"
    done
    # Reader checks run with valid-looking assembly already present. Neither
    # cancelled nor invalid completion may authorize its expectations.
    ci_timing_set_now_ms
    _manifest_matrix_started=$CI_TIMING_NOW_MS
    bounded_completion_fixture_matrix "$HOST_OS"
    _completion_checks="$MANIFEST_POOL_SELF_TEST_ROOT/checks.tsv"
    : > "$_completion_checks"
    set --
    for _completion_host in $BOUNDED_COMPLETION_HOSTS; do
        for _completion_case in $BOUNDED_COMPLETION_CASES; do
            set -- "$@" "$MANIFEST_POOL_SELF_TEST_ROOT/$_completion_host-$_completion_case/worker"
        done
    done
    mkdir -p "$@"
    for _completion_host in $BOUNDED_COMPLETION_HOSTS; do
        for _completion_case in $BOUNDED_COMPLETION_CASES; do
            _completion_dir="$MANIFEST_POOL_SELF_TEST_ROOT/$_completion_host-$_completion_case"
            if ! bounded_completion_worker_fixture manifest "$_completion_dir/worker" "$_completion_host" \
                "$MANIFEST_POOL_CHUNK_CAP_MIB" "$_completion_case" > "$_completion_dir/worker.log" 2>&1; then
                cat "$_completion_dir/worker.log" >&2
                manifest_pool_self_test_fail "$_completion_host/$_completion_case worker admission"
            fi
            bounded_completion_fixture "$_completion_dir/chunk.memory" "$_completion_dir/chunk.status" \
                "$_completion_host" "$MANIFEST_POOL_CHUNK_CAP_MIB" "$_completion_case"
            printf 'main:\n' > "$_completion_dir/candidate.s"
            printf 'compiler stdout\n' > "$_completion_dir/chunk.out"
            printf 'compiler diagnostic\n' > "$_completion_dir/chunk.err"
            _completion_rc=0
            (
                HOST_OS=$_completion_host
                manifest_settle_chunk "$_completion_dir/chunk" 1 1 "$MANIFEST_POOL_CHUNK_CAP_MIB"
                : > "$_completion_dir/accepted"
            ) > "$_completion_dir/reader.log" 2>&1 || _completion_rc=$?
            if [ "$_completion_case" = success ]; then
                [ "$_completion_rc" -eq 0 ] && [ -e "$_completion_dir/accepted" ] ||
                    manifest_pool_self_test_fail "$_completion_host/$_completion_case rejected"
            else
                [ "$_completion_rc" -ne 0 ] && [ ! -e "$_completion_dir/accepted" ] ||
                    manifest_pool_self_test_fail "$_completion_host/$_completion_case accepted"
                case $_completion_case in
                    command-*)
                        bounded_completion_fixture_read "$_completion_dir/chunk.status"
                        bounded_completion_fixture_expect "$_completion_checks" "$_completion_host/$_completion_case" contains \
                            "$_completion_dir/reader.log" "exited $BOUNDED_COMPLETION_FIXTURE_TEXT in stage1 mode"
                        bounded_completion_fixture_expect "$_completion_checks" "$_completion_host/$_completion_case" contains \
                            "$_completion_dir/reader.log" 'compiler diagnostic'
                        ;;
                esac
            fi
        done
    done
    bounded_completion_fixture_check "$_completion_checks" || manifest_pool_self_test_fail 'completion diagnostics'
    ci_timing_set_now_ms
    TYPELISP_CI_TIMING_GATE=$_manifest_cost_gate
    TYPELISP_CI_TIMING_FILE=$_manifest_cost_file
    TYPELISP_CI_TIMING=$_manifest_cost_enabled
    TYPELISP_CI_TIMING_HOST=$_manifest_cost_host
    bounded_completion_fixture_cost selfhost-manifest \
        "$((_manifest_matrix_started - _manifest_fixture_started))" \
        "$((CI_TIMING_NOW_MS - _manifest_matrix_started))" || exit 1
    echo "[selfhost-compile] pool self-test passed"
}

( expectation_self_test )
( manifest_pool_self_test )
if [ "$SELF_TEST_POOL" -eq 1 ]; then
    exit 0
fi

prepare_compile_batch
run_compile_batch

case_id=
case_source=
case_mode=
main_policy=
case_dir=
case_count=0
case_requires_stage0_mode=
EXPECTATION_CASES_FILE="$WORKDIR/expectation-cases.tsv"
: > "$EXPECTATION_CASES_FILE"

while IFS='|' read -r kind a b c d e; do
    case "$kind" in
        ""|\#*) ;;
        case)
            case_id=$a
            case_source=$b
            output_mode=$c
            main_policy=$d
            case_mode=$e
            [ "$output_mode" = "assembly" ] || fail "$case_id has unsupported output mode: $output_mode"
            [ "$case_mode" = "direct" ] || [ "$case_mode" = "stage" ] || fail "$case_id has unknown mode: $case_mode"
            case_dir="$WORKDIR/$case_id"
            mkdir -p "$case_dir"
            expectation_case_begin
            case_requires_symbol=
            case_requires_stage0_mode=
            case_count=$((case_count + 1))
            ;;
        requires-stage0-symbol)
            [ -n "$case_id" ] || fail "requires-stage0-symbol appears before a case"
            case_requires_symbol=$a
            ;;
        requires-stage0-mode)
            [ -n "$case_id" ] || fail "requires-stage0-mode appears before a case"
            case_requires_stage0_mode=$a
            ;;
        copy)
            [ -n "$case_id" ] || fail "copy appears before a case"
            [ "$case_mode" = "stage" ] || fail "$case_id copy is only valid for staged cases"
            mkdir -p "$(dirname -- "$case_dir/$b")"
            cp "$a" "$case_dir/$b"
            ;;
        contains)
            [ -n "$case_id" ] || fail "contains appears before a case"
            expectation_add contains "$a"
            ;;
        lint-root)
            [ -n "$case_id" ] || fail "lint-root appears before a case"
            [ -n "$a" ] || fail "$case_id has an empty lint-root"
            ;;
        not-contains)
            [ -n "$case_id" ] || fail "not-contains appears before a case"
            expectation_add not-contains "$a"
            ;;
        count-at-least)
            [ -n "$case_id" ] || fail "count-at-least appears before a case"
            case "$b" in
                "" | *[!0-9]*) fail "$case_id count-at-least [$a] needs a non-negative integer minimum, got [$b]" ;;
            esac
            expectation_add count-at-least "$a" "$b"
            ;;
        end)
            [ -n "$case_id" ] || fail "end appears before a case"
            printf '%s\t%s\n' "$case_id" "$main_policy" >> "$EXPECTATION_CASES_FILE"
            case_id=
            ;;
        *)
            fail "unknown manifest directive: $kind"
            ;;
    esac
done < "$MANIFEST_INPUT"

if [ -n "$case_id" ]; then
    fail "manifest ended before case $case_id had an end directive"
fi

# Evaluate each case's independent expectation check across up to
# MANIFEST_POOL_WORKERS workers, then report any failure in manifest order.
_exp_pids=
cleanup_exp_pids() {
    for _exp_pid in $_exp_pids; do
        kill "$_exp_pid" 2>/dev/null || true
    done
    for _exp_pid in $_exp_pids; do
        wait "$_exp_pid" 2>/dev/null || true
    done
    _exp_pids=
}
trap 'cleanup_exp_pids' EXIT
trap 'trap "" HUP INT TERM; cleanup_exp_pids; exit 1' HUP INT TERM

_exp_worker=0
while [ "$_exp_worker" -lt "$MANIFEST_POOL_WORKERS" ]; do
    (
        _exp_pids=
        _exp_child_pid=
        cleanup_exp_worker() {
            if [ -n "$_exp_child_pid" ]; then
                kill "$_exp_child_pid" 2>/dev/null || true
                wait "$_exp_child_pid" 2>/dev/null || true
                _exp_child_pid=
            fi
        }
        trap 'cleanup_exp_worker' EXIT
        trap 'trap "" HUP INT TERM; cleanup_exp_worker; exit 1' HUP INT TERM

        _exp_idx=0
        while IFS="$EXPECTATION_TAB" read -r case_id main_policy; do
            if [ $((_exp_idx % MANIFEST_POOL_WORKERS)) -eq "$_exp_worker" ]; then
                case_dir="$WORKDIR/$case_id"
                case_expectations="$case_dir/expectations.tsv"
                case_expectation_keys="$case_dir/expectation-keys.txt"
                _exp_rc=0
                ( expectation_case_check ) >"$case_dir/check.out" 2>"$case_dir/check.err" &
                _exp_child_pid=$!
                wait "$_exp_child_pid" || _exp_rc=$?
                _exp_child_pid=
                printf '%s\n' "$_exp_rc" > "$case_dir/check.status"
            fi
            _exp_idx=$((_exp_idx + 1))
        done < "$EXPECTATION_CASES_FILE"
    ) &
    _exp_pids="$_exp_pids $!"
    _exp_worker=$((_exp_worker + 1))
done
_exp_wait_rc=0
for _exp_pid in $_exp_pids; do
    wait "$_exp_pid" || _exp_wait_rc=1
done
_exp_pids=
while IFS="$EXPECTATION_TAB" read -r case_id main_policy; do
    case_dir="$WORKDIR/$case_id"
    if [ ! -s "$case_dir/check.status" ]; then
        fail "$case_id expectation worker left no status"
    fi
    _exp_rc=$(cat "$case_dir/check.status")
    if [ "$_exp_rc" -ne 0 ]; then
        cat "$case_dir/check.err" >&2 || true
        exit 1
    fi
done < "$EXPECTATION_CASES_FILE"
[ "$_exp_wait_rc" -eq 0 ] || fail "expectation worker failed"

echo "selfhost compile manifest passed: $case_count case(s) ($EXPECTATION_MODE mode)"
