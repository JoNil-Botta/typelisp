#!/usr/bin/env sh
set -eu

# verify-spmd-simd.sh - scalar-vs-SIMD execution-comparison harness.
#
# Batches the execution corpus at O0/O1/O2 in scalar, SSE2, AVX2 and AVX-512.
# Every runnable row must match the O1 scalar exit status and leave stderr
# empty. Check staged diagnostics individually since compile --batch stops
# on the first failure. The assembly shapes and traps run in simd.d.
# The forced-SDE gate selects AVX-512 and reuses the ordinary O1 scalar
# receipts. O1 retains the original receipt names for cross-mode differential.
#
# Usage:
#   scripts/verify-spmd-simd.sh
#   TYPELISP_BIN=./target/stage0/typelisp scripts/verify-spmd-simd.sh
#

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-linux-entry.sh"

HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *)
        echo "spmd-simd verification is unsupported on this host" >&2
        exit 1
        ;;
esac

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
. "$ROOT/scripts/lib-ci-gate-runner.sh"
. "$ROOT/scripts/lib-ci-timing.sh"

SPMD_SIMD_DEFAULT_WORKERS=4
[ "$HOST_OS" != windows ] || SPMD_SIMD_DEFAULT_WORKERS=8
SPMD_SIMD_WORKERS=${TYPELISP_SPMD_SIMD_WORKERS:-$SPMD_SIMD_DEFAULT_WORKERS}
case "$SPMD_SIMD_WORKERS" in
    1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) ;;
    *)
        echo "invalid TYPELISP_SPMD_SIMD_WORKERS: $SPMD_SIMD_WORKERS (expected 1-8)" >&2
        exit 2
        ;;
esac

SPMD_STEP_SECONDS=${TYPELISP_SPMD_SIMD_STEP_SECONDS:-30}
SPMD_BATCH_SECONDS=${TYPELISP_SPMD_SIMD_BATCH_SECONDS:-120}
for limit in "$SPMD_STEP_SECONDS" "$SPMD_BATCH_SECONDS"; do
    case "$limit" in
        "" | 0* | *[!0-9]*) fail "SPMD time limits must be positive integer seconds" ;;
    esac
done
if [ "$HOST_OS" = linux ]; then
    RUNNER_WATCHDOG=$(command -v timeout) || fail "missing coreutils timeout"
    RUNNER_LD=$(command -v ld) || fail "missing linker: ld"
    TRIPLE=x86_64-unknown-linux-gnu
else
    . "$ROOT/scripts/lib-native-link.sh"
    native_link_detect_host
    configure_toolchain
    TRIPLE=x86_64-pc-windows-msvc
fi

