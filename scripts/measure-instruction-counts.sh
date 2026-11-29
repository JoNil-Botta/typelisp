#!/usr/bin/env sh
set -eu

# measure-instruction-counts.sh - local Linux cachegrind instruction counts.
#
# This is a repeatable measurement harness, not a CI gate. It measures the full
# process under valgrind/cachegrind and records the `Ir` event (executed
# instructions) for TypeLisp benchmark binaries, their clang -O2 C baselines,
# and for a compiler self-compile command. Benchmark measurements also require
# exact stdout, stderr, and exit-status parity across implementations and runs.
# TypeLisp benchmark rows reproduce
# across supported WSL/Linux and CI hosts. The full-process self_compile
# absolute count is environment-specific; compare two trees back to back on one
# host and use their delta. C baselines start Cachegrind instrumentation at the
# C `main` boundary through benchmarks/cachegrind-region.c, excluding the
# dynamically linked PIE startup path whose exact count varies across supported
# local/CI loader environments.
#
# The self_compile metric measures an opt2-built stage2 compiling src/main.tl,
# matching the linux-self-compile-measurement CI gate (scripts/self-compile.sh,
# self_compile/compile_cli_opt1). When no compiler is given explicitly, the
# harness builds that stage2 from the seed (seed -> stage1 -> stage2, opt2) so a
# standalone run measures the same register-allocated compiler CI does rather
# than the older seed. Pass a compiler explicitly (positional arg or
# TYPELISP_BIN) to measure it as-is, or set TYPELISP_IR_SELF_STAGE2=0 to measure
# the raw seed.
#
# Cachegrind runs with VEX guest chasing disabled (--vex-guest-chase=no). With
# chasing on, VEX extends a superblock through unconditional jumps and the Ir
# attributed to a block is charged even when a conditional exit inside the
# chased superblock is taken, so the count includes instructions that never
# executed; the size of the error depends on branch layout (callgrind and
# exp-bbv agree with the chase-free figures).
# Without chasing every superblock ends at a branch and Ir is the number of
# instructions the process actually retired, which is what this metric is for.
#
# The `--c-scalar` mode (env TYPELISP_IR_MEASURE_C_SCALAR=1) additionally
# builds each C baseline with clang vectorization disabled
# (-fno-vectorize -fno-slp-vectorize) and measures it as
# `benchmark/c-scalar/<name>`, a scalar-fair comparison point alongside the
# auto-vectorized clang -O2 baseline. It remains opt-in for ad-hoc measurement;
# check-instruction-counts.sh enables it for the per-PR scalar gate.
#
# The `--c-fma` mode (opt-in, informational, never enabled by CI or
# check-instruction-counts.sh) additionally builds each C baseline with
# `clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast` and measures it as
# `benchmark/c-fma/<name>`, checking exit status and stderr parity against
# TypeLisp (allowing FP-rounding stdout differences vs TypeLisp while keeping
# self-parity across `c-fma`'s own Cachegrind and `--cycles` runs) and keeping
# `c-fma` out of `c-provenance.json`.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

RUNS=${TYPELISP_IR_RUNS:-3}
JOBS=${TYPELISP_IR_JOBS:-1}
CYCLES=0
CYCLE_RUNS=5
FILTER=${TYPELISP_IR_FILTER:-}
CASES=${TYPELISP_IR_CASES:-}
WORKDIR=${TYPELISP_IR_OUT:-target/instruction-counts}
OPT_LEVEL=${TYPELISP_IR_OPT_LEVEL:-1}
# Benchmark binaries are built at opt-level 2 so the TypeLisp/C comparison is
# release-vs-release (clang -O2). This is independent of OPT_LEVEL, which only
# selects the self-compile throughput metric's optimizer level.
BENCH_OPT_LEVEL=${TYPELISP_IR_BENCH_OPT_LEVEL:-2}
C_OPT=-O2
C_SCALAR=${TYPELISP_IR_MEASURE_C_SCALAR:-0}
C_FMA=0
MEASURE_BENCHMARKS=1
MEASURE_SELF_COMPILE=1
SELF_TEST=0
C_REGION_MAIN=typelisp_instruction_count_benchmark_main
C_REGION_WRAPPER="$ROOT/benchmarks/cachegrind-region.c"
C_REGION_SELF_TEST="$ROOT/benchmarks/cachegrind-region-self-test.c"

usage() {
    cat <<'EOF'
usage: scripts/measure-instruction-counts.sh [options] [typelisp-seed]

Options:
  --runs N              Repeated cachegrind runs per case (default: 3)
  --jobs N              Parallel benchmark worker count (default: 1)
  --cycles              Also measure whole-process perf stat user hardware
                        counters (cycles, instructions, branches, misses)
  --cycle-runs N        Native samples per binary with --cycles (default: 5)
  --filter TEXT         Run benchmark names containing TEXT
  --cases LIST          Run exact comma-separated benchmark names
  --output DIR          Output root (default: target/instruction-counts)
  --opt-level N         Self-compile opt level 0, 1, or 2 (default: 1)
                        (benchmark binaries always build at opt-level 2)
  --benchmarks-only     Measure benchmark binaries only
  --self-compile-only   Measure compiler self-compile only
  --skip-benchmarks     Do not measure benchmark binaries
  --skip-self-compile   Do not measure compiler self-compile
  --c-scalar            Also build each C baseline with clang vectorization
                        disabled (-fno-vectorize -fno-slp-vectorize) and
                        measure it as benchmark/c-scalar/<name> (opt-in)
  --c-fma               Also build each C baseline with AVX2+FMA contraction
                        (-mavx2 -mfma -mno-avx512f -ffp-contract=fast) and
                        measure it as benchmark/c-fma/<name> (opt-in,
                        informational; excluded from c-provenance.json)
  --self-test           Verify the C measured region, observable-output parity,
                        and ratio reports; does not require a TypeLisp compiler
  -h, --help            Show this help

Environment:
  TYPELISP_BIN          Seed compiler when no argument is given
  TYPELISP_IR_RUNS      Default --runs
  TYPELISP_IR_FILTER    Default --filter
  TYPELISP_IR_CASES     Default --cases
  TYPELISP_IR_OUT       Default --output
  TYPELISP_IR_OPT_LEVEL Default --opt-level (self-compile only)
  TYPELISP_IR_BENCH_OPT_LEVEL
                        Benchmark binary opt level (default: 2)
  TYPELISP_IR_MEASURE_C_SCALAR
                        Default --c-scalar (0 or 1; also measure a scalar,
                        vectorization-disabled C baseline)
EOF
}

