#!/usr/bin/env sh
set -eu

# Verify the compiler-developer IR dump, pass trace, and verifier surfaces.

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"

. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_require_compiler

WORKDIR="$ROOT/target/ir-observability-verify"
rm -rf "$WORKDIR"
mkdir -p "$WORKDIR"
. "$ROOT/scripts/lib-fixture-inventory.sh"
fixture_inventory_load tests/fixtures/ir-nested.fixtures.cases "$WORKDIR/nested.tsv"
fixture_inventory_load tests/fixtures/ir-debug-types.fixtures.cases "$WORKDIR/debug-types.tsv"
TAB=$(printf '\t')

# Inject a verifier rejection at the CLI result handoff for every result
# carrier. Real invalid IR is intentionally not needed for this regression:
# the fixture owns advisory lists and checks rejection status without writing.
"$COMPILER" run "$ROOT/src/tests/compile_cli_verify_ir_advisories_smoke.tl" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/advisories.stdout" 2>"$WORKDIR/advisories.stderr"
test ! -s "$WORKDIR/advisories.stdout"
grep -E '^(error: |compile: IR verification failed: )' \
    "$WORKDIR/advisories.stderr" >"$WORKDIR/advisories.actual"
printf '%s\n' \
    'error: driver-first' \
    'error: driver-second' \
    'compile: IR verification failed: verify-driver-ok' \
    'error: driver-err' \
    'compile: IR verification failed: verify-driver-err' \
    'error: buffer-ok' \
    'compile: IR verification failed: verify-buffer-ok' \
    'error: buffer-err' \
    'compile: IR verification failed: verify-buffer-err' \
    'error: pic-ok' \
    'compile: IR verification failed: verify-pic-ok' \
    'error: pic-err' \
    'compile: IR verification failed: verify-pic-err' \
    'error: coff-first' \
    'error: coff-second' \
    'compile: IR verification failed: verify-coff' \
    'error: assembly' \
    'compile: IR verification failed: verify-assembly' \
    'error: windows-err' \
    'compile: IR verification failed: verify-windows-err' \
    'compile: IR verification failed: verify-empty-later-job' \
    >"$WORKDIR/advisories.expected"
if ! cmp -s "$WORKDIR/advisories.expected" "$WORKDIR/advisories.actual"; then
    echo "IR verification rejection lost or reordered advisories" >&2
    diff -u "$WORKDIR/advisories.expected" "$WORKDIR/advisories.actual" >&2 || true
    exit 1
fi

SOURCE="$ROOT/tests/golden/optimizer_fold.tl"
EXPECTED="$ROOT/tests/golden/optimizer_fold.after-fold.ir"
ACTUAL="$WORKDIR/optimizer_fold.after-fold.ir"
EXPECTED_NORMALIZED="$WORKDIR/optimizer_fold.expected.normalized.ir"
ACTUAL_NORMALIZED="$WORKDIR/optimizer_fold.actual.normalized.ir"
TRACE="$WORKDIR/trace.stderr"

"$COMPILER" compile "$SOURCE" \
    --dump-ir after-fold \
    --verify-ir \
    --opt-level 1 \
    -o "$ACTUAL" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/fold.stdout" 2>"$WORKDIR/fold.stderr"

tr -d '\r' <"$EXPECTED" >"$EXPECTED_NORMALIZED"
tr -d '\r' <"$ACTUAL" >"$ACTUAL_NORMALIZED"
if ! cmp -s "$EXPECTED_NORMALIZED" "$ACTUAL_NORMALIZED"; then
    echo "optimizer fold IR golden mismatch" >&2
    diff -u "$EXPECTED_NORMALIZED" "$ACTUAL_NORMALIZED" >&2 || true
    exit 1
fi

# Cross-block load GVN across a fresh allocation: the parameter's length field
# is loaded once and the second read is forwarded over tl_alloc, tl_array_zero,
# and the new descriptor's header stores.
GVN_SOURCE="$ROOT/tests/golden/optimizer_load_fresh_alloc.tl"
GVN_EXPECTED="$ROOT/tests/golden/optimizer_load_fresh_alloc.after-gvn.ir"
GVN_ACTUAL="$WORKDIR/optimizer_load_fresh_alloc.after-gvn.ir"
GVN_EXPECTED_NORMALIZED="$WORKDIR/optimizer_load_fresh_alloc.expected.normalized.ir"
GVN_ACTUAL_NORMALIZED="$WORKDIR/optimizer_load_fresh_alloc.actual.normalized.ir"

