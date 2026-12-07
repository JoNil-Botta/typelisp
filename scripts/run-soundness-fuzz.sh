#!/usr/bin/env sh
set -eu

# run-soundness-fuzz.sh - driver for the self-hosted typed soundness generator
# (tools/soundness-fuzz/main.tl). Every seed yields a valid program and an
# invalid twin with one injected ownership/borrow/cleanup violation.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SCRIPT_PATH="$ROOT/scripts/$(basename -- "$0")"

usage() {
    cat >&2 <<'EOF'
usage: scripts/run-soundness-fuzz.sh [options]

Options:
  --cases N          Number of seeds (default: 100)
  --seed-start S     First seed (default: 1)
  --jobs J           Parallel workers, at most 4 (default: 4)
  --compiler PATH    Compiler under test (default: $TYPELISP_BIN or target/stage0/typelisp)
  --out-dir DIR      Disposable output directory (default: target/exp/soundness-fuzz)
  --replay SEED      Run one seed, keep its work files and print the verdicts
  -h, --help         Show this help

Oracles per seed:
  invalid twin  `check` rejects with exit 1, never a crash; its first
                diagnostic carries the class's expected error code (else
                reject-wrong-reason) and points at the injected line (else the
                non-fatal reject-wrong-span); `build` agrees with `check`.
  valid program `check` accepts, `compile --verify-ir` is clean at opt 0 and 2,
                and the program run at --opt-level 0/1/2/s exits 0 with the
                generator model's exact stdout (arena poisoning is enabled).
EOF
}

run_with_timeout() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 20s "$@"
    else
        "$@"
    fi
}

