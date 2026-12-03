#!/bin/sh
# Invoked by verify-static-pe-link.sh after its public --debug builds, which
# ran with every host linker denied. LLVM tools only read the pairs back.
set -eu
RUN=$1
ORACLE="$RUN/oracle.exe"

# The image names its PDB by basename. Both carry one GUID, with age 1.
check_pair() {
    exe=$1
    pdb=${exe%.exe}.pdb
    "$ORACLE" --check-pair "$exe" "$pdb"
    llvm-readobj --coff-debug-directory "$exe" > "$exe.debug"
    llvm-pdbutil dump -summary -modules -files -publics "$pdb" > "$pdb.dump" 2> "$pdb.stderr"
    if [ -s "$pdb.stderr" ]; then
        cat "$pdb.stderr" >&2
        return 1
    fi
    guid=$(awk '$1 == "GUID:" {print $2}' "$pdb.dump")
    test -n "$guid"
    grep -F "PDBGUID: $guid" "$exe.debug" >/dev/null
    grep -F 'PDBAge: 1' "$exe.debug" >/dev/null
    grep -F "PDBFileName: ${pdb##*/}" "$exe.debug" >/dev/null
    shift
    for source in "$@"; do
        grep -F "$source" "$pdb.dump" >/dev/null || { echo "$pdb lacks $source" >&2; return 1; }
    done
}

# Find a function through the PDB publics, then resolve its relative address
# from the image alone. llvm-symbolizer locates the PDB via the RSDS record.
check_lookup() {
    exe=$1
    symbol=$2
    location=$3
    set -- $(awk -v symbol="$symbol" '
        index($0, "`") { name = $0; sub(/^[^`]*`/, "", name); sub(/`.*$/, "", name); next }
        name ~ symbol && /addr = / {
            sub(/^.*addr = /, ""); split($0, at, ":")
            print at[1] + 0, at[2]; exit
        }
    ' "${exe%.exe}.pdb.dump")
    test "$#" -eq 2
    llvm-readobj --sections "$exe" > "$exe.sections"
    address=$(awk -v number="$1" -v offset="$2" '
        function hex(s,  n,i) {
            s = tolower(substr(s, 3))
            for (i = 1; i <= length(s); ++i)
                n = 16 * n + index("0123456789abcdef", substr(s, i, 1)) - 1
            return n + 0
        }
        $1 == "Number:" { selected = ($2 == number) }
        selected && $1 == "VirtualAddress:" { printf "0x%x\n", hex($2) + offset; exit }
    ' "$exe.sections")
    test -n "$address"
    (cd "${exe%/*}" && llvm-symbolizer --relative-address --obj="${exe##*/}" "$address") > "$exe.location"
    grep -F "$location" "$exe.location" >/dev/null || { cat "$exe.location" >&2; return 1; }
}

check_pair "$RUN/debug-a/app.exe" debug.tl
check_lookup "$RUN/debug-a/app.exe" answer debug.tl:
cmp "$RUN/debug-a/app.exe" "$RUN/debug-b/app.exe"
cmp "$RUN/debug-a/app.pdb" "$RUN/debug-b/app.pdb"
check_pair "$RUN/debug-o2/app.exe" debug.tl
# The staged package image links as r.exe but names the published PDB.
check_pair "$RUN/pkgd/target/release/pe_app.exe" app.tl lib.tl
# Release images keep an empty debug directory and write no PDB.
llvm-readobj --coff-debug-directory "$RUN/main.exe" > "$RUN/main.debug"
if grep -F 'PDB' "$RUN/main.debug"; then exit 1; fi
test ! -e "$RUN/main.pdb"
echo 'Public Win64 --debug PE/PDB pairs, lookups and reproducibility passed.'
