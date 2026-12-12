#!/usr/bin/env sh
set -eu

# verify-native-link-windows.sh - Windows native link and archive smoke for
# compiler-owned MSVC tool discovery and LLVM fallbacks.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

HOST_OS=linux
case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    Linux*) HOST_OS=linux ;;
    *)
        echo "windows native link smoke is unsupported on this host: $(uname -s)" >&2
        exit 1
        ;;
esac

if [ "$HOST_OS" != windows ]; then
    echo "windows native link smoke is Windows-only"
    exit 0
fi

COMPILER=${TYPELISP_BIN:-}
if [ -z "$COMPILER" ]; then
    echo "windows native link smoke requires TYPELISP_BIN" >&2
    exit 1
fi
if [ ! -x "$COMPILER" ]; then
    echo "typelisp compiler is not executable: $COMPILER" >&2
    exit 1
fi

. "$ROOT/scripts/lib-native-link.sh"

resolve_lld_link_command() {
    if command -v lld-link >/dev/null 2>&1; then
        printf '%s\n' "lld-link"
        return 0
    fi
    if command -v lld-link.exe >/dev/null 2>&1; then
        printf '%s\n' "lld-link.exe"
        return 0
    fi

    return 1
}

assert_empty() {
    file=$1
    [ ! -s "$file" ] || {
        echo "expected empty file: $file" >&2
        sed 's/^/  /' "$file" >&2 || true
        exit 1
    }
}

assert_contains() {
    file=$1
    needle=$2
    if ! grep -qF "$needle" "$file"; then
        echo "expected '$needle' in $file" >&2
        sed 's/^/  /' "$file" >&2 || true
        exit 1
    fi
}

