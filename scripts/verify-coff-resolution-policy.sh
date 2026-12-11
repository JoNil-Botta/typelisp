#!/bin/sh
# Invoked by verify-static-pe-link.sh with a host PE oracle (#7102). Each case
# links one primary object and at most one archive with the internal PE linker
# and with lld-link. Both must agree on failure, or on the dword the entry
# point's (or its first callee's) `movl X(%rip), %eax` loads, and on the
# export table (llvm-readobj --coff-exports, with the dword at each RVA);
# Windows also runs both images and checks their exit codes. The expected
# column is what lld-link 23 produces; a mismatch prints both linkers' results.
set -eu
RUN=$1
ORACLE="$RUN/oracle.exe"
W="$RUN/coff-policy"
rm -rf "$W"
mkdir -p "$W"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows=1;; *) windows=0;; esac
without_reference=
reference_warns=
exports=
LLD=$(command -v lld-link) || { echo 'COFF resolution policy oracle requires lld-link.' >&2; exit 127; }
# Every link and image run is bounded, so a tool that loops fails its case
# instead of hanging the lane. GNU timeout exits 124, or 137 after the kill.
LIMIT=120
WATCHDOG=$(command -v timeout) && "$WATCHDOG" --version 2>/dev/null | grep -F coreutils >/dev/null ||
    { echo 'COFF resolution policy oracle requires coreutils timeout.' >&2; exit 127; }

# timed_out LABEL STATUS: fail the case if STATUS is the watchdog's.
timed_out() {
    case "$2" in
        124 | 137) echo "$1 timed out after $LIMIT seconds" >&2; exit 1 ;;
    esac
}

# asm NAME: assemble stdin into $W/NAME.obj.
asm() {
    cat > "$W/$1.s"
    clang --target=x86_64-pc-windows-msvc -c "$W/$1.s" -o "$W/$1.obj"
}

# comdat NAME SELECTION SIZE VALUE [ENTRY]: `k` as a SELECTION COMDAT of SIZE
# bytes starting with VALUE. ENTRY is the primary's entry code, if any.
comdat() {
    {
        if [ -n "${5:-}" ]; then
            printf '%s\n' .text .globl\ _tl_start _tl_start: "$5" ret
        else
            printf '%s\n' .text .globl\ pull pull: ret
        fi
        printf '.section .rdata$k,"dr",%s,k\n.globl k\nk: .long %s\n' "$2" "$4"
        [ "$3" -le 4 ] || printf '.fill %s,1,0\n' $(($3 - 4))
    } | asm "$1"
}

# The target of the first RIP-relative `movl` in the 16 bytes at $2, before
# any `ret`.
rip_load() {
    llvm-objdump -d --no-show-raw-insn --start-address=$2 --stop-address=$(($2 + 16)) "$1" |
        awk '$2 ~ /^ret/ { done = 1 } !done && /movl/ && /# 0x/ { sub(/.*# /, ""); print $1; done = 1 }'
}

# The dword the entry point's first RIP-relative load reads, or else the
# first such load of its callees, in call order.
loaded() {
    base=$(llvm-readobj --file-headers "$1" | awk '$1 == "ImageBase:" { print $2 }')
    entry=$(llvm-readobj --file-headers "$1" | awk '$1 == "AddressOfEntryPoint:" { print $2 }')
    start=$((base + entry))
    target=$(rip_load "$1" $start)
    if [ -z "$target" ]; then
        for callee in $(llvm-objdump -d --no-show-raw-insn --start-address=$start --stop-address=$((start + 16)) "$1" |
            awk '$2 ~ /^ret/ { done = 1 } !done && $2 ~ /^call/ { print $3 }'); do
            target=$(rip_load "$1" $((callee)))
            [ -z "$target" ] || break
        done
    fi
    [ -n "$target" ] || { echo "$1: no RIP-relative load at the entry point" >&2; return 1; }
    dword_at "$1" "$target"
}

