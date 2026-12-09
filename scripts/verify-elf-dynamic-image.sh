#!/bin/sh
# Dynamic image oracle (#8298). This linker writes a PIE against the host's
# libc and a DSO against a GNU-linked provider; the PIE must run with its
# expected exit status, the DSO must link with the system gcc/ld and load
# with dlopen, and readelf's view of both must show the loader structure:
# PT_INTERP before every PT_LOAD (executable only), PT_DYNAMIC, PT_GNU_RELRO,
# DT_NEEDED, BIND_NOW/NOW(/PIE), DT_DEBUG only in the executable, DT_SONAME
# only in the DSO, GOT/PLT and copy relocations and versioned imports. The
# writer itself has passed each image through the #7447 validator. An input
# with unwind tables, which the image cannot carry yet, must be rejected.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
WORK="$ROOT/target/exp/elf-dynamic-image"
rm -rf "$WORK"
mkdir -p "$WORK"
fail() {
    echo "ELF dynamic image oracle: $1" >&2
    exit 1
}

# A required gate: a missing tool or C library fails rather than skips.
for tool in gcc ld readelf cmp; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is not installed"
done
LIBC=$(gcc -print-file-name=libc.so.6)
LDSO=$(gcc -print-file-name=ld-linux-x86-64.so.2)
[ -f "$LIBC" ] || fail "gcc finds no glibc libc.so.6 ($LIBC)"
[ -f "$LDSO" ] || fail "gcc finds no ld-linux-x86-64.so.2 ($LDSO)"
[ -f /lib64/ld-linux-x86-64.so.2 ] || fail "no /lib64/ld-linux-x86-64.so.2 to run the PIE"
"$TL" build tools/elf-static-oracle/main.tl --stdlib-root tools/linker-bench \
    --stdlib-root src --stdlib-root stdlib -o "$WORK/oracle"
SRC=tools/elf-static-oracle

# $1: readelf output file; $2: an extended regular expression it must match.
expect() {
    grep -Eq -- "$2" "$1" || fail "$(basename "$1"): missing /$2/"
}

reject() {
    if grep -Eq -- "$2" "$1"; then fail "$(basename "$1"): unexpected /$2/"; fi
}

# PIE against libc: PLT, GOT and a symbolic data relocation. The object is
# PIC, so libc's `stdout` is read through the GOT rather than copied.
gcc -O1 -fPIC -fno-asynchronous-unwind-tables -c -x c "$SRC/dynamic-run.c.in" \
    -o "$WORK/run.o"
"$WORK/oracle" --dynamic-link pie "$WORK/run" _start "$WORK/run.o" "$LIBC" "$LDSO"
status=0
"$WORK/run" > "$WORK/run.out" || status=$?
[ "$status" -eq 42 ] || fail "PIE exited with $status, expected 42"
printf 'dynamic image: plt\ndynamic image: got\ndynamic image: data\n' \
    | cmp -s - "$WORK/run.out" || fail "PIE output differs"
readelf -lW -d -r --dyn-syms -V "$WORK/run" > "$WORK/run.readelf"
expect "$WORK/run.readelf" 'Elf file type is DYN'
expect "$WORK/run.readelf" 'Requesting program interpreter: /lib64/ld-linux-x86-64.so.2'
awk '/^  [A-Z_]+ / { print $1 }' "$WORK/run.readelf" | tr '\n' ' ' \
    > "$WORK/run.segments"
expect "$WORK/run.segments" '^PHDR INTERP LOAD LOAD (LOAD )?LOAD DYNAMIC GNU_STACK GNU_RELRO $'
expect "$WORK/run.readelf" '\(NEEDED\) +Shared library: \[libc\.so\.6\]'
expect "$WORK/run.readelf" '\(RUNPATH\) +Library runpath: \[\$ORIGIN/lib\]'
expect "$WORK/run.readelf" '\(DEBUG\)'
expect "$WORK/run.readelf" '\(FLAGS\) +BIND_NOW'
expect "$WORK/run.readelf" '\(FLAGS_1\) +Flags: NOW PIE'
expect "$WORK/run.readelf" '\(GNU_HASH\)'
expect "$WORK/run.readelf" '\(VERNEED\)'
reject "$WORK/run.readelf" '\(SONAME\)'
expect "$WORK/run.readelf" 'R_X86_64_JUMP_SLOT +0+ puts@GLIBC_2\.2\.5'
expect "$WORK/run.readelf" 'R_X86_64_GLOB_DAT +0+ puts@GLIBC_2\.2\.5'
expect "$WORK/run.readelf" 'R_X86_64_64 +0+ puts@GLIBC_2\.2\.5'
expect "$WORK/run.readelf" 'R_X86_64_GLOB_DAT +0+ stdout@GLIBC_2\.2\.5'
reject "$WORK/run.readelf" 'R_X86_64_COPY'
expect "$WORK/run.readelf" 'FUNC +GLOBAL DEFAULT +UND exit@GLIBC_2\.2\.5'
expect "$WORK/run.readelf" 'File: libc\.so\.6 +Cnt: 1'
expect "$WORK/run.readelf" 'Name: GLIBC_2\.2\.5 +Flags: none +Version: 2'

