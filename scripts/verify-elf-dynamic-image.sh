#!/bin/sh
# Dynamic image oracle (#8298). This linker writes a PIE against the host's
# libc and a DSO against a GNU-linked provider; the PIE must run with its
# expected exit status, the DSO must link with the system gcc/ld and load
# with dlopen, and readelf's view of both must show the loader structure:
# PT_INTERP before every PT_LOAD (executable only), PT_DYNAMIC, PT_GNU_RELRO,
# DT_NEEDED, BIND_NOW/NOW(/PIE), DT_DEBUG only in the executable, DT_SONAME
# only in the DSO, GOT/PLT and copy relocations and versioned imports. The
# writer itself has passed each image through the #7447 validator. Objects
# built with default flags (unwind tables, __thread data) link and run too:
# PT_GNU_EH_FRAME, PT_TLS and the TLS relocations (#11280).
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

# Default-flag gcc and clang PIEs (#11280): unwind tables, their own
# __thread data and initial-exec access to a GNU-linked DSO's, a second
# thread starting from the TLS template, and an _Unwind_Backtrace walk through
# PT_GNU_EH_FRAME. The -fPIC objects take the general- and local-dynamic
# sequences, which the PIE relaxes, so no __tls_get_addr call remains.
CLANG=$(command -v clang || true)
[ -n "$CLANG" ] || CLANG=/usr/lib/llvm-18/bin/clang
[ -x "$CLANG" ] || fail "clang is not installed"
LIBGCC_S=$(gcc -print-file-name=libgcc_s.so.1)
[ -f "$LIBGCC_S" ] || fail "gcc finds no libgcc_s.so.1 ($LIBGCC_S)"
gcc -O1 -fPIC -c -x c "$SRC/dynamic-tls-provider.c.in" -o "$WORK/tlsprov.o"
ld -shared "$WORK/tlsprov.o" -soname libtlsprov.so -o "$WORK/libtlsprov.so"
for cc in gcc "$CLANG"; do
    for pic in "" -fPIC; do
        name=tls-$(basename "$cc")$pic
        "$cc" -O1 $pic -c -x c "$SRC/dynamic-tls-run.c.in" -o "$WORK/$name.o"
        "$WORK/oracle" --dynamic-link pie "$WORK/$name" _start "$WORK/$name.o" \
            "$LIBC" "$LDSO" "$WORK/libtlsprov.so" "$LIBGCC_S"
        status=0
        LD_LIBRARY_PATH="$WORK" "$WORK/$name" > "$WORK/$name.out" || status=$?
        [ "$status" -eq 42 ] \
            || fail "$name exited with $status, expected 42: $(cat "$WORK/$name.out")"
        readelf -lW -r --dyn-syms "$WORK/$name" > "$WORK/$name.readelf"
        expect "$WORK/$name.readelf" '^  TLS +0x'
        expect "$WORK/$name.readelf" '^  GNU_EH_FRAME +0x'
        expect "$WORK/$name.readelf" 'R_X86_64_TPOFF64 .* prov_tls'
        reject "$WORK/$name.readelf" 'R_X86_64_DTP|__tls_get_addr'
    done
done