SEED_ARG=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --runs)
            [ "$#" -ge 2 ] || {
                echo "missing value for --runs" >&2
                exit 2
            }
            RUNS=$2
            shift 2
            ;;
        --jobs)
            [ "$#" -ge 2 ] || {
                echo "missing value for --jobs" >&2
                exit 2
            }
            JOBS=$2
            shift 2
            ;;
        --cycles)
            CYCLES=1
            shift
            ;;
        --cycle-runs)
            [ "$#" -ge 2 ] || { echo "missing value for --cycle-runs" >&2; exit 2; }
            CYCLE_RUNS=$2
            shift 2
            ;;
        --filter)
            [ "$#" -ge 2 ] || {
                echo "missing value for --filter" >&2
                exit 2
            }
            FILTER=$2
            shift 2
            ;;
        --cases)
            [ "$#" -ge 2 ] || {
                echo "missing value for --cases" >&2
                exit 2
            }
            CASES=$2
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] || {
                echo "missing value for --output" >&2
                exit 2
            }
            WORKDIR=$2
            shift 2
            ;;
        --opt-level)
            [ "$#" -ge 2 ] || {
                echo "missing value for --opt-level" >&2
                exit 2
            }
            OPT_LEVEL=$2
            shift 2
            ;;
        --benchmarks-only)
            MEASURE_BENCHMARKS=1
            MEASURE_SELF_COMPILE=0
            shift
            ;;
        --self-compile-only)
            MEASURE_BENCHMARKS=0
            MEASURE_SELF_COMPILE=1
            shift
            ;;
        --skip-benchmarks)
            MEASURE_BENCHMARKS=0
            shift
            ;;
        --skip-self-compile)
            MEASURE_SELF_COMPILE=0
            shift
            ;;
        --c-scalar)
            C_SCALAR=1
            shift
            ;;
        --c-fma)
            C_FMA=1
            shift
            ;;
        --self-test)
            SELF_TEST=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            echo "unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [ -n "$SEED_ARG" ]; then
                echo "only one typelisp seed may be provided" >&2
                exit 2
            fi
            SEED_ARG=$1
            shift
            ;;
    esac
done

case "$RUNS" in
    "" | *[!0-9]* | 0)
        echo "--runs must be a positive integer: $RUNS" >&2
        exit 2
        ;;
esac

case "$JOBS" in
    "" | *[!0-9]* | 0)
        echo "--jobs must be a positive integer: $JOBS" >&2
        exit 2
        ;;
esac

if [ "$CYCLES" -eq 1 ] && [ "$JOBS" -gt 1 ]; then
    echo "[ir-count] note: --cycles disables parallel workers; running with --jobs 1" >&2
    JOBS=1
fi

case "$OPT_LEVEL" in
    0 | 1 | 2) ;;
    *)
        echo "--opt-level must be 0, 1, or 2: $OPT_LEVEL" >&2
        exit 2
        ;;
esac

case "$CASES" in
    *[!A-Za-z0-9_.,-]*)
        echo "--cases may only contain comma-separated benchmark names: $CASES" >&2
        exit 2
        ;;
esac

case "$C_SCALAR" in
    0 | 1) ;;
    *)
        echo "TYPELISP_IR_MEASURE_C_SCALAR must be 0 or 1: $C_SCALAR" >&2
        exit 2
        ;;
esac

if [ "$SELF_TEST" -eq 0 ] && [ "$MEASURE_BENCHMARKS" -eq 0 ] && [ "$MEASURE_SELF_COMPILE" -eq 0 ]; then
    echo "nothing to measure: both benchmark and self-compile modes are disabled" >&2
    exit 2
fi

GATE_FAIL_PREFIX='[ir-count] '
. "$ROOT/scripts/lib-gate.sh"
. "$ROOT/scripts/lib-benchmark.sh"

case "$(uname -s)" in
    Linux*) ;;
    *)
        echo "instruction-count harness is Linux-only (requires valgrind/cachegrind)"
        exit 0
        ;;
esac

. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
configure_toolchain

for tool in valgrind awk tr sed basename dirname cmp realpath; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "missing tool: $tool" >&2
        exit 1
    }
done
VALGRIND=$(command -v valgrind)
if [ "$MEASURE_BENCHMARKS" -eq 1 ] || [ "$SELF_TEST" -eq 1 ]; then
    # self_compile fallbacks overlay only the two SC_PROCEDURE_FILES onto an
    # older checkout. Its measurement must not load C-only files or tools.
    . "$ROOT/scripts/lib-c-provenance.sh"
    for tool in clang jq sha256sum ldd; do
        command -v "$tool" >/dev/null 2>&1 || fail "missing C baseline tool: $tool"
    done
    [ -f "$C_REGION_WRAPPER" ] || fail "missing C measured-region wrapper: $C_REGION_WRAPPER"
fi

