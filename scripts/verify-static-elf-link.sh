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

note_descriptor() {
    set -- $(readelf -Wl "$1" | awk '$1 == "NOTE" {print $2, $5, $6, $7, $NF}')
    test "$#" = 5 && test "$(($2))" = 48 && test "$(($3))" = 48 &&
        test "$4" = R && test "$(($5))" = 4 || return 1
    printf '%s\n' "$(($1 + 16))"
}

zero_descriptor() {
    head -c "$2" "$1"
    dd if=/dev/zero bs=32 count=1 status=none
    tail -c "+$(($2 + 33))" "$1"
}

u64le() {
    set -- "$1" 8
    while test "$2" -gt 0; do
        printf '%b' "\\0$(printf '%03o' "$(($1 % 256))")"
        set -- "$(($1 / 256))" "$(($2 - 1))"
    done
}

frame() {
    u64le "$(wc -c < "$1")"
    cat "$1"
}

oracle_canonical_id() {
    {
        u64le 21
        printf 'typelisp-elf-build-id'
        u64le 1
        frame "$2"
        frame "$3"
        u64le "$(wc -c < "$1")"
        zero_descriptor "$1" "$(note_descriptor "$1")"
    } | sha256sum | cut -d' ' -f1
}

verify_note() {
    descriptor=$(note_descriptor "$1")
    section=$(readelf -WS "$1" | awk '
        /[.]note[.]gnu[.]build-id/ {
            sub(/^.*[.]note[.]gnu[.]build-id +/, "")
            if ($1 != "NOTE" || $6 != "A" || $9 != 4) exit 1
            print $3, $4
            count++
        }
        END { if (count != 1) exit 1 }
    ')
    set -- "$1" $section
    test "$#" = 3
    test "$((0x$2))" = "$((descriptor - 16))"
    test "$((0x$3))" = 48
    expected=$(zero_descriptor "$1" "$descriptor" | sha256sum | cut -d' ' -f1)
    test "$expected" = "$(readelf -n "$1" | awk '/Build ID:/ {print $NF}')"
    if command -v llvm-readelf >/dev/null 2>&1; then
        test "$expected" = "$(llvm-readelf --notes "$1" | awk '/Build ID:/ {print $NF}')"
    fi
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
    verify_note "$binary"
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
mkdir "$RUN/other-root"
cp "$RUN/argv.tl" "$RUN/other-root/argv.tl"
(cd "$RUN/other-root"; denied "$TL" build --no-prebuilt-stdlib --stdlib-root "$ROOT/stdlib" argv.tl -o relocated)
cmp "$RUN/argv.bin" "$RUN/other-root/relocated"
test ! -e "$ELF_DENIED"

# No ld executable exists on the captured package tool PATH.
mkdir -p "$RUN/no-ld" "$RUN/pkg/src"
ln -s "$(command -v git)" "$RUN/no-ld/git"
cat > "$RUN/pkg/typelisp.pkg" <<'PKG'
(package (name "closed") (version "0.1.0") (kind bin))
PKG
printf '(define (main) : i64 42)\n' > "$RUN/pkg/src/main.tl"
for state in Built Fresh; do
    TYPELISP_SYSROOT=none PATH="$RUN/no-ld" "$TL" build --manifest-path "$RUN/pkg/typelisp.pkg" > "$RUN/pkg.log"
    grep -F "$state $RUN/pkg/target/dev/closed" "$RUN/pkg.log"
done
grep -Fxq "runtime artifact tool 22:typelisp-static-elf-v1" "$RUN/pkg/target/dev/closed.runtime-inputs"
capture "$RUN/pkg-run" "$RUN/pkg/target/dev/closed"
test "$(cat "$RUN/pkg-run.status")" = 42

# Cross the standalone reader's 64 MiB default using a real compiler object.
truncate -s 65M "$RUN/blob"
printf '\052' | dd of="$RUN/blob" bs=1 seek=$((65*1024*1024-1)) conv=notrunc status=none
cat > "$RUN/large.tl" <<'TL'
(include-bin payload "blob")
(define (main) : i64 (cast (array-ref payload (- (array-length payload) 1)) : i64))
TL
denied "$TL" build --no-prebuilt-stdlib "$RUN/large.tl" -o "$RUN/large"
capture "$RUN/large-run" "$RUN/large"
test "$(cat "$RUN/large-run.status")" = 42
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
# The canonical codec is tested with supplied binary semantic frames, separately
# from the shipping content ID. Use real published ELF bytes for both oracles.
if ! command -v llvm-readelf >/dev/null 2>&1; then
    echo 'LLVM note reader unavailable; GNU and independent SHA-256 oracles still run.'
fi
printf 'manifest\000\377' > "$RUN/manifest"
printf 'profile\000\200' > "$RUN/profile"
printf 'manifest\000\376' > "$RUN/manifest-changed"
printf 'profile\000\201' > "$RUN/profile-changed"
: > "$RUN/empty"
for binary in "$RUN/argv.bin" "$RUN/hydrated"; do
    verify_note "$binary"
    "$RUN/driver" --verify-id "$binary"
    original=$("$RUN/driver" --canonical-id "$binary" "$RUN/manifest" "$RUN/profile")
    test "$original" = "$(oracle_canonical_id "$binary" "$RUN/manifest" "$RUN/profile")"
    for pair in 'manifest-changed profile' 'manifest profile-changed' 'empty empty'; do
        set -- $pair
        changed=$("$RUN/driver" --canonical-id "$binary" "$RUN/$1" "$RUN/$2")
        test "$changed" = "$(oracle_canonical_id "$binary" "$RUN/$1" "$RUN/$2")"
        test "$changed" != "$original"
    done
done

binary="$RUN/argv.bin"
descriptor=$(note_descriptor "$binary")
original=$("$RUN/driver" --canonical-id "$binary" "$RUN/manifest" "$RUN/profile")
test "$original" = "$("$RUN/driver" --canonical-id "$RUN/other-root/relocated" "$RUN/manifest" "$RUN/profile")"

overwrite() {
    cp "$binary" "$RUN/corrupt"
    printf '%b' "$2" | dd of="$RUN/corrupt" bs=1 seek="$1" conv=notrunc status=none
}

reject_id() {
    capture "$RUN/rejected" "$RUN/driver" --verify-id "$RUN/corrupt"
    test "$(cat "$RUN/rejected.status")" = 1
    grep -Fq "$1" "$RUN/rejected.err"
}

# Canonical hashing substitutes the descriptor and covers every other byte.
cp "$binary" "$RUN/corrupt"
dd if=/dev/zero of="$RUN/corrupt" bs=1 seek="$descriptor" count=32 conv=notrunc status=none
reject_id 'digest mismatch'
test "$original" = "$("$RUN/driver" --canonical-id "$RUN/corrupt" "$RUN/manifest" "$RUN/profile")"
overwrite 63 '\0377'
reject_id 'header tables'
# Change a byte outside the descriptor and the headers.
overwrite 2000 '\0377'
reject_id 'digest mismatch'
changed=$("$RUN/driver" --canonical-id "$RUN/corrupt" "$RUN/manifest" "$RUN/profile")
test "$changed" = "$(oracle_canonical_id "$RUN/corrupt" "$RUN/manifest" "$RUN/profile")"
test "$changed" != "$original"

# Derive the table offsets with the host ELF reader and mutate just one field.
sh=$(readelf -h "$binary" | awk '/Start of section headers:/ {print $5}')
ph=$(readelf -h "$binary" | awk '/Start of program headers:/ {print $5}')
for field in "$((descriptor - 16))" "$((descriptor - 12))" "$((descriptor - 8))" "$((descriptor - 1))"; do
    overwrite "$field" '\0377'
    reject_id 'invalid GNU build ID note'
done
cp "$binary" "$RUN/corrupt"
dd if="$binary" of="$RUN/corrupt" bs=1 skip="$((ph + 5 * 56))" seek="$((ph + 6 * 56))" count=56 conv=notrunc status=none
reject_id 'duplicate GNU build ID segment'
overwrite "$((ph + 5 * 56))" '\0000'
reject_id 'missing GNU build ID segment'
overwrite "$((ph + 5 * 56 + 8))" '\0001'
reject_id 'GNU build ID segment'
cp "$binary" "$RUN/corrupt"
dd if="$binary" of="$RUN/corrupt" bs=1 skip="$((sh + 7 * 64))" seek="$((sh + 6 * 64))" count=64 conv=notrunc status=none
reject_id 'duplicate GNU build ID section'
cp "$binary" "$RUN/corrupt"
dd if=/dev/zero of="$RUN/corrupt" bs=1 seek="$((sh + 7 * 64))" count=4 conv=notrunc status=none
printf '\001' | dd of="$RUN/corrupt" bs=1 seek="$((sh + 7 * 64 + 4))" conv=notrunc status=none
reject_id 'missing GNU build ID section'
cp "$binary" "$RUN/corrupt"
dd if="$binary" of="$RUN/corrupt" bs=1 skip="$((sh + 7 * 64 + 24))" seek="$((sh + 1 * 64 + 24))" count=8 conv=notrunc status=none
reject_id 'section range near GNU build ID'
overwrite "$((sh + 7 * 64 + 48))" '\0010'
reject_id 'GNU build ID section'
overwrite "$((sh + 7 * 64 + 24))" '\0000\0000'
reject_id 'GNU build ID section range'
overwrite "$((sh + 7 * 64 + 31))" '\0377'
reject_id 'GNU build ID section range'
overwrite "$((sh + 7 * 64))" '\0377\0377\0377\0377'
reject_id 'section name offset'
cp "$binary" "$RUN/corrupt"
truncate -s "$((descriptor + 31))" "$RUN/corrupt"
reject_id 'header tables'
: > "$RUN/corrupt"
reject_id 'image size'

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

# A tentative root is a request for an initialized archive definition.
cat > "$RUN/common.s" <<'ASM'
.comm x,4,4
.text
.globl _tl_start
_tl_start: mov x(%rip), %edi
mov $60, %eax
syscall
ASM
cat > "$RUN/strong.s" <<'ASM'
.data
.balign 4
.globl x
x: .long 43
ASM
as -mx86-used-note=no "$RUN/common.s" -o "$RUN/common.o"
as -mx86-used-note=no "$RUN/strong.s" -o "$RUN/strong.o"
ar crs "$RUN/strong.a" "$RUN/strong.o"
ld -static -e _tl_start --gc-sections "$RUN/common.o" "$RUN/strong.a" -o "$RUN/common.gnu"
"$RUN/driver" "$RUN/common.o" "$RUN/strong.a" "$RUN/common"
capture "$RUN/common-gnu" "$RUN/common.gnu"
capture "$RUN/common-run" "$RUN/common"
test "$(cat "$RUN/common-run.status")" = 43
cmp "$RUN/common-gnu.status" "$RUN/common-run.status"

# One rejected member advertises many common names. A function, weak data
# and another common do not supply initialized data for a tentative root.
# The same function must still satisfy an ordinary undefined reference.
cat > "$RUN/function.s" <<'ASM'
.text
.globl x
.type x,@function
x: mov $37, %eax
ret
ASM
i=0
while test "$i" -lt 96; do
    printf '.comm overlap%d,4,4\n' "$i" >> "$RUN/common.s"
    case $((i % 3)) in
      0) printf '.globl overlap%d\n.type overlap%d,@function\noverlap%d: ret\n' "$i" "$i" "$i" ;;
      1) printf '.data\n.weak overlap%d\n.type overlap%d,@object\noverlap%d: .long 7\n.text\n' "$i" "$i" "$i" ;;
      2) printf '.comm overlap%d,4,4\n' "$i" ;;
    esac >> "$RUN/function.s"
    i=$((i + 1))
