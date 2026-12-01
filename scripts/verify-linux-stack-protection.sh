#!/usr/bin/env sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
. "$ROOT/scripts/lib-linux-entry.sh"
stdlib_archive_resolve_triple x86_64-unknown-linux-gnu "$COMPILER"
link_linux_bin() {
    _llb_asm=$1
    _llb_obj=$2
    _llb_bin=$3
    _llb_archive=$(linux_stdlib_archive_for_asm "$_llb_asm" "$COMPILER")
    if [ -n "$_llb_archive" ]; then
        ld -e _tl_start -z noexecstack --gc-sections -z start-stop-gc "$_llb_obj" \
            --start-group "$_llb_archive" --end-group -o "$_llb_bin"
    else
        ld -e _tl_start "$_llb_obj" -o "$_llb_bin"
    fi
}
[ "$(uname -s)" = Linux ] || fail "Linux stack verification requires Linux"
for tool in as ld objcopy objdump gdb; do
    command -v "$tool" >/dev/null || fail "Linux stack verification requires $tool"
done
WORK=${TYPELISP_STACK_PROTECTION_WORK:-"$ROOT/target/linux-stack-protection"}
mkdir -p "$WORK"
. "$ROOT/scripts/lib-fixture-inventory.sh"
fixture_inventory_load tests/fixtures/linux-stack-protection.fixtures.cases "$WORK/fixtures.tsv"
ulimit -c 0
bounded_with_timeout() {
    timeout_seconds=$1
    name=$2
    cap=$3
    shift 3
    env -u BASH_ENV "$ROOT/scripts/run-memory-bounded.sh" \
        --limit-mib "$cap" --timeout-seconds "$timeout_seconds" --report "$WORK/$name.memory" \
        -- env -u BASH_ENV "$@"
}
bounded() {
    bounded_with_timeout 120 "$@"
}
. "$ROOT/scripts/lib-bounded-pool.sh"
BOUNDED_POOL_LABEL=linux-stack
STACK_POOL="$WORK/pool"
STACK_QUEUE="$WORK/pool.queue"

run_stack_pool() {
    # Each cell has its own files. Admit at most three 2 GiB GDB sessions
    # or four smaller jobs within the gate's 6 GiB reservation.
    bounded_pool_init "$STACK_POOL" 6144 "$STACK_QUEUE"
    bounded_pool_start "$STACK_POOL" 4
    if ! bounded_pool_join "$STACK_POOL"; then
        while IFS='|' read -r job job_cap; do
            [ -f "$STACK_POOL/results/$job" ] || continue
            [ "$(cat "$STACK_POOL/results/$job")" != 0 ] || continue
            echo "[$BOUNDED_POOL_LABEL] $job failed (cap ${job_cap} MiB)" >&2
            cat "$WORK/$job.check.log" >&2
            if [ -f "$WORK/$job.gdb.log" ]; then
                cat "$WORK/$job.gdb.log" >&2
            fi
        done < "$STACK_QUEUE"
        exit 1
    fi
}

check_encoding() {
    stem=$1
    kind=${stem%-*}
    size=${stem##*-}
    bounded "$stem" "$2" "$WORK/oracle" "$kind" "$size" "$WORK/$stem.s" "$WORK/$stem.internal.o"
    objcopy -O binary --only-section=.text "$WORK/$stem.internal.o" "$WORK/$stem.bytes"
    as "$WORK/$stem.s" -o "$WORK/$stem.o"
    objcopy -O binary --only-section=.text "$WORK/$stem.o" "$WORK/$stem.assembled"
    cmp "$WORK/$stem.bytes" "$WORK/$stem.assembled"
    objdump -dr "$WORK/$stem.o" > "$WORK/$stem.dump"
}

bounded_pool_run_job() {
    {
        case "$1" in
            plan-* | transient-*) check_encoding "$@" ;;
            text-* | object-*) check_overflow "$@" ;;
        esac
    } > "$WORK/$1.check.log" 2>&1
}

# Building the oracle compiles the backend while other CI gates can be compiling.
bounded_with_timeout 300 oracle-build 6144 "$COMPILER" build tools/linux-stack-protection/main.tl \
    --stdlib-root stdlib --stdlib-root src --opt-level 1 -o "$WORK/oracle"
: > "$STACK_QUEUE"
for size in 0 128 4080 4096 4104 8192 8200 32760 32768 32776 65536 262144 1048576 1073741808 1073741824; do
    for kind in plan transient; do
        printf '%s|512\n' "$kind-$size" >> "$STACK_QUEUE"
    done
done
run_stack_pool
. "$ROOT/scripts/verify-linux-stack-combinations.sh"
"$WORK/oracle" generate-small "$WORK/small.tl"
fixture_inventory_require "$WORK/fixtures.tsv" tests/fixtures/linux_stack_large.tl
cp tests/fixtures/linux_stack_large.tl "$WORK/pic.tl"
bounded pic-large-compile 512 "$COMPILER" compile "$WORK/pic.tl" \
    --pic --opt-level 0 --stdlib-root stdlib --stdlib-root src -o "$WORK/pic.s"