# SELF_STAGE2 (default on) builds an opt2 stage2 from the seed so a standalone
# run measures the same register-allocated self-hosted compiler as the CI
# instruction-count gate (check-instruction-counts.sh passes its bootstrap
# stage2 in explicitly). An explicit compiler -- a positional seed (CI passes
# its prebuilt stage2 here) or TYPELISP_BIN -- is measured as given. Set
# TYPELISP_IR_SELF_STAGE2=0 to measure the raw seed instead (faster, but does
# not reflect the metric CI ratchets).
SELF_STAGE2=${TYPELISP_IR_SELF_STAGE2:-1}
BUILD_STAGE2_FROM_SEED=0
if [ "$SELF_TEST" -eq 1 ]; then
    [ -z "$SEED_ARG" ] || fail "--self-test does not accept a TypeLisp compiler"
    COMPILER=/bin/true
else
    bench_compiler "$SEED_ARG"
    if [ -z "$SEED_ARG" ] && [ -z "${TYPELISP_BIN:-}" ] && [ "$SELF_STAGE2" = 1 ]; then
        BUILD_STAGE2_FROM_SEED=1
    fi
fi

if [ "$SELF_TEST" -eq 0 ] &&
    [ "$MEASURE_SELF_COMPILE" -eq 1 ] &&
    [ "${GITHUB_ACTIONS:-}" != true ]; then
    echo "[ir-count] note: local self_compile absolute counts are environment-specific" >&2
    echo "[ir-count] measure base and branch back to back on this host and compare their delta" >&2
    echo "[ir-count] the checked absolute baseline is owned by Linux CI; see perf/README.md" >&2
fi

case "$(realpath -m -- "$WORKDIR")" in
    "$(realpath -m -- "$ROOT")/target/"*) ;;
    *) fail "--output must be inside this checkout's target/ scratch root: $WORKDIR" ;;
esac
rm -rf -- "${WORKDIR:?}"
mkdir -p "$WORKDIR/bin" "$WORKDIR/logs"

if [ "$BUILD_STAGE2_FROM_SEED" -eq 1 ]; then
    echo "[ir-count] building opt2 stage2 from seed to match the CI self-compile metric" >&2
    echo "[ir-count]   (set TYPELISP_IR_SELF_STAGE2=0 to measure the raw seed instead)" >&2
    build_selfhost_stage2 "$ROOT" "$COMPILER" "$WORKDIR/stage2-compiler" || exit 1
    COMPILER=$(selfhost_stage2_path "$WORKDIR/stage2-compiler")
    [ -x "$COMPILER" ] || {
        echo "stage2 compiler not executable after build: $COMPILER" >&2
        exit 1
    }
fi
RUNS_TSV="$WORKDIR/runs.tsv"
SUMMARY_TSV="$WORKDIR/summary.tsv"
RATIOS_TSV="$WORKDIR/ratios.tsv"
printf 'kind\tname\trun\tir_count\texit_status\n' > "$RUNS_TSV"
printf 'kind\tname\tir_count\tmin_ir\tmax_ir\truns\tstable\n' > "$SUMMARY_TSV"

observable_outputs_match() {
    _oom_left_status=$1
    _oom_left_stdout=$2
    _oom_left_stderr=$3
    _oom_right_status=$4
    _oom_right_stdout=$5
    _oom_right_stderr=$6

    [ "$_oom_left_status" = "$_oom_right_status" ] &&
        cmp -s "$_oom_left_stdout" "$_oom_right_stdout" &&
        cmp -s "$_oom_left_stderr" "$_oom_right_stderr"
}

assert_observable_outputs_match() {
    _aoom_label=$1
    shift
    if observable_outputs_match "$@"; then
        return 0
    fi

    echo "[ir-count] observable output differs: $_aoom_label" >&2
    echo "[ir-count] left:  status=$1 stdout=$2 stderr=$3" >&2
    echo "[ir-count] right: status=$4 stdout=$5 stderr=$6" >&2
    if command -v diff >/dev/null 2>&1; then
        diff -u "$2" "$5" >&2 || true
        diff -u "$3" "$6" >&2 || true
    fi
    exit 1
}

status_and_stderr_match() {
    _ssm_left_status=$1
    _ssm_left_stderr=$2
    _ssm_right_status=$3
    _ssm_right_stderr=$4

    [ "$_ssm_left_status" = "$_ssm_right_status" ] &&
        cmp -s "$_ssm_left_stderr" "$_ssm_right_stderr"
}

assert_status_and_stderr_match() {
    _assm_label=$1
    shift
    if status_and_stderr_match "$@"; then
        return 0
    fi

    echo "[ir-count] exit status or stderr differs: $_assm_label" >&2
    echo "[ir-count] left:  status=$1 stderr=$2" >&2
    echo "[ir-count] right: status=$3 stderr=$4" >&2
    if command -v diff >/dev/null 2>&1; then
        diff -u "$2" "$4" >&2 || true
    fi
    exit 1
}

run_cachegrind() {
    kind=$1
    name=$2
    run=$3
    instr_at_start=$4
    shift 4
    safe="$WORKDIR/logs/$(bench_safe_name "$kind-$name-$run")"
    bench_cachegrind "$kind/$name run $run" "$safe.cachegrind.out" "$safe.stdout" "$safe.stderr" \
        env -i LC_ALL=C "$VALGRIND" \
        --quiet --tool=cachegrind --instr-at-start="$instr_at_start" \
        --vex-guest-chase=no \
        --cachegrind-out-file="$safe.cachegrind.out" \
        "$@"
    printf '%s\t%s\t%s\t%s\t%s\n' "$kind" "$name" "$run" "$BENCH_IR" "$BENCH_STATUS" >> "$RUNS_TSV"
}

