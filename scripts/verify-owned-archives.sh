#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='owned archive: '
. "$ROOT/scripts/lib-native-link.sh"
case "$#:${1:-}" in
    0: | 1:--package-only) ;;
    *) fail "usage: scripts/verify-owned-archives.sh [--package-only]" ;;
esac
native_link_detect_host
gate_compiler
gate_compiler_absolute

LLVM_AR=$(resolve_llvm_ar || :)
LLVM_NM=$(command -v llvm-nm || :)
LLD_LINK=$(command -v lld-link || command -v lld-link.exe || :)
if [ "$NL_HOST_OS" = windows ]; then
    [ -n "$LLVM_AR" ] || fail "missing llvm-ar"
    if [ -z "$LLVM_NM" ] && [ -x "$(dirname -- "$LLVM_AR")/llvm-nm.exe" ]; then
        LLVM_NM="$(dirname -- "$LLVM_AR")/llvm-nm.exe"
    fi
    [ -n "$LLVM_NM" ] || fail "missing llvm-nm"
    [ -n "$LLD_LINK" ] || fail "missing lld-link"
    LLD_LINK=$(to_unix_path "$LLD_LINK")
    AR=$LLVM_AR
    NM=$LLVM_NM
else
    AR=$(command -v ar)
    NM=$(command -v nm)
    LD=$(command -v ld)
    LD_LLD=$(command -v ld.lld || :)
fi

WORK="$ROOT/target/exp/owned-archive-oracle"
rm -rf "$WORK"
mkdir -p "$WORK/tools" "$WORK/no-tools" "$WORK/original/src" "$WORK/app/src"
for tool in ar llvm-ar ranlib as lib.exe; do
    printf '#!/bin/sh\nexit 97\n' > "$WORK/tools/$tool"
    chmod +x "$WORK/tools/$tool"
done

name=owned_archive_with_long_member_name
cat > "$WORK/original/typelisp.pkg" <<EOF_PKG
(package (name "$name") (version "1") (kind staticlib))
EOF_PKG
cat > "$WORK/original/src/lib.tl" <<'EOF_TL'
(define base : i64 40)
(define (answer) : i64 (+ base 2))
EOF_TL
cat > "$WORK/app/typelisp.pkg" <<'EOF_PKG'
(package (name "owned_archive_consumer") (version "1") (kind bin)
  (dependencies (producer "../lib")))
EOF_PKG
cat > "$WORK/app/src/main.tl" <<'EOF_TL'
(import producer.src.lib as lib)
(define (main) : i64 (+ (lib.answer) (- lib.base 40)))
EOF_TL

build() {
    "$COMPILER" build --manifest-path "$1/typelisp.pkg" --target "$2" \
        --no-prebuilt-stdlib --opt-level 0
}

linux="$WORK/lib/target/dev/lib$name.a"
windows="$WORK/lib/target/dev/$name.lib"
poison=$(to_windows_path "$WORK/no-tools/tool-must-not-run.exe")
build_producer() {
    PATH="$WORK/no-tools" TYPELISP_WINDOWS_CLANG="$poison" \
        TYPELISP_WINDOWS_LIB="$poison" TYPELISP_WINDOWS_LINK="$poison" \
        TYPELISP_LINUX_CC="$poison" build "$@"
}

verify_producer() (
    target=$1 artifact=$2 profile=$3
    build_producer "$WORK/original" "$target"
    first="$WORK/original/target/dev/${artifact##*/}"
    build_producer "$WORK/lib" "$target"
    cmp "$artifact" "$first"
    grep -F "$profile" "$artifact.runtime-inputs"
    grep -F 'in-process-assembler-exports' "$artifact.runtime-inputs"
    # Changing tool overrides on an unchanged producer must keep the archive fresh.
    cp "$artifact.runtime-inputs" "$WORK/first.runtime-inputs"
    build "$WORK/lib" "$target" > "$WORK/fresh.log"
    grep -F 'Fresh ' "$WORK/fresh.log" | grep -F "${artifact##*/}"
    cmp "$artifact.runtime-inputs" "$WORK/first.runtime-inputs"
    archive_bytes=$(wc -c < "$artifact")
    archive_sha256=$(sha256sum --binary < "$artifact")
    printf 'owned-archive-artifact\t%s\t%s\t%d\t%s\n' \
        "$target" "$profile" "$archive_bytes" "${archive_sha256%% *}"
)

