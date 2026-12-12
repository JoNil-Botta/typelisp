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
# Builds store sealed toolchain profiles under the user cache root: keep the
# gate's own.
XDG_CACHE_HOME="$WORK/cache"
export XDG_CACHE_HOME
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
"$WORK/oracle" --dynamic-link pie "$WORK/run" _start - "$WORK/run.o" "$LIBC" "$LDSO"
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
"$WORK/oracle" --dynamic-link pie "$WORK/copy" _start - "$WORK/copy.o" "$LIBC" "$LDSO"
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
        "$WORK/oracle" --dynamic-link pie "$WORK/$name" _start - "$WORK/$name.o" \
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
    "$WORK/oracle" --dynamic-link dso "$1/libdyn.so.1" - - "$1/lib.o" "$LIBC" "$LDSO" \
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
"$WORK/oracle" --dynamic-link dso "$WORK/libdyn.so.1" - - "$WORK/lib.o" "$WORK/libprov.so"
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
"$WORK/oracle" --dynamic-link pie "$WORK/run.again" _start - "$WORK/run.o" "$LIBC" "$LDSO"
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
    "$WORK/oracle" --dynamic-link "$mode" "$WORK/gotpcrelx-$mode" _start - \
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
"$WORK/oracle" --dynamic-link pie-lazy "$WORK/lazy" _start - "$WORK/run.o" "$LIBC" "$LDSO"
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
"$WORK/oracle" --dynamic-link pie "$WORK/start-stop" _start - "$WORK/start-stop.o" "$LIBC" "$LDSO"
status=0
"$WORK/start-stop" || status=$?
[ "$status" -eq 7 ] || fail "__start_mysec PIE exited with $status, expected 7"
# glibc C-runtime PIEs (#7042) through the dynamic link driver: Scrt1.o,
# crti.o, crtbeginS.o, the objects, glibc's libc.so linker script, crtendS.o
# and crtn.o, with the script's files declared as the profile's. Selection
# expands the script, pulls atexit's libc_nonshared.a member and drops the
# unused AS_NEEDED loader. ld.lld links the same inputs, and both images must
# run alike and agree on the dynamic tags, program header kinds, dynamic
# relocations, .dynsym and version needs.
LLD=$(command -v ld.lld || true)
[ -n "$LLD" ] || LLD=/usr/lib/llvm-18/bin/ld.lld
[ -x "$LLD" ] || fail "ld.lld is not installed"
crt() {
    path=$(gcc -print-file-name="$1")
    [ -f "$path" ] || fail "gcc finds no $1"
    echo "$path"
}
SCRT1=$(crt Scrt1.o); CRTI=$(crt crti.o); CRTN=$(crt crtn.o)
BEGIN=$(crt crtbeginS.o); END=$(crt crtendS.o); SCRIPT=$(crt libc.so)
grep -q '^GROUP' "$SCRIPT" || fail "$SCRIPT is not glibc's linker script"
PROFILE=$(sed -n 's/^GROUP *(\(.*\))[[:space:]]*$/\1/p' "$SCRIPT" | tr '()' '  ' \
    | tr ' ' '\n' | grep '^/' || true)
