#!/usr/bin/env sh
set -eu

# verify-compile-batch-windows-coff.sh - One-lowering Windows COFF-or-assembly
# batch contract, deterministic plan, and native object link/run smoke.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

COMPILER=${TYPELISP_BIN:-}
if [ -z "$COMPILER" ]; then
    echo "Windows COFF batch verifier requires TYPELISP_BIN" >&2
    exit 1
fi
if [ ! -x "$COMPILER" ]; then
    echo "typelisp compiler is not executable: $COMPILER" >&2
    exit 1
fi

. "$ROOT/scripts/lib-native-link.sh"

assert_contains() {
    file=$1
    needle=$2
    if ! grep -qF "$needle" "$file"; then
        echo "expected '$needle' in $file" >&2
        sed 's/^/  /' "$file" >&2 || true
        exit 1
    fi
}

assert_empty() {
    file=$1
    [ ! -s "$file" ] || {
        echo "expected empty file: $file" >&2
        sed 's/^/  /' "$file" >&2 || true
        exit 1
    }
}

HOST_OS=linux
case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    Linux*) HOST_OS=linux ;;
    *) fail "unsupported host: $(uname -s)" ;;
esac

WORKDIR="target/verify-compile-batch-windows-coff"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

DIRECT_SOURCE="tests/integration/hello.tl"
AGGREGATE_SOURCE="tests/integration/aggregate_globals.tl"
DIRECT_OBJECT="$WORKDIR/direct.obj"
DIRECT_ASSEMBLY="$WORKDIR/direct.s"
AGGREGATE_OBJECT="$WORKDIR/aggregate.obj"
AGGREGATE_ASSEMBLY="$WORKDIR/aggregate.s"
FORCED_OBJECT="$WORKDIR/forced.obj"
FORCED_ASSEMBLY="$WORKDIR/forced.s"
RESULT_PLAN="$WORKDIR/results.plan"
BATCH_LIST="$WORKDIR/artifacts.list"

printf '%s|%s|%s\n' \
    "$DIRECT_SOURCE" "$DIRECT_OBJECT" "$DIRECT_ASSEMBLY" > "$BATCH_LIST"
printf '%s|%s|%s|force-assembly\n' \
    "$AGGREGATE_SOURCE" "$FORCED_OBJECT" "$FORCED_ASSEMBLY" >> "$BATCH_LIST"
printf '%s|%s|%s\n' \
    "$AGGREGATE_SOURCE" "$AGGREGATE_OBJECT" "$AGGREGATE_ASSEMBLY" >> "$BATCH_LIST"

# The source-stdlib contract checks direct COFF vs assembly without a sysroot
# archive; when a Windows prebuilt sysroot is installed beside the compiler,
# the prebuilt-stdlib contract below also checks direct COFF with `archive-runtime?`.
echo "[compile-batch-windows-coff] objects and forced assembly"
if ! TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_batch_assembler__.exe \
    "$COMPILER" compile --batch "$BATCH_LIST" \
    --windows-coff-plan "$RESULT_PLAN" \
    --target windows-x86_64 \
    --stdlib-root stdlib \
    --no-prebuilt-stdlib \
    > "$WORKDIR/batch.stdout" 2> "$WORKDIR/batch.stderr"; then
    sed 's/^/  /' "$WORKDIR/batch.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/batch.stderr" >&2 || true
    fail "Windows COFF batch compile failed"
fi
assert_empty "$WORKDIR/batch.stderr"

EXPECTED_PLAN="$WORKDIR/expected.plan"
printf '%s|coff-object|%s|none|none\n' \
    "$DIRECT_SOURCE" "$DIRECT_OBJECT" > "$EXPECTED_PLAN"
printf '%s|assembly|%s|forced-assembly|none\n' \
    "$AGGREGATE_SOURCE" "$FORCED_ASSEMBLY" >> "$EXPECTED_PLAN"
printf '%s|coff-object|%s|none|none\n' \
    "$AGGREGATE_SOURCE" "$AGGREGATE_OBJECT" >> "$EXPECTED_PLAN"
cmp "$EXPECTED_PLAN" "$RESULT_PLAN" ||
    fail "Windows COFF batch result plan was not deterministic"

[ -s "$DIRECT_OBJECT" ] || fail "direct row did not write a COFF object"
[ ! -e "$DIRECT_ASSEMBLY" ] || fail "direct row unexpectedly wrote assembly"
[ -s "$AGGREGATE_OBJECT" ] || fail "aggregate row did not write a COFF object"
[ ! -e "$AGGREGATE_ASSEMBLY" ] || fail "aggregate row unexpectedly wrote assembly"
[ ! -e "$FORCED_OBJECT" ] || fail "forced row unexpectedly wrote an object"
[ -s "$FORCED_ASSEMBLY" ] || fail "forced row did not write assembly"

