#!/bin/sh
# Link through the public driver. LLVM and native Windows execution inspect
# the already published files outside the denied build environment.
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
TL=${TYPELISP_BIN:?compiler required}
case "$TL" in /*|?:/*) ;; *) TL="$ROOT/$TL";; esac
WORK=target/exp/static-pe
mkdir -p "$WORK"
RUN=$(mktemp -d "$WORK/run.XXXXXX")
. "$ROOT/scripts/lib-bounded-pool.sh"
. "$ROOT/scripts/lib-coff-archive.sh"
. "$ROOT/scripts/lib-pe-resources.sh"
BOUNDED_POOL_LABEL=static-pe
trap '
    if [ -n "${BOUNDED_POOL_PIDS:-}" ]; then
        bounded_pool_stop "$RUN/pool"
    fi
    rm -rf "$RUN"
' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$RUN/no-tools"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows=1;; *) windows=0;; esac

# Ubuntu's versioned LLVM packages install the tools together under /usr/lib.
# Prefer the newest suite because llvm-lib before LLVM 17 writes GNU archives.
if [ "$windows" = 0 ] && ! command -v llvm-readobj >/dev/null 2>&1; then
    for reader in $(printf '%s\n' /usr/lib/llvm-*/bin/llvm-readobj | LC_ALL=C sort -Vr); do
        if [ -x "$reader" ]; then
            PATH="${reader%/*}:$PATH"
            break
        fi
    done
fi
if ! command -v llvm-readobj >/dev/null 2>&1; then
    echo 'Win64 PE verification requires llvm-readobj. Install LLVM or add its bin directory to PATH.' >&2
    exit 127
fi

build() {
    events=$1
    shift
    PATH="$ROOT/$RUN/no-tools" TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe "$TL" build "$@" \
        --target windows-x86_64 --message-format json > "$RUN/$events.events" || { cat "$RUN/$events.events" >&2; return 1; }
    grep -F '"tool":"typelisp-static-pe-v1","exit_code":0' "$RUN/$events.events" >/dev/null ||
        { cat "$RUN/$events.events" >&2; return 1; }
}

execute() {
    if [ "$windows" = 1 ]; then
        status=0
        "$1" || status=$?
        [ "$status" = 42 ] || { echo "$1 returned $status" >&2; exit 1; }
    fi
}

# A closed package dependency supplies a real indexed .lib in the normal
# package transaction. A fresh build must reuse the verified output.
write_package() {
    mkdir -p "$1/src" "$1/dep/src"
    cat > "$1/typelisp.pkg" <<'PKG'
(package (name "pe_app") (version "0.1.0") (kind "bin") (entry "src/app.tl")
  (dependencies (dep "dep")))
PKG
    cat > "$1/dep/typelisp.pkg" <<'PKG'
(package (name "pe_dep") (version "0.1.0") (kind "lib") (entry "src/lib.tl"))
PKG
    printf '%s\n' '(define (answer [x : i64]) : i64 (+ x 1))' > "$1/dep/src/lib.tl"
    printf '%s\n' '(import dep.src.lib as dep)' '(define (main) : i64 (dep.answer 41))' > "$1/src/app.tl"
}

check_package() {
    write_package "$RUN/pkg"
    build package --manifest-path "$RUN/pkg/typelisp.pkg" --no-prebuilt-stdlib
    execute "$RUN/pkg/target/dev/pe_app.exe"
    PATH="$ROOT/$RUN/no-tools" TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe "$TL" build \
        --manifest-path "$RUN/pkg/typelisp.pkg" --no-prebuilt-stdlib --target windows-x86_64 --message-format json > "$RUN/fresh"
    grep -F '"state":"fresh"' "$RUN/fresh" >/dev/null || { cat "$RUN/fresh" >&2; exit 1; }
}

# Request a real standard library call whose definition lives in the archive.
# The Windows host can produce the native TLCI companion: its bootstrap
# installs the compiler's sysroot beside it, and a bare compiler builds its
# own. Linux cross runs can use the matching Windows-target sysroot when one
# is installed.
sysroot=${TYPELISP_PE_TEST_SYSROOT:-}
build_sysroot=0
if [ "$windows" = 1 ]; then
    sysroot=$(cygpath -am "${TL%/*}")
    if [ ! -s "$sysroot/lib/x86_64-pc-windows-msvc/stdlib.tli" ] ||
        [ ! -s "$sysroot/lib/x86_64-pc-windows-msvc/libstdlib.a" ]; then
        sysroot="$RUN/sysroot"
        build_sysroot=1
    fi
fi
check_hydrated() {
    cat > "$RUN/hydrated.tl" <<'SRC'
(import stdlib.string)
(define (main) : i64 (+ 38 (string.index-of-byte "hello" 0 (cast 111 : u8))))
SRC
    printf '%s|%s|%s\n' "$RUN/hydrated.tl" "$RUN/hydrated.obj" "$RUN/hydrated.s" > "$RUN/jobs"
    "$TL" compile --batch "$RUN/jobs" --windows-coff-plan "$RUN/plan" --target windows-x86_64 --sysroot "$sysroot"
    tr -d '\r' < "$RUN/plan" | grep -F '|none|stdlib-archive' >/dev/null
    llvm-nm -u "$RUN/hydrated.obj" | grep -F '_tl_stdlib_string_stdlib_string_index_of_byte' >/dev/null
    build hydrated "$RUN/hydrated.tl" --sysroot "$sysroot" -o "$RUN/hydrated.exe"
    execute "$RUN/hydrated.exe"
}

