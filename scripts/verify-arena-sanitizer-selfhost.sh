#!/usr/bin/env sh
# verify-arena-sanitizer-selfhost.sh - the compiler's own workloads under the
# arena sanitizer (#7872; #8449 item 10).
#
# Builds the converged compiler again with the bootstrap's stage2 flags plus
# --cfg compiler-arena-sanitizer, which enables the runtime's retirement
# quarantine before global initializers: destroyed and dropped arena chunks
# and whole rewound pages stay reserved but inaccessible, so a stale access to
# them faults. The instrumented compiler then runs, each under the 8 GiB
# sanitizer workload cap of #7872:
#   - a check of the compiler itself;
#   - an opt1 self-compile, whose assembly must equal the ordinary compiler's
#     (the instrumentation must not change what the compiler emits);
#   - one batch typecheck of every stdlib inline-test file, which repeats
#     driver sessions and retires their scratch owners in one process.
# The embedded stdlib image validated by the embedded-stdlib-tlci-image gate
# is reused, so macros take the production native-comptime route.
#
# Limits: partial-page poison, suballocation and arena-to-arena address reuse
# are not detected by page protection; tools/ownership-model's allocation
# model covers those cases. Stack frames and ABI homes are outside the
# sanitizer. The runtime's fault modes themselves are the native-manifest
# arena_sanitizer_* cases. Linux only: the Windows decommit route compiles
# and assembles but has not been executed natively.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
[ "$NL_HOST_OS" = linux ] || fail "arena sanitizer self-host runs on Linux only"
configure_toolchain
COMPILER=${TYPELISP_BIN:?arena sanitizer self-host requires TYPELISP_BIN}
WORKDIR="$ROOT/target/arena-sanitizer-selfhost"
mkdir -p "$WORKDIR"
LIMIT_MIB=8192
# Match the CI gate's aggregate memory reservation for the overlapping lanes.
OVERLAP_LIMIT_MIB=2816
SANITIZED="$WORKDIR/sanitized$NL_BIN_EXT"

# bounded PHASE COMMAND...: run under the workload cap; stdout and stderr go
# to PHASE files. A cap, timeout or crash (a sanitizer fault is SIGSEGV, exit
# 139) fails the gate with the phase's artifacts.
bounded() {
    _phase=$1
    shift
    rm -f "$WORKDIR/$_phase.report" "$WORKDIR/$_phase.stdout" \
        "$WORKDIR/$_phase.stderr"
    _status=0
    "$ROOT/scripts/run-memory-bounded.sh" --limit-mib "$LIMIT_MIB" \
        --timeout-seconds 1800 --report "$WORKDIR/$_phase.report" \
        -- sh -c 'out=$1; err=$2; shift 2; exec "$@" >"$out" 2>"$err"' \
        sh "$WORKDIR/$_phase.stdout" "$WORKDIR/$_phase.stderr" "$@" \
        > "$WORKDIR/$_phase.wrapper.stdout" \
        2> "$WORKDIR/$_phase.wrapper.stderr" || _status=$?
    if [ "$_status" -ne 0 ] ||
        ! grep -Fx reason=success "$WORKDIR/$_phase.report" >/dev/null; then
        cat "$WORKDIR/$_phase.stdout" "$WORKDIR/$_phase.stderr" \
            "$WORKDIR/$_phase.wrapper.stderr" >&2 || true
        fail "$_phase failed with status $_status; artifacts: $WORKDIR"
    fi
    echo "[arena-sanitizer] $_phase: $(grep -E '^(peak_memory_bytes|wall_ms)=' \
        "$WORKDIR/$_phase.report" | tr '\n' ' ')"
}