measure_repeated() {
    kind=$1
    name=$2
    require_zero=$3
    instr_at_start=$4
    shift 4

    first=
    min=
    max=
    first_status=
    first_stdout=
    first_stderr=
    status_stable=1
    run=1
    while [ "$run" -le "$RUNS" ]; do
        echo "[ir-count] $kind/$name run $run"
        run_cachegrind "$kind" "$name" "$run" "$instr_at_start" "$@"
        current_stdout="$safe.stdout"
        current_stderr="$safe.stderr"
        if [ "$require_zero" -eq 1 ] && [ "$BENCH_STATUS" -ne 0 ]; then
            bench_show_logs "$current_stdout" "$current_stderr"
            fail "$kind/$name run $run exited $BENCH_STATUS"
        fi
        if [ -z "$first" ]; then
            first=$BENCH_IR
            min=$BENCH_IR
            max=$BENCH_IR
            first_status=$BENCH_STATUS
            first_stdout=$current_stdout
            first_stderr=$current_stderr
        else
            assert_observable_outputs_match \
                "$kind/$name run 1 vs run $run" \
                "$first_status" "$first_stdout" "$first_stderr" \
                "$BENCH_STATUS" "$current_stdout" "$current_stderr"
            if [ "$BENCH_IR" -lt "$min" ]; then min=$BENCH_IR; fi
            if [ "$BENCH_IR" -gt "$max" ]; then max=$BENCH_IR; fi
            if [ "$BENCH_STATUS" != "$first_status" ]; then status_stable=0; fi
        fi
        run=$((run + 1))
    done

    stable=0
    if [ "$min" = "$max" ]; then
        stable=1
    fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$name" "$first" "$min" "$max" "$RUNS" "$stable" >> "$SUMMARY_TSV"
    if [ "$stable" -ne 1 ]; then
        fail "$kind/$name Ir was not stable across $RUNS runs: min=$min max=$max"
    fi
    if [ "$status_stable" -ne 1 ]; then
        fail "$kind/$name exit status was not stable across $RUNS runs"
    fi
    LAST_SUMMARY_STATUS=$first_status
    LAST_SUMMARY_STDOUT=$first_stdout
    LAST_SUMMARY_STDERR=$first_stderr
}

build_c_region_self_test() {
    _crst_label=$2
    bin="$WORKDIR/bin/c-region-$2"
    set -- clang "$C_OPT" \
        "-DTYPELISP_IR_STARTUP_ITERATIONS=$1" \
        "-Dmain=$C_REGION_MAIN" \
        "$C_REGION_SELF_TEST" "$C_REGION_WRAPPER" \
        -o "$bin"
    bench_build "$bin" "$WORKDIR/logs/c-region-$_crst_label.build.stdout" "$WORKDIR/logs/c-region-$_crst_label.build.stderr" \
        "unsupported C measured-region toolchain: clang must find valgrind/cachegrind.h" \
        "$@"
    c_provenance_build "$@"
    C_REGION_SELF_TEST_BIN=$bin
}

run_c_region_self_test() {
    [ -f "$C_REGION_SELF_TEST" ] || fail "missing C measured-region self-test: $C_REGION_SELF_TEST"
    c_provenance_init

    build_c_region_self_test 1 short-startup
    short_bin=$C_REGION_SELF_TEST_BIN
    build_c_region_self_test 100000 long-startup
    long_bin=$C_REGION_SELF_TEST_BIN

    run_cachegrind "self-test/c-region" short-startup 1 no "$short_bin"
    short_ir=$BENCH_IR
    run_cachegrind "self-test/c-region" long-startup 1 no "$long_bin"
    long_ir=$BENCH_IR
    run_cachegrind "self-test/c-region" long-startup-repeat 1 no "$long_bin"
    repeat_ir=$BENCH_IR

    [ "$short_ir" -gt 0 ] || {
        fail "unsupported Cachegrind measured-region environment: start instrumentation request recorded zero instructions"
    }
    [ "$short_ir" = "$long_ir" ] || {
        fail "C measured region includes startup work: short=$short_ir long=$long_ir"
    }
    [ "$long_ir" = "$repeat_ir" ] || {
        fail "C measured region is not reproducible: first=$long_ir repeat=$repeat_ir"
    }
    first=$repeat_ir
    c_provenance_row benchmark/c c-region-self-test "$long_bin" "$C_REGION_SELF_TEST" "$WORKDIR/no-metadata"
    c_provenance_complete
    echo "[ir-count] C measured-region self-test passed: Ir=$short_ir"
}

# build_measured IMPL INSTR_AT_START NAME BIN MESSAGE COMMAND...: build BIN
# with COMMAND (failing with MESSAGE), then measure it as benchmark/IMPL/NAME
# with the benchmark's arguments.
build_measured() {
    impl=$1
    instr_at_start=$2
    name=$3
    bin=$4
    msg=$5
    shift 5
    safe="$WORKDIR/logs/$(bench_safe_name "benchmark-$impl-$name")"
    echo "[ir-count] build benchmark/$impl $name"
    bench_build "$bin" "$safe.build.stdout" "$safe.build.stderr" "$msg" "$@"
    case "$impl" in c | c-scalar) c_provenance_build "$@" ;; esac
    # shellcheck disable=SC2086
    measure_repeated "benchmark/$impl" "$name" 0 "$instr_at_start" "$bin" $bench_args
    if [ "$CYCLES" -eq 1 ]; then
        # shellcheck disable=SC2086
        bench_cycles_measure "$name" default "$impl" "$LAST_SUMMARY_STATUS" \
            "$LAST_SUMMARY_STDOUT" "$LAST_SUMMARY_STDERR" "$bin" $bench_args
    fi
    case "$impl" in
        c | c-scalar)
            # Match the existing argument splitting used for measurement.
            # shellcheck disable=SC2086
            c_provenance_row "benchmark/$impl" "$name" "$bin" "$baseline_c" "$dir/optimization.tsv" $bench_args
            ;;
    esac
}

