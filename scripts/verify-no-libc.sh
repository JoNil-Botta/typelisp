#!/usr/bin/env sh
set -eu

# verify-no-libc.sh - guard that the compiler and the programs it builds depend
# on NO C runtime. On Linux that means no dynamic libc (the binary is fully
# static, no DT_NEEDED, no interpreter); on Windows that means no
# vcruntime140 / ucrtbase / api-ms-win-crt-* / msvcrt imports (only the audited
# kernel32 and ntdll system DLLs). A regression here means someone reintroduced a
# libc/CRT dependency (e.g. a new stdlib FFI to a libc symbol, or a backend
# helper that calls the CRT instead of a syscall / Win32 API).
#
# Usage: verify-no-libc.sh
#   TYPELISP_BIN  path to the compiler under test (else the published stage0).

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *)
        echo "no-libc verification is unsupported on this host" >&2
        exit 1
        ;;
esac

. "$ROOT/scripts/lib-native-link.sh"
. "$ROOT/scripts/lib-network-artifacts.sh"
gate_compiler
gate_require_compiler

WORKDIR="$ROOT/target/no-libc-verify"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

inspect_linux() {
    _bin=$1
    _label=$2
    _deps=$(readelf -d "$_bin" 2>/dev/null | grep -E 'NEEDED' || true)
    _interp=$(readelf -l "$_bin" 2>/dev/null | grep -E 'interpreter' || true)
    if [ -n "$_deps" ] || [ -n "$_interp" ]; then
        echo "FAIL [$_label]: depends on a shared library / dynamic loader (expected freestanding static):" >&2
        [ -n "$_deps" ] && printf '%s\n' "$_deps" | sed 's/^/  /' >&2
        [ -n "$_interp" ] && printf '%s\n' "$_interp" | sed 's/^/  /' >&2
        return 1
    fi
    echo "ok [$_label]: no NEEDED libraries, no interpreter (freestanding)"
}

inspect_static_elf() (
    bin=$1
    LC_ALL=C readelf -lW "$bin" >"$bin.phdr" && LC_ALL=C readelf -dW "$bin" >"$bin.dynamic" &&
        nm -P --defined-only "$bin" >"$bin.symbols" &&
        nm -u "$bin" >"$bin.undefined" || exit 1
    if ! grep -Eq '^[[:space:]]*LOAD[[:space:]]' "$bin.phdr" ||
        grep -Eq '^[[:space:]]*(INTERP|DYNAMIC)[[:space:]]' "$bin.phdr" ||
        grep -q '(NEEDED)' "$bin.dynamic" || [ -s "$bin.undefined" ] ||
        [ ! -s "$bin.symbols" ]; then
        echo "FAIL [$bin]: expected static ELF with a symbol table and no undefined symbols" >&2
        exit 1
    fi
    # The final symbol table admits TypeLisp's code, globals, abort-site
    # boundaries and entry point. This also catches statically linked CRT/NSS.
    awk '$1 !~ /^(_tl_|tl_|__tl_|\.L_tl_|__start_tl_abort_sites$|__stop_tl_abort_sites$|main$)/ {
             print "FAIL [Linux ELF]: unexpected native symbol " $1; bad=1
         } END { exit bad }' "$bin.symbols" || exit 1
)

inspect_linux_socket_core() (
    bin="$WORKDIR/linux-socket-core"
    build_linux_network tests/no-libc/linux_socket_core.tl "$bin" || exit 1
    status=0
    "$bin" || status=$?
    [ "$status" -eq 42 ] || { echo "FAIL [Linux socket core]: exit $status" >&2; exit 1; }
    echo "ok [Linux socket core]: static ELF, empty native link plan, descriptor and poll smoke"
)

