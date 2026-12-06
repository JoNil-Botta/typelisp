# lib-lint-baseline.sh - shared repository lint-baseline helpers for the lint
# gates (docs/lint-baselines.md). Source after ROOT is set.

LINT_BASELINE="$ROOT/scripts/typelisp-source-lint-baseline.jsonl"

# lint_baseline_select LIST OUT: write the baseline rows for the sources named
# in LIST (one repository-relative path per line) to OUT. Succeeds only when at
# least one row applies; the chunk then checks against OUT instead of --check.
lint_baseline_select() {
    [ -f "$LINT_BASELINE" ] || return 1
    rm -f "$2"
    awk -F '"' -v out="$2" '
        FILENAME == ARGV[1] { if ($0 != "") chunk[$0] = 1; next }
        FNR == 1 { header = $0; next }
        ($4 in chunk) {
            if (!rows++) print header > out
            print > out
        }
        END { exit rows ? 0 : 1 }
    ' "$1" "$LINT_BASELINE"
}


# lint_baseline_clean STDOUT: baseline mode lets warnings pass, so succeed only
# when the summary reports no new and no unbaselineable finding.
lint_baseline_clean() {
    awk '
        /^lint baseline: / {
            seen = 1
            for (i = 3; i <= NF; i++) {
                split($i, kv, "=")
                if ((kv[1] == "new" || kv[1] == "ambiguous-or-unbaselineable") && kv[2] != 0) bad = 1
            }
        }
        END { exit (seen && !bad) ? 0 : 1 }
    ' "$1"
}
