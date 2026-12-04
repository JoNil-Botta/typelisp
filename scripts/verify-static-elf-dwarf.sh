#!/bin/sh
# Called by the static ELF gate with its built compiler, explicit driver, and
# private run directory. Keep the full input for the GNU debugger oracle.
set -eu
TL=$1
LINK=$2
D=$3/dwarf
mkdir "$D"
export LC_ALL=C DEBUGINFOD_URLS=
fixture=tests/fixtures/dwarf-parameters/main.tl
for level in 0 1 2 s; do
    "$TL" compile "$fixture" --debug --opt-level "$level" --no-prebuilt-stdlib --stdlib-root stdlib -o "$D/$level.s"
    "$TL" assemble "$D/$level.s" -o "$D/$level.o"
    "$LINK" "$D/$level.o" -o "$D/$level.elf"
    "$LINK" --phase-profile "$D/$level.o" -o "$D/$level.repeat" 2>"$D/$level.profile"
    cmp "$D/$level.elf" "$D/$level.repeat"
    llvm-dwarfdump --verify "$D/$level.elf"
    readelf --debug-dump=info "$D/$level.elf" >"$D/$level.info"
    readelf --debug-dump=decodedline "$D/$level.elf" >"$D/$level.lines"
    grep -Eq 'helper.tl +12 +0x' "$D/$level.lines"
    case $level in
        0)
            grep -Eq 'Version: +5' "$D/$level.info"
            grep -q 'DW_TAG_formal_parameter' "$D/$level.info"
            ;;
        *) grep -Eq 'Version: +4' "$D/$level.info" ;;
    esac
done
ld -static -e _tl_start --gc-sections -z start-stop-gc "$D/0.o" -o "$D/gnu"
for exe in gnu 0.elf; do
    gdb -nx -q -batch -ex "break 'helper.tl::helper/probe'" -ex run -ex 'info args' \
        -ex bt -ex 'info line' -ex next -ex 'info line' --args "$D/$exe" >"$D/$exe.gdb" 2>&1
    grep -Eq '^#0 .*helper/probe' "$D/$exe.gdb"
    grep -Eq '^#1 .*main' "$D/$exe.gdb"
    sed -n -e '/^[a-z]* = /p' -e 's/^Line \([0-9][0-9]*\) of .*helper.tl.*/line \1/p' "$D/$exe.gdb" >"$D/$exe.values"
    grep -Fx 'h = 18000000000000000001' "$D/$exe.values"
    grep -Fx 'line 12' "$D/$exe.values"
    grep -Fx 'line 17' "$D/$exe.values"
done
cmp "$D/gnu.values" "$D/0.elf.values"
probe_address() { nm "$1" | awk '$3 == "_tl_helper_helper_probe" { print $1 }'; }
test -n "$(probe_address "$D/0.elf")"
test "$(probe_address "$D/gnu")" != "$(probe_address "$D/0.elf")"

# Add two independently collectible contributions to compiler-emitted assembly.
# The removed one precedes the retained one in each list and DIE stream.
i64_type=$(awk '$1 == ".tl_dwarf_type" { if ($NF == "\"i64\"") { print n+0; exit }; n++ }' "$D/0.s")
test -n "$i64_type"
owner() {
    cat <<ASM
.section .text.dwarf_$1,"ax",@progbits
.type dwarf_$1,@function
.loc 2 $2 1
.tl_dwarf_function 2, "dwarf_$1"
dwarf_$1:
.cfi_startproc
pushq %rbp
.cfi_def_cfa_offset 16
movq %rsp,%rbp
.cfi_def_cfa_register %rbp
.tl_dwarf_parameter $i64_type, -8, 0, 0, "$1"
.tl_dwarf_home
movq %rdi,%rax
leave
ret
.cfi_endproc
.size dwarf_$1, . - dwarf_$1
ASM
}
for kind in clean dead; do
    {
        cat "$D/0.s"
        if [ "$kind" = dead ]; then owner removed 4444; fi
        owner retained 3333
        printf '.text\n.quad dwarf_retained\n'
    } >"$D/$kind.s"
    "$TL" assemble "$D/$kind.s" -o "$D/$kind.o"
    "$LINK" "$D/$kind.o" -o "$D/$kind.elf"
done
readelf --debug-dump=info "$D/dead.o" | grep -q 'DW_AT_name .*: dwarf_removed'
readelf --debug-dump=info "$D/dead.elf" | grep -q 'DW_AT_name .*: dwarf_retained'
cmp "$D/clean.elf" "$D/dead.elf"
llvm-dwarfdump --verify "$D/dead.elf"