# Inspect the optimized, garbage-collected resolver executable. Save each
# tool's output separately so an inspection failure cannot look like no imports.
inspect_linux_resolver() (
    bin="$WORKDIR/linux-resolver"
    build_linux_network tests/no-libc/linux_resolver.tl "$bin" || exit 1
    # resolve-plan! walks search candidates and combines the address families.
    # This work remains in the linked image when O2 inlines the public entry,
    # and live-operation + direct syscall/address helpers remain when O2
    # absorbs sole-call sret helpers (net_linux_dispatch, net_linux_sys_transfer)
    # into their sole callers.
    for symbol in net_resolver_linux_open_system net_resolver_config_linux_system_source \
        net_resolver_resolve_plan_bang net_linux_now_ms net_linux_sys_resolver_random_step \
        net_resolver_query_udp_io net_resolver_query_tcp_io \
        net_linux_live_operation net_linux_sys_native_address net_linux_sys_decode \
        net_linux_core_host net_linux_core_host_raw; do
        if ! grep -Eq "^_tl_.*_stdlib_$symbol [tT] " "$bin.symbols"; then
            echo "FAIL [Linux resolver]: missing live code for $symbol" >&2
            exit 1
        fi
    done
    if ! grep -Eq "^(_tl_.*_stdlib_net_linux_dispatch|_tl___tl_lambda_stdlib_net_linux_stdlib_net_linux_adapter_with_host_0) [tT] " "$bin.symbols"; then
        echo "FAIL [Linux resolver]: missing live code for net_linux_dispatch" >&2
        exit 1
    fi
    status=0
    "$bin" proof.test || status=$?
    [ "$status" -eq 42 ] || { echo "FAIL [Linux resolver]: fixture exited $status" >&2; exit 1; }
    echo "ok [Linux resolver]: $(wc -c <"$bin") bytes, empty native link plan, system and UDP/TCP paths retained"
)

build_linux_network() (
    bin=$2
    "$COMPILER" build "$1" -o "$bin" \
        --target linux-x86_64 --opt-level 2 --stdlib-root "$ROOT/stdlib" \
        --no-prebuilt-stdlib --message-format json >"$bin.events" || {
        cat "$bin.events" >&2
        exit 1
    }
    require_empty_network_link_plan linux-x86_64 <"$bin.events" || exit 1
    inspect_static_elf "$bin"
)

inspect_linux_loopback() (
    transport=$1
    bin="$WORKDIR/linux-$transport"
    build_linux_network "tests/integration/net_linux_$transport.tl" "$bin" || exit 1
    status=0
    "$bin" || status=$?
    [ "$status" -eq 42 ] || { echo "FAIL [Linux $transport]: fixture exited $status" >&2; exit 1; }
    echo "ok [Linux $transport]: static ELF, empty native link plan, loopback passed"
)

inspect_windows() {
    _bin=$1
    _label=$2
    # The freestanding runtime admits only kernel32 and the narrow ntdll
    # NtCreateFile boundary. Anything else (a CRT DLL, advapi32, ole32, ...)
    # is a regression.
    _dlls=$(llvm-readobj --coff-imports "$_bin" 2>/dev/null \
        | grep -iE 'Name:.*\.dll' | sed -E 's/.*Name:[[:space:]]*//' | tr -d '\r')
    _bad=$(printf '%s\n' "$_dlls" | grep -ivE '^(kernel32|ntdll)\.dll$' | grep -vE '^$' || true)
    if [ -n "$_bad" ]; then
        echo "FAIL [$_label]: imports a DLL other than kernel32.dll/ntdll.dll:" >&2
        printf '%s\n' "$_bad" | sed 's/^/  /' >&2
        return 1
    fi
    echo "ok [$_label]: audited kernel32.dll/ntdll.dll set only"
}

build_probe() {
    _target=$1
    _out=$2
    "$COMPILER" build "$ROOT/tests/no-libc/probe.tl" -o "$_out" \
        --target "$_target" --stdlib-root "$ROOT/stdlib" >"$WORKDIR/build.out" 2>&1 || {
        echo "FAIL: building the no-libc probe failed:" >&2
        sed 's/^/  /' "$WORKDIR/build.out" >&2
        return 1
    }
}