done
echo '.type x,@object' >> "$RUN/strong.s"
cat > "$RUN/call.s" <<'ASM'
.text
.globl _tl_start
_tl_start: call x
mov %eax, %edi
mov $60, %eax
syscall
ASM
for obj in common function strong call; do
    as -mx86-used-note=no "$RUN/$obj.s" -o "$RUN/$obj.o"
done
readelf -Ws "$RUN/function.o" | grep -Eq ' FUNC +GLOBAL +DEFAULT +[0-9]+ x$'
readelf -Ws "$RUN/strong.o" | grep -Eq ' OBJECT +GLOBAL +DEFAULT +[0-9]+ x$'
ar crs "$RUN/mixed.a" "$RUN/function.o" "$RUN/strong.o"
for row in 'common 43' 'call 37'; do
    set -- $row
    ld -static -e _tl_start --gc-sections "$RUN/$1.o" "$RUN/mixed.a" -o "$RUN/$1.gnu"
    "$RUN/driver" "$RUN/$1.o" "$RUN/mixed.a" "$RUN/$1.mixed"
    capture "$RUN/gnu-run" "$RUN/$1.gnu"
    capture "$RUN/internal-run" "$RUN/$1.mixed"
    test "$(cat "$RUN/gnu-run.status")" = "$2"
    cmp "$RUN/gnu-run.status" "$RUN/internal-run.status"
