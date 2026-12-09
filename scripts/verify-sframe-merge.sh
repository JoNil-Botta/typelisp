#!/bin/sh
# GNU SFrame v3 final-link merge oracle (#7471). GCC and GNU as 2.47 emit
# relocatable SFrame v3 for tests/fixtures/sframe-merge; the TypeLisp static
# ELF linker and GNU ld (-static --gc-sections) link the same inputs, and
# `readelf --sframe` of both outputs, projected onto function symbols and
# function-relative row offsets, must be equal. The script also checks the
# output section and PT_GNU_SFRAME, a link without live descriptors, repeat
# links, and that each unsupported input fails closed.
#
# An assembler older than binutils 2.47 emits SFrame v2, which the linker must
# reject; that check runs everywhere. Without binutils 2.47 the v3 comparison
# is skipped unless SFRAME_MERGE_REQUIRE_ORACLE=1, which makes it required.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
FIXTURES=tests/fixtures/sframe-merge
WORK="$ROOT/target/exp/sframe-merge"
rm -rf "$WORK"
mkdir -p "$WORK"
RUN="$WORK"

skip() {
    if [ "${SFRAME_MERGE_REQUIRE_ORACLE:-0}" = 1 ]; then
        echo "sframe merge oracle: $1" >&2
        exit 1
    fi
    echo "sframe merge oracle: SKIP, $1."
    exit 0
}

for tool in gcc as ld ar readelf od; do
    command -v "$tool" >/dev/null 2>&1 || skip "$tool is not installed"
done
if ! printf '.text\n.cfi_startproc\nret\n.cfi_endproc\n' |
    as --64 --gsframe=yes -o "$RUN/probe.o" - 2>/dev/null; then
    skip "as does not support --gsframe"
fi

"$TL" build tools/linker-bench/driver.tl --stdlib-root src --stdlib-root stdlib -o "$RUN/static-elf"

cc_sframe() {
    gcc -O1 -fno-pic -fno-stack-protector -fno-omit-frame-pointer \
        -ffunction-sections -Wa,--gsframe=yes "$@"
}

# Expect a failed link whose diagnostic contains $1.
reject() {
    expected=$1
    shift
    status=0
    "$RUN/static-elf" "$@" -o "$RUN/rejected" >"$RUN/reject.out" 2>"$RUN/reject.err" || status=$?
    if [ "$status" = 0 ] || ! grep -Fq "$expected" "$RUN/reject.err"; then
        echo "sframe merge oracle: expected rejection '$expected', status $status:" >&2
        cat "$RUN/reject.err" >&2
        exit 1
    fi
}

cc_sframe -c -x c "$FIXTURES/main.c.in" -o "$RUN/main.o"
version=$(readelf --sframe "$RUN/main.o" | sed -n 's/^ *Version: //p' | sed -n '1p')
case "$version" in
    SFRAME_VERSION_3) ;;
    *)
        # An older dialect must never be reinterpreted as v3.
        reject 'sframe v3: unsupported magic or version' "$RUN/main.o"
        skip "GNU as emits ${version:-no} SFrame, the v3 comparison needs binutils 2.47"
        ;;
esac
case "$(ld --version | sed -n '1p')" in
    *"GNU Binutils"*" 2.47"*) ;;
    *) skip "the v3 comparison needs GNU ld 2.47" ;;
esac

gcc -O1 -fno-pic -fno-stack-protector -ffunction-sections -S -x c "$FIXTURES/flex.c.in" -o "$RUN/flex.gcc.s"
{ printf '\t.cfi_sections .sframe\n'; cat "$RUN/flex.gcc.s"; } > "$RUN/flex.s"
as --64 -o "$RUN/flex.o" "$RUN/flex.s"
if readelf -WS "$RUN/flex.o" | grep -q ' \.eh_frame '; then exit 1; fi
as --64 -o "$RUN/frames.o" "$FIXTURES/frames.s.in"
as --64 -o "$RUN/comdat.o" "$FIXTURES/comdat.s.in"
cc_sframe -c -x c "$FIXTURES/lib.c.in" -o "$RUN/lib-use.o"
cc_sframe -DUNUSED_MEMBER -c -x c "$FIXTURES/lib.c.in" -o "$RUN/lib-unused.o"
ar crs "$RUN/lib.a" "$RUN/lib-use.o" "$RUN/lib-unused.o"
set -- "$RUN/main.o" "$RUN/flex.o" "$RUN/frames.o" "$RUN/comdat.o" "$RUN/lib.a"