"$COMPILER" compile "$GVN_SOURCE" \
    --dump-ir after-gvn \
    --verify-ir \
    --opt-level 2 \
    -o "$GVN_ACTUAL" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/gvn.stdout" 2>"$WORKDIR/gvn.stderr"

tr -d '\r' <"$GVN_EXPECTED" >"$GVN_EXPECTED_NORMALIZED"
tr -d '\r' <"$GVN_ACTUAL" >"$GVN_ACTUAL_NORMALIZED"
if ! cmp -s "$GVN_EXPECTED_NORMALIZED" "$GVN_ACTUAL_NORMALIZED"; then
    echo "optimizer load-GVN fresh-allocation IR golden mismatch" >&2
    diff -u "$GVN_EXPECTED_NORMALIZED" "$GVN_ACTUAL_NORMALIZED" >&2 || true
    exit 1
fi

"$COMPILER" compile "$SOURCE" \
    --dump-ir \
    --verify-ir \
    --opt-level 2 \
    -o "$WORKDIR/optimizer_fold.final.ir" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/final.stdout" 2>"$WORKDIR/final.stderr"
grep -F "typelisp-ir v1" "$WORKDIR/optimizer_fold.final.ir" >/dev/null
grep -F "function @main()" "$WORKDIR/optimizer_fold.final.ir" >/dev/null

"$COMPILER" compile "$SOURCE" \
    --dump-ir after-licm \
    --trace-passes \
    --verify-ir \
    --opt-level 2 \
    -o "$WORKDIR/optimizer_fold.after-licm.ir" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/trace.stdout" 2>"$TRACE"

grep -F "optimizer-pass|main|licm|blocks=" "$TRACE" >/dev/null
grep -F "after licm @main" "$WORKDIR/optimizer_fold.after-licm.ir" >/dev/null

# Tailrec is a whole-program boundary before inlining and per-function SSA.
# The golden captures the loop's parameter copies and backedge, as well as
# main's unchanged call. The trace must visit every snapshot exactly once.
TAILREC_SOURCE="$ROOT/tests/golden/optimizer_tailrec.tl"
TAILREC_IR="$WORKDIR/optimizer_tailrec.after-tailrec.ir"
TAILREC_TRACE="$WORKDIR/tailrec.stderr"
"$COMPILER" compile "$TAILREC_SOURCE" \
    --dump-ir after-tailrec --trace-passes --verify-ir --opt-level 2 \
    -o "$TAILREC_IR" >"$WORKDIR/tailrec.stdout" 2>"$TAILREC_TRACE"
tr -d '\r' <"$ROOT/tests/golden/optimizer_tailrec.after-tailrec.ir" >"$WORKDIR/tailrec.expected"
tr -d '\r' <"$TAILREC_IR" >"$WORKDIR/tailrec.actual"
diff -u "$WORKDIR/tailrec.expected" "$WORKDIR/tailrec.actual"
sed -n 's/^after tailrec @//p' "$WORKDIR/tailrec.actual" >"$WORKDIR/tailrec.dump-names"
awk -F'|' '
    $1 == "optimizer-pass" {
        if ($3 == "tailrec") {
            if (other_pass) exit 1
            print $2
        } else {
            other_pass = 1
        }
    }
' "$TAILREC_TRACE" >"$WORKDIR/tailrec.trace-names"
diff -u "$WORKDIR/tailrec.dump-names" "$WORKDIR/tailrec.trace-names"

"$COMPILER" compile "$TAILREC_SOURCE" --opt-level 2 \
    -o "$WORKDIR/tailrec.s" >"$WORKDIR/tailrec-quiet.stdout" 2>"$WORKDIR/tailrec-quiet.stderr"
test ! -s "$WORKDIR/tailrec-quiet.stderr"
for opt in 0 1; do
    if "$COMPILER" compile "$TAILREC_SOURCE" \
        --dump-ir after-tailrec --trace-passes --opt-level "$opt" \
        -o "$WORKDIR/tailrec-opt$opt.ir" \
        >"$WORKDIR/tailrec-opt$opt.stdout" 2>"$WORKDIR/tailrec-opt$opt.stderr"; then
        echo "tailrec unexpectedly ran at opt level $opt" >&2
        exit 1
    fi
    grep -F "optimizer pass 'tailrec' did not run" "$WORKDIR/tailrec-opt$opt.stderr" >/dev/null
    if grep -E '^optimizer-pass\|[^|]*\|tailrec\|' "$WORKDIR/tailrec-opt$opt.stderr" >/dev/null; then
        echo "tailrec unexpectedly traced at opt level $opt" >&2
        exit 1
    fi
    test ! -e "$WORKDIR/tailrec-opt$opt.ir"