LEGACY_ASSEMBLY="$WORKDIR/legacy.s"
LEGACY_LIST="$WORKDIR/legacy.list"
printf '%s|%s\n' "$AGGREGATE_SOURCE" "$LEGACY_ASSEMBLY" > "$LEGACY_LIST"
if ! "$COMPILER" compile --batch "$LEGACY_LIST" \
    --target windows-x86_64 \
    --stdlib-root stdlib \
    --no-prebuilt-stdlib \
    > "$WORKDIR/legacy.stdout" 2> "$WORKDIR/legacy.stderr"; then
    sed 's/^/  /' "$WORKDIR/legacy.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/legacy.stderr" >&2 || true
    fail "legacy Windows assembly batch compile failed"
fi
assert_empty "$WORKDIR/legacy.stderr"
cmp "$LEGACY_ASSEMBLY" "$FORCED_ASSEMBLY" ||
    fail "forced assembly differs from the legacy batch output"
replay_coff() (
    TYPELISP_WINDOWS_CLANG="$WORKDIR/clang-must-not-run.exe"
    export TYPELISP_WINDOWS_CLANG
    PATH="$WORKDIR/no-tools" "$COMPILER" assemble "$1" -o "$WORKDIR/replay.obj" --target windows-x86_64
    [ "$(od -An -tx1 -N2 "$WORKDIR/replay.obj" | tr -d '[:space:]')" = 6486 ] ||
        fail "assembly replay did not emit an AMD64 COFF object"
    cmp "$WORKDIR/replay.obj" "$2" ||
        fail "COFF batch object differs from replay of $1"
)
replay_coff "$FORCED_ASSEMBLY" "$AGGREGATE_OBJECT"

# Compare with ordinary compilation so both batch routes must honor the
# closed executable opt-in and the entry and debug exclusions.
verify_cold_outline_parity() (
    variant=$1
    shift
    source=tests/integration/c60_cold_opt.tl
    paths="$WORKDIR/cold-$variant"
    if [ "$variant" = no-entry ]; then
        auto_kind=assembly
        auto_path="$paths.auto.s"
        auto_reason=missing-entry-symbol
    else
        auto_kind=coff-object
        auto_path="$paths.auto.obj"
        auto_reason=none
    fi
    printf '%s|%s|%s\n' "$source" "$paths.auto.obj" "$paths.auto.s" > "$paths.list"
    printf '%s|%s|%s|force-assembly\n' "$source" "$paths.forced.obj" "$paths.forced.s" >> "$paths.list"
    printf '%s|%s|%s|%s|none\n' "$source" "$auto_kind" "$auto_path" "$auto_reason" > "$paths.expected"
    printf '%s|assembly|%s|forced-assembly|none\n' "$source" "$paths.forced.s" >> "$paths.expected"

    set -- --target windows-x86_64 --opt-level 2 --cfg closed-executable-image \
        --stdlib-root stdlib --no-prebuilt-stdlib "$@"
    "$COMPILER" compile "$source" -o "$paths.ordinary.s" "$@"
    "$COMPILER" compile --batch "$paths.list" --windows-coff-plan "$paths.plan" "$@"
    cmp "$paths.expected" "$paths.plan" || fail "unexpected cold outline batch plan ($variant)"
    [ ! -e "$paths.forced.obj" ] || fail "forced cold outline row wrote an object ($variant)"
    cmp "$paths.ordinary.s" "$paths.forced.s" || fail "cold outline assembly differs from ordinary compile ($variant)"

    if [ "$variant" = closed ]; then
        grep -q '^    call _tl_outline_' "$paths.forced.s" || fail "closed Win64 executable did not outline"
    else
        ! grep -q '^    call _tl_outline_' "$paths.forced.s" || fail "unexpected cold outline call ($variant)"
    fi
    if [ "$variant" = no-entry ]; then
        [ ! -e "$paths.auto.obj" ] && ! grep -q '^_tl_start:' "$paths.forced.s" ||
            fail "no-entry cold outline row published an executable entry or object"
        cmp "$paths.ordinary.s" "$paths.auto.s" || fail "no-entry auto assembly differs from ordinary compile"
    else
        [ ! -e "$paths.auto.s" ] || fail "auto cold outline row wrote assembly ($variant)"
        replay_coff "$paths.ordinary.s" "$paths.auto.obj"
    fi
    echo "[compile-batch-windows-coff] cold outline parity ($variant)"
)
verify_cold_outline_parity closed
verify_cold_outline_parity no-entry --no-entry
verify_cold_outline_parity debug --debug

printf '%s|%s|%s\n' "$DIRECT_SOURCE" "$WORKDIR/no-entry.obj" "$WORKDIR/no-entry.s" > "$WORKDIR/no-entry.list"
"$COMPILER" compile --batch "$WORKDIR/no-entry.list" \
    --windows-coff-plan "$WORKDIR/no-entry.plan" --target windows-x86_64 \
    --no-entry --no-prebuilt-stdlib --stdlib-root stdlib
printf '%s|assembly|%s|missing-entry-symbol|none\n' \
    "$DIRECT_SOURCE" "$WORKDIR/no-entry.s" > "$WORKDIR/no-entry.expected"
cmp "$WORKDIR/no-entry.expected" "$WORKDIR/no-entry.plan" ||
    fail "no-entry row did not select assembly"
