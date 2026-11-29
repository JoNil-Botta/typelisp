#!/usr/bin/env sh
set -eu

# build-stdlib-sysroot.sh - build the prebuilt stdlib sysroot (`stdlib.tli` +
# `libstdlib.a`) from a single checked pass of the embedded stdlib.
#
# usage:
#   scripts/build-stdlib-sysroot.sh <compiler> <out-dir> \
#       [--target <linux-x86_64|windows-x86_64>] [--opt-level <0|1|2>] [--jobs <N>]

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
. "$ROOT/scripts/lib-ci-compiler-artifact.sh"
. "$ROOT/scripts/lib-bounded-pool.sh"

usage() {
    cat >&2 <<'EOF'
usage: scripts/build-stdlib-sysroot.sh <compiler> <out-dir> [options]

Builds <out-dir>/lib/<triple>/stdlib.tli and <out-dir>/lib/<triple>/libstdlib.a
from a single typecheck + lower pass over the embedded stdlib.

Options:
  --target <linux-x86_64|windows-x86_64>  Target platform (default: host target)
  --opt-level <0|1|2>                     Optimization level (default: 2)
  --jobs <N>                              Legacy assembly job limit; archive assembly now runs in one process
EOF
}

if [ "$#" -lt 2 ]; then
    usage
    exit 2
fi

COMPILER=$1
OUT_DIR=$2
shift 2

TARGET=$NL_BOOTSTRAP_TARGET
OPT_LEVEL=2
JOBS=${TYPELISP_SYSROOT_JOBS:-}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --target)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            TARGET=$2
            shift 2
            ;;
        --opt-level)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            OPT_LEVEL=$2
            shift 2
            ;;
        --jobs)
            [ "$#" -ge 2 ] || { usage; exit 2; }
            JOBS=$2
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "build-stdlib-sysroot: unexpected argument: $1" >&2
            usage
            exit 2
            ;;
    esac
done

case "$TARGET" in
    linux-x86_64)
        TRIPLE=x86_64-unknown-linux-gnu
        ;;
    windows-x86_64)
        TRIPLE=x86_64-pc-windows-msvc
        ;;
    *)
        echo "build-stdlib-sysroot: unsupported target: $TARGET" >&2
        exit 2
        ;;
esac

case "$OPT_LEVEL" in
    0 | 1 | 2) ;;
    *)
        echo "build-stdlib-sysroot: unsupported opt-level: $OPT_LEVEL" >&2
        exit 2
        ;;
esac

: "${JOBS:=1}"
case "$JOBS" in
    '' | *[!0-9]* | 0*)
        echo "build-stdlib-sysroot: --jobs must be a positive integer: $JOBS" >&2
        exit 2
        ;;
esac

case "$COMPILER" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac
case "$OUT_DIR" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) OUT_DIR="$ROOT/$OUT_DIR" ;;
esac

if [ ! -x "$COMPILER" ]; then
    echo "build-stdlib-sysroot: compiler is not executable: $COMPILER" >&2
    exit 1
fi

# Configure host toolchain for building the host-runnable builder tool.
configure_toolchain linker-only

# Query target compiler's producer identity so stdlib.tli matches it exactly.
if PRODUCER_IDENTITY=$("$COMPILER" --producer-identity 2>/dev/null); then
    PRODUCER_IDENTITY=$(printf '%s' "$PRODUCER_IDENTITY" | tr -d '\r\n')
else
    PRODUCER_IDENTITY=unknown
fi
if [ -z "$PRODUCER_IDENTITY" ]; then
    echo "build-stdlib-sysroot: compiler reported empty producer identity: $COMPILER" >&2
    exit 1
fi

# Include embedded-stdlib-tlci in the host builder tool when building for the
# host target and the canonical embedded TLCI image is present.
TLCI_CFG_ARGS=
TLCI_HASH=none
if [ "$TARGET" = "$NL_BOOTSTRAP_TARGET" ] &&
    [ "${TYPELISP_SYSROOT_NO_TLCI:-0}" != 1 ] &&
    [ -s "$ROOT/target/embedded-stdlib-tlci/stdlib.tlci" ] &&
    [ -s "$ROOT/target/embedded-stdlib-tlci/stdlib.tlci.tlch" ] &&
    [ -s "$ROOT/target/embedded-stdlib-tlci/source-hash.txt" ]; then
    TLCI_CFG_ARGS="--cfg embedded-stdlib-tlci"
    TLCI_HASH=$(ci_compiler_artifact_sha256_stdin < "$ROOT/target/embedded-stdlib-tlci/stdlib.tlci")
fi

# Cache the compiled host builder tool under target/build-stdlib-sysroot/tools.
TOOL_SOURCE="tools/build-stdlib-sysroot/main.tl"
TOOL_SOURCE_HASHES=$(
    find -L "$ROOT/tools/build-stdlib-sysroot" "$ROOT/stdlib" "$ROOT/src" \
        -type f -exec sha256sum -- {} +
)
TOOL_SOURCE_HASH=$(printf '%s\n' "$TOOL_SOURCE_HASHES" | LC_ALL=C sort | ci_compiler_artifact_sha256_stdin)
COMPILER_HASH=$(ci_compiler_artifact_sha256_stdin < "$COMPILER")
TOOL_KEY=$(printf '%s\n' "$COMPILER_HASH" "$TOOL_SOURCE_HASH" "$NL_HOST_OS" "$TLCI_HASH" "tool-opt-1-owned-archive-v1" |
    ci_compiler_artifact_sha256_stdin)
