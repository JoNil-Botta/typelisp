#!/bin/sh
# Invoked by verify-static-pe-link.sh with its compiler, run directory and
# LLVM archiver prefix. A clang-cl /Z7 C library reaches the internal PE
# linker as a native library; every host linker is denied. LLVM tools read the
# pair back and lld-link only produces the reference type streams.
set -eu
TL=$1
RUN=$2
PREFIX=$3
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/scripts/lib-coff-archive.sh"
DIR="$RUN/z7"
ORACLE="$RUN/oracle.exe"

fail() {
    echo "[pe-z7-debug] $*" >&2
    exit 1
}

for tool in clang-cl lld-link llvm-dlltool llvm-pdbutil llvm-symbolizer llvm-readobj; do
    command -v "$tool" >/dev/null 2>&1 || fail "$tool is required"
done
mkdir -p "$DIR/native" "$DIR/crt" "$DIR/no-tools"

# MSVC-style tools take dash options: under Git Bash, MSYS rewrites an
# argument such as /c into a path. Paths go in arguments of their own so MSYS
# converts them for the Windows tools.
cc() {
    clang-cl --target=x86_64-pc-windows-msvc -nologo -c -Z7 -O1 -Gy -GS- "$@"
}
# A path for a Windows tool's environment, which MSYS does not reliably convert.
native_path() {
    if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s\n' "$1"; fi
}
# C sources are test input written here: the repository holds no C files.
cat > "$DIR/z7.c" <<'SRC'
/* An ordinary C library compiled with clang-cl /Z7. `point` crosses the
   TPI/IPI merge, `z7_unused` is collected and must leave no debug lines. */
struct point {
    int x;
    int y;
};

static int z7_sum(const struct point *p) { return p->x + p->y; }

__declspec(noinline) int z7_answer(int k) {
    struct point p = {k, 2};
    return z7_sum(&p);
}

int z7_unused(int z) { return z * 3; }
SRC
cc -Zl "$DIR/z7.c" -o "$DIR/native/z7.obj"
cc "$DIR/z7.c" -o "$DIR/crt/z7.obj"
for lib in native crt; do
    write_coff_archive "$PREFIX" "$DIR/$lib" z7.lib z7.obj || fail "could not archive $lib/z7.obj"
done

cat > "$DIR/app.tl" <<'SRC'
(extern (z7-answer [k : i32]) : i32
  (:symbol "z7_answer")
  (:link-lib "z7")
  (:link-search "native"))
(define (main) : i64 (cast (z7-answer 40) : i64))
SRC
sed 's/"native"/"crt"/' "$DIR/app.tl" > "$DIR/crt.tl"

build() {
    out=$1
    shift
    (cd "$DIR" && PATH="$DIR/no-tools" TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe \
        "$TL" build "$@" --no-prebuilt-stdlib --target windows-x86_64 \
        --message-format json -o "$out") > "$DIR/${out%%/*}.events"
}
for copy in a b; do
    mkdir -p "$DIR/$copy"
    build "$copy/app.exe" app.tl --debug || { cat "$DIR/$copy.events" >&2; fail "--debug link of the /Z7 library failed"; }
    grep -F '"tool":"typelisp-static-pe-v1","exit_code":0' "$DIR/$copy.events" >/dev/null ||
        { cat "$DIR/$copy.events" >&2; fail 'the /Z7 library did not link internally'; }
done
cmp "$DIR/a/app.exe" "$DIR/b/app.exe" || fail 'repeated /Z7 images differ'
cmp "$DIR/a/app.pdb" "$DIR/b/app.pdb" || fail 'repeated /Z7 PDBs differ'
"$ORACLE" --check-pair "$DIR/a/app.exe" "$DIR/a/app.pdb" || fail 'oracle rejected the /Z7 pair'

# A default library that is not on the link is left to the host linker. With
# every host linker denied, its reason names the object and the library.
mkdir -p "$DIR/c"
if build c/app.exe crt.tl --debug; then fail '/DEFAULTLIB:libcmt linked without libcmt'; fi
grep -F '/DEFAULTLIB:libcmt.lib names a library that is not on the link' "$DIR/c.events" >/dev/null ||
    { cat "$DIR/c.events" >&2; fail 'missing /DEFAULTLIB diagnostic'; }
grep -F 'Windows host linker selected for' "$DIR/c.events" >/dev/null ||
    { cat "$DIR/c.events" >&2; fail '/DEFAULTLIB did not defer to the host linker'; }
# With a host linker, the same build still links: lld-link finds the default
# library through LIB, which the internal linker never searches.
mkdir -p "$DIR/host" "$DIR/stub"
printf '.text\n.globl z7_stub\nz7_stub: retq\n' > "$DIR/stub/stub.s"
clang --target=x86_64-pc-windows-msvc -c "$DIR/stub/stub.s" -o "$DIR/stub/stub.obj"
for name in libcmt oldnames; do
    write_coff_archive "$PREFIX" "$DIR/stub" "$name.lib" stub.obj || fail "could not archive $name.lib"
