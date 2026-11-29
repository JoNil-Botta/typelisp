#!/usr/bin/env sh
set -eu

# check-tl-format.sh - repository TypeLisp formatter stability check.
#
# Local usage:
#   scripts/check-tl-format.sh
#   TYPELISP_BIN=./target/stage0/typelisp scripts/check-tl-format.sh
# CI usage after proving TYPELISP_BIN is a current-tree bootstrap fixpoint:
#   TYPELISP_FORMAT_COMPILER_IS_CURRENT_TREE=1 scripts/check-tl-format.sh
#
# The check runs the self-hosted formatter through `typelisp fmt --check` over
# most of the TypeLisp corpus. Files using syntax that the published seed
# formatter may not preserve yet, such as extern metadata `(:symbol ...)` and
# unsafe blocks, are checked with the formatter source in the current tree.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

SELF_TEST_CURRENT_COMPILER_MODE=0
case "${1:-}" in
    "") ;;
    --self-test-current-compiler-mode)
        SELF_TEST_CURRENT_COMPILER_MODE=1
        shift
        ;;
    *)
        echo "usage: scripts/check-tl-format.sh [--self-test-current-compiler-mode]" >&2
        exit 2
        ;;
esac
if [ "$#" -ne 0 ]; then
    echo "usage: scripts/check-tl-format.sh [--self-test-current-compiler-mode]" >&2
    exit 2
fi

FORMAT_COMPILER_IS_CURRENT_TREE=${TYPELISP_FORMAT_COMPILER_IS_CURRENT_TREE:-0}
case "$FORMAT_COMPILER_IS_CURRENT_TREE" in
    0 | 1) ;;
    *)
        echo "TYPELISP_FORMAT_COMPILER_IS_CURRENT_TREE must be 0 or 1" >&2
        exit 2
        ;;
esac

# `typelisp fmt` runs the self-hosted formatter as native code for the host.
# Allow Linux and Windows (Git Bash / MSYS / MINGW / Cygwin) hosts so both CI
# jobs run the check; reject anything else so unsupported hosts do not
# silently pass the gate.
HOST_OS=linux
case "$(uname -s)" in
    Linux*) HOST_OS=linux ;;
    MINGW* | MSYS* | CYGWIN*) HOST_OS=windows ;;
    *)
        echo "TypeLisp format check is unsupported on this host (selfhost fmt runs native code)" >&2
        exit 1
        ;;
esac

# Each file's CST/render scratch is reclaimed by the formatter core. Keep the
# remaining argument/config state in smaller Windows batches because hosted
# runners have less system commit headroom after the bootstrap gates.
FORMAT_BATCH_SIZE_DEFAULT=32
if [ "$HOST_OS" = windows ]; then
    FORMAT_BATCH_SIZE_DEFAULT=4
fi
FORMAT_BATCH_SIZE=${TYPELISP_FORMAT_BATCH_SIZE:-$FORMAT_BATCH_SIZE_DEFAULT}
case "$FORMAT_BATCH_SIZE" in
    '' | 0 | *[!0-9]*)
        echo "TYPELISP_FORMAT_BATCH_SIZE must be a positive integer" >&2
        exit 2
        ;;
esac

if [ "$SELF_TEST_CURRENT_COMPILER_MODE" -eq 1 ]; then
    COMPILER="$ROOT/scripts/check-tl-format.sh"
elif [ -n "${TYPELISP_BIN:-}" ]; then
    COMPILER=$TYPELISP_BIN
else
    # Local-development fallback: fetch the published
    # self-hosted stage0 (CI always passes a compiler via TYPELISP_BIN).
    . "$ROOT/scripts/lib-stage0.sh"
    COMPILER=$(resolve_stage0_compiler "$ROOT") || exit 1
fi

if [ ! -x "$COMPILER" ]; then
    echo "typelisp compiler is not executable: $COMPILER" >&2
    exit 1
fi

# The selection self-test runs as its own gate, so it keeps its own directory.
WORKDIR="$ROOT/target/tl-format-check"
[ "$SELF_TEST_CURRENT_COMPILER_MODE" -eq 0 ] || WORKDIR="$WORKDIR-self-test"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

