#!/usr/bin/env sh
set -eu

# check-tl-lint.sh - repository TypeLisp lint gate.
#
# Local usage:
#   scripts/check-tl-lint.sh
#   TYPELISP_BIN=./target/stage0/typelisp scripts/check-tl-lint.sh
#
# The public `typelisp lint` command is warn-only by default so cleanup can
# happen in normal reviewable slices. This gate opts into enforcing mode.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-ci-timing.sh"

case "$(uname -s)" in
    Linux* | MINGW* | MSYS* | CYGWIN*) LINT_POOL_DEFAULT_BUDGET_MIB=5376 ;;
    *)
        echo "TypeLisp lint check is unsupported on this host" >&2
        exit 1
        ;;
esac

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
BOUNDED_POOL_LABEL=tl-lint
. "$ROOT/scripts/lib-bounded-pool.sh"

LINT_WORKERS=${TYPELISP_LINT_WORKERS:-4}
case "$LINT_WORKERS" in
    1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) ;;
    *)
        echo "invalid TYPELISP_LINT_WORKERS: $LINT_WORKERS (expected 1-8)" >&2
        exit 2
        ;;
esac

WORKDIR="$ROOT/target/tl-lint-check"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

FILES="$WORKDIR/files.txt"
CURRENT_SYNTAX_FILES="$WORKDIR/current-syntax-files.txt"
FILTERED_FILES="$WORKDIR/files.filtered"
ACTUAL="$WORKDIR/findings.actual"
STDOUT="$WORKDIR/lint.stdout"
STDERR="$WORKDIR/lint.stderr"
NAME_CASE_PROBE="$WORKDIR/name-case-probe.tl"
NAME_CASE_PROBE_STDOUT="$WORKDIR/name-case-probe.stdout"
NAME_CASE_PROBE_STDERR="$WORKDIR/name-case-probe.stderr"

# A local scripts/ci-affected.sh --run whose change leaves src/, stdlib/ and
# scripts/ alone cannot introduce a compiler-abort violation in src/ and lints
# only the files it touches (scripts/lib-ci-local.sh).
. "$ROOT/scripts/lib-ci-local.sh"
TL_LINT_SCOPED=0
if ci_local_scope_active; then
    TL_LINT_SCOPED=1
fi

if [ "$TL_LINT_SCOPED" -eq 0 ]; then
    # Explicit compiler table failures must identify their operation. Scan tokens
    # rather than lines so comments, strings and a split call cannot fool the guard.
    # Extern declarations remain legal for test fixtures importing the old symbol.
    ABORT_GUARD="$WORKDIR/located-abort.awk"
    cat > "$ABORT_GUARD" <<'EOF'
function token(value) {
    if (value ~ /(^|\.)tl_oob_abort$/ &&
        !(previous == "(" && before_previous == "extern")) {
        print FILENAME ":" FNR ": compiler abort lacks table/caller identity"
        failed = 1
    }
    before_previous = previous
    previous = value
}
function flush() {
    if (word != "") token(word)
    word = ""
}
FNR == 1 {
    previous = before_previous = word = ""
    quoted = escaped = 0
}
{
    for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (quoted) {
            if (escaped) escaped = 0
            else if (c == "\\") escaped = 1
            else if (c == "\"") quoted = 0
        } else if (c == ";") {
            flush()
            break
        } else if (c == "\"") {
            flush()
            token("string")
            quoted = 1
        } else if (c ~ /[[:space:]()\[\]]/) {
            flush()
            if (c !~ /[[:space:]]/) token(c)
        } else word = word c
    }
    flush()
}
END { exit failed }
EOF
    ABORT_SOURCES="$WORKDIR/located-abort-sources.txt"
    git ls-files --cached --others --exclude-standard 'src/*.tl' \
        | grep -v '^src/tests/' | grep -v '_tests\.tl$' \
        | sort -u > "$ABORT_SOURCES"
    [ -s "$ABORT_SOURCES" ] || fail "compiler abort guard selected no sources"
    if ! xargs awk -f "$ABORT_GUARD" < "$ABORT_SOURCES"; then
        fail "Use compiler_abort with a table/caller message for compiler invariant failures."
    fi
    ABORT_PROBE="$WORKDIR/located-abort-probe.tl"
    cat > "$ABORT_PROBE" <<'EOF'
;; A comment mentioning (tl_oob_abort) is not a call.
(extern (tl_oob_abort) : never)
(define (message) : String "(tl_oob_abort)")
EOF
    awk -f "$ABORT_GUARD" "$ABORT_PROBE" \
        || fail "compiler abort guard rejected a comment, string or declaration"
    cat >> "$ABORT_PROBE" <<'EOF'