[ -s "$WORKDIR/no-entry.s" ] &&
    [ ! -e "$WORKDIR/no-entry.obj" ] &&
    ! grep -F '_tl_start:' "$WORKDIR/no-entry.s" ||
    fail "no-entry row published an executable entry or object"

# Permanent object/forced-assembly differential sentinels. Together these
# cover an ordinary runtime/entry path, string/data relocations, an explicitly
# allowed Windows external symbol, wide immediates, control flow, register
# groups, tail calls, pointer copies, bounds checks, runtime traps/helpers, and
# the string/cast cases that previously crashed or returned the wrong result as
# partial direct objects. The u64 cast's forced half also preserves the assembly
# text assertions used by the integration manifest.
DIFFERENTIAL_LIST="$WORKDIR/differential.list"
DIFFERENTIAL_PLAN="$WORKDIR/differential.plan"
ALLOWED_EXTERN_SOURCE="$WORKDIR/allowed_external.tl"
cat > "$ALLOWED_EXTERN_SOURCE" <<'EOF'
(extern (win-get-std-handle [kind : i64]) : u64 (:symbol "GetStdHandle"))

(define (main) : i64
  (begin
    (win-get-std-handle -11)
    42))
EOF
NT_CREATE_FILE_SOURCE="$WORKDIR/nt_create_file.tl"
cat > "$NT_CREATE_FILE_SOURCE" <<'EOF'
(extern (win-nt-create-file
  [file-handle : i64]
  [desired-access : i64]
  [object-attributes : i64]
  [io-status-block : i64]
  [allocation-size : i64]
  [file-attributes : i64]
  [share-access : i64]
  [create-disposition : i64]
  [create-options : i64]
  [ea-buffer : i64]
  [ea-length : i64]) : i32 (:symbol "NtCreateFile"))

(define (main) : i64
  (begin
    (win-nt-create-file 0 0 0 0 0 0 0 0 0 0 0)
    42))
EOF
NT_OPEN_FILE_SOURCE="$WORKDIR/nt_open_file.tl"
cat > "$NT_OPEN_FILE_SOURCE" <<'EOF'
(extern (win-nt-open-file
  [file-handle : i64]
  [desired-access : i64]
  [object-attributes : i64]
  [io-status-block : i64]
  [share-access : i64]
  [open-options : i64]) : i32 (:symbol "NtOpenFile"))

(define (main) : i64
  (begin
    (win-nt-open-file 0 0 0 0 0 0)
    42))
EOF
FLOAT_POSITION_SOURCE="$WORKDIR/float_position.tl"
cat > "$FLOAT_POSITION_SOURCE" <<'EOF'
(extern (win-take-float [value : f64]) : i64 (:symbol "TakeFloat"))

(define (main) : i64
  (win-take-float 42.0))
EOF

write_differential_rows() {
    _name=$1
    _source=$2
    printf '%s|%s/%s.direct.obj|%s/%s.direct.s\n' \
        "$_source" "$WORKDIR" "$_name" "$WORKDIR" "$_name" >> "$DIFFERENTIAL_LIST"
    printf '%s|%s/%s.forced-unused.obj|%s/%s.forced.s|force-assembly\n' \
        "$_source" "$WORKDIR" "$_name" "$WORKDIR" "$_name" >> "$DIFFERENTIAL_LIST"
}

: > "$DIFFERENTIAL_LIST"
write_differential_rows ordinary tests/integration/hello.tl
write_differential_rows string_data tests/integration/string_length.tl
write_differential_rows string_record_extent tests/integration/string_record_extent.tl
write_differential_rows allowed_external "$ALLOWED_EXTERN_SOURCE"
write_differential_rows nt_create_file "$NT_CREATE_FILE_SOURCE"
write_differential_rows rooted_create tests/fixtures/fs_rooted_windows_create.tl
write_differential_rows rooted_publication tests/fixtures/fs_rooted_windows.tl
write_differential_rows rooted_portable tests/fixtures/fs_rooted.tl
write_differential_rows rooted_race tests/fixtures/fs_rooted_windows_race.tl
write_differential_rows resolver_config tests/integration/windows_resolver_config.tl
write_differential_rows nt_open_file "$NT_OPEN_FILE_SOURCE"
write_differential_rows float_position "$FLOAT_POSITION_SOURCE"
write_differential_rows runtime_trap tests/safety/division_by_zero_trap.tl
write_differential_rows wide_immediate tests/integration/integer_literal_boundary_matrix.tl
write_differential_rows branch_phi_switch tests/integration/enum_match.tl
write_differential_rows tail_call tests/integration/tail_call_stack_args.tl
write_differential_rows register_group tests/integration/register_group_try.tl
write_differential_rows pointer_copy tests/integration/ptr_aggregate_copy.tl
write_differential_rows bounds_check tests/integration/replace_fixed_array_elements.tl
write_differential_rows string_match tests/integration/string_match.tl
write_differential_rows u64_float_casts tests/integration/u64_float_casts.tl

if ! TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_batch_assembler__.exe \
    "$COMPILER" compile --batch "$DIFFERENTIAL_LIST" \
    --windows-coff-plan "$DIFFERENTIAL_PLAN" \
    --target windows-x86_64 \
    --cfg windows --cfg rooted-windows-test \
    --stdlib-root stdlib \
    --stdlib-root src \
    --no-prebuilt-stdlib \
    > "$WORKDIR/differential.stdout" 2> "$WORKDIR/differential.stderr"; then
    sed 's/^/  /' "$WORKDIR/differential.stdout" >&2 || true
    sed 's/^/  /' "$WORKDIR/differential.stderr" >&2 || true
    fail "Windows COFF differential batch compile failed"
fi
assert_empty "$WORKDIR/differential.stderr"

DIFFERENTIAL_EXPECTED="$WORKDIR/differential.expected.plan"
: > "$DIFFERENTIAL_EXPECTED"
write_differential_expected() {
    _name=$1
    _source=$2
    printf '%s|coff-object|%s/%s.direct.obj|none|none\n' \
        "$_source" "$WORKDIR" "$_name" >> "$DIFFERENTIAL_EXPECTED"
    printf '%s|assembly|%s/%s.forced.s|forced-assembly|none\n' \
        "$_source" "$WORKDIR" "$_name" >> "$DIFFERENTIAL_EXPECTED"
}
write_differential_expected ordinary tests/integration/hello.tl
write_differential_expected string_data tests/integration/string_length.tl
write_differential_expected string_record_extent tests/integration/string_record_extent.tl
write_differential_expected allowed_external "$ALLOWED_EXTERN_SOURCE"
write_differential_expected nt_create_file "$NT_CREATE_FILE_SOURCE"
write_differential_expected rooted_create tests/fixtures/fs_rooted_windows_create.tl
write_differential_expected rooted_publication tests/fixtures/fs_rooted_windows.tl
write_differential_expected rooted_portable tests/fixtures/fs_rooted.tl
write_differential_expected rooted_race tests/fixtures/fs_rooted_windows_race.tl
write_differential_expected resolver_config tests/integration/windows_resolver_config.tl
write_differential_expected nt_open_file "$NT_OPEN_FILE_SOURCE"
write_differential_expected float_position "$FLOAT_POSITION_SOURCE"
write_differential_expected runtime_trap tests/safety/division_by_zero_trap.tl
write_differential_expected wide_immediate tests/integration/integer_literal_boundary_matrix.tl
write_differential_expected branch_phi_switch tests/integration/enum_match.tl
write_differential_expected tail_call tests/integration/tail_call_stack_args.tl
write_differential_expected register_group tests/integration/register_group_try.tl
write_differential_expected pointer_copy tests/integration/ptr_aggregate_copy.tl
write_differential_expected bounds_check tests/integration/replace_fixed_array_elements.tl
write_differential_expected string_match tests/integration/string_match.tl
write_differential_expected u64_float_casts tests/integration/u64_float_casts.tl
cmp "$DIFFERENTIAL_EXPECTED" "$DIFFERENTIAL_PLAN" ||
    fail "Windows COFF differential plan changed classification"

for differential_case in resolver_config ordinary string_data string_record_extent \
    allowed_external nt_create_file rooted_create rooted_publication rooted_portable rooted_race nt_open_file float_position runtime_trap \
    wide_immediate branch_phi_switch tail_call register_group pointer_copy \
    bounds_check string_match u64_float_casts; do
    [ -s "$WORKDIR/$differential_case.direct.obj" ] ||
        fail "differential direct object missing: $differential_case"
    [ ! -e "$WORKDIR/$differential_case.direct.s" ] ||
        fail "differential direct row wrote assembly: $differential_case"
    [ -s "$WORKDIR/$differential_case.forced.s" ] ||
        fail "differential forced assembly missing: $differential_case"
    [ ! -e "$WORKDIR/$differential_case.forced-unused.obj" ] ||
        fail "differential forced row wrote an object: $differential_case"
    replay_coff "$WORKDIR/$differential_case.forced.s" "$WORKDIR/$differential_case.direct.obj"
done
# Replay above checks byte-identical COFF. Windows also checks each linked PE.
for symbol in CreateFileW GetFileInformationByHandleEx NtCreateFile NtSetInformationFile WriteFile ReadFile SetFilePointerEx SetFileInformationByHandle GetVolumeInformationByHandleW GetFinalPathNameByHandleW FlushFileBuffers CloseHandle GetLastError; do
    assert_contains "$WORKDIR/rooted_publication.forced.s" "    call $symbol"
done
if grep '^.extern Nt' "$WORKDIR/rooted_publication.forced.s" | grep -vxF -e '.extern NtCreateFile' -e '.extern NtSetInformationFile'; then
    fail "unexpected ntdll import in rooted publication fixture"
fi
[ -s "$WORKDIR/u64_float_casts.forced.s" ] ||
    fail "forced assembly text sentinel is missing"
[ ! -e "$WORKDIR/u64_float_casts.forced-unused.obj" ] ||
    fail "forced assembly text sentinel wrote an object"
