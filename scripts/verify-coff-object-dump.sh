#!/bin/sh
# Compare linker_coff_object_reader's structural dump with llvm-readobj for the
# checked-in COFF fixtures and for objects the installed LLVM writes now:
# clang-cl /Od and /O2 builds of the fixture source (below) and a section whose 65,536
# relocations need the IMAGE_SCN_LNK_NRELOC_OVFL encoding (too large to check
# in; the normal tests build its exact layout).
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
WORK=target/exp/coff-object-dump
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXX")
trap 'rm -rf "$RUN"' EXIT
trap 'exit 1' HUP INT TERM

# Ubuntu's versioned LLVM packages install the tools together under /usr/lib.
if ! command -v llvm-readobj >/dev/null 2>&1 || ! command -v clang-cl >/dev/null 2>&1; then
    for suite in $(printf '%s\n' /usr/lib/llvm-*/bin | LC_ALL=C sort -Vr); do
        if [ -x "$suite/llvm-readobj" ] && [ -x "$suite/clang-cl" ]; then
            PATH="$suite:$PATH"
            break
        fi
    done
fi
for tool in llvm-readobj clang clang-cl; do
    command -v "$tool" >/dev/null 2>&1 || { echo "COFF dump oracle requires $tool" >&2; exit 1; }
done