done

# A strong TLS definition is extracted for a common request. Both linkers
# diagnose the type conflict before considering a later ordinary definition.
cat > "$RUN/tls-provider.s" <<'ASM'
.section .tbss,"awT",@nobits
.globl x
.type x,@tls_object
x: .zero 4
ASM
as -mx86-used-note=no "$RUN/tls-provider.s" -o "$RUN/tls-provider.o"
ar crs "$RUN/tls-first.a" "$RUN/tls-provider.o" "$RUN/strong.o"
capture "$RUN/tls-gnu" ld -static -e _tl_start --gc-sections "$RUN/common.o" "$RUN/tls-first.a" -o "$RUN/tls.gnu"
capture "$RUN/tls-owned" "$RUN/driver" "$RUN/common.o" "$RUN/tls-first.a" "$RUN/tls.owned"
test "$(cat "$RUN/tls-gnu.status")" != 0
test "$(cat "$RUN/tls-owned.status")" != 0
grep -q 'TLS definition' "$RUN/tls-gnu.err"
grep -q 'TLS/common symbol type mismatch: x' "$RUN/tls-owned.err"
test ! -e "$RUN/tls.owned"

# The peer has no incoming relocation. Its only root is group membership.
cat > "$RUN/group.s" <<'ASM'
.text
.globl _tl_start
_tl_start: jmp f
.section .text.f,"axG",@progbits,f,comdat
.globl f
f: ret
.section .rodata.g,"aG",@progbits,f,comdat
.globl g
g: .quad 4321
ASM
as -mx86-used-note=no "$RUN/group.s" -o "$RUN/group.o"
"$RUN/driver" "$RUN/group.o" '' "$RUN/group"
ld -static -e _tl_start --gc-sections "$RUN/group.o" -o "$RUN/group.gnu"
for binary in "$RUN/group" "$RUN/group.gnu"; do
    nm "$binary" | grep -Eq ' R g$'
done

# Each member requests its preceding member, across all 4096 index entries.
mkdir "$RUN/chain"
i=0
while test "$i" -lt 4096; do
    if test "$i" = 0; then body='mov $42, %edi; mov $60, %eax; syscall'
    else body="jmp v$((i - 1))"; fi
    printf '.text\n.globl v%d\nv%d: %s\n' "$i" "$i" "$body" |
        as -mx86-used-note=no -o "$RUN/chain/$(printf '%04d' "$i").o"
    i=$((i + 1))
done
ar crs "$RUN/chain.a" "$RUN"/chain/*.o
printf '.text\n.globl _tl_start\n_tl_start: jmp v4095\n' | as -mx86-used-note=no -o "$RUN/chain.o"
"$RUN/driver" "$RUN/chain.o" "$RUN/chain.a" "$RUN/chain-exe"
capture "$RUN/chain-run" "$RUN/chain-exe"
test "$(cat "$RUN/chain-run.status")" = 42

echo 'Static ELF build/run, GNU parity, layout, relocation bounds and publication passed.'