# $SANITIZED lives in $WORKDIR without a sibling sysroot while $COMPILER may
# carry one; disable prebuilt stdlib on both so the assembly diff compares
# identical compilation paths.
#
# Keep the opt2 build outside the overlap, then run two stages under the
# 2816 MiB aggregate cap. The measured phase peaks give these budgets:
#   1. Link and instrumented self-host alongside ordinary self-host:
#      1155 MB + 1103 MB = 2153 MiB, leaving 663 MiB.
#   2. Compiler check alongside the inline-test batch:
#      1944 MB + 153 MB = 2000 MiB, leaving 816 MiB.
# The barrier keeps the compiler check and instrumented self-host apart.
# On contended runners their peaks can coincide and sum to 2956 MiB.
run_instrumented_selfhost() {
    assemble_and_link "$COMPILER" arena-sanitizer-compiler "$WORKDIR/sanitized.s" \
        "$WORKDIR/sanitized.$NL_OBJ_EXT" "$WORKDIR/sanitized$NL_BIN_EXT" \
        > "$WORKDIR/link.stdout"

    # shellcheck disable=SC2046
    bounded selfhost-instrumented "$SANITIZED" compile src/main.tl \
        -o "$WORKDIR/selfhost-instrumented.s" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib --stdlib-root src \
        --opt-level 1 --no-prebuilt-stdlib
}

run_inline_tests() {
    find stdlib -name '*.tl' ! -path 'stdlib/tests/*' | LC_ALL=C sort | while read -r source; do
        if grep -Eq '\((test|cfg test)[[:space:])]' "$source"; then
            printf '%s\n' "$source"
        fi
    done > "$WORKDIR/inline-tests.txt"
    [ -s "$WORKDIR/inline-tests.txt" ] || fail "no stdlib inline-test files found"
    bounded inline-test-batch "$SANITIZED" test --check \
        --batch "$WORKDIR/inline-tests.txt" --stdlib-root stdlib --stdlib-root src
    grep -E '^TypeLisp test batch typecheck passed: [0-9]+ test\(s\) in [0-9]+ file\(s\)$' \
        "$WORKDIR/inline-test-batch.stdout" >/dev/null ||
        fail "instrumented inline-test batch did not pass"
}

run_ordinary_selfhost() {
    # shellcheck disable=SC2046
    bounded selfhost-ordinary "$COMPILER" compile src/main.tl \
        -o "$WORKDIR/selfhost-ordinary.s" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib --stdlib-root src \
        --opt-level 1 --no-prebuilt-stdlib
}

run_compiler_check() {
    bounded check-compiler "$SANITIZED" check src/main.tl \
        --stdlib-root stdlib --stdlib-root src
    grep -Fx 'Type checking passed!' "$WORKDIR/check-compiler.stdout" >/dev/null ||
        fail "instrumented check of the compiler did not pass"
}

# POSIX wait takes one PID at a time. Notify the stage on either failure so
# it can exit promptly and the enclosing cgroup can stop the other branch.
run_parallel_branch() {
    "$1" &
    wait "$!" || {
        _branch_status=$?
        echo "[arena-sanitizer] $1 failed with status $_branch_status" >&2
        kill -s USR1 "$$"
        return "$_branch_status"
    }
}

run_parallel_stage() {
    trap 'fail "parallel sanitizer workloads failed; artifacts: $WORKDIR"' USR1
    run_parallel_branch "$1" &
    _first_branch_pid=$!
    run_parallel_branch "$2" &
    _second_branch_pid=$!
    wait "$_first_branch_pid"
    wait "$_second_branch_pid"
    trap - USR1
}

if [ "${1:-}" = --internal-overlap ]; then
    run_parallel_stage run_instrumented_selfhost run_ordinary_selfhost
    run_parallel_stage run_compiler_check run_inline_tests
    exit 0
fi

for payload in \
    target/embedded-stdlib-tlci/stdlib.tlci \
    target/embedded-stdlib-tlci/stdlib.tlci.tlch \
    target/embedded-stdlib-tlci/modules.txt \
    target/embedded-stdlib-tlci/prelude-surface-linux.rodata \
    target/embedded-stdlib-tlci/source-hash.txt; do
    [ -s "$payload" ] || fail "validated embedded tlci input is missing: $payload"