[ -n "$PROFILE" ] || fail "$SCRIPT names no absolute GROUP inputs"
# $1: an image; prints its normalized loader-facing view. Addresses are
# dropped and program header kinds compared as a set; PT_NOTE (ld.lld keeps
# crt1's .note.ABI-tag, which this linker drops), PT_GNU_PROPERTY (merging
# CET properties is #7390's; this linker drops .note.gnu.property, so it
# claims none) and PT_GNU_SFRAME (ld.lld 18 has no SFrame) are not compared. A copied DSO object is compared by the
# names defined at its copy: GNU ld, which this linker follows, names the
# first strong alias in R_X86_64_COPY and keeps each alias's DSO binding;
# ld.lld names the reference and binds it globally. In an ET_EXEC an undefined
# weak symbol that no dynamic relocation names (crtbegin.o's `_ITM_*` when it
# takes their addresses as immediates) is bound to zero: GNU ld, which this
# linker follows, leaves it out of .dynsym and ld.lld lists it, so such a row
# is not compared.
loader_view() {
    readelf -W -d "$1" | awk '
/^ 0x/ { tag=$2; v="" ; if (tag ~ /^\((NEEDED|RUNPATH|FLAGS|FLAGS_1|PLTREL)\)$/) { v=$0; sub(/^[^)]*\) +/, "", v) } print "D", tag, v }' | sort
    readelf -W -l "$1" | awk '/^  [A-Z_]+ / && $1 != "NOTE" && $1 != "GNU_PROPERTY" && $1 != "GNU_SFRAME" { print "P", $1 }' | sort -u
    readelf -W -r "$1" > "$1.relocs"
    awk '$3 == "R_X86_64_COPY" { print "R", $3; next }
        /R_X86_64_/ { print "R", $3, ($5 == "" ? "-" : $5) }' "$1.relocs" | sort
    readelf -W --dyn-syms "$1" | awk -v copies="$(awk '$3 == "R_X86_64_COPY" { print $1 }' "$1.relocs")" \
        -v named="$(awk '/R_X86_64_/ && $5 != "" { print $5 }' "$1.relocs")" '
BEGIN { n = split(copies, c, "\n"); for (i = 1; i <= n; i++) copy[c[i]] = 1
        n = split(named, r, "\n"); for (i = 1; i <= n; i++) relocated[r[i]] = 1 }
NR > 3 && $8 != "" && !($5 == "WEAK" && $7 == "UND" && !($8 in relocated)) {
    print "S", $4, (($2 in copy) ? "COPY" : $5), $6, ($7 == "UND" ? "UND" : "DEF"), $8 }' | sort
    readelf -W -V "$1" | awk '/File: |Name: / { print "V", $2, $3 }' | sort
}
# $1: pie or exec; $2: a name; $3...: the objects. Links them with this
# linker and ld.lld, a PIE from the S start files or a dynamic ET_EXEC from
# crt1.o and crtbegin.o/crtend.o with libm, and requires the same output, exit
# status and loader view.
crt_link() {
    mode=$1; name=$2; shift 2
    if [ "$mode" = exec ]; then
        set -- "$CRT1" "$CRTI" "$EXEC_BEGIN" "$@" "$LIBM" "$SCRIPT" "$EXEC_END" "$CRTN"
        files="$PROFILE $LIBM_PROFILE"; lld_mode=-no-pie
    else
        set -- "$SCRT1" "$CRTI" "$BEGIN" "$@" "$SCRIPT" "$END" "$CRTN"
        files=$PROFILE; lld_mode=-pie
    fi
    "$WORK/oracle" --dynamic-link "$mode" "$WORK/$name" _start - "$@" -- $files
    "$LLD" $lld_mode -z now -z relro --hash-style=gnu --eh-frame-hdr \
        --dynamic-linker /lib64/ld-linux-x86-64.so.2 -rpath '$ORIGIN/lib' \
        -o "$WORK/$name.lld" "$@"
    for image in "$name" "$name.lld"; do
        status=0
        CRT_ORACLE=yes "$WORK/$image" one two > "$WORK/$image.out" || status=$?
        echo "status $status" >> "$WORK/$image.out"
        loader_view "$WORK/$image" > "$WORK/$image.view"
    done
    cmp -s "$WORK/$name.out" "$WORK/$name.lld.out" \
        || fail "$name runs differently from ld.lld's link: $(cat "$WORK/$name.out")"
    diff -u "$WORK/$name.lld.view" "$WORK/$name.view" >&2 \
        || fail "$name's loader view differs from ld.lld's"
}
crt_pie() {
    crt_link pie "$@"
}
printf '%s\n' 'constructor 101' 'constructor 200' constructor 'main 3 two' stdout \
    atexit 'destructor 200' 'destructor 101' 'status 42' > "$WORK/crt.expected"
for cc in gcc "$CLANG"; do
    for pic in -fPIE -fPIC; do
        name=crt-$(basename "$cc")$pic
        "$cc" -O1 $pic -c -x c "$SRC/dynamic-crt.c.in" -o "$WORK/$name.o"
        crt_pie "$name" "$WORK/$name.o"
        cmp -s "$WORK/crt.expected" "$WORK/$name.out" \
            || fail "$name output differs: $(cat "$WORK/$name.out")"
    done
