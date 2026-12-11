# lib-native-link.sh — shared host toolchain discovery + assemble/link helpers.
#
# Shared so both the bootstrap fixpoint gate
# (scripts/check-bootstrap-fixpoint.sh) and the stage0 self-build
# (scripts/build-stage0.sh, used by .github/workflows/bootstrap-stage0.yml)
# assemble with TypeLisp, then link with the host linker. Only a published
# seed without the target assembler uses GNU as or clang.
#
# Source it (not exec): `. "$ROOT/scripts/lib-native-link.sh"`. POSIX sh only.
# Callers must set ROOT and call native_link_detect_host and configure_toolchain
# before assembling and linking. Legacy Linux probes can use assemble_and_link
# to keep GNU as as their assembler.
#
# Stack reserve: a 256 MiB PE entry-stack setting, kept for compatibility with
# existing link paths. The freestanding Windows entry uses it only for bounded
# argv/fiber bootstrap; `main` runs on a runtime-owned 1 GiB fiber stack, so
# compiler-sized recursion does not depend on this linker value. Override with
# TYPELISP_WINDOWS_STACK_RESERVE (bytes).

HEARTBEAT_SECONDS=${TYPELISP_BOOTSTRAP_HEARTBEAT_SECONDS:-30}
NL_WINDOWS_STACK_RESERVE=${TYPELISP_WINDOWS_STACK_RESERVE:-268435456}
TYPELISP_WINDOWS_LINK_POSIX=
TYPELISP_WINDOWS_CLANG_POSIX=

. "$ROOT/scripts/lib-linux-entry.sh"

NL_HOST_OS=linux
NL_BOOTSTRAP_TARGET=linux-x86_64
NL_OBJ_EXT=o
NL_BIN_EXT=

native_link_detect_host() {
    case "$(uname -s)" in
        Linux*) NL_HOST_OS=linux ;;
        MINGW* | MSYS* | CYGWIN*) NL_HOST_OS=windows ;;
        *)
            echo "native link is unsupported on this host: $(uname -s)" >&2
            exit 1
            ;;
    esac
    if [ "$NL_HOST_OS" = windows ]; then
        NL_BOOTSTRAP_TARGET=windows-x86_64
        NL_OBJ_EXT=obj
        NL_BIN_EXT=.exe
    else
        NL_BOOTSTRAP_TARGET=linux-x86_64
        NL_OBJ_EXT=o
        NL_BIN_EXT=
    fi
    # Back-compat aliases for callers that read the old names.
    HOST_OS=$NL_HOST_OS
    BOOTSTRAP_TARGET=$NL_BOOTSTRAP_TARGET
    OBJ_EXT=$NL_OBJ_EXT
    BIN_EXT=$NL_BIN_EXT
}

native_target_cfg_args() {
    if [ "$NL_HOST_OS" = windows ]; then
        printf '%s\n' --cfg windows --cfg target-windows --cfg os-windows
    else
        printf '%s\n' --cfg linux --cfg unix --cfg target-linux --cfg os-linux
    fi
}

. "$ROOT/scripts/lib-gate.sh"

to_unix_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -u "$1"
    else
        printf '%s\n' "$1"
    fi
}

to_windows_path() {
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -w "$1"
    else
        printf '%s\n' "$1"
    fi
}

short_windows_path() {
    if command -v cygpath >/dev/null 2>&1; then
        if short_path=$(cygpath -d "$1" 2>/dev/null); then
            if [ -n "$short_path" ]; then
                command printf '%s\n' "$short_path" || return $?
                return 0
            fi
        fi
    fi
    to_windows_path "$1"
}

configure_windows_linker() {
    if [ -n "${TYPELISP_WINDOWS_LINK:-}" ]; then
        TYPELISP_WINDOWS_LINK_POSIX=$(to_unix_path "$TYPELISP_WINDOWS_LINK") || return $?
        echo "[native-link] windows linker=$TYPELISP_WINDOWS_LINK" || return $?
        return 0
    fi

    if command -v lld-link >/dev/null 2>&1; then
        TYPELISP_WINDOWS_LINK_POSIX=$(command -v lld-link) || return $?
    elif command -v lld-link.exe >/dev/null 2>&1; then
        TYPELISP_WINDOWS_LINK_POSIX=$(command -v lld-link.exe) || return $?
    else
        fail "missing linker: lld-link (or set TYPELISP_WINDOWS_LINK)"
    fi

    echo "[native-link] windows linker=$TYPELISP_WINDOWS_LINK_POSIX"
}

