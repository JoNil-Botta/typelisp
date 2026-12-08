#!/bin/sh
# Dynamic binding plan and loader metadata oracle (#8292, #8298). GNU ld links
# small C inputs as a PIE, a dynamic ET_EXEC and DSOs; readelf's view of each
# output is projected onto the .dynsym set, the symbol-bound dynamic
# relocation kinds and the loader metadata, and must equal what the TypeLisp
# plan derives from the same objects and provider DSO. R_X86_64_RELATIVE rows
# are not compared: they carry no symbol.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
WORK="$ROOT/target/exp/elf-dynamic-plan"
rm -rf "$WORK"
mkdir -p "$WORK"
for tool in gcc ld readelf; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ELF dynamic plan oracle: SKIP, $tool is not installed."
        exit 0
    fi
done
"$TL" build tools/elf-static-oracle/main.tl --stdlib-root tools/linker-bench \
    --stdlib-root src --stdlib-root stdlib -o "$WORK/oracle"
SRC=tools/elf-static-oracle
INTERP=/lib64/ld-linux-x86-64.so.2
gcc -O1 -fPIC -c -x c "$SRC/dynamic-provider.c.in" -o "$WORK/provider.o"
ld -shared "$WORK/provider.o" -soname libprov.so -o "$WORK/libprov.so"
gcc -O1 -fPIE -c -x c "$SRC/dynamic-main.c.in" -o "$WORK/main.o"
gcc -O1 -fno-pie -c -x c "$SRC/dynamic-main.c.in" -o "$WORK/exec.o"
gcc -O1 -fPIC -c -x c "$SRC/dynamic-lib.c.in" -o "$WORK/lib.o"
gcc -O1 -fPIC -c -x c "$SRC/dynamic-hidden-ref.c.in" -o "$WORK/hidden.o"
cp "$SRC/dynamic-lib.map.in" "$WORK/lib.map"
cp "$SRC/dynamic-lib-open.map.in" "$WORK/lib-open.map"
ld -pie -z now -z relro -e main --dynamic-linker "$INTERP" -rpath '$ORIGIN/lib' \
    "$WORK/main.o" "$WORK/libprov.so" -o "$WORK/pie.gnu"
ld -no-pie -z norelro -e main --dynamic-linker "$INTERP" -rpath '$ORIGIN/lib' \
    "$WORK/exec.o" "$WORK/libprov.so" -o "$WORK/exec.gnu"
ld -shared -z now -z relro -soname libdyn.so.1 \
    "$WORK/lib.o" "$WORK/libprov.so" -o "$WORK/dso.gnu"
ld -shared -Bsymbolic "$WORK/lib.o" "$WORK/libprov.so" -o "$WORK/dso-symbolic.gnu"
ld -shared --version-script "$WORK/lib.map" \
    "$WORK/lib.o" "$WORK/libprov.so" -o "$WORK/dso-version.gnu"
# Without `local: *` every global but the listed locals stays exported.
ld -shared --version-script "$WORK/lib-open.map" \
    "$WORK/lib.o" "$WORK/libprov.so" -o "$WORK/dso-version-open.gnu"
ld -shared "$WORK/lib.o" "$WORK/hidden.o" "$WORK/libprov.so" -o "$WORK/dso-merged.gnu"