# Keep both generations ordered while overlapping them with the independent
# jobs. Each package, binary and event stream has one writer.
check_generations() (
    set -- src/main.tl --no-prebuilt-stdlib --cfg windows --cfg target-windows --cfg os-windows \
        --stdlib-root stdlib --stdlib-root src --cfg compiler-build-identity --cfg embedded-stdlib-tlci --opt-level 2
    build gen1 "$@" -o "$RUN/gen1.exe"
    TL="$ROOT/$RUN/gen1.exe"
    build gen2 "$@" -o "$RUN/gen2.exe"
    cmp "$RUN/gen1.exe" "$RUN/gen2.exe"
)

# --debug alone links internally: build() denies every host linker and
# requires the typelisp-static-pe-v1 event.
cat > "$RUN/debug.tl" <<'SRC'
(define (answer [x : i64]) : i64
  (+ x 1))
(define (main) : i64 (answer 41))
SRC
check_debug() {
    dir=$1
    shift
    mkdir -p "$RUN/$dir"
    build "$dir" "$RUN/debug.tl" --no-prebuilt-stdlib --debug -o "$RUN/$dir/app.exe" "$@"
}

bounded_pool_run_job() {
    {
        case "$1" in
            main | again) build "$1" tests/integration/hello.tl --no-prebuilt-stdlib -o "$RUN/$1.exe" ;;
            package) check_package ;;
            debug-a | debug-b) check_debug "$1" ;;
            debug-o2) check_debug "$1" --opt-level 2 ;;
            debug-package)
                write_package "$RUN/pkgd"
                build "$1" --manifest-path "$RUN/pkgd/typelisp.pkg" --no-prebuilt-stdlib --release --debug
                ;;
            sysroot) scripts/build-stdlib-sysroot.sh "$TL" "$sysroot" --target windows-x86_64 --jobs 4 ;;
            hydrated) check_hydrated ;;
            generations) check_generations ;;
            oracle)
                "$TL" build tools/pe-static-oracle/main.tl --no-prebuilt-stdlib \
                    --stdlib-root stdlib --stdlib-root src -o "$RUN/oracle.exe"
                ;;
        esac
    } > "$RUN/$1.log" 2>&1
}

PE_QUEUE="$RUN/queue"
: > "$PE_QUEUE"
[ "$windows" = 0 ] || printf '%s\n' 'generations|4096' >> "$PE_QUEUE"
if [ "$build_sysroot" = 1 ]; then
    printf '%s\n' 'sysroot|2048' 'hydrated|512|sysroot' >> "$PE_QUEUE"
elif [ -n "$sysroot" ]; then
    printf '%s\n' 'hydrated|512' >> "$PE_QUEUE"
fi
printf '%s\n' 'oracle|1024' 'main|256' 'again|256' 'package|512' \
    'debug-a|256' 'debug-b|256' 'debug-o2|256' 'debug-package|512' >> "$PE_QUEUE"
bounded_pool_init "$RUN/pool" 6144 "$PE_QUEUE"
bounded_pool_start "$RUN/pool" 4
pool_status=0
bounded_pool_join "$RUN/pool" || pool_status=$?
while IFS='|' read -r job rest; do
    [ ! -f "$RUN/$job.log" ] || cat "$RUN/$job.log"
    [ ! -f "$RUN/pool/results/$job" ] || [ "$(cat "$RUN/pool/results/$job")" = 0 ] ||
        echo "[static-pe] $job failed" >&2
done < "$PE_QUEUE"
[ "$pool_status" = 0 ] || exit "$pool_status"

cmp "$RUN/main.exe" "$RUN/again.exe"
execute "$RUN/main.exe"
"$TL" build tools/pe-static-oracle/resource-pair.tl --opt-level 2 --no-prebuilt-stdlib \
    --stdlib-root stdlib --stdlib-root src -o "$RUN/resource-pair.exe"
"$RUN/resource-pair.exe"
scripts/verify-pe-debug-build.sh "$ROOT/$RUN"
# The PDB is replaced first. When the image cannot follow, the previous PDB
# returns, or the new one goes when there was none.
for previous in old ''; do
    rm -rf "$RUN/blocked"
    mkdir -p "$RUN/blocked/app.exe"
    : > "$RUN/blocked/app.exe/occupied"
    [ -z "$previous" ] || printf '%s\n' "$previous" > "$RUN/blocked/app.pdb"
    if PATH="$ROOT/$RUN/no-tools" TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe "$TL" build \
        "$RUN/debug.tl" --no-prebuilt-stdlib --debug --target windows-x86_64 -o "$RUN/blocked/app.exe" \
        > "$RUN/blocked.log" 2>&1; then
        echo 'debug build replaced a blocked image' >&2
        exit 1
    fi
    if [ -n "$previous" ]; then
        [ "$(cat "$RUN/blocked/app.pdb")" = "$previous" ] ||
            { cat "$RUN/blocked.log" >&2; echo 'blocked debug build did not restore the previous PDB' >&2; exit 1; }
    else
        test ! -e "$RUN/blocked/app.pdb" ||
            { cat "$RUN/blocked.log" >&2; echo 'blocked debug build left a new PDB' >&2; exit 1; }
    fi
    if ls -A "$RUN/blocked" | grep -F .typelisp-link; then
        echo 'blocked debug build left link temporaries' >&2
        exit 1
    fi
