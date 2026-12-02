#!/bin/sh
# Extended RFC 7748 acceptance run. The ordinary gate stops at 1,000.
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$root"
. scripts/lib-gate.sh
gate_compiler
dir=target/exp/x25519-million
mkdir -p "$dir"
"$COMPILER" build tests/fixtures/x25519/iterate.tl --cfg test --stdlib-root stdlib --opt-level 2 --cfg x25519-million -o "$dir/iterate"
scripts/run-memory-bounded.sh --limit-mib 256 --timeout-seconds 3600 --report "$dir/memory.txt" -- "$dir/iterate"