ALL_FILES="$WORKDIR/all-files.txt"
CHECK_FILES="$WORKDIR/check-files.txt"
METADATA_FILES="$WORKDIR/metadata-files.txt"
CURRENT_CLI_ASM="$WORKDIR/current-cli.s"
CURRENT_CLI_OBJ=
CURRENT_CLI_BIN=
CURRENT_CLI_COMPILE_STDOUT="$WORKDIR/current-cli-compile.stdout"
CURRENT_CLI_COMPILE_STDERR="$WORKDIR/current-cli-compile.stderr"

build_current_cli_for_format() {
    . "$ROOT/scripts/lib-native-link.sh"
    native_link_detect_host
    configure_toolchain

    CURRENT_CLI_OBJ="$WORKDIR/current-cli.$NL_OBJ_EXT"
    CURRENT_CLI_BIN="$WORKDIR/current-cli$NL_BIN_EXT"

    echo "Building current formatter for current-syntax-aware TypeLisp formatting."
    if ! run_with_heartbeat_capture \
        "compile current formatter for format" \
        "$CURRENT_CLI_COMPILE_STDOUT" \
        "$CURRENT_CLI_COMPILE_STDERR" \
        "$COMPILER" compile src/main.tl -o "$CURRENT_CLI_ASM" \
        --target "$NL_BOOTSTRAP_TARGET" \
        $(native_target_cfg_args) \
        --stdlib-root stdlib \
        --stdlib-root src \
        --opt-level 1; then
        echo "Failed to compile current formatter for current-syntax-aware formatting." >&2
        sed 's/^/  /' "$CURRENT_CLI_COMPILE_STDOUT" >&2 || true
        sed 's/^/  /' "$CURRENT_CLI_COMPILE_STDERR" >&2 || true
        exit 1
    fi

    [ -s "$CURRENT_CLI_ASM" ] || {
        echo "Current formatter compile did not produce assembly: $CURRENT_CLI_ASM" >&2
        exit 1
    }

    assemble_seed_output_and_link "$COMPILER" "current-formatter" "$CURRENT_CLI_ASM" "$CURRENT_CLI_OBJ" "$CURRENT_CLI_BIN"
}

select_current_cli_for_format() {
    if [ "$FORMAT_COMPILER_IS_CURRENT_TREE" -eq 1 ]; then
        CURRENT_CLI_BIN=$COMPILER
        echo "Using fixpoint-proven current-tree compiler for current-syntax-aware TypeLisp formatting."
    else
        build_current_cli_for_format
    fi
}

verify_current_compiler_mode_control() (
    marker="$WORKDIR/current-formatter-rebuilt"
    build_current_cli_for_format() {
        : > "$marker"
        CURRENT_CLI_BIN="$WORKDIR/rebuilt-current-formatter"
    }

    FORMAT_COMPILER_IS_CURRENT_TREE=0
    select_current_cli_for_format >/dev/null
    if [ ! -f "$marker" ] || [ "$CURRENT_CLI_BIN" != "$WORKDIR/rebuilt-current-formatter" ]; then
        echo "local/stale formatter mode did not rebuild the current-tree CLI" >&2
        exit 1
    fi

    rm -f "$marker"
    FORMAT_COMPILER_IS_CURRENT_TREE=1
    COMPILER="$WORKDIR/fixpoint-proven-current-compiler"
    select_current_cli_for_format >/dev/null
    if [ -e "$marker" ]; then
        echo "CI-current formatter mode unexpectedly rebuilt the current-tree CLI" >&2
        exit 1
    fi
    if [ "$CURRENT_CLI_BIN" != "$COMPILER" ]; then
        echo "CI-current formatter mode did not select the supplied compiler" >&2
        exit 1
    fi
)

if [ "$SELF_TEST_CURRENT_COMPILER_MODE" -eq 1 ]; then
    verify_current_compiler_mode_control
    echo "TypeLisp format compiler selection self-test passed."
    exit 0
fi

FORMAT_WORKERS=${TYPELISP_FORMAT_WORKERS:-4}
case "$FORMAT_WORKERS" in
    1 | 2 | 3 | 4) ;;
    *)
        echo "TYPELISP_FORMAT_WORKERS must be an integer from 1 to 4" >&2
        exit 2
        ;;
esac

# Check every git-tracked *.tl file in the repository so TypeLisp code in any
# directory (including tools/, benchmarks/) meets the same formatting standard.
# Exclusions below are explicit:
#   - tests/format_golden/ — these are formatter golden-test fixtures that
#     intentionally encode specific formatting; formatting them would destroy
#     the test assertions.
git ls-files '*.tl' | grep -v '^tests/format_golden/' | sort > "$ALL_FILES"