done
execute "$RUN/debug-a/app.exe"
execute "$RUN/debug-o2/app.exe"
execute "$RUN/pkgd/target/release/pe_app.exe"
llvm-readobj --file-headers --unwind --coff-imports --coff-resources "$RUN/main.exe" > "$RUN/readobj"
for expected in 'RuntimeFunction {' 'Name: kernel32.dll' 'Symbol: ExitProcess' 'Total Number of Resources: 1' \
    'Type: MANIFEST (ID 24)' 'Name: (ID 1)' 'Language: (ID 1033)' \
    IMAGE_DLL_CHARACTERISTICS_NX_COMPAT; do
    grep -F "$expected" "$RUN/readobj" >/dev/null || { echo "main.exe lacks '$expected' in llvm-readobj" >&2; exit 1; }
done
if grep -E 'DYNAMIC_BASE|HIGH_ENTROPY_VA|GUARD_CF' "$RUN/readobj"; then
    echo 'main.exe sets a DLL characteristic the static image must not claim' >&2
    exit 1
fi

# Root the process runtime through a bounded capture of a real contained child.
cat > "$RUN/process.tl" <<'SRC'
(import stdlib.io)
(import stdlib.process)
(define (main) : i64
  (when (> (io.arg-count) 1) (return 42))
  (let
    [limits : process.ProcessCaptureLimits
      (match (process.capture-limits 64 64 (process.FailAndTerminate))
        [(process.OkProcessCaptureLimits value) value]
        [_ (io.panic "invalid capture limits")])]
    (match (process.start-bounded
      (process.command (io.arg 0) (process.args-single "child"))
      (& limits))
      [(process.OkProcessChild child)
        (with
          ([owner child process.cleanup-process-child])
          (match (process.wait-for-capture (&mut owner) 10000)
            [(process.ProcessCaptureReady output) output.status]
            [_ (io.panic "bounded capture failed")]))]
      [(process.ErrProcessChild error) (io.panic (process.error-message error))])))
SRC
build process "$RUN/process.tl" --no-prebuilt-stdlib --stdlib-root stdlib \
    --cfg windows --cfg target-windows --cfg os-windows -o "$RUN/process.exe"
llvm-readobj --coff-imports "$RUN/process.exe" > "$RUN/process.imports"
awk '
    BEGIN {
        n = split("CreateJobObjectA GetFileSizeEx GetTickCount64 IsProcessInJob OpenProcess QueryInformationJobObject ReOpenFile ResumeThread SetInformationJobObject TerminateJobObject", names)
        for (i = 1; i <= n; i++) required[names[i]] = 1
    }
    $1 == "Name:" { dll = tolower($2) }
    $1 == "Symbol:" && $2 in required { seen[$2]++; if (dll != "kernel32.dll") wrong = 1 }
    END {
        for (name in required) if (seen[name] != 1) { print "expected one import for " name; wrong = 1 }
        exit wrong
    }
' "$RUN/process.imports"
execute "$RUN/process.exe"

# A host-native test access point admits the ordinary COFF wire format. The
# public compiler still supplies the normal entry and source-route fixtures.
printf '%s|%s|%s\n' tests/integration/hello.tl "$RUN/main.obj" "$RUN/main.s" > "$RUN/jobs"
"$TL" compile --batch "$RUN/jobs" --windows-coff-plan "$RUN/plan" --no-prebuilt-stdlib --target windows-x86_64
"$RUN/oracle.exe" --mutations "$RUN/main.obj"
clang --target=x86_64-pc-windows-msvc -c tools/pe-static-oracle/static-tls.s -o "$RUN/tls.obj"
"$RUN/oracle.exe" "$RUN/tls.obj" "$RUN/tls.exe"
"$RUN/oracle.exe" --mutations "$RUN/tls.obj"
llvm-readobj --coff-tls-directory --unwind "$RUN/tls.exe" > "$RUN/tls.txt"
grep -F 'SizeOfZeroFill: 0x0' "$RUN/tls.txt" >/dev/null
tls_start=$(awk '/StartAddressOfRawData:/ { print $2 }' "$RUN/tls.txt")
tls_end=$(awk '/EndAddressOfRawData:/ { print $2 }' "$RUN/tls.txt")
[ $((tls_end - tls_start)) -ge 8 ]
execute "$RUN/tls.exe"