done
expect "$WORK/crt-gcc-fPIE.view" '^D \(INIT\) $'
expect "$WORK/crt-gcc-fPIE.view" '^S OBJECT COPY DEFAULT DEF environ@GLIBC_2\.2\.5$'
expect "$WORK/crt-gcc-fPIC.view" '^R R_X86_64_GLOB_DAT crt_missing$'
expect "$WORK/crt-gcc-fPIC.view" '^D \(NEEDED\) Shared library: \[libc\.so\.6\]$'
reject "$WORK/crt-gcc-fPIC.view" 'ld-linux'
# A TypeLisp `main` in the shared-object code model with a C object.
TYPELISP_BACKEND_CODE_MODEL=shared-object "$TL" compile "$SRC/dynamic-crt-main.tl" \
    -o "$WORK/crt-tl.s" --stdlib-root stdlib > /dev/null
"$TL" assemble "$WORK/crt-tl.s" -o "$WORK/crt-tl.o"
gcc -O1 -fPIE -c -x c "$SRC/dynamic-crt-scale.c.in" -o "$WORK/crt-scale.o"
crt_pie crt-typelisp "$WORK/crt-tl.o" "$WORK/crt-scale.o"
printf '%s\n' 'typelisp: 42 pid' 'c: constructor' 'status 42' \
    | cmp -s - "$WORK/crt-typelisp.out" \
    || fail "TypeLisp PIE output differs: $(cat "$WORK/crt-typelisp.out")"
expect "$WORK/crt-typelisp.view" '^R R_X86_64_JUMP_SLOT getpid@GLIBC_2\.2\.5$'

# Dynamic ET_EXEC (C282), the profile's dyn-nonpie mode: crt1.o, crti.o,
# crtbegin.o, non-PIC objects, libm (glibc's libm.so script when it is one),
# libc.so, crtend.o and crtn.o, at GNU ld's fixed base. A gcc -fno-pie object
# copies `stdout`, takes `puts`'s address as a 32-bit immediate and a data
# word (one canonical PLT entry, hashed for the loader), calls libm's `cos`
# and runs a constructor; it runs as ld.lld's -no-pie link does, with the same
# loader view. A TypeLisp program in the executable code model links with the
# prebuilt stdlib archive, whose jump tables hold R_X86_64_32S and R_X86_64_32
# addresses, and its abort row table. Neither image has a text relocation.
CRT1=$(crt crt1.o); EXEC_BEGIN=$(crt crtbegin.o); EXEC_END=$(crt crtend.o)
LIBM=$(crt libm.so); LIBM_PROFILE=
if grep -q '^GROUP' "$LIBM"; then
    LIBM_PROFILE=$(sed -n 's/^GROUP *(\(.*\))[[:space:]]*$/\1/p' "$LIBM" | tr '()' '  ' \
        | tr ' ' '\n' | grep '^/' || true)
    [ -n "$LIBM_PROFILE" ] || fail "$LIBM names no absolute GROUP inputs"
fi
exec_view() {
    readelf -W -h -d "$WORK/$1" > "$WORK/$1.header"
    expect "$WORK/$1.header" 'Type: +EXEC '
    reject "$WORK/$1.header" 'TEXTREL|PIE'
    expect "$WORK/$1.view" '^D \(NEEDED\) Shared library: \[libm\.so\.6\]$'
}
gcc -O1 -fno-pie -c -x c "$SRC/dynamic-exec.c.in" -o "$WORK/exec-c.o"
crt_link exec exec-c "$WORK/exec-c.o"
printf '%s\n' 'exec: stdout' 'exec: constructor' 'status 44' | cmp -s - "$WORK/exec-c.out" \
    || fail "C ET_EXEC output differs: $(cat "$WORK/exec-c.out")"