# Formatter behavior is self-hosted and source-owned: when format_rules.tl
# changes, the published stage0 formatter can disagree with the checked-in
# source formatting even though the current formatter is stable. Build the
# current formatter once and validate the whole tracked TypeLisp corpus with it.
#
# A local scripts/ci-affected.sh --run whose change leaves src/, stdlib/ and
# scripts/ alone checks only the files it touches (scripts/lib-ci-local.sh).
. "$ROOT/scripts/lib-ci-local.sh"
if ci_local_scope_active; then
    ci_local_scope_filter "$ALL_FILES" "$METADATA_FILES"
    ci_local_scope_report tl-format "$METADATA_FILES" "$ALL_FILES"
    if [ ! -s "$METADATA_FILES" ]; then
        echo "TypeLisp format check passed: the local change touches no TypeLisp source."
        exit 0
    fi
else
    cp "$ALL_FILES" "$METADATA_FILES"
fi
: > "$CHECK_FILES"

if [ ! -s "$CHECK_FILES" ] && [ ! -s "$METADATA_FILES" ]; then
    echo "no TypeLisp source files selected for formatting check" >&2
    exit 1
fi

count=$(wc -l < "$CHECK_FILES" | tr -d ' ')
metadata_count=$(wc -l < "$METADATA_FILES" | tr -d ' ')
echo "Checking TypeLisp formatting for $count file(s)."

if [ -s "$CHECK_FILES" ] && ! xargs "$COMPILER" fmt --check < "$CHECK_FILES"; then
    echo "Batch TypeLisp format check failed; probing files one by one." >&2
    while IFS= read -r file; do
        echo "TypeLisp format probe: $file" >&2
        if "$COMPILER" fmt --check "$file"; then
            :
        else
            status=$?
            echo "TypeLisp format probe failed for $file with exit code $status" >&2
            echo "TypeLisp format check failed. Run: $COMPILER fmt $file" >&2
            exit 1
        fi
    done < "$CHECK_FILES"
    echo "Per-file TypeLisp format probe passed after the batch check failed." >&2
    echo "The failure may depend on multi-file formatter driver state or argument handling." >&2
    echo "TypeLisp format check failed. Run: $COMPILER fmt \$(cat $CHECK_FILES)" >&2
    exit 1
fi

check_current_format_batches() {
    if [ "$FORMAT_WORKERS" -eq 1 ]; then
        xargs -n "$FORMAT_BATCH_SIZE" "$CURRENT_CLI_BIN" fmt --check < "$METADATA_FILES"
        return $?
    fi

    # Git Bash xargs starts the native formatter directly. Keep its successful
    # path free of per-batch shell launches and replay failures in file order.
    if xargs -P "$FORMAT_WORKERS" -n "$FORMAT_BATCH_SIZE" "$CURRENT_CLI_BIN" fmt --check \
        < "$METADATA_FILES" > "$WORKDIR/parallel.stdout" 2> "$WORKDIR/parallel.stderr"; then
        [ ! -s "$WORKDIR/parallel.stdout" ] || cat "$WORKDIR/parallel.stdout"
        [ ! -s "$WORKDIR/parallel.stderr" ] || cat "$WORKDIR/parallel.stderr" >&2
        return 0
    fi
    if xargs -n "$FORMAT_BATCH_SIZE" "$CURRENT_CLI_BIN" fmt --check < "$METADATA_FILES"; then
        # Fail closed if the failure only occurs with concurrent batches.
        cat "$WORKDIR/parallel.stdout"
        cat "$WORKDIR/parallel.stderr" >&2
    fi
    return 1
}

if [ -s "$METADATA_FILES" ]; then
    echo "Checking current-syntax-aware TypeLisp formatting for $metadata_count file(s) in batches of up to $FORMAT_BATCH_SIZE."
    select_current_cli_for_format
    # Batch the driver invocations: one process per batch keeps the formatter's
    # arena bounded, which Windows runners enforce as a system commit limit
    # (error 1455) when a single invocation spans the whole tree.
    if ! check_current_format_batches; then
        echo "Current-syntax-aware TypeLisp format check failed." >&2
        echo "Run: $CURRENT_CLI_BIN fmt --check \$(cat $METADATA_FILES)" >&2
        exit 1
    fi
fi

echo "TypeLisp format check passed for $count file(s), plus $metadata_count current-syntax-aware file(s)."