ld -static -e _tl_start --gc-sections "$@" -o "$RUN/gnu"
"$RUN/static-elf" "$@" -o "$RUN/ours"
"$RUN/static-elf" "$@" -o "$RUN/ours-again"
cmp "$RUN/ours" "$RUN/ours-again"

# Name each descriptor by the function symbol at its start and make row PCs
# relative to it; descriptors are listed by name, rows in table order.
project() {
    readelf -Ws "$1" | awk '$4 == "FUNC" {print $2, $NF}' > "$1.funcs"
    readelf --sframe "$1" > "$1.sframe"
    awk '
        FNR == NR { name[$1] = $2; next }
        function hex(s,   n, i) {
            s = tolower(s); sub(/^0x/, "", s); n = 0
            for (i = 1; i <= length(s); i++) n = 16 * n + index("0123456789abcdef", substr(s, i, 1)) - 1
            return n
        }
        /^ *Flags:/ || /SFRAME_F_/ { $1 = $1; print "header", $0; next }
        /^ *CFA fixed/ || /^ *Num F/ { $1 = $1; print "header", $0; next }
        /func idx/ {
            pc = $6; sub(/,$/, "", pc); start = hex(pc)
            key = sprintf("%016x", start)
            fn = (key in name) ? name[key] : "?" pc
            line = $0; sub(/^.*size = /, "size = ", line)
            print fn, "0", line
            next
        }
        /^ *[0-9a-f]+ / && fn != "" {
            off = hex($1) - start; $1 = ""; $0 = $0; $1 = $1
            print fn, "1", off, $0
        }
    ' "$1.funcs" "$1.sframe" | sort -s -k1,1 -k2,2
}
project "$RUN/gnu" > "$RUN/gnu.rows"
project "$RUN/ours" > "$RUN/ours.rows"
if ! cmp -s "$RUN/gnu.rows" "$RUN/ours.rows"; then
    echo 'sframe merge oracle: merged SFrame differs from GNU ld:' >&2
    diff "$RUN/gnu.rows" "$RUN/ours.rows" >&2 || true
    exit 1
fi
for name in live big realign _tl_start outer handler shared libuse; do
    grep -q "^$name 0 " "$RUN/ours.rows"
done
for name in dead libunused; do
    if grep -q "^$name " "$RUN/ours.rows"; then exit 1; fi
done
test "$(grep -c '^shared 0 size = 2 bytes' "$RUN/ours.rows")" = 1
grep -q '^realign 0 .*attr = "F"' "$RUN/ours.rows"
grep -q '^handler 0 .*attr = "S"' "$RUN/ours.rows"
grep -q 'SFRAME_F_FDE_SORTED' "$RUN/ours.sframe"
grep -q 'SFRAME_F_FDE_FUNC_START_PCREL' "$RUN/ours.sframe"

# One read-only SHT_GNU_SFRAME section, exactly covered by PT_GNU_SFRAME and
# by the first read-only PT_LOAD. GNU ld 2.47 sizes its segment from the
# input tables instead, so only TypeLisp's segment is compared exactly.
set -- $(readelf -WS "$RUN/ours" | sed 's/^ *\[ *[0-9]*\] //' | awk '$1 == ".sframe" {print $2, $4, $5, $7}')
test "$#" = 4 && test "$1" = GNU_SFRAME && test "$4" = A
offset=$((0x$2))
size=$((0x$3))
set -- $(readelf -Wl "$RUN/ours" | awk '$1 == "GNU_SFRAME" {print $2, $5, $6, $7}')
test "$#" = 4 && test "$(($1))" = "$offset" && test "$(($2))" = "$size" &&
    test "$(($3))" = "$size" && test "$4" = R
