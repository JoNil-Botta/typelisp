#!/bin/sh
# GNU SFrame v3 final-link merge oracle (#7471).
#
# usage: scripts/verify-sframe-merge.sh [--rebuild]
#
# Default (the stage2-sframe-merge-oracle gate): the TypeLisp static ELF
# linker links the GCC 16 / GNU as 2.47 relocatable objects checked in under
# tests/fixtures/sframe-merge (see its README). The merged `.sframe` bytes
# must equal the regression golden, the section must be read-only
# SHT_GNU_SFRAME inside the first PT_LOAD with a PT_GNU_SFRAME covering
# exactly its bytes, repeat links must be identical, a link without live
# descriptors must have neither, and each unsupported input (byte-patched
# from the checked-in main.o) must fail closed. When the host compiler emits
# an older SFrame version, that object must be rejected too.
#
# --rebuild additionally requires GNU binutils 2.47 and GCC: it rebuilds the
# objects from their sources, links them with GNU ld (-static --gc-sections)
# and with TypeLisp, and requires every `readelf --sframe` projection
# (function symbols and function-relative row offsets) to equal the
# checked-in GNU ld projection, gnu.rows.expected.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
REBUILD=0
case "${1:-}" in
    '') ;;
    --rebuild) REBUILD=1 ;;
    *)
        echo 'usage: scripts/verify-sframe-merge.sh [--rebuild]' >&2
        exit 2
        ;;
esac
TL=${TYPELISP_BIN:?compiler required}
FIXTURES=tests/fixtures/sframe-merge
RUN="$ROOT/target/exp/sframe-merge"
rm -rf "$RUN"
mkdir -p "$RUN"

fail() {
    echo "sframe merge oracle: $1" >&2
    exit 1
}

for tool in as ar readelf od dd cmp; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool is unavailable: $tool"
done
if [ "$REBUILD" = 1 ]; then
    command -v gcc >/dev/null 2>&1 || fail '--rebuild requires gcc'
    for tool in as ld readelf; do
        case "$("$tool" --version 2>/dev/null | sed -n '1p')" in
            *"GNU Binutils"*" 2.47"*) ;;
            *) fail "--rebuild requires GNU binutils 2.47 $tool" ;;
        esac
    done
fi

"$TL" build tools/linker-bench/driver.tl --stdlib-root src --stdlib-root stdlib -o "$RUN/static-elf"

# Expect a failed link whose diagnostic contains $1.
reject() {
    expected=$1
    shift
    status=0
    "$RUN/static-elf" "$@" -o "$RUN/rejected" >"$RUN/reject.out" 2>"$RUN/reject.err" || status=$?
    if [ "$status" = 0 ] || ! grep -Fq "$expected" "$RUN/reject.err"; then
        cat "$RUN/reject.err" >&2
        fail "expected rejection '$expected', status $status"
    fi
}

# Field $3 of section $2 in `readelf -WS $1`: 1 index, 2 name, 3 type,
# 4 address, 5 offset, 6 size, 7 entry size, 8 flags.
section_field() {
    readelf -WS "$1" | sed 's/^ *\[ *\([0-9]*\)\] /\1 /' |
        awk -v n="$2" -v f="$3" '$2 == n {print $f}'
}

# The hexadecimal bytes of section $2 of $1, 16 per line.
section_hex() {
    offset=$((0x$(section_field "$1" "$2" 5)))
    size=$((0x$(section_field "$1" "$2" 6)))
    od -An -tx1 -v -j"$offset" -N"$size" "$1" | sed 's/^ *//; s/ *$//'
}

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

u64_at() {
    od -An -tu8 -j"$2" -N8 "$1" | tr -d ' '
}

# The raw sh_type of section $2 of the ELF64 file $1. It is read from the
# section header itself because readelf before binutils 2.45 does not name
# SHT_GNU_SFRAME (it prints LOOS+0xffffff4).
section_type() {
    od -An -tu4 -j$(($(header_offset "$1") + $(section_field "$1" "$2" 1) * 64 + 4)) -N4 "$1" |
        tr -d ' '
}

# The file offset of the section header table of $1.
header_offset() {
    readelf -Wh "$1" | awk '/Start of section headers/ {print $5}'
}

# The fixture link: objects, a COMDAT loser and an archive whose second
# member is never selected.
link_inputs() {
    ar crs "$1/lib.a" "$1/lib-use.o" "$1/lib-unused.o"
    printf '%s\n' "$1/main.o" "$1/flex.o" "$1/frames.o" "$1/comdat.o" "$1/lib.a"
}