# The dword at virtual address $2 of image $1, in decimal.
dword_at() {
    # `-s` dumps whole sections, 16 bytes a row; a dword may straddle rows.
    llvm-objdump -s "$1" | awk -v want="$(($2))" '
        function hex(s,  n, i) {
            s = tolower(s); n = 0
            for (i = 1; i <= length(s); ++i) n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
            return n
        }
        /^ [0-9a-f]+ / {
            at = hex($1); row = ""
            for (i = 2; i <= 5 && $i ~ /^[0-9a-f]+$/; ++i) row = row $i
            for (i = 0; i < length(row) / 2; ++i) if (at + i >= want && at + i < want + 4) bytes = bytes substr(row, 2 * i + 1, 2)
        }
        END {
            if (length(bytes) != 8) exit 1
            print hex(substr(bytes, 7, 2) substr(bytes, 5, 2) substr(bytes, 3, 2) substr(bytes, 1, 2))
        }'
}

# Each export of image $1 as `ORDINAL NAME DWORD`, DWORD the hex dword at its
# RVA, one per line.
exports_of() {
    base=$(llvm-readobj --file-headers "$1" | awk '$1 == "ImageBase:" { print $2 }')
    llvm-readobj --coff-exports "$1" | awk '$1 == "Ordinal:" { o = $2 } $1 == "Name:" { n = $2 } $1 == "RVA:" { print o, n, $2 }' |
        while read -r ordinal export rva; do
            printf '%s %s %x\n' "$ordinal" "$export" "$(dword_at "$1" $((base + rva)))"
        done
}

run_image() {
    status=0
    "$WATCHDOG" -k 5 "$LIMIT" "$1" || status=$?
    timed_out "$1" "$status"
    [ "$status" = "$2" ] || { echo "$1 exited $status, expected $2" >&2; exit 1; }
}

# check NAME EXPECTED PRIMARY [MEMBER...]: EXPECTED is a value or
# `fail:TEXT`, which the internal linker's diagnostic must contain. A linked
# image's export table must be $exports (`;`-separated exports_of lines). With
# $reference_warns set, lld-link links a failing case and warns that text.
check() {
    name=$1 expected=$2 primary=$3
    shift 3
    lib=
    if [ "$#" -gt 0 ]; then
        lib="$W/$name.lib"
        count=$#
        while [ "$count" -gt 0 ]; do
            set -- "$@" "$W/$1.obj"
            shift
            count=$((count - 1))
        done
        llvm-ar rcs "$lib" "$@"
    fi
    ours=fail
    status=0
    "$WATCHDOG" -k 5 "$LIMIT" "$ORACLE" "$W/$primary.obj" "$W/$name.exe" ${lib:+"$lib"} 2>"$W/$name.log" || status=$?
    timed_out "$name: internal PE link" "$status"
    [ "$status" != 0 ] || ours=$(loaded "$W/$name.exe")
    want=$(printf '%s' "$exports" | tr ';' '\n')
    if [ -z "$without_reference" ]; then
        reference=fail
        # Dash options and relative paths: MSYS rewrites `/option` and an
        # embedded POSIX path into Windows paths.
        status=0
        (cd "$W" && exec "$WATCHDOG" -k 5 "$LIMIT" "$LLD" -nologo -entry:_tl_start -subsystem:console \
            "-out:$name.lld.exe" "$primary.obj" ${lib:+"$name.lib"}) >"$W/$name.lld.log" 2>&1 || status=$?
        timed_out "$name: lld-link" "$status"
        [ "$status" != 0 ] || reference=$(loaded "$W/$name.lld.exe")
        case "$expected" in
            fail:*) if [ -n "$reference_warns" ]; then
                    [ "$reference" != fail ] && grep -F -- "$reference_warns" "$W/$name.lld.log" >/dev/null
                else
                    [ "$reference" = fail ]
                fi ;;
            *) [ "$reference" = "$expected" ] && [ "$(exports_of "$W/$name.lld.exe")" = "$want" ] ;;
        esac || { echo "$name: lld-link gave $reference, expected $expected" >&2; cat "$W/$name.lld.log" >&2; exit 1; }
    fi
    case "$expected" in
        fail:*)
            [ "$ours" = fail ] || { echo "$name: linked, expected failure" >&2; exit 1; }
            grep -F -- "${expected#fail:}" "$W/$name.log" >/dev/null ||
                { echo "$name: unexpected diagnostic" >&2; cat "$W/$name.log" >&2; exit 1; }
            ;;
        *)
            [ "$ours" = "$expected" ] || { echo "$name: loaded $ours, expected $expected" >&2; cat "$W/$name.log" >&2; exit 1; }
            [ "$(exports_of "$W/$name.exe")" = "$want" ] ||
                { echo "$name: exports differ" >&2; exports_of "$W/$name.exe" >&2; exit 1; }
            # As lld-link does, an executable's table names the image.
            [ -z "$want" ] || llvm-objdump -p "$W/$name.exe" | grep -F "DLL name: $name.exe" >/dev/null ||
                { echo "$name: export table does not name the image" >&2; exit 1; }
            if [ "$windows" = 1 ]; then
                run_image "$W/$name.exe" "$expected"
                run_image "$W/$name.lld.exe" "$expected"
            fi
            ;;
    esac
}

