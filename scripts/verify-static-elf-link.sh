#!/bin/sh
# Exercise the public route with every native tool denied. Use GNU binutils
# separately to compare execution and inspect the published files.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
WORK="$ROOT/target/exp/static-elf-link"
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXXXX")
trap 'rm -rf "$RUN"' EXIT
mkdir "$RUN/deny"
for tool in ld as ar cc gcc clang; do
    cat > "$RUN/deny/$tool" <<'DENY'
#!/bin/sh
echo "$0" >> "$ELF_DENIED"
exit 99
DENY
    chmod +x "$RUN/deny/$tool"
done
export ELF_DENIED="$RUN/unexpected"
denied() { PATH="$RUN/deny:$PATH" "$@"; }
capture() {
    prefix=$1
    shift
    status=0
    "$@" >"$prefix.out" 2>"$prefix.err" || status=$?
    echo "$status" >"$prefix.status"
}

cat > "$RUN/argv.tl" <<'TL'
(import stdlib.io)
(define (main) : i64
  (io.print "argument {}\n" (io.arg 1))
  37)
TL
# Compiling the oracle input without the prebuilt stdlib puts the complete
# runtime in this single object. Force the same semantics on both routes.
for source in "$RUN/argv.tl" tests/integration/runtime_panic_site_trap.tl tests/integration/sync_mutex_thread_runtime.tl; do
    name=$(basename "$source" .tl)
    binary="$RUN/$name.bin"
    denied "$TL" build --no-prebuilt-stdlib --stdlib-root stdlib "$source" -o "$binary"
    "$TL" compile "$source" --no-prebuilt-stdlib --stdlib-root stdlib -o "$RUN/main.s"
    "$TL" assemble "$RUN/main.s" -o "$RUN/main.o"
    ld -static -e _tl_start --gc-sections -z start-stop-gc "$RUN/main.o" -o "$RUN/reference"
    capture "$RUN/a" "$binary" hello
    capture "$RUN/b" "$RUN/reference" hello
    for field in out err status; do cmp "$RUN/a.$field" "$RUN/b.$field"; done
    case $name in
      argv) test "$(cat "$RUN/a.status")" = 37; test "$(cat "$RUN/a.out")" = "argument hello";;
      runtime_panic_site_trap) test "$(cat "$RUN/a.status")" = 134;;
      sync_mutex_thread_runtime) test "$(cat "$RUN/a.status")" = 42;;
    esac
    readelf -Wl "$binary" > "$RUN/layout"
    grep -Eq 'LOAD .* R E ' "$RUN/layout"
    grep -Eq 'LOAD .* RW ' "$RUN/layout"
    grep -Eq 'GNU_STACK .* RW ' "$RUN/layout"
    grep -q ' TLS ' "$RUN/layout"
    if grep -Eq 'RWE|INTERP|DYNAMIC' "$RUN/layout"; then exit 1; fi
    entry=$(readelf -h "$binary" | awk '/Entry point/ {print $NF}')
    start=$(nm "$binary" | awk '$3 == "_tl_start" {print "0x"$1}')
    test "$((entry))" = "$((start))"
    # Recompute the content ID independently with only its descriptor zeroed.
    offset=$(readelf -Wl "$binary" | awk '$1 == "NOTE" {print $2}')
    cp "$binary" "$RUN/zero"
    dd if=/dev/zero of="$RUN/zero" bs=1 count=32 seek=$((offset+16)) conv=notrunc status=none
    test "$(sha256sum "$RUN/zero" | cut -d' ' -f1)" = "$(readelf -n "$binary" | awk '/Build ID:/ {print $NF}')"
done
TYPELISP_SYSROOT=none capture "$RUN/run" denied "$TL" run "$RUN/argv.tl" --stdlib-root stdlib -- hello
test "$(cat "$RUN/run.status")" = 37
test "$(cat "$RUN/run.out")" = 'argument hello'
# Exercise the ordinary, hydrated single-stdlib archive row as shipped.
scripts/build-stdlib-sysroot.sh "$TL" "$RUN/sysroot" --target linux-x86_64 --jobs 1
TYPELISP_SYSROOT="$RUN/sysroot" denied "$TL" build "$RUN/argv.tl" -o "$RUN/hydrated"
capture "$RUN/h" "$RUN/hydrated" hello
test "$(cat "$RUN/h.status")" = 37
test "$(cat "$RUN/h.out")" = 'argument hello'
denied "$TL" build --no-prebuilt-stdlib --stdlib-root stdlib "$RUN/argv.tl" -o "$RUN/repeat"
cmp "$RUN/argv.bin" "$RUN/repeat"
test ! -e "$ELF_DENIED"