# The MSVC tlssup convention: the image consumes the object's `_tls_used`
# and fills in its alignment nibble. lld-link (always present on Windows)
# links the same object; both directories agree on zero fill, alignment and
# callbacks. The template lengths differ: lld moves the uninitialized
# `.tls$Z` past `_tls_end`, while the internal linker keeps `$` order.
clang --target=x86_64-pc-windows-msvc -Wa,-defsym,msvc_tls=1 -c tools/pe-static-oracle/static-tls.s -o "$RUN/tls-msvc.obj"
"$RUN/oracle.exe" "$RUN/tls-msvc.obj" "$RUN/tls-msvc.exe"
execute "$RUN/tls-msvc.exe"
tls_shape() {
    llvm-readobj --coff-tls-directory "$1" |
        awk '/SizeOfZeroFill:|IMAGE_SCN_ALIGN|AddressOfCallBacks: 0x0$/ { $1 = $1; print }'
}
if command -v lld-link >/dev/null 2>&1; then
    lld-link -nologo -entry:_tl_start -subsystem:console -nodefaultlib -dynamicbase:no \
        -force:unresolved "$RUN/tls-msvc.obj" "-out:$RUN/tls-msvc-lld.exe" \
        > "$RUN/tls-msvc-lld.log" 2>&1 || { cat "$RUN/tls-msvc-lld.log" >&2; exit 1; }
    tls_shape "$RUN/tls-msvc.exe" > "$RUN/tls-msvc.shape"
    tls_shape "$RUN/tls-msvc-lld.exe" > "$RUN/tls-msvc-lld.shape"
    diff -u "$RUN/tls-msvc-lld.shape" "$RUN/tls-msvc.shape"
    grep -F IMAGE_SCN_ALIGN_16BYTES "$RUN/tls-msvc.shape" >/dev/null
elif [ "$windows" = 1 ]; then
    echo 'Windows PE TLS verification requires lld-link.' >&2
    exit 127
fi

# Dynamic-base builds of both conventions: the loader rebases every TLS
# directory VA and callback row through `.reloc`.
for tls in tls tls-msvc; do
    "$RUN/oracle.exe" --dynamic "$RUN/$tls.obj" "$RUN/$tls-dynamic.exe"
    llvm-readobj --file-headers --coff-basereloc "$RUN/$tls-dynamic.exe" > "$RUN/$tls-dynamic.txt"
    grep -F IMAGE_DLL_CHARACTERISTICS_DYNAMIC_BASE "$RUN/$tls-dynamic.txt" >/dev/null
    grep -F 'Type: DIR64' "$RUN/$tls-dynamic.txt" >/dev/null
    execute "$RUN/$tls-dynamic.exe"
done

# Only the entry reference extracts the TLS member. Its prevailing callback
# slot must keep the separately discardable callback code alive. The other
# member contains a callback slot too, but has no live archive demand.
cat > "$RUN/tls-start.s" <<'ASM'
.text
.globl _tl_start
_tl_start: jmp tls_entry
noop: retq
.section .CRT$XLC,"dr",discard,competing_slot
.globl competing_slot
competing_slot: .quad noop
ASM
cat > "$RUN/unused-member.s" <<'ASM'
.section .CRT$XLC,"dr",discard,unused_slot
.globl unused_slot
unused_slot:
    .quad missing_callback
ASM
clang --target=x86_64-pc-windows-msvc -c "$RUN/unused-member.s" -o "$RUN/unused-member.obj"
clang --target=x86_64-pc-windows-msvc -c "$RUN/tls-start.s" -o "$RUN/tls-start.obj"
clang --target=x86_64-pc-windows-msvc -Wa,-defsym,archive_tls=1 \
    -c tools/pe-static-oracle/static-tls.s -o "$RUN/tls-archive-member.obj"
archive_prefix=
if ! write_coff_archive "$archive_prefix" "$RUN" tls.lib tls-archive-member.obj unused-member.obj; then
    found=0
    for suite in /usr/lib/llvm-*/bin; do
        if [ -d "$suite" ] && write_coff_archive "$suite/" "$RUN" tls.lib tls-archive-member.obj unused-member.obj; then
            archive_prefix="$suite/"
            found=1
            break
        fi
    done
    if [ "$found" = 0 ]; then
        echo 'Win64 PE verification requires an LLVM archiver that writes a COFF second linker member.' >&2
        exit 1
    fi
fi
"$RUN/oracle.exe" --archive-padding "$RUN/tls.lib"
"$RUN/oracle.exe" "$RUN/tls-start.obj" "$RUN/tls-archive.exe" "$RUN/tls.lib"
llvm-readobj --coff-tls-directory --sections "$RUN/tls-archive.exe" > "$RUN/tls-archive.txt"
grep -E 'AddressOfCallBacks: 0x[1-9a-fA-F]' "$RUN/tls-archive.txt" >/dev/null
# Three prevailing slots and the terminator occupy exactly 32 bytes.
awk '/Name: \.CRT / { crt=1; next } crt && /VirtualSize:/ { ok=($2=="0x20"); crt=0 } END { exit !ok }' "$RUN/tls-archive.txt"
execute "$RUN/tls-archive.exe"

# Both SDK members come from the same kernel32 import library. Only the
# exclusive lock is used, once through its thunk and once through the IAT.
llvm-ar rcs "$RUN/imports.lib" src/tests/fixtures/coff_import_amd64/sdk-acquire-exclusive.bin \
    src/tests/fixtures/coff_import_amd64/sdk-acquire-shared.bin
cat > "$RUN/imports.s" <<'ASM'
.bss
.p2align 3
lock1: .space 8
lock2: .space 8
.ifdef common_import
.comm AcquireSRWLockExclusive,8
.endif
.text
.globl _tl_start
.seh_proc _tl_start
_tl_start:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    leaq lock1(%rip), %rcx
    call *__imp_AcquireSRWLockExclusive(%rip)
    leaq lock2(%rip), %rcx
    call AcquireSRWLockExclusive
    movl $42, %ecx
    call ExitProcess
    int3