inspect_resolver_config() {
    _clang=$(find_clang) || return 1
    scripts/verify-windows-resolver-sdk.sh "$_clang" || return 1
    _resolver="$WORKDIR/resolver.exe"
    "$COMPILER" build tests/integration/windows_resolver_config.tl -o "$_resolver" \
        --target windows-x86_64 --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
        --message-format json >"$_resolver.events" || { cat "$_resolver.events" >&2; return 1; }
    require_empty_network_link_plan windows-x86_64 <"$_resolver.events" || return 1
    llvm-readobj --coff-imports "$_resolver" > "$WORKDIR/resolver-imports.txt" || return 1
    require_kernel32_network_imports <"$WORKDIR/resolver-imports.txt" || return 1
    for _symbol in LoadLibraryExW GetModuleFileNameW CompareStringOrdinal GetProcAddress \
        FreeLibrary GetLastError GetSystemDirectoryW CreateFileW GetFileType GetFileSizeEx ReadFile CloseHandle; do
        grep -F "Symbol: $_symbol " "$WORKDIR/resolver-imports.txt" >/dev/null || {
            echo "FAIL [resolver PE]: missing $_symbol" >&2
            return 1
        }
    done
    if grep -E 'Symbol: (GetAdaptersAddresses|GetNetworkParams|DnsQuery_A|GetAddrInfoW|LoadLibraryA|GetSystemDirectoryA|CreateFileA|GetFileSize) ' "$WORKDIR/resolver-imports.txt"; then
        echo "FAIL [resolver PE]: unexpected resolver or file import" >&2
        return 1
    fi
}

# Make the fixture's typed C entries discoverable through GetProcAddress on
# its own image. It replaces a private table in this one process, then restores
# it before releasing the lease. Production PEs export none of these entries.
link_injected_sockets() (
    cd "$WORKDIR" || exit 1
    set -- lld-link -subsystem:console -entry:_tl_start -nodefaultlib -stack:268435456
    case "$_stem" in
        windows-udp-injected)
            for entry in socket ioctl set bind close peer receive send get select error duplicate startup cleanup; do
                set -- "$@" "-export:udp_test_$entry"
            done
            for entry in connect listen accept read write shutdown; do
                set -- "$@" "-export:tcp_test_$entry"
            done
            ;;
        windows-socket-core-injected)
            for entry in startup cleanup socket ioctl error close bind listen accept select; do
                set -- "$@" "-export:core_test_$entry"
            done
            ;;
    esac
    # The driver's default manifest (scripts/lib-pe-resources.sh).
    . "$ROOT/scripts/lib-pe-resources.sh"
    mkdir -p "$_stem.manifest" && pe_manifest_res "$_stem.manifest" || exit 1
    "$@" "-out:$_stem.exe" "$_stem.obj" "$_stem.manifest/manifest.res" kernel32.lib ntdll.lib || exit 1
    status=0
    "./$_stem.exe" || status=$?
    if [ "$status" -ne 42 ]; then
        echo "FAIL [$_stem]: expected exit 42, got $status" >&2
        exit 1
    fi
)

