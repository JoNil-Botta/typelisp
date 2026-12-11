#!/usr/bin/env sh
set -eu
# check-compiler-scaling.sh - compiler cost growth along one input dimension.
#
# The instruction-count gate pins the compiler's cost on fixed inputs. It cannot
# see a cost that is fine at today's sizes and quadratic in the size of a
# function, a struct or a module. This gate measures that directly.
#
# For every row of perf/compiler-scaling-budgets.tsv it generates three
# self-checking programs of sizes S < M < L along one dimension with
# tools/compiler-scaling, proves each program still computes its expected
# result, measures the compiler under Cachegrind on each, and derives two
# numbers in which the compiler's fixed start-up cost cancels:
#
#   marginal  (Ir(L) - Ir(M)) / (L - M)      instructions per added unit
#   growth    marginal / ((Ir(M) - Ir(S)) / (M - S))
#
# growth is 1.0 for a linear cost. With sizes in ratio 1:2:4 it is 2.0 for a
# quadratic one. Both numbers must stay within the row's tolerance of the
# checked values, in either direction: an improvement is accepted by committing
# the refreshed row, exactly like the instruction-count baselines.
#
# A regression beyond the band always fails. An improvement beyond it is
# attributed main-relative, so only the change that moves a counter is told to
# refresh its row. Every push to main publishes main's own measurements
# (--write-reference, artifact `compiler-scaling-reference` of
# .github/workflows/self-compile-reference.yml). A pull_request run looks up
# the nearest such reference on the first-parent chain from its base and
# passes, with a notice, an improvement main already measured beyond the band
# that the PR does not move beyond the same tolerance again, and fails a PR
# that moves such a number back up by more than the tolerance (a regression
# against main). Any other improvement fails the PR when main's reference is
# the tested base itself; against an older reference, or none, it cannot be
# attributed to the PR and passes with a notice. The ratchet then holds on
# main: that workflow's `Compiler scaling ratchet` job (--main-check) judges
# main's own measurements against the rows and against the previous main
# reference, so once main measures a number beyond its band that reference is
# its budget too. It fails on a regression against either and reports a stale
# improvement as a warning until a PR refreshes the row.
#
# Differences of instruction counts make the result independent of the host's
# environment and paths (they move the absolute count by a few hundred
# instructions), so a local refresh reproduces the CI values:
#
#   scripts/check-compiler-scaling.sh --update-budgets <compiler>

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

BUDGETS=perf/compiler-scaling-budgets.tsv
WORKDIR=target/compiler-scaling
UPDATE=0
SELF_TEST=0
WRITE_REFERENCE=
MAIN_CHECK=
COMPILER_ARG=
# Percent of the checked marginal cost, and absolute growth, a row may move.
MARGINAL_TOLERANCE_PCT=10
GROWTH_TOLERANCE_MILLI=100
# Main's measurements: the record --write-reference publishes on every push to
# main, and how far up the first-parent chain a PR looks for one.
REFERENCE_SCHEMA=typelisp-compiler-scaling-reference/1
REFERENCE_ARTIFACT=compiler-scaling-reference
REFERENCE_WALK_LIMIT=20
SC_API_ATTEMPTS=3
SC_RETRY_DELAY=10

usage() {
    cat <<'EOF'
usage: scripts/check-compiler-scaling.sh [options] [typelisp-compiler]

Options:
  --budgets FILE     Budget TSV (default: perf/compiler-scaling-budgets.tsv)
  --output DIR       Work directory (default: target/compiler-scaling)
  --update-budgets   Rewrite the measured columns of every budget row
  --write-reference FILE
                     Measure and write main's reference record to FILE; the
                     bands are reported but not enforced (--main-check does)
  --main-check FILE  Fail when the reference record FILE, measured on this
                     commit, is outside any checked band; needs no compiler
  --self-test        Check the comparison logic against fixtures and exit;
                     needs no compiler, valgrind or Linux host
  -h, --help         Show this help

Environment:
  TYPELISP_BIN       Compiler to measure when no argument is given. The script
                     never downloads a compiler.
  GH_TOKEN           In a pull_request run of GitHub Actions, reads main's
                     reference for the tested merge's base.
EOF
}

GATE_FAIL_PREFIX='[compiler-scaling] '
. "$ROOT/scripts/lib-gate.sh"
. "$ROOT/scripts/lib-self-compile.sh"

while [ "$#" -gt 0 ]; do
    case "$1" in
        --budgets)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            BUDGETS=$2
            shift 2
            ;;
        --output)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            WORKDIR=$2
            shift 2
            ;;
        --update-budgets)
            UPDATE=1
            shift
            ;;
        --write-reference)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            WRITE_REFERENCE=$2
            shift 2
            ;;
        --main-check)
            [ "$#" -ge 2 ] || { usage >&2; exit 2; }
            MAIN_CHECK=$2
            shift 2
            ;;
        --self-test)
            SELF_TEST=1
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        -*)
            usage >&2
            exit 2
            ;;
        *)
            [ -z "$COMPILER_ARG" ] || { usage >&2; exit 2; }
            COMPILER_ARG=$1
            shift
            ;;
    esac
done

