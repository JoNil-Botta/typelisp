#!/usr/bin/env sh
set -eu

# Exercise synchronous CreateProcess with real child handles and injected failures.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

GATE_FAIL_PREFIX='FAIL: '
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
[ "$NL_HOST_OS" = windows ] || fail "process runtime verification requires Windows"
configure_toolchain
gate_compiler
gate_compiler_absolute

WORKDIR="$ROOT/target/exp/process-runtime-windows"
mkdir -p "$WORKDIR"
CAPTURES=$(mktemp -d "$WORKDIR/captures.XXXXXX")
trap 'rmdir "$CAPTURES"' EXIT
SOURCE="$ROOT/tests/fixtures/process_runtime_windows.tl"

for mode in native faults; do
    set --
    if [ "$mode" = faults ]; then
        set -- --cfg process-windows-test-hooks
    fi
    ASM="$WORKDIR/$mode.s"
    BIN="$WORKDIR/$mode.exe"
    "$COMPILER" compile "$SOURCE" -o "$ASM" --verify-ir \
        --target windows-x86_64 --cfg windows --cfg target-windows --cfg os-windows \
        --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT" "$@" ||
        fail "$mode fixture compilation failed"
    assemble_and_link "$COMPILER" "$mode" "$ASM" "$WORKDIR/$mode.obj" "$BIN"

    set +e
    TMP=$(cygpath -aw "$CAPTURES") TEMP=$(cygpath -aw "$CAPTURES") "$BIN"
    status=$?
    set -e
    [ "$status" -eq 42 ] || fail "$mode fixture expected exit 42, got $status"
    [ -z "$(ls -A "$CAPTURES")" ] || fail "$mode fixture left a capture artifact"
done

echo "[process-runtime-windows] native and fault cases passed"