# Whether image $1 contains the little-endian dword spelled $2 (8 hex digits).
has_dword() {
    od -An -tx1 -v "$1" | tr -d ' \n' | grep -F "$(printf '%s' "$2" | sed 's/\(..\)\(..\)\(..\)\(..\)/\4\3\2\1/')" >/dev/null
}

load_k='movl k(%rip), %eax'
# The entry's edges are visited newest first: with the call first, `k` is live
# before the archive member's candidate arrives.
call_then_k='call pull
movl k(%rip), %eax'
k_then_call='movl k(%rip), %eax
call pull'

# COMDAT selection.
comdat any8 discard 8 1 "$k_then_call"
comdat any16 discard 16 2
comdat largest16 largest 16 4
check any-any 1 any8 any16
check any-largest-unreached 4 any8 largest16
comdat any8-live discard 8 1 "$call_then_k"
check any-largest-live 4 any8-live largest16
comdat largest16-first largest 16 3 "$k_then_call"
comdat any8-member discard 8 2
check largest-any-smaller 3 largest16-first any8-member
comdat largest8 largest 8 3 "$k_then_call"
comdat largest8-member largest 8 5
check largest-equal 3 largest8 largest8-member
comdat nodup one_only 8 1 "$k_then_call"
comdat nodup-member one_only 8 2
check no-duplicates fail:'NODUPLICATES COMDAT defined twice' nodup nodup-member
comdat same8 same_size 8 6 "$k_then_call"
comdat same8-member same_size 8 7
comdat same16-member same_size 16 7
check same-size 6 same8 same8-member
check same-size-differs fail:'SAME_SIZE COMDAT sizes differ' same8 same16-member
comdat exact same_contents 8 9 "$k_then_call"
comdat exact-member same_contents 8 9
comdat exact-other same_contents 8 10
check exact-match 9 exact exact-member
check exact-match-differs fail:'EXACT_MATCH COMDAT contents differ' exact exact-other
check selections-differ fail:'COMDAT selections differ: ANY and SAME_SIZE' any8 same8-member
comdat newest newest 8 1 "$load_k"
check newest fail:'unsupported COMDAT selection NEWEST (7)' newest

# An associative chain follows its root; the losing root's chain is dropped.
asm chain <<'ASM'
.text
.globl _tl_start
_tl_start:
    movl k(%rip), %eax
    call pull
    ret
.section .rdata$k,"dr",discard,k
.globl k
k: .long 5
.section .rdata$c1,"dr",associative,k
c1: .long 0xc0ffee11
.section .rdata$c2,"dr",associative,c1
c2: .long 0xc0ffee22
ASM
asm chain-member <<'ASM'
.text
.globl pull
pull: ret
.section .rdata$k,"dr",discard,k
.globl k
k: .long 6
.section .rdata$c3,"dr",associative,k
c3: .long 0xc0ffee33
ASM
check associative-chain 5 chain chain-member
for image in "$W/associative-chain.exe" "$W/associative-chain.lld.exe"; do
    has_dword "$image" c0ffee22
    if has_dword "$image" c0ffee33; then echo "$image kept a losing chain" >&2; exit 1; fi