mkdir "$RUN/fixed"
for name in main flex frames comdat lib-use lib-unused; do
    cp "$FIXTURES/$name.o.in" "$RUN/fixed/$name.o"
done
inputs=$(link_inputs "$RUN/fixed")
# shellcheck disable=SC2086
"$RUN/static-elf" $inputs -o "$RUN/ours"
# shellcheck disable=SC2086
"$RUN/static-elf" $inputs -o "$RUN/ours-again"
cmp -s "$RUN/ours" "$RUN/ours-again" || fail 'repeat links differ'
section_hex "$RUN/ours" .sframe > "$RUN/ours.sframe.hex"
if ! cmp -s "$FIXTURES/ours-sframe.expected" "$RUN/ours.sframe.hex"; then
    diff "$FIXTURES/ours-sframe.expected" "$RUN/ours.sframe.hex" >&2 || true
    fail 'merged .sframe differs from ours-sframe.expected'
fi

# One read-only SHT_GNU_SFRAME section, exactly covered by PT_GNU_SFRAME and
# by the first read-only PT_LOAD. GNU ld 2.47 sizes its segment from the
# input tables instead, so only TypeLisp's segment is checked exactly.
[ "$(section_type "$RUN/ours" .sframe)" = $((0x6ffffff4)) ] ||
    fail '.sframe is not SHT_GNU_SFRAME'
[ "$(section_field "$RUN/ours" .sframe 8)" = A ] ||
    fail '.sframe is not read-only allocated'
offset=$((0x$(section_field "$RUN/ours" .sframe 5)))
size=$((0x$(section_field "$RUN/ours" .sframe 6)))
set -- $(readelf -Wl "$RUN/ours" | awk '$1 == "GNU_SFRAME" {print $2, $5, $6, $7}')
{ [ "$#" = 4 ] && [ "$(($1))" = "$offset" ] && [ "$(($2))" = "$size" ] &&
    [ "$(($3))" = "$size" ] && [ "$4" = R ]; } ||
    fail 'PT_GNU_SFRAME does not describe exactly the .sframe bytes'
set -- $(readelf -Wl "$RUN/ours" | awk '$1 == "LOAD" {print $2, $5, $7; exit}')
{ [ "$(($1))" = 0 ] && [ "$3" = R ] && [ "$((offset + size))" -le "$(($2))" ]; } ||
    fail '.sframe is outside the first read-only PT_LOAD'

# A link whose descriptors are all dead has neither the section nor PT_GNU_SFRAME.
printf '.text\n.globl _tl_start\n_tl_start: jmp _tl_start\n' > "$RUN/entry.s"
as --64 -o "$RUN/entry.o" "$RUN/entry.s"
"$RUN/static-elf" "$RUN/entry.o" "$RUN/fixed/lib-use.o" -o "$RUN/none"
if readelf -WS "$RUN/none" | grep -q ' \.sframe '; then
    fail 'a link without live descriptors has .sframe'
fi
if readelf -Wl "$RUN/none" | grep -q GNU_SFRAME; then
    fail 'a link without live descriptors has PT_GNU_SFRAME'
fi

obj="$RUN/fixed/main.o"
sframe=$((0x$(section_field "$obj" .sframe 5)))
rela=$((0x$(section_field "$obj" .rela.sframe 5)))
rela_index=$(section_field "$obj" .rela.sframe 1)
rela_size=$((0x$(section_field "$obj" .rela.sframe 6)))
shoff=$(header_offset "$obj")
first_field=$(u64_at "$obj" "$rela")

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
# The second relocation becomes an exact copy of the first.
poke "$obj" $((rela + 24)) 8 "$first_field"
poke "$RUN/bad.o" $((rela + 32)) 8 "$(u64_at "$obj" $((rela + 8)))"
poke "$RUN/bad.o" $((rela + 40)) 8 "$(u64_at "$obj" $((rela + 16)))"
reject 'sframe: duplicate function start relocation' "$RUN/bad.o"
poke "$obj" "$rela" 8 $((first_field + 8))
reject 'sframe: relocation outside a function start field' "$RUN/bad.o"
poke "$obj" $((rela + 16)) 8 65536
reject 'sframe: function range outside code owner' "$RUN/bad.o"
poke "$obj" $((shoff + rela_index * 64 + 32)) 8 $((rela_size - 24))
reject 'sframe: missing function start relocation' "$RUN/bad.o"

cc_sframe() {
    gcc -O1 -fno-pic -fno-stack-protector -fno-omit-frame-pointer \
        -ffunction-sections -Wa,--gsframe=yes "$@"
}