# Internal per-seed worker invoked via xargs -P.
if [ "${1:-}" = "--_worker" ]; then
    shift
    COMPILER=$1
    STDLIB_ROOT=$2
    OUT_DIR=$3
    KEEP=$4
    SEED=$5
    CLASS=$6
    WRAP=$7
    WANT_CODE=$8
    shift 8
    EXPECT="$1 $2"
    EXE=
    case $(uname -s) in MINGW* | MSYS* | CYGWIN*) EXE=.exe ;; esac

    GOOD="$OUT_DIR/cases/seed_$SEED.tl"
    BAD="$OUT_DIR/cases/seed_${SEED}_bad.tl"
    WORK="$OUT_DIR/work/seed_$SEED"
    RES="$OUT_DIR/results/seed_$SEED.tsv"
    mkdir -p "$WORK"

    crashed() {
        [ "$1" -ge 124 ]
    }

    # Invalid twin.
    bad_verdict=rejected
    bad_rc=0
    "$COMPILER" check "$BAD" --stdlib-root "$STDLIB_ROOT" \
        >"$WORK/bad-check.out" 2>"$WORK/bad-check.err" || bad_rc=$?
    bad_code=$(grep -o 'error\[E[0-9]*\]' "$WORK/bad-check.err" | head -n 1 | sed 's/^error\[\(E[0-9]*\)\]$/\1/')
    # The twin is the valid program plus one injected line; the first error
    # must point at that line.
    bad_line=$(awk 'NR == FNR { a[NR] = $0; next } $0 != a[FNR] { print FNR; exit }' "$GOOD" "$BAD")
    good_lines=$(wc -l < "$GOOD")
    bad_lines=$(wc -l < "$BAD")
    err_line=$(sed -n '/^error\[E[0-9]*\]/,$p' "$WORK/bad-check.err" | grep -m 1 '^ *--> ' |
        sed -n 's/.*:\([0-9][0-9]*\):[0-9][0-9]*$/\1/p')
    if crashed "$bad_rc"; then
        bad_verdict="invalid-check-crash:rc=$bad_rc"
    elif [ "$bad_rc" -eq 0 ]; then
        bad_verdict=ACCEPTED-VIOLATION
    elif [ "$bad_rc" -ne 1 ]; then
        bad_verdict="invalid-check-rc:rc=$bad_rc"
    elif [ -z "$bad_code" ]; then
        bad_verdict=invalid-no-diagnostic
    elif [ "$bad_lines" -ne $((good_lines + 1)) ] || [ -z "$bad_line" ]; then
        bad_verdict="twin-not-one-line:good=$good_lines,bad=$bad_lines"
    elif [ "$bad_code" != "$WANT_CODE" ]; then
        bad_verdict="reject-wrong-reason:want=$WANT_CODE@$bad_line,got=$bad_code@${err_line:-none}"
    else
        bbuild_rc=0
        "$COMPILER" build "$BAD" --opt-level 0 --stdlib-root "$STDLIB_ROOT" \
            -o "$WORK/bad$EXE" >"$WORK/bad-build.out" 2>"$WORK/bad-build.err" || bbuild_rc=$?
        if crashed "$bbuild_rc"; then
            bad_verdict="invalid-build-crash:rc=$bbuild_rc"
        elif [ "$bbuild_rc" -ne 1 ]; then
            bad_verdict="invalid-check-build-mismatch:build=$bbuild_rc"
        elif [ "$err_line" != "$bad_line" ]; then
            # Right code, wrong primary span: non-fatal, reported separately.
            # Known source: E0205 field stores point at the enclosing `let`
            # (JoNil/typelisp#10955).
            bad_verdict="reject-wrong-span:want=@$bad_line,got=@${err_line:-none}"
        fi
    fi

    # Valid program.
    good_verdict=pass
    vrc=0
    "$COMPILER" check "$GOOD" --stdlib-root "$STDLIB_ROOT" \
        >"$WORK/check.out" 2>"$WORK/check.err" || vrc=$?
    if crashed "$vrc"; then
        good_verdict="valid-check-crash:rc=$vrc"
    elif [ "$vrc" -ne 0 ]; then
        code=$(grep -o 'error\[E[0-9]*\]' "$WORK/check.err" | head -n 1 | sed 's/^error\[\(E[0-9]*\)\]$/\1/')
        good_verdict="VALID-REJECTED:${code:-none}"
    fi
    if [ "$good_verdict" = pass ]; then
        for opt in 0 2; do
            irc=0
            "$COMPILER" compile "$GOOD" --verify-ir --opt-level "$opt" \
                --stdlib-root "$STDLIB_ROOT" -o "$WORK/v$opt.s" \
                >"$WORK/verify$opt.out" 2>"$WORK/verify$opt.err" || irc=$?
            if [ "$irc" -ne 0 ]; then
                good_verdict="verify-ir-fail:opt=$opt,rc=$irc"
                break
            fi
        done
    fi
    if [ "$good_verdict" = pass ]; then
        printf '%s\n' "$EXPECT" > "$WORK/expect.out"
        for opt in 0 1 2 s; do
            brc=0
            "$COMPILER" build "$GOOD" --opt-level "$opt" --stdlib-root "$STDLIB_ROOT" \
                -o "$WORK/bin$opt$EXE" >"$WORK/build$opt.out" 2>"$WORK/build$opt.err" || brc=$?
            if [ "$brc" -ne 0 ]; then
                good_verdict="build-fail:opt=$opt,rc=$brc"
                break
            fi
            rrc=0
            run_with_timeout "$WORK/bin$opt$EXE" >"$WORK/run$opt.out" 2>"$WORK/run$opt.err" || rrc=$?
            if [ "$rrc" -ne 0 ]; then
                good_verdict="runtime-fail:opt=$opt,rc=$rrc"
                break
            fi
            if ! cmp -s "$WORK/expect.out" "$WORK/run$opt.out"; then
                good_verdict="wrong-result:opt=$opt,got=$(tr ' \t\n' '__' < "$WORK/run$opt.out")"
                break
            fi
        done
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
        "$SEED" "$good_verdict" "$bad_verdict" "$CLASS" "$WRAP" "${bad_code:-}" > "$RES"
    case $bad_verdict in rejected | reject-wrong-span:*) bad_ok=1 ;; *) bad_ok=0 ;; esac
    if [ "$good_verdict" != pass ] || [ "$bad_ok" -eq 0 ]; then
        mkdir -p "$OUT_DIR/failures/seed_$SEED"
        cp "$GOOD" "$BAD" "$WORK"/*.err "$OUT_DIR/failures/seed_$SEED/" 2>/dev/null || true
    fi
    [ "$KEEP" -eq 1 ] || rm -rf "$WORK"
    exit 0
fi

CASES=100
SEED_START=1
JOBS=4
COMPILER=${TYPELISP_BIN:-"$ROOT/target/stage0/typelisp"}
OUT_DIR="$ROOT/target/exp/soundness-fuzz"
KEEP=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --cases) CASES=${2:?missing value for --cases}; shift 2 ;;
        --seed-start) SEED_START=${2:?missing value for --seed-start}; shift 2 ;;
        --jobs) JOBS=${2:?missing value for --jobs}; shift 2 ;;
        --compiler) COMPILER=${2:?missing value for --compiler}; shift 2 ;;
        --out-dir) OUT_DIR=${2:?missing value for --out-dir}; shift 2 ;;
        --replay)
            SEED_START=${2:?missing value for --replay}
            CASES=1
            JOBS=1
            KEEP=1
            shift 2
            ;;
        -h | --help) usage; exit 0 ;;
        *) echo "soundness-fuzz: unknown option: $1" >&2; usage; exit 2 ;;
    esac
done

case "$CASES" in '' | 0 | *[!0-9]*) echo "soundness-fuzz: --cases must be a positive integer" >&2; exit 2 ;; esac
case "$SEED_START" in '' | *[!0-9]*) echo "soundness-fuzz: --seed-start must be a non-negative integer" >&2; exit 2 ;; esac
case "$JOBS" in '' | 0 | *[!0-9]*) echo "soundness-fuzz: --jobs must be a positive integer" >&2; exit 2 ;; esac
[ "$JOBS" -le 4 ] || JOBS=4

case "$COMPILER" in
    /* | [A-Za-z]:*) ;;
    *) COMPILER="$ROOT/$COMPILER" ;;
esac
if [ ! -x "$COMPILER" ]; then
    echo "soundness-fuzz: compiler not executable: $COMPILER" >&2
    exit 1
fi
case "$OUT_DIR" in
    /* | [A-Za-z]:*) ;;
    *) OUT_DIR="$ROOT/$OUT_DIR" ;;
esac

EXE=
case $(uname -s) in MINGW* | MSYS* | CYGWIN*) EXE=.exe ;; esac

START_TS=$(date +%s)
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/cases" "$OUT_DIR/work" "$OUT_DIR/results"

GEN_BIN="$OUT_DIR/soundness-fuzz-gen$EXE"
"$COMPILER" build "$ROOT/tools/soundness-fuzz/main.tl" --opt-level 1 \
    --stdlib-root "$ROOT/stdlib" -o "$GEN_BIN"
"$GEN_BIN" --batch "$SEED_START" "$CASES" "$OUT_DIR/cases"

xargs -P "$JOBS" -n 6 sh "$SCRIPT_PATH" --_worker \
    "$COMPILER" "$ROOT/stdlib" "$OUT_DIR" "$KEEP" \
    < "$OUT_DIR/cases/manifest.tsv"

ELAPSED=$(($(date +%s) - START_TS))
SUMMARY="$OUT_DIR/summary.tsv"
find "$OUT_DIR/results" -type f -name 'seed_*.tsv' | LC_ALL=C sort | xargs cat > "$SUMMARY"

if [ "$KEEP" -eq 1 ]; then
    awk -F '\t' '{ printf "seed=%s valid=%s invalid=%s class=%s wrap=%s code=%s\n", $1, $2, $3, $4, $5, $6 }' "$SUMMARY"
    echo "soundness-fuzz: cases and work files in $OUT_DIR"
fi

awk -F '\t' -v cases="$CASES" -v elapsed="$ELAPSED" -v compiler="$COMPILER" -v out_dir="$OUT_DIR" '
{
    total++
    if ($2 == "pass") pass++
    else if ($2 ~ /^VALID-REJECTED/) rejected++
    else vfail++
    wrong_span = ($3 ~ /^reject-wrong-span:/)
    if ($3 == "rejected") { caught++; codes[$4 " " $6]++ }
    else if (wrong_span) {
        spans++
        if (spans <= 30) span_samples[spans] = "seed=" $1 " " $3 " class=" $4 " wrap=" $5
    }
    else ifail++
    if ($2 != "pass" || ($3 != "rejected" && !wrong_span)) {
        bad++
        if (bad <= 30) samples[bad] = "seed=" $1 " valid=" $2 " invalid=" $3 " class=" $4 " wrap=" $5
    }
}
END {
    accepted = total - rejected
    printf "soundness-fuzz: compiler=%s elapsed=%ds\n", compiler, elapsed
    printf "soundness-fuzz: seeds=%d programs=%d\n", total, 2 * total
    printf "soundness-fuzz: valid accepted=%d (%.2f%%) pass=%d rejected=%d other-fail=%d\n",
        accepted, (total > 0 ? 100.0 * accepted / total : 0), pass, rejected, vfail
    printf "soundness-fuzz: invalid rejected=%d wrong-span=%d other=%d\n", caught, spans, ifail
    if (spans > 0) {
        # Non-fatal: right error code, primary span off the injected line
        # (see JoNil/typelisp#10955).
        printf "soundness-fuzz: reject-wrong-span seeds (non-fatal):\n"
        limit = spans < 30 ? spans : 30
        for (i = 1; i <= limit; i++) printf "  - %s\n", span_samples[i]
    }
    if (total != cases) {
        printf "soundness-fuzz: FAIL: %d result rows for %d cases\n", total, cases
        exit 1
    }
    if (bad > 0) {
        printf "soundness-fuzz: failing seeds (repros in %s/failures/):\n", out_dir
        limit = bad < 30 ? bad : 30
        for (i = 1; i <= limit; i++) printf "  * %s\n", samples[i]
        exit 1
    }
}
' "$SUMMARY"