done

# Compiler AST pool initializers retain nested, macro-local type variables.
# Dumping them must resolve syntax IDs through their owner, never as pool indexes.
STRUCTURAL_SOURCE="$ROOT/tests/golden/ir_structural_names.tl"
for opt in 0 1 2; do
    "$COMPILER" compile "$ROOT/tests/golden/ir_never_return.tl" \
        --dump-ir --verify-ir --opt-level "$opt" \
        -o "$WORKDIR/never-return-$opt.ir" \
        >"$WORKDIR/never-return-$opt.stdout" 2>"$WORKDIR/never-return-$opt.stderr"
    while IFS=$TAB read -r source primary; do
        for target in linux-x86_64 windows-x86_64; do
            "$COMPILER" compile "$ROOT/$primary" \
                --target "$target" --dump-ir --verify-ir --opt-level "$opt" \
                -o "$WORKDIR/$source-$target-$opt.ir" \
                >"$WORKDIR/$source-$target-$opt.stdout" \
                2>"$WORKDIR/$source-$target-$opt.stderr"
        done
    done < "$WORKDIR/nested.tsv"
    "$COMPILER" compile "$ROOT/tests/integration/hidden_sret_source_name.tl" \
        --dump-ir --verify-ir --opt-level "$opt" \
        -o "$WORKDIR/hidden-sret-source-name-$opt.ir" \
        >"$WORKDIR/hidden-sret-source-name-$opt.stdout" \
        2>"$WORKDIR/hidden-sret-source-name-$opt.stderr"
    "$COMPILER" compile "$STRUCTURAL_SOURCE" --dump-ir --opt-level "$opt" \
        -o "$WORKDIR/structural-$opt.ir" \
        --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
        >"$WORKDIR/structural-$opt.stdout" 2>"$WORKDIR/structural-$opt.stderr"
    grep -F 'function @main()' "$WORKDIR/structural-$opt.ir" >/dev/null
done
"$COMPILER" compile "$STRUCTURAL_SOURCE" --dump-ir after-ssa --opt-level 2 \
    -o "$WORKDIR/structural-after-ssa.ir" \
    --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
    >"$WORKDIR/structural-after-ssa.stdout" 2>"$WORKDIR/structural-after-ssa.stderr"
grep -F 'after ssa @' "$WORKDIR/structural-after-ssa.ir" >/dev/null

# DCE-2: `dce_late` closes the level-2 pass list, so an omission there is
# invisible unless the trace is asked for the slot by name -- the pipeline
# still reports every pass above it. A level-2 compile must observe the slot
# for every function it optimizes, and `--dump-ir after-dce_late` must answer:
# `licm_unswitch` runs unconditionally on the same level-2 path, so a function
# traced with that and without `dce_late` is a pipeline that stopped early.
LATE_TRACE="$WORKDIR/late.stderr"
LATE_IR="$WORKDIR/optimizer_fold.after-dce_late.ir"

"$COMPILER" compile "$SOURCE" \
    --dump-ir after-dce_late \
    --trace-passes \
    --verify-ir \
    --opt-level 2 \
    -o "$LATE_IR" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/late.stdout" 2>"$LATE_TRACE"

grep -F "optimizer-pass|main|dce_late|blocks=" "$LATE_TRACE" >/dev/null
grep -F "after dce_late @main" "$LATE_IR" >/dev/null

