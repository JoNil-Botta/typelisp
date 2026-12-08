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
  --jobs <N>                              Maximum concurrent module assemblies (default: 1)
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
    # Only this wait is long: the module pool's and the publisher's locks keep
    # the default, so a stuck pool lock fails in a minute, not fifteen. POSIX
    # leaves a prefix assignment to a function call free to persist.
    mkdir -p "$TOOL_CACHE/lock"
    POOL_LOCK_SECONDS=$BOUNDED_POOL_LOCK_SECONDS
    BOUNDED_POOL_LOCK_SECONDS=900
    bounded_pool_lock "$TOOL_CACHE/lock"
    BOUNDED_POOL_LOCK_SECONDS=$POOL_LOCK_SECONDS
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
LOCK_DIR="$OUT_DIR/lib/.$TRIPLE.publish"
mkdir -p "$OUT_DIR/lib"
WORKDIR=$(mktemp -d "$OUT_DIR/lib/.stage.XXXXXX")
PUBLISH_LOCK_HELD=0
ROLLBACK=0
cleanup() {
    status=$?
    keep_backups=0
    trap '' HUP INT TERM
    if [ "$ROLLBACK" -eq 1 ]; then
        for file in stdlib.tli libstdlib.a; do
            # A completed rename consumes its staged file. Check the source
            # so a signal between the rename and the next command is safe.
            if [ -e "$STAGED/$file" ]; then
                continue
            fi
            if [ -f "$WORKDIR/previous/$file" ]; then
                mv -f -- "$WORKDIR/previous/$file" "$DEST_DIR/$file" || keep_backups=1
            else
                rm -f -- "$DEST_DIR/$file" || keep_backups=1
            fi
        done
    fi
    if [ "$PUBLISH_LOCK_HELD" -eq 1 ]; then
        bounded_pool_unlock "$LOCK_DIR" || status=1
    fi
    if [ "$keep_backups" -eq 1 ]; then
        echo "build-stdlib-sysroot: rollback failed; staging retained in $WORKDIR" >&2
        status=1
    else
        rm -rf -- "$WORKDIR" || status=1
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

ASM_DIR="$WORKDIR/asm"
PARTS="$WORKDIR/parts"
MANIFEST="$WORKDIR/manifest.txt"
STAGED="$WORKDIR/lib/$TRIPLE"
TLI_TMP="$STAGED/stdlib.tli"
LIB_TMP="$STAGED/libstdlib.a"
mkdir -p "$ASM_DIR" "$PARTS" "$STAGED"

echo "[build-stdlib-sysroot] lowering and emitting per-module assembly ($TARGET, opt-level $OPT_LEVEL, producer=$PRODUCER_IDENTITY)"
"$BUILDER_BIN" "$TLI_TMP" "$ASM_DIR" "$MANIFEST" "$TARGET" "$OPT_LEVEL" "$PRODUCER_IDENTITY"

[ -s "$TLI_TMP" ] || fail "build-stdlib-sysroot: builder emitted no stdlib.tli"
[ -s "$MANIFEST" ] || fail "build-stdlib-sysroot: builder emitted empty module manifest"

echo "[build-stdlib-sysroot] assembling modules (jobs=$JOBS)"
ASM_QUEUE="$WORKDIR/asm-pool.queue"
ASM_POOL="$WORKDIR/asm-pool"
awk '{print $0 "|1"}' "$MANIFEST" > "$ASM_QUEUE"

bounded_pool_run_job() {
    "$BUILDER_BIN" --member "$TARGET" "$ASM_DIR" "$1" "$PARTS/$1"
}

BOUNDED_POOL_LABEL=sysroot-asm
bounded_pool_init "$ASM_POOL" "$JOBS" "$ASM_QUEUE"
bounded_pool_start "$ASM_POOL" "$JOBS"
bounded_pool_join "$ASM_POOL"

echo "[build-stdlib-sysroot] archiving deterministic libstdlib.a ($TARGET)"
"$BUILDER_BIN" --archive "$TARGET" "$PARTS" "$MANIFEST" "$LIB_TMP"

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

echo "[build-stdlib-sysroot] verifying staged sysroot ($TARGET)"
"$COMPILER" inspect sysroot --sysroot "$WORKDIR" --target "$TARGET" > "$WORKDIR/inspect.txt"
"$BUILDER_BIN" --verify-archive "$TARGET" "$LIB_TMP"
MOD_COUNT=$(awk '$1 == "modules:" { print $2 }' "$WORKDIR/inspect.txt" | tr -d '\r')

BOUNDED_POOL_LABEL=sysroot-publish
mkdir -p "$LOCK_DIR"
bounded_pool_lock "$LOCK_DIR"
PUBLISH_LOCK_HELD=1
publish_portable() {
    # Hosts without directory exchange keep the public files in place.
    # Back up both paths under the publisher lock before replacing either.
    mkdir "$WORKDIR/previous"
    for file in stdlib.tli libstdlib.a; do
        if [ -e "$DEST_DIR/$file" ] || [ -L "$DEST_DIR/$file" ]; then
            [ -f "$DEST_DIR/$file" ] && [ ! -L "$DEST_DIR/$file" ] ||
                fail "build-stdlib-sysroot: unexpected publication path $DEST_DIR/$file"
            cp -p -- "$DEST_DIR/$file" "$WORKDIR/previous/$file"
        fi
    done
    ROLLBACK=1
    mv -f -- "$TLI_TMP" "$DEST_DIR/stdlib.tli"
    mv -f -- "$LIB_TMP" "$DEST_DIR/libstdlib.a"
    ROLLBACK=0
}

if [ ! -e "$DEST_DIR" ]; then
    mv -- "$STAGED" "$DEST_DIR"
elif [ "$NL_HOST_OS" = linux ] &&
    mv --help | grep -q -- '--exchange' &&
    [ ! -L "$DEST_DIR" ] &&
    [ -f "$DEST_DIR/stdlib.tli" ] &&
    [ -f "$DEST_DIR/libstdlib.a" ] &&
    [ "$(find "$DEST_DIR" -mindepth 1 -maxdepth 1 -printf x)" = xx ]; then
    before_exchange=$(stat -c '%d:%i' -- "$STAGED" "$DEST_DIR")
    if ! mv --no-copy --exchange -T -- "$STAGED" "$DEST_DIR"; then
        # Exchange is atomic, but the filesystem may reject it. Fall back
        # only if both directories are still at their original paths.
        [ "$(stat -c '%d:%i' -- "$STAGED" "$DEST_DIR")" = "$before_exchange" ] ||
            fail "build-stdlib-sysroot: publication directories changed during failed exchange"
        publish_portable
    fi
else
    publish_portable
fi

echo "[build-stdlib-sysroot] installed $DEST_DIR/stdlib.tli and $DEST_DIR/libstdlib.a (modules=$MOD_COUNT)"