find_clang() {
    if command -v clang.exe >/dev/null 2>&1; then
        command -v clang.exe || return $?
        return 0
    fi
    if command -v clang >/dev/null 2>&1; then
        command -v clang || return $?
        return 0
    fi

    for candidate_dir in \
        "/c/Program Files/LLVM/bin" \
        "/c/Program Files/Microsoft Visual Studio/2022/Enterprise/VC/Tools/Llvm/x64/bin" \
        "/c/Program Files/Microsoft Visual Studio/2022/Professional/VC/Tools/Llvm/x64/bin" \
        "/c/Program Files/Microsoft Visual Studio/2022/Community/VC/Tools/Llvm/x64/bin" \
        "/c/Program Files (x86)/Microsoft Visual Studio/2022/BuildTools/VC/Tools/Llvm/x64/bin"; do
        if test -x "$candidate_dir/clang.exe"; then
            printf '%s\n' "$candidate_dir/clang.exe" || return $?
            return 0
        fi
    done

    if command -v powershell.exe >/dev/null 2>&1; then
        ps_clang=$(command powershell.exe -NoProfile -Command '$cmd = Get-Command clang.exe -ErrorAction SilentlyContinue; if ($cmd) { $cmd.Source }') || return $?
        # A here-document supplies input without a producer whose failure
        # could be hidden by the normalization command's pipeline status.
        ps_clang=$(tr -d '\r' <<EOF
$ps_clang
EOF
        ) || return $?
        IFS= read -r ps_clang <<EOF || return $?
$ps_clang
EOF
        if [ -n "$ps_clang" ]; then
            to_unix_path "$ps_clang" || return $?
            return 0
        fi
    fi

    return 1
}

resolve_llvm_ar() {
    if command -v llvm-ar >/dev/null 2>&1; then
        command -v llvm-ar
        return 0
    fi
    if command -v llvm-ar.exe >/dev/null 2>&1; then
        command -v llvm-ar.exe
        return 0
    fi

    for candidate_dir in \
        "/c/Program Files/LLVM/bin" \
        "/c/Program Files/Microsoft Visual Studio/2022/Enterprise/VC/Tools/Llvm/x64/bin" \
        "/c/Program Files/Microsoft Visual Studio/2022/Professional/VC/Tools/Llvm/x64/bin" \
        "/c/Program Files/Microsoft Visual Studio/2022/Community/VC/Tools/Llvm/x64/bin" \
        "/c/Program Files (x86)/Microsoft Visual Studio/2022/BuildTools/VC/Tools/Llvm/x64/bin"; do
        if [ -x "$candidate_dir/llvm-ar.exe" ]; then
            printf '%s\n' "$candidate_dir/llvm-ar.exe"
            return 0
        fi
    done

    if command -v powershell.exe >/dev/null 2>&1; then
        ps_llvm_ar=$(powershell.exe -NoProfile -Command '$cmd = Get-Command llvm-ar.exe -ErrorAction SilentlyContinue; if ($cmd) { $cmd.Source }' |
            tr -d '\r' |
            sed -n '1p')
        if [ -n "$ps_llvm_ar" ]; then
            to_unix_path "$ps_llvm_ar"
            return 0
        fi
    fi

    return 1
}

configure_windows_clang_env() {
    if [ -n "${TYPELISP_WINDOWS_CLANG:-}" ]; then
        TYPELISP_WINDOWS_CLANG_POSIX=$(to_unix_path "$TYPELISP_WINDOWS_CLANG") || return $?
        export TYPELISP_WINDOWS_CLANG_POSIX
        return 0
    fi

    clang_path=$(find_clang) || {
        _clang_status=$?
        printf '%s%s\n' "${GATE_FAIL_PREFIX-}" 'missing assembler: clang' >&2
        return "$_clang_status"
    }
    if [ -z "$clang_path" ]; then
        fail "missing assembler: clang"
    fi

    TYPELISP_WINDOWS_CLANG_POSIX=$clang_path
    TYPELISP_WINDOWS_CLANG=$(short_windows_path "$clang_path") || return $?
    case "$TYPELISP_WINDOWS_CLANG" in
        *" "*) fail "assembler path contains spaces after short-path conversion: $TYPELISP_WINDOWS_CLANG" ;;
    esac
    export TYPELISP_WINDOWS_CLANG
    export TYPELISP_WINDOWS_CLANG_POSIX
    echo "[native-link] windows assembler=$TYPELISP_WINDOWS_CLANG"
}