# The CI bootstrap installs the matching sysroot beside the compiler. Use
# the same resolved root for the interface and archive, including overrides.
SYSROOT=${TYPELISP_SYSROOT:-}
if [ -z "$SYSROOT" ]; then
    SYSROOT=${COMPILER%/*}
    [ -f "$SYSROOT/lib/$TRIPLE/stdlib.tli" ] || SYSROOT=$(dirname -- "$SYSROOT")
fi
[ -s "$SYSROOT/lib/$TRIPLE/stdlib.tli" ] &&
    [ -s "$SYSROOT/lib/$TRIPLE/libstdlib.a" ] ||
    fail "missing prebuilt stdlib for $TRIPLE in $SYSROOT"
SYSROOT=$(CDPATH= cd -- "$SYSROOT" && pwd)
TYPELISP_SYSROOT=$SYSROOT
[ "$HOST_OS" != windows ] || TYPELISP_SYSROOT=$(cygpath -am "$SYSROOT")
export TYPELISP_SYSROOT
stdlib_archive_resolve_triple "$TRIPLE" "$COMPILER"

. "$ROOT/scripts/lib-simd-execution.sh"

spmd_short_tail_shape_fail() {
    echo "[spmd-simd] spmd_short_tail benchmark shape: $*" >&2
    exit 1
}

spmd_short_tail_typelisp_length() {
    sed -n '
        /^[[:space:]]*[(]define[[:space:]][[:space:]]*array-len[[:space:]]*:[[:space:]]*i64[[:space:]]*$/ {
            n
            s/^[[:space:]]*\([0-9][0-9]*\)[)][[:space:]]*$/\1/p
        }
    ' "$ROOT/benchmarks/spmd_short_tail/bench.tl"
}

spmd_short_tail_c_length() {
    sed -n 's/^#define ARRAY_LEN \([0-9][0-9]*\)$/\1/p' \
        "$ROOT/benchmarks/spmd_short_tail/baseline.c"
}

verify_spmd_short_tail_benchmark_shape() {
    _tl_len=$(spmd_short_tail_typelisp_length) ||
        spmd_short_tail_shape_fail "could not read the TypeLisp array-len literal"
    _c_len=$(spmd_short_tail_c_length) ||
        spmd_short_tail_shape_fail "could not read the C ARRAY_LEN literal"
    case "$_tl_len" in
        "" | *[!0-9]*)
            spmd_short_tail_shape_fail \
                "expected one literal TypeLisp array length, got '$_tl_len'"
            ;;
    esac
    case "$_c_len" in
        "" | *[!0-9]*)
            spmd_short_tail_shape_fail \
                "expected one literal C array length, got '$_c_len'"
            ;;
    esac
    [ "$_tl_len" = "$_c_len" ] ||
        spmd_short_tail_shape_fail \
            "paired lengths differ: TypeLisp=$_tl_len C=$_c_len"

    _avx2_tail=$((_tl_len % 4))
    _avx512_tail=$((_tl_len % 8))
    [ "$_avx2_tail" -ne 0 ] ||
        spmd_short_tail_shape_fail \
            "length $_tl_len executes zero i64 AVX2 tail lanes"
    [ "$_avx512_tail" -ne 0 ] ||
        spmd_short_tail_shape_fail \
            "length $_tl_len executes zero i64 AVX-512 tail lanes"

    echo "[spmd-simd] spmd_short_tail length $_tl_len: AVX2 tail $_avx2_tail lane(s), AVX-512 tail $_avx512_tail lane(s)"
}

verify_spmd_short_tail_benchmark_shape

WORKDIR=${TYPELISP_SPMD_SIMD_WORKDIR:-$ROOT/target/spmd-simd-verify}
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
WORKDIR=$(CDPATH= cd -- "$WORKDIR" && pwd)

spmd_mode_expected_compile_diagnostic() {
    _prog=$1
    _mode=$2
    case "$_prog:$_mode:$3" in
        tests/spmd/inline_helper_shadow_i64.tl:avx2:[012] | tests/spmd/inline_helper_shadow_i64.tl:avx512:[012] | \
            tests/spmd/c114_spmd_sqrt_shadow.tl:avx2:[012] | tests/spmd/c114_spmd_sqrt_shadow.tl:avx512:[012])
            expected_diag="lower: SPMD foreach does not match a SIMD lowering pattern for this backend mode; use scalar or a contiguous map/zip body with supported array and uniform operands"
            ;;
        tests/spmd/varying_match_enum_helper_reject.tl:avx2:[012] | tests/spmd/varying_match_enum_helper_reject.tl:avx512:[012])
            expected_diag="lower: SPMD masked if does not support a SIMD varying enum match source outside a contiguous array lane"
            ;;
        tests/spmd/private_helper_uniform_stack_f64_wide.tl:avx512:[012])
            expected_diag="backend: private AVX-512 SPMD call supports at most 8 varying value arguments"
            ;;
        tests/spmd/fixed_array_whole_use_keeps_array.tl:avx2:[012] | tests/spmd/fixed_array_whole_use_keeps_array.tl:avx512:[012])
            expected_diag="lower: SPMD foreach does not match a SIMD lowering pattern for this backend mode; use scalar or a contiguous map/zip body with supported array and uniform operands"
            ;;
        tests/spmd/masked_cast_*_reject.tl:avx2:[012] | tests/spmd/masked_cast_*_reject.tl:avx512:[012])
            # masked_cast_<source>_<destination>_reject.tl: masked conversions
            # reject at the cast until #7162 implements them (#7306).
            _row=${_prog#tests/spmd/masked_cast_}
            _row=${_row%_reject.tl}
            _backend=AVX2
            [ "$_mode" = avx2 ] || _backend=AVX-512
            expected_diag="lower: SPMD numeric conversion from ${_row%_*} to ${_row#*_} is unsupported in masked control context for $_backend backend; SIMD cross-lane conversion has no implemented strategy; use scalar backend"
            ;;
        *) expected_diag= ;;
    esac
}

spmd_mode_compile_only_reason() {
    _prog=$1
    _mode=$2
    case "$_prog:$_mode" in
        tests/integration/spmd_gather_read.tl:sse2 | benchmarks/ispc/perfbench_gathers/bench.tl:sse2)
            # Both fixtures compare (program-index) across a vectorized loop and
            # a GatherLoad loop; SSE2 intentionally falls back GatherLoad to
            # scalar (width 1) while plain (program-index) loops vectorize.
            printf '%s\n' "gather falls back to scalar in SSE2 while lane-id probes vectorize"
            ;;
        *) return 1 ;;
    esac
}

spmd_row_base() {
    case "$3" in
        1) stem="$1.$2" ;;
        *) stem="$1.$2.O$3" ;;
    esac
    base="$WORKDIR/$stem"
}

. "$ROOT/scripts/lib-manifest.sh"
CORPUS="$WORKDIR/corpus.txt"
manifest_concat_dir "$ROOT/tests/spmd/corpus.d" > "$WORKDIR/corpus.raw"
# Receipt paths must be unique on case-insensitive Windows filesystems.
LC_ALL=C awk '
    /^[[:space:]]*(#|$)/ {next}
    {
        tag = $0
        gsub(/[\/.]/, "_", tag)
        if ($0 !~ /^[A-Za-z0-9_\/.\-]+[.]tl$/ || seen[tolower(tag)]++) {
            print "invalid or duplicate SPMD corpus row: " $0 > "/dev/stderr"
            bad = 1
        }
        print $0 "|" tag
    }
    END {exit bad || !length(seen)}
' "$WORKDIR/corpus.raw" > "$CORPUS"
while IFS='|' read -r prog tag; do
    [ -f "$prog" ] || fail "spmd-simd: corpus program not found: $prog"
done < "$CORPUS"
corpus_count=$(wc -l < "$CORPUS" | tr -d ' ')

simd_execution_init
simd_execution_mode avx2 || :
SPMD_AVX2_ROUTE=$SIMDEX_MODE
simd_execution_mode avx512 || :
SPMD_AVX512_ROUTE=$SIMDEX_MODE

# Filtered cells compare against the ordinary run's O1 scalar receipts.
NATIVE_WORKDIR=${TYPELISP_SPMD_SIMD_NATIVE_ROOT:-$ROOT/target/spmd-simd-verify}
if [ -n "$SIMD_MODE_FILTER" ]; then
    [ -d "$NATIVE_WORKDIR" ] ||
        fail "spmd-simd: the ordinary run's workdir is missing: $NATIVE_WORKDIR"
    NATIVE_WORKDIR=$(CDPATH= cd -- "$NATIVE_WORKDIR" && pwd)
    [ "$NATIVE_WORKDIR" != "$WORKDIR" ] ||
        fail "spmd-simd: the filtered run's workdir must differ from the ordinary run's: $WORKDIR"
fi

# These paths cross into native tools via the plans and argv, so convert each
# root once rather than letting MSYS rewrite individual compiler/linker flags.
BATCH_OUTPUT_ROOT=$(ci_gate_runner_path "$WORKDIR")
RUNNER_COMPILER=$(ci_gate_runner_tool "$COMPILER")
RUNNER_ARCHIVE=$(ci_gate_runner_path "$STDLIB_ARCHIVE_PATH")
RUNNER_SDE=$(ci_gate_runner_tool "$SIMDEX_SDE_BIN")
RUNNER_MANIFEST=$(ci_gate_runner_manifest "$WORKDIR/manifest") || fail "cannot write the default manifest"
RUNNER_COFF_PLANS=
RUNNER_AWK=
RUNNER_COFF_VALIDATOR=
if [ "$HOST_OS" = windows ]; then
    RUNNER_COFF_PLANS="$BATCH_OUTPUT_ROOT/coff-plans"
    RUNNER_AWK=$(ci_gate_runner_tool "$(command -v awk)")
    RUNNER_COFF_VALIDATOR=$(ci_gate_runner_path "$ROOT/scripts/validate-windows-coff-plan.awk")
    : > "$WORKDIR/coff-plans"
    RUNNER_LD=$(ci_gate_runner_tool "$TYPELISP_WINDOWS_LINK_POSIX")
    RUNNER_WATCHDOG=
fi

: > "$WORKDIR/cells"
: > "$WORKDIR/rows"
: > "$WORKDIR/pool.queue"
cell=0
for opt in 1 0 2; do
    for mode in scalar sse2 avx2 avx512; do
        simd_mode_selected "$mode" || continue
        case "$mode" in
            avx2) mode_route=$SPMD_AVX2_ROUTE ;;
            avx512) mode_route=$SPMD_AVX512_ROUTE ;;
            *) mode_route=native ;;
        esac
        job="$mode-$opt"
        job_dir="$WORKDIR/jobs/$job"
        native_job="$BATCH_OUTPUT_ROOT/jobs/$job"
        mkdir -p "$job_dir"
        printf '%s|%s|%s\n' "$mode" "$opt" "$native_job" >> "$WORKDIR/cells"
        printf '%s|1\n' "$job" >> "$WORKDIR/pool.queue"
        : > "$job_dir/batch.list"
        : > "$job_dir/rows"
        while IFS='|' read -r prog tag; do
            spmd_row_base "$tag" "$mode" "$opt"
            spmd_mode_expected_compile_diagnostic "$prog" "$mode" "$opt"
            native_base="$BATCH_OUTPUT_ROOT/$stem"
            route=$mode_route
            if [ -z "$expected_diag" ]; then
                if [ "$HOST_OS" = windows ]; then
                    printf '%s|%s.obj|%s.s\n' "$prog" "$native_base" "$native_base" >> "$job_dir/batch.list"
                else
                    printf '%s|%s.s\n' "$prog" "$native_base" >> "$job_dir/batch.list"
                fi
                if spmd_mode_compile_only_reason "$prog" "$mode" >/dev/null; then
                    route=compile-only
                fi
            fi
            printf '%s|%s|%s|%s|%s\n' "$prog" "$native_base" "$expected_diag" "$route" "$cell" >> "$WORKDIR/rows"
            printf '%s|%s|%s\n' "$prog" "$base" "$route" >> "$job_dir/rows"
        done < "$CORPUS"
        if [ "$HOST_OS" = windows ] && [ -s "$job_dir/batch.list" ]; then
            printf '%s/batch.list|%s/batch.plan|%s\n' "$native_job" "$native_job" "$job" >> "$WORKDIR/coff-plans"
        fi
        cell=$((cell + 1))
    done
done
[ "$cell" -gt 0 ] || fail "spmd-simd: TYPELISP_SIMD_MODE_FILTER=$SIMD_MODE_FILTER selected no corpus mode"

echo "[spmd-simd] running $corpus_count corpus program(s) per matrix cell with $SPMD_SIMD_WORKERS worker(s)"
ci_timing_run native-runner build ci_gate_runner_build || fail "spmd-simd: cannot build native gate runner"
if [ "$HOST_OS" = linux ]; then
    sh scripts/verify-ci-gate-runner-entry.sh "$CI_GATE_RUNNER" "$WORKDIR/entry-probe" spmd "$RUNNER_WATCHDOG"
fi
run_spmd_shapes() {
    ci_timing_run native-runner shapes env TYPELISP_BIN="$COMPILER" \
        TYPELISP_CODEGEN_CASES_SHARE_FRAGMENTS=1 CODEGEN_CASES_WORKDIR="$WORKDIR/cases" \
        sh "$ROOT/scripts/verify-codegen-cases.sh" tests/spmd/simd.d
}

# These assertions use their own workdir ($WORKDIR/cases) and producer cache.
# Let the independent queues overlap on both Linux and Windows when the matrix
# is configured for multiple workers.
shape_pid=
shape_status=0
if [ "$SPMD_SIMD_WORKERS" -gt 1 ]; then
    run_spmd_shapes > "$WORKDIR/shapes.log" 2>&1 &
    shape_pid=$!
fi
pool_status=0
ci_timing_run native-runner matrix env MSYS2_ARG_CONV_EXCL='*' "$CI_GATE_RUNNER" spmd \
    "$BATCH_OUTPUT_ROOT/cells" "$BATCH_OUTPUT_ROOT/rows" "$RUNNER_COMPILER" "$TYPELISP_SYSROOT" \
    "$SPMD_SIMD_WORKERS" "$SPMD_BATCH_SECONDS" "$SPMD_STEP_SECONDS" \
    "$RUNNER_COMPILER" "$RUNNER_LD" "$RUNNER_ARCHIVE" "${NL_WINDOWS_STACK_RESERVE:-268435456}" \
    "$RUNNER_MANIFEST" "$RUNNER_SDE" "$RUNNER_WATCHDOG" \
    "$RUNNER_COFF_PLANS" "$RUNNER_AWK" "$RUNNER_COFF_VALIDATOR" ||
    pool_status=$?

if [ -n "$shape_pid" ]; then
    wait "$shape_pid" || shape_status=$?
    cat "$WORKDIR/shapes.log"
else
    run_spmd_shapes || shape_status=$?
fi

POOL_QUEUE="$WORKDIR/pool.queue"
FAILURES="$WORKDIR/failures.txt"
: > "$FAILURES"
if [ "$shape_status" -ne 0 ]; then
    echo "tests/spmd/simd.d" >> "$FAILURES"
fi
: > "$WORKDIR/counts.tsv"
while IFS='|' read -r job unused; do
    job_dir="$WORKDIR/jobs/$job"
    mode=${job%-*}
    opt=${job##*-}
    runs=0 diagnostics=0 compile_only=0 invocations=0
    [ ! -f "$job_dir/batch.status" ] || invocations=1
    while IFS='|' read -r prog base route; do
        if [ -f "$base.compile.status" ]; then
            invocations=$((invocations + 1))
        fi
        result=
        if [ -s "$base.result" ]; then
            IFS= read -r result < "$base.result"
        fi
        case "$result" in
            run)
                if [ ! -s "$base.exit" ] || [ ! -s "$base.execution" ]; then
                    printf '%s O%s %s (missing runtime receipt)\n' "$mode" "$opt" "$prog" >> "$FAILURES"
                    continue
                fi
                IFS= read -r code < "$base.exit"
                IFS= read -r observed_route < "$base.execution"
                [ "$observed_route" = "$route" ] || fail "spmd-simd: invalid execution route for $prog"
                echo "[spmd-simd] $prog $mode O$opt -> $code"
                runs=$((runs + 1))
                if [ "$mode" = avx512 ]; then
                    case "$route" in
                        native) SIMDEX_NATIVE=$((SIMDEX_NATIVE + 1)) ;;
                        sde) SIMDEX_EMULATED=$((SIMDEX_EMULATED + 1)) ;;
                    esac
                    echo "[simd-execution] $prog O$opt isa=$mode execution=$route${SIMDEX_SDE_BIN:+ sde-version=10.13.1}"
                fi
                ;;
            diagnostic)
                echo "[spmd-simd] $prog $mode O$opt -> expected diagnostic OK"
                diagnostics=$((diagnostics + 1))
                ;;
            compile-only)
                compile_only=$((compile_only + 1))
                case "$route" in
                    compile-only)
                        spmd_mode_compile_only_reason "$prog" "$mode" > "$job_dir/compile-only.reason"
                        IFS= read -r reason < "$job_dir/compile-only.reason"
                        ;;
                    unavailable)
                        reason="$mode unavailable on $HOST_OS"
                        if [ "$mode" = avx512 ]; then
                            SIMDEX_SKIPPED=$((SIMDEX_SKIPPED + 1))
                            echo "[simd-execution] $prog O$opt isa=$mode execution=unavailable"
                        fi
                        ;;
                    *) fail "spmd-simd: invalid compile-only route for $prog" ;;
                esac
                echo "[spmd-simd] $prog $mode O$opt -> compiled only ($reason)"
                ;;
            *)
                printf '%s O%s %s (no successful native receipt)\n' "$mode" "$opt" "$prog" >> "$FAILURES"
                ;;
        esac
    done < "$job_dir/rows"
    accounted=$((runs + diagnostics + compile_only))
    echo "[spmd-simd] $job rows=$corpus_count ran=$runs diagnostics=$diagnostics compile-only=$compile_only failed=$((corpus_count - accounted)) compiler-invocations=$invocations"
    printf '%s\t%s\n' "$job" "$invocations" >> "$WORKDIR/counts.tsv"
    if [ "$accounted" -ne "$corpus_count" ]; then
        printf '%s (accounted for %s of %s rows)\n' "$job" "$accounted" "$corpus_count" >> "$FAILURES"
    fi
done < "$POOL_QUEUE"

# Scalar O1 is the default-level reference for every mode and level.
if simd_mode_selected scalar; then
    NATIVE_WORKDIR=$WORKDIR
fi
while IFS='|' read -r prog tag; do
    reference="$NATIVE_WORKDIR/$tag.scalar"
    scalar_code=
    if [ -s "$reference.exit" ] && [ -f "$reference.err" ] && [ ! -s "$reference.err" ]; then
        IFS= read -r scalar_code < "$reference.exit"
    fi
    case "$scalar_code" in
        "" | *[!0-9]*)
            printf '%s (missing or invalid O1 scalar reference)\n' "$prog" >> "$FAILURES"
            continue
            ;;
    esac
    while IFS='|' read -r job unused; do
        mode=${job%-*}
        opt=${job##*-}
        spmd_row_base "$tag" "$mode" "$opt"
        [ -f "$base.exit" ] || continue
        IFS= read -r mode_code < "$base.exit"
        case "$mode_code" in
            "" | *[!0-9]*) fail "spmd-simd: invalid runtime status for $prog $mode O$opt" ;;
        esac
        if [ "$mode_code" != "$scalar_code" ]; then
            printf '%s %s O%s (exit %s vs O1 scalar %s)\n' \
                "$prog" "$mode" "$opt" "$mode_code" "$scalar_code" >> "$FAILURES"
        fi
    done < "$POOL_QUEUE"
done < "$CORPUS"


simd_execution_summary spmd-simd
if [ "$pool_status" -ne 0 ] || [ -s "$FAILURES" ]; then
    echo "spmd-simd verification FAILED:" >&2
    sed 's/^/  /' "$FAILURES" >&2
    exit 1
fi
echo "spmd-simd verification passed (host=$HOST_OS, native-isas='$(printf '%s' "$SIMDEX_NATIVE_ISAS" | tr '\n' ' ')')"
