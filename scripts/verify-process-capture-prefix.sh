#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
configure_toolchain
gate_compiler
gate_compiler_absolute

WORKDIR="$ROOT/target/process-capture-prefix/$HOST_OS"
mkdir -p "$WORKDIR"
BIN="$WORKDIR/capture-prefix$BIN_EXT"

set --
if [ "$HOST_OS" = linux ]; then
    set -- --cfg process-linux-test-hooks
fi
"$COMPILER" compile "$ROOT/tests/fixtures/process_capture_prefix.tl" \
    --target "$BOOTSTRAP_TARGET" --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT" \
    "$@" -o "$WORKDIR/capture-prefix.s"
assemble_and_link "$COMPILER" capture-prefix "$WORKDIR/capture-prefix.s" \
    "$WORKDIR/capture-prefix.$OBJ_EXT" "$BIN"

status=0
scripts/run-memory-bounded.sh --limit-mib 128 --timeout-seconds 60 \
    --report "$WORKDIR/capture-prefix.memory" --working-directory "$WORKDIR" -- "$BIN" || status=$?
[ "$status" -eq 0 ] || fail "capture prefix fixture expected exit 0, got $status"
echo "Process capture prefix verification passed ($HOST_OS)"
