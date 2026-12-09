#!/bin/sh
# Compare tools/coff-import-lib (linker_coff_import_library, #7127) with the
# installed llvm-dlltool for the same DEF file through llvm-readobj, llvm-nm
# and llvm-ar, and check that the writer is deterministic. Every LLVM tool is
# required: a missing one fails the gate; nothing is skipped. The two libraries
# differ only in named imports' hint fields, which these views do not print
# (tests/fixtures/coff_import_library_amd64/README.md).
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler
WORK=target/exp/coff-import-lib
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXX")
trap 'rm -rf "$RUN"' EXIT
trap 'exit 1' HUP INT TERM

# Ubuntu's versioned LLVM packages install the tools together under /usr/lib.
if ! command -v llvm-readobj >/dev/null 2>&1 || ! command -v llvm-dlltool >/dev/null 2>&1; then
    for suite in $(printf '%s\n' /usr/lib/llvm-*/bin | LC_ALL=C sort -Vr); do
        if [ -x "$suite/llvm-readobj" ] && [ -x "$suite/llvm-dlltool" ]; then
            PATH="$suite:$PATH"
            break
        fi
    done
fi
for tool in llvm-readobj llvm-dlltool llvm-nm llvm-ar; do
    command -v "$tool" >/dev/null 2>&1 || { echo "COFF import library oracle requires $tool" >&2; exit 1; }
done

"$COMPILER" build tools/coff-import-lib/main.tl --no-prebuilt-stdlib \
    --stdlib-root stdlib --stdlib-root src -o "$RUN/coff-import-lib"

# Every member's headers, sections, relocations and symbols (short imports
# print their type, name type, export name and symbols), the sorted archive
# map and the member names.
views() {
    llvm-readobj --file-headers --sections --relocations --symbols "$1" | grep -v '^File: ' > "$2.readobj"
    llvm-nm --print-armap "$1" | awk '/^Archive map/ && !d { m = 1; next } m && /^$/ { m = 0; d = 1 } m' | LC_ALL=C sort > "$2.armap"
    llvm-ar t "$1" > "$2.members"
}

check_def() {
    name=$1
    def=$2
    "$RUN/coff-import-lib" "$def" "$RUN/$name.lib"
    "$RUN/coff-import-lib" "$def" "$RUN/$name.again.lib"
    cmp "$RUN/$name.lib" "$RUN/$name.again.lib" || { echo "$name: import library bytes are not deterministic" >&2; exit 1; }
    llvm-dlltool -m i386:x86-64 -d "$def" -l "$RUN/$name.llvm.lib"
    views "$RUN/$name.lib" "$RUN/$name.ours"
    views "$RUN/$name.llvm.lib" "$RUN/$name.llvm"
    for view in readobj armap members; do
        if ! diff -u "$RUN/$name.llvm.$view" "$RUN/$name.ours.$view" > "$RUN/$name.$view.diff"; then
            head -n 40 "$RUN/$name.$view.diff" >&2
            echo "$name: $view differs from llvm-dlltool" >&2
            exit 1
        fi
    done
    [ -s "$RUN/$name.ours.armap" ] || { echo "$name: empty archive map" >&2; exit 1; }
}

check_def example tests/fixtures/coff_import_library_amd64/example.def

# A long DLL basename (a `//` longnames member) and 2000 exports, in no name
# order, mixing code, DATA, CONSTANT, NONAME and PRIVATE.
awk 'BEGIN {
    print "LIBRARY typelisp_import_library_oracle.dll"
    print "EXPORTS"
    for (i = 1; i <= 2000; i++) {
        line = sprintf("  Export_%04d @%d", (i * 37) % 2003, i)
        if (i % 11 == 0) line = line " NONAME"
        if (i % 7 == 0) line = line " DATA"
        else if (i % 17 == 0) line = line " CONSTANT"
        if (i % 13 == 0) line = line " PRIVATE"
        print line
    }
}' > "$RUN/wide.def"
check_def wide "$RUN/wide.def"

echo "COFF import libraries match llvm-dlltool (example.def and a 2000-export table)"
