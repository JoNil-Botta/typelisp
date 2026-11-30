#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='owned archive: '
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute

AR=$(command -v ar)
NM=$(command -v nm)
LD=$(command -v ld)
LLVM_AR=$(command -v llvm-ar || :)
LLVM_NM=$(command -v llvm-nm || :)
LD_LLD=$(command -v ld.lld || :)
LLD_LINK=$(command -v lld-link || :)

WORK="$ROOT/target/exp/owned-archive-oracle"
rm -rf "$WORK"
mkdir -p "$WORK/tools" "$WORK/lib/src" "$WORK/app/src"
for tool in ar llvm-ar ranlib as lib.exe; do
    printf '#!/bin/sh\nexit 97\n' > "$WORK/tools/$tool"
    chmod +x "$WORK/tools/$tool"
done

name=owned_archive_with_long_member_name
cat > "$WORK/lib/typelisp.pkg" <<EOF_PKG
(package (name "$name") (version "1") (kind staticlib))
EOF_PKG
cat > "$WORK/lib/src/lib.tl" <<'EOF_TL'
(define base : i64 40)
(define (answer) : i64 (+ base 2))
EOF_TL
cat > "$WORK/app/typelisp.pkg" <<'EOF_PKG'
(package (name "owned_archive_consumer") (version "1") (kind bin)
  (dependencies (producer "../lib")))
EOF_PKG
cat > "$WORK/app/src/main.tl" <<'EOF_TL'
(import producer.src.lib as lib)
(define (main) : i64 (lib.answer))
EOF_TL

build() {
    PATH="$WORK/tools:$PATH" TYPELISP_WINDOWS_LIB="$WORK/tools/lib.exe" \
        "$COMPILER" build --manifest-path "$1/typelisp.pkg" --target "$2" \
        --no-prebuilt-stdlib --opt-level 0
}

linux="$WORK/lib/target/dev/lib$name.a"
windows="$WORK/lib/target/dev/$name.lib"
build "$WORK/lib" linux-x86_64
build "$WORK/lib" windows-x86_64
cp "$linux" "$WORK/first.a"
cp "$windows" "$WORK/first.lib"
rm -rf "$WORK/lib/target"
build "$WORK/lib" linux-x86_64
build "$WORK/lib" windows-x86_64
cmp "$linux" "$WORK/first.a"
cmp "$windows" "$WORK/first.lib"
grep -F 'gnu-ar-v1' "$linux.runtime-inputs"
grep -F 'ms-coff-lib-v1' "$windows.runtime-inputs"

build "$WORK/app" linux-x86_64
expect_42() {
    status=0
    "$1" || status=$?
    [ "$status" -eq 42 ] || fail "expected exit 42, got $status from $1"
}
expect_42 "$WORK/app/target/dev/owned_archive_consumer"

member="000_${name}_src_lib.o"
[ "$("$AR" t "$linux")" = "$member" ] || fail "GNU ar did not list the long name"
"$AR" p "$linux" "$member" > "$WORK/linux-member.o"
"$NM" --print-armap "$linux" > "$WORK/gnu-map"
cp "$WORK/linux-member.o" "$WORK/$member"
"$AR" crsD "$WORK/gnu-reference.a" "$WORK/$member"
"$NM" --print-armap "$WORK/gnu-reference.a" > "$WORK/reference-map"
awk '$2 == "in"' "$WORK/gnu-map" > "$WORK/index.actual"
awk '$2 == "in"' "$WORK/reference-map" > "$WORK/index.expected"
cmp "$WORK/index.expected" "$WORK/index.actual"
answer=$(awk -v member="$member" '$2 == "in" && $3 == member && $1 ~ /answer$/ {print $1}' "$WORK/gnu-map")
base=$(awk -v member="$member" '$2 == "in" && $3 == member && $1 ~ /base$/ {print $1}' "$WORK/gnu-map")
[ -n "$answer" ] && [ -n "$base" ] || fail "missing GNU index entries"
cat > "$WORK/entry.s" <<EOF_ASM
.text
.globl _tl_start
_tl_start:
    call $answer
    movq %rax, %rdi
    movl \$60, %eax
    syscall
EOF_ASM
"$COMPILER" assemble "$WORK/entry.s" -o "$WORK/entry.o"
"$LD" -e _tl_start -o "$WORK/gnu-exe" "$WORK/entry.o" "$linux"
expect_42 "$WORK/gnu-exe"
if [ -n "$LD_LLD" ]; then
    "$LD_LLD" -e _tl_start -o "$WORK/llvm-exe" "$WORK/entry.o" "$linux"
    expect_42 "$WORK/llvm-exe"
fi
if [ -n "$LLVM_AR" ] && [ -n "$LLVM_NM" ]; then
    [ "$("$LLVM_AR" t "$linux")" = "$member" ] || fail "LLVM ar did not list the long name"
    "$LLVM_AR" p "$linux" "$member" > "$WORK/llvm-member.o"
    cmp "$WORK/linux-member.o" "$WORK/llvm-member.o"
    "$LLVM_AR" --format=gnu rcsD "$WORK/llvm-reference.a" "$WORK/$member"
    "$LLVM_NM" --print-armap "$WORK/llvm-reference.a" > "$WORK/llvm-reference-map"
    awk '$2 == "in"' "$WORK/llvm-reference-map" > "$WORK/index.llvm"
    cmp "$WORK/index.expected" "$WORK/index.llvm"
    "$LLVM_NM" --print-armap "$linux" > "$WORK/llvm-map"
    grep -F "$answer in $member" "$WORK/llvm-map"
    grep -F "$base in $member" "$WORK/llvm-map"

    member="000_${name}_src_lib.obj"
    [ "$("$LLVM_AR" t "$windows")" = "$member" ] || fail "LLVM ar did not list the long COFF name"
    "$LLVM_NM" --print-armap "$windows" > "$WORK/coff-map"
    grep -F "$answer in $member" "$WORK/coff-map"
    grep -F "$base in $member" "$WORK/coff-map"
    if [ -n "$LLD_LINK" ]; then
        cat > "$WORK/coff-entry.s" <<EOF_ASM
