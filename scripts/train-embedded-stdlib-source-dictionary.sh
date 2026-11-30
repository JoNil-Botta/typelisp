#!/usr/bin/env sh
set -eu

# Retrain the shared dictionary every embedded stdlib source frame is coded
# after (src/compiler_embedded_stdlib_payload.tlsd) over the current sources.
# A stale dictionary only costs ratio. Pass `measure` to print the frame bytes
# of each candidate dictionary size instead of writing it.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-stage0.sh"
COMPILER=${TYPELISP_BIN:-$(resolve_stage0_compiler "$ROOT")}
exec "$COMPILER" run tools/embedded-stdlib-payload/dictionary.tl \
    --stdlib-root stdlib --stdlib-root src -- \
    stdlib src/compiler_embedded_stdlib_payload.tlsd "$@"