done
# lld-link stands in for link.exe without a Windows SDK. Each failed pass
# lists undefined system functions (at most lld-link's error limit), which
# join a stub kernel32 import library; the link must succeed once they stop
# being new. The environment takes Windows paths for the Windows tools.
LINK=$(command -v lld-link) || fail 'lld-link is required'
host_link() {
    (cd "$DIR" && LIB=$(native_path "$DIR/stub") TYPELISP_WINDOWS_LINK=$(native_path "$LINK") \
        "$TL" build crt.tl --no-prebuilt-stdlib --target windows-x86_64 -o host/app.exe) > "$DIR/host.log" 2>&1
}
for dll in kernel32 ntdll; do
    printf 'LIBRARY %s.dll\nEXPORTS\n' "$dll" > "$DIR/stub/$dll.def"
    llvm-dlltool -m i386:x86-64 -d "$DIR/stub/$dll.def" -l "$DIR/stub/$dll.lib" || fail "llvm-dlltool failed for $dll"
done
: > "$DIR/stub/imports"
until host_link; do
    grep -F 'Windows host linker selected for' "$DIR/host.log" | grep -F '/DEFAULTLIB:libcmt.lib' >/dev/null ||
        { cat "$DIR/host.log" >&2; fail 'the non-/Zl library did not defer to the host linker'; }
    sed -n 's/^lld-link\(\.exe\)\{0,1\}: error: undefined symbol: \([A-Za-z0-9_]*\)\r\{0,1\}$/\2/p' "$DIR/host.log" |
        sort -u > "$DIR/stub/missing"
    sort -u "$DIR/stub/imports" "$DIR/stub/missing" > "$DIR/stub/next"
    if cmp -s "$DIR/stub/imports" "$DIR/stub/next"; then
        cat "$DIR/host.log" >&2
        fail 'the non-/Zl library did not link through the host linker'
    fi
    mv "$DIR/stub/next" "$DIR/stub/imports"
    { printf 'LIBRARY kernel32.dll\nEXPORTS\n'; cat "$DIR/stub/imports"; } > "$DIR/stub/kernel32.def"
    llvm-dlltool -m i386:x86-64 -d "$DIR/stub/kernel32.def" -l "$DIR/stub/kernel32.lib" ||
        fail 'llvm-dlltool failed for kernel32'
done
[ -s "$DIR/host/app.exe" ] || fail 'the host linker wrote no image'

# An import library is a native library the internal linker reads itself.
# Like link.exe, it finds user32.lib in the working directory before the
# empty search directory.
mkdir -p "$DIR/imp"
printf 'LIBRARY user32.dll\nEXPORTS\nMessageBeep\n' > "$DIR/user32.def"
llvm-dlltool -m i386:x86-64 -d "$DIR/user32.def" -l "$DIR/user32.lib" || fail 'llvm-dlltool failed'
cat > "$DIR/imp.tl" <<'SRC'
(extern (beep [k : u32]) : i32
  (:symbol "MessageBeep")
  (:link-lib "user32")
  (:link-search "imp"))
(define (main) : i64 (cast (beep 0) : i64))
SRC
mkdir -p "$DIR/i"
build i/app.exe imp.tl || { cat "$DIR/i.events" >&2; fail 'the import library did not link'; }
grep -F '"tool":"typelisp-static-pe-v1","exit_code":0' "$DIR/i.events" >/dev/null ||
    { cat "$DIR/i.events" >&2; fail 'the import library did not link internally'; }
llvm-readobj --coff-imports "$DIR/i/app.exe" | grep -F 'MessageBeep' >/dev/null || fail 'app.exe does not import MessageBeep'

PDB="$DIR/a/app.pdb"
status=0
llvm-pdbutil dump --symbols --globals --modules --files -l --publics "$PDB" \
    > "$PDB.dump" 2> "$PDB.stderr" || status=$?
if [ "$status" != 0 ] || [ -s "$PDB.stderr" ]; then
    cat "$PDB.stderr" >&2
    fail "llvm-pdbutil exited $status for $PDB"
fi
grep -F 'z7.c' "$PDB.dump" >/dev/null || fail "$PDB lacks z7.c"
# Types and ids belong to the object; no line, symbol or public may describe
# the collected function.
if grep -F 'z7_unused' "$PDB.dump"; then fail 'collected z7_unused is described in the PDB'; fi
[ "$(grep -c '^  0001:' "$PDB.dump")" -ge 1 ] || fail 'no C line blocks'


# The merged streams equal lld-link's for the same object, hashes included:
# the TPI and IPI streams byte for byte except their hash stream's MSF index
# (bytes 20-21 of the header), which depends on each writer's stream order,
# and the hash streams byte for byte.
(cd "$DIR/native" && lld-link -nologo -dll -noentry -nodefaultlib -debug -out:ref.dll -pdb:ref.pdb z7.obj) ||
    fail 'lld-link could not produce the reference PDB'