# A physically discarded COMDAT contribution can still carry DWARF RELAs to
# its local section symbol. Resolving those by name would describe the winner.
cat >"$D/winner.s" <<'ASM'
.section .text.dwarf_removed,"axG",@progbits,dwarf_removed,comdat
.globl dwarf_removed
.type dwarf_removed,@function
dwarf_removed: ret
ASM
as -mx86-used-note=no "$D/winner.s" -o "$D/winner.o"
sed 's/^\.section \.text.dwarf_removed,"ax",@progbits$/.section .text.dwarf_removed,"axG",@progbits,dwarf_removed,comdat\
.globl dwarf_removed/' "$D/dead.s" >"$D/loser.s"
"$TL" assemble "$D/loser.s" -o "$D/loser.o"
"$LINK" "$D/winner.o" "$D/loser.o" -o "$D/loser.elf"
"$LINK" "$D/winner.o" "$D/clean.o" -o "$D/winner-clean.elf"
cmp "$D/winner-clean.elf" "$D/loser.elf"

# Change one operand at a time in the actual producer's ELF. Each rejection
# must precede publication, even if the caller supplied an existing output.
section_offset() {
    readelf -WS "${2:-$D/0.o}" | awk -v section="$1" '{sub(/^.*\] +/, ""); if ($1 == section) print "0x" $4}'
}
reject_field() {
    cp "${4:-$D/0.o}" "$D/invalid.o"
    printf '%b' "$2" | dd of="$D/invalid.o" bs=1 seek="$1" conv=notrunc status=none
    if "$LINK" "$D/invalid.o" -o "$D/0.elf" 2>"$D/reject.err"; then exit 1; fi
    grep -Fq "$3" "$D/reject.err"
    cmp "$D/0.elf" "$D/0.repeat"
}
info=$(section_offset .rela.debug_info)
line=$(section_offset .rela.debug_line)
ranges=$(section_offset .rela.debug_rnglists)
loc=$(section_offset .debug_loclists)
reject_field "$((info))" '\007' 'invalid DWARF relocation'
reject_field "$((info+8))" '\001' 'invalid DWARF relocation'
reject_field "$((info+16))" '\001' 'DWARF section offset'
reject_field "$((line+23))" '\177' 'invalid DWARF relocation'
reject_field "$((ranges+16))" '\001' 'DWARF range does not match line owner'
reject_field "$((loc+12))" '\006' 'DWARF location list terminator'
# A ref4 to the CU root is an actual DIE, but cannot describe the parameter's type.
member_offset() {
    readelf --debug-dump=info "$D/0.o" | awk -v field="$1" '$2 == field {gsub(/[<>]/,"",$1); print "0x" $1; exit}'
}
raw_info=$(section_offset .debug_info)
type_field=$(readelf --debug-dump=info "$D/0.o" | awk '
    /Abbrev Number:/ { parameter = /DW_TAG_formal_parameter/ }
    parameter && $2 == "DW_AT_type" { gsub(/[<>]/,"",$1); print "0x" $1; exit }
')
high_pc=$(member_offset DW_AT_high_pc)
reject_field "$((raw_info+type_field))" '\014\000\000\000' 'parameter type must reference a type DIE'
reject_field "$((raw_info+high_pc+7))" '\177' 'subprogram outside code section'
# The first two sec_offset operands use the same width, with distinct targets.
cp "$D/0.o" "$D/invalid.o"
dd if="$D/0.o" of="$D/invalid.o" bs=1 skip="$((info+24+12))" seek="$((info+12))" count=4 conv=notrunc status=none
if "$LINK" "$D/invalid.o" -o "$D/0.elf" 2>"$D/reject.err"; then exit 1; fi
grep -Fq 'invalid DWARF relocation' "$D/reject.err"
cmp "$D/0.elf" "$D/0.repeat"
# Relocation rows need not be physically ordered. Preserve their symbol IDs.
cp "$D/0.o" "$D/reordered.o"
dd if="$D/0.o" of="$D/reordered.o" bs=1 skip="$((info))" seek="$((info+24))" count=24 conv=notrunc status=none
dd if="$D/0.o" of="$D/reordered.o" bs=1 skip="$((info+24))" seek="$((info))" count=24 conv=notrunc status=none
"$LINK" "$D/reordered.o" -o "$D/reordered.elf"
cmp "$D/0.elf" "$D/reordered.elf"

# A post-link mutation confined to a debug payload invalidates the image ID.
cp "$D/0.elf" "$D/changed.elf"
abbrev=$(section_offset .debug_abbrev "$D/changed.elf")
printf '\002' | dd of="$D/changed.elf" bs=1 seek="$((abbrev))" conv=notrunc status=none
"$4" --benchmark-dwarf-frames "$D/manifest" "$D/profile" "$D/0.o"
for verify in --verify-semantic --verify-replay; do
    "$4" "$verify" "$D/0.elf" "$D/manifest" "$D/profile"
    if "$4" "$verify" "$D/changed.elf" "$D/manifest" "$D/profile" 2>"$D/verify-id.err"; then exit 1; fi
    grep -Fq 'digest mismatch' "$D/verify-id.err"
done

fixture=tests/fixtures/dwarf-parameters/structs.tl
"$TL" compile "$fixture" --debug --opt-level 0 --no-prebuilt-stdlib --stdlib-root stdlib -o "$D/structs.s"
"$TL" assemble "$D/structs.s" -o "$D/structs.o"
"$LINK" "$D/structs.o" -o "$D/structs"
"$D/structs"
sh scripts/verify-dwarf-struct-values.sh "$D"
gdb -nx -q -batch -ex "disassemble 'structs.tl::probe'" "$D/structs" >"$D/structs.dis"
ret=$(awk '/[[:space:]]ret[q]?[[:space:]]*$/ {print $1; exit}' "$D/structs.dis")
test -n "$ret"
for pc in _tl_structs_probe "$ret"; do
    gdb -nx -q -batch -ex "break *$pc" -ex run -ex 'info args' "$D/structs" >"$D/structs.$pc.gdb" 2>&1
    for name in small pair large node; do
        grep -Fx "$name = <optimized out>" "$D/structs.$pc.gdb"
    done
done

# Corrupt the second piece width and both aggregate ref4 forms separately.
# Each malformed input must leave an existing destination intact.
readelf --debug-dump=loc "$D/structs.o" >"$D/structs.locations"
readelf --debug-dump=info "$D/structs.o" >"$D/structs.info"
piece_end=$(awk '/DW_OP_piece/ { getline; print "0x" $1; exit }' "$D/structs.locations")
test -n "$piece_end"
loc=$(section_offset .debug_loclists "$D/structs.o")
info=$(section_offset .debug_info "$D/structs.o")
reject_field "$((loc+piece_end-1))" '\007' 'invalid DWARF location range or expression' "$D/structs.o"
for kind in pointer_type member; do
    field=$(awk -v tag="(DW_TAG_$kind)" '
        /Abbrev Number:/ { selected = index($0, tag) }
        selected && $2 == "DW_AT_type" { gsub(/[<>]/,"",$1); print "0x" $1; exit }
    ' "$D/structs.info")
    test -n "$field"
    case $kind in
        pointer_type) message='invalid DWARF pointer type' ;;
        member) message='invalid DWARF member' ;;
    esac
    reject_field "$((info+field))" '\014\000\000\000' "$message" "$D/structs.o"