mkdir -p "$WORK/lib/src"
cp "$WORK/original/typelisp.pkg" "$WORK/lib/typelisp.pkg"
cp "$WORK/original/src/lib.tl" "$WORK/lib/src/lib.tl"
verify_producer linux-x86_64 "$linux" gnu-ar-v1
verify_producer windows-x86_64 "$windows" ms-coff-lib-v1

expect_42() {
    status=0
    "$1" || status=$?
    [ "$status" -eq 42 ] || fail "expected exit 42, got $status from $1"
}
member="000_${name}_src_lib.o"
[ "$("$AR" t "$linux" | tr -d '\r')" = "$member" ] || fail "archive tool did not list the long GNU name"
"$AR" p "$linux" "$member" > "$WORK/linux-member.o"
"$NM" --print-armap "$linux" > "$WORK/gnu-map"
cp "$WORK/linux-member.o" "$WORK/$member"
if [ "$NL_HOST_OS" = windows ]; then
    "$AR" --format=gnu crsD "$WORK/gnu-reference.a" "$WORK/$member"
else
    "$AR" crsD "$WORK/gnu-reference.a" "$WORK/$member"
fi
"$NM" --print-armap "$WORK/gnu-reference.a" > "$WORK/reference-map"
awk '$2 == "in"' "$WORK/gnu-map" > "$WORK/index.actual"
awk '$2 == "in"' "$WORK/reference-map" > "$WORK/index.expected"
cmp "$WORK/index.expected" "$WORK/index.actual"
answer=$(awk -v member="$member" '$2 == "in" && $3 == member && $1 ~ /answer$/ {print $1}' "$WORK/gnu-map")
base=$(awk -v member="$member" '$2 == "in" && $3 == member && $1 ~ /base$/ {print $1}' "$WORK/gnu-map")
[ -n "$answer" ] && [ -n "$base" ] || fail "missing GNU index entries"
if [ "$NL_HOST_OS" = linux ]; then
    PATH="$WORK/tools:$PATH" TYPELISP_WINDOWS_LIB="$WORK/tools/lib.exe" \
        build "$WORK/app" linux-x86_64
    expect_42 "$WORK/app/target/dev/owned_archive_consumer"
    cat > "$WORK/entry.s" <<EOF_ASM
.text
.globl _tl_start
_tl_start:
    call $answer
    addq $base(%rip), %rax
    leaq -40(%rax), %rdi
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
else
    build "$WORK/app" windows-x86_64
    expect_42 "$WORK/app/target/dev/owned_archive_consumer.exe"
fi
if [ -n "$LLVM_AR" ] && [ -n "$LLVM_NM" ]; then
    [ "$("$LLVM_AR" t "$linux" | tr -d '\r')" = "$member" ] || fail "LLVM ar did not list the long name"
    "$LLVM_AR" p "$linux" "$member" > "$WORK/llvm-member.o"
    cmp "$WORK/linux-member.o" "$WORK/llvm-member.o"
    if [ "$NL_HOST_OS" = linux ]; then
        "$LLVM_AR" --format=gnu rcsD "$WORK/llvm-reference.a" "$WORK/$member"
        "$LLVM_NM" --print-armap "$WORK/llvm-reference.a" > "$WORK/llvm-reference-map"
        awk '$2 == "in"' "$WORK/llvm-reference-map" > "$WORK/index.llvm"
        cmp "$WORK/index.expected" "$WORK/index.llvm"
    fi
    "$LLVM_NM" --print-armap "$linux" > "$WORK/llvm-map"
    grep -F "$answer in $member" "$WORK/llvm-map"
    grep -F "$base in $member" "$WORK/llvm-map"

    member="000_${name}_src_lib.obj"
    [ "$("$LLVM_AR" t "$windows" | tr -d '\r')" = "$member" ] || fail "LLVM ar did not list the long COFF name"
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
    addq $base(%rip), %rax
    subq \$40, %rax
    addq \$40, %rsp
    ret