export_stream() {
    llvm-pdbutil export --stream="$2" --out="$3" "$1" >/dev/null || fail "llvm-pdbutil could not export stream $2 of $1"
}
for pdb in "$DIR/native/ref.pdb" "$PDB"; do
    for stream in 2 4; do
        export_stream "$pdb" "$stream" "$pdb.$stream"
        hash=$(od -An -tu2 -j20 -N2 "$pdb.$stream" | tr -d ' ')
        [ "$hash" != 65535 ] || fail "stream $stream of $pdb has no hash stream"
        export_stream "$pdb" "$hash" "$pdb.$stream.hash"
        { head -c 20 "$pdb.$stream"; printf '\000\000'; tail -c +23 "$pdb.$stream"; } > "$pdb.$stream.cmp"
    done
    llvm-pdbutil dump --types --ids "$pdb" 2> "$pdb.stderr" > "$pdb.types" ||
        fail "llvm-pdbutil could not read the type streams of $pdb"
    [ ! -s "$pdb.stderr" ] || { cat "$pdb.stderr" >&2; fail "llvm-pdbutil reported errors for $pdb"; }
done
for stream in 2 4; do
    cmp "$DIR/native/ref.pdb.$stream.cmp" "$PDB.$stream.cmp" || fail "stream $stream differs from lld-link"
    cmp "$DIR/native/ref.pdb.$stream.hash" "$PDB.$stream.hash" || fail "the hash stream of stream $stream differs from lld-link"
done
grep -F 'LF_STRUCTURE' "$PDB.types" | grep -F '`point`' >/dev/null || fail 'point is not in the TPI stream'
grep -F 'name = z7_answer' "$PDB.types" >/dev/null || fail 'z7_answer has no LF_FUNC_ID'

# Find z7_answer through the publics, then resolve it from the image alone.
set -- $(awk '
    index($0, "`z7_answer`") { found = 1; next }
    found && /addr = / { sub(/^.*addr = /, ""); split($0, at, ":"); print at[1] + 0, at[2]; exit }
' "$PDB.dump")
[ "$#" -eq 2 ] || fail 'z7_answer has no public address'
llvm-readobj --sections "$DIR/a/app.exe" > "$DIR/a/sections"
address=$(awk -v number="$1" -v offset="$2" '
    function hex(s,  n,i) {
        s = tolower(substr(s, 3))
        for (i = 1; i <= length(s); ++i)
            n = 16 * n + index("0123456789abcdef", substr(s, i, 1)) - 1
        return n + 0
    }
    $1 == "Number:" { selected = ($2 == number) }
    selected && $1 == "VirtualAddress:" { printf "0x%x\n", hex($2) + offset; exit }
' "$DIR/a/sections")
(cd "$DIR/a" && llvm-symbolizer --relative-address --obj=app.exe "$address") > "$DIR/a/location" ||
    fail "llvm-symbolizer failed at $address"
# At /O1 the entry address carries the `return` line.
{ grep -Fx 'z7_answer' "$DIR/a/location" && grep -F 'z7.c:12:' "$DIR/a/location"; } >/dev/null ||
    { cat "$DIR/a/location" >&2; fail "z7_answer at $address does not resolve to z7_answer at z7.c:12"; }

# /Zi objects name a compiler PDB instead of embedding their types.
clang --target=x86_64-pc-windows-msvc -c "$ROOT/tools/pe-static-oracle/typeserver.S" -o "$DIR/typeserver.obj"
if "$ORACLE" --pdb "$DIR/typeserver.obj" "$DIR/typeserver.exe" "$DIR/typeserver.pdb" 2> "$DIR/typeserver.log"; then
    fail 'a type-server object produced a PDB'
fi
grep -F '/Zi type server PDB `compiler.pdb` is not supported; compile with /Z7' "$DIR/typeserver.log" >/dev/null ||
    { cat "$DIR/typeserver.log" >&2; fail 'missing type-server diagnostic'; }
# From a user's native library the same object is left to the host linker,
# whose denial then reports the type server.
mkdir -p "$DIR/tslib" "$DIR/t"
clang --target=x86_64-pc-windows-msvc -DLIBRARY_MEMBER -c "$ROOT/tools/pe-static-oracle/typeserver.S" \
    -o "$DIR/tslib/ts.obj"
write_coff_archive "$PREFIX" "$DIR/tslib" ts.lib ts.obj || fail 'could not archive ts.lib'
cat > "$DIR/ts.tl" <<'SRC'
(extern (ts-value) : i32 (:symbol "ts_value") (:link-lib "ts") (:link-search "tslib"))
(define (main) : i64 (cast (ts-value) : i64))
SRC
if build t/app.exe ts.tl --debug; then fail 'a type-server library linked without a host linker'; fi
grep -F '/Zi type server PDB `compiler.pdb` is not supported; compile with /Z7' "$DIR/t.events" >/dev/null &&
    grep -F 'Windows host linker selected for' "$DIR/t.events" >/dev/null ||
    { cat "$DIR/t.events" >&2; fail 'the type-server library did not defer to the host linker'; }
build t/release.exe ts.tl || { cat "$DIR/t.events" >&2; fail 'a release link read the type-server types'; }
echo 'clang-cl /Z7 C library: internal --debug link, merged TPI/IPI, lines and diagnostics passed.'