done

# Small.hi is a four-byte field at offset four of an eight-byte aggregate.
field=$(awk '
    $2 == "DW_AT_name" { hi = ($NF == "hi") }
    hi && $2 ~ /^DW_AT_data_member_location/ { gsub(/[<>]/,"",$1); print "0x" $1; exit }
' "$D/structs.info")
test -n "$field"
reject_field "$((info+field))" '\011' 'invalid DWARF member' "$D/structs.o"
reject_field "$((info+field))" '\005' 'invalid DWARF member extent' "$D/structs.o"

# Compare the inline String and borrowed str descriptors emitted by the current producer.
"$TL" compile tests/fixtures/dwarf-parameters/string-layout.tl --debug --opt-level 0 --no-prebuilt-stdlib --stdlib-root stdlib -o "$D/string.s"
# Borrowed str points at the same inline descriptor used by Packet.text.
awk '
    $1 == ".tl_dwarf_type" {
        if ($NF == "\"String\"") { string_id = n+0; descriptor = ($2 == "59," && $3 == "16,") }
        if ($0 ~ /"\(& str\)"$/) { pointer = ($2 == "15," && $3 == "8,"); id = $4+0 }
        n++
    }
    $1 == ".tl_dwarf_member" && $NF == "\"text\"" { field = $2+0 }
    END { exit !(descriptor && pointer && id == string_id && field == string_id) }
' "$D/string.s"
"$TL" assemble "$D/string.s" -o "$D/string.o"
"$LINK" "$D/string.o" -o "$D/string"
ld -static -e _tl_start --gc-sections -z start-stop-gc "$D/string.o" -o "$D/string.gnu"
TYPELISP_SYSROOT=none TYPELISP_LINUX_CC="$3/deny/configured-cc" PATH="$3/deny:$PATH" \
    "$TL" build tests/fixtures/dwarf-parameters/string-layout.tl -g --opt-level 0 --no-prebuilt-stdlib --stdlib-root stdlib -o "$D/string.public"
test ! -e "$ELF_DENIED"
for exe in "$D/string" "$D/string.gnu" "$D/string.public"; do
    "$exe"
    llvm-dwarfdump --verify "$exe"
    gdb -nx -q -batch -ex "break 'string-layout.tl::probe'" -ex run \
        -ex 'set language c' \
        -ex 'printf "sentinel=%lld offset=%ld length=%lld\n", wrapper->packet.sentinel, (char*)&wrapper->packet.sentinel - (char*)&wrapper->packet.text, ((long long*)&wrapper->packet.text)[1]' \
        --args "$exe" > "$exe.gdb" 2>&1
    grep -Fx 'sentinel=33 offset=16 length=4' "$exe.gdb"
done
