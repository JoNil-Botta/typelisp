#!/bin/sh
# With two arguments, inspect an existing PE and the public build driver's
# JSON events. The Windows gate also builds and runs the hermetic DNS peer.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
inspect() {
    image=$1
    events=$2
    work=$3
    jq -se '
        [.[] | select(.kind == "link-plan")] |
        length == 1 and .[0].target == "windows-x86_64" and .[0].inputs == []
    ' "$events" >/dev/null || {
        echo 'FAIL: expected one Windows link plan with zero declared native requirements' >&2
        return 1
    }
    llvm-readobj --coff-imports "$image" > "$work/imports.txt"
    awk '/^[[:space:]]*Name: / {
        dll = tolower($2)
        sub(/\r$/, "", dll)
        if (dll == "kernel32.dll") kernel = 1
        else if (dll != "ntdll.dll") {
            print "FAIL: unexpected resolver PE import", $2 > "/dev/stderr"
            bad = 1
        }
    }
    END { exit bad || !kernel }' "$work/imports.txt"
    for symbol in GetFileSizeEx CreateFileW GetFileType GetSystemDirectoryW GetHandleInformation \
        LoadLibraryExW GetProcAddress FreeLibrary QueryPerformanceCounter QueryPerformanceFrequency; do
        grep -F "Symbol: $symbol " "$work/imports.txt" >/dev/null || {
            echo "FAIL: missing resolver PE import $symbol" >&2
            return 1
        }
    done
}

work="$ROOT/target/exp/windows-resolver-pe"
mkdir -p "$work"
if [ "$#" -eq 2 ]; then
    inspect "$1" "$2" "$work"
    exit
fi
[ "$#" -eq 0 ] || { echo "usage: $0 [resolver.exe build.events]" >&2; exit 2; }
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_require_compiler
image="$work/resolver.exe"
"$COMPILER" build tests/integration/net_resolver_loopback.tl -o "$image" \
    --target windows-x86_64 --cfg windows --cfg target-windows --cfg os-windows \
    --opt-level 2 --stdlib-root "$ROOT/stdlib" --no-prebuilt-stdlib \
    --message-format json > "$work/build.events" || { cat "$work/build.events" >&2; exit 1; }
inspect "$image" "$work/build.events" "$work"
status=0
"$image" || status=$?
[ "$status" -eq 42 ] || { echo "FAIL: resolver loopback exited $status" >&2; exit 1; }