.seh_endproc
ASM
clang --target=x86_64-pc-windows-msvc -c "$RUN/imports.s" -o "$RUN/imports.obj"
"$RUN/oracle.exe" "$RUN/imports.obj" "$RUN/imports.exe" "$RUN/imports.lib"
llvm-readobj --coff-imports "$RUN/imports.exe" > "$RUN/imports.txt"
[ "$(grep -c 'Symbol: AcquireSRWLockExclusive' "$RUN/imports.txt")" = 1 ]
if grep -F 'Symbol: AcquireSRWLockShared' "$RUN/imports.txt"; then exit 1; fi
execute "$RUN/imports.exe"

# Visit the direct call while its symbol is still common. Extracting the
# IAT for the independent call must activate the replacement import thunk.
clang --target=x86_64-pc-windows-msvc -Wa,-defsym,common_import=1 -c "$RUN/imports.s" -o "$RUN/import-replace.obj"
"$RUN/oracle.exe" "$RUN/import-replace.obj" "$RUN/import-replace.exe" "$RUN/imports.lib"
execute "$RUN/import-replace.exe"

# One archive member supplies a required function, a larger common, and
# competing code. Check which unwind rows survived archive extraction.
clang --target=x86_64-pc-windows-msvc -c tools/pe-static-oracle/comdat.S -o "$RUN/root.obj"
clang --target=x86_64-pc-windows-msvc -DARCHIVE_MEMBER -c tools/pe-static-oracle/comdat.S -o "$RUN/member.obj"
llvm-ar rcsD "$RUN/comdat.lib" "$RUN/member.obj"
"$RUN/oracle.exe" "$RUN/root.obj" "$RUN/comdat.exe" "$RUN/comdat.lib"
llvm-readobj --unwind "$RUN/comdat.exe" > "$RUN/comdat.txt"
[ "$(grep -c 'RuntimeFunction {' "$RUN/comdat.txt")" = 2 ]
grep -F 'ALLOC_SMALL size=8' "$RUN/comdat.txt" >/dev/null
grep -F 'ALLOC_SMALL size=40' "$RUN/comdat.txt" >/dev/null
execute "$RUN/comdat.exe"

clang --target=x86_64-pc-windows-msvc -DCODEVIEW -c tools/pe-static-oracle/comdat.S -o "$RUN/cv-root.obj"
clang --target=x86_64-pc-windows-msvc -DCODEVIEW -DARCHIVE_MEMBER -c tools/pe-static-oracle/comdat.S -o "$RUN/cv-member.obj"
cat > "$RUN/cv-unselected.s" <<'ASM'
.text
.globl unselected_cv
unselected_cv: retq
.section .debug$S,"dr"
.long 0
ASM
clang --target=x86_64-pc-windows-msvc -c "$RUN/cv-unselected.s" -o "$RUN/cv-unselected.obj"
write_coff_archive "$archive_prefix" "$RUN" cv-comdat.lib cv-member.obj cv-unselected.obj
scripts/verify-pe-codeview-lines.sh "$TL" "$ROOT/$RUN"
scripts/verify-pe-z7-debug.sh "$TL" "$ROOT/$RUN" "$archive_prefix"
scripts/verify-coff-resolution-policy.sh "$ROOT/$RUN"

# Edges are visited in reverse relocation order. The load first selects a
# common. The independent call then extracts its strong COMDAT replacement,
# whose pointer requires a further library member.
cat > "$RUN/replace-root.s" <<'ASM'
.comm slot,8
.text
.globl _tl_start
_tl_start:
    subq $40, %rsp
    call pull
    movq slot(%rip), %rcx
    movl (%rcx), %eax
    addq $40, %rsp
    retq
ASM
cat > "$RUN/replace-member.s" <<'ASM'
.text
.globl pull
pull: retq
.section .rdata$slot,"dr",discard,slot
.globl slot
slot: .quad payload
ASM
printf '%s\n' '.data' '.globl payload' 'payload: .long 42' > "$RUN/payload.s"
for part in replace-root replace-member payload; do
    clang --target=x86_64-pc-windows-msvc -c "$RUN/$part.s" -o "$RUN/$part.obj"
done
llvm-ar rcsD "$RUN/replace.lib" "$RUN/replace-member.obj" "$RUN/payload.obj" "$RUN/unused-member.obj"
"$RUN/oracle.exe" "$RUN/replace-root.obj" "$RUN/replace.exe" "$RUN/replace.lib"
execute "$RUN/replace.exe"

# Feed an unsorted runtime-function table with an ordinary section symbol
# relocation. The linked rows must satisfy both the final verifier and LLVM.
cat > "$RUN/reverse.s" <<'ASM'
.text
.globl _tl_start
_tl_start:
    movl $42, %eax
    retq
first_end:
second:
    retq
second_end:
.section .xdata,"dr"
.p2align 2
leaf:
    .byte 1,0,0,0
.section .pdata,"dr"
second_row:
    .rva second, second_end, leaf
    .rva _tl_start, first_end, leaf