assert_contains "$WORKDIR/u64_float_casts.forced.s" "cast_u64_float_"
assert_contains "$WORKDIR/u64_float_casts.forced.s" "cast_float_u64_"
assert_contains "$WORKDIR/u64_float_casts.forced.s" "    addsd "
assert_contains "$WORKDIR/u64_float_casts.forced.s" "    addss "
assert_contains "$WORKDIR/u64_float_casts.forced.s" "    ucomisd "
assert_contains "$WORKDIR/u64_float_casts.forced.s" "    ucomiss "
assert_contains "$WORKDIR/u64_float_casts.forced.s" '    btsq $63, '

MALFORMED_LIST="$WORKDIR/malformed.list"
MALFORMED_PLAN="$WORKDIR/malformed.plan"
printf '%s|%s\n' "$DIRECT_SOURCE" "$WORKDIR/malformed.obj" > "$MALFORMED_LIST"
printf 'stale plan must not survive\n' > "$MALFORMED_PLAN"
if "$COMPILER" compile --batch "$MALFORMED_LIST" \
    --windows-coff-plan "$MALFORMED_PLAN" \
    --target windows-x86_64 \
    --stdlib-root stdlib \
    > "$WORKDIR/malformed.stdout" 2> "$WORKDIR/malformed.stderr"; then
    fail "malformed Windows COFF batch unexpectedly succeeded"
fi
assert_contains "$WORKDIR/malformed.stderr" \
    "compile: malformed --batch line 1: missing assembly path"
[ ! -e "$MALFORMED_PLAN" ] ||
    fail "malformed Windows COFF batch wrote a result plan"

BAD_SOURCE="$WORKDIR/bad.tl"
cat > "$BAD_SOURCE" <<'EOF'
(define (main) : i64
  "not an integer")
EOF
FAILURE_LIST="$WORKDIR/failure.list"
FAILURE_PLAN="$WORKDIR/failure.plan"
SENTINEL_OBJECT="$WORKDIR/sentinel.obj"
SENTINEL_ASSEMBLY="$WORKDIR/sentinel.s"
printf 'stale plan must not survive\n' > "$FAILURE_PLAN"
printf '%s|%s|%s\n' \
    "$BAD_SOURCE" "$WORKDIR/bad.obj" "$WORKDIR/bad.s" > "$FAILURE_LIST"
printf '%s|%s|%s\n' \
    "$DIRECT_SOURCE" "$SENTINEL_OBJECT" "$SENTINEL_ASSEMBLY" >> "$FAILURE_LIST"
if "$COMPILER" compile --batch "$FAILURE_LIST" \
    --windows-coff-plan "$FAILURE_PLAN" \
    --target windows-x86_64 \
    --stdlib-root stdlib \
    > "$WORKDIR/failure.stdout" 2> "$WORKDIR/failure.stderr"; then
    fail "compile-error Windows COFF batch unexpectedly succeeded"
fi
assert_contains "$WORKDIR/failure.stderr" \
    "typecheck: return type mismatch: expected i64, found String"
assert_contains "$WORKDIR/failure.stderr" \
    "compile: batch source failed: $BAD_SOURCE"
[ ! -e "$FAILURE_PLAN" ] ||
    fail "failed Windows COFF batch wrote a result plan"
[ ! -e "$SENTINEL_OBJECT" ] ||
    fail "failed Windows COFF batch compiled the sentinel object"
[ ! -e "$SENTINEL_ASSEMBLY" ] ||
    fail "failed Windows COFF batch compiled the sentinel assembly"

if "$COMPILER" compile --batch "$BATCH_LIST" \
    --windows-coff-plan "$WORKDIR/linux-target.plan" \
    --target linux-x86_64 \
    > "$WORKDIR/linux-target.stdout" 2> "$WORKDIR/linux-target.stderr"; then
    fail "Windows COFF batch accepted a Linux target"
fi
assert_contains "$WORKDIR/linux-target.stderr" \
    "compile: --windows-coff-plan requires --target windows-x86_64"