build_benchmark_pair() {
    bench_tl=$1
    name=$2
    dir=$(dirname "$bench_tl")
    baseline_c="$dir/baseline.c"
    out="$WORKDIR/bin/$name"
    wrapper="(the measured-region wrapper requires valgrind/cachegrind.h)"

    [ -f "$baseline_c" ] || fail "selected benchmark $name has bench.tl but no baseline.c"
    bench_metadata "$dir/optimization.tsv"
    bench_args=$BENCH_ARGS

    build_measured typelisp yes "$name" "$out.typelisp" "failed to build benchmark $name" \
        "$COMPILER" build "$bench_tl" -o "$out.typelisp" \
        --target "$NL_BOOTSTRAP_TARGET" \
        --opt-level "$BENCH_OPT_LEVEL" \
        --stdlib-root stdlib \
        --stdlib-root src
    TL_STATUS=$LAST_SUMMARY_STATUS
    TL_STDOUT=$LAST_SUMMARY_STDOUT
    TL_STDERR=$LAST_SUMMARY_STDERR
    build_measured c no "$name" "$out.c" "failed to build C benchmark $name $wrapper" \
        clang "$C_OPT" \
        "-Dmain=$C_REGION_MAIN" \
        "$baseline_c" "$C_REGION_WRAPPER" \
        -o "$out.c"
    assert_observable_outputs_match \
        "benchmark $name TypeLisp vs auto-vectorized C" \
        "$TL_STATUS" "$TL_STDOUT" "$TL_STDERR" \
        "$LAST_SUMMARY_STATUS" "$LAST_SUMMARY_STDOUT" "$LAST_SUMMARY_STDERR"
    if [ "$C_SCALAR" -eq 1 ]; then
        build_measured c-scalar no "$name" "$out.c-scalar" "failed to build scalar C benchmark $name $wrapper" \
            clang "$C_OPT" -fno-vectorize -fno-slp-vectorize \
            "-Dmain=$C_REGION_MAIN" \
            "$baseline_c" "$C_REGION_WRAPPER" \
            -o "$out.c-scalar"
        assert_observable_outputs_match \
            "benchmark $name TypeLisp vs scalar C" \
            "$TL_STATUS" "$TL_STDOUT" "$TL_STDERR" \
            "$LAST_SUMMARY_STATUS" "$LAST_SUMMARY_STDOUT" "$LAST_SUMMARY_STDERR"
        echo "[ir-count] benchmark $name observable output matches across TypeLisp, C, and scalar C"
    else
        echo "[ir-count] benchmark $name observable output matches across TypeLisp and C"
    fi
    if [ "$C_FMA" -eq 1 ]; then
        build_measured c-fma no "$name" "$out.c-fma" "failed to build AVX2+FMA C benchmark $name $wrapper" \
            clang "$C_OPT" -mavx2 -mfma -mno-avx512f -ffp-contract=fast \
            "-Dmain=$C_REGION_MAIN" \
            "$baseline_c" "$C_REGION_WRAPPER" \
            -o "$out.c-fma"
        assert_status_and_stderr_match \
            "benchmark $name TypeLisp vs AVX2+FMA C" \
            "$TL_STATUS" "$TL_STDERR" \
            "$LAST_SUMMARY_STATUS" "$LAST_SUMMARY_STDERR"
        if cmp -s "$TL_STDOUT" "$LAST_SUMMARY_STDOUT"; then
            echo "[ir-count] benchmark $name AVX2+FMA C matches TypeLisp exit status, stderr, and stdout"
        else
            echo "[ir-count] benchmark $name AVX2+FMA C matches TypeLisp exit status and stderr (stdout differs due to FMA contraction)"
        fi
    fi
}

benchmark_selected() {
    name=$1
    if [ -n "$CASES" ]; then
        case ",$CASES," in
            *,"$name",*) ;;
            *) return 1 ;;
        esac
    fi
    if [ -n "$FILTER" ]; then
        case "$name" in
            *"$FILTER"*) ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