# Bonus: a host compiler that emits an older SFrame version produces a table
# the linker must never reinterpret as v3.
if command -v gcc >/dev/null 2>&1 &&
    cc_sframe -c -x c "$FIXTURES/main.c.in" -o "$RUN/host.o" 2>/dev/null; then
    host=$(section_field "$RUN/host.o" .sframe 5)
    if [ -n "$host" ] &&
        [ "$(od -An -tu1 -j$((0x$host + 2)) -N1 "$RUN/host.o" | tr -d ' ')" != 3 ]; then
        reject 'sframe v3: unsupported magic or version' "$RUN/host.o"
    fi
fi

if [ "$REBUILD" = 0 ]; then
    echo 'sframe merge oracle: OK'
    exit 0
fi

# Project `readelf --sframe` of $1: name each descriptor by the function
# symbol at its start and make row PCs relative to it; descriptors are
# listed by name, rows in table order.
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
    ' "$1.funcs" "$1.sframe" | LC_ALL=C sort -s -k1,1 -k2,2
}

same_rows() {
    if ! cmp -s "$FIXTURES/gnu.rows.expected" "$1"; then
        diff "$FIXTURES/gnu.rows.expected" "$1" >&2 || true
        fail "$2 differs from the GNU ld projection gnu.rows.expected"
    fi
}

# Rebuild exactly as tests/fixtures/sframe-merge/README.md records.
built="$RUN/rebuilt"
mkdir "$built"
cc_sframe -c -x c "$FIXTURES/main.c.in" -o "$built/main.o"
gcc -O1 -fno-pic -fno-stack-protector -ffunction-sections -S -x c "$FIXTURES/flex.c.in" -o "$built/flex.gcc.s"
{ printf '\t.cfi_sections .sframe\n'; cat "$built/flex.gcc.s"; } > "$built/flex.s"
as --64 -o "$built/flex.o" "$built/flex.s"
as --64 -o "$built/frames.o" "$FIXTURES/frames.s.in"
as --64 -o "$built/comdat.o" "$FIXTURES/comdat.s.in"
cc_sframe -c -x c "$FIXTURES/lib.c.in" -o "$built/lib-use.o"
cc_sframe -DUNUSED_MEMBER -c -x c "$FIXTURES/lib.c.in" -o "$built/lib-unused.o"
if readelf -WS "$built/flex.o" | grep -q ' \.eh_frame '; then
    fail 'flex.o must carry SFrame only, but has .eh_frame'
fi
inputs=$(link_inputs "$built")
# shellcheck disable=SC2086
ld -static -e _tl_start --gc-sections $inputs -o "$RUN/gnu"
# shellcheck disable=SC2086
"$RUN/static-elf" $inputs -o "$RUN/ours-rebuilt"
project "$RUN/gnu" > "$RUN/gnu.rows"
project "$RUN/ours-rebuilt" > "$RUN/ours-rebuilt.rows"
project "$RUN/ours" > "$RUN/ours.rows"
same_rows "$RUN/gnu.rows" 'GNU ld of the rebuilt objects'
same_rows "$RUN/ours-rebuilt.rows" 'TypeLisp of the rebuilt objects'
same_rows "$RUN/ours.rows" 'TypeLisp of the checked-in objects'
for name in live big realign _tl_start outer handler shared libuse; do
    grep -q "^$name 0 " "$RUN/ours.rows" || fail "live function $name has no descriptor"
done
for name in dead libunused; do
    if grep -q "^$name " "$RUN/ours.rows"; then
        fail "dead function $name kept its descriptor"
    fi
done
[ "$(grep -c '^shared 0 size = 2 bytes' "$RUN/ours.rows")" = 1 ] ||
    fail 'the COMDAT winner shared must have exactly one descriptor'
grep -q '^realign 0 .*attr = "F"' "$RUN/ours.rows" || fail 'realign lost its FLEX type'
grep -q '^handler 0 .*attr = "S"' "$RUN/ours.rows" || fail 'handler lost its signal-frame flag'
grep -q 'SFRAME_F_FDE_SORTED' "$RUN/ours.sframe" || fail 'output lacks SFRAME_F_FDE_SORTED'
grep -q 'SFRAME_F_FDE_FUNC_START_PCREL' "$RUN/ours.sframe" ||
    fail 'output lacks SFRAME_F_FDE_FUNC_START_PCREL'
echo 'sframe merge oracle: OK (with the GNU binutils 2.47 rebuild)'