inspect_winsock_capability() {
    _source_row=$1
    _stem=$(basename "$_source_row" .tl | tr _ -)
    _exe="$WORKDIR/$_stem.exe"
    _source="$ROOT/$_source_row"
    _obj="$WORKDIR/$_stem.obj"
    _asm="$WORKDIR/$_stem.s"
    # Batch row paths are read from the file by the compiler, so MSYS cannot
    # translate POSIX absolute paths inside it. Keep them relative to ROOT.
    _obj_row=target/no-libc-verify/$_stem.obj
    _asm_row=target/no-libc-verify/$_stem.s
    printf '%s|%s|%s\n' "$_source_row" "$_obj_row" "$_asm_row" \
        >"$WORKDIR/winsock-batch.list"
    # The object audit below covers the stdlib Winsock loader, so compile it
    # from source instead of leaving it in the prebuilt libstdlib.a; the PE
    # builds after it still link the prebuilt archive.
    "$COMPILER" compile --batch "$WORKDIR/winsock-batch.list" \
        --windows-coff-plan "$WORKDIR/winsock-batch.plan" \
        --target windows-x86_64 --opt-level 2 --stdlib-root "$ROOT/stdlib" \
        --no-prebuilt-stdlib \
        >"$WORKDIR/winsock-compile.out" 2>&1 || {
        echo "FAIL: compiling the Winsock capability fixture failed:" >&2
        sed 's/^/  /' "$WORKDIR/winsock-compile.out" >&2
        return 1
    }
    printf '%s|coff-object|%s|none|none\n' \
        "$_source_row" "$_obj_row" >"$WORKDIR/winsock-batch.expected"
    if ! cmp "$WORKDIR/winsock-batch.expected" "$WORKDIR/winsock-batch.plan" \
        >/dev/null || [ ! -s "$_obj" ] || [ -e "$_asm" ]; then
        echo "FAIL [winsock object]: expected COFF batch object" >&2
        cat "$WORKDIR/winsock-batch.plan" >&2
        return 1
    fi
    llvm-readobj --symbols "$_obj" >"$WORKDIR/winsock-objects.txt" || return 1

    # The COFF batch object must refer only to kernel32 loader
    # entries. String literals containing export names are allowed; unresolved
    # object symbols with those names would request static Winsock linkage.
    for _symbol in LoadLibraryExW GetModuleFileNameW GetSystemDirectoryW \
        CompareStringOrdinal GetProcAddress FreeLibrary GetLastError; do
        if ! grep -F "Name: $_symbol" "$WORKDIR/winsock-objects.txt" >/dev/null; then
            echo "FAIL [winsock object]: missing kernel32 loader symbol $_symbol" >&2
            return 1
        fi
    done
    if grep -iE 'Name: (WSAStartup|WSACleanup|WSAGetLastError|WSASocketW|closesocket|ioctlsocket|bind|listen|accept|connect|getsockname|getpeername|recv|send|recvfrom|sendto|shutdown|getsockopt|setsockopt|select|WSADuplicateSocketW)$' \
        "$WORKDIR/winsock-objects.txt" >/dev/null; then
        echo "FAIL [winsock object]: direct Winsock symbol" >&2
        return 1
    fi

    if [ "$_stem" = windows-udp-injected ] || [ "$_stem" = windows-socket-core-injected ]; then
        link_injected_sockets || return 1
    else
        "$COMPILER" build "$_source" -o "$_exe" \
            --target windows-x86_64 --opt-level 2 --stdlib-root "$ROOT/stdlib" \
            --message-format json >"$_exe.events" || {
            echo "FAIL: building the Winsock capability PE failed:" >&2
            sed 's/^/  /' "$_exe.events" >&2
            return 1
        }
    fi
    _imports="$_exe.imports"
    llvm-readobj --coff-imports "$_exe" >"$_imports" || return 1
    case "$_stem" in
        windows-tcp-loopback | windows-udp-loopback)
            require_empty_network_link_plan windows-x86_64 <"$_exe.events" || return 1
            require_kernel32_network_imports <"$_imports" || return 1
            echo "ok [$_stem]: Kernel32-only PE and empty native link plan"
            ;;
        *) inspect_windows "$_exe" "winsock PE" || return 1 ;;
    esac
    for _symbol in LoadLibraryExW GetModuleFileNameW GetSystemDirectoryW \
        CompareStringOrdinal GetProcAddress FreeLibrary GetLastError; do
        if ! grep -F "Symbol: $_symbol" "$_imports" >/dev/null; then
            echo "FAIL [winsock PE]: missing kernel32 loader import $_symbol" >&2
            return 1
        fi
    done
    # Static Winsock linkage in any spelling the toolchain accepts: a linker
    # library name or flag, or the language's own extern link metadata.
    _static_ws2='ws2_32\.lib|[-]lws2_32|/defaultlib:ws2_32|:link-lib[[:space:]]+"ws2_32|:link-arg[[:space:]]+"[^"]*ws2_32'
    for _probe in 'ws2_32.lib' '-lws2_32' '/DEFAULTLIB:ws2_32' \
        '(:link-lib "Ws2_32")' '(:link-arg "/defaultlib:ws2_32.lib")'; do
        if ! printf '%s\n' "$_probe" | grep -iE "$_static_ws2" >/dev/null; then
            echo "FAIL [winsock source/package]: pattern misses $_probe" >&2
            return 1
        fi
    done
    if grep -iE "$_static_ws2" \
        "$ROOT/stdlib/net_windows_winsock.tl" "$ROOT/stdlib/net_windows_socket.tl" \
        "$ROOT/stdlib/net_windows_udp.tl" "$ROOT/stdlib/net_windows_tcp.tl" \
        "$ROOT/stdlib/net_windows.tl" "$ROOT/typelisp.pkg" >/dev/null; then
        echo "FAIL [winsock source/package]: requests static Winsock linkage" >&2
        return 1
    fi
    inspect_socket_inheritance "$_stem" "$_exe" "$WORKDIR/winsock-objects.txt" || return 1
    echo "ok [winsock capability]: COFF and PE use kernel32 loader imports without static Winsock linkage"
}