.text
.globl archive_entry
archive_entry:
    subq \$40, %rsp
    call $answer
    addq \$40, %rsp
    ret
EOF_ASM
        "$COMPILER" assemble "$WORK/coff-entry.s" -o "$WORK/coff-entry.obj" --target windows-x86_64
        "$LLD_LINK" /nologo /nodefaultlib /entry:archive_entry /subsystem:console \
            "/out:$WORK/consumer.exe" "$WORK/coff-entry.obj" "$windows"
        [ -s "$WORK/consumer.exe" ] || fail "LLD did not produce a PE consumer"
    fi
else
    echo "LLVM archive oracles unavailable"
fi

echo "owned GNU and Microsoft archives reproduced with external archivers poisoned"

# The same manifest must produce the same pair at different job counts.
# Concurrent writers share the destination but use private staging areas.
SYSROOT="$WORK/sysroot"
TRIPLE=x86_64-unknown-linux-gnu
PAIR="$SYSROOT/lib/$TRIPLE"
build_sysroot() {
    PATH="$WORK/tools:$PATH" TYPELISP_SYSROOT_NO_TLCI=1 \
        scripts/build-stdlib-sysroot.sh "$COMPILER" "$SYSROOT" --opt-level 0 --jobs "$1"
}
build_sysroot 1 > "$WORK/sysroot-serial.log" 2>&1 || {
    tail -n 40 "$WORK/sysroot-serial.log" >&2
    fail "serial sysroot production failed"
}
cp "$PAIR/stdlib.tli" "$WORK/first.tli"
cp "$PAIR/libstdlib.a" "$WORK/first-stdlib.a"
build_sysroot 2 > "$WORK/sysroot-parallel.log" 2>&1 &
first_publisher=$!
build_sysroot 3 > "$WORK/sysroot-concurrent.log" 2>&1 &
second_publisher=$!
status=0
wait "$first_publisher" || status=$?
wait "$second_publisher" || status=$?
if [ "$status" -ne 0 ]; then
    tail -n 40 "$WORK/sysroot-parallel.log" "$WORK/sysroot-concurrent.log" >&2
    fail "concurrent sysroot publication failed"
fi
cmp "$PAIR/stdlib.tli" "$WORK/first.tli"
cmp "$PAIR/libstdlib.a" "$WORK/first-stdlib.a"

# Advertise exchange support while rejecting the operation on this filesystem.
# Also exercise a persistent failure at the second portable destination.
REAL_MV=$(command -v mv)
export REAL_MV PAIR
cat > "$WORK/tools/mv" <<'EOF_MV'
#!/bin/sh
set -eu
if [ "$1" = --help ]; then
    echo '  --exchange'
    exit 0
fi
if [ "$1" = --no-copy ] && [ "$2" = --exchange ]; then
    echo 'injected unsupported directory exchange' >&2
    exit 96
fi
if [ "${FAIL_ARCHIVE_RENAME:-0}" = 1 ] &&
    [ "$#" -eq 4 ] && [ "$1" = -f ] && [ "$4" = "$PAIR/libstdlib.a" ]; then
    case "$3" in
        */.stage.*/lib/*/libstdlib.a)
            # Distinguish the first replacement from the previous generation
            # even when both builds would produce the same interface bytes.
            printf 'injected during publication\n' >> "$PAIR/stdlib.tli"
            ;;
    esac
    echo 'injected archive publication failure' >&2
    exit 97
fi
exec "$REAL_MV" "$@"
EOF_MV
chmod +x "$WORK/tools/mv"
if FAIL_ARCHIVE_RENAME=1 PATH="$WORK/tools:$PATH" TYPELISP_SYSROOT_NO_TLCI=1 \
    scripts/build-stdlib-sysroot.sh "$COMPILER" "$SYSROOT" --opt-level 1 --jobs 2 \
    > "$WORK/sysroot-failed.log" 2>&1; then
    fail "sysroot unexpectedly published after an injected rename failure"
fi
grep -F 'injected archive publication failure' "$WORK/sysroot-failed.log"
if grep -F 'rollback failed' "$WORK/sysroot-failed.log"; then
    fail "rollback attempted to rename the untouched archive"
fi
cmp "$PAIR/stdlib.tli" "$WORK/first.tli"
cmp "$PAIR/libstdlib.a" "$WORK/first-stdlib.a"
[ ! -e "$SYSROOT/lib/.$TRIPLE.publish/lock" ] || fail "failed publication retained its lock"
build_sysroot 2 > "$WORK/sysroot-retry.log" 2>&1 || {
    tail -n 40 "$WORK/sysroot-retry.log" >&2
    fail "sysroot publication retry failed"
}
grep -F 'injected unsupported directory exchange' "$WORK/sysroot-retry.log"
cmp "$PAIR/stdlib.tli" "$WORK/first.tli"
cmp "$PAIR/libstdlib.a" "$WORK/first-stdlib.a"
[ ! -e "$SYSROOT/lib/.$TRIPLE.publish/lock" ] || fail "publication retry retained its lock"
echo "sysroot pair reproduced across worker counts, survived failed publication and retried through portable publication"