# Default-flag gcc and clang DSOs (#11280): general-dynamic access to an
# exported __thread variable, local-dynamic and initial-exec (DF_STATIC_TLS)
# access to local ones, .data.rel.ro under PT_GNU_RELRO and an unwinder walk
# through the DSO's PT_GNU_EH_FRAME, used by a system-linked executable that
# reads the DSO's variable by initial-exec access. The checked-in object of
# the same source carries GNU SFrame v3 (tests/fixtures/elf-dynamic-image):
# PT_GNU_SFRAME.
tls_dso() {
    "$WORK/oracle" --dynamic-link dso "$1/libdyn.so.1" - "$1/lib.o" "$LIBC" "$LDSO" \
        "$LIBGCC_S"
    readelf -lW -S -d -r --dyn-syms "$1/libdyn.so.1" > "$1/dso.readelf"
    expect "$1/dso.readelf" '^  TLS +0x'
    expect "$1/dso.readelf" '^  GNU_EH_FRAME +0x'
    expect "$1/dso.readelf" '\(FLAGS\) +BIND_NOW STATIC_TLS'
    expect "$1/dso.readelf" 'R_X86_64_DTPMOD64 .* lib_tls'
    expect "$1/dso.readelf" 'R_X86_64_DTPOFF64 .* lib_tls'
    expect "$1/dso.readelf" 'R_X86_64_TPOFF64'
    expect "$1/dso.readelf" 'TLS +GLOBAL DEFAULT +[0-9]+ lib_tls'
    expect "$1/dso.readelf" '\] \.data\.rel\.ro +PROGBITS'
    gcc -O1 -x c "$SRC/dynamic-tls-user.c.in" -x none -o "$1/user" "$1/libdyn.so.1" \
        -Wl,-rpath-link,"$1"
    status=0
    LD_LIBRARY_PATH="$1" "$1/user" || status=$?
    [ "$status" -eq 53 ] || fail "$(basename "$1") user exited with $status, expected 53"
}
for cc in gcc "$CLANG"; do
    dir="$WORK/tls-dso-$(basename "$cc")"
    mkdir -p "$dir"
    "$cc" -O1 -fPIC -c -x c "$SRC/dynamic-tls-lib.c.in" -o "$dir/lib.o"
    tls_dso "$dir"
done
mkdir -p "$WORK/tls-dso-sframe"
cp tests/fixtures/elf-dynamic-image/tls-lib-sframe.o.in "$WORK/tls-dso-sframe/lib.o"
tls_dso "$WORK/tls-dso-sframe"
expect "$WORK/tls-dso-sframe/dso.readelf" '^  GNU_SFRAME +0x'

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

# GOTPCRELX relaxation (#8294) and .rela.dyn order (#8295): a clang -fPIE -O2
# -fno-plt object reaches its own `counter`, `bump` and `tail` through the GOT
# and libc's `stdout`, `fwrite`, `fflush` and `exit` too. The local accesses
# relax to lea, addr32 call and jmp; nop, the imports keep GLOB_DAT slots, and
# the two local data words are the RELATIVE rows DT_RELACOUNT counts. The same
# object also links as a lazy PIE, and the libc PIE above as a lazy PIE whose
# PLT ld.so resolves on first call.
command -v objdump >/dev/null 2>&1 || fail "objdump is not installed"
"$CLANG" -fPIE -O2 -fno-plt -fno-asynchronous-unwind-tables -c -x c \
    "$SRC/dynamic-gotpcrelx.c.in" -o "$WORK/gotpcrelx.o"
"$CLANG" -fPIE -O2 -fno-asynchronous-unwind-tables -c -x c \
    "$SRC/dynamic-gotpcrelx-defs.c.in" -o "$WORK/gotpcrelx-defs.o"
objdump -dr "$WORK/gotpcrelx.o" > "$WORK/gotpcrelx.o.dis"
for want in 'GOTPCRELX[[:space:]]+tail' 'REX_GOTPCRELX[[:space:]]+counter' \
    'GOTPCRELX[[:space:]]+bump' 'REX_GOTPCRELX[[:space:]]+stdout' \
    'GOTPCRELX[[:space:]]+exit'; do
    expect "$WORK/gotpcrelx.o.dis" "R_X86_64_$want"