grep -x '997:' "$WORK/pic.s" >/dev/null || fail "PIC finalizer omitted large-frame probes"
cat > "$WORK/overflow.gdb" <<'EOF'
set pagination off
set confirm off
set debuginfod enabled off
set disable-randomization off
handle SIGSEGV stop print pass
break *main
run
set $stack_low = (unsigned long)$rsp + 8 - 1073741824
delete breakpoints
continue
set $fault = (unsigned long)$_siginfo._sifields._sigfault.si_addr
printf "GUARD_FAULT=%d\n", $fault >= $stack_low - 65536 && $fault < $stack_low
printf "FAULT=%p LOW=%p PC=%p\n", $fault, $stack_low, $pc
info proc mappings
x/4i $pc
continue
EOF
observe_overflow() {
    cell=$1
    bounded "$cell-run" "$2" gdb -q -nx -batch -x "$WORK/overflow.gdb" --args "$WORK/$cell" \
        > "$WORK/$cell.gdb.log" 2>&1
    grep -F 'GUARD_FAULT=1' "$WORK/$cell.gdb.log" >/dev/null || fail "$cell missed its guard"
    grep -F 'terminated with signal SIGSEGV' "$WORK/$cell.gdb.log" >/dev/null || fail "$cell did not terminate through SIGSEGV"
    case "$cell" in
        *-large-*)
            grep -E '^=>.*testb.*\(%rsp\)' "$WORK/$cell.gdb.log" >/dev/null || fail "$cell faulted after its probe prologue"
            ;;
    esac
}
require_recursion() {
    awk '
        /<stack_dive>:/ {inside=1; next}
        inside && /^[[:xdigit:]]+ <[[:alpha:]_]/ {inside=0}
        inside && /call.*<stack_dive>/ {found=1}
        END {exit !found}
    ' "$1" || fail "missing recursive call inside stack_dive: $1"
}
check_overflow() {
    cell=$1
    opt=${cell##*-o}
    case "$cell" in
        *-small-*) source="$WORK/small.tl" ;;
        *-large-*)
            source=tests/fixtures/linux_stack_large.tl
            fixture_inventory_require "$WORK/fixtures.tsv" "$source"
            ;;
    esac
    if [ "${cell%%-*}" = text ]; then
        bounded "$cell-compile" 512 "$COMPILER" compile "$source" \
            --stdlib-root stdlib --stdlib-root src --opt-level "$opt" -o "$WORK/$cell.s"
        as "$WORK/$cell.s" -o "$WORK/$cell.o"
        link_linux_bin "$WORK/$cell.s" "$WORK/$cell.o" "$WORK/$cell"
        objdump -dr "$WORK/$cell" > "$WORK/$cell.dump"
        require_recursion "$WORK/$cell.dump"
        if [ "$source" = tests/fixtures/linux_stack_large.tl ]; then
            grep -x '997:' "$WORK/$cell.s" >/dev/null || fail "$cell lacks a probe loop"
        fi
    else
        # Use the same live local array for the in-process assembler witness.
        # The final emitter can keep a large expression tree in a small frame.
        bounded "$cell-compile" 512 "$WORK/oracle" object "$source" "$opt" "$WORK/$cell.o"
        ld -e _tl_start "$WORK/$cell.o" -o "$WORK/$cell"
        objdump -dr "$WORK/$cell" > "$WORK/$cell.dump"
        require_recursion "$WORK/$cell.dump"
    fi
    observe_overflow "$cell" "$2"
}
: > "$STACK_QUEUE"
for opt in 0 1 2; do
    for size in small large; do
        printf '%s|2048\n' "text-$size-o$opt" "object-$size-o$opt" >> "$STACK_QUEUE"
    done
done
run_stack_pool
for fixture in lifetime canary observations; do
    cell="worker-$fixture"
    fixture_inventory_require "$WORK/fixtures.tsv" "tests/fixtures/linux_stack_$fixture.tl"
    bounded "$cell-compile" 512 "$COMPILER" compile "tests/fixtures/linux_stack_$fixture.tl" \
        --stdlib-root stdlib --stdlib-root src --opt-level 2 -o "$WORK/$cell.s"
    as "$WORK/$cell.s" -o "$WORK/$cell.o"
    link_linux_bin "$WORK/$cell.s" "$WORK/$cell.o" "$WORK/$cell"
    status=0
    bounded "$cell-run" 2048 "$WORK/$cell" || status=$?
    [ "$status" -eq 42 ] || fail "$cell returned $status, expected 42"
done
. "$ROOT/scripts/verify-linux-stack-edges.sh"
echo "Linux stack protection: encoding boundaries, 12 full-size overflow cells, worker lifetime and edge witnesses passed"