exec_view exec-c
expect "$WORK/exec-c.view" '^R R_X86_64_COPY$'
expect "$WORK/exec-c.view" '^R R_X86_64_64 puts@GLIBC_2\.2\.5$'
expect "$WORK/exec-c.view" '^S FUNC GLOBAL DEFAULT UND puts@GLIBC_2\.2\.5$'
# The bootstrap installs the compiler's sysroot beside it; a bare compiler
# builds its own.
sysroot=${TL%/*}
if [ ! -s "$sysroot/lib/x86_64-unknown-linux-gnu/stdlib.tli" ] ||
    [ ! -s "$sysroot/lib/x86_64-unknown-linux-gnu/libstdlib.a" ]; then
    sysroot="$WORK/sysroot"
    scripts/build-stdlib-sysroot.sh "$TL" "$sysroot" --target linux-x86_64 --jobs 1
fi
ARCHIVE="$sysroot/lib/x86_64-unknown-linux-gnu/libstdlib.a"
mkdir "$WORK/archive-objects"
(cd "$WORK/archive-objects" && ar x "$ARCHIVE")
readelf -W -r "$WORK"/archive-objects/*.o > "$WORK/archive.relocs"
expect "$WORK/archive.relocs" 'R_X86_64_32S '
# `typelisp build --link-lib m` is that link: the compiler's C-runtime
# object and the archive under the C driver's sealed dyn-nonpie profile, with
# libm found on the profile's search roots. The driver only answers probes;
# no external linker runs. The gate-only TYPELISP_TEST_LINK_INPUTS keeps the
# object and writes the link's ordered inputs, which ld.lld links with full
# RELRO: the build's hardening policy gives every native dynamic executable
# RELRO (with BIND_NOW) unless its profile says norelro. Both images run alike
# and have the same loader view.
TYPELISP_TEST_LINK_INPUTS="$WORK/exec-typelisp" TYPELISP_SYSROOT="$sysroot" "$TL" build \
    "$SRC/dynamic-exec-main.tl" --link-lib m -o "$WORK/exec-typelisp" --message-format json \
    > "$WORK/exec-typelisp.events"
expect "$WORK/exec-typelisp.events" '"role":"linker","target":"linux-x86_64","tool":"typelisp-dynamic-elf-v1","exit_code":0'
expect "$WORK/exec-typelisp.link-inputs" "^$ARCHIVE\$"
"$LLD" -no-pie -z relro -z now --hash-style=gnu --eh-frame-hdr \
    --dynamic-linker /lib64/ld-linux-x86-64.so.2 -o "$WORK/exec-typelisp.lld" \
    @"$WORK/exec-typelisp.link-inputs"
for image in exec-typelisp exec-typelisp.lld; do
    status=0
    "$WORK/$image" one two > "$WORK/$image.out" || status=$?
    echo "status $status" >> "$WORK/$image.out"
    loader_view "$WORK/$image" > "$WORK/$image.view"
done
printf '%s\n' 'typelisp exec: 42' 'status 42' | cmp -s - "$WORK/exec-typelisp.out" \
    || fail "TypeLisp ET_EXEC output differs: $(cat "$WORK/exec-typelisp.out")"
cmp -s "$WORK/exec-typelisp.out" "$WORK/exec-typelisp.lld.out" \
    || fail "TypeLisp ET_EXEC runs differently from ld.lld's link: $(cat "$WORK/exec-typelisp.lld.out")"
diff -u "$WORK/exec-typelisp.lld.view" "$WORK/exec-typelisp.view" >&2 \
    || fail "TypeLisp ET_EXEC's loader view differs from ld.lld's"
exec_view exec-typelisp
expect "$WORK/exec-typelisp.view" '^R R_X86_64_JUMP_SLOT cos@GLIBC_2\.2\.5$'

# A regular definition of a libc symbol must reach .dynsym exactly once
# (#11560). An archive supplies it only while the reference is unresolved.
# Link the public build's same ordered inputs with GNU ld as a control.
libc_binding() {
    symbol=$1; exe="$WORK/$1-$2"; expected=$3; binding=$4; shift 4
    TYPELISP_TEST_LINK_INPUTS="$exe" TYPELISP_SYSROOT="$sysroot" "$TL" build \
        "$WORK/$symbol.tl" -o "$exe" "$@" --message-format json > "$exe.events"
    expect "$exe.events" '"role":"linker","target":"linux-x86_64","tool":"typelisp-dynamic-elf-v1","exit_code":0'
    ld -no-pie --dynamic-linker /lib64/ld-linux-x86-64.so.2 -o "$exe.gnu" @"$exe.link-inputs"
    for image in "$exe" "$exe.gnu"; do
        status=0
        "$image" || status=$?
        [ "$status" -eq "$expected" ] || fail "$image exited with $status, expected $expected"
        loader_view "$image" > "$image.view"
        actual=$(grep -E "^S .* $symbol(@|$)" "$image.view" || :)
        [ "$actual" = "$binding" ] || fail "$image: expected '$binding', got '$actual'"
    done
}
printf '%s\n' '(extern optind : i32)' '(define (main) : i64 (cast optind : i64))' > "$WORK/optind.tl"
printf '%s\n' '(extern (labs [n : i64]) : i64)' '(define (main) : i64 (labs 7))' > "$WORK/labs.tl"
printf '%s\n' 'int optind = 23;' > "$WORK/optind.c"
printf '%s\n' 'long labs(long n) { return n + 32; }' > "$WORK/labs.c"
for sym in optind labs; do
    gcc -fno-builtin -c "$WORK/$sym.c" -o "$WORK/$sym.o"
    ar rcs "$WORK/lib$sym.a" "$WORK/$sym.o"
done
optind_def='S OBJECT GLOBAL DEFAULT DEF optind'
labs_def='S FUNC GLOBAL DEFAULT DEF labs'
optind_import='S OBJECT COPY DEFAULT DEF optind@GLIBC_2.2.5'
labs_import='S FUNC GLOBAL DEFAULT UND labs@GLIBC_2.2.5'
libc_binding optind object 23 "$optind_def" --link-arg "$WORK/optind.o"
libc_binding labs object 39 "$labs_def" --link-arg "$WORK/labs.o"
libc_binding optind archive 23 "$optind_def" --link-search "$WORK" --link-lib optind
libc_binding labs archive 39 "$labs_def" --link-search "$WORK" --link-lib labs
libc_binding optind libc 1 "$optind_import" --link-lib c
libc_binding labs libc 7 "$labs_import" --link-lib c
libc_binding optind libc-first 1 "$optind_import" --link-search "$WORK" --link-lib c --link-lib optind
libc_binding labs libc-first 7 "$labs_import" --link-search "$WORK" --link-lib c --link-lib labs

printf '%s\n' 'int optind = 1;' | gcc -x c -c - -o "$WORK/other.o"
libc_binding optind original 1 "$optind_def" --link-arg "$WORK/other.o"
status=0
TYPELISP_SYSROOT="$sysroot" "$TL" build "$WORK/optind.tl" -o "$WORK/duplicate" \
    --link-arg "$WORK/optind.o" --link-arg "$WORK/other.o" 2> "$WORK/duplicate.err" || status=$?
[ "$status" -eq 1 ] || fail "duplicate definitions returned $status, expected 1"
expect "$WORK/duplicate.err" 'duplicate symbol: optind'
[ ! -e "$WORK/duplicate" ] || fail "duplicate definitions published an image"

# The build reuses the sealed dyn-nonpie profile stored for the C driver's
# identity (#11469): no probe runs until the driver's bytes or a file its
# profile seals change. A copied clang driver, with copies of as, ld and ar
# in its program directory, is a toolchain the gate may change. Its cache
# root holds that driver's record alone.
XDG_CACHE_HOME="$WORK/driver-cache"
mkdir "$WORK/driver"
cp -L "$CLANG" "$WORK/driver/cc"
for tool in as ld ar; do
    cp -L "$(command -v "$tool")" "$WORK/driver/$tool"
done
store_build() {
    TYPELISP_LINUX_CC="$WORK/driver/cc" TYPELISP_SYSROOT="$sysroot" "$TL" build \
        "$SRC/dynamic-exec-main.tl" --link-lib m -o "$WORK/store-exec" \
        --link-explain "$WORK/store.explain"
    tail -n 1 "$WORK/store.explain" | grep -Eq -- "^toolchain profile: $1\$" \
        || fail "profile store, $2: $(tail -n 1 "$WORK/store.explain")"
    status=0
    "$WORK/store-exec" one two > /dev/null || status=$?
    [ "$status" -eq 42 ] || fail "profile store, $2: program exited with $status"
}
store_build 'discovered, [1-9][0-9]* probes' "first build"
store_build 'reused, 0 probes' "unchanged driver"
printf '\0' >> "$WORK/driver/cc"
store_build 'discovered, [1-9][0-9]* probes' "changed driver"
store_build 'reused, 0 probes' "changed driver, stored again"
printf '\0' >> "$WORK/driver/ld"
store_build 'discovered, [1-9][0-9]* probes' "changed sealed linker"
store_build 'reused, 0 probes' "changed sealed linker, stored again"
# A record whose digest holds but whose first input row names no sealed file
# is a miss: the row's `file-id` value starts 9 bytes after its key.
record=$(find "$XDG_CACHE_HOME/typelisp/toolchain-profiles/v1" -name '*.profile')
row=$(LC_ALL=C grep -aob 'file-id' "$record" | head -n 1 | cut -d : -f 1)
[ -n "$row" ] || fail "profile store: no input row in $record"
printf '~' | dd of="$record" bs=1 seek=$((row + 16)) conv=notrunc 2> /dev/null
head -c -32 "$record" > "$WORK/record.body"
digest=$(sha256sum < "$WORK/record.body" | cut -c 1-64 | sed 's/../\\x&/g')
{ cat "$WORK/record.body"; env printf "$digest"; } > "$record"
store_build 'discovered, [1-9][0-9]* probes' "input row without its file"
store_build 'reused, 0 probes' "input row without its file, stored again"
# A cache root that is a symbolic link, as a relocated ~/.cache is, serves
# the store as a directory does.
mkdir "$WORK/cache-target"
ln -s "$WORK/cache-target" "$WORK/cache-link"
XDG_CACHE_HOME="$WORK/cache-link"
store_build 'discovered, [1-9][0-9]* probes' "symlinked cache root"
store_build 'reused, 0 probes' "symlinked cache root, stored"
XDG_CACHE_HOME="$WORK/cache"

# A library that is a linker script naming its inputs by bare name and by
# `-l`, as ncurses' libncursesw.so does (`INPUT(libncursesw.so.6 -ltinfo)`):
# the build looks both up on its library search path, as GNU ld does, so the
# script, the DSO it names (in a second search directory) and the archive its
# `-l` names all link. A script whose `-l` names no library fails closed.
mkdir -p "$WORK/script-lib" "$WORK/script-dso"
printf '%s\n' 'int script_dso_value(void) { return 30; }' > "$WORK/script-dso.c"
printf '%s\n' 'int script_helper_value(void) { return 12; }' > "$WORK/script-helper.c"
gcc -O1 -fPIC -shared -Wl,-soname,libscriptdso.so.1 "$WORK/script-dso.c" \
    -o "$WORK/script-dso/libscriptdso.so.1"
gcc -O1 -fno-pie -c "$WORK/script-helper.c" -o "$WORK/script-helper.o"
ar rcs "$WORK/script-lib/libscripthelper.a" "$WORK/script-helper.o"
printf '%s\n' '/* GNU ld script */' 'INPUT(libscriptdso.so.1 -lscripthelper)' \
    > "$WORK/script-lib/libscripted.so"
printf '%s\n' 'INPUT(-lnosuchscriptlib)' > "$WORK/script-lib/libscriptmissing.so"
cat > "$WORK/script-main.tl" <<'TL'
(extern (script_dso_value) : i32)
(extern (script_helper_value) : i32)

(define (main) : i64
  (+ (cast (script_dso_value) : i64) (cast (script_helper_value) : i64)))
TL
TYPELISP_SYSROOT="$sysroot" "$TL" build "$WORK/script-main.tl" -o "$WORK/script-exec" \
    --link-search "$WORK/script-lib" --link-search "$WORK/script-dso" --link-lib scripted
status=0
LD_LIBRARY_PATH="$WORK/script-dso" "$WORK/script-exec" || status=$?
[ "$status" -eq 42 ] || fail "linker-script program exited with $status, expected 42"
readelf -W -d "$WORK/script-exec" > "$WORK/script-exec.dynamic"
expect "$WORK/script-exec.dynamic" '\(NEEDED\) +Shared library: \[libscriptdso\.so\.1\]'
if TYPELISP_SYSROOT="$sysroot" "$TL" build "$WORK/script-main.tl" -o "$WORK/script-missing" \
    --link-search "$WORK/script-lib" --link-lib scriptmissing 2> "$WORK/script-missing.err"; then
    fail "a linker script's unresolvable -l linked"
fi
expect "$WORK/script-missing.err" 'libscriptmissing\.so: cannot find -lnosuchscriptlib'
[ ! -e "$WORK/script-missing" ] || fail "a failed linker-script link published an image"

# A TypeLisp shared-object code-model DSO (#7042), linked with
# dynamic-dso.map.in's export allowlist: exactly the shim's five listed
# functions reach .dynsym, the TypeLisp symbols, the hidden `dso_hidden` and
# the unlisted default `shim_unlisted` do not, and ld.lld's link of the same
# inputs and map agrees on the loader view. gcc and clang C consumers, linked
# through the C runtime by both linkers and found by $ORIGIN/lib, interpose
# `dso_value`: the DSO's internal call through `dso_calls_value` reaches the
# executable's definition, while the protected `dso_protected` stays bound
# within the DSO.
mkdir -p "$WORK/lib" "$WORK/dso-lld"
TYPELISP_BACKEND_CODE_MODEL=shared-object "$TL" compile "$SRC/dynamic_dso_lib.tl" \
    -o "$WORK/dso-tl.s" --stdlib-root stdlib > /dev/null
"$TL" assemble "$WORK/dso-tl.s" -o "$WORK/dso-tl.o"
gcc -O1 -fPIC -c -x c "$SRC/dynamic-dso-shim.c.in" -o "$WORK/dso-shim.o"
"$WORK/oracle" --dynamic-link dso "$WORK/lib/libdyn.so.1" - "$SRC/dynamic-dso.map.in" \
    "$WORK/dso-tl.o" "$WORK/dso-shim.o"
"$LLD" -shared -z now -z relro --hash-style=gnu --eh-frame-hdr -soname libdyn.so.1 \
    --version-script "$SRC/dynamic-dso.map.in" -o "$WORK/dso-lld/libdyn.so.1" \
    "$WORK/dso-tl.o" "$WORK/dso-shim.o"
# ld.lld gives a DSO a PT_PHDR; GNU ld, which this linker follows, does not.
loader_view "$WORK/lib/libdyn.so.1" > "$WORK/dso-tl.view"
loader_view "$WORK/dso-lld/libdyn.so.1" | grep -v '^P PHDR$' > "$WORK/dso-tl.lld.view"
diff -u "$WORK/dso-tl.lld.view" "$WORK/dso-tl.view" >&2 \
    || fail "the TypeLisp DSO's loader view differs from ld.lld's"
awk '$1 == "S" && $5 == "DEF" { print $4, $6 }' "$WORK/dso-tl.view" | sort -k2 \
    | tr '\n' ' ' > "$WORK/dso-tl.exports"
expect "$WORK/dso-tl.exports" '^DEFAULT dso_calls_protected DEFAULT dso_calls_value PROTECTED dso_protected DEFAULT dso_value DEFAULT tl_mix $'
expect "$WORK/dso-tl.view" '^R R_X86_64_JUMP_SLOT dso_value$'
# The internal path finds no external tool: a second link with no PATH writes
# the same bytes.
env -i PATH=/nonexistent "$WORK/oracle" --dynamic-link dso "$WORK/dso-again.so" - \
    "$SRC/dynamic-dso.map.in" "$WORK/dso-tl.o" "$WORK/dso-shim.o"
cmp -s "$WORK/lib/libdyn.so.1" "$WORK/dso-again.so" \
    || fail "DSO bytes differ between identical links"
for cc in gcc "$CLANG"; do
    name=dso-user-$(basename "$cc")
    "$cc" -O1 -fPIE -c -x c "$SRC/dynamic-dso-user.c.in" -o "$WORK/$name.o"
    crt_pie "$name" "$WORK/$name.o" "$WORK/lib/libdyn.so.1"
    printf '%s\n' 'mix 42 value 7 protected 8' 'status 8' | cmp -s - "$WORK/$name.out" \
        || fail "$name output differs: $(cat "$WORK/$name.out")"
    expect "$WORK/$name.view" '^S FUNC GLOBAL DEFAULT DEF dso_value$'
    expect "$WORK/$name.view" '^D \(NEEDED\) Shared library: \[libdyn\.so\.1\]$'
done

# Versioned providers (#7042): a GNU-linked DSO defines `ver_func@VER_1`
# (non-default) and `ver_func@@VER_2` (default). The consumer's plain
# reference binds VER_2 and its `.symver` reference VER_1; both linkers'
# images run alike and need both versions. A reference to a version the
# provider lacks, and a reference with no provider, fail both links.
gcc -O1 -fPIC -c -x c "$SRC/dynamic-ver-provider.c.in" -o "$WORK/ver-provider.o"
ld -shared --version-script "$SRC/dynamic-ver-provider.map.in" -soname libver.so.1 \
    "$WORK/ver-provider.o" -o "$WORK/lib/libver.so.1"
for cc in gcc "$CLANG"; do
    name=ver-user-$(basename "$cc")
    "$cc" -O1 -fPIE -c -x c "$SRC/dynamic-ver-user.c.in" -o "$WORK/$name.o"
    crt_pie "$name" "$WORK/$name.o" "$WORK/lib/libver.so.1"
    printf '%s\n' 'versions 2 1 10 30' 'status 42' | cmp -s - "$WORK/$name.out" \
        || fail "$name output differs: $(cat "$WORK/$name.out")"
    expect "$WORK/$name.view" '^R R_X86_64_JUMP_SLOT ver_func@VER_2$'
    expect "$WORK/$name.view" '^R R_X86_64_JUMP_SLOT ver_func@VER_1$'
    expect "$WORK/$name.view" '^V Name: VER_1$'
    expect "$WORK/$name.view" '^V Name: VER_2$'
done
# $1: a name; $2 and $3: patterns this linker's and ld.lld's diagnostics must
# match; $4...: the objects. Both linkers must refuse the link.
crt_refused() {
    name=$1; want=$2; want_lld=$3; shift 3
    if "$WORK/oracle" --dynamic-link pie "$WORK/$name" _start - "$SCRT1" "$CRTI" \
        "$BEGIN" "$@" "$SCRIPT" "$END" "$CRTN" -- $PROFILE 2> "$WORK/$name.err"; then
        fail "$name linked"
    fi
    grep -Eq -- "$want" "$WORK/$name.err" || fail "$name: $(cat "$WORK/$name.err")"
    if "$LLD" -pie --dynamic-linker /lib64/ld-linux-x86-64.so.2 -o "$WORK/$name.lld" \
        "$SCRT1" "$CRTI" "$BEGIN" "$@" "$SCRIPT" "$END" "$CRTN" 2> "$WORK/$name.lld.err"; then
        fail "ld.lld linked $name"
    fi
    grep -Eq -- "$want_lld" "$WORK/$name.lld.err" \
        || fail "$name: ld.lld: $(cat "$WORK/$name.lld.err")"
}
gcc -O1 -fPIE -DVER_MISSING -c -x c "$SRC/dynamic-ver-user.c.in" -o "$WORK/ver-missing.o"
crt_refused ver-mismatch \
    '^`ver_func@VER_9`: libver\.so\.1 lacks version VER_9 \(available: ver_func@@VER_2, ver_func@VER_1\)$' \
    'undefined symbol: ver_func@VER_9$' "$WORK/ver-missing.o" "$WORK/lib/libver.so.1"
crt_refused ver-no-provider '^no selected input provides `ver_func' 'undefined symbol: ver_func' \
    "$WORK/ver-user-gcc.o"

echo "ELF dynamic image oracle: PIE, ET_EXEC and DSO images, with TLS and unwind tables, load and run."