(define (bad) : never (ci.tl_oob_abort
))
EOF
    if awk -f "$ABORT_GUARD" "$ABORT_PROBE" \
        > "$WORKDIR/located-abort-probe.stdout"; then
        fail "compiler abort guard missed the split-call rejection probe"
    fi
    grep -F ': compiler abort lacks table/caller identity' \
        "$WORKDIR/located-abort-probe.stdout" >/dev/null \
        || fail "compiler abort guard rejection probe returned the wrong diagnostic"
fi

# Lint every git-tracked TypeLisp source that is expected to parse as a source
# unit. The excluded paths are fixture harness inputs rather than direct source
# units:
#   - tests/format_golden/ intentionally preserves formatter fixture text.
#   - tests/safety/ includes intentional check-fail/runtime-trap corpus inputs.
git ls-files '*.tl' \
    | grep -v '^tests/format_golden/' \
    | grep -v '^tests/safety/' \
    | sort > "$FILES"

if [ "$TL_LINT_SCOPED" -eq 1 ]; then
    ci_local_scope_filter "$FILES" "$FILTERED_FILES"
    ci_local_scope_report tl-lint "$FILTERED_FILES" "$FILES"
    mv "$FILTERED_FILES" "$FILES"
    if [ ! -s "$FILES" ]; then
        echo "TypeLisp lint check passed: the local change touches no linted TypeLisp source."
        exit 0
    fi
fi

: > "$CURRENT_SYNTAX_FILES"

# Some integration fixtures intentionally land in the same PR as parser support
# for their source syntax. The seed lint pass runs before the branch compiler is
# built; defer those files only when the selected compiler cannot parse the new
# syntax. The later fresh-selfhost lint pass uses the branch compiler and covers
# them normally.
if grep -F -x 'tests/integration/struct_field_set.tl' "$FILES" >/dev/null 2>&1; then
    printf '%s\n' 'tests/integration/struct_field_set.tl' >> "$CURRENT_SYNTAX_FILES"
fi

compiler_supports_struct_field_set_lint() {
    probe="$WORKDIR/struct-field-set-probe.tl"
    cat > "$probe" <<'EOF'
(defstruct Pair
  (x i64)
  (y i64))

(define (main) : i64
  (let
    [p : Pair (Pair 1 2)]
    (begin
      (set! p.x 3)
      p.x)))
EOF
    "$COMPILER" lint "$probe" > "$WORKDIR/struct-field-set-probe.stdout" 2> "$WORKDIR/struct-field-set-probe.stderr"
}

if [ -s "$CURRENT_SYNTAX_FILES" ] && ! compiler_supports_struct_field_set_lint; then
    grep -F -x -v -f "$CURRENT_SYNTAX_FILES" "$FILES" > "$FILTERED_FILES"
    mv "$FILTERED_FILES" "$FILES"
    deferred_count=$(wc -l < "$CURRENT_SYNTAX_FILES" | tr -d ' ')
    echo "Deferring TypeLisp lint for $deferred_count current-syntax file(s) until the fresh selfhost lint pass."
fi

if [ ! -s "$FILES" ]; then
    echo "no TypeLisp source files selected for lint check" >&2
    exit 1
fi

# The published seed temporarily carries the former global SCREAMING-KEBAB
# interpretation. Detect that exact bootstrap skew so local seed checks can
# proceed; CI's fresh selfhost compiler must recognize a kebab-case global and
# enables the enforced rule below.
cat > "$NAME_CASE_PROBE" <<'EOF'
(define name-case-probe : i64 0)
EOF

if ! "$COMPILER" lint --format flat --name-case "$NAME_CASE_PROBE" \
    > "$NAME_CASE_PROBE_STDOUT" 2> "$NAME_CASE_PROBE_STDERR"; then
    echo "TypeLisp name-case capability probe failed:" >&2
    cat "$NAME_CASE_PROBE_STDERR" >&2
    cat "$NAME_CASE_PROBE_STDOUT" >&2
    exit 1
fi

NAME_CASE_CURRENT=1
if grep -q 'top-level value bindings use SCREAMING-KEBAB-CASE' \
    "$NAME_CASE_PROBE_STDOUT"; then
    NAME_CASE_CURRENT=0
    echo "Deferring name-case enforcement until the fresh selfhost lint pass."
elif ! grep -q '^lint: 0 finding(s)$' "$NAME_CASE_PROBE_STDOUT"; then
    echo "TypeLisp name-case capability probe returned an unexpected result:" >&2
    cat "$NAME_CASE_PROBE_STDERR" >&2
    cat "$NAME_CASE_PROBE_STDOUT" >&2
    exit 1
fi

