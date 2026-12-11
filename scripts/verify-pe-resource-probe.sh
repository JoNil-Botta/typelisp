#!/usr/bin/env sh
# Self-test for pe_object_has_resources (scripts/lib-pe-resources.sh), which
# every Windows link of compiler output runs on its object: the checked-in
# llvm-cvtres object (`.rsrc$01`/`.rsrc$02`) and the PE image fixture's object
# (no resources), then synthetic COFF and bigobj section tables, among them
# one with the 3905 sections of the windows-x86_64 compiler object whose only
# `.rsrc` is the last section, so the probe must read the whole table.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
WORKDIR="$ROOT/target/pe-resource-probe-self-test"
. "$ROOT/scripts/lib-pe-resources.sh"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
failures=0

# expect LABEL yes|no FILE
expect() {
    if pe_object_has_resources "$3"; then
        _got=yes
    else
        _got=no
    fi
    if [ "$_got" = "$2" ]; then
        echo "PASS: $1"
    else
        echo "FAIL: $1: expected $2, got $_got" >&2
        failures=$((failures + 1))
    fi
}

# section_header NAME_OCTAL: one 40-byte section header whose 8-byte name is
# the printf format NAME_OCTAL (eight bytes), the other fields zero.
section_header() {
    printf "$1"
    printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
    printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
}

TEXT='.text\000\000\000'
RSRC='.rsrc\000\000\000'

# coff_object FILE COUNT LAST_NAME: an AMD64 COFF header (machine 0x8664,
# COUNT sections), COUNT - 1 `.text` headers, then one named LAST_NAME.
coff_object() {
    {
        printf '\144\206'
        printf "$(printf '\\%03o\\%03o' $(($2 & 255)) $(($2 >> 8 & 255)))"
        printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
        _co_i=1
        while [ "$_co_i" -lt "$2" ]; do
            section_header "$TEXT"
            _co_i=$((_co_i + 1))
        done
        [ "$2" -eq 0 ] || section_header "$3"
    } > "$1"
}

# bigobj_object FILE COUNT LAST_NAME: the same table behind the 56-byte
# bigobj header (Sig1 0, Sig2 0xffff, NumberOfSections at offset 44).
bigobj_object() {
    {
        printf '\000\000\377\377\002\000\144\206'
        printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
        printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
        printf '\000\000\000\000'
        pe_le32 "$2"
        printf '\000\000\000\000\000\000\000\000'
        _bo_i=1
        while [ "$_bo_i" -lt "$2" ]; do
            section_header "$TEXT"
            _bo_i=$((_bo_i + 1))
        done
        [ "$2" -eq 0 ] || section_header "$3"
    } > "$1"
}

expect "llvm-cvtres resource object" yes "$ROOT/tests/fixtures/pe-resources/tree.obj.in"
expect "PE image fixture object" no "$ROOT/tests/fixtures/pe-image/start.obj.in"

coff_object "$WORKDIR/compiler-rsrc.obj" 3905 "$RSRC"
expect "3905 sections, .rsrc last" yes "$WORKDIR/compiler-rsrc.obj"
coff_object "$WORKDIR/compiler.obj" 3905 "$TEXT"
expect "3905 sections, no .rsrc" no "$WORKDIR/compiler.obj"
# The same table with the last header cut short: the name is not all there.
head -c $((20 + 40 * 3904 + 4)) "$WORKDIR/compiler-rsrc.obj" > "$WORKDIR/truncated.obj"
expect "truncated table" no "$WORKDIR/truncated.obj"

coff_object "$WORKDIR/rsrc01.obj" 3 '.rsrc$01'
expect ".rsrc\$01 section" yes "$WORKDIR/rsrc01.obj"
coff_object "$WORKDIR/rsrx.obj" 3 '.rsrx\000\000\000'
expect ".rsrx section" no "$WORKDIR/rsrx.obj"
coff_object "$WORKDIR/shifted.obj" 3 'x.rsrc\000\000'
expect "x.rsrc section" no "$WORKDIR/shifted.obj"
coff_object "$WORKDIR/upper.obj" 3 '.RSRC\000\000\000'
expect ".RSRC section" no "$WORKDIR/upper.obj"
coff_object "$WORKDIR/empty.obj" 0 "$TEXT"
expect "no sections" no "$WORKDIR/empty.obj"

bigobj_object "$WORKDIR/bigobj-rsrc.obj" 3905 "$RSRC"
expect "bigobj 3905 sections, .rsrc last" yes "$WORKDIR/bigobj-rsrc.obj"
bigobj_object "$WORKDIR/bigobj.obj" 3905 "$TEXT"
expect "bigobj 3905 sections, no .rsrc" no "$WORKDIR/bigobj.obj"

if [ "$failures" -ne 0 ]; then
    echo "pe resource probe self-test: $failures failure(s)" >&2
    exit 1
fi
echo "pe resource probe self-test passed"