LATE_MISSING=$(awk -F'|' '
    $1 == "optimizer-pass" { seen[$3 "\t" $2] = 1 }
    END {
        for (key in seen) {
            split(key, field, "\t")
            if (field[1] == "licm_unswitch" && !(("dce_late\t" field[2]) in seen)) {
                print field[2]
            }
        }
    }
' "$LATE_TRACE")
if [ -n "$LATE_MISSING" ]; then
    echo "level-2 functions optimized without the final dce_late slot:" >&2
    printf '%s\n' "$LATE_MISSING" | sed 's/^/  /' >&2
    exit 1
fi

# The post-prune total-switch rewrite runs after the ordinary function
# pipeline. Its trace and dump must expose that later boundary, including
# unchanged IR.
"$COMPILER" compile "$SOURCE" \
    --dump-ir after-total_switch \
    --trace-passes \
    --verify-ir \
    --opt-level 2 \
    -o "$WORKDIR/optimizer_fold.after-total_switch.ir" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/total-switch.stdout" 2>"$WORKDIR/total-switch.stderr"
grep -F "optimizer-pass|main|total_switch|blocks=" "$WORKDIR/total-switch.stderr" >/dev/null
grep -F "after total_switch @main" "$WORKDIR/optimizer_fold.after-total_switch.ir" >/dev/null

"$COMPILER" compile "$SOURCE" \
    --verify-ir \
    --opt-level 2 \
    -o "$WORKDIR/optimizer_fold.s" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/verify.stdout" 2>"$WORKDIR/verify.stderr"
test -s "$WORKDIR/optimizer_fold.s"

# The source-level hash loop exercises distinct, equivalent length
# operands in a widened bounds-check run. Verify both supported target routes;
# native manifests separately execute its empty/short/full-loop cases.
for HASH_TARGET in linux-x86_64 windows-x86_64; do
    "$COMPILER" compile "$ROOT/tests/integration/hash_length_chain.tl" \
        --verify-ir --opt-level 2 --target "$HASH_TARGET" \
        -o "$WORKDIR/hash-length-chain-$HASH_TARGET.s" \
        --stdlib-root "$ROOT/stdlib" \
        >"$WORKDIR/hash-length-chain-$HASH_TARGET.stdout" \
        2>"$WORKDIR/hash-length-chain-$HASH_TARGET.stderr"
    test -s "$WORKDIR/hash-length-chain-$HASH_TARGET.s"
done

# Backend frame-omission state must not change the next entry's inline costs.
# This subject has enough call-spanning pressure to distinguish the pools.
# Batch-file contents do not receive Git Bash's native argument conversion.
POOL_WORKDIR=${WORKDIR#"$ROOT/"}
POOL_SOURCE="tests/integration/pure_call_join_live.tl"
POOL_EMPTY="$POOL_WORKDIR/pool-empty.tl"
printf '%s\n' '(define (main) : i64 0)' >"$POOL_EMPTY"
POOL_INVALID="$POOL_WORKDIR/pool-invalid.tl"
printf '%s\n' '(define (main) : i64 "wrong")' >"$POOL_INVALID"
for POOL_TARGET in linux-x86_64 windows-x86_64; do
    for POOL_LEVEL in 0 1 2; do
        POOL_DIR="$POOL_WORKDIR/pool-$POOL_TARGET-$POOL_LEVEL"
        mkdir -p "$POOL_DIR"
        "$COMPILER" compile "$POOL_SOURCE" --target "$POOL_TARGET" \
            --opt-level "$POOL_LEVEL" --stdlib-root "$ROOT/stdlib" \
            --stdlib-root "$ROOT/src" -o "$POOL_DIR/cold.s" \
            >"$POOL_DIR/cold.stdout" 2>"$POOL_DIR/cold.stderr"
        printf '%s|%s\n' \
            "$POOL_SOURCE" "$POOL_DIR/first.s" \
            "$POOL_EMPTY" "$POOL_DIR/empty.s" \
            "$POOL_SOURCE" "$POOL_DIR/after-empty.s" \
            "$POOL_SOURCE" "$POOL_DIR/repeated.s" >"$POOL_DIR/batch.list"
        "$COMPILER" compile --batch "$POOL_DIR/batch.list" \
            --target "$POOL_TARGET" --opt-level "$POOL_LEVEL" \
            --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
            >"$POOL_DIR/batch.stdout" 2>"$POOL_DIR/batch.stderr"
        test -s "$POOL_DIR/cold.s"
        for POOL_OUTPUT in first after-empty repeated; do
            cmp "$POOL_DIR/cold.s" "$POOL_DIR/$POOL_OUTPUT.s" ||
                fail "inline register pool depends on batch position: $POOL_TARGET opt$POOL_LEVEL $POOL_OUTPUT"
        done
    done
    printf '%s|%s\n' \
        "$POOL_SOURCE" "$POOL_DIR/before-error.s" \
        "$POOL_INVALID" "$POOL_DIR/invalid.s" \
        "$POOL_SOURCE" "$POOL_DIR/after-error.s" >"$POOL_DIR/invalid.list"
    if "$COMPILER" compile --batch "$POOL_DIR/invalid.list" \
        --target "$POOL_TARGET" --opt-level 2 \
        --stdlib-root "$ROOT/stdlib" --stdlib-root "$ROOT/src" \
        >"$POOL_DIR/invalid.stdout" 2>"$POOL_DIR/invalid.stderr"; then
        fail "invalid batch entry unexpectedly succeeded: $POOL_TARGET"
    fi
    grep -F 'pool-invalid.tl' "$POOL_DIR/invalid.stderr" >/dev/null
    test ! -e "$POOL_DIR/invalid.s"
    test ! -e "$POOL_DIR/after-error.s"
done

if "$COMPILER" compile "$SOURCE" \
    --dump-ir after-no-such-pass \
    --opt-level 2 \
    -o "$WORKDIR/should-not-exist.ir" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/missing.stdout" 2>"$WORKDIR/missing.stderr"; then
    echo "unknown IR pass unexpectedly succeeded" >&2
    exit 1
fi
grep -F "optimizer pass 'no-such-pass' did not run" "$WORKDIR/missing.stderr" >/dev/null
test ! -e "$WORKDIR/should-not-exist.ir"

SLICE_SOURCE="$ROOT/tests/golden/slice_text_ir.tl"
SLICE_IR_FIRST="$WORKDIR/slice_text.first.ir"
SLICE_IR_SECOND="$WORKDIR/slice_text.second.ir"
SLICE_IR_FIRST_NORMALIZED="$WORKDIR/slice_text.first.normalized.ir"
SLICE_IR_SECOND_NORMALIZED="$WORKDIR/slice_text.second.normalized.ir"

for SLICE_OUTPUT in "$SLICE_IR_FIRST" "$SLICE_IR_SECOND"; do
    "$COMPILER" compile "$SLICE_SOURCE" \
        --dump-ir \
        --verify-ir \
        --opt-level 0 \
        -o "$SLICE_OUTPUT" \
        --stdlib-root "$ROOT/stdlib" \
        --stdlib-root "$ROOT/src" \
        >"$WORKDIR/slice_text.stdout" 2>"$WORKDIR/slice_text.stderr"
done

tr -d '\r' <"$SLICE_IR_FIRST" >"$SLICE_IR_FIRST_NORMALIZED"
tr -d '\r' <"$SLICE_IR_SECOND" >"$SLICE_IR_SECOND_NORMALIZED"
if ! cmp -s "$SLICE_IR_FIRST_NORMALIZED" "$SLICE_IR_SECOND_NORMALIZED"; then
    echo "borrowed Slice textual IR dump is not deterministic" >&2
    diff -u "$SLICE_IR_FIRST_NORMALIZED" "$SLICE_IR_SECOND_NORMALIZED" >&2 || true
    exit 1
fi
grep -F "(& lifetime (Slice i64))" "$SLICE_IR_FIRST_NORMALIZED" >/dev/null

# Macro hygiene gives generated local bindings structural identities rather
# than pool ids. Lifetime rendering must decode that documented identity: both
# call-site borrows below come from the declaration-emitting text-buffer macro:
# `write-chunks` borrows dense slots from its `chunks` parameter and flushes its
# local `batch`.
MACRO_LIFETIME_SOURCE="$ROOT/tests/golden/macro_hygiene_lifetime_ir.tl"
MACRO_LIFETIME_IR="$WORKDIR/macro_hygiene_lifetime.ir"

"$COMPILER" compile "$MACRO_LIFETIME_SOURCE" \
    --dump-ir \
    --verify-ir \
    --opt-level 0 \
    -o "$MACRO_LIFETIME_IR" \
    --stdlib-root "$ROOT/stdlib" \
    --stdlib-root "$ROOT/src" \
    >"$WORKDIR/macro_lifetime.stdout" 2>"$WORKDIR/macro_lifetime.stderr"

if grep -F "<id:" "$MACRO_LIFETIME_IR" >/dev/null; then
    echo "macro-hygiene lifetime dump retained an undecoded structural id" >&2
    exit 1
fi
grep -F "str-as-bytes" "$MACRO_LIFETIME_IR" | grep -F "(& chunks bytes)" >/dev/null
grep -F "as-bytes" "$MACRO_LIFETIME_IR" | grep -F "(& batch bytes)" >/dev/null

# A scaled dump must render with memory proportional to the output, not by
# quadratic recursive concatenation. 6000 tiny functions render ~1.5MB of IR
# text; a render that copies the remaining suffix once per element blows far
# past the 6GB address-space cap on this input, so it fails fast while the
# buffered render stays well under the cap. On Windows hosts the runner's
# commit limit bounds a quadratic render the same way.
STRESS_SOURCE="$WORKDIR/dump_ir_stress.tl"
awk 'BEGIN {
  for (i = 0; i < 6000; i++) {
    printf "(define (f%d [x : i64]) : i64 (+ x %d))\n", i, i
  }
  print "(define (main) : i64"
  print "  (let [acc : i64 0]"
  print "    (begin"
  for (i = 0; i < 6000; i++) {
    printf "      (set! acc (+ acc (f%d 1)))\n", i
  }
  print "      acc)))"
}' >"$STRESS_SOURCE"

case "$(uname -s)" in
    Linux*)
        (
            ulimit -v 6291456
            "$COMPILER" compile "$STRESS_SOURCE" \
                --dump-ir \
                --opt-level 0 \
                -o "$WORKDIR/dump_ir_stress.ir" \
                --stdlib-root "$ROOT/stdlib" \
                --stdlib-root "$ROOT/src"
        )
        ;;
    *)
        "$COMPILER" compile "$STRESS_SOURCE" \
            --dump-ir \
            --opt-level 0 \
            -o "$WORKDIR/dump_ir_stress.ir" \
            --stdlib-root "$ROOT/stdlib" \
            --stdlib-root "$ROOT/src"
        ;;
