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
# build-instrumented alone peaks near 2.37 GiB, so selfhost-ordinary (~1.05 GiB)
# cannot overlap with the opt2 compile inside the 2816 MiB gate reservation.
# Instead, overlap assemble_and_link with selfhost-ordinary inside the cgroup:
#   - Branch A: assemble_and_link -> selfhost-instrumented -> inline-test-batch
#   - Branch B: selfhost-ordinary -> wait for $SANITIZED -> check-compiler
READY_FILE="$WORKDIR/sanitized.ready"

publish_sanitized_ready() {
    printf '%s\n' "$1" > "$READY_FILE.tmp"
    mv "$READY_FILE.tmp" "$READY_FILE"
}

run_instrumented_workloads() {
    _sanitized_ok=0
    trap '[ "$_sanitized_ok" -eq 1 ] || publish_sanitized_ready fail' EXIT
    assemble_and_link "$COMPILER" arena-sanitizer-compiler "$WORKDIR/sanitized.s" \
        "$WORKDIR/sanitized.$NL_OBJ_EXT" "$WORKDIR/sanitized$NL_BIN_EXT" \
        > "$WORKDIR/link.stdout"
    _sanitized_ok=1
    publish_sanitized_ready ok
    trap - EXIT

    # shellcheck disable=SC2046
    bounded selfhost-instrumented "$SANITIZED" compile src/main.tl \
        -o "$WORKDIR/selfhost-instrumented.s" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib --stdlib-root src \
        --opt-level 1 --no-prebuilt-stdlib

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

run_check_and_reference() {
    # shellcheck disable=SC2046
    bounded selfhost-ordinary "$COMPILER" compile src/main.tl \
        -o "$WORKDIR/selfhost-ordinary.s" --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) --stdlib-root stdlib --stdlib-root src \
        --opt-level 1 --no-prebuilt-stdlib

    while [ ! -f "$READY_FILE" ]; do
        sleep 0.1
    done
    read -r _ready_state < "$READY_FILE" || _ready_state=fail
    [ "$_ready_state" = ok ] || fail "instrumented compiler link failed before check-compiler"

    bounded check-compiler "$SANITIZED" check src/main.tl \
        --stdlib-root stdlib --stdlib-root src
    grep -Fx 'Type checking passed!' "$WORKDIR/check-compiler.stdout" >/dev/null ||
        fail "instrumented check of the compiler did not pass"
}

if [ "${1:-}" = --internal-overlap ]; then
    rm -f "$READY_FILE" "$READY_FILE.tmp"
    run_instrumented_workloads &
    instrumented_pid=$!
    run_check_and_reference &
    reference_pid=$!
    instrumented_status=0
    reference_status=0
    wait "$instrumented_pid" || instrumented_status=$?
    wait "$reference_pid" || reference_status=$?
    [ "$instrumented_status:$reference_status" = 0:0 ] || fail "parallel sanitizer workloads failed"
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

echo "arena sanitizer self-host passed: compiler check, identical opt1 self-compile, $(wc -l < "$WORKDIR/inline-tests.txt" | tr -d ' ') inline-test files in one session"
