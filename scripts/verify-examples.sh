#!/usr/bin/env sh
set -eu

# verify-examples.sh — Compile every .tl file in examples/ and verify its exit
# code plus exact user-visible stdout. A mainless library module is checked and
# compiled to no-entry assembly instead, since an executable needs `main`.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-lint-baseline.sh"

# Compile-only stage1 artifacts do not have the public `build` host action, so
# verify examples through explicit compile -> assemble -> link -> run using the
# same native linker setup as bootstrap and integration.
. "$ROOT/scripts/lib-native-link.sh"
native_link_detect_host
configure_toolchain

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_require_compiler

# Expected exit codes for each example program.
expected_exit() {
    case "$1" in
        arena_lifetimes) echo 42 ;;
        calc) echo 14 ;;
        char_literals) echo 64 ;;
        cli_events) echo 1 ;;
        deflate_decode) echo 42 ;;
        hello) echo 0 ;;
        lexer) echo 12 ;;
        nested_eval) echo 7 ;;
        parser) echo 14 ;;
        safe_threading) echo 42 ;;
        zlib_decode) echo 42 ;;
        *) echo "unknown example: $1" >&2; exit 1 ;;
    esac
}

# Exact user-visible output for each runnable example. Keeping these transcripts
# checked makes the examples useful from a terminal instead of relying only on
# otherwise invisible process exit codes.
expected_stdout() {
    case "$1" in
        arena_lifetimes) printf '%s\n' 'arena lifetime score: 42' ;;
        calc) printf '%s\n' 'calculator result: 14' ;;
        char_literals) printf '%s\n' 'character literal code sum: 64' ;;
        cli_events) printf '%s\n' 'target/libexample.a' ;;
        deflate_decode) printf '%s\n' 'deflate decode score: 42' ;;
        hello)
            printf '%s\n' \
                'Hello, TypeLisp!' \
                'factorial(5) = 120'
            ;;
        lexer) printf '%s\n' 'lexer score: 12' ;;
        nested_eval) printf '%s\n' 'nested evaluator result: 7' ;;
        parser) printf '%s\n' 'parser result: 14' ;;
        safe_threading) printf '%s\n' 'safe threading score: 42' ;;
        zlib_decode) printf '%s\n' 'zlib decode score: 42' ;;
        *) echo "unknown example: $1" >&2; exit 1 ;;
    esac
}

example_stdin() {
    case "$1" in
        cli_events)
            printf '%s\n' \
                '{"schema_version":1,"kind":"artifact","artifact_kind":"static-library","path":"target/libexample.a","package":"example","target":"linux-x86_64","profile":"dev","state":"rebuilt"}' \
                '{"schema_version":1,"kind":"command-status","command":"build","exit_code":1}'
            ;;
    esac
}

# Mainless modules the runnable examples import. Nothing synthesizes an entry
# point (#7071), so each is typechecked and compiled to no-entry assembly, which
# generates code for every definition and must define no entry symbol.
library_example() {
    case "$1" in
        token) return 0 ;;
        *) return 1 ;;
    esac
}

WORKDIR="$ROOT/target/example-verify"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"

# On Windows, build from copies under the gitignored WORKDIR instead of
# polluting examples/. Copy the whole directory at once so sibling imports
# (e.g. calc.tl imports token.tl) still resolve among the copies.
if [ "$HOST_OS" = windows ]; then
    cp "$ROOT/examples/"*.tl "$WORKDIR/"
fi

failed=0

for source in "$ROOT/examples/"*.tl; do
    name=$(basename "$source" .tl)
    asm="$WORKDIR/$name.s"

    echo "[$name] checking format and source conventions"
    "$COMPILER" fmt --check "$source"
    # Recorded default-rule debt (docs/lint-baselines.md) is matched; any other
    # finding still fails as with --check.
    printf 'examples/%s.tl\n' "$name" > "$WORKDIR/$name.lint-files"
    if lint_baseline_select "$WORKDIR/$name.lint-files" "$WORKDIR/$name.lint-baseline.jsonl"; then
        "$COMPILER" lint "examples/$name.tl" \
            --baseline "$WORKDIR/$name.lint-baseline.jsonl" --baseline-root . --baseline-package typelisp \
            --deprecated-string-concat \
            --redundant-function-name \
            --redundant-begin \
            --prefer-dotted-field \
            --name-case > "$WORKDIR/$name.lint.stdout"
        cat "$WORKDIR/$name.lint.stdout"
        lint_baseline_clean "$WORKDIR/$name.lint.stdout" || {
            echo "[$name] lint finding(s) outside $LINT_BASELINE" >&2
            exit 1
        }
    else
        "$COMPILER" lint "$source" --check \
            --deprecated-string-concat \
            --redundant-function-name \
            --redundant-begin \
            --prefer-dotted-field \
            --name-case
    fi

    if library_example "$name"; then
        input=$source
        if [ "$HOST_OS" = windows ]; then
            input="$WORKDIR/$name.tl"
        fi
        echo "[$name] checking library module"
        "$COMPILER" check "$input"
        echo "[$name] compiling no-entry assembly"
        "$COMPILER" compile "$input" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) --no-entry -o "$asm"
        if grep -Eq '^[.]globl (main|_tl_start)$' "$asm"; then
            echo "FAIL: library $name defines an entry symbol" >&2
            failed=$((failed + 1))
        else
            echo "PASS: library $name has no entry symbol"
        fi
        continue
    fi

    want=$(expected_exit "$name")
    obj="$WORKDIR/$name.$NL_OBJ_EXT"
    bin="$WORKDIR/$name$NL_BIN_EXT"
    stdin="$WORKDIR/$name.stdin"
    stdout="$WORKDIR/$name.stdout"
    stderr="$WORKDIR/$name.stderr"
    want_stdout="$WORKDIR/$name.expected.stdout"
    example_stdin "$name" > "$stdin"
    expected_stdout "$name" > "$want_stdout"

    if [ "$HOST_OS" = windows ]; then
        echo "[$name] compiling (windows-x86_64)"
        "$COMPILER" compile "$WORKDIR/$name.tl" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) -o "$asm"
    else
        echo "[$name] compiling $source"
        "$COMPILER" compile "$source" --target "$NL_BOOTSTRAP_TARGET" $(native_target_cfg_args) -o "$asm"
    fi
    assemble_and_link "$COMPILER" "$name" "$asm" "$obj" "$bin"

    echo "[$name] running -> expect exit $want"
    set +e
    "$bin" < "$stdin" > "$stdout" 2> "$stderr"
    got=$?
    set -e

    cat "$stdout"
    if [ "$got" -ne "$want" ]; then
        echo "FAIL: $name expected exit $want, got $got" >&2
        failed=$((failed + 1))
    else
        echo "PASS: $name exit $got"
    fi
    if [ -s "$stderr" ]; then
        echo "FAIL: $name wrote unexpected stderr" >&2
        sed 's/^/  /' "$stderr" >&2 || true
        failed=$((failed + 1))
    fi
    if ! cmp -s "$want_stdout" "$stdout"; then
        echo "FAIL: $name stdout mismatch" >&2
        echo "expected:" >&2
        sed 's/^/  /' "$want_stdout" >&2 || true
        echo "actual:" >&2
        sed 's/^/  /' "$stdout" >&2 || true
        failed=$((failed + 1))
    else
        echo "PASS: $name stdout"
    fi
done

if [ "$failed" -gt 0 ]; then
    echo "$failed example(s) failed" >&2
    exit 1
fi

echo "All examples compiled, linked, and ran with expected exit codes and stdout."
