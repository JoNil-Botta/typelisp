#!/usr/bin/env sh
set -eu

# Build the host-native stdlib comptime image catalog consumed by the
# compiler's TLCI-only deterministic deployment envelope.
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-build-provenance.sh"
. "$ROOT/scripts/lib-ci-compiler-artifact.sh"
. "$ROOT/scripts/lib-bounded-pool.sh"

# The source hash below goes through `git hash-object`, which needs a resolvable
# repository; check up front rather than dying partway through the build.
build_provenance_require_repository "$0"

ENSURE_TOOLS_ONLY=0
if [ "$#" -eq 3 ] && [ "$1" = --ensure-tools ]; then
    ENSURE_TOOLS_ONLY=1
    COMPILER=$2
    OUTPUT=
    HOST_TARGET=$3
elif [ "$#" -eq 3 ]; then
    COMPILER=$1
    OUTPUT=$2
    HOST_TARGET=$3
else
    echo "usage: $0 <typelisp-compiler> <output.tlci> <linux|windows>" >&2
    echo "       $0 --ensure-tools <typelisp-compiler> <linux|windows>" >&2
    exit 2
fi

case "$HOST_TARGET" in
    linux | windows) ;;
    *)
        echo "invalid embedded stdlib tlci host target: $HOST_TARGET" >&2
        exit 2
        ;;
esac

case "$(uname -s)" in
    Linux*) ACTUAL_HOST_TARGET=linux ;;
    MINGW* | MSYS* | CYGWIN*) ACTUAL_HOST_TARGET=windows ;;
    *)
        echo "embedded stdlib tlci build host is unsupported: $(uname -s)" >&2
        exit 2
        ;;
esac
if [ "$HOST_TARGET" != "$ACTUAL_HOST_TARGET" ]; then
    echo "embedded stdlib tlci host target '$HOST_TARGET' does not match build host '$ACTUAL_HOST_TARGET'" >&2
    exit 2
fi