done
for mode in pie pie-lazy; do
    "$WORK/oracle" --dynamic-link "$mode" "$WORK/gotpcrelx-$mode" _start \
        "$WORK/gotpcrelx.o" "$WORK/gotpcrelx-defs.o" "$LIBC" "$LDSO"
    status=0
    "$WORK/gotpcrelx-$mode" > "$WORK/gotpcrelx-$mode.out" || status=$?
    [ "$status" -eq 42 ] || fail "GOTPCRELX $mode exited with $status, expected 42"
    printf 'gotpcrelx: local relaxed, imports through the GOT\n' \
        | cmp -s - "$WORK/gotpcrelx-$mode.out" || fail "GOTPCRELX $mode output differs"
    objdump -d "$WORK/gotpcrelx-$mode" > "$WORK/gotpcrelx-$mode.dis"
    # jmp *tail, mov counter and call *bump relaxed; call *fwrite kept.
    expect "$WORK/gotpcrelx-$mode.dis" 'e9( [0-9a-f]{2}){4}[[:space:]]+jmp[[:space:]]'
    expect "$WORK/gotpcrelx-$mode.dis" '48 8d 05( [0-9a-f]{2}){4}[[:space:]]+lea[[:space:]]'
    expect "$WORK/gotpcrelx-$mode.dis" '67 e8( [0-9a-f]{2}){4}[[:space:]]+addr32 call[[:space:]]'
    expect "$WORK/gotpcrelx-$mode.dis" 'ff 15( [0-9a-f]{2}){4}[[:space:]]+call[[:space:]]+\*'
    readelf -lW -d -r "$WORK/gotpcrelx-$mode" > "$WORK/gotpcrelx-$mode.readelf"
    expect "$WORK/gotpcrelx-$mode.readelf" '\(RELACOUNT\) +2$'
    expect "$WORK/gotpcrelx-$mode.readelf" 'contains 6 entries'
    awk '/R_X86_64_/ { print $3 }' "$WORK/gotpcrelx-$mode.readelf" | tr '\n' ' ' \
        > "$WORK/gotpcrelx-$mode.kinds"
    expect "$WORK/gotpcrelx-$mode.kinds" '^R_X86_64_RELATIVE R_X86_64_RELATIVE( R_X86_64_GLOB_DAT){4} $'
    expect "$WORK/gotpcrelx-$mode.readelf" 'R_X86_64_GLOB_DAT .* stdout@GLIBC_2\.2\.5'
    expect "$WORK/gotpcrelx-$mode.readelf" 'R_X86_64_GLOB_DAT .* exit@GLIBC_2\.2\.5'
done
reject "$WORK/gotpcrelx-pie-lazy.readelf" 'GNU_RELRO|BIND_NOW|Flags: NOW'
"$WORK/oracle" --dynamic-link pie-lazy "$WORK/lazy" _start "$WORK/run.o" "$LIBC" "$LDSO"
status=0
"$WORK/lazy" > "$WORK/lazy.out" || status=$?
[ "$status" -eq 42 ] || fail "lazy PIE exited with $status, expected 42"
cmp -s "$WORK/run.out" "$WORK/lazy.out" || fail "lazy PIE output differs"
readelf -lW -d -r "$WORK/lazy" > "$WORK/lazy.readelf"
expect "$WORK/lazy.readelf" 'R_X86_64_JUMP_SLOT +0+ puts@GLIBC_2\.2\.5'
expect "$WORK/lazy.readelf" '\(PLTGOT\)'
reject "$WORK/lazy.readelf" 'GNU_RELRO|BIND_NOW|Flags: NOW'

# Linker boundaries (#11290): a weak `__start_mysec` names the image's start of
# the C-identifier section `mysec`, as GNU ld defines it.
gcc -O1 -fPIE -fno-asynchronous-unwind-tables -c -x c "$SRC/dynamic-start-stop.c.in" \
    -o "$WORK/start-stop.o"
"$WORK/oracle" --dynamic-link pie "$WORK/start-stop" _start "$WORK/start-stop.o" "$LIBC" "$LDSO"
status=0
"$WORK/start-stop" || status=$?
[ "$status" -eq 7 ] || fail "__start_mysec PIE exited with $status, expected 7"
echo "ELF dynamic image oracle: PIE and DSO images, with TLS and unwind tables, load and run."