if [ "$HOST_OS" = windows ]; then
    LINKER=
    if command -v lld-link >/dev/null 2>&1; then
        LINKER=$(command -v lld-link)
    elif command -v lld-link.exe >/dev/null 2>&1; then
        LINKER=$(command -v lld-link.exe)
    fi
    [ -n "$LINKER" ] || fail "missing Windows COFF linker: lld-link"
    # Every link below embeds the driver's default manifest.
    . "$ROOT/scripts/lib-pe-resources.sh"
    pe_manifest_res "$WORKDIR" || fail "cannot write the default manifest"
    MANIFEST_WIN=$(cygpath -aw "$WORKDIR/manifest.res")
    CLANG=$(find_clang) ||
        fail "missing Windows COFF assembly differential tool: clang"
    command -v powershell.exe >/dev/null 2>&1 ||
        fail "missing Windows COFF differential runner: powershell.exe"

    DIRECT_EXE="$WORKDIR/direct.exe"
    DIRECT_OBJECT_WIN=$(cygpath -aw "$DIRECT_OBJECT")
    DIRECT_EXE_WIN=$(cygpath -aw "$DIRECT_EXE")
    echo "[compile-batch-windows-coff] link and run direct object without clang"
    MSYS2_ARG_CONV_EXCL='*' "$LINKER" \
        /NOLOGO \
        "$DIRECT_OBJECT_WIN" \
        "$MANIFEST_WIN" \
        "/OUT:$DIRECT_EXE_WIN" \
        /SUBSYSTEM:CONSOLE \
        /ENTRY:_tl_start \
        /NODEFAULTLIB \
        /DYNAMICBASE:NO \
        /STACK:268435456 \
        kernel32.lib \
        ntdll.lib

    set +e
    "$DIRECT_EXE" > "$WORKDIR/direct.stdout" 2> "$WORKDIR/direct.stderr"
    direct_status=$?
    set -e
    [ "$direct_status" -eq 42 ] ||
        fail "direct batch object executable expected exit 42, got $direct_status"
    assert_empty "$WORKDIR/direct.stdout"
    assert_empty "$WORKDIR/direct.stderr"

    link_differential_object() {
        _diff_object=$1
        _diff_exe=$2
        _diff_object_win=$(cygpath -aw "$_diff_object")
        _diff_exe_win=$(cygpath -aw "$_diff_exe")
        MSYS2_ARG_CONV_EXCL='*' "$LINKER" \
            /NOLOGO \
            "$_diff_object_win" \
            "$MANIFEST_WIN" \
            "/OUT:$_diff_exe_win" \
            /SUBSYSTEM:CONSOLE \
            /ENTRY:_tl_start \
            /NODEFAULTLIB \
            /DYNAMICBASE:NO \
            /STACK:268435456 \
            kernel32.lib \
            ntdll.lib
    }

    assert_ntdll_imports() {
        exe_path=$1
        shift
        llvm-readobj --coff-imports "$exe_path" > "$exe_path.imports"
        tr -d '\r' < "$exe_path.imports" |
            awk '/^  Name:/ { nt = (tolower($2) == "ntdll.dll") }
                 nt && /^  Symbol:/ { print $2 }' |
            LC_ALL=C sort > "$exe_path.ntdll"
        printf '%s\n' "$@" > "$exe_path.expected-ntdll"
        diff -u "$exe_path.expected-ntdll" "$exe_path.ntdll" ||
            fail "unexpected ntdll imports in $exe_path"
        echo "[compile-batch-windows-coff] $exe_path ntdll imports: $*"
    }

    run_differential_executable() {
        _diff_label=$1
        _diff_exe=$2
        _diff_stdout="$WORKDIR/$_diff_label.stdout"
        _diff_stderr="$WORKDIR/$_diff_label.stderr"
        _diff_exit="$WORKDIR/$_diff_label.exit"
        powershell.exe -NoProfile -ExecutionPolicy Bypass \
            -File "$(cygpath -aw "$ROOT/scripts/windows-integration-legacy-runner.ps1")" \
            "$(cygpath -aw "$_diff_exe")" \
            "$(cygpath -aw "$_diff_stdout")" \
            "$(cygpath -aw "$_diff_stderr")" \
            "$(cygpath -aw "$_diff_exit")" \
            > "$WORKDIR/$_diff_label.runner.stdout" \
            2> "$WORKDIR/$_diff_label.runner.stderr" ||
            fail "Windows COFF differential runner failed: $_diff_label"
        [ -s "$_diff_exit" ] ||
            fail "Windows COFF differential runner omitted exit: $_diff_label"
        DIFFERENTIAL_EXIT=$(tr -d '\r\n' < "$_diff_exit")
    }

    "$CLANG" --target=x86_64-pc-windows-msvc -c "$WORKDIR/rooted_create.forced.s" -o "$WORKDIR/rooted_create.forced.obj"
    for route in direct forced; do
        exe="$ROOT/$WORKDIR/rooted_create.$route.exe"
        link_differential_object "$WORKDIR/rooted_create.$route.obj" "$exe"
        assert_ntdll_imports "$exe" NtCreateFile
        tree="$WORKDIR/create-tree-$route"
        mkdir "$tree"
        code=0
        (cd "$tree" && "$exe") || code=$?
        [ "$code" = 42 ] || fail "rooted create-only $route returned $code"
        printf payload | cmp - "$tree/child" || fail "incorrect rooted create-only payload"
        echo "[compile-batch-windows-coff] verified rooted create-only payload ($route)"
    done

    "$CLANG" --target=x86_64-pc-windows-msvc -c "$WORKDIR/rooted_publication.forced.s" -o "$WORKDIR/rooted_publication.forced.obj"
    for route in direct forced; do
        exe="$WORKDIR/rooted_publication.$route.exe"
        link_differential_object "$WORKDIR/rooted_publication.$route.obj" "$exe"
        assert_ntdll_imports "$exe" NtCreateFile NtSetInformationFile
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -aw "$ROOT/scripts/verify-fs-rooted-windows.ps1")" \
            -Executable "$(cygpath -aw "$exe")" -Directory "$(cygpath -aw "$WORKDIR/rooted-tree-$route")"
    done
    "$CLANG" --target=x86_64-pc-windows-msvc -c "$WORKDIR/rooted_portable.forced.s" -o "$WORKDIR/rooted_portable.forced.obj"
    for route in direct forced; do
        exe="$WORKDIR/rooted_portable.$route.exe"
        link_differential_object "$WORKDIR/rooted_portable.$route.obj" "$exe"
        for scenario in directory file; do
            powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -aw "$ROOT/scripts/verify-fs-rooted-windows.ps1")" \
                -Executable "$(cygpath -aw "$exe")" \
                -Directory "$(cygpath -aw "$WORKDIR/portable-tree-$route-$scenario")" \
                -Scenario "$scenario"
        done
    done
    "$CLANG" --target=x86_64-pc-windows-msvc -c "$WORKDIR/rooted_race.forced.s" -o "$WORKDIR/rooted_race.forced.obj"
    for route in direct forced; do
        exe="$WORKDIR/rooted_race.$route.exe"
        link_differential_object "$WORKDIR/rooted_race.$route.obj" "$exe"
        assert_ntdll_imports "$exe" NtCreateFile
        powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -aw "$ROOT/scripts/verify-fs-rooted-windows.ps1")" \
            -Executable "$(cygpath -aw "$exe")" -Directory "$(cygpath -aw "$WORKDIR/race-tree-$route")" -Scenario race
    done

    echo "[compile-batch-windows-coff] direct-object/forced-assembly differential"
    for differential_case in resolver_config ordinary string_data string_record_extent \
        allowed_external nt_create_file nt_open_file runtime_trap \
        wide_immediate branch_phi_switch tail_call register_group pointer_copy \
        bounds_check string_match u64_float_casts; do
        differential_direct_object="$WORKDIR/$differential_case.direct.obj"
        differential_forced_assembly="$WORKDIR/$differential_case.forced.s"
        differential_forced_object="$WORKDIR/$differential_case.forced.obj"
        differential_direct_exe="$WORKDIR/$differential_case.direct.exe"
        differential_forced_exe="$WORKDIR/$differential_case.forced.exe"

        "$CLANG" --target=x86_64-pc-windows-msvc \
            -c "$differential_forced_assembly" \
            -o "$differential_forced_object"
        link_differential_object "$differential_direct_object" "$differential_direct_exe"
        link_differential_object "$differential_forced_object" "$differential_forced_exe"

        if [ "$differential_case" = nt_create_file ]; then
            assert_ntdll_imports "$differential_direct_exe" NtCreateFile
            assert_ntdll_imports "$differential_forced_exe" NtCreateFile
        fi

        run_differential_executable "$differential_case.direct" "$differential_direct_exe"
        differential_direct_exit=$DIFFERENTIAL_EXIT
        run_differential_executable "$differential_case.forced" "$differential_forced_exe"
        differential_forced_exit=$DIFFERENTIAL_EXIT

        [ "$differential_direct_exit" = "$differential_forced_exit" ] ||
            fail "Windows COFF differential exit mismatch for $differential_case: direct=$differential_direct_exit forced=$differential_forced_exit"
        cmp "$WORKDIR/$differential_case.direct.stdout" \
            "$WORKDIR/$differential_case.forced.stdout" ||
            fail "Windows COFF differential stdout mismatch: $differential_case"
        cmp "$WORKDIR/$differential_case.direct.stderr" \
            "$WORKDIR/$differential_case.forced.stderr" ||
            fail "Windows COFF differential stderr mismatch: $differential_case"

        case "$differential_case" in
            resolver_config | ordinary | string_record_extent | allowed_external | \
                nt_create_file | nt_open_file | \
                wide_immediate | branch_phi_switch | \
                tail_call | register_group | bounds_check | string_match)
                [ "$differential_direct_exit" = 42 ] ||
                    fail "Windows COFF differential expected exit 42 for $differential_case, got $differential_direct_exit"
                ;;
            string_data)
                [ "$differential_direct_exit" = 5 ] ||
                    fail "Windows COFF differential expected exit 5 for string_data, got $differential_direct_exit"
                ;;
            runtime_trap)
                [ "$differential_direct_exit" != 0 ] ||
                    fail "Windows COFF runtime-trap differential unexpectedly succeeded"
                ;;
            pointer_copy | u64_float_casts)
                [ "$differential_direct_exit" = 0 ] ||
                    fail "Windows COFF differential expected exit 0 for $differential_case, got $differential_direct_exit"
                ;;
        esac
    done
