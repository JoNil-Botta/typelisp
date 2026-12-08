#!/bin/sh
# Compare linker_coff_object_reader's structural dump with llvm-readobj for the
# checked-in COFF fixtures and for objects the installed LLVM writes now:
# clang-cl /Od and /O2 builds of the fixture source and a section whose 65,536
# relocations need the IMAGE_SCN_LNK_NRELOC_OVFL encoding (too large to check
# in; the normal tests build its exact layout).
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
WORK=target/exp/coff-dump-oracle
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

"$COMPILER" build tools/pe-static-oracle/main.tl --no-prebuilt-stdlib \
    --stdlib-root stdlib --stdlib-root src -o "$RUN/oracle"

source=src/tests/fixtures/coff_object_amd64/features.c
clang-cl /nologo /c /Od /Z7 /GS --target=x86_64-pc-windows-msvc "$source" /Fo"$RUN/fresh-od.obj"
clang-cl /nologo /c /O2 /Gy /Gw /GS /guard:cf /Z7 --target=x86_64-pc-windows-msvc "$source" \
    /Fo"$RUN/fresh-o2.obj"
{
    printf '.data\n.rept 65536\n.long ext@IMGREL\n.endr\n'
} > "$RUN/overflow.s"
clang --target=x86_64-pc-windows-msvc -c "$RUN/overflow.s" -o "$RUN/overflow.obj"

checked=0
for object in src/tests/fixtures/coff_object_amd64/*.bin src/tests/fixtures/coff_import_amd64/example-0.bin \
    tests/integration/linker_pe/fixtures/*.bin "$RUN/fresh-od.obj" "$RUN/fresh-o2.obj" "$RUN/overflow.obj"; do
    "$RUN/oracle" --coff-dump "$object" > "$RUN/dump"
    [ "$(head -n 1 "$RUN/dump")" = ok ] || { echo "$object: $(cat "$RUN/dump")" >&2; exit 1; }
    grep -E '^(S|R|Y|A)	' "$RUN/dump" > "$RUN/ours"
    llvm-readobj --sections --relocations --symbols "$object" \
        | awk -f tools/pe-static-oracle/readobj-projection.awk > "$RUN/theirs"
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
echo "coff-dump-oracle: $checked objects match llvm-readobj"