configure_toolchain() {
    if [ "$NL_HOST_OS" = linux ]; then
        if [ "${1:-}" != linker-only ]; then
            command -v as >/dev/null 2>&1 || fail "native link requires 'as'"
        fi
        command -v ld >/dev/null 2>&1 || fail "native link requires 'ld'"
    else
        configure_windows_linker
    fi
}

run_with_heartbeat() {
    heartbeat_label=$1
    shift

    "$@" &
    heartbeat_cmd_pid=$!
    (
        while kill -0 "$heartbeat_cmd_pid" 2>/dev/null; do
            sleep "$HEARTBEAT_SECONDS"
            if kill -0 "$heartbeat_cmd_pid" 2>/dev/null; then
                echo "[native-link] ${heartbeat_label} still running"
            fi
        done
    ) &
    heartbeat_pid=$!

    heartbeat_status=0
    wait "$heartbeat_cmd_pid" || heartbeat_status=$?
    kill "$heartbeat_pid" 2>/dev/null || true
    wait "$heartbeat_pid" 2>/dev/null || true
    return "$heartbeat_status"
}

run_with_heartbeat_capture() {
    heartbeat_label=$1
    heartbeat_stdout=$2
    heartbeat_stderr=$3
    shift 3

    "$@" > "$heartbeat_stdout" 2> "$heartbeat_stderr" &
    heartbeat_cmd_pid=$!
    (
        while kill -0 "$heartbeat_cmd_pid" 2>/dev/null; do
            sleep "$HEARTBEAT_SECONDS"
            if kill -0 "$heartbeat_cmd_pid" 2>/dev/null; then
                echo "[native-link] ${heartbeat_label} still running"
            fi
        done
    ) &
    heartbeat_pid=$!

    heartbeat_status=0
    wait "$heartbeat_cmd_pid" || heartbeat_status=$?
    kill "$heartbeat_pid" 2>/dev/null || true
    wait "$heartbeat_pid" 2>/dev/null || true
    return "$heartbeat_status"
}

NL_STDLIB_ARCHIVE_REFERENCE='(^|[[:space:]])(tl_oom_abort|tl_region_abort|tl_windows_allocation_abort|tl_oob_abort|tl_oob_abort_at|tl_c_fn_null_abort|tl_panic_at|_tl_stdlib_|_tl___tl_mod_init_|tl_alloc$|tl_exit$)'

native_link_find_stdlib_archive() {
    _nl_asm=$1
    if [ "${TYPELISP_SYSROOT:-}" = "none" ]; then
        return 0
    fi
    if [ -n "${TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE:-}" ] && [ -f "$TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE" ]; then
        printf '%s\n' "$TYPELISP_NATIVE_LINK_STDLIB_ARCHIVE"
        return 0
    fi
    if [ ! -f "$_nl_asm" ]; then
        return 0
    fi
    if grep -q '^tl_oom_abort:$' "$_nl_asm" 2>/dev/null; then
        return 0
    fi
    if ! grep -qE "$NL_STDLIB_ARCHIVE_REFERENCE" "$_nl_asm" 2>/dev/null; then
        return 0
    fi
    native_link_resolve_stdlib_archive
}

