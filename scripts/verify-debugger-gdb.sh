#!/usr/bin/env sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
export LC_ALL=C
export DEBUGINFOD_URLS=
for tool in gdb readelf llvm-dwarfdump objcopy; do
    command -v "$tool" >/dev/null || fail "DWARF parameter verification requires $tool"
done
gdb --version | sed -n '1p'
WORK="$ROOT/target/exp/dwarf-params/gate"
FIXTURES="$ROOT/tests/fixtures/dwarf-parameters"
mkdir -p "$WORK/sections"

# A package entry's logical owner is empty. Its line table must still use
# the remapped source path, as must declarations from the imported module.
PACKAGE="$WORK/package"
REMAPPED_PACKAGE=/typelisp/dwarf-package
mkdir -p "$PACKAGE/src"
printf '%s\n' '(package (name "dwarfpaths") (version "0.1.0") (kind bin))' > "$PACKAGE/typelisp.pkg"
printf '%s\n' '(import helper)' '(import stdlib.math)' \
    '(define (main) : i64 (- (math.i64-abs (helper.value)) 37))' > "$PACKAGE/src/main.tl"
printf '%s\n' '(define (value) : i64 -37)' > "$PACKAGE/src/helper.tl"
TYPELISP_REMAP_PATH_PREFIX="$PACKAGE=$REMAPPED_PACKAGE" \
    "$COMPILER" build --manifest-path "$PACKAGE/typelisp.pkg" --no-prebuilt-stdlib --debug --opt-level 0
readelf --debug-dump=rawline "$PACKAGE/target/dev/dwarfpaths.o" > "$WORK/package.rawline"
readelf --debug-dump=decodedline "$PACKAGE/target/dev/dwarfpaths.o" > "$WORK/package.decodedline"
grep -F "$REMAPPED_PACKAGE/src/main.tl" "$WORK/package.rawline" ||
    fail "package object has no remapped application file"
grep -F "$REMAPPED_PACKAGE/src/helper.tl" "$WORK/package.rawline" ||
    fail "package object has no remapped import file"
grep -E 'main\.tl[[:space:]]+3[[:space:]]+0x' "$WORK/package.decodedline" ||
    fail "package object has no line row for main"
gdb -nx -q -batch -ex 'info line main' "$PACKAGE/target/dev/dwarfpaths" > "$WORK/package.gdb"
grep -F "Line 3 of \"$REMAPPED_PACKAGE/src/main.tl\" starts at address" "$WORK/package.gdb" ||
    fail "GDB did not locate the package entry"

"$COMPILER" build --manifest-path "$PACKAGE/typelisp.pkg" --no-prebuilt-stdlib --release
"$PACKAGE/target/release/dwarfpaths"
readelf -SW "$PACKAGE/target/release/dwarfpaths.o" > "$WORK/package.release-sections"
if grep -q '\.debug_' "$WORK/package.release-sections"; then
    fail "release package contains debug sections"
fi

TYPELISP_REMAP_PATH_PREFIX="$FIXTURES=/typelisp/dwarf-parameters" \
    "$COMPILER" build "$FIXTURES/main.tl" --debug --opt-level 0 -o "$WORK/debug"
for level in 1 2 s; do
    "$COMPILER" build "$FIXTURES/main.tl" --debug --opt-level "$level" -o "$WORK/optimized-$level"
    readelf --debug-dump=info "$WORK/optimized-$level" > "$WORK/optimized-$level.info"
    if grep -Eq 'DW_TAG_formal_parameter|DW_AT_location' "$WORK/optimized-$level.info"; then
        fail "opt-level $level advertised parameter locations"
    fi
done
"$COMPILER" build "$FIXTURES/main.tl" --opt-level 0 -o "$WORK/plain"

llvm-dwarfdump --verify "$WORK/debug" > "$WORK/verify.txt" 2>&1 || {
    cat "$WORK/verify.txt"
    fail "DWARF verification failed"
}
readelf --debug-dump=info "$WORK/debug" > "$WORK/info.txt"
readelf --debug-dump=rawline "$WORK/debug" > "$WORK/lines.txt"
readelf --debug-dump=loc "$WORK/debug" > "$WORK/locations.txt"
grep -Eq 'Version:[[:space:]]+5' "$WORK/info.txt"
grep -Eq 'DWARF Version:[[:space:]]+5' "$WORK/lines.txt"
grep -F '/typelisp/dwarf-parameters/main.tl' "$WORK/info.txt" >/dev/null
grep -F '/typelisp/dwarf-parameters/helper.tl' "$WORK/lines.txt" >/dev/null
grep -F 'DW_OP_fbreg' "$WORK/locations.txt" >/dev/null
readelf -SW "$WORK/plain" > "$WORK/plain-sections.txt"
if grep -q '\.debug_' "$WORK/plain-sections.txt"; then
    fail "plain build contains debug sections"