inspect_socket_inheritance() (
    case "$1" in
        windows-tcp-loopback | windows-udp-loopback | windows-socket-core-injected) ;;
        *) exit 0 ;;
    esac
    _socket_imports="$2.inheritance-imports"
    llvm-readobj --coff-imports "$2" >"$_socket_imports" || exit 1
    if grep -Eq 'Name: (__imp_)?SetHandleInformation$' "$3" ||
        grep -Eq 'Symbol: SetHandleInformation ' "$_socket_imports"; then
        echo "FAIL [$1]: socket setup must not mutate inheritance" >&2
        exit 1
    fi
    if ! grep -Eq 'Name: (__imp_)?GetHandleInformation$' "$3" ||
        ! grep -Eq 'Symbol: GetHandleInformation ' "$_socket_imports"; then
        echo "FAIL [$1]: missing native socket handle verification" >&2
        exit 1
    fi
)

# Cross-check the private x64 layout against the headers used by this runner.
inspect_udp_abi() {
    _abi_clang=$(find_clang) || return 1
    "$_abi_clang" --target=x86_64-pc-windows-msvc -x c -fsyntax-only - <<'ORACLE'
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <limits.h>
#include <stddef.h>
_Static_assert(sizeof(SOCKET) == 8 && (SOCKET)-1 > 0 &&
               INVALID_SOCKET == (SOCKET)-1 && SOCKET_ERROR == -1, "SOCKET");
_Static_assert(sizeof(int) == 4 && INT_MAX == 2147483647 && sizeof(u_long) == 4 &&
               (u_long)-1 > 0 && sizeof(u_short) == 2, "lengths and option widths");
_Static_assert(sizeof(HANDLE) == 8 && sizeof(BOOL) == 4 && (BOOL)-1 < 0 &&
               sizeof(DWORD) == 4 && (DWORD)-1 > 0 &&
               sizeof(LONG) == 4 && (LONG)-1 < 0 && HANDLE_FLAG_INHERIT == 1,
               "kernel handle information and timeval widths");
_Static_assert(sizeof(SOCKADDR_IN) == 16 && _Alignof(SOCKADDR_IN) == 4 &&
               offsetof(SOCKADDR_IN, sin_family) == 0 && offsetof(SOCKADDR_IN, sin_port) == 2 &&
               offsetof(SOCKADDR_IN, sin_addr) == 4 && offsetof(SOCKADDR_IN, sin_zero) == 8, "IPv4");
_Static_assert(sizeof(SOCKADDR_IN6) == 28 && _Alignof(SOCKADDR_IN6) == 4 &&
               offsetof(SOCKADDR_IN6, sin6_family) == 0 && offsetof(SOCKADDR_IN6, sin6_port) == 2 &&
               offsetof(SOCKADDR_IN6, sin6_flowinfo) == 4 && offsetof(SOCKADDR_IN6, sin6_addr) == 8 &&
               offsetof(SOCKADDR_IN6, sin6_scope_id) == 24, "IPv6");
_Static_assert(sizeof(fd_set) == 520 && _Alignof(fd_set) == 8 &&
               offsetof(fd_set, fd_count) == 0 && sizeof(((fd_set *)0)->fd_count) == 4 &&
               offsetof(fd_set, fd_array) == 8 && FD_SETSIZE == 64, "select set");
_Static_assert(sizeof(struct timeval) == 8 && _Alignof(struct timeval) == 4 &&
               offsetof(struct timeval, tv_sec) == 0 && offsetof(struct timeval, tv_usec) == 4,
               "timeval");
_Static_assert(sizeof(WSAPROTOCOL_INFOW) == 628 && _Alignof(WSAPROTOCOL_INFOW) == 4 &&
               offsetof(WSAPROTOCOL_INFOW, iAddressFamily) == 76 &&
               offsetof(WSAPROTOCOL_INFOW, iSocketType) == 88 && offsetof(WSAPROTOCOL_INFOW, iProtocol) == 92,
               "duplicate protocol information");
_Static_assert((unsigned)FIONBIO == 0x8004667eU && WSA_FLAG_OVERLAPPED == 1 &&
               WSA_FLAG_NO_HANDLE_INHERIT == 128 && FROM_PROTOCOL_INFO == -1, "socket configuration");
_Static_assert(AF_INET == 2 && AF_INET6 == 23 && SOCK_DGRAM == 2 && IPPROTO_UDP == 17 &&
               MSG_PEEK == 2 && WSAEMSGSIZE == 10040, "datagram");
_Static_assert(SOCK_STREAM == 1 && IPPROTO_TCP == 6 && TCP_NODELAY == 1 &&
               SD_RECEIVE == 0 && SD_SEND == 1 && SD_BOTH == 2, "stream");
_Static_assert(SOL_SOCKET == 65535 && SO_BROADCAST == 32 && SO_ERROR == 4103 &&
               IPPROTO_IP == 0 && IPPROTO_IPV6 == 41 && IP_TTL == 4 &&
               IPV6_UNICAST_HOPS == 4 && IPV6_V6ONLY == 27, "socket options");
ORACLE
}