# The same program as a default (non-PIC) -fPIE object: `stdout` is read
# PC-relatively, so the image copies it with R_X86_64_COPY.
gcc -O1 -fPIE -fno-asynchronous-unwind-tables -c -x c "$SRC/dynamic-run.c.in" \
    -o "$WORK/copy.o"
"$WORK/oracle" --dynamic-link pie "$WORK/copy" _start "$WORK/copy.o" "$LIBC" "$LDSO"
status=0
"$WORK/copy" > "$WORK/copy.out" || status=$?
[ "$status" -eq 42 ] || fail "copy PIE exited with $status, expected 42"
cmp -s "$WORK/run.out" "$WORK/copy.out" || fail "copy PIE output differs"
readelf -lW -d -r --dyn-syms -V "$WORK/copy" > "$WORK/copy.readelf"
expect "$WORK/copy.readelf" 'R_X86_64_COPY .* stdout@GLIBC_2\.2\.5'
expect "$WORK/copy.readelf" 'OBJECT +GLOBAL DEFAULT +[0-9]+ stdout@GLIBC_2\.2\.5'

# Unwind tables are not written yet: an object with .eh_frame fails closed.
gcc -O1 -fPIE -c -x c "$SRC/dynamic-run.c.in" -o "$WORK/unwind.o"
if "$WORK/oracle" --dynamic-link pie "$WORK/unwind" _start "$WORK/unwind.o" \
    "$LIBC" "$LDSO" 2> "$WORK/unwind.err"; then
    fail "an object with .eh_frame linked"
fi
grep -q 'dynamic image: \.eh_frame: unwind tables are not written' "$WORK/unwind.err" \
    || fail "no .eh_frame diagnostic: $(cat "$WORK/unwind.err")"
[ ! -e "$WORK/unwind" ] || fail "a rejected link wrote an image"

# DSO against a GNU-linked provider, then linked and dlopened by the system.
gcc -O1 -fPIC -c -x c "$SRC/dynamic-provider.c.in" -o "$WORK/provider.o"
ld -shared "$WORK/provider.o" -soname libprov.so -o "$WORK/libprov.so"
gcc -O1 -fPIC -fno-asynchronous-unwind-tables -c -x c "$SRC/dynamic-lib.c.in" \
    -o "$WORK/lib.o"
"$WORK/oracle" --dynamic-link dso "$WORK/libdyn.so.1" - "$WORK/lib.o" "$WORK/libprov.so"
readelf -lW -d -r --dyn-syms -V "$WORK/libdyn.so.1" > "$WORK/dso.readelf"
expect "$WORK/dso.readelf" 'Elf file type is DYN'
reject "$WORK/dso.readelf" 'INTERP|\(DEBUG\)|PIE'
awk '/^  [A-Z_]+ / { print $1 }' "$WORK/dso.readelf" | tr '\n' ' ' \
    > "$WORK/dso.segments"
expect "$WORK/dso.segments" '^LOAD LOAD (LOAD )?LOAD DYNAMIC GNU_STACK GNU_RELRO $'
expect "$WORK/dso.readelf" '\(NEEDED\) +Shared library: \[libprov\.so\]'
expect "$WORK/dso.readelf" '\(SONAME\) +Library soname: \[libdyn\.so\.1\]'
expect "$WORK/dso.readelf" '\(FLAGS\) +BIND_NOW'
expect "$WORK/dso.readelf" '\(FLAGS_1\) +Flags: NOW$'
expect "$WORK/dso.readelf" 'R_X86_64_JUMP_SLOT .* prov_func'
expect "$WORK/dso.readelf" 'R_X86_64_GLOB_DAT .* prov_data'
expect "$WORK/dso.readelf" 'FUNC +GLOBAL PROTECTED +[0-9]+ lib_prot'
expect "$WORK/dso.readelf" 'OBJECT +GLOBAL DEFAULT +[0-9]+ lib_data'
reject "$WORK/dso.readelf" 'lib_hidden'
gcc -O1 -x c "$SRC/dynamic-lib-user.c.in" -o "$WORK/user" "-Wl,$WORK/libdyn.so.1" \
    -Wl,-rpath-link,"$WORK" -ldl
status=0
LD_LIBRARY_PATH="$WORK" "$WORK/user" "$WORK/libdyn.so.1" || status=$?
[ "$status" -eq 37 ] || fail "DSO user exited with $status, expected 37"

# A second link writes the same bytes.
"$WORK/oracle" --dynamic-link pie "$WORK/run.again" _start "$WORK/run.o" "$LIBC" "$LDSO"
cmp -s "$WORK/run" "$WORK/run.again" || fail "PIE bytes differ between identical links"
echo "ELF dynamic image oracle: PIE and DSO images load and run."