set -- $(readelf -Wl "$RUN/ours" | awk '$1 == "LOAD" {print $2, $5, $7; exit}')
test "$(($1))" = 0 && test "$3" = R && test "$((offset + size))" -le "$(($2))"

# A link whose descriptors are all dead has neither the section nor PT_GNU_SFRAME.
printf '.text\n.globl _tl_start\n_tl_start: jmp _tl_start\n' > "$RUN/entry.s"
as --64 -o "$RUN/entry.o" "$RUN/entry.s"
"$RUN/static-elf" "$RUN/entry.o" "$RUN/lib-use.o" -o "$RUN/none"
if readelf -WS "$RUN/none" | grep -q ' \.sframe '; then exit 1; fi
if readelf -Wl "$RUN/none" | grep -q GNU_SFRAME; then exit 1; fi

# Rewrite $3 bytes at offset $2 of a copy of $1 (or of bad.o itself) as the
# little-endian value $4.
poke() {
    if [ "$1" != "$RUN/bad.o" ]; then cp "$1" "$RUN/bad.o"; fi
    value=$4
    at=$2
    count=0
    while [ "$count" -lt "$3" ]; do
        printf '%b' "\\0$(printf '%03o' "$((value % 256))")" |
            dd of="$RUN/bad.o" bs=1 seek="$at" conv=notrunc status=none
        value=$((value / 256))
        at=$((at + 1))
        count=$((count + 1))
    done
}
section_field() {
    readelf -WS "$1" | sed 's/^ *\[ *\([0-9]*\)\] /\1 /' | awk -v n="$2" -v f="$3" '$2 == n {print $f}'
}
obj="$RUN/main.o"
sframe=$((0x$(section_field "$obj" .sframe 5)))
rela=$((0x$(section_field "$obj" .rela.sframe 5)))
rela_index=$(section_field "$obj" .rela.sframe 1)
rela_size=$((0x$(section_field "$obj" .rela.sframe 6)))
shoff=$(readelf -Wh "$obj" | awk '/Start of section headers/ {print $5}')
first_field=$(od -An -tu8 -j"$rela" -N8 "$obj" | tr -d ' ')

poke "$obj" $((sframe + 2)) 1 2
reject 'sframe v3: unsupported magic or version' "$RUN/bad.o"
poke "$obj" $((sframe + 4)) 1 1
reject 'sframe v3: unsupported ABI or byte order' "$RUN/bad.o"
poke "$obj" $((sframe + 7)) 1 4
reject 'sframe v3: auxiliary headers are outside the pinned dialect' "$RUN/bad.o"
poke "$obj" $((sframe + 3)) 1 6
reject 'sframe v3: unsupported header flags' "$RUN/bad.o"
poke "$obj" $((sframe + 3)) 1 0
reject 'sframe: relocatable function starts must be field-PC-relative' "$RUN/bad.o"
poke "$obj" $((sframe + first_field)) 8 1
reject 'sframe: nonzero in-place function start' "$RUN/bad.o"
poke "$obj" $((rela + 24 + 8)) 4 2
reject 'sframe: expected PC64 relocation to defined code' "$RUN/bad.o"
first_info=$(od -An -tu8 -j$((rela + 8)) -N8 "$obj" | tr -d ' ')
poke "$obj" $((rela + 24)) 8 "$first_field"
poke "$RUN/bad.o" $((rela + 32)) 8 "$first_info"
poke "$RUN/bad.o" $((rela + 40)) 8 "$(od -An -tu8 -j$((rela + 16)) -N8 "$obj" | tr -d ' ')"
reject 'sframe: duplicate function start relocation' "$RUN/bad.o"
poke "$obj" "$rela" 8 $((first_field + 8))
reject 'sframe: relocation outside a function start field' "$RUN/bad.o"
poke "$obj" $((rela + 16)) 8 65536
reject 'sframe: function range outside code owner' "$RUN/bad.o"
poke "$obj" $((shoff + rela_index * 64 + 32)) 8 $((rela_size - 24))
reject 'sframe: missing function start relocation' "$RUN/bad.o"

echo 'sframe merge oracle: OK'