measure_benchmarks() {
    matched=0
    explicit_selection=0
    if [ -n "$CASES" ] || [ -n "$FILTER" ]; then
        explicit_selection=1
    fi
    _mb_order="$WORKDIR/cases.order"
    : > "$_mb_order"
    for bench_tl in $(LC_ALL=C; for _f in benchmarks/*/bench.tl; do [ -e "$_f" ] && printf '%s\n' "$_f"; done | LC_ALL=C sort); do
        dir=$(dirname "$bench_tl")
        name=$(basename "$dir")
        benchmark_selected "$name" || continue
        if [ ! -f "$dir/baseline.c" ]; then
            if [ "$explicit_selection" -eq 1 ]; then
                fail "selected benchmark $name has bench.tl but no baseline.c"
            fi
            echo "[ir-count] skip benchmark $name without baseline.c"
            continue
        fi
        matched=$((matched + 1))
        printf '%s\t%s\n' "$bench_tl" "$name" >> "$_mb_order"
    done
    [ "$matched" -gt 0 ] || fail "no benchmark cases matched filter='$FILTER' cases='$CASES'"

    if [ "$JOBS" -le 1 ] || [ "$matched" -le 1 ]; then
        while IFS="$(printf '\t')" read -r bench_tl name; do
            build_benchmark_pair "$bench_tl" "$name"
        done < "$_mb_order"
        return 0
    fi

    _mb_cases_dir="$WORKDIR/cases"
    mkdir -p "$_mb_cases_dir"
    _mb_fifo="$_mb_cases_dir/.slots"
    rm -f "$_mb_fifo"
    mkfifo "$_mb_fifo"
    exec 3<>"$_mb_fifo"
    _mb_s=0
    while [ "$_mb_s" -lt "$JOBS" ]; do
        printf 'slot\n' >&3
        _mb_s=$((_mb_s + 1))
    done

    _mb_pids=
    while IFS="$(printf '\t')" read -r bench_tl name; do
        IFS= read -r _mb_tok <&3
        _mb_cdir="$_mb_cases_dir/$name"
        mkdir -p "$_mb_cdir"
        (
            trap 'printf "slot\n" >&3' EXIT
            : > "$_mb_cdir/runs.tsv"
            : > "$_mb_cdir/summary.tsv"
            printf '{"rows":{}}\n' > "$_mb_cdir/c-provenance.json"
            RUNS_TSV="$_mb_cdir/runs.tsv"
            SUMMARY_TSV="$_mb_cdir/summary.tsv"
            C_PROVENANCE="$_mb_cdir/c-provenance.json"
            C_PROVENANCE_BUILD_ARGV="$_mb_cdir/c-build-argv.json"
            build_benchmark_pair "$bench_tl" "$name" > "$_mb_cdir/worker.log" 2>&1
        ) &
        _mb_pids="$_mb_pids $!"
    done < "$_mb_order"

    _mb_failed=0
    for _mb_pid in $_mb_pids; do
        if ! wait "$_mb_pid"; then
            _mb_failed=1
        fi
    done
    exec 3>&-
    rm -f "$_mb_fifo"

    while IFS="$(printf '\t')" read -r _bench_tl name; do
        _mb_cdir="$_mb_cases_dir/$name"
        if [ -f "$_mb_cdir/worker.log" ]; then
            cat "$_mb_cdir/worker.log"
        fi
    done < "$_mb_order"
    if [ "$_mb_failed" -ne 0 ]; then
        fail "one or more parallel benchmark measurements failed"
    fi

    set --
    while IFS="$(printf '\t')" read -r _bench_tl name; do
        _mb_cdir="$_mb_cases_dir/$name"
        cat "$_mb_cdir/runs.tsv" >> "$RUNS_TSV"
        cat "$_mb_cdir/summary.tsv" >> "$SUMMARY_TSV"
        set -- "$@" "$_mb_cdir/c-provenance.json"
    done < "$_mb_order"
    c_provenance_merge_rows "$C_PROVENANCE" "$@"
}

generate_benchmark_ratios() {
    summary=$1
    output=$2
    require_scalar=$3
    require_fma=${4:-0}
    awk -F '\t' -v require_scalar="$require_scalar" -v require_fma="$require_fma" '
        function problem(message) {
            print "[ir-count] " message > "/dev/stderr"
            failed = 1
        }
        NR == 1 {
            if ($0 != "kind\tname\tir_count\tmin_ir\tmax_ir\truns\tstable") {
                problem("invalid summary header for ratio report")
            }
            next
        }
        $1 == "benchmark/typelisp" ||
        $1 == "benchmark/c" ||
        $1 == "benchmark/c-scalar" ||
        $1 == "benchmark/c-fma" {
            implementation = $1
            sub(/^benchmark\//, "", implementation)
            key = implementation SUBSEP $2
            if (seen[key]++) {
                problem("duplicate summary row for " $1 "/" $2)
                next
            }
            if ($3 !~ /^[0-9]+$/ || ($3 + 0) <= 0 || $7 != 1) {
                problem("invalid or unstable summary row for " $1 "/" $2)
                next
            }
            count[key] = $3
            if (implementation == "typelisp") {
                benchmark_order[++benchmark_count] = $2
                typelisp_seen[$2] = 1
            } else {
                comparison_seen[$2] = 1
                if (implementation == "c-fma") fma_seen = 1
            }
        }
        END {
            has_fma = (require_fma == 1 || fma_seen == 1)
            if (has_fma) {
                print "benchmark", "typelisp_ir", "clang_auto_ir", \
                    "clang_scalar_ir", "typelisp_over_clang_auto_x", \
                    "typelisp_over_clang_scalar_x", \
                    "clang_fma_ir", "typelisp_over_clang_fma_x"
            } else {
                print "benchmark", "typelisp_ir", "clang_auto_ir", \
                    "clang_scalar_ir", "typelisp_over_clang_auto_x", \
                    "typelisp_over_clang_scalar_x"
            }
            for (i = 1; i <= benchmark_count; i++) {
                benchmark = benchmark_order[i]
                tl = count["typelisp" SUBSEP benchmark]
                auto = count["c" SUBSEP benchmark]
                scalar = count["c-scalar" SUBSEP benchmark]
                fma = count["c-fma" SUBSEP benchmark]
                valid = 1
                if (auto == "") {
                    problem("missing auto-vectorized clang row for " benchmark)
                    valid = 0
                }
                if (require_scalar == 1 && scalar == "") {
                    problem("missing scalar-fair clang row for " benchmark)
                    valid = 0
                }
                if (require_fma == 1 && fma == "") {
                    problem("missing AVX2+FMA clang row for " benchmark)
                    valid = 0
                }
                if (valid) {
                    auto_ratio = sprintf("%.6f", (tl + 0.0) / auto)
                    scalar_col = (scalar == "" ? "-" : scalar)
                    scalar_ratio = (scalar == "" ? "-" : sprintf("%.6f", (tl + 0.0) / scalar))
                    if (has_fma) {
                        fma_col = (fma == "" ? "-" : fma)
                        fma_ratio = (fma == "" ? "-" : sprintf("%.6f", (tl + 0.0) / fma))
                        print benchmark, tl, auto, scalar_col, auto_ratio, scalar_ratio, fma_col, fma_ratio
                    } else {
                        print benchmark, tl, auto, scalar_col, auto_ratio, scalar_ratio
                    }
                }
            }
            for (benchmark in comparison_seen) {
                if (!(benchmark in typelisp_seen)) {
                    problem("comparison row has no TypeLisp row for " benchmark)
                }
            }
            exit failed ? 1 : 0
        }
    ' OFS="$(printf '\t')" "$summary" > "$output"
}

report_realistic_kernel_ir() {
    awk -F '\t' -v OFS="$(printf '\t')" -v cases="$REALISTIC_KERNEL_CASES" '
        BEGIN {
            n = split(cases, names, ",")
            for (i = 1; i <= n; i++) selected[names[i]] = 1
            print "reference", "pairs", "geomean_ir_ratio_x"
        }
        NR > 1 && $1 in selected {
            auto_log += log($2 / $3)
            auto_pairs++
            if ($4 != "-") {
                scalar_log += log($2 / $4)
                scalar_pairs++
            }
            if (NF >= 8 && $7 != "-") {
                fma_log += log($2 / $7)
                fma_pairs++
            }
        }
        END {
            if (auto_pairs) printf "c\t%d\t%.6f\n", auto_pairs, exp(auto_log / auto_pairs)
            if (scalar_pairs) printf "c-scalar\t%d\t%.6f\n", scalar_pairs, exp(scalar_log / scalar_pairs)
            if (fma_pairs) printf "c-fma\t%d\t%.6f\n", fma_pairs, exp(fma_log / fma_pairs)
        }
    ' "$RATIOS_TSV" > "$WORKDIR/realistic-kernel-ir-geomeans.tsv"
    echo "[ir-count] realistic-kernel Ir geomeans"
    cat "$WORKDIR/realistic-kernel-ir-geomeans.tsv"
}

run_ratio_self_test() {
    ratio_summary="$WORKDIR/ratio-self-test-summary.tsv"
    ratio_output="$WORKDIR/ratio-self-test.tsv"
    ratio_missing="$WORKDIR/ratio-self-test-missing.tsv"
    printf 'kind\tname\tir_count\tmin_ir\tmax_ir\truns\tstable\n' > "$ratio_summary"
    printf 'benchmark/typelisp\tdemo\t100\t100\t100\t2\t1\n' >> "$ratio_summary"
    printf 'benchmark/c\tdemo\t25\t25\t25\t2\t1\n' >> "$ratio_summary"
    printf 'benchmark/c-scalar\tdemo\t50\t50\t50\t2\t1\n' >> "$ratio_summary"
    printf 'self_compile\tcompile_cli_opt1\t999\t999\t999\t1\t1\n' >> "$ratio_summary"

    generate_benchmark_ratios "$ratio_summary" "$ratio_output" 1 ||
        fail "ratio self-test could not generate paired report"
    awk -F '\t' '
        NR == 1 && NF != 6 { exit 1 }
        $1 == "demo" && $2 == 100 && $3 == 25 && $4 == 50 &&
        $5 == "4.000000" && $6 == "2.000000" && NF == 6 { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$ratio_output" || fail "ratio self-test paired values"

    grep -v '^benchmark/c-scalar' "$ratio_summary" > "$ratio_missing"
    if generate_benchmark_ratios "$ratio_missing" "$ratio_output" 1 2>/dev/null; then
        fail "ratio self-test accepted a missing scalar-fair row"
    fi
    generate_benchmark_ratios "$ratio_missing" "$ratio_output" 0 ||
        fail "ratio self-test rejected optional scalar-fair row"
    awk -F '\t' '
        $1 == "demo" && $2 == 100 && $3 == 25 && $4 == "-" &&
        $5 == "4.000000" && $6 == "-" && NF == 6 { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$ratio_output" || fail "ratio self-test optional values"

    if generate_benchmark_ratios "$ratio_summary" "$ratio_output" 1 1 2>/dev/null; then
        fail "ratio self-test accepted a missing c-fma row"
    fi
    printf 'benchmark/c-fma\tdemo\t20\t20\t20\t2\t1\n' >> "$ratio_summary"
    generate_benchmark_ratios "$ratio_summary" "$ratio_output" 1 1 ||
        fail "ratio self-test could not generate c-fma report"
    awk -F '\t' '
        NR == 1 && ($7 != "clang_fma_ir" || $8 != "typelisp_over_clang_fma_x" || NF != 8) { exit 1 }
        $1 == "demo" && $2 == 100 && $3 == 25 && $4 == 50 &&
        $5 == "4.000000" && $6 == "2.000000" &&
        $7 == 20 && $8 == "5.000000" && NF == 8 { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$ratio_output" || fail "ratio self-test c-fma values"
    echo "[ir-count] benchmark ratio self-test passed"
}

run_observable_output_self_test() {
    observable_dir="$WORKDIR/observable-output-self-test"
    mkdir -p "$observable_dir"
    printf 'same output\n' > "$observable_dir/left.stdout"
    printf 'same output\n' > "$observable_dir/right.stdout"
    : > "$observable_dir/left.stderr"
    : > "$observable_dir/right.stderr"

    observable_outputs_match \
        0 "$observable_dir/left.stdout" "$observable_dir/left.stderr" \
        0 "$observable_dir/right.stdout" "$observable_dir/right.stderr" ||
        fail "observable-output self-test rejected identical results"

    printf 'different output\n' > "$observable_dir/right.stdout"
    if observable_outputs_match \
        0 "$observable_dir/left.stdout" "$observable_dir/left.stderr" \
        0 "$observable_dir/right.stdout" "$observable_dir/right.stderr"; then
        fail "observable-output self-test accepted different stdout"
    fi
    status_and_stderr_match \
        0 "$observable_dir/left.stderr" \
        0 "$observable_dir/right.stderr" ||
        fail "observable-output self-test rejected matching status/stderr for c-fma"
    printf 'same output\n' > "$observable_dir/right.stdout"
    if observable_outputs_match \
        0 "$observable_dir/left.stdout" "$observable_dir/left.stderr" \
        1 "$observable_dir/right.stdout" "$observable_dir/right.stderr"; then
        fail "observable-output self-test accepted different exit status"
    fi
    if status_and_stderr_match \
        0 "$observable_dir/left.stderr" \
        1 "$observable_dir/right.stderr"; then
        fail "observable-output self-test accepted different exit status for c-fma"
    fi
    printf 'unexpected diagnostic\n' > "$observable_dir/right.stderr"
    if observable_outputs_match \
        0 "$observable_dir/left.stdout" "$observable_dir/left.stderr" \
        0 "$observable_dir/right.stdout" "$observable_dir/right.stderr"; then
        fail "observable-output self-test accepted different stderr"
    fi
    if status_and_stderr_match \
        0 "$observable_dir/left.stderr" \
        0 "$observable_dir/right.stderr"; then
        fail "observable-output self-test accepted different stderr for c-fma"
    fi
    echo "[ir-count] observable-output self-test passed"
}

run_self_compile_overlay_self_test() {
    # Model the older checkout used by self-compile.sh fallback: its ordinary
    # helpers exist, but the benchmark-only library and tools do not. Reaching
    # the compiler check proves that the overlaid procedure can initialize.
    _sco_root="$ROOT/$WORKDIR/self-compile-overlay"
    case "$WORKDIR" in /*) _sco_root="$WORKDIR/self-compile-overlay" ;; esac
    mkdir -p "$_sco_root/scripts" "$_sco_root/bin"
    for _sco_file in measure-instruction-counts.sh lib-benchmark.sh lib-gate.sh lib-native-link.sh lib-linux-entry.sh; do
        cp "$ROOT/scripts/$_sco_file" "$_sco_root/scripts/$_sco_file"
    done
    # realpath is shared scratch-path validation, independent of C provenance.
    for _sco_tool in valgrind awk tr sed basename dirname cmp realpath uname as ld; do
        ln -s "$(command -v "$_sco_tool")" "$_sco_root/bin/$_sco_tool"
    done
    if PATH="$_sco_root/bin" /bin/sh "$_sco_root/scripts/measure-instruction-counts.sh" \
        --self-compile-only "$_sco_root/no-compiler" > "$_sco_root/probe.log" 2>&1; then
        fail "self_compile overlay self-test unexpectedly accepted a missing compiler"
    fi
    if ! grep -F 'typelisp compiler is not executable:' "$_sco_root/probe.log" >/dev/null; then
        cat "$_sco_root/probe.log" >&2
        fail "self_compile overlay self-test did not reach the compiler check without C provenance"
    fi
    echo "[ir-count] self_compile overlay self-test passed without C provenance library/tools"
}

measure_self_compile() {
    asm="$WORKDIR/bin/self-compile.opt$OPT_LEVEL.s"
    measure_repeated self_compile "compile_cli_opt$OPT_LEVEL" 1 yes \
        "$COMPILER" compile src/main.tl -o "$asm" \
        --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) \
        --stdlib-root stdlib \
        --stdlib-root src \
        --opt-level "$OPT_LEVEL"
    [ -s "$asm" ] || fail "self-compile did not write assembly: $asm"
}

if [ "$SELF_TEST" -eq 1 ]; then
    run_c_region_self_test
    run_observable_output_self_test
    run_ratio_self_test
    run_self_compile_overlay_self_test
    exit 0
fi

echo "[ir-count] compiler: $COMPILER"
if [ "$MEASURE_BENCHMARKS" -eq 1 ]; then
    echo "[ir-count] TypeLisp benchmark opt-level: $BENCH_OPT_LEVEL"
    echo "[ir-count] C benchmark compiler: clang $C_OPT"
    echo "[ir-count] C benchmark region: Cachegrind starts at C main"
    if [ "$C_SCALAR" -eq 1 ]; then
        echo "[ir-count] scalar C baseline: clang $C_OPT -fno-vectorize -fno-slp-vectorize"
    fi
    if [ "$C_FMA" -eq 1 ]; then
        echo "[ir-count] AVX2+FMA C baseline: clang $C_OPT -mavx2 -mfma -mno-avx512f -ffp-contract=fast (informational)"
    fi
fi
echo "[ir-count] output: $WORKDIR"
echo "[ir-count] runs per case: $RUNS"
if [ -n "$CASES" ]; then
    echo "[ir-count] exact benchmark cases: $CASES"
fi

if [ "$MEASURE_BENCHMARKS" -eq 1 ]; then
    REALISTIC_KERNEL_CASES=$(benchmark_ci_case_csv "$ROOT" realistic-kernel) || exit 1
    if [ "$CYCLES" -eq 1 ]; then
        . "$ROOT/scripts/lib-benchmark-cycles.sh"
        bench_cycles_init
    fi
    c_provenance_init
    measure_benchmarks
    generate_benchmark_ratios "$SUMMARY_TSV" "$RATIOS_TSV" "$C_SCALAR" "$C_FMA" ||
        fail "could not generate benchmark ratio report"
    c_provenance_complete
    echo "[ir-count] C comparison provenance: $C_PROVENANCE"
fi

if [ "$MEASURE_SELF_COMPILE" -eq 1 ]; then
    measure_self_compile
fi

echo "[ir-count] runs: $RUNS_TSV"
echo "[ir-count] summary: $SUMMARY_TSV"
cat "$SUMMARY_TSV"
if [ "$MEASURE_BENCHMARKS" -eq 1 ]; then
    echo "[ir-count] ratios: $RATIOS_TSV"
    cat "$RATIOS_TSV"
    report_realistic_kernel_ir
    if [ "$CYCLES" -eq 1 ]; then
        echo "[ir-count] cycle ratios and realistic-kernel cycle geomeans"
        bench_cycles_report "$REALISTIC_KERNEL_CASES"
    fi
fi