ASM
clang --target=x86_64-pc-windows-msvc -c "$RUN/reverse.s" -o "$RUN/reverse.obj"
"$RUN/oracle.exe" "$RUN/reverse.obj" "$RUN/sorted.exe"
llvm-readobj --unwind "$RUN/sorted.exe" > "$RUN/sorted.txt"
[ "$(grep -c 'RuntimeFunction {' "$RUN/sorted.txt")" = 2 ]
execute "$RUN/sorted.exe"

cp "$RUN/reverse.s" "$RUN/row-pointer.s"
printf '%s\n' '.data' '.quad second_row' >> "$RUN/row-pointer.s"
clang --target=x86_64-pc-windows-msvc -c "$RUN/row-pointer.s" -o "$RUN/row-pointer.obj"
if "$RUN/oracle.exe" "$RUN/row-pointer.obj" "$RUN/again.exe" 2>"$RUN/row-pointer.log"; then exit 1; fi
grep -F 'address relocation into sorted .pdata' "$RUN/row-pointer.log" >/dev/null

# Windows walks (RtlCaptureStackBackTrace) and dispatches an exception
# (ud2 caught by an EHANDLER frame, also inside a TLS callback) through the
# image's exception directory: framed and saved-register frames, a chained
# record, and a clang-cl /O2 /GS C frame. It also dispatches single-step
# traps from inside an epilog and unwinds epilog addresses with
# RtlVirtualUnwind, which kernel32.lib supplies. The decoded unwind records
# match lld-link's for the same inputs. C sources are written here.
cat > "$RUN/unwind-c.c" <<'C'
typedef int (*step)(char *);
int c_frame(step next) {
    char buf[64];
    for (int i = 0; i < 64; i++) buf[i] = (char)i;
    int r = next(buf);
    return r + buf[63] - 63;
}
C
clang --target=x86_64-pc-windows-msvc -c tools/pe-static-oracle/unwind.s -o "$RUN/unwind.obj"
clang-cl --target=x86_64-pc-windows-msvc -nologo -c -O2 -GS -Zl "$RUN/unwind-c.c" "-Fo$RUN/unwind-c.obj"
llvm-ar rcsD "$RUN/unwind-c.lib" "$RUN/unwind-c.obj"
printf 'LIBRARY kernel32.dll\nEXPORTS\nRtlLookupFunctionEntry\nRtlVirtualUnwind\n' > "$RUN/unwind-kernel32.def"
llvm-lib -nologo -machine:x64 "-def:$RUN/unwind-kernel32.def" "-out:$RUN/unwind-kernel32.lib"
"$RUN/oracle.exe" "$RUN/unwind.obj" "$RUN/unwind.exe" "$RUN/unwind-c.lib" "$RUN/unwind-kernel32.lib"
lld-link -nologo -entry:_tl_start -subsystem:console -nodefaultlib -dynamicbase:no -force:unresolved \
    "$RUN/unwind.obj" "$RUN/unwind-c.lib" "$RUN/unwind-kernel32.lib" "-out:$RUN/unwind-lld.exe" > "$RUN/unwind-lld.log" 2>&1 ||
    { cat "$RUN/unwind-lld.log" >&2; exit 1; }
unwind_records() {
    llvm-readobj --unwind "$1" | tr -d '\r' | grep -vE 'Address|Handler:|^File:|^Format:|^Arch:'
}
unwind_records "$RUN/unwind.exe" > "$RUN/unwind.records"
unwind_records "$RUN/unwind-lld.exe" > "$RUN/unwind-lld.records"
diff -u "$RUN/unwind-lld.records" "$RUN/unwind.records"
[ "$(grep -c 'RuntimeFunction {' "$RUN/unwind.records")" = 10 ]
grep -F 'Chained {' "$RUN/unwind.records" >/dev/null
grep -F 'ExceptionHandler (0x1)' "$RUN/unwind.records" >/dev/null
execute "$RUN/unwind.exe"
cmp "$RUN/main.exe" "$RUN/again.exe"

# Windows resources merge with no resource compiler, converter or manifest
# tool in the link. llvm-rc compiles the `.res` inputs; the fixture object
# carries its own `.rsrc$01`/`.rsrc$02` tree; the linker adds its default
# manifest. The merged directory decodes like lld-link's for the same
# resources (lld-link takes the tree from `tree.res`, as it merges no object
# tree with `.res` files, and the manifest from `manifest.res`). Moving the
# tree to a `.res` file, reordering the inputs, or supplying the default
# manifest as an input resource instead leaves the image byte-identical; that
# last image is the drift check for `pe_manifest_res`, the copy every hand
# link of compiler output passes. A
# duplicate Type/Name/Language, the default manifest included, names every
# source. On Windows every resource is found through FindResourceExW with its
# exact bytes, and GetACP() is 65001 under the default manifest and not under
# a supplied one without the UTF-8 code page.
RES="$RUN/resources"
mkdir "$RES"
pe_resource_inputs "$RES"
(cd "$RES" &&
    clang --target=x86_64-pc-windows-msvc -c "$ROOT/tools/pe-static-oracle/resources.s" -o tree.obj &&
    clang --target=x86_64-pc-windows-msvc -Wa,-defsym,no_tree=1 -c "$ROOT/tools/pe-static-oracle/resources.s" -o notree.obj &&
    clang --target=x86_64-pc-windows-msvc -Wa,-defsym,ansi=1 -c "$ROOT/tools/pe-static-oracle/resources.s" -o ansi.obj)