EOF_ASM
        "$COMPILER" assemble "$WORK/coff-entry.s" -o "$WORK/coff-entry.obj" --target windows-x86_64
        MSYS2_ARG_CONV_EXCL='*' "$LLD_LINK" /nologo /nodefaultlib /entry:archive_entry /subsystem:console \
            "/out:$(to_windows_path "$WORK/consumer.exe")" \
            "$(to_windows_path "$WORK/coff-entry.obj")" "$(to_windows_path "$windows")"
        [ -s "$WORK/consumer.exe" ] || fail "LLD did not produce a PE consumer"
        if [ "$NL_HOST_OS" = windows ]; then
            expect_42 "$WORK/consumer.exe"
        fi
    fi
else
    echo "LLVM archive oracles unavailable"
fi

mkdir -p "$WORK/empty/src"
printf '%s\n' '(package (name "empty_archive") (version "1") (kind staticlib))' > "$WORK/empty/typelisp.pkg"
: > "$WORK/empty/src/lib.tl"
verify_no_exports() (
    target=$1 archive_tool=$2 symbol_tool=$3 archive=$4 extension=$5
    build_producer "$WORK/empty" "$target"
    [ "$("$archive_tool" t "$archive" | tr -d '\r')" = "000_empty_archive.$extension" ] ||
        fail "empty package should contain a single placeholder member ($target)"
    "$symbol_tool" --defined-only --extern-only --print-armap "$archive" > "$WORK/empty-symbols"
    awk 'NF > 1 { exit 1 }' "$WORK/empty-symbols" ||
        fail "empty package has an exported definition ($target)"
)
verify_no_exports linux-x86_64 "$AR" "$NM" "$WORK/empty/target/dev/libempty_archive.a" o
if [ -n "$LLVM_AR" ] && [ -n "$LLVM_NM" ]; then
    verify_no_exports windows-x86_64 "$LLVM_AR" "$LLVM_NM" "$WORK/empty/target/dev/empty_archive.lib" obj
fi

# Change the object and export inventory without deleting the old generation.
{
    sed 's/(define base : i64 40)/(define base : i64 41)/' "$WORK/original/src/lib.tl"
    printf '%s\n' '(define (extra-export) : i64 7)'
} > "$WORK/lib/src/lib.tl"
verify_updated_producer() (
    target=$1 archive=$2 symbol_tool=$3
    cp "$archive" "$WORK/previous-archive"
    build_producer "$WORK/lib" "$target" > "$WORK/rebuild.log"
    grep -F 'Built ' "$WORK/rebuild.log" | grep -F "${archive##*/}"
    [ -s "$archive" ] || fail "build did not publish an archive ($target)"
    if cmp -s "$archive" "$WORK/previous-archive"; then
        fail "object and export edit left the old archive in place ($target)"
    fi
    if [ -n "$symbol_tool" ]; then
        "$symbol_tool" --print-armap "$archive" > "$WORK/rebuilt-symbols"
        grep -F 'extra_2dexport in ' "$WORK/rebuilt-symbols"
    fi
)
verify_updated_producer windows-x86_64 "$windows" "$LLVM_NM"
verify_updated_producer linux-x86_64 "$linux" "$NM"

echo "owned GNU and Microsoft archives reproduced with external tools excluded"

# Only the Linux CI gate exercises the sysroot publisher's directory exchange.
if [ "$NL_HOST_OS" != linux ] || [ "${1:-}" = --package-only ]; then
    exit 0
fi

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