case "$COMPILER" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac
if [ "$ENSURE_TOOLS_ONLY" -eq 0 ]; then
    case "$OUTPUT" in
        /* | [A-Za-z]:[\\/]*) ;;
        *) OUTPUT="$ROOT/$OUTPUT" ;;
    esac
fi

if [ ! -x "$COMPILER" ]; then
    echo "embedded stdlib tlci compiler is not executable: $COMPILER" >&2
    exit 1
fi

SOURCE_ROOT=${TYPELISP_EMBEDDED_STDLIB_SOURCE_ROOT:-$ROOT}
case "$SOURCE_ROOT" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) SOURCE_ROOT="$ROOT/$SOURCE_ROOT" ;;
esac
if [ ! -d "$SOURCE_ROOT/src" ] || [ ! -d "$SOURCE_ROOT/stdlib" ]; then
    echo "embedded stdlib tlci source root must contain src/ and stdlib/: $SOURCE_ROOT" >&2
    exit 2
fi

TOOL_SOURCE_DIR="$ROOT/tools/embedded-stdlib-tlci"
TOOL_STDLIB_ROOT=stdlib
TOOL_COMPILER_ROOT=src
SURFACE_CFG=compiler-surface-producer
# Include the source roots used by the builder's transitive imports. The optional
# source tree can contain local mutations even when the compiler is unchanged.
TOOL_SOURCE_HASHES=$(
    cd "$SOURCE_ROOT"
    find -L "$TOOL_SOURCE_DIR" "$TOOL_STDLIB_ROOT" "$TOOL_COMPILER_ROOT" \
        -type f -exec sha256sum -- {} +
)
TOOL_SOURCE_HASH=$(printf '%s\n' "$TOOL_SOURCE_HASHES" | LC_ALL=C sort | ci_compiler_artifact_sha256_stdin)
COMPILER_HASH=$(ci_compiler_artifact_sha256_stdin < "$COMPILER")
TOOL_KEY=$(printf '%s\n' "$COMPILER_HASH" "$TOOL_SOURCE_HASH" "$HOST_TARGET" "$SURFACE_CFG" |
    ci_compiler_artifact_sha256_stdin)
BUILD_SCRIPT_SHA256=$(sha256sum -b < "$ROOT/scripts/build-embedded-stdlib-tlci.sh")
BUILDER_KEY="$TOOL_KEY|${BUILD_SCRIPT_SHA256%% *}"
TOOL_CACHE="$ROOT/target/embedded-stdlib-tlci/tools/$TOOL_KEY"
BIN_EXT=
[ "$HOST_TARGET" != windows ] || BIN_EXT=.exe
BUILDER_TOOL="$TOOL_CACHE/build$BIN_EXT"

TOOL_LOCK_HELD=0
TOOL_TEMP=
ACTIVE_CHILD_PID=
cleanup_build_script() {
    if [ -n "$ACTIVE_CHILD_PID" ]; then
        kill "$ACTIVE_CHILD_PID" 2>/dev/null || true
    fi
    if [ -n "$ACTIVE_CHILD_PID" ]; then
        wait "$ACTIVE_CHILD_PID" 2>/dev/null || true
    fi
    ACTIVE_CHILD_PID=
    if [ -n "$TOOL_TEMP" ]; then
        rm -rf -- "$TOOL_TEMP"
        TOOL_TEMP=
    fi
    if [ "$TOOL_LOCK_HELD" -eq 1 ]; then
        bounded_pool_unlock "$TOOL_CACHE/embedded-image"
        TOOL_LOCK_HELD=0
    fi
}
trap 'cleanup_build_script' EXIT
trap 'trap "" HUP INT TERM; cleanup_build_script; exit 1' HUP INT TERM

build_cached_tool() {
    _tool_dest=$1
    _tool_source=$2
    shift 2
    if [ -e "$_tool_dest" ]; then
        [ -s "$_tool_dest" ] && [ -x "$_tool_dest" ]
        return
    fi
    _tool_name=${_tool_dest##*/}
    _tool_stage="$TOOL_TEMP/$_tool_name.dir"
    mkdir -p "$_tool_stage"
    _tool_temp="$_tool_stage/$_tool_name"
    _tool_rc=0
    "$COMPILER" build "$_tool_source" \
        --stdlib-root "$TOOL_STDLIB_ROOT" --stdlib-root "$TOOL_COMPILER_ROOT" \
        "$@" -o "$_tool_temp" >&2 &
    ACTIVE_CHILD_PID=$!
    wait "$ACTIVE_CHILD_PID" || _tool_rc=$?
    ACTIVE_CHILD_PID=
    [ "$_tool_rc" -eq 0 ] || exit "$_tool_rc"
    [ -s "$_tool_temp" ] && [ -x "$_tool_temp" ] || {
        echo "embedded stdlib tlci tool build emitted no executable: $_tool_source" >&2
        exit 1
    }
    mv -- "$_tool_temp" "$_tool_dest"
}

if [ ! -x "$BUILDER_TOOL" ]; then
    cd "$SOURCE_ROOT"
    mkdir -p "$TOOL_CACHE/embedded-image"
    # CI serializes the image gates. Lock publication here as well for
    # direct callers with different workdirs, and keep published executables
    # immutable so Windows callers can continue running them. A cold tool
    # build can hold this lock for minutes on a Windows runner.
    BOUNDED_POOL_LOCK_SECONDS=900 bounded_pool_lock "$TOOL_CACHE/embedded-image"
    TOOL_LOCK_HELD=1
    TOOL_TEMP=$(mktemp -d "$TOOL_CACHE/.build.XXXXXX")
    build_cached_tool "$BUILDER_TOOL" "$TOOL_SOURCE_DIR/build.tl" --cfg "$SURFACE_CFG"
    rm -rf -- "$TOOL_TEMP"
    TOOL_TEMP=
    bounded_pool_unlock "$TOOL_CACHE/embedded-image"
    TOOL_LOCK_HELD=0
    cd "$ROOT"
fi

if [ "$ENSURE_TOOLS_ONLY" -eq 1 ]; then
    printf 'BUILDER_TOOL=%s\nBUILDER_KEY=%s\n' "$BUILDER_TOOL" "$BUILDER_KEY"
    exit 0
fi

