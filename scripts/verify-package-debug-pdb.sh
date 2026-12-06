#!/bin/sh
# Exercise the external package link with independent PE/PDB readers.
set -eu
. "$(dirname -- "$0")/lib-pe-debug-directory.sh"

compiler=$1
work=$2
linker=$3
mkdir -p "$work"
work=$(mktemp -d "$work/pdb.XXXXXX")
trap 'rm -rf "$work"' EXIT

fail() { echo "[package-debug-pdb:$linker] $*" >&2; exit 1; }

build() {
    package=$1
    shift
    "$compiler" build --manifest-path "$work/$package/typelisp.pkg" \
        --target windows-x86_64 --opt-level 0 --no-prebuilt-stdlib \
        --message-format json "$@"
}

pdb_guid() {
    llvm-pdbutil dump --summary "$1" | awk '/^  GUID:/ {sub(/\r$/, ""); print $2}'
}

check_symbols() {
    llvm-readobj --coff-debug-directory --sections "$exe" > "$work/pe.raw"
    sed 's/\r$//' "$work/pe.raw" > "$work/pe"
    locator=$(awk '/PDBFileName:/ {print $2}' "$work/pe")
    [ "$locator" = debug_app.pdb ] || fail "expected sibling locator debug_app.pdb, got '$locator'"
    linked_pdb="$(dirname "$exe")/$locator"
    llvm-pdbutil dump --summary -l "$linked_pdb" > "$work/pdb.raw"
    sed 's/\r$//' "$work/pdb.raw" > "$work/pdb"
    pe_guid=$(pe_debug_guid "$work/pe") || fail "$exe has no RSDS GUID"
    pe_age=$(awk '/PDBAge:/ {print $2}' "$work/pe")
    info_guid=$(awk '/^  GUID:/ {print toupper($2)}' "$work/pdb")
    info_age=$(awk '/^  Age:/ {print $2}' "$work/pdb")
    [ -n "$pe_guid" ] && [ "$pe_guid" = "$info_guid" ] || fail "PE GUID '$pe_guid', PDB GUID '$info_guid'"
    [ -n "$pe_age" ] && [ "$pe_age" = "$info_age" ] || fail "PE age '$pe_age', PDB age '$info_age'"
    text_rva=$(awk '/Name: \.text / {text=1} text && /VirtualAddress:/ {print $2; exit}' "$work/pe")
    line_offset=$(awk '/[\\/]main[.]tl \(/ {getline; split($1,a,"[:-]"); if (a[1]=="0001") print a[2]; exit}' "$work/pdb")
    [ -n "$text_rva" ] || fail "could not find the .text RVA in $exe"
    [ -n "$line_offset" ] || fail "could not find the main.tl line contribution in $linked_pdb"
    rva=$(printf '0x%x' "$((text_rva + 0x$line_offset))")
    llvm-symbolizer --relative-address --obj "$exe" "$rva" > "$work/symbol"
    sed 's/\r$//' "$work/symbol" > "$work/symbol.lines"
    grep -Fx main "$work/symbol.lines" && grep -E '[\\/]main\.tl:2:[0-9]+' "$work/symbol.lines" || {
        cat "$work/symbol" >&2
        fail "expected main at main.tl line 2 for RVA $rva"
    }
    test -z "$(find "$(dirname "$exe")" -name '.t[0-9]*' -print)"
}

if [ "$#" -eq 4 ]; then
    exe=$4
    check_symbols
    exit 0
fi

mkdir -p "$work/main/src" "$work/other/src"
# A declared native library selects the host linker; --debug alone links
# internally, which the built-in linker's event name requests.
link='
  (link (windows-libraries "kernel32"))'
[ "$linker" != typelisp-static-pe-v1 ] || link=
printf '(package (name "debug_app") (version "0.1.0") (kind bin)%s)\n' "$link" > "$work/main/typelisp.pkg"
cat > "$work/main/src/main.tl" <<'EOF'
;; Source line checked through the PE's own debug locator.
(define (main) : i64 42)
EOF
cp "$work/main/typelisp.pkg" "$work/other/typelisp.pkg"
printf '\n\n(define (main) : i64 43)\n' > "$work/other/src/main.tl"

exe="$work/main/target/dev/debug_app.exe"
pdb="$work/main/target/dev/debug_app.pdb"
build main -g > "$work/first.json" || {
    cat "$work/first.json" >&2
    fail "debug package build failed"
}
jq -se --arg linker "$linker" '
    any(.[]; .kind == "native-tool" and .role == "linker" and .exit_code == 0 and
        (.tool | ascii_downcase | gsub("\\\\"; "/") | split("/") | last | rtrimstr(".exe")) == $linker)
' "$work/first.json" >/dev/null || {
    cat "$work/first.json" >&2
    fail "expected successful linker event for '$linker'"
}
check_symbols
build main --debug > "$work/second.json"
grep '"artifact_kind":"debug-symbols".*"state":"fresh"' "$work/second.json"
check_symbols

rm "$pdb"
build main -g > "$work/missing.json"
grep '"artifact_kind":"debug-symbols".*"state":"rebuilt"' "$work/missing.json"
check_symbols

build other -g > "$work/other.json"
other="$work/other/target/dev/debug_app.pdb"
other_guid=$(pdb_guid "$other")
[ -n "$other_guid" ]
[ "$other_guid" != "$(pdb_guid "$pdb")" ]
cp "$other" "$pdb"
build main -g > "$work/mismatch.json"
grep '"artifact_kind":"debug-symbols".*"state":"rebuilt"' "$work/mismatch.json"
check_symbols

# Replacing the debug executable in the same profile also retires its symbols.
printf '\n(define (main) : i64 44)\n' > "$work/main/src/main.tl"
build main > "$work/transition.json"
grep '"artifact_kind":"executable".*"state":"rebuilt"' "$work/transition.json"
[ ! -e "$pdb" ]
build main > "$work/release-fresh.json"
grep '"artifact_kind":"executable".*"state":"fresh"' "$work/release-fresh.json"
build main -g > "$work/back-to-debug.json"
check_symbols

"$compiler" clean --manifest-path "$work/main/typelisp.pkg"
[ ! -e "$exe" ]
[ ! -e "$pdb" ]
build main > "$work/release.json"
[ -f "$exe" ]
[ ! -e "$pdb" ]