done

# Every runtime function row of image $1 covers a nonempty range.
unwind_rows_valid() {
    llvm-readobj --unwind "$1" | awk '
        function hex(s,  n, i) {
            s = tolower(s); sub(/^0x/, "", s); n = 0
            for (i = 1; i <= length(s); ++i) n = n * 16 + index("0123456789abcdef", substr(s, i, 1)) - 1
            return n
        }
        function at(line) { sub(/.*\(/, "", line); sub(/\).*/, "", line); return hex(line) }
        $1 == "StartAddress:" { start = at($0) }
        $1 == "EndAddress:" { rows++; if (at($0) <= start) bad++ }
        END { exit !(rows > 0 && bad == 0) }'
}

# A larger code COMDAT replaces a smaller one marking already reached: calls
# go to the larger copy and the smaller copy's unwind row still covers it.
# As MSVC writes them, the rows relocate against the function's global name
# (clang uses the section symbol, which never moves).
seh_function() {
    printf '%s\n' ".section .text\$f,\"xr\",largest,f" .globl\ f .p2align\ 4 f: "movl $1(%rip), %eax" ret
    [ "$2" = 0 ] || printf '.fill %s,1,0x90\n' "$2"
    printf '%s\n' f_end: ".section .xdata\$f,\"dr\",associative,f" 'f_unwind: .byte 1,0,0,0' \
        ".section .pdata\$f,\"dr\",associative,f" '.rva f, f_end, f_unwind' '.section .rdata,"dr"' "$1: .long $3"
}
{ printf '%s\n' .text .globl\ _tl_start _tl_start: 'call pull' 'call f' ret; seh_function small 0 21; } | asm seh-first
{ printf '%s\n' .text .globl\ pull pull: ret; seh_function large 32 22; } | asm seh-larger
check largest-code-live 22 seh-first seh-larger
for image in "$W/largest-code-live.exe" "$W/largest-code-live.lld.exe"; do
    unwind_rows_valid "$image" || { llvm-readobj --unwind "$image" >&2; echo "$image has an invalid unwind row" >&2; exit 1; }
done

# Weak externals never extract a member. A definition loaded for another
# reason wins; a plain reference seen first still searches the archive. The
# assembler binds a reference in the weak external's own object to its tag,
# so `pull` in another member reads `d`.
weak_primary() {
    printf '%s\n' "$2" .text .globl\ _tl_start _tl_start: "$3" ret .weak\ d ".set d, $4" | asm "$1"
}
weak_primary weak '' 'call pull' dd
asm reader <<'ASM'
.text
.globl pull
pull:
    movl d(%rip), %eax
    ret
ASM
# `d` binds to its alias before the member that defines it loads.
asm reader-late <<'ASM'
.text
.globl pull
pull:
    call other
    movl d(%rip), %eax
    ret
ASM
asm default <<'ASM'
.section .rdata,"dr"
.globl dd
dd: .long 5
ASM
asm strong <<'ASM'
.text
.globl other
other: ret
.section .rdata,"dr"
.globl d
d: .long 6
ASM
check weak-alias 5 weak reader default strong
check weak-overridden 6 weak reader-late default strong
asm plain <<'ASM'
.text
.globl _tl_start
_tl_start:
    movl d(%rip), %eax
    call pull
    ret
ASM
asm weak-member <<'ASM'
.text
.globl pull
pull: ret
.weak d
.set d, dd
.section .rdata,"dr"
dd: .long 5
ASM
# llvm-ar indexes a weak external as a definition: the first member the index
# names for `d` is extracted.
check plain-first 6 plain strong weak-member
check plain-first-weak-member 5 plain weak-member strong
weak_primary weak-cycle '' 'call pull' e
asm reader-cycle <<'ASM'
.text
.globl pull
pull:
    movl d(%rip), %eax
    ret