# $1: image; $2: "loader" to project PT_INTERP, PT_DYNAMIC and loader tags.
project() {
    readelf -W --dyn-syms "$1" | awk '
$1 ~ /^[0-9]+:$/ && $1 != "0:" && $4 != "SECTION" {
 name=$8; sub(/@.*/, "", name); print "Y", name, ($7 == "UND" ? "UND" : "DEF"), $5, $6 }'
    readelf -W -r "$1" | awk '
$3 ~ /^R_X86_64_/ && $3 != "R_X86_64_RELATIVE" {
 kind=$3; sub(/^R_X86_64_/, "", kind); name=$5; sub(/@.*/, "", name); print "R", kind, name }'
    [ "${2:-}" = loader ] || return 0
    readelf -W -d "$1" | awk '
function bits(line, names, values,   n, i, a, v) {
 n=split(names, a, " "); split(values, w, " "); v=0
 for (i = 1; i <= n; i++) if (line ~ ("(^|[ :])" a[i] "( |$)")) v += w[i]
 return sprintf("%x", v)
}
/\(SONAME\)/ { v=$0; sub(/^.*\[/, "", v); sub(/\].*$/, "", v); print "S", v }
/\(RUNPATH\)/ { v=$0; sub(/^.*\[/, "", v); sub(/\].*$/, "", v); print "RP", v }
/\(DEBUG\)/ { print "DEBUG" }
/\(FLAGS\)/ { print "F", bits($0, "ORIGIN SYMBOLIC TEXTREL BIND_NOW", "1 2 4 8") }
/\(FLAGS_1\)/ { print "F1", bits($0, "NOW PIE", "1 134217728") }'
    readelf -W -l "$1" | awk '
/Requesting program interpreter:/ { v=$0; sub(/^.*: /, "", v); sub(/\].*$/, "", v); print "I", v }
/^  [A-Z_]+ / && $1 ~ /^(PHDR|INTERP|LOAD|DYNAMIC|GNU_STACK|GNU_RELRO)$/ {
 if (!($1 == "LOAD" && last == "LOAD")) line=line " " $1; last=$1 }
END { print "P" line }'
}

# $3: the objects in link order.
check() {
    mode=$1 map=$2 objects=$3 loader=${4:-}
    project "$WORK/$mode.gnu" "$loader" | sort > "$WORK/$mode.expected"
    set --
    for object in $objects; do set -- "$@" "$WORK/$object"; done
    "$WORK/oracle" --dynamic-plan "$mode" "$map" "$@" "$WORK/libprov.so" \
        | sort > "$WORK/$mode.actual"
    diff -u "$WORK/$mode.expected" "$WORK/$mode.actual"
}
check pie - main.o loader
check exec - exec.o loader
check dso - lib.o loader
check dso-symbolic - lib.o
check dso-version "$WORK/lib.map" lib.o
check dso-version-open "$WORK/lib-open.map" lib.o
check dso-merged - "lib.o hidden.o"
# Copy relocations are a typed choice: a profile that forbids them rejects the
# executable's PC-relative access to DSO data with the symbol and section.
if "$WORK/oracle" --dynamic-plan pie-no-copy - "$WORK/main.o" "$WORK/libprov.so" \
    > "$WORK/no-copy.out" 2> "$WORK/no-copy.err"; then
    echo "ELF dynamic plan oracle: forbidden copy relocation accepted" >&2
    exit 1
fi
grep -Fq 'copy relocations are forbidden by the profile' "$WORK/no-copy.err"
# A hidden definition the provider DSO references is an error in both linkers.
printf '%s\n' '__attribute__((visibility("hidden"))) int exec_cb(void) { return 7; }' \
    'int main(void) { return exec_cb(); }' > "$WORK/hidden-cb.c"
gcc -O1 -fPIE -c "$WORK/hidden-cb.c" -o "$WORK/hidden-cb.o"
if ld -pie -e main "$WORK/hidden-cb.o" "$WORK/libprov.so" -o "$WORK/hidden-cb.gnu" \
    2> "$WORK/hidden-cb.gnu.err"; then
    echo "ELF dynamic plan oracle: GNU ld accepted a hidden symbol a DSO references" >&2
    exit 1
fi
grep -Fq 'is referenced by DSO' "$WORK/hidden-cb.gnu.err"
if "$WORK/oracle" --dynamic-plan pie - "$WORK/hidden-cb.o" "$WORK/libprov.so" \
    > "$WORK/hidden-cb.out" 2> "$WORK/hidden-cb.err"; then
    echo "ELF dynamic plan oracle: hidden symbol referenced by a DSO accepted" >&2
    exit 1
fi
grep -Fq 'is referenced by DSO' "$WORK/hidden-cb.err"
echo 'ELF dynamic plan oracle: PIE, ET_EXEC and 5 DSO links match GNU ld'
