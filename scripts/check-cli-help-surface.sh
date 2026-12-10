#!/usr/bin/env sh
set -eu

# check-cli-help-surface.sh - fail closed when a command parses a flag its
# `--help` does not document.
#
# Help text and the option parser live in different files -- the text in
# `src/cli_schema.tl`, the parsing in `src/<name>_cli_core.tl` -- so a flag can be
# added, or a feature landed, without the text moving.
#
# The existing CLI gates cannot catch this. `verify-public-tools.sh` asserts
# that help output *exists* and contains `Usage:`/`Summary:`; nothing compares
# it against what the parser accepts.
#
# Deliberately undocumented flags (worker subprocess protocols, the help flag
# itself) are listed in scripts/cli-help-undocumented.tsv with a reason, so an
# internal flag costs one line and a user-facing one cannot pass silently.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

ALLOWLIST=scripts/cli-help-undocumented.tsv
SCHEMA=src/cli_schema.tl
SELF_TEST=0
if [ "${1:-}" = "--self-test" ]; then
    SELF_TEST=1
elif [ "$#" -ne 0 ]; then
    echo "usage: scripts/check-cli-help-surface.sh [--self-test]" >&2
    exit 2
fi

# Each row is "<cli core basename> <help block name>"; they differ only where
# the command and its module disagree (format/fmt).
COMMANDS='build build
cache cache
check check
clean clean
compile compile
config config
doc doc
expand expand
explain explain
format fmt
header header
inspect inspect
lint lint
lsp lsp
package_metadata metadata
package_tree tree
repl repl
run run
scaffold new
scaffold init
test test'

# Print every --flag a parser source's code mentions, one per line: quoted
# literals, and the entries of its cli_option spec tables (strings such as
# "--debug|-g|--backtrace --target <target>"). Comment lines are skipped.
parsed_flags() {
    case "$1" in
        */scaffold_cli_core.tl) sed -n '/^(define (scaffold-cli-options)/,$p' "$1" ;;
        */lint_driver_core.tl) sed -n '/^(define (lint-cli-options)/,/^(define (selfhost-lint-config-from/p' "$1" ;;
        */lsp_frame_core.tl) sed -n '/^(define (lsp-frame-run-from /,/^(define /p' "$1" ;;
        *) cat "$1" ;;
    esac | grep -v '^[[:space:]]*;' | grep -o '[" |]--[a-z][a-z0-9-]*' | cut -c2- | sort -u
}

# Read the help body up to the next top-level define. With an omitted flag,
# print the whole source with lines mentioning that flag removed from the body.
help_source() {
    awk -v name="$2" -v omit_flag="${3:-}" '
        BEGIN { head = "(define (cli-" name "-page) : CommandPage" }
        /^\(define / {
            inside = ($0 == head)
            if (omit_flag != "") print
            next
        }
        omit_flag != "" {
            if (!inside || index($0, omit_flag) == 0) print
            next
        }
        inside { print }
    ' "$1"
}

allowed() {
    awk -F'\t' -v cmd="$1" -v flag="$2" '
        /^#/ { next }
        NF >= 2 && $1 == cmd && $2 == flag { found = 1 }
        END { exit found ? 0 : 1 }
    ' "$3"
}

check_surface() {
    _main=$1
    _allowlist=$2
    _status=0
    echo "$COMMANDS" | while IFS=' ' read -r core help_name; do
        [ -n "$core" ] || continue
        _source="src/${core}_cli_core.tl"
        [ "$core" != lint ] || _source=src/lint_driver_core.tl
        [ "$core" != lsp ] || _source=src/lsp_frame_core.tl
        [ -f "$_source" ] || continue
        _block=$(help_source "$_main" "$help_name")
        if [ -z "$_block" ]; then
            echo "no cli-$help_name-page block in $_main" >&2
            exit 1
        fi
        case "$help_name" in
            new|init) _block="$_block
$(sed -n '/^(define (scaffold-option-rows)/,/^"/p' "$_main")" ;;
        esac
        _documented=$(printf '%s\n' "$_block" | sed -n 's/\\t.*//p' |
            grep -oE -- '--[a-z][a-z0-9-]*' | sort -u)
        for _flag in $(parsed_flags "$_source"); do
            # The shared scaffold parser explicitly rejects resume for new.
            [ "$help_name/$_flag" != "new/--resume" ] || continue
            if printf '%s\n' "$_documented" | grep -Fx -- "$_flag" >/dev/null; then
                continue
            fi
            if allowed "$core" "$_flag" "$_allowlist"; then
                continue
            fi
            echo "$core parses $_flag but 'typelisp $core --help' does not document it" >&2
            echo "  document it in cli-$help_name-page ($_main), or add it to $_allowlist with a reason" >&2
            exit 1
        done
    done || _status=1
    return "$_status"
}

if [ "$SELF_TEST" -eq 1 ]; then
    WORKDIR=target/cli-help-surface-selftest
    rm -rf "$WORKDIR"
    mkdir -p "$WORKDIR"
    # An undocumented, unlisted flag must fail. Drop --backend-mode from the
    # test help block while the parser keeps accepting it.
    BAD="$WORKDIR/main-missing-flag.tl"
    help_source "$SCHEMA" test --backend-mode > "$BAD"
    if help_source "$BAD" test | grep -q -- "--backend-mode"; then
        echo "self-test: fixture still documents --backend-mode" >&2
        exit 1
    fi
    if check_surface "$BAD" "$ALLOWLIST" 2>/dev/null; then
        echo "self-test: an undocumented parsed flag was not rejected" >&2
        exit 1
    fi
    # The same flag listed in the allowlist must pass, so the escape hatch works.
    ALLOW_OK="$WORKDIR/allow.tsv"
    cp "$ALLOWLIST" "$ALLOW_OK"
    printf 'test\t--backend-mode\tself-test\n' >> "$ALLOW_OK"
    if ! check_surface "$BAD" "$ALLOW_OK"; then
        echo "self-test: an allowlisted flag was still rejected" >&2
        exit 1
    fi
    echo "cli help surface self-tests passed"
fi

check_surface "$SCHEMA" "$ALLOWLIST"
echo "cli help surface matches the parsed flag set"

# Every public dispatch arm has a page. Internal protocols and global switches
# have a nonalphabetic prefix and are outside the command catalog.
dispatch_commands=$(sed -n '/^(define (cli-dispatch /,/^(define (cli-message-arguments /p' src/main.tl |
    sed -n 's/^    \[(cli-eq? command "\([a-z][a-z-]*\)").*/\1/p' | sort -u)
schema_commands=$(sed -n 's/^(define (cli-\([a-z][a-z-]*\)-page) : CommandPage$/\1/p' "$SCHEMA" | sort -u)
[ "$dispatch_commands" = "$schema_commands" ] || {
    echo 'cli help catalog and dispatcher public commands differ' >&2
    exit 1
}