done
PRODUCER_IDENTITY=$("$COMPILER" --producer-identity 2>/dev/null) ||
    fail "compiler reported no producer identity"
printf '%s\n' "$PRODUCER_IDENTITY" | grep -Eq '^[0-9a-f]{40}$' ||
    fail "compiler reported malformed producer identity: $PRODUCER_IDENTITY"
mkdir -p target/build-stage0
COMPILER_COMMIT=$("$COMPILER" --version | awk 'NR == 1 && $1 == "typelisp" { print $2 }')
printf '%s\n' "$COMPILER_COMMIT" | grep -Eq '^[0-9a-f]{40}$' ||
    fail "compiler reported malformed commit: $COMPILER_COMMIT"
printf '%s' "$COMPILER_COMMIT" > target/build-stage0/git-hash.txt
printf '%s' "$PRODUCER_IDENTITY" > target/build-stage0/tree-hash.txt

# native_target_cfg_args emits only fixed, whitespace-free flag tokens.
# shellcheck disable=SC2046
bounded build-instrumented "$COMPILER" compile src/main.tl \
    -o "$WORKDIR/sanitized.s" --target "$NL_BOOTSTRAP_TARGET" \
    $(native_target_cfg_args) --cfg compiler-build-identity \
    --cfg embedded-stdlib-tlci --cfg compiler-arena-sanitizer \
    --stdlib-root stdlib --stdlib-root src --opt-level 2
grep -F 'call tl_arena_sanitize_enable' "$WORKDIR/sanitized.s" >/dev/null ||
    fail "instrumented compiler does not enable the arena sanitizer"

# Both lanes already sample their individual workloads. Apply the aggregate
# cap directly to their enclosing cgroup so a third sampler does not compete
# with the compilers. The kernel still accounts for every descendant.
. "$ROOT/scripts/lib-linux-memory-limit.sh"
overlap_peak="$WORKDIR/overlap.peak"
if ! TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE="$overlap_peak" \
    linux_memory_limit_run "$((OVERLAP_LIMIT_MIB * 1024 * 1024))" \
        "$ROOT/scripts/verify-arena-sanitizer-selfhost.sh" --internal-overlap; then
    fail "parallel sanitizer workloads failed ($LINUX_MEMORY_LIMIT_REASON); artifacts: $WORKDIR"
fi
read -r overlap_peak_bytes < "$overlap_peak" || fail "sanitizer overlap produced no peak memory evidence"
case "$overlap_peak_bytes" in
    "" | 0 | *[!0-9]*) fail "sanitizer overlap produced malformed peak memory evidence" ;;
esac
echo "[arena-sanitizer] overlap: peak_memory_bytes=$overlap_peak_bytes"
cmp "$WORKDIR/selfhost-instrumented.s" "$WORKDIR/selfhost-ordinary.s" ||
    fail "instrumented self-compile emitted different assembly"

# The optimized program's owner is released after each job's backend or IR
# render (#8408). Repeated opt2 jobs in one process, a Windows COFF batch that
# ends in a backend error and an IR dump must not read a released owner, and
# each artifact must equal the ordinary compiler's.
BATCH_DIR="$WORKDIR/optimize-output"
rm -rf "$BATCH_DIR"
mkdir -p "$BATCH_DIR"
printf '(define (main) : i64 (unsafe (syscall 39)))\n' > "$BATCH_DIR/backend-error.tl"
for name in ir_dump_layout_facts optimizer_fold; do
    cp "tests/golden/$name.tl" "$BATCH_DIR/$name.tl"
    "$COMPILER" compile "$BATCH_DIR/$name.tl" -o "$BATCH_DIR/$name.ordinary.s" \
        --opt-level 2 --stdlib-root stdlib --no-prebuilt-stdlib ||
        fail "ordinary compile of $name failed"