esac
test -s "$WORKDIR/dump_ir_stress.ir"
if [ "$(grep -c '^function @' "$WORKDIR/dump_ir_stress.ir")" -ne 6001 ]; then
    echo "scaled dump-ir regression: expected 6001 functions in the dump" >&2
    exit 1
fi

# Debug type graph (#8237): with debug info, `--verify-ir` re-checks every
# struct, enum, tuple and array layout in the graph against independent
# typechecker queries and fails the compile on a disagreement. These fixtures
# carry the corpus's densest nested, register-resident, C-ABI, generated and
# tuple aggregates.
while IFS=$TAB read -r fixture primary; do
    if ! "$COMPILER" compile "$ROOT/$primary" \
        --debug \
        --verify-ir \
        -o "$WORKDIR/debug-types-$fixture.s" \
        --stdlib-root "$ROOT/stdlib" \
        --stdlib-root "$ROOT/tests/integration"; then
        echo "debug type graph verification failed for $fixture" >&2
        exit 1
    fi
done < "$WORKDIR/debug-types.tsv"

# Layout facts (#9142): `--dump-ir` and `--emit-ir` optimize with the same
# representation index as native compilation, so every user function's pass
# trace, through the final pass, matches the native route's. The fixture's
# guarded loop reads of nominal dynamic-array globals hoist only with the
# globals' stable-word facts.
LAYOUT_SOURCE="$ROOT/tests/golden/ir_dump_layout_facts.tl"
for opt in 0 1 2; do
    for target in linux-x86_64 windows-x86_64; do
        layout="$WORKDIR/layout-facts-$target-$opt"
        for route in native dump-ir emit-ir; do
            case "$route" in
                native) set -- -o "$layout.s" ;;
                *) set -- "--$route" -o "$layout.$route" ;;
            esac
            "$COMPILER" compile "$LAYOUT_SOURCE" "$@" \
                --target "$target" --trace-passes --verify-ir --opt-level "$opt" \
                --stdlib-root "$ROOT/stdlib" \
                >"$layout.$route.stdout" 2>"$layout.$route.stderr"
            grep -F 'optimizer-pass|ir_dump_layout_facts.tl::' \
                "$layout.$route.stderr" >"$layout.$route.trace" || true
        done
        if [ "$opt" -eq 2 ] &&
            ! grep -F '::facts-scan|licm_unswitch|' "$layout.native.trace" >/dev/null; then
            echo "layout-facts fixture lost its licm_unswitch trace ($target)" >&2
            exit 1
        fi
        for route in dump-ir emit-ir; do
            if ! cmp -s "$layout.native.trace" "$layout.$route.trace"; then
                echo "--$route optimized with different layout facts than native ($target, opt $opt)" >&2
                diff -u "$layout.native.trace" "$layout.$route.trace" >&2 || true
                exit 1
            fi
        done
    done
done

echo "[ir-observability] dump golden, pass trace, verifier, and scaled dump, and debug type graph passed"