fi
gdb -nx -q -batch \
    -ex "set substitute-path /typelisp/dwarf-parameters $FIXTURES" \
    -ex "break 'helper.tl::helper/probe'" \
    -ex run \
    -ex 'info args' \
    -ex 'printf "SIGNED=%d,%d,%d,%lld\n", a, b, c, d' \
    -ex 'printf "UNSIGNED=%u,%u,%u,%llu\n", e, f, g, h' \
    -ex 'printf "BOOL_CHAR=%d,%d\n", ready, mark' \
    -ex 'info line' -ex next -ex 'info line' \
    --args "$WORK/debug" > "$WORK/gdb.txt" 2>&1 || {
    cat "$WORK/gdb.txt"
    fail "GDB could not inspect the debug executable"
}
grep -Fx 'SIGNED=-7,-301,-72001,-10000000301' "$WORK/gdb.txt"
grep -Fx 'UNSIGNED=239,65001,4000000007,18000000000000000001' "$WORK/gdb.txt"
grep -Fx 'BOOL_CHAR=1,81' "$WORK/gdb.txt"
grep -E 'starts at address.*<.*probe' "$WORK/gdb.txt" |
    sed -n 's/^Line \([0-9][0-9]*\).*helper\.tl.*/\1/p' > "$WORK/step-lines.txt"
[ "$(sort -u "$WORK/step-lines.txt" | wc -l)" -eq 2 ] || fail "GDB did not step between source lines"

# The raw entry has not executed the spills yet.
gdb -nx -q -batch -ex 'break *_tl_helper_helper_probe' -ex run -ex 'info args' \
    --args "$WORK/debug" > "$WORK/entry.txt" 2>&1
grep -Fx 'a = <optimized out>' "$WORK/entry.txt"
# At the return instruction, leave has already restored the caller's frame.
gdb -nx -q -batch -ex "disassemble 'helper.tl::helper/probe'" \
    --args "$WORK/debug" > "$WORK/disassembly.txt" 2>&1
return_pc=$(awk '/[[:space:]]ret[q]?[[:space:]]*$/ {print $1; exit}' "$WORK/disassembly.txt")
[ -n "$return_pc" ] || fail "could not find the fixture return instruction"
gdb -nx -q -batch -ex "break *$return_pc" -ex run -ex 'info args' \
    --args "$WORK/debug" > "$WORK/return.txt" 2>&1
grep -Fx 'a = <optimized out>' "$WORK/return.txt"

"$COMPILER" build "$FIXTURES/guards.tl" --debug --opt-level 0 -o "$WORK/guards"
llvm-dwarfdump --verify "$WORK/guards" > "$WORK/guards.verify" 2>&1 || {
    cat "$WORK/guards.verify"
    fail "guard fixture DWARF verification failed"
}
readelf --debug-dump=info "$WORK/guards" > "$WORK/guards.info"
awk '
    /Abbrev Number:/ { env = 0 }
    /DW_AT_name .*: __tl_env$/ { env = 1; names++ }
    env && /DW_AT_artificial/ { artificial++ }
    env && /DW_AT_location/ { located++ }
    END { exit !(names == 2 && artificial == 1 && located == 1) }
' "$WORK/guards.info" || fail "expected one artificial environment and one located source __tl_env parameter"
gdb -nx -q -batch \
    -ex "break 'guards.tl::constant'" \
    -ex 'break __tl_lambda_main_0' \
    -ex 'break __tl_lambda_main_1' \
    -ex "break 'guards.tl::probe'" \
    -ex run -ex 'info args' \
    -ex continue -ex 'info args' \
    -ex continue -ex 'info args' \
    -ex continue -ex 'info args' -ex next -ex 'info args' \
    -ex continue \
    --args "$WORK/guards" > "$WORK/guards.txt" 2>&1
grep -Fx '_unused = 712345' "$WORK/guards.txt"
grep -Fx 'delta = 10' "$WORK/guards.txt"
grep -Fx '__tl_env = <optimized out>' "$WORK/guards.txt"
grep -Fx '__tl_env = 44' "$WORK/guards.txt"
grep -Fx 'data = <optimized out>' "$WORK/guards.txt"
grep -Fx 'mutable = <optimized out>' "$WORK/guards.txt"
grep -Fx 'keep = 33' "$WORK/guards.txt"
grep -E '^[0-9]+[[:space:]]+\(set! \(deref out\) copied\)' "$WORK/guards.txt"
grep -E '^[0-9]+[[:space:]]+\(set! mutable ' "$WORK/guards.txt"
[ "$(grep -cFx 'copied = 71' "$WORK/guards.txt")" -eq 2 ] || fail "GDB lost the copied scalar at the output store"
grep -F 'exited normally' "$WORK/guards.txt" >/dev/null

"$COMPILER" compile "$FIXTURES/structs.tl" --debug --verify-ir --opt-level 0 -o "$WORK/structs.s"
"$COMPILER" build "$FIXTURES/structs.tl" --debug --opt-level 0 -o "$WORK/structs"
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

"$COMPILER" build tools/dwarf-inventory/main.tl --stdlib-root src --stdlib-root stdlib -o "$WORK/dwarf-inventory"
for fixture in debug structs; do
    : > "$WORK/sections/sections.tsv"
    index=0
    for section in .debug_info .debug_abbrev .debug_line .debug_rnglists .debug_loclists; do
        index=$((index + 1))
        objcopy --dump-section "$section=$WORK/sections/$section.bin" "$WORK/$fixture" "$WORK/extracted"
        printf '%s\t%s\t%s\tno\t%s.bin\n' "$index" "$section" "$(wc -c < "$WORK/sections/$section.bin")" "$section" \
            >> "$WORK/sections/sections.tsv"
    done
    "$WORK/dwarf-inventory" "$WORK/sections" | tee "$WORK/$fixture.scanner.txt"
    grep -q '^units=1 ' "$WORK/$fixture.scanner.txt" || fail "TypeLisp DWARF scanner did not find one unit for $fixture"
done