done
printf '%s\n' \
    "$BATCH_DIR/ir_dump_layout_facts.tl|$BATCH_DIR/ir_dump_layout_facts.batch.s" \
    "$BATCH_DIR/optimizer_fold.tl|$BATCH_DIR/optimizer_fold.batch.s" \
    "$BATCH_DIR/ir_dump_layout_facts.tl|$BATCH_DIR/ir_dump_layout_facts.again.s" \
    > "$BATCH_DIR/linux.batch"
bounded optimize-output-batch "$SANITIZED" compile --batch "$BATCH_DIR/linux.batch" \
    --opt-level 2 --verify-ir --stdlib-root stdlib --no-prebuilt-stdlib
for name in ir_dump_layout_facts.batch ir_dump_layout_facts.again optimizer_fold.batch; do
    cmp "$BATCH_DIR/${name%.*}.ordinary.s" "$BATCH_DIR/$name.s" ||
        fail "instrumented batch job $name emitted different assembly"
done
# The COFF batch stops at its first failed job, so the backend error comes last.
printf '%s\n' \
    "$BATCH_DIR/ir_dump_layout_facts.tl|$BATCH_DIR/ir_dump_layout_facts.obj|$BATCH_DIR/ir_dump_layout_facts.win.s" \
    "$BATCH_DIR/optimizer_fold.tl|$BATCH_DIR/optimizer_fold.obj|$BATCH_DIR/optimizer_fold.win.s" \
    "$BATCH_DIR/backend-error.tl|$BATCH_DIR/backend-error.obj|$BATCH_DIR/backend-error.s" \
    > "$BATCH_DIR/windows.batch"
_windows_status=0
"$ROOT/scripts/run-memory-bounded.sh" --limit-mib "$LIMIT_MIB" \
    --timeout-seconds 1800 --report "$BATCH_DIR/windows.report" \
    -- "$SANITIZED" compile --batch "$BATCH_DIR/windows.batch" \
    --target windows-x86_64 --opt-level 2 --verify-ir --stdlib-root stdlib \
    --no-prebuilt-stdlib --windows-coff-plan "$BATCH_DIR/windows.plan" \
    > "$BATCH_DIR/windows.stdout" 2> "$BATCH_DIR/windows.stderr" || _windows_status=$?
[ "$_windows_status" -eq 1 ] ||
    fail "instrumented Windows batch with a backend error exited $_windows_status; artifacts: $BATCH_DIR"
grep -F E0722 "$BATCH_DIR/windows.stderr" >/dev/null ||
    fail "instrumented Windows batch lost its backend error; artifacts: $BATCH_DIR"
[ -s "$BATCH_DIR/ir_dump_layout_facts.obj" ] && [ -s "$BATCH_DIR/optimizer_fold.obj" ] ||
    fail "instrumented Windows batch did not emit the jobs before its backend error"
bounded optimize-output-dump-ir "$SANITIZED" compile "$BATCH_DIR/ir_dump_layout_facts.tl" \
    --dump-ir --verify-ir --opt-level 2 -o "$BATCH_DIR/ir_dump_layout_facts.ir" \
    --stdlib-root stdlib --no-prebuilt-stdlib
"$COMPILER" compile "$BATCH_DIR/ir_dump_layout_facts.tl" --dump-ir --opt-level 2 \
    -o "$BATCH_DIR/ir_dump_layout_facts.ordinary.ir" --stdlib-root stdlib \
    --no-prebuilt-stdlib || fail "ordinary IR dump failed"
cmp "$BATCH_DIR/ir_dump_layout_facts.ordinary.ir" "$BATCH_DIR/ir_dump_layout_facts.ir" ||
    fail "instrumented IR dump differs from the ordinary compiler's"

echo "arena sanitizer self-host passed: compiler check, identical opt1 self-compile, $(wc -l < "$WORKDIR/inline-tests.txt" | tr -d ' ') inline-test files in one session"