native_link_resolve_stdlib_archive() {
    if [ "$NL_HOST_OS" = windows ]; then
        _nl_triple="x86_64-pc-windows-msvc"
    else
        _nl_triple="x86_64-unknown-linux-gnu"
    fi
    _nl_rel="lib/$_nl_triple/libstdlib.a"
    for _nl_root in \
        "${TYPELISP_SYSROOT:-}" \
        "${COMPILER:+$(dirname -- "$COMPILER")}" \
        "${COMPILER:+$(dirname -- "$(dirname -- "$COMPILER")")}" \
        "${TYPELISP_BIN:+$(dirname -- "$TYPELISP_BIN")}" \
        "${TYPELISP_BIN:+$(dirname -- "$(dirname -- "$TYPELISP_BIN")")}" \
        "${STAGE3_BIN:+$(dirname -- "$STAGE3_BIN")}" \
        "${STAGE2_BIN:+$(dirname -- "$STAGE2_BIN")}" \
        "${BIN:+$(dirname -- "$BIN")}"; do
        if [ -n "$_nl_root" ] && [ -f "$_nl_root/$_nl_rel" ]; then
            printf '%s\n' "$_nl_root/$_nl_rel"
            return 0
        fi
    done
    return 0
}

link_native_object() {
    label=$1
    obj=$2
    bin=$3
    _entry=${4:-_tl_start}
    _stdlib_archive=${5:-}
    if [ "$NL_HOST_OS" = windows ]; then
        obj_win=$(to_windows_path "$obj") || return $?
        bin_win=$(to_windows_path "$bin") || return $?
        stdlib_archive_win=
        if [ -n "$_stdlib_archive" ]; then
            stdlib_archive_win=$(to_windows_path "$_stdlib_archive") || return $?
        fi
        manifest_win=$(native_link_windows_manifest "$obj") || return $?
        link_native_object_windows "$label" "$obj_win" "$bin_win" "$stdlib_archive_win" "$manifest_win"
    else
        echo "[native-link] link $label with ld (freestanding: no libc, no loader)" || return $?
        # Runtime syscalls and libc-ABI shims are emitted in the object; this
        # link requires neither a C library nor a dynamic loader.
        if [ -n "$_stdlib_archive" ]; then
            ld -static -e "$_entry" -z noexecstack --gc-sections -z start-stop-gc "$obj" --start-group "$_stdlib_archive" --end-group -o "$bin"
        else
            ld -static -e "$_entry" "$obj" -o "$bin"
        fi
    fi
}

# Every Windows link writes a fixed COFF TimeDateStamp instead of the link
# time, so two links of the same inputs are byte-identical (#9470). The stamp
# is TYPELISP_WINDOWS_LINK_TIMESTAMP, else SOURCE_DATE_EPOCH, else 0, passed as
# lld-link /timestamp:N, which changes no other byte. MSVC link.exe has no
# /timestamp; it gets /Brepro, which stamps a content hash and adds a REPRO
# debug directory entry. TYPELISP_WINDOWS_LINK_REPRO=1 selects /Brepro for
# lld-link too.
native_link_windows_determinism_arg() {
    _nl_stamp=${TYPELISP_WINDOWS_LINK_TIMESTAMP:-${SOURCE_DATE_EPOCH:-0}}
    case "$_nl_stamp" in
        "" | *[!0-9]*)
            echo "[native-link] TYPELISP_WINDOWS_LINK_TIMESTAMP / SOURCE_DATE_EPOCH must be a decimal integer" >&2
            return 2
            ;;
    esac
    _nl_linker=$(printf '%s\n' "${TYPELISP_WINDOWS_LINK_POSIX##*/}" | tr '[:upper:]' '[:lower:]')
    if [ "${TYPELISP_WINDOWS_LINK_REPRO:-}" = 1 ] || [ "$_nl_linker" = link.exe ] || [ "$_nl_linker" = link ]; then
        NL_WINDOWS_DETERMINISM_ARG=/Brepro
    else
        NL_WINDOWS_DETERMINISM_ARG=/timestamp:$_nl_stamp
    fi
}

# The internal linker's default manifest for the object at POSIX path $1, as a
# Windows path to a `.res` written beside it, so a hand link embeds what the
# driver's links embed. Empty for a published seed's object, whose runtime
# still carries its own manifest resource, or a missing object.
native_link_windows_manifest() {
    . "$ROOT/scripts/lib-pe-resources.sh"
    # No object (the link then fails on it) or a seed's own manifest: none.
    if [ ! -f "$1" ] || pe_object_has_resources "$1"; then
        return 0
    fi
    mkdir -p "$1.manifest" && pe_manifest_res "$1.manifest" &&
        to_windows_path "$1.manifest/manifest.res"
}

