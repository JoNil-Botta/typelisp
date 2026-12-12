#!/usr/bin/env sh
set -eu

# verify-public-tools.sh - parts of the public CLI surface of TYPELISP_BIN.
# scripts/ci-gates.d/*.tsv runs each part as its own gate, so the pool schedules
# them side by side instead of one 35+ minute gate:
#
#   cli-transcripts-1  the tests/cli/public-*.cases transcripts, groups 1 to 4;
#   cli-transcripts-2  together they cover every public-*.cases file exactly
#   cli-transcripts-3  once (cli_transcripts_inventory)
#   cli-transcripts-4
#   corpora            package artifact freshness, the LSP and REPL corpora of
#                      tests/public-tools, and the SPEC.md metadata examples
#
# A crash is a compiler bug: every invocation runs once (no retries).

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

usage() {
    cat >&2 <<'EOF'
usage: scripts/verify-public-tools.sh PART
PART is one of the gate parts of scripts/ci-gates.d/*.tsv: cli-transcripts-1,
cli-transcripts-2, cli-transcripts-3, cli-transcripts-4 or corpora.
EOF
    exit 2
}

[ "$#" -eq 1 ] || usage
PART=$1

GATE_FAIL_PREFIX='FAIL: '
. "$ROOT/scripts/lib-gate.sh"

# Every part runs the compiler under test as TYPELISP_BIN.
require_compiler() {
    gate_compiler
    gate_compiler_absolute
    gate_require_compiler
    export TYPELISP_BIN="$COMPILER"
}

# The transcript groups, cut by measured cost. The runner keeps one work
# directory per case file under target/codegen-cases/, so no two groups share
# one and the parts need no lock.
cli_transcripts_files() {
    case "$1" in
        1)
            printf '%s\n' \
                tests/cli/public-test.cases \
                tests/cli/public-test-integration.cases \
                tests/cli/public-test-report.cases \
                tests/cli/public-test-selected-import.cases \
                tests/cli/public-test-entry-identity.cases \
                tests/cli/public-test-path-deps.cases \
                tests/cli/public-inline-isolation.cases \
                tests/cli/public-arena-early-exits.cases \
                tests/cli/public-arena-end-operator.cases \
                tests/cli/public-git.cases \
                tests/cli/public-inline-dispatch.cases \
                tests/cli/public-package-dispatch.cases \
                tests/cli/public-matrix.cases \
                tests/cli/public-dispatch-library.cases
            ;;
        2)
            printf '%s\n' \
                tests/cli/public-package.cases \
                tests/cli/public-package-profiles.cases \
                tests/cli/public-package-dep-contexts.cases \
                tests/cli/public-package-manifest-settings.cases \
                tests/cli/public-package-diagnostic-codes.cases \
                tests/cli/public-package-archive-settings.cases \
                tests/cli/public-package-tli.cases \
                tests/cli/public-package-comptime-templates.cases \
                tests/cli/public-package-opaque-provider.cases \
                tests/cli/public-config-show.cases \
                tests/cli/public-package-policy.cases \
                tests/cli/public-package-tree.cases \
                tests/cli/public-package-metadata.cases \
                tests/cli/public-package-fetched-link-args.cases \
                tests/cli/public-cond-diagnostics.cases
            ;;
        3)
            printf '%s\n' \
                tests/cli/public-emission-diagnostic-codes.cases \
                tests/cli/public-lint.cases \
                tests/cli/public-lint-boolean-if.cases \
                tests/cli/public-lint-manual-result-fix.cases \
                tests/cli/public-lint-coverage-scale.cases \
                tests/cli/public-fmt-doc.cases \
                tests/cli/public-check.cases \
                tests/cli/public-line-terminators.cases \
                tests/cli/public-prebuilt-vector-macro.cases \
                tests/cli/public-installed-stdlib.cases
            ;;
        4)
            printf '%s\n' \
                tests/cli/public-resolved-config.cases \
                tests/cli/public-lint-config.cases \
                tests/cli/public-lint-integration.cases \
                tests/cli/public-check-configured-lint.cases \
                tests/cli/public-check-lint-sessions.cases \
                tests/cli/public-lint-cross-command.cases \
                tests/cli/public-prebuilt-stdlib.cases \
                tests/cli/public-prebuilt-function-demand.cases \
                tests/cli/public-prebuilt-function-validation.cases \
                tests/cli/public-prebuilt-runtime-ownership.cases \
                tests/cli/public-prebuilt-module-id-policy.cases \
                tests/cli/public-prebuilt-spmd-10962.cases \
                tests/cli/public-prebuilt-lambda-callback.cases \
                tests/cli/public-prebuilt-cfunc-scratch.cases \
                tests/cli/public-prebuilt-global-spawn-soundness.cases \
                tests/cli/public-prebuilt-array-lifetime-join.cases \
                tests/cli/public-c292-untracked-arena-tli.cases \
                tests/cli/public-c292-worker-rewind-tli.cases \
                tests/cli/public-c312-bare-arena-stores.cases \
                tests/cli/public-cross-sysroot.cases \
                tests/cli/public-run-events.cases \
                tests/cli/public-extra-tli-generated.cases \
                tests/cli/public-extra-tli-inline-test-cfg.cases \
                tests/cli/public-loader-import-identity.cases \
                tests/cli/public-parser-must-use.cases \
                tests/cli/public-result-must-use.cases \
                tests/cli/public-tool-diagnostic-codes.cases \
                tests/cli/public-explain-examples.cases \
                tests/cli/public-expand.cases \
                tests/cli/public-expand-provenance.cases \
                tests/cli/public-include-permission.cases \
                tests/cli/public-cli-events.cases \
                tests/cli/public-doc-events.cases \
                tests/cli/public-target-cfg.cases \
                tests/cli/public-compiler-telemetry.cases \
                tests/cli/public-compile-events.cases \
                tests/cli/public-cache-query.cases \
                tests/cli/public-lint-extra-tli.cases \
                tests/cli/public-root-read.cases \
                tests/cli/public-cold-generated-import.cases \
                tests/cli/public-generated-importer-local-shadow.cases \
                tests/cli/public-extra-tli-replay-owner.cases \
                tests/cli/public-c285-ownership-validate-box.cases \
                tests/cli/public-lint-extra-tli-errors.cases \
                tests/cli/public-test-name.cases \
                tests/cli/public-parse-budget.cases \
                tests/cli/public-max-errors-edges.cases \
                tests/cli/public-package-operation-events.cases \
                tests/cli/public-discovery.cases \
                tests/cli/public-lint-concurrency-outcomes.cases \
                tests/cli/public-help.cases \
                tests/cli/public-lsp.cases \
                tests/cli/public-lsp-configured-lint.cases \
                tests/cli/public-lsp-max-errors.cases
            ;;
        *) usage ;;
    esac
}

# The groups replaced one tests/cli/public-*.cases glob, so a transcript file
# that joins no group must fail here instead of leaving CI silently.
cli_transcripts_inventory() {
    for _cli_file in tests/cli/public-*.cases; do
        _cli_parts=$({ cli_transcripts_files 1; cli_transcripts_files 2; cli_transcripts_files 3; cli_transcripts_files 4; } |
            grep -cxF "$_cli_file" || true)
        [ "$_cli_parts" = 1 ] ||
            fail "$_cli_file belongs to $_cli_parts transcript groups; a public-*.cases file belongs to exactly one cli-transcripts part"
    done
}

verify_cli_transcripts() {
    cli_transcripts_inventory
    require_compiler
    if [ -z "${TYPELISP_CODEGEN_CASES_WORKERS:-}" ]; then
        case "$(uname -s):$1" in
            MINGW*:1 | MSYS*:1 | CYGWIN*:1 | \
            MINGW*:3 | MSYS*:3 | CYGWIN*:3 | \
            MINGW*:4 | MSYS*:4 | CYGWIN*:4)
                export TYPELISP_CODEGEN_CASES_WORKERS=6
                ;;
            MINGW*:2 | MSYS*:2 | CYGWIN*:2)
                export TYPELISP_CODEGEN_CASES_WORKERS=4
                ;;
        esac
    fi
    set -f
    # Each public fragment keeps mutable fixtures under its own work directory.
    # The native runner still serializes cases that can write shared file state.
    # shellcheck disable=SC2046
    TYPELISP_CODEGEN_CASES_SHARE_FRAGMENTS=1 \
        scripts/verify-codegen-cases.sh $(cli_transcripts_files "$1")
    set +f
}

if [ "$PART" != corpora ]; then
    case "$PART" in
        cli-transcripts-1 | cli-transcripts-2 | cli-transcripts-3 | cli-transcripts-4)
            verify_cli_transcripts "${PART#cli-transcripts-}" ;;
        *) usage ;;
    esac
    echo "public tool verification passed"
    exit 0
fi

# The corpora part is the series below: everything the single gate ran after
# its transcripts, unchanged and in the same order.
. "$ROOT/scripts/lib-ci-timing.sh"

SPEC_CORPUS_WORKERS=${TYPELISP_SPEC_CORPUS_WORKERS:-4}
case "$SPEC_CORPUS_WORKERS" in
    1 | 2 | 3 | 4 | 5 | 6 | 7 | 8) ;;
    *)
        echo "invalid TYPELISP_SPEC_CORPUS_WORKERS: $SPEC_CORPUS_WORKERS (expected 1-8)" >&2
        exit 2
        ;;
esac

SPEC_IS_WINDOWS=0
case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) SPEC_IS_WINDOWS=1 ;;
esac

require_compiler

start_public_phase() {
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        public_phase_started=$CI_TIMING_NOW_MS
    fi
}

finish_public_phase() {
    if ci_timing_enabled; then
        ci_timing_set_now_ms
        ci_timing_record_elapsed "$1" "$2" "$((CI_TIMING_NOW_MS - public_phase_started))" 0
    fi
}

echo "[public-tools] package artifact freshness"
start_public_phase
sh scripts/verify-package-artifact-freshness.sh
finish_public_phase package freshness
echo "[public-tools] LSP transcript batch manifest contract"
start_public_phase
sh scripts/verify-lsp-transcript-batch.sh
finish_public_phase lsp batch-contract
echo "[public-tools] corpus result-check self-test"
start_public_phase
sh tests/public-tools/test-result-checks.sh
finish_public_phase corpus result-check-self-test
echo "[public-tools] LSP corpus"
sh tests/public-tools/run-corpus.sh lsp
echo "[public-tools] copied-compiler embedded source"
start_public_phase
sh tests/public-tools/embedded-stdlib-source.sh "$COMPILER"
finish_public_phase embedded-source copied-compiler
echo "[public-tools] REPL corpus"
start_public_phase
sh tests/public-tools/run-corpus.sh repl
finish_public_phase repl corpus

echo "[public-tools] SPEC metadata examples"
start_public_phase
SPEC_WORK="$ROOT/target/public-tool-verify/spec"
rm -rf "$SPEC_WORK"
mkdir -p "$SPEC_WORK"
SPEC_MANIFEST="$SPEC_WORK/manifest.txt"
awk -v out="$SPEC_WORK" '
function die(msg) {
    print msg > "/dev/stderr"
    exit 1
}
function is_key_char(ch) {
    return ch ~ /^[A-Za-z0-9_-]$/
}
function clear_meta(    key) {
    for (key in meta) {
        delete meta[key]
    }
}
function parse_meta(text, line,    i, n, ch, key, value, closed, esc) {
    clear_meta()
    i = 1
    n = length(text)
    while (i <= n) {
        ch = substr(text, i, 1)
        while (i <= n && ch ~ /^[ \t]$/) {
            i++
            ch = substr(text, i, 1)
        }
        if (i > n) {
            break
        }

        key = ""
        while (i <= n && is_key_char(substr(text, i, 1))) {
            key = key substr(text, i, 1)
            i++
        }
        if (key == "") {
            die("SPEC.md:" line " has malformed metadata near `" substr(text, i) "`")
        }
        if (substr(text, i, 1) != "=") {
            die("SPEC.md:" line " metadata key `" key "` must be followed by `=`")
        }
        i++

        if (substr(text, i, 1) == "\"") {
            i++
            value = ""
            closed = 0
            while (i <= n) {
                ch = substr(text, i, 1)
                if (ch == "\"") {
                    i++
                    closed = 1
                    break
                }
                if (ch == "\\") {
                    i++
                    if (i > n) {
                        die("SPEC.md:" line " has a trailing escape in metadata")
                    }
                    esc = substr(text, i, 1)
                    if (esc == "n") {
                        value = value "\n"
                    } else if (esc == "r") {
                        value = value "\r"
                    } else if (esc == "t") {
                        value = value "\t"
                    } else if (esc == "\"") {
                        value = value "\""
                    } else if (esc == "\\") {
                        value = value "\\"
                    } else {
                        die("SPEC.md:" line " has unsupported metadata escape `\\" esc "`")
                    }
                    i++
                    continue
                }
                value = value ch
                i++
            }
            if (!closed) {
                die("SPEC.md:" line " has an unterminated quoted metadata value")
            }
        } else {
            value = ""
            while (i <= n && substr(text, i, 1) !~ /^[ \t]$/) {
                value = value substr(text, i, 1)
                i++
            }
            if (value == "") {
                die("SPEC.md:" line " metadata key `" key "` has no value")
            }
        }

        if (key in meta) {
            die("SPEC.md:" line " has duplicate metadata key `" key "`")
        }
        meta[key] = value
    }
}
function required(line, example, key,    value) {
    if (!(key in meta)) {
        if (example == "") {
            die("SPEC.md:" line " lisp fence is missing metadata `" key "`")
        }
        die("SPEC.md:" line " example `" example "` is missing required metadata `" key "`")
    }
    value = meta[key]
    delete meta[key]
    return value
}
function reject_remaining(line, name,    key) {
    for (key in meta) {
        die("SPEC.md:" line " example `" name "` has unsupported metadata key `" key "`")
    }
}
function validate_name(line, name) {
    if (name == "" || name !~ /^[A-Za-z0-9_-]+$/) {
        die("SPEC.md:" line " example `" name "` must use only ASCII letters, digits, `-`, or `_`")
    }
}
function finish_example(    mode, name, reason, exit_code, stdout_file, source_file) {
    mode = required(opening_line, "", "test")
    name = required(opening_line, mode, "name")
    validate_name(opening_line, name)
    if (name in seen) {
        die("SPEC.md:" opening_line " example `" name "` duplicates a previous name")
    }
    seen[name] = 1

    if (mode == "ignore") {
        reason = required(opening_line, name, "reason")
        if (reason ~ /^[ \t]*$/) {
            die("SPEC.md:" opening_line " example `" name "` has an empty ignore reason")
        }
        reject_remaining(opening_line, name)
        print name "|ignore|"
        return
    }

    source_file = out "/" name ".tl"
    printf "%s", source > source_file
    close(source_file)

    if (mode == "check" || mode == "compile") {
        reject_remaining(opening_line, name)
        print name "|" mode "|"
        return
    }

    if (mode == "run") {
        exit_code = required(opening_line, name, "exit")
        if (exit_code !~ /^-?[0-9]+$/) {
            die("SPEC.md:" opening_line " example `" name "` has invalid exit code `" exit_code "`")
        }
        stdout_file = out "/" name ".stdout"
        printf "%s", required(opening_line, name, "stdout") > stdout_file
        close(stdout_file)
        reject_remaining(opening_line, name)
        print name "|run|" exit_code
        return
    }

    die("SPEC.md:" opening_line " example `" name "` has unknown test mode `" mode "`")
}
BEGIN {
    in_fence = 0
    in_other_fence = 0
    count = 0
}
{
    trimmed = $0
    sub(/^[ \t]*/, "", trimmed)

    if (in_fence) {
        if (trimmed ~ /^```/) {
            finish_example()
            in_fence = 0
            source = ""
            next
        }
        source = source $0 "\n"
        next
    }

    if (in_other_fence) {
        if (trimmed ~ /^```/) {
            in_other_fence = 0
        }
        next
    }

    if (trimmed ~ /^```lisp([ \t].*)?$/) {
        info = trimmed
        sub(/^```lisp[ \t]*/, "", info)
        if (info == "") {
            die("SPEC.md:" NR " lisp fence is missing test= metadata")
        }
        parse_meta(info, NR)
        opening_line = NR
        source = ""
        in_fence = 1
        count++
        next
    }

    if (trimmed ~ /^```/) {
        in_other_fence = 1
    }
}
END {
    if (in_fence) {
        die("SPEC.md:" opening_line " has an unclosed Markdown fence")
    }
    if (count == 0) {
        die("SPEC.md should contain metadata-bearing lisp examples")
    }
}
' SPEC.md > "$SPEC_MANIFEST"

spec_active_count=0
spec_ignored_count=0
spec_shard=0
while IFS='|' read -r spec_name spec_mode spec_value; do
    [ -n "$spec_name" ] || continue
    case "$spec_mode" in
        ignore)
            spec_ignored_count=$((spec_ignored_count + 1))
            continue
            ;;
        check | compile | run) ;;
        *) fail "unknown SPEC manifest mode for $spec_name: $spec_mode" ;;
    esac
    spec_active_count=$((spec_active_count + 1))
    printf '%s|%s|%s\n' "$spec_name" "$spec_mode" "$spec_value" >> "$SPEC_WORK/shard-$spec_shard"
    spec_shard=$(((spec_shard + 1) % SPEC_CORPUS_WORKERS))
done < "$SPEC_MANIFEST"

run_spec_example_job() {
    out="$SPEC_WORK/$spec_name.out"
    err="$SPEC_WORK/$spec_name.err"
    case "$spec_mode" in
        check) set -- check "$SPEC_WORK/$spec_name.tl"; spec_value=0 ;;
        compile) set -- compile "$SPEC_WORK/$spec_name.tl" -o "$SPEC_WORK/$spec_name.s"; spec_value=0 ;;
        run) set -- run "$SPEC_WORK/$spec_name.tl" ;;
        *)
            echo "FAIL: unknown SPEC manifest mode for $spec_name: $spec_mode"
            return 1
            ;;
    esac
    code=0
    "$COMPILER" "$@" > "$out" 2> "$err" || code=$?
    if [ "$code" -ne "$spec_value" ]; then
        {
            sed 's/^/  /' "$out" "$err" || true
            echo "FAIL: spec-$spec_name expected exit $spec_value, got $code"
        }
        return 1
    fi
    [ "$spec_mode" = run ] || return 0
    expected="$SPEC_WORK/$spec_name.stdout"
    if [ "$SPEC_IS_WINDOWS" -eq 1 ]; then
        tr -d '\r' < "$out" > "$out.lf" || return 1
        tr -d '\r' < "$expected" > "$out.expected" || return 1
        out="$out.lf"
        expected="$SPEC_WORK/$spec_name.out.expected"
    fi
    if ! cmp -s "$out" "$expected"; then
        echo "FAIL: spec-$spec_name produced unexpected stdout"
        return 1
    fi
    if [ -s "$err" ]; then
        echo "FAIL: spec-$spec_name wrote unexpected stderr: $(cat "$err")"
        return 1
    fi
    return 0
}

run_spec_shard() {
    while IFS='|' read -r spec_name spec_mode spec_value <&3; do
        spec_status=0
        run_spec_example_job 3<&- </dev/null > "$SPEC_WORK/$spec_name.replay" 2>&1 || spec_status=$?
        printf '%s\n' "$spec_status" > "$SPEC_WORK/$spec_name.status"
    done 3< "$1"
}

if [ "$spec_active_count" -gt 0 ]; then
    echo "[public-tools] running $spec_active_count SPEC example(s) ($spec_ignored_count ignored) with $SPEC_CORPUS_WORKERS worker(s)"
    spec_pids=
    for shard in "$SPEC_WORK"/shard-*; do
        (run_spec_shard "$shard") &
        spec_pids="$spec_pids $!"
    done
    spec_worker_failed=0
    for worker in $spec_pids; do
        wait "$worker" || spec_worker_failed=1
    done

    spec_passed=0
    while IFS='|' read -r spec_name spec_mode spec_value; do
        [ "$spec_mode" != ignore ] || continue
        [ ! -s "$SPEC_WORK/$spec_name.replay" ] || cat "$SPEC_WORK/$spec_name.replay" >&2
        if [ -f "$SPEC_WORK/$spec_name.status" ] &&
            IFS= read -r spec_status < "$SPEC_WORK/$spec_name.status" &&
            [ "$spec_status" = 0 ]; then
            spec_passed=$((spec_passed + 1))
        else
            echo "FAIL: spec-$spec_name did not report success" >&2
        fi
    done < "$SPEC_MANIFEST"

    if [ "$spec_worker_failed" -ne 0 ] || [ "$spec_passed" -ne "$spec_active_count" ]; then
        fail "SPEC metadata shards did not complete all examples ($spec_passed/$spec_active_count)"
    fi
fi
finish_public_phase spec examples

echo "public tool verification passed"
