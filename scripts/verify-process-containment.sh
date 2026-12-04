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
CAPTURES="$WORKDIR/captures"
mkdir "$CAPTURES"

if [ "$HOST_OS" = windows ]; then
    CAPTURES_NATIVE=$(cygpath -aw "$CAPTURES")
    FAULT_CFG=process-windows-test-hooks
else
    CAPTURES_NATIVE="$CAPTURES"
    FAULT_CFG=process-linux-test-hooks
fi

for fixture in process_containment process_bounded_capture; do
    for mode in native faults; do
        set --
        if [ "$mode" = faults ]; then
            set -- --cfg "$FAULT_CFG"
        fi
        case_name="$fixture-$mode"
        BIN="$WORKDIR/$case_name$BIN_EXT"
        "$COMPILER" compile "$ROOT/tests/fixtures/$fixture.tl" \
            --target "$BOOTSTRAP_TARGET" --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT" \
            "$@" --verify-ir -o "$WORKDIR/$case_name.s"
        assemble_and_link "$COMPILER" "$case_name" "$WORKDIR/$case_name.s" \
            "$WORKDIR/$case_name.$OBJ_EXT" "$BIN"

        TMP="$CAPTURES_NATIVE" TEMP="$CAPTURES_NATIVE" \
            scripts/run-memory-bounded.sh --limit-mib 128 --timeout-seconds 60 \
            --report "$WORKDIR/$case_name.memory" --working-directory "$WORKDIR" -- "$BIN"
        [ -z "$(ls -A "$CAPTURES")" ] || fail "$case_name left a capture artifact"
    done
done
echo "Process containment and bounded capture verification passed ($HOST_OS)"
