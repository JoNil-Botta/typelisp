#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
configure_toolchain
gate_compiler
gate_compiler_absolute

WORKDIR="$ROOT/target/exp/process-containment/$HOST_OS"
mkdir -p "$WORKDIR"
WORKDIR=$(mktemp -d "$WORKDIR/run.XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT
BIN="$WORKDIR/containment$BIN_EXT"
CAPTURES="$WORKDIR/captures"
mkdir "$CAPTURES"

set -- --cfg process-linux-test-hooks
if [ "$HOST_OS" = windows ]; then
    set -- --cfg process-windows-test-hooks
fi
"$COMPILER" compile "$ROOT/tests/fixtures/process_containment.tl"     --target "$BOOTSTRAP_TARGET" --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT"     "$@" --verify-ir -o "$WORKDIR/containment.s"
assemble_and_link "$COMPILER" containment "$WORKDIR/containment.s"     "$WORKDIR/containment.$OBJ_EXT" "$BIN"

if [ "$HOST_OS" = windows ]; then
    CAPTURES_NATIVE=$(cygpath -aw "$CAPTURES")
else
    CAPTURES_NATIVE="$CAPTURES"
fi
TMP="$CAPTURES_NATIVE" TEMP="$CAPTURES_NATIVE"     scripts/run-memory-bounded.sh --limit-mib 128 --timeout-seconds 60     --report "$WORKDIR/containment.memory" --working-directory "$WORKDIR" -- "$BIN"
[ -z "$(ls -A "$CAPTURES")" ] || fail "containment fixture left a capture artifact"
echo "Process containment verification passed ($HOST_OS)"