# An unsuccessful selected link cannot damage an earlier executable.
cat > "$RUN/missing.tl" <<'TL'
(extern (missing) : i64 (:symbol "missing_static_link_definition"))
(define (main) : i64 (missing))
TL
capture "$RUN/missing" denied "$TL" build "$RUN/missing.tl" -o "$RUN/repeat"
test "$(cat "$RUN/missing.status")" != 0
grep -q 'undefined reference to missing_static_link_definition' "$RUN/missing.err"
cmp "$RUN/argv.bin" "$RUN/repeat"
test ! -e "$ELF_DENIED"

"$TL" build tools/elf-static-oracle/main.tl --stdlib-root src --stdlib-root stdlib -o "$RUN/driver"
# The compiler must still select CRT startup and a native provider when an
# explicit library requires them.
cat > "$RUN/native.tl" <<'TL'
(extern (pid) : i32 (:symbol "getpid"))
(define (main) : i64 (if (> (pid) (cast 0 : i32)) 42 1))
TL
"$TL" build "$RUN/native.tl" --link-lib c -o "$RUN/native"
capture "$RUN/native-run" "$RUN/native"
test "$(cat "$RUN/native-run.status")" = 42

for pair in '2 2147483648' '2 -2147483649' '2 9223372036854775807' '10 -1' '11 2147483648'; do
    set -- $pair
    case $1 in 2) kind=R_X86_64_PC32; symbol=_tl_start;; 10) kind=R_X86_64_32; symbol=zero;; 11) kind=R_X86_64_32S; symbol=zero;; esac
    cat > "$RUN/overflow.s" <<ASM
.text
.globl _tl_start
_tl_start: .long 0
.set zero, 0
.reloc _tl_start, $kind, $symbol + $2
ASM
    as -mx86-used-note=no "$RUN/overflow.s" -o "$RUN/overflow.o"
    capture "$RUN/bad" "$RUN/driver" "$RUN/overflow.o" '' "$RUN/bad-image"
    test "$(cat "$RUN/bad.status")" != 0
    grep -q 'relocation overflow' "$RUN/bad.err"
    test ! -e "$RUN/bad-image"
done
echo 'Static ELF execution, layout, publication and range checks passed.'

# Both ends of each 32-bit interval are admissible and occupy exactly four bytes.
for row in 'PC32 -2147483648 00000080' 'PC32 2147483647 ffffff7f' '32 4294967295 ffffffff' '32S -2147483648 00000080'; do
    set -- $row
    case $1 in PC32) symbol=_tl_start;; *) symbol=zero;; esac
    cat > "$RUN/bound.s" <<ASM
.text
.globl _tl_start
_tl_start: .long 0
.set zero, 0
.reloc _tl_start, R_X86_64_$1, $symbol + $2
ASM
    as -mx86-used-note=no "$RUN/bound.s" -o "$RUN/bound.o"
    "$RUN/driver" "$RUN/bound.o" '' "$RUN/bound"
    readelf -x .text "$RUN/bound" | grep -q "$3"
    rm "$RUN/bound"
done
cat > "$RUN/overlap.s" <<'ASM'
.text
.globl _tl_start
_tl_start: .quad 0
.reloc _tl_start, R_X86_64_64, _tl_start
.reloc _tl_start+2, R_X86_64_PC32, _tl_start
ASM
as -mx86-used-note=no "$RUN/overlap.s" -o "$RUN/overlap.o"
capture "$RUN/bad" "$RUN/driver" "$RUN/overlap.o" '' "$RUN/bad-image"
test "$(cat "$RUN/bad.status")" != 0
grep -q 'overlapping static ELF relocations' "$RUN/bad.err"
test ! -e "$RUN/bad-image"

# Verify the readback against post-serialization corruption, including one
# byte of symbol table being mapped into what should be zero-initialized BSS.
cat > "$RUN/mutation.s" <<'ASM'
.text
.globl _tl_start
_tl_start: .quad space
.bss
space: .zero 16
ASM
as -mx86-used-note=no "$RUN/mutation.s" -o "$RUN/mutation.o"
"$RUN/driver" --mutations "$RUN/mutation.o"

# A start/stop marker is provided only for an actual live output table.
cat > "$RUN/no-table.s" <<'ASM'
.text
.globl _tl_start
_tl_start: .quad __start_tl_abort_sites
.section .text.unused,"ax"
.byte 0
.section tl_abort_sites,"ao",@progbits,.text.unused
.byte 0
ASM
as -mx86-used-note=no "$RUN/no-table.s" -o "$RUN/no-table.o"
capture "$RUN/bad" "$RUN/driver" "$RUN/no-table.o" '' "$RUN/bad-image"
test "$(cat "$RUN/bad.status")" != 0
grep -q 'undefined reference to __start_tl_abort_sites' "$RUN/bad.err"
test ! -e "$RUN/bad-image"

echo 'Static ELF build/run, GNU parity, layout, relocation bounds and publication passed.'