run_windows_link_smoke() {
    SMOKE_NAME=$1
    FORCED_LINK=$2

    if [ -n "$FORCED_LINK" ]; then
        TYPELISP_WINDOWS_LINK=$FORCED_LINK
        export TYPELISP_WINDOWS_LINK
        echo "[windows-native-link:$SMOKE_NAME] linker override=$TYPELISP_WINDOWS_LINK"
    else
        unset TYPELISP_WINDOWS_LINK LIB INCLUDE WindowsSdkDir WindowsSDKVersion VCToolsInstallDir VCToolsVersion
        echo "[windows-native-link:$SMOKE_NAME] linker=compiler auto-discovery"
    fi

    WORKDIR="$ROOT/target/native-link-windows-$SMOKE_NAME"
    rm -rf "$WORKDIR"
    mkdir -p "$WORKDIR"

    SRC="$WORKDIR/tiny.tl"
    BIN="$WORKDIR/tiny.exe"
    BIN_DISPLAY=$BIN
    if command -v cygpath >/dev/null 2>&1; then
        BIN_DISPLAY=$(cygpath -m "$BIN")
    fi

    cat > "$SRC" <<'EOF'
(extern (unused-direct [value : i64]) : i64
  (:symbol "typelisp_unused_direct"))
(extern unused-data (:symbol "typelisp_unused_data") : i64)
(extern unused-fnptr (:symbol "typelisp_unused_fnptr") : (CFunc non-null (-> i64 i64)))
(define (main) : i64
  42)
EOF
echo "[windows-native-link] build --direct"
if ! "$COMPILER" build \
    --direct "$SRC" --target windows-x86_64 -o "$BIN" --stdlib-root "$ROOT/stdlib" \
    > "$WORKDIR/build.stdout" 2> "$WORKDIR/build.stderr"; then
    sed 's/^/  /' "$WORKDIR/build.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build.stderr" >&2 || true
    fail "selfhost build --direct failed"
fi
assert_contains "$WORKDIR/build.stdout" "Built $BIN_DISPLAY"
assert_empty "$WORKDIR/build.stderr"
[ -x "$BIN" ] || fail "selfhost build did not write executable $BIN"

set +e
"$BIN" > "$WORKDIR/built.stdout" 2> "$WORKDIR/built.stderr"
built_status=$?
set -e
if [ "$built_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/built.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/built.stderr" >&2 || true
    fail "built executable expected exit 42, got $built_status"
fi
assert_empty "$WORKDIR/built.stdout"
assert_empty "$WORKDIR/built.stderr"

echo "[windows-native-link] run --direct"
set +e
"$COMPILER" run \
    --direct "$SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    > "$WORKDIR/run.stdout" 2> "$WORKDIR/run.stderr"
run_status=$?
set -e
if [ "$run_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/run.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/run.stderr" >&2 || true
    fail "selfhost run --direct expected exit 42, got $run_status"
fi
assert_empty "$WORKDIR/run.stdout"
assert_empty "$WORKDIR/run.stderr"

NOASM_BIN="$WORKDIR/tiny-direct-object.exe"
NOASM_BIN_DISPLAY=$NOASM_BIN
if command -v cygpath >/dev/null 2>&1; then
    NOASM_BIN_DISPLAY=$(cygpath -m "$NOASM_BIN")
fi

echo "[windows-native-link] build --direct with the internal COFF assembler"
# Compile the runtime from source in this lane.
set +e
TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_external_assembler__.exe \
    "$COMPILER" build \
    --direct "$SRC" --target windows-x86_64 -o "$NOASM_BIN" \
    --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
    > "$WORKDIR/build-direct-object.stdout" 2> "$WORKDIR/build-direct-object.stderr"
noasm_build_status=$?
set -e
if [ "$noasm_build_status" -ne 0 ]; then
    sed 's/^/  /' "$WORKDIR/build-direct-object.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-direct-object.stderr" >&2 || true
    fail "selfhost build --direct direct-object without assembler failed"
fi
assert_contains "$WORKDIR/build-direct-object.stdout" "Built $NOASM_BIN_DISPLAY"
assert_empty "$WORKDIR/build-direct-object.stderr"
[ -x "$NOASM_BIN" ] || fail "direct-object build did not write executable $NOASM_BIN"

set +e
"$NOASM_BIN" > "$WORKDIR/built-direct-object.stdout" 2> "$WORKDIR/built-direct-object.stderr"
noasm_built_status=$?
set -e
if [ "$noasm_built_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/built-direct-object.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/built-direct-object.stderr" >&2 || true
    fail "direct-object executable expected exit 42, got $noasm_built_status"
fi
assert_empty "$WORKDIR/built-direct-object.stdout"
assert_empty "$WORKDIR/built-direct-object.stderr"

FALLBACK_SOURCE="$WORKDIR/semantic-fallback.tl"
FALLBACK_SOURCE_BIN="$WORKDIR/semantic-fallback.exe"
cat > "$FALLBACK_SOURCE" <<'EOF'
(import stdlib.io)
(define (main) : i64
  (if (= (io.arg-count) 1) 42 1))
EOF

echo "[windows-native-link] build source with aggregate globals"
if ! TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_assembler__.exe \
    "$COMPILER" build --direct "$FALLBACK_SOURCE" --target windows-x86_64 \
    -o "$FALLBACK_SOURCE_BIN" --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
    > "$WORKDIR/build-source-fallback.stdout" \
    2> "$WORKDIR/build-source-fallback.stderr"; then
    sed 's/^/  /' "$WORKDIR/build-source-fallback.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-source-fallback.stderr" >&2 || true
    fail "Windows source build with the internal assembler failed"
fi
assert_empty "$WORKDIR/build-source-fallback.stderr"
set +e
"$FALLBACK_SOURCE_BIN" > "$WORKDIR/source-fallback.stdout" \
    2> "$WORKDIR/source-fallback.stderr"
fallback_source_run_status=$?
set -e
if [ "$fallback_source_run_status" -ne 42 ]; then
    fail "Windows source executable expected exit 42, got $fallback_source_run_status"
fi
assert_empty "$WORKDIR/source-fallback.stdout"
assert_empty "$WORKDIR/source-fallback.stderr"

PACKAGE_DIR="$WORKDIR/direct-object-package"
PACKAGE_OUTPUT_DIR="$PACKAGE_DIR/target/dev"
PACKAGE_BIN="$PACKAGE_OUTPUT_DIR/windows_direct_object_pkg.exe"
PACKAGE_BIN_DISPLAY=$PACKAGE_BIN
if command -v cygpath >/dev/null 2>&1; then
    PACKAGE_BIN_DISPLAY=$(cygpath -m "$PACKAGE_BIN")
fi
mkdir -p "$PACKAGE_DIR/src"
cat > "$PACKAGE_DIR/typelisp.pkg" <<'EOF'
(package
  (name "windows_direct_object_pkg")
  (version "0.1.0")
  (kind "bin")
  (entry "src/main.tl"))
EOF
cat > "$PACKAGE_DIR/src/main.tl" <<'EOF'
(define (main) : i64 42)
EOF

echo "[windows-native-link] package bin direct-object without assembler"
set +e
TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_package_assembler_fallback__.exe \
    "$COMPILER" build --manifest-path "$PACKAGE_DIR/typelisp.pkg" \
    --target windows-x86_64 --opt-level 0 --stdlib-root "$ROOT/stdlib" \
    --no-prebuilt-stdlib \
    > "$WORKDIR/build-package-direct-object.stdout" \
    2> "$WORKDIR/build-package-direct-object.stderr"
package_build_status=$?
set -e
if [ "$package_build_status" -ne 0 ]; then
    sed 's/^/  /' "$WORKDIR/build-package-direct-object.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-package-direct-object.stderr" >&2 || true
    fail "package direct-object build without assembler failed"
fi
assert_empty "$WORKDIR/build-package-direct-object.stderr"
assert_contains "$WORKDIR/build-package-direct-object.stdout" "Built $PACKAGE_BIN_DISPLAY"
[ -s "$PACKAGE_OUTPUT_DIR/windows_direct_object_pkg.s" ] || \
    fail "package direct-object build did not preserve its assembly side artifact"
[ -s "$PACKAGE_OUTPUT_DIR/windows_direct_object_pkg.obj" ] || \
    fail "package direct-object build did not preserve its object side artifact"
[ ! -e "$PACKAGE_OUTPUT_DIR/windows_direct_object_pkg.tlci" ] || \
    fail "package direct-object build wrote an unexpected tlci artifact"
[ -x "$PACKAGE_BIN" ] || fail "package direct-object build did not write $PACKAGE_BIN"
"$COMPILER" assemble \
    "$PACKAGE_OUTPUT_DIR/windows_direct_object_pkg.s" \
    -o "$WORKDIR/windows_direct_object_pkg-side.obj" --target windows-x86_64
cmp "$PACKAGE_OUTPUT_DIR/windows_direct_object_pkg.obj" "$WORKDIR/windows_direct_object_pkg-side.obj" || \
    fail "package COFF object differs from replay of its assembly"
set +e
"$PACKAGE_BIN" > "$WORKDIR/package-direct-object.stdout" \
    2> "$WORKDIR/package-direct-object.stderr"
package_run_status=$?
set -e
if [ "$package_run_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/package-direct-object.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/package-direct-object.stderr" >&2 || true
    fail "package direct-object executable expected exit 42, got $package_run_status"
fi
assert_empty "$WORKDIR/package-direct-object.stdout"
assert_empty "$WORKDIR/package-direct-object.stderr"

FALLBACK_PACKAGE_DIR="$WORKDIR/semantic-fallback-package"
FALLBACK_PACKAGE_BIN="$FALLBACK_PACKAGE_DIR/target/dev/windows_semantic_fallback_pkg.exe"
mkdir -p "$FALLBACK_PACKAGE_DIR/src"
cat > "$FALLBACK_PACKAGE_DIR/typelisp.pkg" <<'EOF'
(package
  (name "windows_semantic_fallback_pkg")
  (version "0.1.0")
  (kind "bin")
  (entry "src/main.tl"))
EOF
cat > "$FALLBACK_PACKAGE_DIR/src/main.tl" <<'EOF'
(import stdlib.io)
(define (main) : i64
  (if (= (io.arg-count) 1) 42 1))
EOF

echo "[windows-native-link] package build with aggregate globals"
if ! TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_assembler__.exe "$COMPILER" build --manifest-path "$FALLBACK_PACKAGE_DIR/typelisp.pkg" \
    --target windows-x86_64 --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
    > "$WORKDIR/build-package-fallback.stdout" \
    2> "$WORKDIR/build-package-fallback.stderr"; then
    sed 's/^/  /' "$WORKDIR/build-package-fallback.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-package-fallback.stderr" >&2 || true
    fail "package build with the internal assembler failed"
fi
assert_empty "$WORKDIR/build-package-fallback.stderr"
[ -x "$FALLBACK_PACKAGE_BIN" ] || \
    fail "package build did not write $FALLBACK_PACKAGE_BIN"
# The package keeps the final source and object. Reassembling that source
# must reproduce the package object, including its symbol and unwind tables.
FALLBACK_SIDE="$FALLBACK_PACKAGE_DIR/target/dev/windows_semantic_fallback_pkg"
"$COMPILER" assemble "$FALLBACK_SIDE.s" -o "$WORKDIR/fallback-reassembled.obj" --target windows-x86_64
cmp "$FALLBACK_SIDE.obj" "$WORKDIR/fallback-reassembled.obj" || fail "package object differs from final assembly"
set +e
"$FALLBACK_PACKAGE_BIN" > "$WORKDIR/package-fallback.stdout" \
    2> "$WORKDIR/package-fallback.stderr"
fallback_run_status=$?
set -e
if [ "$fallback_run_status" -ne 42 ]; then
    fail "package executable expected exit 42, got $fallback_run_status"
fi
assert_empty "$WORKDIR/package-fallback.stdout"
assert_empty "$WORKDIR/package-fallback.stderr"

echo "[windows-native-link] run --direct with the internal COFF assembler"
set +e
TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_external_assembler__.exe \
    "$COMPILER" run \
    --direct "$SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    --no-prebuilt-stdlib \
    > "$WORKDIR/run-direct-object.stdout" 2> "$WORKDIR/run-direct-object.stderr"
noasm_run_status=$?
set -e
if [ "$noasm_run_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/run-direct-object.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/run-direct-object.stderr" >&2 || true
    fail "selfhost run --direct direct-object without assembler expected exit 42, got $noasm_run_status"
fi
assert_empty "$WORKDIR/run-direct-object.stdout"
assert_empty "$WORKDIR/run-direct-object.stderr"

TEST_SRC="$WORKDIR/tiny-test.tl"
cat > "$TEST_SRC" <<'EOF'
(cfg test (test direct-object-smoke unit))
EOF

echo "[windows-native-link] test with aggregate globals"
if ! TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_assembler__.exe \
    "$COMPILER" test "$TEST_SRC" --target windows-x86_64 \
    --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
    > "$WORKDIR/test-fallback.stdout" 2> "$WORKDIR/test-fallback.stderr"; then
    sed 's/^/  /' "$WORKDIR/test-fallback.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/test-fallback.stderr" >&2 || true
    fail "selfhost test with the internal assembler failed"
fi
assert_empty "$WORKDIR/test-fallback.stdout"
assert_contains "$WORKDIR/test-fallback.stderr" "TypeLisp tests: 1 passed; 0 failed; 0 ignored; 0 slow-skipped; 1 total"

LINK_LIB_DIR="$WORKDIR/native-lib"
mkdir -p "$LINK_LIB_DIR"
cat > "$LINK_LIB_DIR/ffi_add7.s" <<'EOF'
    .text
    .globl ffi_add7
ffi_add7:
    movq %rcx, %rax
    addq $7, %rax
    retq

    .data
    .globl ffi_base_value
ffi_base_value:
    .quad 30

    .globl ffi_add7_ptr
ffi_add7_ptr:
    .quad ffi_add7
EOF
cat > "$WORKDIR/link-main.tl" <<'EOF'
(extern (ffi_add7 [x : i64]) : i64)
(define (main) : i64 (ffi_add7 35))
EOF
LINK_SRC="$WORKDIR/link-main.tl"
LINK_BIN="$WORKDIR/link-main.exe"
LINK_BIN_DISPLAY=$LINK_BIN
if command -v cygpath >/dev/null 2>&1; then
    LINK_BIN_DISPLAY=$(cygpath -m "$LINK_BIN")
fi

echo "[windows-native-link] create named link library"
LLVM_AR_PATH=$(resolve_llvm_ar || true)
if [ -z "$LLVM_AR_PATH" ]; then
    fail "missing deterministic COFF archiver: llvm-ar"
fi
"$COMPILER" assemble "$LINK_LIB_DIR/ffi_add7.s" \
    -o "$LINK_LIB_DIR/ffi_add7.obj" --target windows-x86_64
"$LLVM_AR_PATH" --format=coff rcsD \
    "$LINK_LIB_DIR/ffi_add7.lib" \
    "$LINK_LIB_DIR/ffi_add7.obj" \
    > "$WORKDIR/link-lib.stdout" 2> "$WORKDIR/link-lib.stderr"
assert_empty "$WORKDIR/link-lib.stderr"
cp "$LINK_LIB_DIR/ffi_add7.lib" "$WORKDIR/foreign-first.lib"

LINK_SEARCH=$(to_windows_path "$LINK_LIB_DIR")
LINK_SEARCH_METADATA=$(printf '%s' "$LINK_SEARCH" | sed 's/\\/\\\\/g; s/"/\\"/g')

# The internal PE linker takes a COFF native library found in a search path;
# a raw linker argument keeps these links on the selected host linker. The
# dash form passes through Git Bash unconverted.
echo "[windows-native-link] build --direct --link-lib"
if ! "$COMPILER" build \
    --direct "$LINK_SRC" --target windows-x86_64 -o "$LINK_BIN" \
    --link-arg -NOLOGO \
    --stdlib-root "$ROOT/stdlib" --link-search "$LINK_SEARCH" --link-lib ffi_add7 \
    > "$WORKDIR/build-link.stdout" 2> "$WORKDIR/build-link.stderr"; then
    sed 's/^/  /' "$WORKDIR/build-link.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-link.stderr" >&2 || true
    fail "selfhost build --direct --link-lib failed"
fi
assert_contains "$WORKDIR/build-link.stdout" "Built $LINK_BIN_DISPLAY"
assert_empty "$WORKDIR/build-link.stderr"
[ -x "$LINK_BIN" ] || fail "selfhost link-input build did not write executable $LINK_BIN"

set +e
"$LINK_BIN" > "$WORKDIR/built-link.stdout" 2> "$WORKDIR/built-link.stderr"
built_link_status=$?
set -e
if [ "$built_link_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/built-link.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/built-link.stderr" >&2 || true
    fail "linked executable expected exit 42, got $built_link_status"
fi
assert_empty "$WORKDIR/built-link.stdout"
assert_empty "$WORKDIR/built-link.stderr"

echo "[windows-native-link] run --direct --link-lib"
set +e
"$COMPILER" run \
    --direct "$LINK_SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    --link-arg -NOLOGO \
    --link-search "$LINK_SEARCH" --link-lib ffi_add7 \
    > "$WORKDIR/run-link.stdout" 2> "$WORKDIR/run-link.stderr"
run_link_status=$?
set -e
if [ "$run_link_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/run-link.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/run-link.stderr" >&2 || true
    fail "selfhost run --direct --link-lib expected exit 42, got $run_link_status"
fi
assert_empty "$WORKDIR/run-link.stdout"
assert_empty "$WORKDIR/run-link.stderr"

LINK_FNPTR_SRC="$WORKDIR/link-fnptr-main.tl"
cat > "$LINK_FNPTR_SRC" <<'EOF'
(extern base (:symbol "ffi_base_value") : i64)
(extern ffi_add7_ptr (:symbol "ffi_add7_ptr") : (CFunc non-null (-> i64 i64)))
(define (main) : i64 (+ base (ffi_add7_ptr 5)))
EOF
LINK_FNPTR_BIN="$WORKDIR/link-fnptr-main.exe"
LINK_FNPTR_BIN_DISPLAY=$LINK_FNPTR_BIN
if command -v cygpath >/dev/null 2>&1; then
    LINK_FNPTR_BIN_DISPLAY=$(cygpath -m "$LINK_FNPTR_BIN")
fi

echo "[windows-native-link] build --direct extern function pointer"
if ! "$COMPILER" build \
    --direct "$LINK_FNPTR_SRC" --target windows-x86_64 -o "$LINK_FNPTR_BIN" \
    --link-arg -NOLOGO \
    --stdlib-root "$ROOT/stdlib" --link-search "$LINK_SEARCH" --link-lib ffi_add7 \
    > "$WORKDIR/build-link-fnptr.stdout" 2> "$WORKDIR/build-link-fnptr.stderr"; then
    sed 's/^/  /' "$WORKDIR/build-link-fnptr.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-link-fnptr.stderr" >&2 || true
    fail "selfhost build --direct extern function pointer failed"
fi
assert_contains "$WORKDIR/build-link-fnptr.stdout" "Built $LINK_FNPTR_BIN_DISPLAY"
assert_empty "$WORKDIR/build-link-fnptr.stderr"
[ -x "$LINK_FNPTR_BIN" ] || fail "selfhost extern function-pointer build did not write executable $LINK_FNPTR_BIN"

set +e
"$LINK_FNPTR_BIN" > "$WORKDIR/built-link-fnptr.stdout" 2> "$WORKDIR/built-link-fnptr.stderr"
built_link_fnptr_status=$?
set -e
if [ "$built_link_fnptr_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/built-link-fnptr.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/built-link-fnptr.stderr" >&2 || true
    fail "extern function-pointer executable expected exit 42, got $built_link_fnptr_status"
fi
assert_empty "$WORKDIR/built-link-fnptr.stdout"
assert_empty "$WORKDIR/built-link-fnptr.stderr"

echo "[windows-native-link] run --direct extern function pointer"
set +e
"$COMPILER" run \
    --direct "$LINK_FNPTR_SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    --link-arg -NOLOGO \
    --link-search "$LINK_SEARCH" --link-lib ffi_add7 \
    > "$WORKDIR/run-link-fnptr.stdout" 2> "$WORKDIR/run-link-fnptr.stderr"
run_link_fnptr_status=$?
set -e
if [ "$run_link_fnptr_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/run-link-fnptr.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/run-link-fnptr.stderr" >&2 || true
    fail "selfhost run --direct extern function pointer expected exit 42, got $run_link_fnptr_status"
fi
assert_empty "$WORKDIR/run-link-fnptr.stdout"
assert_empty "$WORKDIR/run-link-fnptr.stderr"

LINK_METADATA_SRC="$WORKDIR/link-metadata-main.tl"
LINK_METADATA_MODULE="$WORKDIR/link-metadata-module.tl"
cat > "$LINK_METADATA_MODULE" <<EOF
(extern (ffi_add7 [x : i64]) : i64 (:link-search "$LINK_SEARCH_METADATA") (:link-lib "ffi_add7"))
EOF
cat > "$LINK_METADATA_SRC" <<'EOF'
(import link-metadata-module as linkmeta)
(define (main) : i64 (linkmeta.ffi_add7 35))
EOF
LINK_METADATA_BIN="$WORKDIR/link-metadata-main.exe"
LINK_METADATA_BIN_DISPLAY=$LINK_METADATA_BIN
if command -v cygpath >/dev/null 2>&1; then
    LINK_METADATA_BIN_DISPLAY=$(cygpath -m "$LINK_METADATA_BIN")
fi

echo "[windows-native-link] build --direct extern link metadata"
if ! "$COMPILER" build \
    --direct "$LINK_METADATA_SRC" --target windows-x86_64 -o "$LINK_METADATA_BIN" \
    --link-arg -NOLOGO \
    --stdlib-root "$ROOT/stdlib" \
    > "$WORKDIR/build-link-metadata.stdout" 2> "$WORKDIR/build-link-metadata.stderr"; then
    sed 's/^/  /' "$WORKDIR/build-link-metadata.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/build-link-metadata.stderr" >&2 || true
    fail "selfhost build --direct extern link metadata failed"
fi
assert_contains "$WORKDIR/build-link-metadata.stdout" "Built $LINK_METADATA_BIN_DISPLAY"
assert_empty "$WORKDIR/build-link-metadata.stderr"
[ -x "$LINK_METADATA_BIN" ] || fail "selfhost metadata link-input build did not write executable $LINK_METADATA_BIN"

set +e
"$LINK_METADATA_BIN" > "$WORKDIR/built-link-metadata.stdout" 2> "$WORKDIR/built-link-metadata.stderr"
built_link_metadata_status=$?
set -e
if [ "$built_link_metadata_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/built-link-metadata.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/built-link-metadata.stderr" >&2 || true
    fail "metadata linked executable expected exit 42, got $built_link_metadata_status"
fi
assert_empty "$WORKDIR/built-link-metadata.stdout"
assert_empty "$WORKDIR/built-link-metadata.stderr"

echo "[windows-native-link] run --direct extern link metadata"
set +e
"$COMPILER" run \
    --direct "$LINK_METADATA_SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    --link-arg -NOLOGO \
    > "$WORKDIR/run-link-metadata.stdout" 2> "$WORKDIR/run-link-metadata.stderr"
run_link_metadata_status=$?
set -e
if [ "$run_link_metadata_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/run-link-metadata.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/run-link-metadata.stderr" >&2 || true
    fail "selfhost run --direct extern link metadata expected exit 42, got $run_link_metadata_status"
fi
assert_empty "$WORKDIR/run-link-metadata.stdout"
assert_empty "$WORKDIR/run-link-metadata.stderr"

PUBLIC_LINK_BIN="$WORKDIR/public-link-main.exe"
PUBLIC_LINK_BIN_DISPLAY=$PUBLIC_LINK_BIN
if command -v cygpath >/dev/null 2>&1; then
    PUBLIC_LINK_BIN_DISPLAY=$(cygpath -m "$PUBLIC_LINK_BIN")
fi

echo "[windows-native-link] public build --link-lib"
if ! "$COMPILER" build "$LINK_SRC" --target windows-x86_64 -o "$PUBLIC_LINK_BIN" \
    --link-arg -NOLOGO \
    --stdlib-root "$ROOT/stdlib" --link-search "$LINK_SEARCH" --link-lib ffi_add7 \
    > "$WORKDIR/public-build-link.stdout" 2> "$WORKDIR/public-build-link.stderr"; then
    sed 's/^/  /' "$WORKDIR/public-build-link.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/public-build-link.stderr" >&2 || true
    fail "public build --link-lib failed"
fi
assert_contains "$WORKDIR/public-build-link.stdout" "Built $PUBLIC_LINK_BIN_DISPLAY"
assert_empty "$WORKDIR/public-build-link.stderr"

set +e
"$PUBLIC_LINK_BIN" > "$WORKDIR/public-built-link.stdout" 2> "$WORKDIR/public-built-link.stderr"
public_built_link_status=$?
set -e
if [ "$public_built_link_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/public-built-link.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/public-built-link.stderr" >&2 || true
    fail "public linked executable expected exit 42, got $public_built_link_status"
fi
assert_empty "$WORKDIR/public-built-link.stdout"
assert_empty "$WORKDIR/public-built-link.stderr"

echo "[windows-native-link] public run --link-lib"
set +e
"$COMPILER" run "$LINK_SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    --link-arg -NOLOGO \
    --link-search "$LINK_SEARCH" --link-lib ffi_add7 \
    > "$WORKDIR/public-run-link.stdout" 2> "$WORKDIR/public-run-link.stderr"
public_run_link_status=$?
set -e
if [ "$public_run_link_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/public-run-link.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/public-run-link.stderr" >&2 || true
    fail "public run --link-lib expected exit 42, got $public_run_link_status"
fi
assert_empty "$WORKDIR/public-run-link.stdout"
assert_empty "$WORKDIR/public-run-link.stderr"

PUBLIC_LINK_METADATA_BIN="$WORKDIR/public-link-metadata-main.exe"
PUBLIC_LINK_METADATA_BIN_DISPLAY=$PUBLIC_LINK_METADATA_BIN
if command -v cygpath >/dev/null 2>&1; then
    PUBLIC_LINK_METADATA_BIN_DISPLAY=$(cygpath -m "$PUBLIC_LINK_METADATA_BIN")
fi

echo "[windows-native-link] public build extern link metadata"
if ! "$COMPILER" build "$LINK_METADATA_SRC" --target windows-x86_64 \
    --link-arg -NOLOGO \
    -o "$PUBLIC_LINK_METADATA_BIN" --stdlib-root "$ROOT/stdlib" \
    > "$WORKDIR/public-build-link-metadata.stdout" 2> "$WORKDIR/public-build-link-metadata.stderr"; then
    sed 's/^/  /' "$WORKDIR/public-build-link-metadata.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/public-build-link-metadata.stderr" >&2 || true
    fail "public build extern link metadata failed"
fi
assert_contains "$WORKDIR/public-build-link-metadata.stdout" "Built $PUBLIC_LINK_METADATA_BIN_DISPLAY"
assert_empty "$WORKDIR/public-build-link-metadata.stderr"

set +e
"$PUBLIC_LINK_METADATA_BIN" > "$WORKDIR/public-built-link-metadata.stdout" 2> "$WORKDIR/public-built-link-metadata.stderr"
public_built_link_metadata_status=$?
set -e
if [ "$public_built_link_metadata_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/public-built-link-metadata.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/public-built-link-metadata.stderr" >&2 || true
    fail "public metadata linked executable expected exit 42, got $public_built_link_metadata_status"
fi
assert_empty "$WORKDIR/public-built-link-metadata.stdout"
assert_empty "$WORKDIR/public-built-link-metadata.stderr"

echo "[windows-native-link] public run extern link metadata"
set +e
"$COMPILER" run "$LINK_METADATA_SRC" --target windows-x86_64 --stdlib-root "$ROOT/stdlib" \
    --link-arg -NOLOGO \
    > "$WORKDIR/public-run-link-metadata.stdout" 2> "$WORKDIR/public-run-link-metadata.stderr"
public_run_link_metadata_status=$?
set -e
if [ "$public_run_link_metadata_status" -ne 42 ]; then
    sed 's/^/  /' "$WORKDIR/public-run-link-metadata.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/public-run-link-metadata.stderr" >&2 || true
    fail "public run extern link metadata expected exit 42, got $public_run_link_metadata_status"
fi
assert_empty "$WORKDIR/public-run-link-metadata.stdout"
assert_empty "$WORKDIR/public-run-link-metadata.stderr"
cmp "$WORKDIR/foreign-first.lib" "$LINK_LIB_DIR/ffi_add7.lib"

echo "[windows-native-link:$SMOKE_NAME] smoke passed"
}

inspect_msvc_archive() (
    msvc_tools=$(dirname "$(to_unix_path "$MSVC_ARCHIVE_LINK")")
    archive_win=$(to_windows_path "$ARCHIVE_LIB")
    export PATH="$msvc_tools:$PATH" MSYS2_ARG_CONV_EXCL='*'

    MSVC_MEMBERS="$ARCHIVE_WORKDIR/msvc-members.txt"
    if ! "$msvc_tools/lib.exe" /NOLOGO /LIST "$archive_win" > "$MSVC_MEMBERS" 2>&1 ||
        [ "$(tr -d '\r' < "$MSVC_MEMBERS" | awk 'NF { print $1 }')" != 000_archive_lib_src_lib.obj ]; then
        cat "$MSVC_MEMBERS" >&2
        fail "MSVC lib.exe did not list the expected archive member"
    fi

    MSVC_INDEX="$ARCHIVE_WORKDIR/msvc-linkermember.txt"
    if ! "$msvc_tools/dumpbin.exe" /NOLOGO /LINKERMEMBER:2 "$archive_win" > "$MSVC_INDEX" 2>&1 ||
        ! awk -v prefix=_tl___tl_package_archive_5flib_2fsrc_2flib_2etl_3a_3aarchive_2d '
            { sub(/\r$/, "") }
            $2 == prefix "answer" || $2 == prefix "base" {
                if ($1 !~ /^0*1$/) bad_index = 1
                symbols[$2]++
            }
            END { exit !(symbols[prefix "answer"] == 1 && symbols[prefix "base"] == 1 && !bad_index) }
        ' "$MSVC_INDEX"; then
        cat "$MSVC_INDEX" >&2
        fail "MSVC dumpbin did not index both archive exports under member 1"
    fi
    cmp -s "$ARCHIVE_WORKDIR/archive-first.lib" "$ARCHIVE_LIB" ||
        fail "MSVC inspection changed the archive bytes"
    echo "[windows-native-archive:$ARCHIVE_SMOKE_NAME] MSVC member and index inspection passed"
)

run_windows_archive_smoke() (
    ARCHIVE_SMOKE_NAME=$1
    ARCHIVER_OVERRIDE=$2
    FORCED_LINK=$3
    EXPECTED_LINKER=$4
    ARCHIVE_WORKDIR="$ROOT/target/native-archive-windows-$ARCHIVE_SMOKE_NAME"
    ARCHIVE_LIB_PKG="$ARCHIVE_WORKDIR/archive-lib"
    ARCHIVE_APP_PKG="$ARCHIVE_WORKDIR/archive-app"
    ARCHIVE_LIB="$ARCHIVE_LIB_PKG/target/dev/archive_lib.lib"
    ARCHIVE_TLI="$ARCHIVE_LIB_PKG/target/dev/archive_lib.tli"
    ARCHIVE_ASM="$ARCHIVE_LIB_PKG/target/dev/archive_lib.s"
    ARCHIVE_APP="$ARCHIVE_APP_PKG/target/dev/archive_app.exe"
    FOREIGN_LIB="$ARCHIVE_LIB_PKG/vendor/ffi_add7.lib"

    if [ -n "$FORCED_LINK" ]; then
        export TYPELISP_WINDOWS_LINK=$FORCED_LINK
    else
        unset TYPELISP_WINDOWS_LINK
    fi

    rm -rf "$ARCHIVE_WORKDIR"
    mkdir -p "$ARCHIVE_LIB_PKG/src" "$ARCHIVE_LIB_PKG/vendor" "$ARCHIVE_APP_PKG/src"
    cp "$LINK_LIB_DIR/ffi_add7.lib" "$FOREIGN_LIB"
    cat > "$ARCHIVE_LIB_PKG/typelisp.pkg" <<'EOF'
(package
  (name "archive_lib")
  (version "0.1.0")
  (kind staticlib)
  (link (windows-search-paths "vendor") (windows-libraries "ffi_add7")))
EOF
    cat > "$ARCHIVE_LIB_PKG/src/lib.tl" <<'EOF'
(extern (ffi_add7 [value : i64]) : i64)
(define archive-base : i64 40)
(define (archive-answer) : i64 (ffi_add7 (- archive-base 5)))
EOF
    # $1 is the consumer's optional link clause.
    write_archive_app_manifest() {
        printf '(package\n  (name "archive_app")\n  (version "0.1.0")\n  (kind bin)\n  (dependencies\n    (archive_lib "../archive-lib"))%s)\n' \
            "$1" > "$ARCHIVE_APP_PKG/typelisp.pkg"
    }
    cat > "$ARCHIVE_APP_PKG/src/main.tl" <<'EOF'
(import archive_lib.src.lib as archive_lib)
(define (main) : i64 (+ (archive_lib.archive-answer) (- archive_lib.archive-base 40)))
EOF

    if [ -n "$ARCHIVER_OVERRIDE" ]; then
        TYPELISP_WINDOWS_LIB=$ARCHIVER_OVERRIDE
        export TYPELISP_WINDOWS_LIB
        echo "[windows-native-archive:$ARCHIVE_SMOKE_NAME] archiver override=$TYPELISP_WINDOWS_LIB"
    else
        unset TYPELISP_WINDOWS_LIB
        echo "[windows-native-archive:$ARCHIVE_SMOKE_NAME] archiver=compiler auto-discovery"
    fi

    if ! "$COMPILER" build --manifest-path "$ARCHIVE_LIB_PKG/typelisp.pkg" \
        --target windows-x86_64 --opt-level 0 \
        > "$ARCHIVE_WORKDIR/build-first.stdout" \
        2> "$ARCHIVE_WORKDIR/build-first.stderr"; then
        sed 's/^/  /' "$ARCHIVE_WORKDIR/build-first.stdout" >&2 || true
        sed 's/^/  /' "$ARCHIVE_WORKDIR/build-first.stderr" >&2 || true
        fail "first deterministic archive build failed ($ARCHIVE_SMOKE_NAME)"
    fi
    assert_empty "$ARCHIVE_WORKDIR/build-first.stderr"
    [ -s "$ARCHIVE_LIB" ] || fail "archive build did not write $ARCHIVE_LIB"
    [ -s "$ARCHIVE_TLI" ] || fail "archive build did not write $ARCHIVE_TLI"
    [ -s "$ARCHIVE_ASM" ] || fail "archive build did not write $ARCHIVE_ASM"
    cp "$ARCHIVE_LIB" "$ARCHIVE_WORKDIR/archive-first.lib"
    cp "$ARCHIVE_TLI" "$ARCHIVE_WORKDIR/archive-first.tli"
    cp "$ARCHIVE_ASM" "$ARCHIVE_WORKDIR/archive-first.s"

    rm -rf "$ARCHIVE_LIB_PKG/target"
    sleep 2
    if ! "$COMPILER" build --manifest-path "$ARCHIVE_LIB_PKG/typelisp.pkg" \
        --target windows-x86_64 --opt-level 0 \
        > "$ARCHIVE_WORKDIR/build-second.stdout" \
        2> "$ARCHIVE_WORKDIR/build-second.stderr"; then
        sed 's/^/  /' "$ARCHIVE_WORKDIR/build-second.stdout" >&2 || true
        sed 's/^/  /' "$ARCHIVE_WORKDIR/build-second.stderr" >&2 || true
        fail "second deterministic archive build failed ($ARCHIVE_SMOKE_NAME)"
    fi
    assert_empty "$ARCHIVE_WORKDIR/build-second.stderr"
    if ! cmp -s "$ARCHIVE_WORKDIR/archive-first.s" "$ARCHIVE_ASM"; then
        fail "clean package builds produced different assembly outputs ($ARCHIVE_SMOKE_NAME)"
    fi
    if ! cmp -s "$ARCHIVE_WORKDIR/archive-first.tli" "$ARCHIVE_TLI"; then
        fail "clean package builds produced nondeterministic .tli bundles ($ARCHIVE_SMOKE_NAME)"
    fi
    if ! cmp -s "$ARCHIVE_WORKDIR/archive-first.lib" "$ARCHIVE_LIB"; then
        fail "clean package builds produced nondeterministic .lib archives ($ARCHIVE_SMOKE_NAME)"
    fi
    if [ "$ARCHIVE_SMOKE_NAME" = poisoned ]; then
        inspect_msvc_archive
    fi

    # check_archive_consumer ROUTE REASON LINKER: a clean consumer build links
    # the package archive and the declared native library with LINKER, whose
    # link plan states REASON ("" for the internal linker), and the image runs.
    check_archive_consumer() {
        route=$1
        rm -rf "$ARCHIVE_APP_PKG/target"
        if ! "$COMPILER" build --manifest-path "$ARCHIVE_APP_PKG/typelisp.pkg" \
            --target windows-x86_64 --opt-level 0 --message-format json \
            > "$ARCHIVE_WORKDIR/build-consumer-$route.stdout" \
            2> "$ARCHIVE_WORKDIR/build-consumer-$route.stderr"; then
            sed 's/^/  /' "$ARCHIVE_WORKDIR/build-consumer-$route.stdout" >&2 || true
            sed 's/^/  /' "$ARCHIVE_WORKDIR/build-consumer-$route.stderr" >&2 || true
            fail "archive package consumer build failed ($ARCHIVE_SMOKE_NAME, $route)"
        fi
        # JSON mode keeps artifact progress on stderr.
        printf 'Fresh %s\nBuilt %s\n' "$(cygpath -m "$ARCHIVE_LIB")" "$(cygpath -m "$ARCHIVE_APP")" \
            > "$ARCHIVE_WORKDIR/build-consumer-$route.expected.stderr"
        diff -u --strip-trailing-cr "$ARCHIVE_WORKDIR/build-consumer-$route.expected.stderr" \
            "$ARCHIVE_WORKDIR/build-consumer-$route.stderr"
        # The wrapper's native requirement must reach the consumer link and
        # select the intended linker.
        jq -e --arg reason "$2" --arg linker "$3" -s '
            any(.[]; .kind == "link-plan" and
                (.external_reason // "") == $reason and
                any(.inputs[]; .kind == "archive" and (.value | endswith("archive_lib.lib"))) and
                any(.inputs[]; .kind == "library" and .value == "ffi_add7" and
                    (.declared_by | endswith("field `windows-libraries`")))) and
            ([.[] | select(.kind == "native-tool" and .role == "linker")] |
                length == 1 and
                all(.[]; .exit_code == 0 and
                    (.tool | ascii_downcase | gsub("\\\\"; "/") | split("/") | last |
                        rtrimstr(".exe")) == $linker))
        ' "$ARCHIVE_WORKDIR/build-consumer-$route.stdout" >/dev/null || {
            cat "$ARCHIVE_WORKDIR/build-consumer-$route.stdout" >&2
            fail "archive consumer did not use $3 ($ARCHIVE_SMOKE_NAME, $route)"
        }
        [ -x "$ARCHIVE_APP" ] || fail "archive package consumer did not write $ARCHIVE_APP ($route)"

        set +e
        "$ARCHIVE_APP" > "$ARCHIVE_WORKDIR/consumer-$route.stdout" 2> "$ARCHIVE_WORKDIR/consumer-$route.stderr"
        archive_consumer_status=$?
        set -e
        if [ "$archive_consumer_status" -ne 42 ]; then
            sed 's/^/  /' "$ARCHIVE_WORKDIR/consumer-$route.stdout" >&2 || true
            sed 's/^/  /' "$ARCHIVE_WORKDIR/consumer-$route.stderr" >&2 || true
            fail "archive package consumer expected exit 42, got $archive_consumer_status ($route)"
        fi
        assert_empty "$ARCHIVE_WORKDIR/consumer-$route.stdout"
        assert_empty "$ARCHIVE_WORKDIR/consumer-$route.stderr"
    }

    # By default the internal PE linker takes the package archive and the
    # COFF library in its search path; a denied host linker proves that no
    # host linker ran.
    write_archive_app_manifest ''
    (
        TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe
        export TYPELISP_WINDOWS_LINK
        check_archive_consumer internal '' typelisp-static-pe-v1
    )

    # A raw linker argument selects the host linker. Auto-discovery may
    # legitimately fall back to LLD, so exercise the installed MSVC toolchain
    # explicitly for the consumer that requires link.exe.
    if [ "$EXPECTED_LINKER" = link ]; then
        printf '%s\n' "$MSVC_ARCHIVE_ENV" > "$ARCHIVE_WORKDIR/msvc.env"
        export TYPELISP_WINDOWS_LINK="$MSVC_ARCHIVE_LINK" LIB="$MSVC_ARCHIVE_LIB"
    fi
    write_archive_app_manifest '
  (link (windows-args "/NOLOGO"))'
    check_archive_consumer host 'native linker argument: /NOLOGO' "$EXPECTED_LINKER"
    cmp "$LINK_LIB_DIR/ffi_add7.lib" "$FOREIGN_LIB"
    echo "[windows-native-archive:$ARCHIVE_SMOKE_NAME] deterministic archive smoke passed"
)

stage_windows_archive_generation() {
    mkdir "$2/.t1"
    cp "$1/archive_cancel.s" "$2/.t1/a"
    cp "$1/archive_cancel.tli" "$2/.t1/i"
    cp "$1/archive_cancel.lib" "$2/.t1/r"
    cp "$1/archive_cancel.lib.runtime-inputs" "$2/.t1/f"
}

run_windows_archive_cancellation() {
    echo "[windows-native-archive] detached build and focused console cancellation"
    work_root="$ROOT/target/exp/archive-cancellation"
    mkdir -p "$work_root"
    work=$(mktemp -d "$work_root/windows.XXXXXX")
    mkdir "$work/src"
    cat > "$work/typelisp.pkg" <<'EOF'
(package (name "archive_cancel") (version "1") (kind staticlib))
EOF
    cat > "$work/src/lib.tl" <<'EOF'
(defmacro (unused-transform [value : Expr]) : Expr `(+ ,value 1))
(define (answer) : i64 42)
EOF
    probe="$work/probe.exe"
    fixture="$ROOT/tests/fixtures/archive_cancel_windows.tl"
    # Link the fixture's console API imports with LLD and the x64 SDK libraries.
    TYPELISP_WINDOWS_LINK="$LLD_LINK_COMMAND" LIB="$MSVC_ARCHIVE_LIB" \
        "$COMPILER" build --direct "$fixture" -o "$probe" --target windows-x86_64 \
        --cfg windows --cfg target-windows --cfg os-windows --stdlib-root "$ROOT/stdlib" \
        --stdlib-root "$ROOT/src" --no-prebuilt-stdlib
    compiler_win=$(to_windows_path "$COMPILER")
    manifest_win=$(to_windows_path "$work/typelisp.pkg")
    "$probe" detached "$compiler_win" "$manifest_win" < /dev/null > "$work/initial.ndjson"
    out="$work/target/dev"
    for artifact in archive_cancel.s archive_cancel.tli archive_cancel.tlci archive_cancel.lib archive_cancel.lib.runtime-inputs; do
        [ -s "$out/$artifact" ] || fail "detached build omitted $artifact"
    done
    cp -R "$work/target" "$work/before"
    cat > "$work/src/lib.tl" <<'EOF'
(define (answer) : i64 43)
(define (another-export) : i64 9)
EOF

    mkdir "$work/replacement"
    cp "$work/typelisp.pkg" "$work/replacement/"
    cp -R "$work/src" "$work/replacement/"
    "$COMPILER" build --manifest-path "$work/replacement/typelisp.pkg" \
        --target windows-x86_64 --no-prebuilt-stdlib --opt-level 0
    replacement="$work/replacement/target/dev"

    echo "[windows-native-archive] Ctrl+Break after fingerprint rename, before commit"
    stage_windows_archive_generation "$replacement" "$out"
    cancel_status=0
    "$probe" rollback "$(to_windows_path "$out")" \
        < /dev/null > "$work/rollback.log" 2>&1 || cancel_status=$?
    if [ "$cancel_status" -ne 130 ]; then
        cat "$work/rollback.log" >&2
        fail "rollback fixture expected status 130, got $cancel_status ($work)"
    fi
    diff -r "$work/before" "$work/target"

    echo "[windows-native-archive] Ctrl+Break after commit, before handler cleanup"
    cp -R "$work/before/dev" "$work/post-commit"
    stage_windows_archive_generation "$replacement" "$work/post-commit"
    cancel_status=0
    "$probe" post-commit "$(to_windows_path "$work/post-commit")" \
        < /dev/null > "$work/post-commit.log" 2>&1 || cancel_status=$?
    if [ "$cancel_status" -ne 130 ]; then
        cat "$work/post-commit.log" >&2
        fail "post-commit fixture expected status 130, got $cancel_status ($work)"
    fi
    diff -r "$replacement" "$work/post-commit"
    [ -z "$(find "$work" -name '.t[0-9]*' -o -name typelisp.lock)" ] ||
        fail "found a leftover stage or lockfile ($work)"

    echo "[windows-native-archive] retire a read-only macro sidecar"
    "$probe" read-only "$(to_windows_path "$out/archive_cancel.tlci")"
    "$COMPILER" build --manifest-path "$manifest_win" --target windows-x86_64 \
        --no-prebuilt-stdlib --opt-level 0 --message-format json > "$work/rebuilt.ndjson"
    grep '"artifact_kind":"static-library".*"state":"rebuilt"' "$work/rebuilt.ndjson"
    if cmp -s "$work/before/dev/archive_cancel.lib" "$out/archive_cancel.lib"; then
        fail "retry kept the old archive ($work)"
    fi
    [ ! -e "$out/archive_cancel.tlci" ] || fail "retry failed to retire the TLCI ($work)"
    [ -z "$(find "$work/target" -name '.t[0-9]*')" ] || fail "found a leftover stage ($work)"
    "$probe" detached "$compiler_win" "$manifest_win" < /dev/null > "$work/fresh.ndjson"
    grep '"artifact_kind":"static-library".*"state":"fresh"' "$work/fresh.ndjson"
    "$COMPILER" clean --manifest-path "$manifest_win"
    [ ! -e "$out" ] || fail "clean left the profile directory ($work)"
}

# #10385: a build forcibly terminated while its host linker runs takes the
# linker with it through the contained Job; nothing is published and the
# retry links the same image. TerminateProcess runs no handler, so the
# killed build's own stage may remain. The retry must reclaim it under
# the profile lock and clean up its own stage.
run_windows_link_termination() {
    echo "[windows-native-link] terminate a package build during its host link"
    mkdir -p "$ROOT/target/exp/package-link-cancellation"
    work=$(mktemp -d "$ROOT/target/exp/package-link-cancellation/windows.XXXXXX")
    mkdir "$work/src"
    printf '%s\n' '(package (name "link_cancel") (version "1") (kind bin)' \
        '  (link (libraries "kernel32")))' > "$work/typelisp.pkg"
    printf '%s\n' '(define (main) : i64 7)' > "$work/src/main.tl"
    # Run the real linker, record that it finished, then hold until killed.
    cat > "$work/hold.tl" <<'TL'
(import stdlib.byte_buf)
(import stdlib.env)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.time)
(define (main) : i64
  (let
    [args : process.ProcessStringList (process.args-empty)]
    [real : String
      (match (env.get "TL_REAL_LINK")
        [(EnvSomeString value) value]
        [(EnvNoString) (io.panic "TL_REAL_LINK is unset")])]
    (for [index (iterator.range 1 (io.arg-count))]
      (set! args (process.args-cons (io.arg (- (io.arg-count) index)) args)))
    (match (process.inherit (process.command real args))
      [(OkProcessOutput output)
        (when
          (!= (process.output-status (& output)) 0)
          (return (process.output-status (& output))))]
      [(ErrProcessOutput error) (io.panic (process.error-message error))])
    (match (env.get "TL_LINK_MARKER")
      [(EnvSomeString marker)
        (io.write-file (& marker) (byte_buf.str-as-bytes "linked"))]
      [(EnvNoString) unit])
    (match (time.sleep-ms 120000)
      [(OkTimeUnit) 0]
      [(ErrTimeUnit _) 1])))
TL
    "$COMPILER" build "$work/hold.tl" -o "$work/tl-link-hold.exe"
    real_link=$(to_windows_path "$(command -v "$LLD_LINK_COMMAND")")
    out="$work/target/dev"
    link_build() {
        LIB="$MSVC_ARCHIVE_LIB" TYPELISP_WINDOWS_LINK="$1" TL_REAL_LINK="$real_link" \
            TL_LINK_MARKER=$(to_windows_path "$work/linked") \
            "$COMPILER" build --manifest-path "$(to_windows_path "$work/typelisp.pkg")"
    }
    link_build "$LLD_LINK_COMMAND" > "$work/reference.log"
    cp "$out/link_cancel.exe" "$work/reference.exe"
    rm -rf "$work/target" "$work/linked"
    # `exec` makes `$!` the native build's own stub, which names its winpid.
    (LIB="$MSVC_ARCHIVE_LIB" TL_REAL_LINK="$real_link" \
        TYPELISP_WINDOWS_LINK="$(to_windows_path "$work/tl-link-hold.exe")" \
        TL_LINK_MARKER="$(to_windows_path "$work/linked")" \
        exec "$COMPILER" build --manifest-path "$(to_windows_path "$work/typelisp.pkg")") \
        > "$work/killed.log" 2>&1 &
    build=$!
    attempt=0
    while [ ! -s "$work/linked" ]; do
        [ "$attempt" -lt 600 ] || fail "host link never held ($work)"
        sleep 0.1
        attempt=$((attempt + 1))
    done
    winpid=$(tr -cd '0-9' < "/proc/$build/winpid")
    taskkill //F //PID "$winpid" > /dev/null || fail "could not terminate the build ($work)"
    wait "$build" || true
    # Job teardown and process release complete asynchronously.
    attempt=0
    while tasklist //FI "IMAGENAME eq tl-link-hold.exe" //NH | grep -q tl-link-hold; do
        [ "$attempt" -lt 100 ] || fail "host linker survived the terminated build ($work)"
        sleep 0.1
        attempt=$((attempt + 1))
    done
    [ ! -e "$out/link_cancel.exe" ] || fail "terminated build published an image ($work)"
    [ "$(find "$out" -maxdepth 1 -name '.t[0-9]*' | wc -l)" -le 1 ] ||
        fail "terminated build left multiple stages ($work)"
    link_build "$LLD_LINK_COMMAND" > "$work/retry.log"
    cmp "$work/reference.exe" "$out/link_cancel.exe" || fail "retry linked a different image ($work)"
    [ -z "$(find "$out" -maxdepth 1 -name '.t[0-9]*')" ] ||
        fail "retry left a stage ($work)"
}

run_windows_link_smoke msvc-auto ""

LLD_LINK_COMMAND=$(resolve_lld_link_command || true)
if [ -z "$LLD_LINK_COMMAND" ]; then
    fail "missing linker fallback: lld-link"
fi
run_windows_link_smoke lld-link "$LLD_LINK_COMMAND"

MSVC_ARCHIVE_ENV=$("$ROOT/scripts/ci-msvc-x64-link-env.sh")
MSVC_ARCHIVE_LINK=$(printf '%s\n' "$MSVC_ARCHIVE_ENV" | sed -n 's/^TYPELISP_WINDOWS_LINK=//p' | tr -d '\r')
MSVC_ARCHIVE_LIB=$(printf '%s\n' "$MSVC_ARCHIVE_ENV" | sed -n 's/^LIB=//p' | tr -d '\r')
[ -n "$MSVC_ARCHIVE_LINK" ] && [ -n "$MSVC_ARCHIVE_LIB" ] || fail "incomplete MSVC linker environment"

# Check the package PDB lifecycle with LLD explicitly.
TYPELISP_WINDOWS_LINK="$LLD_LINK_COMMAND" LIB="$MSVC_ARCHIVE_LIB" sh scripts/verify-package-debug-pdb.sh \
    "$COMPILER" "$ROOT/target/native-link-windows-lld-link" lld-link
# Without a declared library the same lifecycle runs through the built-in
# linker. A denied host linker proves no fallback.
TYPELISP_WINDOWS_LINK=__typelisp_denied_linker__.exe sh scripts/verify-package-debug-pdb.sh \
    "$COMPILER" "$ROOT/target/native-link-windows-internal" typelisp-static-pe-v1

run_windows_msvc_debug_smoke() (
    DEBUG_WORKDIR="$ROOT/target/native-debug-windows-msvc"
    DEBUG_PKG="$DEBUG_WORKDIR/debug-app"
    DEBUG_ASM="$DEBUG_PKG/target/dev/debug_app.s"
    DEBUG_OBJ="$DEBUG_PKG/target/dev/debug_app.obj"
    DEBUG_APP="$DEBUG_PKG/target/dev/debug_app.exe"
    NATIVE_EXE="$DEBUG_WORKDIR/native.exe"
    NATIVE_PDB="$DEBUG_WORKDIR/native.pdb"
    msvc_tools=$(dirname "$(to_unix_path "$MSVC_ARCHIVE_LINK")")

    rm -rf "$DEBUG_WORKDIR"
    mkdir -p "$DEBUG_PKG/src"
    # The declared native library selects link.exe; --debug alone links internally.
    cat > "$DEBUG_PKG/typelisp.pkg" <<'EOF'
(package
  (name "debug_app")
  (version "0.1.0")
  (kind bin)
  (link (windows-libraries "kernel32")))
EOF
    cat > "$DEBUG_PKG/src/main.tl" <<'EOF'
;; debug line 1
(define (main) : i64 42)
EOF

    export TYPELISP_WINDOWS_LINK="$MSVC_ARCHIVE_LINK" LIB="$MSVC_ARCHIVE_LIB"
    if ! "$COMPILER" build --manifest-path "$DEBUG_PKG/typelisp.pkg" \
        --target windows-x86_64 --opt-level 0 --no-prebuilt-stdlib \
        --message-format json -g \
        > "$DEBUG_WORKDIR/build.stdout" \
        2> "$DEBUG_WORKDIR/build.stderr"; then
        sed 's/^/  /' "$DEBUG_WORKDIR/build.stdout" >&2 || true
        sed 's/^/  /' "$DEBUG_WORKDIR/build.stderr" >&2 || true
        fail "MSVC -g opt0 --no-prebuilt-stdlib package build failed"
    fi
    jq -e -s '
        ([.[] | select(.kind == "native-tool" and .role == "linker")] |
            length == 1 and
            all(.[]; .exit_code == 0 and
                (.tool | ascii_downcase | gsub("\\\\"; "/") | split("/") | last |
                    rtrimstr(".exe")) == "link"))
    ' "$DEBUG_WORKDIR/build.stdout" >/dev/null || {
        cat "$DEBUG_WORKDIR/build.stdout" >&2
        fail "MSVC -g package build did not complete with MSVC link.exe"
    }
    [ -s "$DEBUG_ASM" ] || fail "MSVC -g package build did not write $DEBUG_ASM"
    [ -s "$DEBUG_OBJ" ] || fail "MSVC -g package build did not write $DEBUG_OBJ"
    [ -x "$DEBUG_APP" ] || fail "MSVC -g package build did not write $DEBUG_APP"
    sh scripts/verify-package-debug-pdb.sh "$COMPILER" "$DEBUG_WORKDIR" link "$DEBUG_APP"
    if grep -qE '^[[:space:]]*\.seh_proc([[:space:]]|$)' "$DEBUG_ASM"; then
        grep -nE '^[[:space:]]*\.seh_proc([[:space:]]|$)' "$DEBUG_ASM" >&2 || true
        fail "MSVC -g package assembly still contains unlowered .seh_proc directives"
    fi

    set +e
    "$DEBUG_APP" > "$DEBUG_WORKDIR/app.stdout" 2> "$DEBUG_WORKDIR/app.stderr"
    debug_app_status=$?
    set -e
    if [ "$debug_app_status" -ne 42 ]; then
        sed 's/^/  /' "$DEBUG_WORKDIR/app.stdout" >&2 || true
        sed 's/^/  /' "$DEBUG_WORKDIR/app.stderr" >&2 || true
        fail "MSVC -g package executable expected exit 42, got $debug_app_status"
    fi
    assert_empty "$DEBUG_WORKDIR/app.stdout"
    assert_empty "$DEBUG_WORKDIR/app.stderr"

    # Link the package object directly with MSVC link.exe /DEBUG /PDB and verify
    # both the PE debug directory and emitted PDB file.
    export PATH="$msvc_tools:$PATH" MSYS2_ARG_CONV_EXCL='*'
    . "$ROOT/scripts/lib-pe-resources.sh"
    pe_manifest_res "$DEBUG_WORKDIR" || fail "cannot write the default manifest"
    if ! "$msvc_tools/link.exe" /NOLOGO /Brepro /OPT:REF /DEBUG \
        "$(to_windows_path "$DEBUG_OBJ")" \
        "$(to_windows_path "$DEBUG_WORKDIR/manifest.res")" \
        "/OUT:$(to_windows_path "$NATIVE_EXE")" \
        /SUBSYSTEM:CONSOLE /ENTRY:_tl_start /NODEFAULTLIB /DYNAMICBASE:NO \
        /STACK:268435456 \
        "/PDB:$(to_windows_path "$NATIVE_PDB")" /PDBALTPATH:native.pdb \
        kernel32.lib ntdll.lib \
        > "$DEBUG_WORKDIR/native-link.stdout" 2> "$DEBUG_WORKDIR/native-link.stderr"; then
        sed 's/^/  /' "$DEBUG_WORKDIR/native-link.stdout" >&2 || true
        sed 's/^/  /' "$DEBUG_WORKDIR/native-link.stderr" >&2 || true
        fail "explicit MSVC /DEBUG link of package object failed"
    fi
    [ -x "$NATIVE_EXE" ] || fail "explicit MSVC /DEBUG link did not write $NATIVE_EXE"
    [ -s "$NATIVE_PDB" ] || fail "explicit MSVC /DEBUG link did not write $NATIVE_PDB"
    head -c 29 "$NATIVE_PDB" | grep -qF "Microsoft C/C++ MSF 7.00" ||
        fail "MSVC /DEBUG output is not a valid MSF 7.00 PDB: $NATIVE_PDB"

    if ! "$msvc_tools/dumpbin.exe" /NOLOGO /HEADERS "$(to_windows_path "$NATIVE_EXE")" \
        > "$DEBUG_WORKDIR/native-headers.txt" 2>&1 ||
        ! grep -q 'Format: RSDS' "$DEBUG_WORKDIR/native-headers.txt" ||
        ! grep -q 'native\.pdb' "$DEBUG_WORKDIR/native-headers.txt"; then
        cat "$DEBUG_WORKDIR/native-headers.txt" >&2
        fail "MSVC /DEBUG executable missing RSDS CodeView debug directory for native.pdb"
    fi
    if command -v llvm-pdbutil >/dev/null 2>&1; then
        if ! llvm-pdbutil dump -l "$(to_windows_path "$NATIVE_PDB")" \
            > "$DEBUG_WORKDIR/native-pdb-lines.txt" 2>&1 ||
            ! grep -qi 'main\.tl' "$DEBUG_WORKDIR/native-pdb-lines.txt"; then
            cat "$DEBUG_WORKDIR/native-pdb-lines.txt" >&2
            fail "MSVC PDB line table missing main.tl"
        fi
    fi

    set +e
    "$NATIVE_EXE" > "$DEBUG_WORKDIR/native.stdout" 2> "$DEBUG_WORKDIR/native.stderr"
    native_exe_status=$?
    set -e
    if [ "$native_exe_status" -ne 42 ]; then
        sed 's/^/  /' "$DEBUG_WORKDIR/native.stdout" >&2 || true
        sed 's/^/  /' "$DEBUG_WORKDIR/native.stderr" >&2 || true
        fail "MSVC /DEBUG executable expected exit 42, got $native_exe_status"
    fi
    assert_empty "$DEBUG_WORKDIR/native.stdout"
    assert_empty "$DEBUG_WORKDIR/native.stderr"
    echo "[windows-native-debug:msvc] -g opt0 --no-prebuilt-stdlib package link, run, and PDB check passed"
)

run_windows_archive_smoke msvc "" "" link
LLVM_AR_OVERRIDE=$(to_windows_path "$LLVM_AR_PATH")
run_windows_archive_smoke llvm-ar "$LLVM_AR_OVERRIDE" "$LLD_LINK_COMMAND" lld-link
run_windows_archive_smoke poisoned "$(to_windows_path "$COMPILER")" "$LLD_LINK_COMMAND" lld-link
run_windows_msvc_debug_smoke
run_windows_archive_cancellation
run_windows_link_termination

echo "windows native link smoke passed"
