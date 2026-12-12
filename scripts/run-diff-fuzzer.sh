#!/usr/bin/env sh
set -eu

# run-diff-fuzzer.sh - thin POSIX driver for the self-hosted TypeLisp
# differential fuzzer (tools/diff-fuzzer/main.tl).

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT_PATH="$ROOT/scripts/$(basename -- "$0")"
# shellcheck source=scripts/lib-linux-entry.sh
. "$ROOT/scripts/lib-linux-entry.sh"

usage() {
    cat >&2 <<'EOF'
usage: scripts/run-diff-fuzzer.sh [options]

Options:
  --seeds N           Number of seeds to run (default: 500)
  --seed-start N      Starting seed integer (default: 1)
  --compiler PATH     Path to typelisp compiler (default: target/stage0/typelisp)
  --jobs N            Parallel worker count (default: auto)
  --verify-ir         Enable --verify-ir checks (default)
  --no-verify-ir      Disable --verify-ir checks
  --out-dir DIR       Disposable output directory (default: target/exp/diff-fuzzer)
  --campaign NAME     classic|valid|fill|neg|all (default: all)
  -h, --help          Show this help
EOF
}

detect_jobs() {
    cpus=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
    if [ "$cpus" -gt 32 ]; then
        echo 32
    elif [ "$cpus" -lt 1 ]; then
        echo 1
    else
        echo "$cpus"
    fi
}

host_has_avx2() {
    if [ -r /proc/cpuinfo ] && grep -qm1 -w avx2 /proc/cpuinfo 2>/dev/null; then
        return 0
    fi
    return 1
}

run_with_timeout() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 15s "$@"
    else
        "$@"
    fi
}

# Assemble and link one `compile --verify-ir` artifact the way
# scripts/lib-native-link.sh links a Linux program: resolve the entry symbol
# and, when the assembly references prebuilt stdlib symbols, link the sysroot
# libstdlib.a next to the compiler. Without the archive every seed fails on
# the undefined stdlib symbols the runtime shims no longer emit.
assemble_and_link_verify_asm() {
    _alv_asm=$1
    _alv_obj=$2
    _alv_bin=$3
    _alv_err=$4
    _alv_entry=$(linux_entry_symbol_for_asm "$_alv_asm") || return $?
    _alv_archive=$(linux_stdlib_archive_for_asm "$_alv_asm" "$COMPILER")
    as "$_alv_asm" -o "$_alv_obj" 2>"$_alv_err" || return $?
    if [ -n "$_alv_archive" ]; then
        ld -static -e "$_alv_entry" -z noexecstack --gc-sections -z start-stop-gc "$_alv_obj" \
            --start-group "$_alv_archive" --end-group -o "$_alv_bin" \
            2>>"$_alv_err" || return $?
    else
        ld -static -e "$_alv_entry" "$_alv_obj" -o "$_alv_bin" \
            2>>"$_alv_err" || return $?
    fi
}