printf 'LIBRARY kernel32.dll\nEXPORTS\nExitProcess\nFindResourceExW\nGetACP\nLoadResource\nLockResource\nSizeofResource\n' \
    > "$RES/kernel32.def"
llvm-lib -nologo -machine:x64 "-def:$RES/kernel32.def" "-out:$RES/kernel32.lib"
"$RUN/oracle.exe" "$RES/tree.obj" "$RES/tree.exe" "$RES/app.res" "$RES/kernel32.lib"
"$RUN/oracle.exe" "$RES/notree.obj" "$RES/split.exe" "$RES/app.res" "$RES/tree.res" "$RES/kernel32.lib"
"$RUN/oracle.exe" "$RES/notree.obj" "$RES/reversed.exe" "$RES/tree.res" "$RES/app.res" "$RES/kernel32.lib"
"$RUN/oracle.exe" --no-manifest "$RES/tree.obj" "$RES/input.exe" "$RES/manifest.res" "$RES/app.res" "$RES/kernel32.lib"
for same in split reversed input; do
    cmp "$RES/tree.exe" "$RES/$same.exe"
done
lld-link -nologo -entry:_tl_start -subsystem:console -nodefaultlib -dynamicbase:no -manifest:no "$RES/notree.obj" \
    "$RES/app.res" "$RES/tree.res" "$RES/manifest.res" "$RES/kernel32.lib" "-out:$RES/lld.exe" > "$RES/lld.log" 2>&1 ||
    { cat "$RES/lld.log" >&2; exit 1; }
resource_tree() {
    llvm-readobj --coff-resources "$1" | tr -d '\r' | grep -vE '^File:|Base Table Address:|DataRVA:'
}
resource_tree "$RES/tree.exe" > "$RES/tree.txt"
resource_tree "$RES/lld.exe" > "$RES/lld.txt"
diff -u "$RES/lld.txt" "$RES/tree.txt"
grep -F 'Total Number of Resources: 11' "$RES/tree.txt" >/dev/null
rejected_link() {
    log=$1
    shift
    if "$RUN/oracle.exe" "$@" 2> "$RES/$log.log"; then
        echo "resource link $log succeeded" >&2
        exit 1
    fi
}
rejected_link twice "$RES/tree.obj" "$RES/twice.exe" "$RES/tree.res" "$RES/kernel32.lib"
rejected_link manifest-twice "$RES/tree.obj" "$RES/manifests.exe" "$RES/manifest.res" "$RES/kernel32.lib"
printf '<?xml version="1.0"?><!DOCTYPE assembly SYSTEM "x.dtd"><assembly/>' > "$RES/dtd.xml"
rejected_link dtd --manifest "$RES/dtd.xml" "$RES/tree.obj" "$RES/dtd.exe" "$RES/kernel32.lib"
expect_log() {
    grep -F "$2" "$RES/$1.log" >/dev/null || { cat "$RES/$1.log" >&2; exit 1; }
}
expect_log twice 'duplicate resource "ASM"/5/1033 in tree.res: ".res" at +0x20; primary object: ".rsrc$01" at +0x'
expect_log manifest-twice \
    'duplicate resource 24/1/1033 in manifest.res: ".res" at +0x20; default manifest: ".res" at +0x20'
expect_log dtd 'dtd.xml": supplied manifest declares a document type or entity'
"$RUN/oracle.exe" --manifest "$RES/ansi.xml" "$RES/ansi.obj" "$RES/ansi.exe" "$RES/app.res" "$RES/kernel32.lib"
execute "$RES/tree.exe"
execute "$RES/ansi.exe"

# Discarded CodeView relocations cannot pull in another definition. A live
# reference into that metadata or a corrupt debug section extent must fail.
cp "$RUN/reverse.s" "$RUN/codeview.s"
cat >> "$RUN/codeview.s" <<'ASM'
.section .debug$S,"dr"
cv_info:
    .long 4
    .secrel32 debug_only_symbol
ASM
clang --target=x86_64-pc-windows-msvc -c "$RUN/codeview.s" -o "$RUN/codeview.obj"
"$RUN/oracle.exe" "$RUN/codeview.obj" "$RUN/codeview.exe"
cmp "$RUN/sorted.exe" "$RUN/codeview.exe"

# The first spelling of the short name is in the COFF section header.
header=$(LC_ALL=C grep -aobF '.debug$S' "$RUN/codeview.obj" | head -1 | cut -d: -f1)
test -n "$header"
cp "$RUN/codeview.obj" "$RUN/bad-debug.obj"
printf '\377\377\377\377' | dd of="$RUN/bad-debug.obj" bs=1 seek=$((header + 20)) conv=notrunc 2>/dev/null
if "$RUN/oracle.exe" "$RUN/bad-debug.obj" "$RUN/codeview.exe" 2>"$RUN/bad-debug.log"; then exit 1; fi
grep -F 'unsupported COFF section or invalid extent' "$RUN/bad-debug.log" >/dev/null

printf '%s\n' '.data' '.quad cv_info' >> "$RUN/codeview.s"
clang --target=x86_64-pc-windows-msvc -c "$RUN/codeview.s" -o "$RUN/live-debug.obj"
if "$RUN/oracle.exe" "$RUN/live-debug.obj" "$RUN/codeview.exe" 2>"$RUN/live-debug.log"; then exit 1; fi
grep -F 'reference to discarded COFF section' "$RUN/live-debug.log" >/dev/null