inspect_winsock_shadow() {
    command -v lld-link >/dev/null 2>&1 || {
        echo "FAIL [winsock shadow]: lld-link is required" >&2
        return 1
    }
    _shadow_clang=$(find_clang) || {
        echo "FAIL [winsock shadow]: clang is required" >&2
        return 1
    }
    cat >"$WORKDIR/winsock-shadow.c" <<'SHADOW_C'
/* A freestanding application-directory shadow used only by this gate. */
__declspec(dllexport) int WSAStartup(unsigned short version, void *data) {
    (void)version;
    (void)data;
    return 10093;
}
__declspec(dllexport) int typelisp_shadow_marker(void) {
    return 7549;
}
SHADOW_C
    "$_shadow_clang" --target=x86_64-pc-windows-msvc -c \
        "$WORKDIR/winsock-shadow.c" \
        -o "$WORKDIR/winsock-shadow.obj" || return 1
    (
        cd "$WORKDIR"
        MSYS2_ARG_CONV_EXCL='*' lld-link /NOLOGO /DLL /NOENTRY /NODEFAULTLIB \
            winsock-shadow.obj /OUT:Ws2_32.dll
    ) || return 1
    "$COMPILER" build "$ROOT/tests/integration/winsock_shadow_identity.tl" \
        -o "$WORKDIR/winsock-shadow.exe" --target windows-x86_64 \
        --opt-level 2 --stdlib-root "$ROOT/stdlib" \
        >"$WORKDIR/winsock-shadow-build.out" 2>&1 || {
        echo "FAIL: building the preloaded Winsock shadow fixture failed:" >&2
        sed 's/^/  /' "$WORKDIR/winsock-shadow-build.out" >&2
        return 1
    }
    _shadow_status=0
    (cd "$WORKDIR" && ./winsock-shadow.exe) || _shadow_status=$?
    case "$_shadow_status" in
        42) echo "ok [winsock shadow]: non-System32 preloaded module rejected" ;;
        43) echo "ok [winsock shadow]: published module verified as System32" ;;
        *)
            echo "FAIL [winsock shadow]: identity fixture exited $_shadow_status" >&2
            return 1
            ;;
    esac
    # Without a preload, the same shadow sits in the application directory,
    # the current directory and PATH. The System32-only load must still pick
    # the real module: the capability smoke verifies its identity, and the
    # shadow's WSAStartup fails, so any other selection cannot exit 42.
    _unloaded_status=0
    (cd "$WORKDIR" && PATH="$WORKDIR:$PATH" ./winsock-capability.exe) \
        >"$WORKDIR/winsock-shadow-unloaded.out" 2>&1 || _unloaded_status=$?
    if [ "$_unloaded_status" -ne 42 ]; then
        echo "FAIL [winsock shadow]: capability smoke beside an unloaded shadow exited $_unloaded_status" >&2
        sed 's/^/  /' "$WORKDIR/winsock-shadow-unloaded.out" >&2
        return 1
    fi
    echo "ok [winsock shadow]: application-directory, CWD and PATH shadow never selected"
}