# Object, executable, archive and manifest paths are already in native Windows
# form; the manifest `.res` (native_link_windows_manifest) may be empty.
link_native_object_windows() {
    label=$1
    obj_win=$2
    bin_win=$3
    stdlib_archive_win=$4
    manifest_win=${5:-}
    opt_ref_arg=
    [ -z "$stdlib_archive_win" ] || opt_ref_arg=/OPT:REF
    native_link_windows_determinism_arg || return $?
    echo "[native-link] link $label with Windows COFF linker (freestanding: no CRT)" || return $?
    # Freestanding Win32: the backend emits its own entry (_tl_start) plus
    # kernel32-backed shims for the CRT-ABI symbols the runtime/stdlib use plus
    # the audited ntdll rooted-filesystem boundary, so the binary links against
    # no C runtime (no vcruntime140/ucrt/msvcrt).
    # /NODEFAULTLIB keeps link.exe from pulling a default CRT for the entry.
    MSYS2_ARG_CONV_EXCL='*' "$TYPELISP_WINDOWS_LINK_POSIX" \
        /NOLOGO \
        "$NL_WINDOWS_DETERMINISM_ARG" \
        ${opt_ref_arg:+"$opt_ref_arg"} \
        "$obj_win" \
        ${manifest_win:+"$manifest_win"} \
        ${stdlib_archive_win:+"$stdlib_archive_win"} \
        "/OUT:$bin_win" \
        /SUBSYSTEM:CONSOLE \
        /ENTRY:_tl_start \
        /NODEFAULTLIB \
        /DYNAMICBASE:NO \
        "/STACK:$NL_WINDOWS_STACK_RESERVE" \
        kernel32.lib \
        ntdll.lib
}

assemble_linux_assembly() {
    echo "[native-link] assemble $1 with as" || return $?
    as "$2" -o "$3"
}

assemble_and_link() {
    if [ "$NL_HOST_OS" = windows ]; then
        assemble_compiler_output_and_link "$@"
    else
        shift # compiler; the existing Linux callers use GNU as
        label=$1
        asm=$2
        obj=$3
        bin=$4
        assemble_linux_assembly "$label" "$asm" "$obj" || return $?
        link_compiler_output "$label" "$asm" "$obj" "$bin"
    fi
}

link_compiler_output() {
    _entry=_tl_start
    if [ "$NL_HOST_OS" = linux ]; then
        _entry=$(linux_entry_symbol_for_asm "$2") || return $?
    fi
    _stdlib_archive=$(native_link_find_stdlib_archive "$2")
    link_native_object "$1" "$3" "$4" "$_entry" "$_stdlib_archive"
}

assemble_compiler_output() {
    echo "[native-link] assemble $2 with TypeLisp" || return $?
    if [ "$NL_HOST_OS" = windows ]; then
        "$1" assemble "$3" -o "$4" --target windows-x86_64
    else
        "$1" assemble "$3" -o "$4"
    fi
}

assemble_compiler_output_and_link() {
    # ci_timing_run disables errexit, so forward assembly failures before linking.
    assemble_compiler_output "$1" "$2" "$3" "$4" || return $?
    link_compiler_output "$2" "$3" "$4" "$5"
}

windows_seed_has_assembler() {
    _seed_assemble_help=$("$1" assemble --help 2>/dev/null) || return 1
    case "$_seed_assemble_help" in
        *windows-x86_64*) return 0 ;;
        *) return 1 ;;
    esac
}

# Only the published bootstrap seed may predate the target assembler.
assemble_seed_output_and_link() {
    _seed=$1
    shift
    if [ "$NL_HOST_OS" = windows ] && ! windows_seed_has_assembler "$_seed"; then
        configure_windows_clang_env || return $?
        echo "[native-link] assemble $1 with clang (published seed)" || return $?
        "$TYPELISP_WINDOWS_CLANG_POSIX" --target=x86_64-pc-windows-msvc -c "$2" -o "$3" || return $?
        link_compiler_output "$@"
    elif [ "$NL_HOST_OS" = linux ] && ! "$_seed" assemble --help >/dev/null 2>&1; then
        command -v as >/dev/null 2>&1 || fail "the published bootstrap seed requires 'as'"
        assemble_and_link "$_seed" "$@"
    else
        assemble_compiler_output_and_link "$_seed" "$@"
    fi
}