# ADDR32 cannot encode a process VA above 4 GiB. Preserve the destination
# when an otherwise valid input fails its checked relocation.
cp "$RUN/reverse.s" "$RUN/overflow.s"
printf '%s\n' '.data' '.long _tl_start' >> "$RUN/overflow.s"
clang --target=x86_64-pc-windows-msvc -c "$RUN/overflow.s" -o "$RUN/overflow.obj"
if "$RUN/oracle.exe" "$RUN/overflow.obj" "$RUN/again.exe" 2>"$RUN/overflow.log"; then exit 1; fi
grep -F 'AMD64 relocation overflow' "$RUN/overflow.log" >/dev/null
cmp "$RUN/main.exe" "$RUN/again.exe"

# The resolver's file and socket checks must link through the kernel32 profile.
cat > "$RUN/resolver-handles.tl" <<'SRC'
(unsafe
  (extern (open-file
    [name : (Ptr u16)] [access : u32] [share : u32] [security : i64]
    [disposition : u32] [attributes : u32] [template : i64]) : i64 (:symbol "CreateFileW")))
(unsafe
  (extern (file-type [handle : i64]) : u32 (:symbol "GetFileType")))
(unsafe
  (extern (handle-information [handle : i64] [flags : (MutPtr u32)]) : i32 (:symbol "GetHandleInformation")))
(unsafe
  (extern (close-handle [handle : i64]) : i32 (:symbol "CloseHandle")))

(define (main) : i64
  (let
    [nul : (Array u16 4) (array (cast 78 : u16) (cast 85 : u16) (cast 76 : u16) (cast 0 : u16))]
    [flags : u32 0]
    (unsafe
      (let
        [handle : i64 (open-file (ptr-cast (ptr-addr-of nul) : (Ptr u16)) 0 3 0 3 0 0)]
        (when (= handle -1) (return 1))
        (let
          [kind : u32 (file-type handle)]
          [checked : i32 (handle-information handle (ptr-addr-of flags))]
          [closed : i32 (close-handle handle)]
          (if (and (= kind 2) (!= checked 0) (!= closed 0)) 42 1))))))
SRC
build resolver-handles "$RUN/resolver-handles.tl" --no-prebuilt-stdlib -o "$RUN/resolver-handles.exe"
llvm-readobj --coff-imports "$RUN/resolver-handles.exe" > "$RUN/resolver-handles.imports"
for symbol in CreateFileW GetFileType GetHandleInformation; do
    awk -v symbol="$symbol" '
        $1 == "Name:" { dll = tolower($2); sub(/\r$/, "", dll) }
        $1 == "Symbol:" && $2 == symbol && dll == "kernel32.dll" { found = 1 }
        END { exit !found }
    ' "$RUN/resolver-handles.imports" || { echo "Missing kernel32 import $symbol" >&2; exit 1; }
done
execute "$RUN/resolver-handles.exe"

# Exercise each unsupported neighbor separately so an earlier unresolved
# symbol cannot hide a new static import.
for symbol in GetSystemDirectoryA GetFileSize GetFileTypeEx ReadFileEx GetAdaptersAddresses; do
    cat > "$RUN/neighbor.tl" <<SRC
(extern (neighbor) : i64 (:symbol "$symbol"))
(define (main) : i64 (neighbor))
SRC
    if PATH="$ROOT/$RUN/no-tools" TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe "$TL" build \
        "$RUN/neighbor.tl" --target windows-x86_64 --no-prebuilt-stdlib --message-format json \
        -o "$RUN/neighbor.exe" > "$RUN/neighbor.events" 2>&1; then
        echo "Unexpected built-in resolver import: $symbol" >&2
        exit 1
    fi
    grep -F "\"external_reason\":\"unresolved external: $symbol\"" "$RUN/neighbor.events" >/dev/null ||
        { cat "$RUN/neighbor.events" >&2; exit 1; }
    test ! -e "$RUN/neighbor.exe"
done

# A failed public link must preserve the last published bytes.
cat > "$RUN/missing.tl" <<'SRC'
(extern (missing-native) : i64 (:symbol "intentionally_missing_pe_symbol"))
(define (main) : i64 (missing-native))
SRC
if TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe "$TL" build "$RUN/missing.tl" --target windows-x86_64 \
    --no-prebuilt-stdlib --message-format json -o "$RUN/main.exe" > "$RUN/failure" 2>&1; then exit 1; fi
grep -F '"external_reason":"unresolved external: intentionally_missing_pe_symbol"' "$RUN/failure" >/dev/null
# The unresolved import selects the host linker; the denied one cannot start.
grep -F 'error[E0805]: cannot start the host linker for target windows-x86_64' "$RUN/failure" >/dev/null
cmp "$RUN/main.exe" "$RUN/again.exe"
# The second generation must retain a working public build command.
if [ "$windows" = 1 ]; then
    TL="$ROOT/$RUN/gen2.exe"
    build from-gen2 "$RUN/hydrated.tl" --sysroot "$sysroot" -o "$RUN/from-gen2.exe"
    execute "$RUN/from-gen2.exe"
fi
echo 'Static PE build, archive selection, import, unwind, TLS and publication checks passed.'
