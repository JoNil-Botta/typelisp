#!/usr/bin/env sh
# Linux regression for #10385: SIGTERM to a package build waiting on its host
# linker reaps the linker, removes the unpublished stage and exits 143. A
# retry links the same executable as a clean build.
# Run with TYPELISP_BIN set to a bootstrapped compiler.
set -eu
export LC_ALL=C

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='package link cancellation: '
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
REAL_CC=$(command -v cc) || fail "this regression requires a host C compiler driver"

WORK_ROOT="$ROOT/target/exp/package-link-cancellation"
mkdir -p "$WORK_ROOT"
WORK=$(mktemp -d "$WORK_ROOT/run.XXXXXX")
mkdir -p "$WORK/config/typelisp" "$WORK/tmp" "$WORK/pkg/src"
export XDG_CONFIG_HOME="$WORK/config"
export TMPDIR="$WORK/tmp"
printf '{"version":1,"jobs":1}\n' > "$XDG_CONFIG_HOME/typelisp/config.json"

# A native library selects the configured CRT driver instead of the
# in-process ELF linker.
cat > "$WORK/pkg/typelisp.pkg" <<'PKG'
(package (name "link_cancel") (version "1") (kind bin)
  (link (libraries "c")))
PKG
cat > "$WORK/pkg/src/main.tl" <<'TL'
(define (main) : i64 7)
TL

# The wrapper links for real, then keeps its own pid while it holds, so the
# gate can see whether the build reaped it.
cat > "$WORK/holding-cc" <<SH
#!/bin/sh
"$REAL_CC" "\$@" || exit \$?
printf '%s\n' "\$\$" > "$WORK/linker.pid.tmp"
mv "$WORK/linker.pid.tmp" "$WORK/linker.pid"
exec sleep 120
SH
chmod +x "$WORK/holding-cc"

out="$WORK/pkg/target/dev"
set -- "$COMPILER" build --manifest-path "$WORK/pkg/typelisp.pkg" --message-format json

TYPELISP_LINUX_CC="$REAL_CC" "$@" > "$WORK/reference.ndjson"
[ -f "$out/link_cancel" ] || fail "reference build did not produce the executable"
cp "$out/link_cancel" "$WORK/reference"
rm -rf "$WORK/pkg/target"

# `exec` keeps the build as the background job itself, so `$!` names it.
(exec env --default-signal=INT,TERM TYPELISP_LINUX_CC="$WORK/holding-cc" "$@" \
    > "$WORK/cancelled.ndjson" 2> "$WORK/cancelled.err") &
build=$!
attempt=0
while [ ! -s "$WORK/linker.pid" ]; do
    kill -0 "$build" 2>/dev/null || fail "build exited before the linker held"
    [ "$attempt" -lt 600 ] || { kill -KILL "$build"; fail "linker never held"; }
    sleep 0.1
    attempt=$((attempt + 1))
done
linker=$(cat "$WORK/linker.pid")
kill -TERM "$build"
status=0
wait "$build" || status=$?
[ "$status" = 143 ] || fail "cancelled build exited $status, expected 143"

# The build drains the linker before its signal is delivered; allow the
# kernel a moment to retire the zombie of an adopted descendant.
attempt=0
while kill -0 "$linker" 2>/dev/null; do
    [ "$attempt" -lt 30 ] || { kill -KILL "$linker"; fail "linker $linker survived cancellation"; }
    sleep 0.1
    attempt=$((attempt + 1))
done
for stage in "$out"/.t[0-9]*; do
    [ ! -e "$stage" ] || fail "cancelled build left staging $stage"
done
[ ! -e "$out/link_cancel" ] || fail "cancelled build published an executable"
if grep -F '"kind":"artifact"' "$WORK/cancelled.ndjson"; then
    fail "cancelled build reported an artifact"
fi

TYPELISP_LINUX_CC="$REAL_CC" "$@" > "$WORK/retry.ndjson"
cmp "$WORK/reference" "$out/link_cancel" || fail "retry linked a different executable"
for stage in "$out"/.t[0-9]*; do
    [ ! -e "$stage" ] || fail "retry left staging $stage"
done
status=0
"$out/link_cancel" || status=$?
[ "$status" = 7 ] || fail "retried executable exited $status, expected 7"

rm -rf "$WORK"
echo "package link cancellation passed"