fi

# When a Windows prebuilt stdlib sysroot is present (e.g. Windows CI or an
# explicit TYPELISP_SYSROOT), verify that prebuilt-stdlib programs without
# and with archive symbol references emit COFF objects that match replay
# of the forced assembly, with the archive retained in both plans.
PREBUILT_WIN_SYSROOT=
if [ -n "${TYPELISP_SYSROOT:-}" ] &&
    [ "$TYPELISP_SYSROOT" != none ] &&
    [ -f "$TYPELISP_SYSROOT/lib/x86_64-pc-windows-msvc/stdlib.tli" ] &&
    [ -f "$TYPELISP_SYSROOT/lib/x86_64-pc-windows-msvc/libstdlib.a" ]; then
    PREBUILT_WIN_SYSROOT=$TYPELISP_SYSROOT
else
    _compiler_dir=$(dirname -- "$COMPILER")
    if [ -f "$_compiler_dir/lib/x86_64-pc-windows-msvc/stdlib.tli" ] &&
        [ -f "$_compiler_dir/lib/x86_64-pc-windows-msvc/libstdlib.a" ]; then
        PREBUILT_WIN_SYSROOT=$_compiler_dir
    fi
fi

if [ -n "$PREBUILT_WIN_SYSROOT" ]; then
    echo "[compile-batch-windows-coff] prebuilt-stdlib direct COFF emission"
    PREBUILT_LIST="$WORKDIR/prebuilt.list"
    PREBUILT_PLAN="$WORKDIR/prebuilt.plan"
    PREBUILT_EXPECTED="$WORKDIR/prebuilt.expected.plan"
    PREBUILT_FIXTURES="$WORKDIR/prebuilt.fixtures"
    cat > "$PREBUILT_FIXTURES" <<EOF
