#!/bin/sh
set -eu
. scripts/lib-gate.sh
WORK=$1
llvm-dwarfdump --verify "$WORK/structs" > "$WORK/structs.verify" 2>&1 || {
    cat "$WORK/structs.verify"
    fail "struct parameter DWARF verification failed"
}
readelf --debug-dump=info "$WORK/structs" > "$WORK/structs.info"
readelf --debug-dump=loc "$WORK/structs" > "$WORK/structs.locations"
grep -F 'DW_TAG_structure_type' "$WORK/structs.info" >/dev/null
grep -F 'DW_TAG_pointer_type' "$WORK/structs.info" >/dev/null
grep -E 'DW_AT_data_member_location: (4|0x4)$' "$WORK/structs.info" >/dev/null
grep -E 'DW_AT_data_member_location: (16|0x10)$' "$WORK/structs.info" >/dev/null
grep -F 'DW_OP_piece' "$WORK/structs.locations" >/dev/null
grep -F 'DW_OP_deref' "$WORK/structs.locations" >/dev/null
awk '
    /Abbrev Number:/ { unavailable = 0 }
    /DW_AT_name .*: unavailable$/ { unavailable = 1; names++ }
    unavailable && /DW_AT_location/ { located++ }
    END { exit !(names == 1 && located == 0) }
' "$WORK/structs.info" || fail "written aggregate advertised its incoming storage"
awk '
    /Abbrev Number:/ { owner = 0 }
    /DW_AT_name .*: owner$/ { owner = 1; names++ }
    owner && /DW_AT_location/ { located++ }
    END { exit !(names == 1 && located == 0) }
' "$WORK/structs.info" || fail "move-only parameter advertised an unproven location"
gdb -nx -q -batch \
    -ex "break 'structs.tl::probe'" \
    -ex "break 'structs.tl::stack-probe'" \
    -ex "break 'structs.tl::written'" \
    -ex "break 'structs.tl::ownership-probe'" \
    -ex run \
    -ex 'printf "ONE=%d,%d\n", small.lo, small.hi' \
    -ex 'printf "PAIR=%lld,%lld\n", pair.left, pair.right' \
    -ex 'printf "INDIRECT=%lld,%lld,%lld\n", large.head, large.middle, large.tail' \
    -ex 'printf "REFERENCE=%lld,%lld\n", node->value, node->next->value' \
    -ex continue \
    -ex 'printf "STACK_PAIR=%lld,%lld\n", stacked.left, stacked.right' \
    -ex continue -ex 'info args' \
    -ex continue \
    -ex 'printf "RAW=%lld\n", raw->value' \
    -ex 'info args' -ex continue \
    --args "$WORK/structs" > "$WORK/structs.gdb" 2>&1 || {
    cat "$WORK/structs.gdb"
    fail "GDB could not inspect struct parameter fields"
}
grep -Fx 'ONE=-17,42005' "$WORK/structs.gdb"
grep -Fx 'PAIR=101,202' "$WORK/structs.gdb"
grep -Fx 'INDIRECT=304,405,506' "$WORK/structs.gdb"
grep -Fx 'REFERENCE=909,707' "$WORK/structs.gdb"
grep -Fx 'STACK_PAIR=1101,2202' "$WORK/structs.gdb"
grep -Fx 'unavailable = <optimized out>' "$WORK/structs.gdb"
grep -Fx 'RAW=707' "$WORK/structs.gdb"
grep -Fx 'owner = <optimized out>' "$WORK/structs.gdb"
grep -Fx 'marker = 604' "$WORK/structs.gdb"
grep -F 'exited normally' "$WORK/structs.gdb" >/dev/null