.weak e
.set e, d
ASM
# lld-link 23 rejects the cycle as undefined; lld-link 18 (Linux CI's LLVM)
# follows weak aliases without a visited set and never returns.
without_reference=1
check weak-cycle fail:'is cyclic or deeper than' weak-cycle reader-cycle
without_reference=
asm weak-again <<'ASM'
.text
.globl pull
pull: ret
.weak d
.set d, de
.section .rdata,"dr"
.globl de
de: .long 7
ASM
check weak-duplicate fail:'weak externals name different aliases' weak weak-again default

# An alias follows its target when a later member replaces the target: a
# weak-to-weak chain whose middle gets a strong definition, and a LARGEST
# leader a larger copy replaces after the alias bound to it.
weak_primary weak-chain '' 'call pull' bar
asm chain-reader <<'ASM'
.text
.globl pull
pull:
    call other
    movl d(%rip), %eax
    ret
.weak bar
.set bar, dd
ASM
asm strong-bar <<'ASM'
.text
.globl other
other: ret
.section .rdata,"dr"
.globl bar
bar: .long 6
ASM
check weak-chain-overridden 6 weak-chain chain-reader default strong-bar
asm weak-largest <<'ASM'
.text
.globl _tl_start
_tl_start:
    call pull
    ret
.weak d
.set d, k
.section .rdata$k,"dr",largest,k
.globl k
k: .long 3
.fill 4,1,0
ASM
asm largest-other <<'ASM'
.text
.globl other
other: ret
.section .rdata$k,"dr",largest,k
.globl k
k: .long 4
.fill 12,1,0
ASM
check weak-largest-replaced 4 weak-largest reader-late largest-other

# Directives: /ALTERNATENAME after archive search, /INCLUDE roots,
# /FAILIFMISMATCH pairs and /DEFAULTLIB in admission order.
asm alternate <<'ASM'
.section .drectve,"yni"
.ascii " /alternatename:a=b"
.text
.globl _tl_start
_tl_start:
    movl a(%rip), %eax
    ret
ASM
printf '%s\n' .section\ .rdata,\"dr\" .globl\ b 'b: .long 7' | asm b
printf '%s\n' .section\ .rdata,\"dr\" .globl\ a 'a: .long 8' | asm a
check alternate-name 7 alternate b
check alternate-name-defined 8 alternate b a
weak_primary include '.section .drectve,"yni"
.ascii " /include:other"' 'call pull' dd
check include 6 include reader default strong
mismatch() {
    printf '.section .drectve,"yni"\n.ascii " /failifmismatch:mode=%s"\n' "$1"
}
{ mismatch 1; printf '%s\n' .text .globl\ _tl_start _tl_start: "$k_then_call" ret; } | asm mismatch
{ mismatch 1; printf '%s\n' .text .globl\ pull pull: ret; } | asm mismatch-same
{ mismatch 2; printf '%s\n' .text .globl\ pull pull: ret; } | asm mismatch-other
printf '%s\n' .section\ .rdata,\"dr\" .globl\ k 'k: .long 11' | asm k
check failifmismatch 11 mismatch mismatch-same k
check failifmismatch-differs fail:'/FAILIFMISMATCH: mismatch detected for "mode"' mismatch mismatch-other k
{
    printf '.section .drectve,"yni"\n.ascii " /nodefaultlib:missing.lib"\n'
    printf '%s\n' .text .globl\ _tl_start _tl_start: "$k_then_call" ret
} | asm suppressed
{
    printf '.section .drectve,"yni"\n.ascii " /defaultlib:missing"\n'
    printf '%s\n' .text .globl\ pull pull: ret
} | asm wants-missing
check default-library-suppressed 11 suppressed wants-missing k
{
    printf '.section .drectve,"yni"\n.ascii " /defaultlib:missing"\n'
    printf '%s\n' .text .globl\ _tl_start _tl_start: "$load_k" ret
} | asm default-library
check default-library-missing fail:'names a library that is not on the link' default-library k