count=$(wc -l < "$FILES" | tr -d ' ')
LINT_BATCH_SIZE=${TYPELISP_LINT_BATCH_SIZE-64}
case "$LINT_BATCH_SIZE" in
    '' | *[!0-9]*)
        echo "TYPELISP_LINT_BATCH_SIZE must be a positive integer" >&2
        exit 2 ;;
esac
if ! [ "$LINT_BATCH_SIZE" -gt 0 ] 2>/dev/null; then
    echo "TYPELISP_LINT_BATCH_SIZE must be a positive integer" >&2
    exit 2
fi
src_concat_count=$(awk '/^src\// { count++ } END { print count + 0 }' "$FILES")
if [ "$src_concat_count" -eq 0 ] && [ "$TL_LINT_SCOPED" -eq 0 ]; then
    echo "src deprecated-concat lint selected no tracked TypeLisp files" >&2
    exit 1
fi
echo "Linting TypeLisp sources for $count file(s) in batches of $LINT_BATCH_SIZE."

SRC_CORE_TLI=
SRC_CORE_TEST_TLI=
# The published seed can predate lint's TLI option. Fresh selfhost lint
# uses the checked interfaces when enough source files share their cost.
if [ "$src_concat_count" -ge 64 ] &&
    "$COMPILER" lint --help 2>&1 | grep -q -F -- '--extra-tli <file>'; then
    SRC_CORE_TLI="$WORKDIR/src_core.tli"
    SRC_CORE_TEST_TLI="$WORKDIR/src_core_test.tli"
fi
# Host-target interfaces cannot be used for a cross-target lint, so the
# baseline's second pass (TYPELISP_LINT_BASELINE_GENERATE=1) gets its own.
SRC_OTHER_TLI=
SRC_OTHER_TEST_TLI=

emit_src_core_tli() {
    _tli_output=$1
    shift
    ci_timing_run "$(basename "$_tli_output")" emit-tli \
        "$COMPILER" compile src/main.tl --emit-tli -o "$_tli_output" \
            --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" "$@"
}

# Keep lint processes bounded. The lint command checks each explicit source
# independently, so chunking preserves coverage while releasing compiler heap
# state between batches on memory-constrained CI hosts. Materialize the same
# ordered chunks so opt-in timing can attribute individual outliers. Split at
# src/ boundaries as well as the size bound: compiler sources receive the union
# of normal, deprecated-concat and redundant-begin rules in one parse/traversal,
# while the other source units retain their existing opt-in rule scope.
# Compiler importers outside src/ need the same import root and target as their builds.
LINT_CHUNK_DIR="$WORKDIR/chunks"
# Deterministic lint debt (docs/lint-baselines.md). A chunk whose files have no
# baseline rows keeps the all-findings --check contract. A chunk with debt
# checks against its own rows and fails on any new or unbaselineable finding.
# TYPELISP_LINT_BASELINE_GENERATE=1 regenerates the artifact from this source
# set instead of checking it.
. "$ROOT/scripts/lib-lint-baseline.sh"
LINT_BASELINE_GENERATE=${TYPELISP_LINT_BASELINE_GENERATE:-0}
case "$LINT_BASELINE_GENERATE" in
    0 | 1) ;;
    *)
        echo "invalid TYPELISP_LINT_BASELINE_GENERATE: $LINT_BASELINE_GENERATE (expected 0 or 1)" >&2
        exit 2
        ;;
esac
if [ "$LINT_BASELINE_GENERATE" -eq 1 ] && [ "$TL_LINT_SCOPED" -eq 1 ]; then
    echo "TYPELISP_LINT_BASELINE_GENERATE=1 needs the full source set" >&2
    exit 2
fi
rm -rf "$LINT_CHUNK_DIR"
mkdir -p "$LINT_CHUNK_DIR"
LINT_INLINE_TEST_FILES="$WORKDIR/inline-test-files.txt"
: > "$LINT_INLINE_TEST_FILES"
if [ -n "$SRC_CORE_TLI" ]; then
    # Lint enables test cfg when the parsed file declares an inline test.
    # Include any test token, even in comments or strings, so unusual
    # whitespace before or after a declaration head cannot miss the bundle.
    grep_status=0
    git grep -l -w -e test -- '*.tl' > "$LINT_INLINE_TEST_FILES" || grep_status=$?
    [ "$grep_status" -le 1 ] || exit "$grep_status"