# Project `llvm-readobj --sections --relocations --symbols` of one object onto
# the S/R/Y/A lines of linker_coff_object_reader_test_dump `shape`.
readobj_projection() {
    awk '
# Project `llvm-readobj --sections --relocations --symbols` of one COFF or
# bigobj object onto the S/R/Y/A lines of linker_coff_object_reader_test_dump
# `shape`. Section relocation counts are the rows llvm-readobj lists, so an
# overflowed section reports its real count rather than the 0xffff marker.
function hex(s,    i, c, v) {
    sub(/^0x/, "", s)
    v = 0
    for (i = 1; i <= length(s); i++) {
        c = index("0123456789abcdef", tolower(substr(s, i, 1))) - 1
        v = v * 16 + c
    }
    return v
}
# The value inside the last "(...)" of the line.
function paren(line,    s) {
    if (index(line, "(") == 0) return $NF
    s = line
    sub(/\)[^)]*$/, "", s)
    sub(/.*\(/, "", s)
    return s
}
function number(s) {
    return (s ~ /^0x/) ? hex(s) : s + 0
}
function rest(line) {
    sub(/^[^:]*: /, "", line)
    return line
}
function flush_sections(    i, k) {
    for (i = 1; i <= sections; i++) {
        printf "S\t%s\t%d\t%d\t%d\t%d\n", sname[i], schar[i], ssize[i], rcount[i] + 0, slines[i]
        for (k = 1; k <= rcount[i]; k++) print rel[i, k]
    }
    sections = 0
}
function flush_symbol() {
    if (have) {
        printf "Y\t%s\t%d\t%s\t%s\t%d\t%d\t%d\n", yname, slot, yvalue, ysection, ytype, ystorage, yaux
        printf "%s", aux
        slot += 1 + yaux
    }
    have = 0
    aux = ""
}
BEGIN {
    split("ABSOLUTE ADDR64 ADDR32 ADDR32NB REL32 REL32_1 REL32_2 REL32_3 REL32_4 REL32_5 SECTION SECREL SECREL7 TOKEN SREL32 PAIR SSPAN32", names, " ")
    for (i = 1; i <= 17; i++) kind["IMAGE_REL_AMD64_" names[i]] = i - 1
    mode = ""
    slot = 0
}
/^Sections \[/ { mode = "sections"; next }
/^Relocations \[/ { mode = "relocations"; next }
/^Symbols \[/ { mode = "symbols"; flush_sections(); next }
mode == "sections" && $1 == "Number:" { sections = $2 + 0; next }
mode == "sections" && $1 == "Name:" { sname[sections] = $2; next }
mode == "sections" && $1 == "RawDataSize:" { ssize[sections] = $2; next }
mode == "sections" && $1 == "LineNumberCount:" { slines[sections] = $2; next }
mode == "sections" && $1 == "Characteristics" { schar[sections] = hex(paren($0)); next }
mode == "relocations" && $1 == "Section" { current = paren($2) + 0; next }
mode == "relocations" && $1 ~ /^0x/ {
    if (!($2 in kind)) { print "unknown relocation " $2 > "/dev/stderr"; exit 1 }
    rcount[current]++
    rel[current, rcount[current]] = sprintf("R\t%d\t%d\t%d", hex($1), paren($0), kind[$2])
    next
}
mode == "symbols" && $1 == "Symbol" && $2 == "{" { flush_symbol(); have = 1; next }
mode == "symbols" && $1 == "Name:" && !inaux { yname = rest($0); next }
mode == "symbols" && $1 == "Value:" { yvalue = $2; next }
mode == "symbols" && $1 == "Section:" && !inaux { ysection = paren($0); next }
mode == "symbols" && $1 == "BaseType:" { base = hex(paren($0)); next }
mode == "symbols" && $1 == "ComplexType:" { ytype = hex(paren($0)) * 16 + base; next }
mode == "symbols" && $1 == "StorageClass:" { ystorage = hex(paren($0)); next }
mode == "symbols" && $1 == "AuxSymbolCount:" { yaux = $2; next }
mode == "symbols" && $1 == "AuxSectionDef" { inaux = "section"; next }
mode == "symbols" && $1 == "AuxWeakExternal" { inaux = "weak"; next }
mode == "symbols" && $1 == "AuxFileRecord" {
    for (i = 0; i < yaux; i++) aux = aux "A\tfile\n"
    inaux = "file"
    next
}
mode == "symbols" && $1 ~ /^Aux/ && $2 == "{" { aux = aux "A\topaque\n"; inaux = "opaque"; next }
inaux == "section" && $1 == "Length:" { alen = $2; next }
inaux == "section" && $1 == "RelocationCount:" { arel = $2; next }
inaux == "section" && $1 == "LineNumberCount:" { alines = $2; next }
inaux == "section" && $1 == "Checksum:" { asum = hex($2); next }
inaux == "section" && $1 == "Number:" { anum = $2; next }
inaux == "section" && $1 == "Selection:" { asel = number(paren($0)); next }
inaux == "weak" && $1 == "Linked:" { atag = paren($0); next }
inaux == "weak" && $1 == "Search:" { aflags = number(paren($0)); next }
inaux != "" && $1 == "}" {
    if (inaux == "section") aux = aux sprintf("A\tsection\t%d\t%d\t%d\t%d\t%d\t%d\n", alen, arel, alines, asum, anum, asel)
    if (inaux == "weak") aux = aux sprintf("A\tweak\t%d\t%d\n", atag, aflags)
    inaux = ""
    next
}
END { if (mode == "symbols") flush_symbol(); else flush_sections() }
'
}

"$COMPILER" build tools/pe-static-oracle/main.tl --no-prebuilt-stdlib \
    --stdlib-root stdlib --stdlib-root src -o "$RUN/oracle"

# The source of src/tests/fixtures/coff_object_amd64/clang-cl-*.bin.
source="$RUN/features.c"
cat > "$source" <<'C'
/* Fixture source for src/tests/fixtures/coff_object_amd64 (see README). */
__declspec(thread) int tls_counter = 7;
__declspec(selectany) int selectany_value = 3;
extern int external_value;
int __attribute__((weak)) weak_hook(void) { return 1; }
static int constructed;
static void construct(void) { constructed = 5; }
#pragma section(".CRT$XCU", read)
__declspec(allocate(".CRT$XCU")) void (*fixture_constructor)(void) = construct;
int a_function_with_a_rather_long_external_name(int (*callback)(int), int value) {
  char buffer[64];
  for (int i = 0; i < 64; i++) buffer[i] = (char)(value + i);
  return callback(buffer[value & 63]) + tls_counter + selectany_value + external_value + constructed + weak_hook();
}
C
clang-cl /nologo /c /Od /Z7 /GS --target=x86_64-pc-windows-msvc "$source" /Fo"$RUN/fresh-od.obj"
clang-cl /nologo /c /O2 /Gy /Gw /GS /guard:cf /Z7 --target=x86_64-pc-windows-msvc "$source" \
    /Fo"$RUN/fresh-o2.obj"
{
    printf '.data\n.rept 65536\n.long ext@IMGREL\n.endr\n'
} > "$RUN/overflow.s"
clang --target=x86_64-pc-windows-msvc -c "$RUN/overflow.s" -o "$RUN/overflow.obj"

checked=0
for object in src/tests/fixtures/coff_object_amd64/*.bin tests/integration/linker_pe/fixtures/coff_library_amd64/*.bin \
    "$RUN/fresh-od.obj" "$RUN/fresh-o2.obj" "$RUN/overflow.obj"; do
    "$RUN/oracle" --coff-dump "$object" > "$RUN/dump"
    [ "$(head -n 1 "$RUN/dump")" = ok ] || { echo "$object: $(cat "$RUN/dump")" >&2; exit 1; }
    grep -E '^(S|R|Y|A)	' "$RUN/dump" > "$RUN/ours"
    llvm-readobj --sections --relocations --symbols "$object" \
        | readobj_projection > "$RUN/theirs"
    if ! cmp -s "$RUN/ours" "$RUN/theirs"; then
        echo "$object: reader records differ from llvm-readobj" >&2
        diff "$RUN/ours" "$RUN/theirs" | head -n 20 >&2
        exit 1
    fi
    checked=$((checked + 1))
done
# The overflowed section reports its real relocation count.
grep -E '^S	\.data	[0-9]+	262144	65536	0$' "$RUN/ours" >/dev/null \
    || { echo 'relocation-overflow section count' >&2; exit 1; }
echo "verify-coff-object-dump: $checked objects match llvm-readobj"