# Internal per-seed worker invoked via xargs -P.
if [ "${1:-}" = "--_worker" ]; then
    shift
    COMPILER=$1
    STDLIB_ROOT=$2
    OUT_DIR=$3
    VERIFY_IR=$4
    HAS_AVX2=$5
    SEED=$6
    KIND=$7
    HAS_ARENA=$8
    HAS_SPMD=$9
    EXPECT=${10}
    CODES=${11}
    SRC=${12}

    WORK="$OUT_DIR/work/seed_$SEED"
    RES="$OUT_DIR/results/seed_$SEED.tsv"
    FAIL_DIR="$OUT_DIR/failures/seed_$SEED"
    mkdir -p "$WORK"

    save_failure() {
        reason=$1
        detail=$2
        mkdir -p "$FAIL_DIR"
        cp "$SRC" "$FAIL_DIR/seed_$SEED.tl"
        for f in "$WORK"/*.out "$WORK"/*.err; do
            [ -f "$f" ] && cp "$f" "$FAIL_DIR/"
        done
        if [ -f "${SRC%.tl}.ctl.tl" ]; then
            cp "${SRC%.tl}.ctl.tl" "$FAIL_DIR/seed_$SEED.ctl.tl"
        fi
        printf 'seed=%s kind=%s arena=%s spmd=%s expect=%s reason=%s detail=%s\n' \
            "$SEED" "$KIND" "$HAS_ARENA" "$HAS_SPMD" "$EXPECT" "$reason" "$detail" > "$FAIL_DIR/failure.txt"
        printf '%s\t%s\t%s\t%s\tfail\t%s\t%s\n' \
            "$SEED" "$KIND" "$HAS_ARENA" "$HAS_SPMD" "$reason" "$detail" > "$RES"
        rm -rf "$WORK"
        exit 0
    }

    # 1. Check vs build(opt0) agreement.
    check_rc=0
    "$COMPILER" check "$SRC" --stdlib-root "$STDLIB_ROOT" \
        >"$WORK/check.out" 2>"$WORK/check.err" || check_rc=$?

    build0_rc=0
    "$COMPILER" build "$SRC" --opt-level 0 --backend-mode scalar \
        --stdlib-root "$STDLIB_ROOT" -o "$WORK/bin0" \
        >"$WORK/build0.out" 2>"$WORK/build0.err" || build0_rc=$?

    if [ "$check_rc" -ge 128 ] || [ "$build0_rc" -ge 128 ] || \
       [ "$check_rc" -eq 124 ] || [ "$build0_rc" -eq 124 ]; then
        save_failure "compiler-crash" "check=$check_rc,build0=$build0_rc"
    fi
    # Negative (mutant) seeds: the injected violation must be rejected by
    # `check` and `build` alike with exit 1 and one of the ownership/region
    # diagnostic codes the manifest records for its violation kind, and the
    # same program without the violation (the control) must be accepted.
    if [ "$EXPECT" = "reject" ]; then
        if [ "$check_rc" -eq 0 ]; then
            save_failure "accepted-mutant" "check=0,build0=$build0_rc"
        fi
        if [ "$check_rc" -ne "$build0_rc" ]; then
            save_failure "check-build-mismatch" "check=$check_rc,build0=$build0_rc"
        fi
        if [ "$check_rc" -ne 1 ]; then
            save_failure "reject-exit-code" "check=$check_rc"
        fi
        if ! grep -Eq "error\[($(printf '%s' "$CODES" | tr ',' '|'))\]" "$WORK/check.err"; then
            save_failure "reject-wrong-code" "expected=$CODES"
        fi
        ctl_rc=0
        "$COMPILER" check "${SRC%.tl}.ctl.tl" --stdlib-root "$STDLIB_ROOT" \
            >"$WORK/control.out" 2>"$WORK/control.err" || ctl_rc=$?
        if [ "$ctl_rc" -ge 124 ]; then
            save_failure "compiler-crash" "control=$ctl_rc"
        fi
        if [ "$ctl_rc" -ne 0 ]; then
            save_failure "control-invalid" "check=$check_rc,control=$ctl_rc"
        fi
        printf '%s\t%s\t%s\t%s\trejected\trejected\tcheck=%s,control=%s\n' \
            "$SEED" "$KIND" "$HAS_ARENA" "$HAS_SPMD" "$check_rc" "$ctl_rc" > "$RES"
        rm -rf "$WORK"
        exit 0
    fi

    if [ "$check_rc" -ne 0 ] && [ "$build0_rc" -eq 0 ]; then
        save_failure "check-build-mismatch" "check=$check_rc,build0=0"
    fi
    if [ "$check_rc" -eq 0 ] && [ "$build0_rc" -ne 0 ]; then
        save_failure "check-build-mismatch" "check=0,build0=$build0_rc"
    fi
    if [ "$check_rc" -ne 0 ] && [ "$build0_rc" -ne 0 ]; then
        printf '%s\t%s\t%s\t%s\tinvalid\tcheck-reject\tcheck=%s\n' \
            "$SEED" "$KIND" "$HAS_ARENA" "$HAS_SPMD" "$check_rc" > "$RES"
        rm -rf "$WORK"
        exit 0
    fi

    # 2. Build opt1, opt2 and opts (fusing --verify-ir compile + native link when enabled).
    if [ "$VERIFY_IR" -eq 1 ]; then
        v0_rc=0
        "$COMPILER" compile "$SRC" --verify-ir --opt-level 0 \
            --backend-mode scalar --stdlib-root "$STDLIB_ROOT" \
            -o "$WORK/v0.s" >"$WORK/v0.out" 2>"$WORK/v0.err" || v0_rc=$?
        if [ "$v0_rc" -ne 0 ]; then
            save_failure "verify-ir-opt0-fail" "rc=$v0_rc"
        fi

        for opt in 1 2 s; do
            vrc=0
            "$COMPILER" compile "$SRC" --verify-ir --opt-level "$opt" \
                --backend-mode scalar --stdlib-root "$STDLIB_ROOT" \
                -o "$WORK/v${opt}.s" >"$WORK/v${opt}.out" 2>"$WORK/v${opt}.err" || vrc=$?
            if [ "$vrc" -ne 0 ]; then
                save_failure "verify-ir-opt${opt}-fail" "rc=$vrc"
            fi
            lrc=0
            assemble_and_link_verify_asm "$WORK/v${opt}.s" "$WORK/v${opt}.o" \
                "$WORK/bin${opt}" "$WORK/link${opt}.err" || lrc=$?
            if [ "$lrc" -ne 0 ]; then
                save_failure "build-opt${opt}-fail" "link-rc=$lrc"
            fi
        done
    else
        for opt in 1 2 s; do
            brc=0
            "$COMPILER" build "$SRC" --opt-level "$opt" --backend-mode scalar \
                --stdlib-root "$STDLIB_ROOT" -o "$WORK/bin${opt}" \
                >"$WORK/build${opt}.out" 2>"$WORK/build${opt}.err" || brc=$?
            if [ "$brc" -ne 0 ]; then
                save_failure "build-opt${opt}-fail" "rc=$brc"
            fi
        done
    fi

    # An exact zero fill of a fresh vector keeps its loop at opt0 only.
    if [ "$KIND" = fill.hit ] && [ "$VERIFY_IR" -eq 1 ]; then
        for opt in 0 1; do
            loops=$(awk '/^_tl_.*_fill:$/ { on = 1 }
                on && /while_header/ { loop = 1 }
                /[.]size _tl_.*_fill,/ { on = 0; seen = 1 }
                END { print seen + 0, loop + 0 }' "$WORK/v$opt.s")
            if [ "$loops" != "1 $((1 - opt))" ]; then
                save_failure "zero-fill-not-rewritten" "opt$opt=$loops"
            fi
        done
    fi

    # 3. Run opt0, opt1, opt2, opts and verify no crash + exact exit/stdout
    # parity. Trap seeds must trap (exit >= 128) with the runtime's trap line
    # on stderr and the same status, stdout and trap message at every level.
    rc0=0
    run_with_timeout "$WORK/bin0" >"$WORK/run0.out" 2>"$WORK/run0.err" || rc0=$?
    rc1=0
    run_with_timeout "$WORK/bin1" >"$WORK/run1.out" 2>"$WORK/run1.err" || rc1=$?
    rc2=0
    run_with_timeout "$WORK/bin2" >"$WORK/run2.out" 2>"$WORK/run2.err" || rc2=$?
    rcs=0
    run_with_timeout "$WORK/bins" >"$WORK/runs.out" 2>"$WORK/runs.err" || rcs=$?
    rcs_all="rc0=$rc0,rc1=$rc1,rc2=$rc2,rcs=$rcs"

    if [ "$rc0" -eq 124 ] || [ "$rc1" -eq 124 ] || [ "$rc2" -eq 124 ] || [ "$rcs" -eq 124 ]; then
        save_failure "runtime-timeout" "$rcs_all"
    fi

    if [ "$EXPECT" = "trap" ]; then
        if [ "$rc0" -lt 128 ] || [ "$rc1" -lt 128 ] || [ "$rc2" -lt 128 ] || [ "$rcs" -lt 128 ]; then
            save_failure "trap-missing" "$rcs_all"
        fi
        # Any `tl: ` trap line; slice-view range traps print no
        # file:line:col yet (#10935), so the location is not required.
        if ! grep -q '^tl: ' "$WORK/run0.err"; then
            save_failure "trap-no-message" "$rcs_all"
        fi
        for opt in 1 2 s; do
            if ! cmp -s "$WORK/run0.err" "$WORK/run${opt}.err"; then
                save_failure "trap-message-mismatch" "opt0-vs-opt${opt}"
            fi
        done
    elif [ "$rc0" -ge 128 ] || [ "$rc1" -ge 128 ] || [ "$rc2" -ge 128 ] || [ "$rcs" -ge 128 ]; then
        if [ "$HAS_ARENA" -eq 1 ]; then
            save_failure "arena-poison-crash" "$rcs_all"
        fi
        save_failure "runtime-crash" "$rcs_all"
    fi

    for opt in 0 1 2 s; do
        if ! grep -q '^out=' "$WORK/run${opt}.out"; then
            save_failure "missing-output" "$rcs_all"
        fi
    done
    if grep -q '^leak=' "$WORK/run0.out"; then
        save_failure "alloc-leak" "$rcs_all"
    fi

    if [ "$rc0" -ne "$rc1" ] || [ "$rc0" -ne "$rc2" ] || [ "$rc0" -ne "$rcs" ] || \
       ! cmp -s "$WORK/run0.out" "$WORK/run1.out" || \
       ! cmp -s "$WORK/run0.out" "$WORK/run2.out" || \
       ! cmp -s "$WORK/run0.out" "$WORK/runs.out"; then
        save_failure "opt-parity-mismatch" "$rcs_all"
    fi

    # 4. SPMD scalar vs avx2 parity (on SPMD seeds when host has AVX2).
    if [ "$HAS_SPMD" -eq 1 ] && [ "$HAS_AVX2" -eq 1 ]; then
        if [ "$VERIFY_IR" -eq 1 ]; then
            v_avx_rc=0
            "$COMPILER" compile "$SRC" --verify-ir --opt-level 2 \
                --backend-mode avx2 --stdlib-root "$STDLIB_ROOT" \
                -o "$WORK/v_avx2.s" >"$WORK/v_avx2.out" 2>"$WORK/v_avx2.err" || v_avx_rc=$?
            if [ "$v_avx_rc" -ne 0 ]; then
                save_failure "verify-ir-avx2-fail" "rc=$v_avx_rc"
            fi
            l_avx_rc=0
            assemble_and_link_verify_asm "$WORK/v_avx2.s" "$WORK/v_avx2.o" \
                "$WORK/bin_avx2" "$WORK/link_avx2.err" || l_avx_rc=$?
            if [ "$l_avx_rc" -ne 0 ]; then
                save_failure "build-avx2-fail" "link-rc=$l_avx_rc"
            fi
        else
            b_avx_rc=0
            "$COMPILER" build "$SRC" --opt-level 2 --backend-mode avx2 \
                --stdlib-root "$STDLIB_ROOT" -o "$WORK/bin_avx2" \
                >"$WORK/build_avx2.out" 2>"$WORK/build_avx2.err" || b_avx_rc=$?
            if [ "$b_avx_rc" -ne 0 ]; then
                save_failure "build-avx2-fail" "rc=$b_avx_rc"
            fi
        fi
        rc_avx=0
        run_with_timeout "$WORK/bin_avx2" >"$WORK/run_avx2.out" 2>"$WORK/run_avx2.err" || rc_avx=$?
        if [ "$rc_avx" -eq 124 ]; then
            save_failure "spmd-avx2-timeout" "rc_avx2=$rc_avx"
        fi
        if [ "$rc_avx" -ge 128 ]; then
            save_failure "spmd-avx2-crash" "rc_avx2=$rc_avx"
        fi
        if ! grep -q '^out=' "$WORK/run_avx2.out"; then
            save_failure "spmd-avx2-missing-output" "rc_avx2=$rc_avx"
        fi
        if [ "$rc_avx" -ne "$rc2" ] || ! cmp -s "$WORK/run2.out" "$WORK/run_avx2.out"; then
            save_failure "spmd-scalar-avx2-mismatch" "scalar=$rc2,avx2=$rc_avx"
        fi
    fi

    printf '%s\t%s\t%s\t%s\tpass\tok\trc=%s\n' \
        "$SEED" "$KIND" "$HAS_ARENA" "$HAS_SPMD" "$rc0" > "$RES"
    rm -rf "$WORK"
    exit 0
fi

SEEDS=500
SEED_START=1
COMPILER=${TYPELISP_BIN:-"$ROOT/target/stage0/typelisp"}
JOBS=$(detect_jobs)
VERIFY_IR=1
OUT_DIR="$ROOT/target/exp/diff-fuzzer"
CAMPAIGN=all

while [ "$#" -gt 0 ]; do
    case "$1" in
        --seeds)
            SEEDS=${2:?missing value for --seeds}
            shift 2
            ;;
        --seed-start)
            SEED_START=${2:?missing value for --seed-start}
            shift 2
            ;;
        --compiler)
            COMPILER=${2:?missing value for --compiler}
            shift 2
            ;;
        --jobs)
            JOBS=${2:?missing value for --jobs}
            shift 2
            ;;
        --verify-ir)
            VERIFY_IR=1
            shift
            ;;
        --no-verify-ir)
            VERIFY_IR=0
            shift
            ;;
        --out-dir)
            OUT_DIR=${2:?missing value for --out-dir}
            shift 2
            ;;
        --campaign)
            CAMPAIGN=${2:?missing value for --campaign}
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "diff-fuzzer: unknown option: $1" >&2
            usage
            exit 2
            ;;
    esac
done

case "$SEEDS" in '' | 0 | *[!0-9]*) echo "diff-fuzzer: --seeds must be a positive integer" >&2; exit 2 ;; esac
case "$SEED_START" in '' | *[!0-9]*) echo "diff-fuzzer: --seed-start must be a non-negative integer" >&2; exit 2 ;; esac
case "$JOBS" in '' | 0 | *[!0-9]*) echo "diff-fuzzer: --jobs must be a positive integer" >&2; exit 2 ;; esac
case "$CAMPAIGN" in classic | valid | fill | neg | all) ;; *) echo "diff-fuzzer: --campaign must be classic, valid, fill, neg or all" >&2; exit 2 ;; esac

case "$COMPILER" in
    /*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac

if [ ! -x "$COMPILER" ]; then
    echo "diff-fuzzer: compiler not executable: $COMPILER" >&2
    exit 1
fi

HAS_AVX2=0
if host_has_avx2; then
    HAS_AVX2=1
fi

START_TS=$(date +%s)

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/cases" "$OUT_DIR/work" "$OUT_DIR/results" "$OUT_DIR/failures"

GEN_BIN="$OUT_DIR/diff-fuzzer-gen"
"$COMPILER" build "$ROOT/tools/diff-fuzzer/main.tl" \
    --opt-level 1 \
    --stdlib-root "$ROOT/stdlib" \
    -o "$GEN_BIN"

"$GEN_BIN" --batch "$SEED_START" "$SEEDS" "$OUT_DIR/cases" "$CAMPAIGN"

xargs -P "$JOBS" -n 7 sh "$SCRIPT_PATH" --_worker \
    "$COMPILER" "$ROOT/stdlib" "$OUT_DIR" "$VERIFY_IR" "$HAS_AVX2" \
    < "$OUT_DIR/cases/manifest.tsv"

END_TS=$(date +%s)
ELAPSED=$((END_TS - START_TS))

SUMMARY="$OUT_DIR/summary.tsv"
find "$OUT_DIR/results" -type f -name 'seed_*.tsv' | LC_ALL=C sort | xargs cat > "$SUMMARY"

awk -F '\t' -v elapsed="$ELAPSED" -v verify_ir="$VERIFY_IR" -v has_avx2="$HAS_AVX2" \
    -v compiler="$COMPILER" -v out_dir="$OUT_DIR" -v campaign="$CAMPAIGN" '
BEGIN {
    total = 0; pass = 0; invalid = 0; fail = 0;
    mutants = 0; rejected = 0; accepted = 0; mutant_fail = 0;
    arena_total = 0; spmd_total = 0;
}
{
    total++
    status = $5
    reason = $6
    mutant = ($2 ~ /^neg-/)
    if (mutant) mutants++
    if ($3 == "1") arena_total++
    if ($4 == "1") spmd_total++
    if ($2 == "fill.miss") fill_misses++
    if ($2 == "fill.hit" && status == "pass" && verify_ir) fill_hits++
    if (status == "pass") pass++
    else if (status == "invalid") invalid++
    else if (status == "rejected") rejected++
    else {
        fail++
        if (mutant) mutant_fail++
        if (reason == "accepted-mutant") accepted++
        reasons[reason]++
        if (fail <= 20) {
            fail_samples[fail] = "seed=" $1 " kind=" $2 " reason=" reason " (" $7 ")"
        }
    }
}
END {
    programs = total - mutants
    valid = programs - invalid
    valid_pct = (programs > 0) ? (100.0 * valid / programs) : 0.0
    invalid_pct = (programs > 0) ? (100.0 * invalid / programs) : 0.0
    printf "diff-fuzzer: compiler=%s campaign=%s verify-ir=%d avx2=%d elapsed=%ds\n", compiler, campaign, verify_ir, has_avx2, elapsed
    printf "diff-fuzzer: programs=%d valid=%d (%.2f%%) invalid=%d (%.2f%%) pass=%d fail=%d\n",
        programs, valid, valid_pct, invalid, invalid_pct, pass, fail - mutant_fail
    printf "diff-fuzzer: mutants=%d rejected=%d accepted=%d mutant-fail=%d\n",
        mutants, rejected, accepted, mutant_fail
    printf "diff-fuzzer: arena-seeds=%d spmd-seeds=%d\n", arena_total, spmd_total
    printf "diff-fuzzer: zero-fills rewritten=%d near-misses=%d\n", fill_hits, fill_misses
    if (fail > 0) {
        printf "diff-fuzzer: failure-breakdown:\n"
        for (r in reasons) {
            printf "  - %s: %d\n", r, reasons[r]
        }
        printf "diff-fuzzer: sample-failures (repros in %s/failures/):\n", out_dir
        limit = (fail < 20) ? fail : 20
        for (i = 1; i <= limit; i++) {
            printf "  * %s\n", fail_samples[i]
        }
    }
    if (invalid_pct >= 5.0) {
        printf "diff-fuzzer: FAIL invalid-seed rate %.2f%% >= 5.00%%\n", invalid_pct
        exit 1
    }
    if (fail > 0) {
        exit 1
    }
}
' "$SUMMARY"