fi
awk -v outdir="$LINT_CHUNK_DIR" -v size="$LINT_BATCH_SIZE" -v tli="$SRC_CORE_TLI" -v test_files="$GATE_STDLIB_TEST_CFG_FILES" '
    BEGIN {
        n = split(test_files, paths, " ")
        for (i = 1; i <= n; i++) test_cfg_files[paths[i]] = 1
    }
    FILENAME == ARGV[1] { inline_tests[$0] = 1; next }
    {
        source_rules = ($0 ~ /^src\//)
        stdlib_source = ($0 ~ /^stdlib\//)
        windows_compiler_consumer = ($0 == "tests/fixtures/archive_cancel_windows.tl")
        compiler_consumer = ($0 == "tools/build-stdlib-sysroot/main.tl" ||
                             $0 == "tools/compiler-dependency-boundary/boundary_core.tl" ||
                             $0 == "tools/linker-bench/driver.tl" ||
                             $0 == "tests/integration/compiler_arena_debug.tl" ||
                             windows_compiler_consumer)
        test_cfg = ($0 in test_cfg_files)
        test_tli = (!windows_compiler_consumer && tli != "" && (source_rules || compiler_consumer) &&
                    (test_cfg || $0 in inline_tests))
        # Keep test-interface batches narrow to bound the hydrated graph and
        # leave enough independent chunks to occupy the pool.
        chunk_size = (test_tli && size > 32 ? 32 : size)
        # These compiler integration tests load larger test-only dependency
        # graphs in addition to the compiler interfaces.
        large = (tli != "" && ($0 ~ /^src\/tests\/(backend_|compiler_(codegen_|copy_env_|ctfe_|driver_|package_|semantic_|spmd_))/ ||
                               $0 ~ /^src\/test_cli_core/))
        group = windows_compiler_consumer ? 4 : 2 * large + test_tli
        if (count[group] == 0 || count[group] == chunk_size || source_rules != previous_rules[group] ||
            stdlib_source != previous_stdlib[group] ||
            compiler_consumer != previous_consumer[group] || test_cfg != previous_test_cfg[group]) {
            if (count[group] != 0) close(paths_by_group[group])
            count[group] = 0
            paths_by_group[group] = sprintf("%s/lint.%04d.txt", outdir, ++chunk)
            path = paths_by_group[group]
            if (compiler_consumer) {
                print "" > (path ".compiler")
                close(path ".compiler")
            }
            if (stdlib_source) {
                print "" > (path ".stdlib")
                close(path ".stdlib")
            }
            if (windows_compiler_consumer) {
                print "" > (path ".windows")
                close(path ".windows")
            }
            if (large) {
                print "" > (path ".large")
                close(path ".large")
            }
            if (test_tli) {
                print "" > (path ".test-tli")
                close(path ".test-tli")
            }
        }
        print $0 >> paths_by_group[group]
        count[group]++
        previous_rules[group] = source_rules
        previous_stdlib[group] = stdlib_source
        previous_consumer[group] = compiler_consumer
        previous_test_cfg[group] = test_cfg
    }
' "$LINT_INLINE_TEST_FILES" "$FILES"

: > "$STDOUT"
: > "$STDERR"

LINT_POOL_DIR="$WORKDIR/pool"
LINT_POOL_QUEUE="$WORKDIR/pool.queue"
LINT_POOL_SRC_QUEUE="$WORKDIR/pool-src.queue"
LINT_POOL_LARGE_QUEUE="$WORKDIR/pool-large.queue"
LINT_POOL_TEST_QUEUE="$WORKDIR/pool-test.queue"
LINT_POOL_OTHER_QUEUE="$WORKDIR/pool-other.queue"
: > "$LINT_POOL_SRC_QUEUE"
: > "$LINT_POOL_LARGE_QUEUE"
: > "$LINT_POOL_TEST_QUEUE"
: > "$LINT_POOL_OTHER_QUEUE"

# Produce both compiler interfaces first. Within the dependent work,
# prioritize larger chunks while independent stdlib and fixture jobs fill
# spare capacity.
LINT_POOL_BUDGET_MIB=${TYPELISP_LINT_BUDGET_MIB:-$LINT_POOL_DEFAULT_BUDGET_MIB}
case "$LINT_POOL_BUDGET_MIB" in
    '' | *[!0-9]* | 0*)
        echo "TYPELISP_LINT_BUDGET_MIB must be a positive integer" >&2
        exit 2
        ;;
esac
LINT_SRC_CAP_MIB=1280
if [ "$LINT_SRC_CAP_MIB" -gt "$LINT_POOL_BUDGET_MIB" ]; then
    LINT_SRC_CAP_MIB=$LINT_POOL_BUDGET_MIB
fi
LINT_LARGE_CAP_MIB=1792
if [ "$LINT_LARGE_CAP_MIB" -gt "$LINT_POOL_BUDGET_MIB" ]; then
    LINT_LARGE_CAP_MIB=$LINT_POOL_BUDGET_MIB
fi
LINT_WINDOWS_CAP_MIB=2048
if [ "$LINT_WINDOWS_CAP_MIB" -gt "$LINT_POOL_BUDGET_MIB" ]; then
    LINT_WINDOWS_CAP_MIB=$LINT_POOL_BUDGET_MIB
fi
LINT_OTHER_CAP_MIB=512
if [ "$LINT_OTHER_CAP_MIB" -gt "$LINT_POOL_BUDGET_MIB" ]; then
    LINT_OTHER_CAP_MIB=$LINT_POOL_BUDGET_MIB
fi
LINT_TLI_NEED=-
: > "$LINT_POOL_QUEUE"
if [ -n "$SRC_CORE_TLI" ]; then
    LINT_TLI_NEED=compiler-interface
    # The two emits run sequentially. Ordinary compiler consumers can start
    # alongside the test emit when their reservations fit the pool.
    LINT_EMIT_CAP_MIB=3328
    if [ "$LINT_EMIT_CAP_MIB" -gt "$LINT_POOL_BUDGET_MIB" ]; then
        LINT_EMIT_CAP_MIB=$LINT_POOL_BUDGET_MIB
    fi
    printf '%s|%s\n' "$LINT_TLI_NEED" "$LINT_EMIT_CAP_MIB" >> "$LINT_POOL_QUEUE"
    printf 'compiler-interface-test|%s|%s\n' "$LINT_EMIT_CAP_MIB" "$LINT_TLI_NEED" >> "$LINT_POOL_QUEUE"
fi
LINT_TEST_TLI_NEED=compiler-interface-test
if [ -n "$SRC_CORE_TLI" ] && [ "$LINT_BASELINE_GENERATE" -eq 1 ]; then
    SRC_OTHER_TLI="$WORKDIR/src_other.tli"
    SRC_OTHER_TEST_TLI="$WORKDIR/src_other_test.tli"
    printf 'compiler-interface-other|%s|-\n' "$LINT_EMIT_CAP_MIB" >> "$LINT_POOL_QUEUE"
    printf 'compiler-interface-other-test|%s|compiler-interface-other\n' "$LINT_EMIT_CAP_MIB" >> "$LINT_POOL_QUEUE"
    LINT_TLI_NEED="$LINT_TLI_NEED,compiler-interface-other"
    LINT_TEST_TLI_NEED="$LINT_TEST_TLI_NEED,compiler-interface-other-test"
fi

lint_chunk_index=0
src_concat_chunk_index=0
for lint_chunk in "$LINT_CHUNK_DIR"/lint.*.txt; do
    [ -f "$lint_chunk" ] || continue
    lint_chunk_index=$((lint_chunk_index + 1))
    chunk_id=$(basename "$lint_chunk" .txt)
    chunk_is_src=0
    while IFS= read -r lint_source; do
        [ -n "$lint_source" ] || continue
        case "$lint_source" in
            src/*) chunk_is_src=1; break ;;
        esac
    done < "$lint_chunk"
    if [ -f "$lint_chunk.windows" ]; then
        # Source-only compiler consumers use the compiler reservation without a TLI dependency.
        printf '%s|%s\n' "$chunk_id" "$LINT_WINDOWS_CAP_MIB" >> "$LINT_POOL_SRC_QUEUE"
    elif [ "$chunk_is_src" -eq 1 ] ||
        { [ -f "$lint_chunk.compiler" ] && [ -n "$SRC_CORE_TLI" ]; }; then
        if [ "$chunk_is_src" -eq 1 ]; then
            src_concat_chunk_index=$((src_concat_chunk_index + 1))
        fi
        chunk_cap=$LINT_SRC_CAP_MIB
        chunk_queue=$LINT_POOL_SRC_QUEUE
        chunk_need=$LINT_TLI_NEED
        if [ -f "$lint_chunk.large" ]; then
            chunk_cap=$LINT_LARGE_CAP_MIB
            chunk_queue=$LINT_POOL_LARGE_QUEUE
        fi
        if [ -f "$lint_chunk.test-tli" ]; then
            chunk_cap=$LINT_LARGE_CAP_MIB
            chunk_queue=$LINT_POOL_TEST_QUEUE
            chunk_need=$LINT_TEST_TLI_NEED
        fi
        printf '%s|%s|%s\n' "$chunk_id" "$chunk_cap" "$chunk_need" >> "$chunk_queue"
    else
        printf '%s|%s\n' "$chunk_id" "$LINT_OTHER_CAP_MIB" >> "$LINT_POOL_OTHER_QUEUE"
    fi
done
# Start test consumers early so their larger dependency graphs drain alongside
# the ordinary compiler chunks.
LC_ALL=C sort -t '|' -k2,2nr -k1,1 "$LINT_POOL_TEST_QUEUE" >> "$LINT_POOL_QUEUE"
cat "$LINT_POOL_LARGE_QUEUE" "$LINT_POOL_SRC_QUEUE" >> "$LINT_POOL_QUEUE"
cat "$LINT_POOL_OTHER_QUEUE" >> "$LINT_POOL_QUEUE"

case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) LINT_OTHER_TARGET=linux ;;
    *) LINT_OTHER_TARGET=windows ;;
esac

# lint_target_flags TARGET: the target and cfg flags of a windows or linux lint.
lint_target_flags() {
    case "$1" in
        windows) echo --target windows-x86_64 --cfg windows --cfg target-windows --cfg os-windows ;;
        linux) echo --target linux-x86_64 --cfg linux --cfg unix --cfg target-linux --cfg os-linux ;;
    esac
}

# lint_chunk_pass TARGET BASELINE OUT ERR ARG...: lint one chunk for TARGET
# (host, windows or linux) in the current baseline mode.
lint_chunk_pass() {
    _pass_target=$1
    _pass_baseline=$2
    _pass_out=$3
    _pass_err=$4
    shift 4
    # Host-target interfaces cannot be used for a cross-target lint; only the
    # baseline's second pass has interfaces of its own target.
    _pass_tli=
    _pass_test_tli=
    case "$_pass_target" in
        windows | linux)
            if [ ! -f "$_lint_chunk.windows" ]; then
                _pass_tli=$SRC_OTHER_TLI
                _pass_test_tli=$SRC_OTHER_TEST_TLI
            fi
            # shellcheck disable=SC2046
            set -- $(lint_target_flags "$_pass_target") "$@"
            ;;
        *)
            _pass_tli=$SRC_CORE_TLI
            _pass_test_tli=$SRC_CORE_TEST_TLI
            ;;
    esac
    if [ -n "$_pass_tli" ] &&
        { [ "$_src_rules" -eq 1 ] || [ -f "$_lint_chunk.compiler" ]; }; then
        if [ -f "$_lint_chunk.test-tli" ]; then
            set -- --extra-tli "$_pass_test_tli" "$@"
        fi
        set -- --extra-tli "$_pass_tli" "$@"
    fi
    if [ "$LINT_BASELINE_GENERATE" -eq 1 ]; then
        set -- --generate-baseline "$_pass_baseline" --baseline-root . --baseline-package typelisp "$@"
    elif lint_baseline_select "$_lint_chunk" "$_pass_baseline"; then
        set -- --baseline "$_pass_baseline" --baseline-root . --baseline-package typelisp "$@"
    else
        set -- --check "$@"
    fi
    _pass_status=0
    ci_timing_run "$_chunk_id" lint \
        "$COMPILER" lint --format flat --redundant-function-name "$@" \
            > "$_pass_out" 2> "$_pass_err" || _pass_status=$?
    if [ "$_pass_status" -eq 0 ] && [ -f "$_pass_baseline" ] &&
        [ "$LINT_BASELINE_GENERATE" -eq 0 ]; then
        lint_baseline_clean "$_pass_out" || _pass_status=1
    fi
    return "$_pass_status"
}

bounded_pool_run_job() {
    _chunk_id=$1
    if [ "$_chunk_id" = compiler-interface ]; then
        . "$ROOT/scripts/lib-src-core-tli.sh"
        if src_core_tli_restore "$COMPILER" "$SRC_CORE_TLI" 2>/dev/null; then
            echo "Reusing build-invariance src_core.tli for lint."
            return 0
        fi
        emit_src_core_tli "$SRC_CORE_TLI"
        return "$?"
    fi
    if [ "$_chunk_id" = compiler-interface-test ]; then
        emit_src_core_tli "$SRC_CORE_TEST_TLI" --cfg test
        return "$?"
    fi
    if [ "$_chunk_id" = compiler-interface-other ]; then
        # shellcheck disable=SC2046
        emit_src_core_tli "$SRC_OTHER_TLI" $(lint_target_flags "$LINT_OTHER_TARGET")
        return "$?"
    fi
    if [ "$_chunk_id" = compiler-interface-other-test ]; then
        # shellcheck disable=SC2046
        emit_src_core_tli "$SRC_OTHER_TEST_TLI" $(lint_target_flags "$LINT_OTHER_TARGET") --cfg test
        return "$?"
    fi
    _lint_chunk="$LINT_CHUNK_DIR/$_chunk_id.txt"
    _chunk_out="$LINT_CHUNK_DIR/$_chunk_id.stdout"
    _chunk_err="$LINT_CHUNK_DIR/$_chunk_id.stderr"
    _chunk_status_file="$LINT_CHUNK_DIR/$_chunk_id.status"
    set --
    _src_rules=0
    _test_cfg=0
    while IFS= read -r _lint_source; do
        [ -n "$_lint_source" ] || continue
        set -- "$@" "$_lint_source"
        case "$_lint_source" in
            src/*) _src_rules=1 ;;
        esac
        if gate_stdlib_needs_test_cfg "$_lint_source"; then
            _test_cfg=1
        fi
    done < "$_lint_chunk"
    if [ "$_src_rules" -eq 1 ]; then
        set -- --deprecated-string-concat --redundant-begin --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" "$@"
    elif [ -f "$_lint_chunk.compiler" ]; then
        set -- --stdlib-root "$ROOT/src" "$@"
    elif [ -f "$_lint_chunk.stdlib" ]; then
        set -- --stdlib-root "$ROOT/stdlib" "$@"
    fi
    if [ "$NAME_CASE_CURRENT" -eq 1 ]; then
        set -- --name-case "$@"
    fi
    if [ "$_test_cfg" -eq 1 ]; then
        set -- --cfg test "$@"
    fi
    _chunk_baseline="$LINT_CHUNK_DIR/$_chunk_id.jsonl"
    _chunk_status=0
    if [ -f "$_lint_chunk.windows" ]; then
        lint_chunk_pass windows "$_chunk_baseline" "$_chunk_out" "$_chunk_err" "$@" || _chunk_status=$?
    else
        lint_chunk_pass host "$_chunk_baseline" "$_chunk_out" "$_chunk_err" "$@" || _chunk_status=$?
        # The baseline records the debt of both CI hosts: a second pass lints
        # the other target's cfg declarations and the artifacts are unioned.
        if [ "$LINT_BASELINE_GENERATE" -eq 1 ] && [ "$_chunk_status" -eq 0 ]; then
            lint_chunk_pass "$LINT_OTHER_TARGET" "$_chunk_baseline.other" \
                "$_chunk_out.other" "$_chunk_err.other" "$@" || _chunk_status=$?
            cat "$_chunk_err.other" >> "$_chunk_err"
            [ "$_chunk_status" -ne 0 ] ||
                lint_baseline_union "$_chunk_baseline" "$_chunk_baseline" "$_chunk_baseline.other" ||
                _chunk_status=1
            rm -f "$_chunk_baseline.other"
        fi
    fi
    printf '%s\n' "$_chunk_status" > "$_chunk_status_file"
    # Always return 0 so every chunk runs and all findings across the corpus are collected.
    return 0
}

bounded_pool_init "$LINT_POOL_DIR" "$LINT_POOL_BUDGET_MIB" "$LINT_POOL_QUEUE" || exit 1
bounded_pool_start "$LINT_POOL_DIR" "$LINT_WORKERS"
bounded_pool_join "$LINT_POOL_DIR" || exit 1

lint_status=0
LINT_BASELINE_NEW="$WORKDIR/baseline.new"
: > "$LINT_BASELINE_NEW"
for lint_chunk in "$LINT_CHUNK_DIR"/lint.*.txt; do
    [ -f "$lint_chunk" ] || continue
    chunk_id=$(basename "$lint_chunk" .txt)
    if [ -f "$LINT_CHUNK_DIR/$chunk_id.jsonl" ]; then
        # Baseline-mode output also prints matched debt; keep only its
        # unmatched rows (the diagnostics stay in the chunk stdout).
        grep -E '^(new|ambiguous-or-unbaselineable) ' "$LINT_CHUNK_DIR/$chunk_id.stdout" >> "$LINT_BASELINE_NEW" || true
    else
        [ ! -s "$LINT_CHUNK_DIR/$chunk_id.stdout" ] || cat "$LINT_CHUNK_DIR/$chunk_id.stdout" >> "$STDOUT"
    fi
    [ ! -s "$LINT_CHUNK_DIR/$chunk_id.stderr" ] || cat "$LINT_CHUNK_DIR/$chunk_id.stderr" >> "$STDERR"
    read -r chunk_status < "$LINT_CHUNK_DIR/$chunk_id.status"
    if [ "$chunk_status" -ne 0 ]; then
        [ "$lint_status" -ne 0 ] || lint_status=$chunk_status
    fi
done

if [ "$lint_status" -ne 0 ]; then
    if [ ! -s "$STDERR" ]; then
        : > "$ACTUAL"
        [ ! -s "$STDOUT" ] || awk '
            /^--- / { next }
            /^lint: [0-9][0-9]* finding\(s\)$/ { next }
            NF { print }
        ' "$STDOUT" | LC_ALL=C sort > "$ACTUAL"

        if [ -s "$ACTUAL" ] || [ -s "$LINT_BASELINE_NEW" ]; then
            echo "TypeLisp lint found finding(s):" >&2
            [ ! -s "$ACTUAL" ] || cat "$ACTUAL" >&2
            if [ -s "$LINT_BASELINE_NEW" ]; then
                echo "Finding(s) not covered by $LINT_BASELINE (diagnostics in $LINT_CHUNK_DIR/*.stdout):" >&2
                cat "$LINT_BASELINE_NEW" >&2
            fi
            echo "Fix or lint-allow new findings; regenerate the baseline (TYPELISP_LINT_BASELINE_GENERATE=1) only to record existing debt." >&2
            exit 1
        fi
    fi

    echo "TypeLisp lint failed for the batched source set:" >&2
    if [ -s "$STDERR" ]; then
        echo "stderr:" >&2
        sed 's/^/  /' "$STDERR" >&2 || true
    fi
    if [ -s "$STDOUT" ]; then
        echo "stdout:" >&2
        sed 's/^/  /' "$STDOUT" >&2 || true
    fi
    exit 1
fi

if [ "$LINT_BASELINE_GENERATE" -eq 1 ]; then
    # Each source belongs to one chunk, so a stable byte sort on the path
    # field restores the canonical artifact order.
    LINT_BASELINE_STAGED="$WORKDIR/baseline.jsonl"
    printf '%s\n' "$LINT_BASELINE_HEADER" > "$LINT_BASELINE_STAGED"
    for chunk_baseline in "$LINT_CHUNK_DIR"/lint.*.jsonl; do
        [ -f "$chunk_baseline" ] || continue
        tail -n +2 "$chunk_baseline"
    done | LC_ALL=C sort -s -t '"' -k4,4 >> "$LINT_BASELINE_STAGED"
    lint_baseline_write "$LINT_BASELINE_STAGED" "$LINT_BASELINE" || exit 1
    echo "TypeLisp lint baseline regenerated: $(($(wc -l < "$LINT_BASELINE_STAGED") - 1)) row(s) in $(find "$LINT_BASELINE" -type f -name '*.jsonl' | wc -l) shard(s) under $LINT_BASELINE."
    exit 0
fi
debt=$(cat "$LINT_CHUNK_DIR"/lint.*.stdout 2>/dev/null | grep -c '^matched-debt ' || true)
skipped=$(cat "$LINT_CHUNK_DIR"/lint.*.stdout 2>/dev/null | grep -c '^semantic-skipped ' || true)
echo "TypeLisp lint check passed for $count file(s); 0 new finding(s); $debt baselined finding(s); $skipped baseline-checked file(s) skipped semantic findings after a typecheck failure, as --check does."

if [ "$TL_LINT_SCOPED" -eq 1 ] && [ "$src_concat_count" -eq 0 ]; then
    exit 0
fi

# The source pass above includes the concat rule. Keep its independent negative
# control so a dropped opt-in flag cannot make a clean corpus falsely pass.
SRC_CONCAT_PROBE="$WORKDIR/src-concat-probe.tl"
SRC_CONCAT_PROBE_STDOUT="$WORKDIR/src-concat-probe.stdout"
SRC_CONCAT_PROBE_STDERR="$WORKDIR/src-concat-probe.stderr"

# Exercise the complete opt-in command so an accidentally dropped flag cannot
# turn the zero-finding source corpus into a false-green gate.
cat > "$SRC_CONCAT_PROBE" <<'EOF'
(define (main) : String
  (string.append "left" "right"))
EOF
set +e
"$COMPILER" lint \
    --format flat \
    --check \
    --deprecated-string-concat \
    --stdlib-root "$ROOT/stdlib" \
    "$SRC_CONCAT_PROBE" > "$SRC_CONCAT_PROBE_STDOUT" 2> "$SRC_CONCAT_PROBE_STDERR"
src_concat_probe_status=$?
set -e
if [ "$src_concat_probe_status" -eq 0 ]; then
    echo "src deprecated-concat lint regression: primitive probe unexpectedly passed" >&2
    exit 1
fi
if ! grep -F 'deprecated string concatenation primitive' \
    "$SRC_CONCAT_PROBE_STDOUT" >/dev/null 2>&1; then
    echo "src deprecated-concat lint regression returned the wrong diagnostic" >&2
    if [ -s "$SRC_CONCAT_PROBE_STDOUT" ]; then
        echo "stdout:" >&2
        sed 's/^/  /' "$SRC_CONCAT_PROBE_STDOUT" >&2
    fi
    if [ -s "$SRC_CONCAT_PROBE_STDERR" ]; then
        echo "stderr:" >&2
        sed 's/^/  /' "$SRC_CONCAT_PROBE_STDERR" >&2
    fi
    exit 1
fi

echo "TypeLisp src deprecated-concat lint passed for $src_concat_count file(s) in $src_concat_chunk_index batch(es); 0 finding(s); rejection probe passed."