WORKDIR=${TYPELISP_EMBEDDED_STDLIB_WORKDIR:-$ROOT/target/embedded-stdlib-tlci}
case "$WORKDIR" in
    /* | [A-Za-z]:[\\/]*) ;;
    *) WORKDIR="$ROOT/$WORKDIR" ;;
esac
case "$WORKDIR" in
    "$ROOT"/target/*) ;;
    *)
        echo "TYPELISP_EMBEDDED_STDLIB_WORKDIR must stay below $ROOT/target" >&2
        exit 2
        ;;
esac
MANIFEST="$WORKDIR/modules.txt"
SURFACE="$WORKDIR/prelude-surface-$HOST_TARGET.rodata"
SOURCE_HASH_FILE="$WORKDIR/source-hash.txt"
mkdir -p "$WORKDIR" "$(dirname -- "$OUTPUT")"

awk '
function emit_input() {
    path = declaration
    sub(/^[^"]*"\.\.\/stdlib\//, "", path)
    sub(/".*$/, "", path)
    print path
    declaration = ""
    collecting = 0
}
/^\(include-str-lzss([ \t]|$)/ {
    declaration = $0
    collecting = 1
    if ($0 ~ /\)[ \t]*$/) emit_input()
    next
}
collecting {
    declaration = declaration " " $0
    if ($0 ~ /\)[ \t]*$/) emit_input()
}
' "$SOURCE_ROOT/src/compiler_embedded_stdlib_payload.tl" > "$MANIFEST"

if PRODUCER_IDENTITY=$("$COMPILER" --producer-identity 2>/dev/null); then
    :
else
    # Transition fallback for the previously published stage0, which reports
    # the same deterministic source identity through `--version` but predates
    # the dedicated machine-readable command.
    PRODUCER_VERSION=$("$COMPILER" --version 2>/dev/null) || {
        echo "cannot read producer identity from compiler: $COMPILER" >&2
        exit 1
    }
    PRODUCER_IDENTITY=$(printf '%s\n' "$PRODUCER_VERSION" | awk 'NR == 1 && $1 == "typelisp" { print $2 }')
fi
if ! printf '%s\n' "$PRODUCER_IDENTITY" | grep -Eq '^[0-9a-f]{40}$'; then
    echo "compiler reported malformed producer identity: $PRODUCER_IDENTITY" >&2
    exit 1
fi
run_builder() {
    _run_rc=0
    "$BUILDER_TOOL" "$@" &
    ACTIVE_CHILD_PID=$!
    wait "$ACTIVE_CHILD_PID" || _run_rc=$?
    ACTIVE_CHILD_PID=
    return "$_run_rc"
}

# Materialize the preimage so a producer failure cannot be hidden by a
# successful git hash-object on partial input.
SOURCE_PREIMAGE="$WORKDIR/source-hash.preimage"
run_builder image --source-hash-preimage "$MANIFEST" "$SOURCE_ROOT/stdlib" > "$SOURCE_PREIMAGE"
SOURCE_HASH=$(git hash-object --stdin < "$SOURCE_PREIMAGE")
rm -f -- "$SOURCE_PREIMAGE"
printf '%s' "$SOURCE_HASH" > "$SOURCE_HASH_FILE"

# The frontend surface records each prelude declaration's source path and the
# names interned while loading it. Run from the selected source root with
# root-relative stdlib/src roots, so those names are the same `stdlib/...`
# paths the compiler's own embedded-source route uses, and the image bytes do
# not depend on the absolute checkout location (#9667). The selected root is
# also the cwd, so cwd-relative stdlib lookups read that tree, never another one.
cd "$SOURCE_ROOT"
run_builder surface stdlib "$SURFACE" "$HOST_TARGET" "$PRODUCER_IDENTITY" "$SOURCE_HASH"
run_builder image "$MANIFEST" stdlib "$OUTPUT" "$HOST_TARGET" "$PRODUCER_IDENTITY" "$SURFACE"
cd "$ROOT"

[ -s "$OUTPUT" ] || {
    echo "embedded stdlib tlci builder emitted no image: $OUTPUT" >&2
    exit 1
}

ENVELOPE="$OUTPUT.tlch"
[ -s "$ENVELOPE" ] || {
    echo "embedded stdlib tlci encoder emitted no envelope: $ENVELOPE" >&2
    exit 1
}
printf '%s\n' "$BUILDER_KEY" > "$WORKDIR/builder-key.txt"
