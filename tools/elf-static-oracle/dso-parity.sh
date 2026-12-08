#!/bin/sh
# DSO provider selection parity with GNU ld (#8293): link a small C program
# against the host's glibc development files with GNU ld, then run the
# oracle's --dso-select on the same ordered inputs and require the same
# DT_NEEDED list and the same Verneed set per provider. A deliberately
# different reference must be rejected. Skips only when the host lacks the
# GNU toolchain or glibc's libc.so linker script; a mismatch always fails.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
case "$TL" in */*) ;; *) TL=$(command -v "$TL");; esac
case "$TL" in /*) ;; *) TL="$ROOT/$TL";; esac
skip() { echo "dso-parity: skipped: $*"; exit 0; }
for tool in cc ld; do
    command -v "$tool" >/dev/null 2>&1 || skip "no $tool on PATH"
done
script=$(cc -print-file-name=libc.so)
[ -f "$script" ] || skip "no glibc libc.so development input"
grep -q '^GROUP' "$script" || skip "$script is not a GNU ld script (not glibc)"
crt() {
    path=$(cc -print-file-name="$1")
    [ -f "$path" ] || skip "no $1"
    echo "$path"
}
scrt1=$(crt Scrt1.o); crti=$(crt crti.o); crtn=$(crt crtn.o)
begin=$(crt crtbeginS.o); end=$(crt crtendS.o)
# The script's own inputs are the profile's declared files.
profile=$(sed -n 's/^GROUP *(\(.*\))[[:space:]]*$/\1/p' "$script" |
    tr '()' '  ' | tr ' ' '\n' | grep '^/' || true)
[ -n "$profile" ] || skip "$script names no absolute GROUP inputs"
loader=$(printf '%s\n' "$profile" | grep 'ld-linux' | head -n 1)
[ -n "$loader" ] || skip "$script names no AS_NEEDED loader"
WORK="$ROOT/target/exp/elf-dso-parity"
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXXXX")
trap 'rm -rf "$RUN"' EXIT
cat > "$RUN/main.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
static void bye(void) { puts("bye"); }
int main(int argc, char **argv) {
    (void)argv;
    atexit(bye);
    printf("%d\n", argc);
    return 0;
}
C
cc -O1 -fPIE -c "$RUN/main.c" -o "$RUN/main.o"
ld -pie -dynamic-linker "$loader" -o "$RUN/gnu" \
    "$scrt1" "$crti" "$begin" "$RUN/main.o" "$script" "$end" "$crtn"
"$RUN/gnu" a b | grep -qx 3
"$TL" build src/tests/linker_elf_dso_select_parity.tl --stdlib-root src \
    --stdlib-root stdlib -o "$RUN/oracle"
# shellcheck disable=SC2086
"$RUN/oracle" --dso-select "$RUN/gnu" \
    "$scrt1" "$crti" "$begin" "$RUN/main.o" "$script" "$end" "$crtn" \
    -- $profile > "$RUN/select.out"
cat "$RUN/select.out"
grep -qx 'dso-select parity: ok' "$RUN/select.out"
grep -q '^trace dropped .*ld-linux.*: AS_NEEDED' "$RUN/select.out"
grep -q '^trace pulled .*libc_nonshared.a member [0-9]* for atexit$' "$RUN/select.out"
# The loader linked outside AS_NEEDED adds a DT_NEEDED the selection lacks.
ld -pie -dynamic-linker "$loader" -o "$RUN/different" \
    "$scrt1" "$crti" "$begin" "$RUN/main.o" "$script" "$loader" "$end" "$crtn"
status=0
# shellcheck disable=SC2086
"$RUN/oracle" --dso-select "$RUN/different" \
    "$scrt1" "$crti" "$begin" "$RUN/main.o" "$script" "$end" "$crtn" \
    -- $profile > "$RUN/different.out" 2>&1 || status=$?
[ "$status" -ne 0 ] || { echo 'dso-parity: a different DT_NEEDED list was accepted' >&2; exit 1; }
grep -q 'GNU ld' "$RUN/different.out"
echo 'dso-parity: ok'