# /EXPORT: every selected object's and archive member's directives, with
# their provenance, give the executable an export table, as lld-link writes
# it. A member's directives count only once it loads, and an export target
# may load a member with more.
c_obj() {
    clang --target=x86_64-pc-windows-msvc -O2 -c -x c - -o "$W/$1.obj"
}
c_obj export-direct <<'C'
#pragma comment(linker, "/export:answer=k,DATA")
__declspec(dllexport) int k = 5;
__declspec(dllexport) int f(void) { return 0x22334455; }
int _tl_start(void) { return k; }
C
exports='1 answer 5;2 f 334455b8;3 k 5'
check export-direct 5 export-direct
printf '%s\n' .text .globl\ _tl_start _tl_start: 'call pull' ret | asm calls-pull
c_obj export-member <<'C'
#pragma comment(linker, "/export:alias=m,DATA")
__declspec(dllexport) int m = 7;
__declspec(dllexport) int n = 9;
int pull(void) { return m; }
C
c_obj export-unloaded <<'C'
__declspec(dllexport) int never = 1;
C
exports='1 alias 7;2 m 7;3 n 9'
check export-member 7 calls-pull export-member export-unloaded
asm export-root <<'ASM'
.section .drectve,"yni"
.ascii " /export:first,DATA"
.text
.globl _tl_start
_tl_start:
    movl base(%rip), %eax
    ret
.section .rdata,"dr"
base: .long 1
ASM
asm export-first <<'ASM'
.section .drectve,"yni"
.ascii " /export:second,DATA"
.section .rdata,"dr"
.globl first
first: .long 2
ASM
printf '%s\n' .section\ .rdata,\"dr\" .globl\ second 'second: .long 3' | asm export-second
exports='1 first 2;2 second 3'
check export-fixpoint 1 export-root export-first export-second
exports=
# lld-link keeps the first of two unequal /EXPORT declarations with a
# warning; linker_pe_export_policy rejects them, quoting the name bounded.
long=$(printf 'x%.0s' $(seq 100))
{
    printf '.section .drectve,"yni"\n.ascii " /export:%s,@1"\n' "$long"
    printf '%s\n' .text .globl\ _tl_start _tl_start: "$k_then_call" ret .globl\ "$long" "$long:" ret
} | asm export-conflict
{
    printf '.section .drectve,"yni"\n.ascii " /export:%s,@2"\n' "$long"
    printf '%s\n' .text .globl\ pull pull: ret
} | asm export-conflict-member
reference_warns=duplicate
check export-conflict fail:"export \"$(printf 'x%.0s' $(seq 64))\"...(+36 bytes): conflicting ordinal: @2 (archive 0 member " \
    export-conflict export-conflict-member k
reference_warns=
# A DLL takes the same directives; its table also names the DLL.
"$WATCHDOG" -k 5 "$LIMIT" "$ORACLE" --dll "$W/export-root.obj" "$W/export.dll" "$W/export-fixpoint.lib" 2>"$W/export-dll.log" ||
    { echo 'export-dll: internal PE link failed' >&2; cat "$W/export-dll.log" >&2; exit 1; }
mkdir "$W/lld"
(cd "$W" && exec "$WATCHDOG" -k 5 "$LIMIT" "$LLD" -nologo -dll -entry:_tl_start -noimplib -out:lld/export.dll export-root.obj export-fixpoint.lib) \
    >"$W/export-dll.lld.log" 2>&1 || { echo 'export-dll: lld-link failed' >&2; cat "$W/export-dll.lld.log" >&2; exit 1; }
for image in "$W/export.dll" "$W/lld/export.dll"; do
    [ "$(exports_of "$image")" = "$(printf '1 first 2\n2 second 3')" ] &&
        llvm-readobj --file-headers "$image" | grep -F IMAGE_FILE_DLL >/dev/null &&
        llvm-objdump -p "$image" | grep -F 'DLL name: export.dll' >/dev/null ||
        { echo "$image: unexpected DLL export table" >&2; llvm-readobj --coff-exports "$image" >&2; exit 1; }
done