measure_winsock_capability() {
    _exe="$WORKDIR/winsock-capability-measure.exe"
    "$COMPILER" build "$ROOT/tests/integration/winsock_capability_measure.tl" \
        -o "$_exe" --target windows-x86_64 --opt-level 2 \
        --stdlib-root "$ROOT/stdlib" >"$WORKDIR/winsock-measure-build.out" 2>&1 || {
        echo "FAIL: building the Winsock capability measurement failed:" >&2
        sed 's/^/  /' "$WORKDIR/winsock-measure-build.out" >&2
        return 1
    }
    inspect_windows "$_exe" "winsock measurement PE" || return 1
    _measure_status=0
    "$_exe" >"$WORKDIR/winsock-measure.out" 2>&1 || _measure_status=$?
    if [ "$_measure_status" -ne 42 ]; then
        echo "FAIL [winsock measurement]: exited $_measure_status" >&2
        sed 's/^/  /' "$WORKDIR/winsock-measure.out" >&2
        return 1
    fi
    sed 's/^/[winsock measurement] /' "$WORKDIR/winsock-measure.out"
}

check_network_artifact_rejections "$HOST_OS-x86_64"
rc=0
if [ "$HOST_OS" = linux ]; then
    inspect_linux_loopback tcp || rc=1
    inspect_linux_loopback udp || rc=1
    inspect_linux "$COMPILER" "compiler" || rc=1
    PROBE="$WORKDIR/probe"
    build_probe linux-x86_64 "$PROBE" || rc=1
    inspect_linux_resolver || rc=1
    inspect_linux_socket_core || rc=1
    [ "$rc" -eq 0 ] && { inspect_linux "$PROBE" "probe" || rc=1; }
    [ "$rc" -eq 0 ] && { "$PROBE" >/dev/null 2>&1 || true; }
else
    command -v llvm-readobj >/dev/null 2>&1 || {
        echo "no-libc verification requires llvm-readobj on Windows" >&2
        exit 1
    }
    inspect_windows "$COMPILER" "compiler" || rc=1
    PROBE="$WORKDIR/probe.exe"
    build_probe windows-x86_64 "$PROBE" || rc=1
    [ "$rc" -eq 0 ] && { inspect_windows "$PROBE" "probe" || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_resolver_config || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_winsock_capability tests/integration/winsock_capability.tl || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_winsock_capability tests/integration/windows_tcp_loopback.tl || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_winsock_capability tests/integration/windows_udp_loopback.tl || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_winsock_capability tests/no-libc/windows_udp_injected.tl || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_winsock_capability tests/no-libc/windows_socket_core_injected.tl || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_udp_abi || rc=1; }
    [ "$rc" -eq 0 ] && { inspect_winsock_shadow || rc=1; }
    [ "$rc" -eq 0 ] && { measure_winsock_capability || rc=1; }
fi

if [ "$rc" -ne 0 ]; then
    echo "no-libc guard FAILED" >&2
    exit 1
fi
echo "no-libc guard passed"