hello|$DIRECT_SOURCE
extent|tests/integration/string_record_extent.tl
extern|$ALLOWED_EXTERN_SOURCE
aggregate|$AGGREGATE_SOURCE
EOF
    : > "$PREBUILT_LIST"
    : > "$PREBUILT_EXPECTED"
    while IFS='|' read -r fixture source; do
        output="$WORKDIR/prebuilt_$fixture"
        printf '%s|%s.obj|%s.s\n' "$source" "$output" "$output" >> "$PREBUILT_LIST"
        printf '%s|%s.forced.obj|%s.forced.s|force-assembly\n' \
            "$source" "$output" "$output" >> "$PREBUILT_LIST"
        printf '%s|coff-object|%s.obj|none|stdlib-archive\n' \
            "$source" "$output" >> "$PREBUILT_EXPECTED"
        printf '%s|assembly|%s.forced.s|forced-assembly|stdlib-archive\n' \
            "$source" "$output" >> "$PREBUILT_EXPECTED"
    done < "$PREBUILT_FIXTURES"
    if ! TYPELISP_WINDOWS_CLANG=__typelisp_unexpected_batch_assembler__.exe \
        "$COMPILER" compile --batch "$PREBUILT_LIST" \
        --windows-coff-plan "$PREBUILT_PLAN" \
        --target windows-x86_64 \
        --sysroot "$PREBUILT_WIN_SYSROOT" \
        > "$WORKDIR/prebuilt.stdout" 2> "$WORKDIR/prebuilt.stderr"; then
        sed 's/^/  /' "$WORKDIR/prebuilt.stdout" >&2 || true
        sed 's/^/  /' "$WORKDIR/prebuilt.stderr" >&2 || true
        fail "Windows COFF prebuilt-stdlib batch compile failed"
    fi
    assert_empty "$WORKDIR/prebuilt.stderr"
    cmp "$PREBUILT_EXPECTED" "$PREBUILT_PLAN" ||
        fail "Windows COFF prebuilt-stdlib batch plan changed classification or archive"
    while IFS='|' read -r fixture source; do
        output="$WORKDIR/prebuilt_$fixture"
        [ -s "$output.obj" ] || fail "prebuilt direct COFF object missing: $source"
        [ ! -e "$output.s" ] || fail "prebuilt direct row wrote assembly: $source"
        [ -s "$output.forced.s" ] || fail "prebuilt forced assembly missing: $source"
        [ ! -e "$output.forced.obj" ] || fail "prebuilt forced row wrote object: $source"
        replay_coff "$output.forced.s" "$output.obj"
    done < "$PREBUILT_FIXTURES"
    if [ "$HOST_OS" = windows ]; then
        PREBUILT_EXE="$WORKDIR/prebuilt_hello.exe"
        PREBUILT_OBJ_WIN=$(cygpath -aw "$WORKDIR/prebuilt_hello.obj")
        PREBUILT_EXE_WIN=$(cygpath -aw "$PREBUILT_EXE")
        PREBUILT_ARCHIVE_WIN=$(cygpath -aw "$PREBUILT_WIN_SYSROOT/lib/x86_64-pc-windows-msvc/libstdlib.a")
        MSYS2_ARG_CONV_EXCL='*' "$LINKER" \
            /NOLOGO \
            "$PREBUILT_OBJ_WIN" \
            "$MANIFEST_WIN" \
            /OPT:REF \
            "$PREBUILT_ARCHIVE_WIN" \
            "/OUT:$PREBUILT_EXE_WIN" \
            /SUBSYSTEM:CONSOLE \
            /ENTRY:_tl_start \
            /NODEFAULTLIB \
            /DYNAMICBASE:NO \
            /STACK:268435456 \
            kernel32.lib \
            ntdll.lib
        run_differential_executable prebuilt_hello "$PREBUILT_EXE"
        [ "$DIFFERENTIAL_EXIT" = 42 ] ||
            fail "prebuilt direct COFF executable expected exit 42, got $DIFFERENTIAL_EXIT"
    fi
fi

echo "Windows COFF batch verifier passed"