TOOL_CACHE="$ROOT/target/build-stdlib-sysroot/tools/$TOOL_KEY"
BUILDER_BIN="$TOOL_CACHE/build-stdlib-sysroot$NL_BIN_EXT"

if [ ! -x "$BUILDER_BIN" ]; then
    # The builder compile runs for minutes; a lane that waits on this cache
    # while another lane compiles the same tool must not give up on the lock.
    BOUNDED_POOL_LOCK_SECONDS=900
    mkdir -p "$TOOL_CACHE/lock"
    bounded_pool_lock "$TOOL_CACHE/lock"
    TOOL_LOCK_HELD=1
    TOOL_TEMP=
    cleanup_tool_build() {
        if [ -n "$TOOL_TEMP" ]; then
            rm -rf -- "$TOOL_TEMP"
            TOOL_TEMP=
        fi
        if [ "$TOOL_LOCK_HELD" -eq 1 ]; then
            TOOL_LOCK_HELD=0
            bounded_pool_unlock "$TOOL_CACHE/lock"
        fi
    }
    trap cleanup_tool_build EXIT
    trap 'exit 1' HUP INT TERM
    if [ ! -x "$BUILDER_BIN" ]; then
        TOOL_TEMP=$(mktemp -d "$TOOL_CACHE/.build.XXXXXX")
        echo "[build-stdlib-sysroot] compiling builder tool ($NL_BOOTSTRAP_TARGET)"
        TYPELISP_SYSROOT=none "$COMPILER" compile "$TOOL_SOURCE" \
            -o "$TOOL_TEMP/builder.s" \
            --target "$NL_BOOTSTRAP_TARGET" \
            $(native_target_cfg_args) \
            --stdlib-root stdlib --stdlib-root src \
            --opt-level 1 \
            $TLCI_CFG_ARGS
        assemble_compiler_output_and_link "$COMPILER" "build-stdlib-sysroot" \
            "$TOOL_TEMP/builder.s" \
            "$TOOL_TEMP/builder.$NL_OBJ_EXT" \
            "$TOOL_TEMP/builder$NL_BIN_EXT"
        mv -- "$TOOL_TEMP/builder$NL_BIN_EXT" "$BUILDER_BIN"
    fi
    cleanup_tool_build
    trap - EXIT HUP INT TERM
fi

DEST_DIR="$OUT_DIR/lib/$TRIPLE"
mkdir -p "$DEST_DIR"
WORKDIR=$(mktemp -d "$DEST_DIR/.stage.XXXXXX")
trap 'rm -rf -- "$WORKDIR"' EXIT HUP INT TERM

ASM_DIR="$WORKDIR/asm"
MANIFEST="$WORKDIR/manifest.txt"
TLI_TMP="$WORKDIR/stdlib.tli"
LIB_TMP="$WORKDIR/libstdlib.a"
mkdir -p "$ASM_DIR"

echo "[build-stdlib-sysroot] lowering and emitting per-module assembly ($TARGET, opt-level $OPT_LEVEL, producer=$PRODUCER_IDENTITY)"
"$BUILDER_BIN" "$TLI_TMP" "$ASM_DIR" "$MANIFEST" "$TARGET" "$OPT_LEVEL" "$PRODUCER_IDENTITY"

[ -s "$TLI_TMP" ] || fail "build-stdlib-sysroot: builder emitted no stdlib.tli"
[ -s "$MANIFEST" ] || fail "build-stdlib-sysroot: builder emitted empty module manifest"

echo "[build-stdlib-sysroot] assembling and archiving deterministic libstdlib.a ($TARGET)"
"$BUILDER_BIN" --archive "$TARGET" "$ASM_DIR" "$MANIFEST" "$LIB_TMP"

[ -s "$LIB_TMP" ] || fail "build-stdlib-sysroot: archiver emitted empty libstdlib.a"
chmod 0644 "$TLI_TMP" "$LIB_TMP" 2>/dev/null || true

if [ "$TARGET" = linux-x86_64 ] && command -v nm >/dev/null 2>&1; then
    DOTL_UNDEF=$(nm -u "$LIB_TMP" 2>/dev/null | grep -E '(^|[[:space:]])\.L_' || true)
    if [ -n "$DOTL_UNDEF" ]; then
        printf '%s\n' "$DOTL_UNDEF" | head -n 20 >&2
        fail "build-stdlib-sysroot: archive contains undefined assembler-local .L_* symbols"
    fi
elif [ "$TARGET" = windows-x86_64 ] && command -v llvm-nm >/dev/null 2>&1; then
    DOTL_UNDEF=$(llvm-nm -u "$LIB_TMP" 2>/dev/null | grep -E '(^|[[:space:]])\.L_' || true)
    if [ -n "$DOTL_UNDEF" ]; then
        printf '%s\n' "$DOTL_UNDEF" | head -n 20 >&2
        fail "build-stdlib-sysroot: Win64 archive contains undefined assembler-local .L_* symbols"
    fi
fi

mv -f "$TLI_TMP" "$DEST_DIR/stdlib.tli"
mv -f "$LIB_TMP" "$DEST_DIR/libstdlib.a"

echo "[build-stdlib-sysroot] verifying sysroot via inspect ($TARGET)"
"$COMPILER" inspect sysroot --sysroot "$OUT_DIR" --target "$TARGET" > "$WORKDIR/inspect.txt"
MOD_COUNT=$(awk '$1 == "modules:" { print $2 }' "$WORKDIR/inspect.txt" | tr -d '\r')
echo "[build-stdlib-sysroot] installed $DEST_DIR/stdlib.tli and $DEST_DIR/libstdlib.a (modules=$MOD_COUNT)"
