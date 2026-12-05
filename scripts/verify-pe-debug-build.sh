#!/bin/sh
# Invoked by verify-static-pe-link.sh after its public --debug builds, which
# ran with every host linker denied. LLVM tools only read the pairs back.
set -eu
RUN=$1
ORACLE="$RUN/oracle.exe"
. "$(dirname -- "$0")/lib-pe-debug-directory.sh"

fail() {
    echo "[pe-debug-build] $*" >&2
    exit 1
}

# The image names its PDB by basename. Both carry one GUID, with age 1.
check_pair() {
    exe=$1
    pdb=${exe%.exe}.pdb
    "$ORACLE" --check-pair "$exe" "$pdb" || fail "oracle rejected the pair $exe / $pdb"
    llvm-readobj --coff-debug-directory "$exe" > "$exe.debug" || fail "llvm-readobj could not read $exe"
    status=0
    llvm-pdbutil dump -summary -modules -files -publics "$pdb" > "$pdb.dump" 2> "$pdb.stderr" || status=$?
    if [ "$status" != 0 ] || [ -s "$pdb.stderr" ]; then
        cat "$pdb.stderr" >&2
        fail "llvm-pdbutil exited $status for $pdb"
    fi
    guid=$(awk '$1 == "GUID:" {print toupper($2)}' "$pdb.dump")
    [ -n "$guid" ] || fail "$pdb.dump has no GUID"
    image_guid=$(pe_debug_guid "$exe.debug") || { cat "$exe.debug" >&2; fail "$exe has no RSDS GUID"; }
    [ "$image_guid" = "$guid" ] || fail "$exe names GUID $image_guid but $pdb carries $guid"
    grep -F 'PDBAge: 1' "$exe.debug" >/dev/null || { cat "$exe.debug" >&2; fail "$exe RSDS age is not 1"; }
    grep -F "PDBFileName: ${pdb##*/}" "$exe.debug" >/dev/null ||
        { cat "$exe.debug" >&2; fail "$exe does not name ${pdb##*/}"; }
    shift
    for source in "$@"; do
        grep -F "$source" "$pdb.dump" >/dev/null || fail "$pdb lacks $source"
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
    [ "$#" -eq 2 ] || fail "${exe%.exe}.pdb.dump has no public address for $symbol"
    llvm-readobj --sections "$exe" > "$exe.sections" || fail "llvm-readobj could not read sections of $exe"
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
    [ -n "$address" ] || fail "$exe has no section $1 for $symbol"
    (cd "${exe%/*}" && llvm-symbolizer --relative-address --obj="${exe##*/}" "$address") > "$exe.location" ||
        fail "llvm-symbolizer failed for $exe at $address"
    grep -F "$location" "$exe.location" >/dev/null ||
        { cat "$exe.location" >&2; fail "$symbol at $address in $exe does not resolve to $location"; }
}

check_pair "$RUN/debug-a/app.exe" debug.tl
check_lookup "$RUN/debug-a/app.exe" answer debug.tl:
cmp "$RUN/debug-a/app.exe" "$RUN/debug-b/app.exe" || fail 'repeated --debug images differ'
cmp "$RUN/debug-a/app.pdb" "$RUN/debug-b/app.pdb" || fail 'repeated --debug PDBs differ'
check_pair "$RUN/debug-o2/app.exe" debug.tl
# The staged package image links as r.exe but names the published PDB.
check_pair "$RUN/pkgd/target/release/pe_app.exe" app.tl lib.tl
# Release images keep an empty debug directory and write no PDB.
llvm-readobj --coff-debug-directory "$RUN/main.exe" > "$RUN/main.debug" || fail "llvm-readobj could not read $RUN/main.exe"
if grep -F 'PDB' "$RUN/main.debug"; then fail 'release image names a PDB'; fi
test ! -e "$RUN/main.pdb" || fail 'release build wrote a PDB'
echo 'Public Win64 --debug PE/PDB pairs, lookups and reproducibility passed.'