# Budget rows: dimension phase small medium large marginal_ir growth_milli owner
#   phase         check | opt0 | opt1 | opt2
#   marginal_ir   checked instructions per added unit between medium and large
#   growth_milli  checked growth x 1000
#   owner         `-`, or the issue that owns a row whose growth is not linear
validate_budgets() {
    awk -F '\t' '
        function bad(message) {
            print "[compiler-scaling] " FILENAME ":" FNR ": " message > "/dev/stderr"
            failed = 1
        }
        /^#/ || /^[[:space:]]*$/ { next }
        {
            if (NF != 8) { bad("expected 8 tab-separated fields, found " NF); next }
            if ($1 !~ /^[a-z][a-z0-9-]*$/) bad("invalid dimension: " $1)
            if ($2 !~ /^(check|opt0|opt1|opt2)$/) bad("invalid phase: " $2)
            for (i = 3; i <= 7; i++)
                if ($i !~ /^[1-9][0-9]*$/) bad("field " i " is not a positive integer: " $i)
            if (!($3 + 0 < $4 + 0 && $4 + 0 < $5 + 0)) bad("sizes must increase: " $3 " " $4 " " $5)
            if ($8 != "-" && $8 !~ /^#[1-9][0-9]*$/) bad("owner must be - or #<issue>: " $8)
            if (seen[$1 SUBSEP $2]++) bad("duplicate row: " $1 " " $2)
            rows++
        }
        END {
            if (!failed && rows == 0) {
                print "[compiler-scaling] " FILENAME ": no budget rows" > "/dev/stderr"
                failed = 1
            }
            exit failed ? 1 : 0
        }
    ' "$1"
}

# compare BUDGETS MEASUREMENTS [REFERENCE REFERENCE_COMMIT [IMPROVEMENT_FAILS]]
#   MEASUREMENTS rows: dimension phase ir_small ir_medium ir_large
#   REFERENCE: main's reference record (validate_reference) at REFERENCE_COMMIT
#   IMPROVEMENT_FAILS: 0 reports an improvement that is not inherited without
#   failing (default 1)
# Prints one report line per budget row and fails on any row that is missing,
# unmeasurable, regressed or improved beyond tolerance, and on any measurement
# that has no budget row. A regression beyond the checked band always fails.
# A number that main's reference row (same sizes) measures beyond the band is
# also judged against main: rising more than the tolerance above main fails as
# a regression against main. An improvement passes only when it is inherited
# from main: for each improved number, the reference is itself beyond the band
# and the measurement is within the same tolerance of the reference.
compare() {
    awk -F '\t' \
        -v marginal_pct="$MARGINAL_TOLERANCE_PCT" \
        -v growth_tol="$GROWTH_TOLERANCE_MILLI" \
        -v reference="${3:-}" \
        -v ref_commit="${4:-}" \
        -v improvement_fails="${5:-1}" '
        FNR == NR {
            if ($0 ~ /^#/ || $0 ~ /^[[:space:]]*$/) next
            key = $1 SUBSEP $2
            order[++count] = key
            small[key] = $3; medium[key] = $4; large[key] = $5
            want_marginal[key] = $6; want_growth[key] = $7; owner[key] = $8
            next
        }
        {
            key = $1 SUBSEP $2
            if (!(key in want_marginal)) {
                print $1 " " $2 " | measured without a budget row"
                failed = 1
                next
            }
            if (key in have) {
                print $1 " " $2 " | measured twice"
                failed = 1
                next
            }
            have[key] = 1
            ir_s[key] = $3; ir_m[key] = $4; ir_l[key] = $5
        }
        END {
            if (reference != "") {
                while ((getline line < reference) > 0) {
                    if (line ~ /^#/ || line ~ /^[[:space:]]*$/) continue
                    split(line, f, "\t")
                    key = f[1] SUBSEP f[2]
                    if (!(key in want_marginal) || f[3] != small[key] ||
                        f[4] != medium[key] || f[5] != large[key]) continue
                    low = (f[7] - f[6]) / (f[4] - f[3])
                    high = (f[8] - f[7]) / (f[5] - f[4])
                    if (low <= 0 || high <= 0) continue
                    ref_marginal[key] = int(high + 0.5)
                    ref_growth[key] = int(high * 1000 / low + 0.5)
                }
                close(reference)
            }
            main_name = "main " substr(ref_commit, 1, 12)
            print "row | marginal Ir/unit (checked) | growth (checked) | owner | status"
            for (i = 1; i <= count; i++) {
                key = order[i]
                split(key, part, SUBSEP)
                name = part[1] " " part[2]
                if (!(key in have)) {
                    print name " | <missing> | <missing> | " owner[key] " | missing-measurement"
                    failed = 1
                    continue
                }
                low = (ir_m[key] - ir_s[key]) / (medium[key] - small[key])
                high = (ir_l[key] - ir_m[key]) / (large[key] - medium[key])
                if (low <= 0 || high <= 0) {
                    print name " | n/a | n/a | " owner[key] " | non-increasing-cost"
                    failed = 1
                    continue
                }
                marginal = int(high + 0.5)
                growth = int(high * 1000 / low + 0.5)
                status = "ok"
                slack = want_marginal[key] * marginal_pct / 100
                improved_marginal = (marginal < want_marginal[key] - slack)
                improved_growth = (growth < want_growth[key] - growth_tol)
                # A number main already measures beyond the band is judged
                # against main, in both directions, until the row is refreshed.
                stale_marginal = 0
                stale_growth = 0
                if (key in ref_marginal) {
                    stale_marginal = (ref_marginal[key] < want_marginal[key] - slack)
                    stale_growth = (ref_growth[key] < want_growth[key] - growth_tol)
                    ref_slack = ref_marginal[key] * marginal_pct / 100
                }
                if (marginal > want_marginal[key] + slack || growth > want_growth[key] + growth_tol) {
                    status = "REGRESSION"
                    failed = 1
                } else if ((stale_marginal && marginal > ref_marginal[key] + ref_slack) ||
                    (stale_growth && growth > ref_growth[key] + growth_tol)) {
                    status = sprintf("REGRESSION against %s (measures %d, %.3f)", \
                        main_name, ref_marginal[key], ref_growth[key] / 1000)
                    failed = 1
                } else if (improved_marginal || improved_growth) {
                    inherited = 1
                    if (improved_marginal)
                        inherited = (stale_marginal && marginal >= ref_marginal[key] - ref_slack)
                    if (inherited && improved_growth)
                        inherited = (stale_growth && growth >= ref_growth[key] - growth_tol)
                    if (inherited) {
                        status = "improvement inherited from " main_name " (main must refresh the row)"
                    } else if (key in ref_marginal) {
                        status = sprintf("IMPROVEMENT (refresh the row; %s measures %d, %.3f)", \
                            main_name, ref_marginal[key], ref_growth[key] / 1000)
                        if (improvement_fails) failed = 1
                    } else {
                        status = "IMPROVEMENT (refresh the row)"
                        if (improvement_fails) failed = 1
                    }
                }
                printf "%s | %d (%d) | %.3f (%.3f) | %s | %s\n", name, marginal, \
                    want_marginal[key], growth / 1000, want_growth[key] / 1000, owner[key], status
            }
            exit failed ? 1 : 0
        }
    ' "$1" "$2"
}

# refresh BUDGETS MEASUREMENTS: rewrite the two measured columns in place,
# keeping comments, order, sizes and owners.
refresh() {
    awk -F '\t' -v OFS='\t' '
        FNR == NR {
            key = $1 SUBSEP $2
            ir_s[key] = $3; ir_m[key] = $4; ir_l[key] = $5
            have[key] = 1
            next
        }
        /^#/ || /^[[:space:]]*$/ { print; next }
        {
            key = $1 SUBSEP $2
            if (!(key in have)) {
                print "[compiler-scaling] no measurement for " $1 " " $2 > "/dev/stderr"
                failed = 1
                print
                next
            }
            low = (ir_m[key] - ir_s[key]) / ($4 - $3)
            high = (ir_l[key] - ir_m[key]) / ($5 - $4)
            if (low <= 0 || high <= 0) {
                print "[compiler-scaling] non-increasing cost for " $1 " " $2 > "/dev/stderr"
                failed = 1
                print
                next
            }
            $6 = int(high + 0.5)
            $7 = int(high * 1000 / low + 0.5)
            print
        }
        END { exit failed ? 1 : 0 }
    ' "$2" "$1"
}

# A reference record is main's measurement of one commit:
#   # typelisp-compiler-scaling-reference/1
#   # commit <sha>
#   dimension phase small medium large ir_small ir_medium ir_large
#
# write_reference BUDGETS MEASUREMENTS COMMIT  ->  the record on stdout.
write_reference() {
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$3"
    awk -F '\t' -v OFS='\t' '
        FNR == NR { measured[$1 SUBSEP $2] = $3 OFS $4 OFS $5; next }
        /^#/ || /^[[:space:]]*$/ { next }
        {
            key = $1 SUBSEP $2
            if (!(key in measured)) {
                print "[compiler-scaling] no measurement for " $1 " " $2 > "/dev/stderr"
                failed = 1
                next
            }
            print $1, $2, $3, $4, $5, measured[key]
        }
        END { exit failed ? 1 : 0 }
    ' "$2" "$1"
}

# validate_reference FILE COMMIT: a well-formed record measured on COMMIT.
validate_reference() {
    awk -F '\t' -v schema="$REFERENCE_SCHEMA" -v commit="$2" '
        function bad(message) {
            print "[compiler-scaling] " FILENAME ":" FNR ": " message > "/dev/stderr"
            failed = 1
        }
        FNR == 1 { if ($0 != "# " schema) bad("expected # " schema); next }
        FNR == 2 { if ($0 != "# commit " commit) bad("expected # commit " commit); next }
        /^#/ || /^[[:space:]]*$/ { next }
        {
            if (NF != 8) { bad("expected 8 tab-separated fields, found " NF); next }
            if ($1 !~ /^[a-z][a-z0-9-]*$/) bad("invalid dimension: " $1)
            if ($2 !~ /^(check|opt0|opt1|opt2)$/) bad("invalid phase: " $2)
            for (i = 3; i <= 8; i++)
                if ($i !~ /^[1-9][0-9]*$/) bad("field " i " is not a positive integer: " $i)
            if (seen[$1 SUBSEP $2]++) bad("duplicate row: " $1 " " $2)
            rows++
        }
        END {
            if (!failed && rows == 0) {
                print "[compiler-scaling] " FILENAME ": no reference rows" > "/dev/stderr"
                failed = 1
            }
            exit failed ? 1 : 0
        }
    ' "$1"
}

# main_check BUDGETS REFERENCE COMMIT SCRATCH [PREVIOUS PREVIOUS_COMMIT]
#   Judge main's own record for COMMIT against the checked rows and, held from
#   above like a PR, against PREVIOUS, the previous main reference: fails on a
#   regression against either; a stale improvement is reported, not failed.
main_check() {
    validate_reference "$2" "$3" || return 1
    awk -F '\t' -v OFS='\t' '
        FNR == NR {
            if ($0 ~ /^#/ || $0 ~ /^[[:space:]]*$/) next
            sizes[$1 SUBSEP $2] = $3 " " $4 " " $5
            next
        }
        /^#/ || /^[[:space:]]*$/ { next }
        {
            key = $1 SUBSEP $2
            if ((key in sizes) && sizes[key] != $3 " " $4 " " $5) {
                print "[compiler-scaling] " $1 " " $2 ": reference sizes " $3 " " $4 " " $5 \
                    " differ from the budget row (" sizes[key] ")" > "/dev/stderr"
                failed = 1
            }
            print $1, $2, $6, $7, $8
        }
        END { exit failed ? 1 : 0 }
    ' "$1" "$2" > "$4" || return 1
    compare "$1" "$4" "${5:-}" "${6:-}" 0
}

# main_reference_lookup BASE DIR
#   Find main's reference for BASE, the tested merge's first parent, or for the
#   nearest of its first-parent ancestors that has one (a newer main commit's
#   reference may still be pending). A commit whose push run was coalesced
#   never has one and is not counted. Sets REFERENCE (the record, or empty),
#   REFERENCE_COMMIT and REFERENCE_NOTE, the one line that says which reference
#   was used or why none was.
main_reference_lookup() {
    REFERENCE=
    REFERENCE_COMMIT=
    _mrl_commit=$1
    _mrl_n=0
    _mrl_step=0
    while [ "$_mrl_n" -lt "$REFERENCE_WALK_LIMIT" ] && [ "$_mrl_step" -lt 200 ]; do
        _mrl_dir=$2/$_mrl_step
        sc_fetch_run_artifact reference "$_mrl_commit" "$SC_REFERENCE_JOB_NAME" \
            "$REFERENCE_ARTIFACT" "$_mrl_dir"
        if [ "$SC_RUN_STATUS" = api-error ]; then
            REFERENCE_NOTE="none ($(tr '\n' ' ' < "$_mrl_dir/reasons"))"
            return 0
        fi
        if [ "$SC_RUN_STATUS" = ok ] && [ "$SC_JOB_CONCLUSION" != success ]; then
            echo "reference: job '$SC_REFERENCE_JOB_NAME' of run $SC_RUN_ID concluded $SC_JOB_CONCLUSION" \
                >> "$_mrl_dir/reasons"
        elif [ "$SC_RUN_STATUS" = ok ]; then
            if validate_reference "$_mrl_dir/artifact/record.tsv" "$_mrl_commit" \
                2>> "$_mrl_dir/reasons"; then
                REFERENCE=$_mrl_dir/artifact/record.tsv
                REFERENCE_COMMIT=$_mrl_commit
                REFERENCE_NOTE="$_mrl_commit (run $SC_RUN_ID, $_mrl_step first-parent commits before $1)"
                [ "$_mrl_step" -eq 0 ] || REFERENCE_NOTE="$REFERENCE_NOTE; skipped: $2/skipped.log"
                return 0
            fi
        fi
        cat "$_mrl_dir/reasons" >> "$2/skipped.log"
        if ! sc_api "repos/$GITHUB_REPOSITORY/commits/$_mrl_commit" "$_mrl_dir/commit.json" ||
            ! _mrl_commit=$(jq -er '.parents[0].sha | select(test("^[0-9a-f]{40}$"))' \
                "$_mrl_dir/commit.json"); then
            REFERENCE_NOTE="none (reading the parent of $_mrl_commit failed)"
            return 0
        fi
        [ "$SC_RUN_COALESCED" = yes ] || _mrl_n=$((_mrl_n + 1))
        _mrl_step=$((_mrl_step + 1))
    done
    REFERENCE_NOTE="none within $REFERENCE_WALK_LIMIT measured first-parent commits of $1"
}

self_test() {
    _st=$(mktemp -d "${TMPDIR:-/tmp}/compiler-scaling-self-test.XXXXXX")
    trap 'rm -rf "$_st"' EXIT HUP INT TERM
    _st_status=0
    expect() {
        _label=$1
        _want=$2
        shift 2
        _got=0
        "$@" > "$_st/out" 2> "$_st/err" || _got=$?
        if [ "$_got" -ne "$_want" ]; then
            echo "self-test $_label: expected exit $_want, got $_got" >&2
            sed 's/^/    /' "$_st/out" "$_st/err" >&2
            _st_status=1
        fi
    }
    expect_text() {
        _label=$1
        _text=$2
        if ! grep -F -- "$_text" "$_st/out" "$_st/err" > /dev/null; then
            echo "self-test $_label: output does not contain: $_text" >&2
            _st_status=1
        fi
    }
    # Linear: 100 Ir per unit at both steps. Quadratic-ish: 100 then 200.
    printf 'decls\tcheck\t100\t200\t400\t100\t1000\t-\n' > "$_st/budgets"
    printf 'cfg\topt1\t100\t200\t400\t200\t2000\t#1\n' >> "$_st/budgets"
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/ok"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/ok"

    expect budgets-valid 0 validate_budgets "$_st/budgets"
    expect ok 0 compare "$_st/budgets" "$_st/ok"
    expect_text ok "decls check | 100 (100) | 1.000 (1.000) | - | ok"
    expect_text ok "cfg opt1 | 200 (200) | 2.000 (2.000) | #1 | ok"

    # Within tolerance: +9% marginal and +0.09 growth.
    printf 'decls\tcheck\t50000\t60000\t81800\n' > "$_st/m"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m"
    expect within-tolerance 0 compare "$_st/budgets" "$_st/m"

    # A linear row that turns quadratic.
    printf 'decls\tcheck\t50000\t60000\t100000\n' > "$_st/m"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m"
    expect regression 1 compare "$_st/budgets" "$_st/m"
    expect_text regression "decls check | 200 (100) | 2.000 (1.000) | - | REGRESSION"

    # Same growth, 20% more per unit everywhere.
    printf 'decls\tcheck\t50000\t62000\t86000\n' > "$_st/m"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m"
    expect marginal-regression 1 compare "$_st/budgets" "$_st/m"
    expect_text marginal-regression "decls check | 120 (100) | 1.000 (1.000) | - | REGRESSION"

    # The owned quadratic row becomes linear: accepted only by refreshing it.
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m"
    printf 'cfg\topt1\t50000\t60000\t80000\n' >> "$_st/m"
    expect improvement 1 compare "$_st/budgets" "$_st/m"
    expect_text improvement "cfg opt1 | 100 (200) | 1.000 (2.000) | #1 | IMPROVEMENT (refresh the row)"

    # Main-relative attribution. $_st/m has cfg opt1 improved to 100 / 1.000.
    _st_main=1111111111111111111111111111111111111111
    reference_fixture() {
        printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_main" > "$_st/$1"
        printf 'decls\tcheck\t100\t200\t400\t50000\t60000\t80000\n' >> "$_st/$1"
        printf '%s\n' "$2" >> "$_st/$1"
    }
    # Main already measures the improvement: inherited, the PR passes.
    reference_fixture ref-improved 'cfg	opt1	100	200	400	50000	60000	80000'
    expect inherited-improvement 0 compare "$_st/budgets" "$_st/m" "$_st/ref-improved" "$_st_main"
    expect_text inherited-improvement \
        "cfg opt1 | 100 (200) | 1.000 (2.000) | #1 | improvement inherited from main 111111111111 (main must refresh the row)"
    # Main is within the band: the PR moved the counter and must refresh.
    reference_fixture ref-ok 'cfg	opt1	100	200	400	50000	60000	100000'
    expect pr-improvement 1 compare "$_st/budgets" "$_st/m" "$_st/ref-ok" "$_st_main"
    expect_text pr-improvement "cfg opt1 | 100 (200) | 1.000 (2.000) | #1 | IMPROVEMENT (refresh the row; main 111111111111 measures 200, 2.000)"
    # Main is stale at 150 / 1.500 and the PR moves on to 100 / 1.000.
    reference_fixture ref-partial 'cfg	opt1	100	200	400	50000	60000	90000'
    expect pr-further-improvement 1 compare "$_st/budgets" "$_st/m" "$_st/ref-partial" "$_st_main"
    expect_text pr-further-improvement "measures 150, 1.500)"
    # The same, one number at a time. Main 150 / 1.000, the PR 100 / 1.000.
    reference_fixture ref-marginal 'cfg	opt1	100	200	400	50000	65000	95000'
    expect pr-further-marginal 1 compare "$_st/budgets" "$_st/m" "$_st/ref-marginal" "$_st_main"
    # Main 120 / 1.500, the PR 120 / 1.000.
    reference_fixture ref-growth-stale 'cfg	opt1	100	200	400	50000	58000	82000'
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m4"
    printf 'cfg\topt1\t50000\t62000\t86000\n' >> "$_st/m4"
    expect pr-further-growth 1 compare "$_st/budgets" "$_st/m4" "$_st/ref-growth-stale" "$_st_main"
    expect_text pr-further-growth "cfg opt1 | 120 (200) | 1.000 (2.000) | #1 | IMPROVEMENT (refresh the row; main 111111111111 measures 120, 1.500)"
    # Main drifted inside the band (decls 92, then growth 0.950) and the PR
    # takes it past the band (88, then 0.880): the PR crossed it, so it
    # refreshes, although it is within tolerance of main.
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_main" > "$_st/ref-drift"
    printf 'decls\tcheck\t100\t200\t400\t50000\t59200\t77600\n' >> "$_st/ref-drift"
    printf 'cfg\topt1\t100\t200\t400\t50000\t60000\t100000\n' >> "$_st/ref-drift"
    printf 'decls\tcheck\t50000\t58800\t76400\n' > "$_st/m5"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m5"
    expect pr-crosses-marginal-band 1 compare "$_st/budgets" "$_st/m5" "$_st/ref-drift" "$_st_main"
    expect_text pr-crosses-marginal-band "decls check | 88 (100) | 1.000 (1.000) | - | IMPROVEMENT (refresh the row; main 111111111111 measures 92, 1.000)"
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_main" > "$_st/ref-drift"
    printf 'decls\tcheck\t100\t200\t400\t50000\t60530\t80530\n' >> "$_st/ref-drift"
    printf 'cfg\topt1\t100\t200\t400\t50000\t60000\t100000\n' >> "$_st/ref-drift"
    printf 'decls\tcheck\t50000\t61360\t81360\n' > "$_st/m5"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m5"
    expect pr-crosses-growth-band 1 compare "$_st/budgets" "$_st/m5" "$_st/ref-drift" "$_st_main"
    expect_text pr-crosses-growth-band "decls check | 100 (100) | 0.880 (1.000) | - | IMPROVEMENT (refresh the row; main 111111111111 measures 100, 0.950)"
    # Main is stale at 100 / 1.000 and the PR climbs back inside the checked
    # band (180 / 1.800) or regresses one number (170 / 1.000): a regression
    # against main, which the row would otherwise absorb for good.
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m6"
    printf 'cfg\topt1\t50000\t60000\t96000\n' >> "$_st/m6"
    expect regression-against-main 1 compare "$_st/budgets" "$_st/m6" "$_st/ref-improved" "$_st_main"
    expect_text regression-against-main "cfg opt1 | 180 (200) | 1.800 (2.000) | #1 | REGRESSION against main 111111111111 (measures 100, 1.000)"
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m6"
    printf 'cfg\topt1\t50000\t67000\t101000\n' >> "$_st/m6"
    expect marginal-regression-against-main 1 compare "$_st/budgets" "$_st/m6" "$_st/ref-improved" "$_st_main"
    expect_text marginal-regression-against-main "cfg opt1 | 170 (200) | 1.000 (2.000) | #1 | REGRESSION against main 111111111111 (measures 100, 1.000)"
    # Growth alone climbs back: 104 / 1.300 against main's 100 / 1.000.
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m6"
    printf 'cfg\topt1\t50000\t58000\t78800\n' >> "$_st/m6"
    expect growth-regression-against-main 1 compare "$_st/budgets" "$_st/m6" "$_st/ref-improved" "$_st_main"
    expect_text growth-regression-against-main "cfg opt1 | 104 (200) | 1.300 (2.000) | #1 | REGRESSION against main"
    # Main is stale in growth only (190 / 1.000): a PR
    # marginal of 199 stays within the checked band and is not held to main's.
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m6"
    printf 'cfg\topt1\t50000\t69900\t109700\n' >> "$_st/m6"
    reference_fixture ref-growth 'cfg	opt1	100	200	400	50000	69000	107000'
    expect marginal-not-stale 0 compare "$_st/budgets" "$_st/m6" "$_st/ref-growth" "$_st_main"
    # Within tolerance of a stale main (105 / 1.050): still inherited.
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m2"
    printf 'cfg\topt1\t50000\t60000\t81000\n' >> "$_st/m2"
    expect inherited-within-tolerance 0 compare "$_st/budgets" "$_st/m2" "$_st/ref-improved" "$_st_main"
    # Main's growth is stale but its marginal is not: the PR's marginal
    # improvement is its own. Main 190 / 1.000: low 190, high 190.
    expect pr-marginal-improvement 1 compare "$_st/budgets" "$_st/m" "$_st/ref-growth" "$_st_main"
    # A reference measured at other sizes attributes nothing.
    reference_fixture ref-sizes 'cfg	opt1	100	200	300	50000	60000	70000'
    expect reference-other-sizes 1 compare "$_st/budgets" "$_st/m" "$_st/ref-sizes" "$_st_main"
    expect_text reference-other-sizes "#1 | IMPROVEMENT (refresh the row)"
    reference_fixture ref-flat 'cfg	opt1	100	200	400	50000	50000	80000'
    expect reference-non-increasing 1 compare "$_st/budgets" "$_st/m" "$_st/ref-flat" "$_st_main"
    expect_text reference-non-increasing "#1 | IMPROVEMENT (refresh the row)"
    # A regression fails whatever main measures, even the same regression.
    printf 'decls\tcheck\t50000\t60000\t100000\n' > "$_st/m3"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m3"
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_main" > "$_st/ref-regressed"
    printf 'decls\tcheck\t100\t200\t400\t50000\t60000\t100000\n' >> "$_st/ref-regressed"
    printf 'cfg\topt1\t100\t200\t400\t50000\t60000\t100000\n' >> "$_st/ref-regressed"
    expect regression-with-reference 1 compare "$_st/budgets" "$_st/m3" "$_st/ref-regressed" "$_st_main"
    expect_text regression-with-reference "decls check | 200 (100) | 2.000 (1.000) | - | REGRESSION"

    # Against an older main reference, or none, a PR's improvement is not its
    # own: it passes, reported. A regression still fails.
    expect pr-improvement-unattributed 0 compare "$_st/budgets" "$_st/m" "$_st/ref-ok" "$_st_main" 0
    expect_text pr-improvement-unattributed "| IMPROVEMENT (refresh the row; main 111111111111 measures 200, 2.000)"
    expect pr-improvement-no-reference 0 compare "$_st/budgets" "$_st/m" "" "" 0
    expect regression-unattributed 1 compare "$_st/budgets" "$_st/m3" "$_st/ref-ok" "$_st_main" 0
    expect regression-against-main-unattributed 1 compare "$_st/budgets" "$_st/m6" "$_st/ref-improved" "$_st_main" 0

    # Main ratchet: main's own record judged against its checked rows and the
    # previous main reference. A stale improvement is reported, not failed.
    expect main-check-stale 0 main_check "$_st/budgets" "$_st/ref-improved" "$_st_main" "$_st/mc"
    expect_text main-check-stale "cfg opt1 | 100 (200) | 1.000 (2.000) | #1 | IMPROVEMENT (refresh the row)"
    expect main-check-improves 0 main_check "$_st/budgets" "$_st/ref-improved" "$_st_main" "$_st/mc" \
        "$_st/ref-ok" 2222222222222222222222222222222222222222
    # Once main measured 100 / 1.000, that is the budget from above: a later
    # main commit back at the row's own 200 / 2.000 regresses against it.
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" 3333333333333333333333333333333333333333 > "$_st/ref-back"
    tail -n +3 "$_st/ref-ok" >> "$_st/ref-back"
    expect main-check-back-to-row 1 main_check "$_st/budgets" "$_st/ref-back" \
        3333333333333333333333333333333333333333 "$_st/mc" "$_st/ref-improved" "$_st_main"
    expect_text main-check-back-to-row "cfg opt1 | 200 (200) | 2.000 (2.000) | #1 | REGRESSION against main 111111111111 (measures 100, 1.000)"
    expect main-check-holds 0 main_check "$_st/budgets" "$_st/ref-improved" "$_st_main" "$_st/mc" \
        "$_st/ref-improved" "$_st_main"
    expect_text main-check-holds "improvement inherited from main 111111111111"
    expect main-check-regressed 1 main_check "$_st/budgets" "$_st/ref-regressed" "$_st_main" "$_st/mc"
    expect_text main-check-regressed "| REGRESSION"
    expect main-check-ok 0 main_check "$_st/budgets" "$_st/ref-ok" "$_st_main" "$_st/mc"
    expect main-check-other-commit 1 main_check "$_st/budgets" "$_st/ref-ok" \
        2222222222222222222222222222222222222222 "$_st/mc"
    expect main-check-other-sizes 1 main_check "$_st/budgets" "$_st/ref-sizes" "$_st_main" "$_st/mc"
    expect_text main-check-other-sizes "differ from the budget row"
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_main" > "$_st/ref-missing"
    printf 'decls\tcheck\t100\t200\t400\t50000\t60000\t80000\n' >> "$_st/ref-missing"
    expect main-check-missing-row 1 main_check "$_st/budgets" "$_st/ref-missing" "$_st_main" "$_st/mc"

    # The written record round-trips through validation.
    write_reference "$_st/budgets" "$_st/ok" "$_st_main" > "$_st/written" 2> "$_st/err" ||
        _st_status=1
    expect write-reference-valid 0 validate_reference "$_st/written" "$_st_main"
    expect main-check-written 0 main_check "$_st/budgets" "$_st/written" "$_st_main" "$_st/mc"
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m-one"
    expect write-reference-missing 1 write_reference "$_st/budgets" "$_st/m-one" "$_st_main"

    # Lookup of main's reference with the GitHub API replaced by fixtures:
    # base B (its reference job still running) -> P (reference job failed)
    # -> Q (published). API fixtures are files named after the endpoint.
    GITHUB_REPOSITORY=o/r
    _st_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
    _st_p=cccccccccccccccccccccccccccccccccccccccc
    _st_q=dddddddddddddddddddddddddddddddddddddddd
    mkdir -p "$_st/api"
    sc_api() {
        _sta=$(printf '%s' "$1" | sed 's/^repos\/o\/r\///; s/[^A-Za-z0-9]/_/g')
        [ -f "$_st/api/$_sta" ] || return 1
        cp "$_st/api/$_sta" "$2"
    }
    sc_download_artifact() {
        mkdir -p "$2" && cp "$_st/api/artifact-$1.tsv" "$2/record.tsv"
    }
    api_fixture() {
        printf '%s\n' "$2" > "$_st/api/$(printf '%s' "$1" | sed 's/[^A-Za-z0-9]/_/g')"
    }
    run_fixture() {
        api_fixture "actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$1&per_page=50" \
            "{\"total_count\":1,\"workflow_runs\":[{\"id\":$2,\"run_number\":$2,\"run_attempt\":1,\"status\":\"$3\",\"conclusion\":null,\"event\":\"push\",\"head_branch\":\"main\",\"head_sha\":\"$1\",\"path\":\"$SC_REFERENCE_WORKFLOW\",\"repository\":{\"full_name\":\"o/r\"},\"head_repository\":{\"full_name\":\"o/r\"}}]}"
        api_fixture "actions/runs/$2/jobs?filter=all&per_page=100" \
            "{\"jobs\":[{\"name\":\"$SC_REFERENCE_JOB_NAME\",\"run_attempt\":1,\"status\":\"$3\",\"conclusion\":$4,\"started_at\":\"t\",\"completed_at\":null,\"runner_name\":\"r\"}]}"
        api_fixture "actions/runs/$2/artifacts?name=$REFERENCE_ARTIFACT&per_page=100" \
            "{\"artifacts\":[{\"id\":$2$2,\"name\":\"$REFERENCE_ARTIFACT\",\"expired\":false,\"workflow_run\":{\"id\":$2}}]}"
        api_fixture "commits/$1" "{\"parents\":[{\"sha\":\"$5\"}]}"
    }
    run_fixture "$_st_b" 7 in_progress null "$_st_p"
    run_fixture "$_st_p" 6 completed '"failure"' "$_st_q"
    run_fixture "$_st_q" 5 completed '"success"' 0000000000000000000000000000000000000000
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_q" > "$_st/api/artifact-55.tsv"
    tail -n +3 "$_st/ref-improved" >> "$_st/api/artifact-55.tsv"
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_p" > "$_st/api/artifact-66.tsv"
    tail -n +3 "$_st/ref-improved" >> "$_st/api/artifact-66.tsv"
    main_reference_lookup "$_st_b" "$_st/lookup" 2> "$_st/err"
    if [ "$REFERENCE_COMMIT" != "$_st_q" ] || [ "$REFERENCE" != "$_st/lookup/2/artifact/record.tsv" ]; then
        echo "self-test lookup-pending: expected $_st_q, got '${REFERENCE_COMMIT}': $REFERENCE_NOTE" >&2
        _st_status=1
    fi
    expect lookup-attributes 0 compare "$_st/budgets" "$_st/m" "$REFERENCE" "$REFERENCE_COMMIT"
    # A record that names another commit is skipped, and a failing API stops
    # the walk: no reference, so the improvement fails.
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_b" > "$_st/api/artifact-55.tsv"
    rm "$_st/api/commits_$_st_q"
    main_reference_lookup "$_st_b" "$_st/lookup-error" 2> "$_st/err"
    case "$REFERENCE_COMMIT|$REFERENCE_NOTE" in
        "|none (reading the parent of $_st_q failed)") ;;
        *)
            echo "self-test lookup-api-error: unexpected '$REFERENCE_COMMIT|$REFERENCE_NOTE'" >&2
            _st_status=1
            ;;
    esac
    expect lookup-none-strict 1 compare "$_st/budgets" "$_st/m" "$REFERENCE" "$REFERENCE_COMMIT"
    _sv_limit=$REFERENCE_WALK_LIMIT
    REFERENCE_WALK_LIMIT=2
    main_reference_lookup "$_st_b" "$_st/lookup-limit" 2> "$_st/err"
    [ "$REFERENCE_NOTE" = "none within 2 measured first-parent commits of $_st_b" ] || {
        echo "self-test lookup-limit: unexpected '$REFERENCE_NOTE'" >&2
        _st_status=1
    }
    # A coalesced run (cancelled before `measure` started) never publishes a
    # reference and does not count toward the limit.
    api_fixture "actions/workflows/self-compile-reference.yml/runs?event=push&branch=main&head_sha=$_st_p&per_page=50" \
        "{\"total_count\":1,\"workflow_runs\":[{\"id\":6,\"run_number\":6,\"run_attempt\":1,\"status\":\"completed\",\"conclusion\":\"cancelled\",\"event\":\"push\",\"head_branch\":\"main\",\"head_sha\":\"$_st_p\",\"path\":\"$SC_REFERENCE_WORKFLOW\",\"repository\":{\"full_name\":\"o/r\"},\"head_repository\":{\"full_name\":\"o/r\"}}]}"
    api_fixture "actions/runs/6/jobs?filter=all&per_page=100" '{"jobs":[]}'
    api_fixture "commits/$_st_q" '{"parents":[{"sha":"0000000000000000000000000000000000000000"}]}'
    printf '# %s\n# commit %s\n' "$REFERENCE_SCHEMA" "$_st_q" > "$_st/api/artifact-55.tsv"
    tail -n +3 "$_st/ref-improved" >> "$_st/api/artifact-55.tsv"
    main_reference_lookup "$_st_b" "$_st/lookup-coalesced" 2> "$_st/err"
    [ "$REFERENCE_COMMIT" = "$_st_q" ] || {
        echo "self-test lookup-coalesced: unexpected '$REFERENCE_NOTE'" >&2
        _st_status=1
    }
    REFERENCE_WALK_LIMIT=$_sv_limit

    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m"
    expect missing-measurement 1 compare "$_st/budgets" "$_st/m"
    expect_text missing-measurement "cfg opt1 | <missing>"

    cat "$_st/ok" > "$_st/m"
    printf 'fields\tcheck\t1\t2\t3\n' >> "$_st/m"
    expect unbudgeted-measurement 1 compare "$_st/budgets" "$_st/m"
    expect_text unbudgeted-measurement "fields check | measured without a budget row"

    cat "$_st/ok" "$_st/ok" > "$_st/m"
    expect duplicate-measurement 1 compare "$_st/budgets" "$_st/m"

    # A larger input that costs no more than a smaller one is not a result.
    printf 'decls\tcheck\t50000\t50000\t80000\n' > "$_st/m"
    printf 'cfg\topt1\t50000\t60000\t100000\n' >> "$_st/m"
    expect non-increasing 1 compare "$_st/budgets" "$_st/m"
    expect_text non-increasing "non-increasing-cost"

    : > "$_st/empty"
    expect budgets-empty 1 validate_budgets "$_st/empty"
    for _bad in \
        'decls	check	100	200	400	100	1000' \
        'Decls	check	100	200	400	100	1000	-' \
        'decls	opt3	100	200	400	100	1000	-' \
        'decls	check	200	200	400	100	1000	-' \
        'decls	check	100	200	400	0	1000	-' \
        'decls	check	100	200	400	100	1000	7773' \
        'decls	check	100	200	400	100	1.5	-'; do
        printf '%s\n' "$_bad" > "$_st/bad"
        expect "budgets-invalid" 1 validate_budgets "$_st/bad"
    done
    cat "$_st/budgets" "$_st/budgets" > "$_st/bad"
    expect budgets-duplicate 1 validate_budgets "$_st/bad"

    # Refresh rewrites only the measured columns.
    printf '# kept comment\n' > "$_st/b2"
    printf 'decls\tcheck\t100\t200\t400\t1\t1\t-\n' >> "$_st/b2"
    printf 'cfg\topt1\t100\t200\t400\t1\t1\t#1\n' >> "$_st/b2"
    refresh "$_st/b2" "$_st/ok" > "$_st/b3" 2> "$_st/err" || _st_status=1
    if ! diff - "$_st/b3" > "$_st/out" <<'EOF'
# kept comment
decls	check	100	200	400	100	1000	-
cfg	opt1	100	200	400	200	2000	#1
EOF
    then
        echo "self-test refresh: unexpected refreshed budgets" >&2
        sed 's/^/    /' "$_st/out" >&2
        _st_status=1
    fi
    printf 'decls\tcheck\t50000\t60000\t80000\n' > "$_st/m"
    expect refresh-missing 1 refresh "$_st/b2" "$_st/m"

    [ "$_st_status" -eq 0 ] || exit 1
    echo "compiler-scaling self-test passed"
}

if [ "$SELF_TEST" -eq 1 ]; then
    [ -z "$COMPILER_ARG" ] || fail "--self-test does not accept a compiler"
    self_test
    exit 0
fi
[ "$UPDATE" -eq 0 ] || [ -z "$WRITE_REFERENCE$MAIN_CHECK" ] ||
    fail "--update-budgets does not combine with --write-reference or --main-check"
[ -z "$WRITE_REFERENCE" ] || [ -z "$MAIN_CHECK" ] ||
    fail "--write-reference and --main-check are separate steps"

if [ -n "$MAIN_CHECK" ]; then
    [ -z "$COMPILER_ARG" ] || fail "--main-check does not accept a compiler"
    [ -f "$BUDGETS" ] || fail "missing budgets: $BUDGETS"
    validate_budgets "$BUDGETS" || fail "invalid budgets: $BUDGETS"
    [ -f "$MAIN_CHECK" ] || fail "missing reference record: $MAIN_CHECK" \
        "(main's compiler scaling measurement failed or published nothing; see the" \
        "Self-compile reference (Linux) job's log)"
    commit=$(git rev-parse HEAD)
    mkdir -p "$WORKDIR"
    REFERENCE=
    REFERENCE_COMMIT=
    if [ "${GITHUB_ACTIONS:-}" != true ] || [ -z "${GH_TOKEN:-}" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
        REFERENCE_NOTE="none (not a GitHub Actions run with GH_TOKEN)"
    elif ! parent=$(git rev-parse -q --verify 'HEAD^1'); then
        REFERENCE_NOTE="none (the checkout lacks the first parent)"
    else
        main_reference_lookup "$parent" "$WORKDIR/previous-reference"
    fi
    echo "[compiler-scaling] previous main reference: $REFERENCE_NOTE"
    status=0
    main_check "$BUDGETS" "$MAIN_CHECK" "$commit" "$WORKDIR/main-check.tsv" "$REFERENCE" "$REFERENCE_COMMIT" \
        > "$WORKDIR/main-check.txt" || status=$?
    cat "$WORKDIR/main-check.txt"
    [ "$status" -eq 0 ] || fail "main $commit regressed beyond its checked compiler scaling budgets" \
        "or main's previous measurement; a REGRESSION row needs its cause fixed."
    if grep -E ' \| (IMPROVEMENT|improvement inherited) ' "$WORKDIR/main-check.txt" > /dev/null; then
        echo "::warning title=compiler scaling::main $commit measures IMPROVEMENT rows beyond their checked bands;" \
            "land a PR that refreshes them (scripts/check-compiler-scaling.sh --update-budgets <compiler>," \
            "perf/README.md). Until then main's own reference holds them from above."
    fi
    echo "compiler scaling main check passed for $commit"
    exit 0
fi

COMPILER=${COMPILER_ARG:-${TYPELISP_BIN:-}}
[ -n "$COMPILER" ] || fail "no compiler: pass one or set TYPELISP_BIN"
case "$COMPILER" in
    /*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac
[ -x "$COMPILER" ] || fail "compiler is not executable: $COMPILER"
[ "$(uname -s)" = Linux ] || fail "Cachegrind measurements need a Linux host"
command -v valgrind > /dev/null 2>&1 ||
    fail "valgrind is required; install it rather than skipping this gate"
[ -f "$BUDGETS" ] || fail "missing budgets: $BUDGETS"
validate_budgets "$BUDGETS" || fail "invalid budgets: $BUDGETS"

rm -rf "$WORKDIR"
mkdir -p "$WORKDIR/src" "$WORKDIR/out"
GENERATOR="$WORKDIR/compiler-scaling"
echo "[compiler-scaling] compiler: $("$COMPILER" --version)"
echo "[compiler-scaling] build generator"
"$COMPILER" build tools/compiler-scaling/main.tl -o "$GENERATOR" --stdlib-root stdlib \
    > "$WORKDIR/generator.log" 2>&1 || {
    cat "$WORKDIR/generator.log" >&2
    fail "generator build failed"
}

# Generate each distinct program once and prove it still computes its expected
# result before any of it counts as a measurement.
awk -F '\t' '!/^#/ && NF == 8 { for (i = 3; i <= 5; i++) print $1 "\t" $i }' "$BUDGETS" |
    sort -u > "$WORKDIR/programs.tsv"
: > "$WORKDIR/sources.tsv"
while IFS='	' read -r dimension size; do
    source="$WORKDIR/src/${dimension}_$size.tl"
    "$GENERATOR" "$dimension" "$size" > "$source" ||
        fail "generator rejected $dimension $size"
    status=0
    "$COMPILER" build "$source" -o "$WORKDIR/out/${dimension}_$size" --opt-level 1 \
        > "$WORKDIR/out/${dimension}_$size.build.log" 2>&1 || {
        cat "$WORKDIR/out/${dimension}_$size.build.log" >&2
        fail "$dimension $size does not build"
    }
    "$WORKDIR/out/${dimension}_$size" > /dev/null 2>&1 || status=$?
    [ "$status" -eq 42 ] ||
        fail "$dimension $size computed a wrong result (exit $status, expected 42)"
    printf '%s\t%s\t%s\n' "$dimension" "$size" \
        "$(sha256sum "$source" | cut -d ' ' -f 1)" >> "$WORKDIR/sources.tsv"
done < "$WORKDIR/programs.tsv"

instructions() {
    _log=$1
    shift
    valgrind --tool=cachegrind --cache-sim=no --vex-guest-chase=no \
        --cachegrind-out-file=/dev/null "$@" > /dev/null 2> "$_log" || {
        cat "$_log" >&2
        return 1
    }
    sed -n 's/.*I *refs: *\([0-9,]*\).*/\1/p' "$_log" | tr -d ,
}

: > "$WORKDIR/measurements.tsv"
while IFS='	' read -r dimension phase small medium large _marginal _growth _owner; do
    case "$dimension" in "" | \#*) continue ;; esac
    line="$dimension	$phase"
    for size in "$small" "$medium" "$large"; do
        source="$WORKDIR/src/${dimension}_$size.tl"
        log="$WORKDIR/out/${dimension}_${size}_$phase.cachegrind.log"
        if [ "$phase" = check ]; then
            count=$(instructions "$log" "$COMPILER" check "$source") ||
                fail "$dimension $phase $size: check failed"
        else
            count=$(instructions "$log" "$COMPILER" compile "$source" \
                --opt-level "${phase#opt}" -o "$WORKDIR/out/measure.s") ||
                fail "$dimension $phase $size: compile failed"
        fi
        case "$count" in
            "" | *[!0-9]*) fail "$dimension $phase $size: no instruction count" ;;
        esac
        line="$line	$count"
    done
    echo "[compiler-scaling] $line"
    printf '%s\n' "$line" >> "$WORKDIR/measurements.tsv"
done < "$BUDGETS"

if [ "$UPDATE" -eq 1 ]; then
    refresh "$BUDGETS" "$WORKDIR/measurements.tsv" > "$WORKDIR/budgets.new" ||
        fail "budgets were not refreshed"
    cp "$WORKDIR/budgets.new" "$BUDGETS"
    echo "[compiler-scaling] refreshed $BUDGETS"
fi

if [ -n "$WRITE_REFERENCE" ]; then
    mkdir -p "$(dirname -- "$WRITE_REFERENCE")"
    write_reference "$BUDGETS" "$WORKDIR/measurements.tsv" "$(git rev-parse HEAD)" \
        > "$WORKDIR/reference.tsv" || fail "reference was not written"
    cp "$WORKDIR/reference.tsv" "$WRITE_REFERENCE"
    compare "$BUDGETS" "$WORKDIR/measurements.tsv" || true
    echo "[compiler-scaling] wrote reference $WRITE_REFERENCE; the bands above are enforced by --main-check"
    exit 0
fi

# Main's reference for the tested merge's base attributes an improvement. Only
# a pull_request run of GitHub Actions tests a merge whose base main measured.
REFERENCE=
REFERENCE_COMMIT=
if [ "$UPDATE" -eq 1 ]; then
    REFERENCE_NOTE="none (budgets refreshed)"
elif [ "${GITHUB_ACTIONS:-}" != true ] || [ "${GITHUB_EVENT_NAME:-}" != pull_request ] ||
    [ -z "${GH_TOKEN:-}" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
    REFERENCE_NOTE="none (not a pull_request run of GitHub Actions with GH_TOKEN)"
elif ! git rev-parse -q --verify 'HEAD^2' > /dev/null ||
    ! base=$(git rev-parse -q --verify 'HEAD^1'); then
    REFERENCE_NOTE="none (HEAD is not a pull request merge with a known base)"
else
    main_reference_lookup "$base" "$WORKDIR/main-reference"
fi
echo "[compiler-scaling] main reference: $REFERENCE_NOTE"
# Only main's measurement of the tested base itself attributes an improvement
# to the PR; against an older reference, main may have moved since.
improvement_fails=1
if [ -n "${base:-}" ] && [ "$REFERENCE_COMMIT" != "$base" ]; then
    improvement_fails=0
fi

status=0
compare "$BUDGETS" "$WORKDIR/measurements.tsv" "$REFERENCE" "$REFERENCE_COMMIT" "$improvement_fails" \
    > "$WORKDIR/report.txt" || status=$?
cat "$WORKDIR/report.txt"
if [ "$improvement_fails" -eq 0 ] && grep -F ' | IMPROVEMENT ' "$WORKDIR/report.txt" > /dev/null; then
    echo "[compiler-scaling] notice: main has no reference for the tested base $base, so the" \
        "IMPROVEMENT rows are not attributed to this PR; main's Compiler scaling ratchet job reports them"
fi
if grep -F ' | improvement inherited from main ' "$WORKDIR/report.txt" > /dev/null; then
    echo "[compiler-scaling] notice: main $REFERENCE_COMMIT already measures the rows marked" \
        "inherited beyond their bands; this PR need not refresh them (main's Compiler scaling" \
        "ratchet job requires it)"
fi
[ "$status" -eq 0 ] || fail "compiler scaling is outside its checked budgets"
echo "compiler scaling check passed"
