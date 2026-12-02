#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

tool=tools/public-language-surface
policy=$tool/policy.tsv
mkdir -p target/exp/public-language-surface
work=$(mktemp -d target/exp/public-language-surface/run.XXXXXX)
suffix=
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) suffix=.exe ;; esac
inspect=$work/inspect$suffix
check=$work/check$suffix
"$COMPILER" build "$tool/inspect.tl" --stdlib-root src --stdlib-root stdlib -o "$inspect" >&2
"$inspect" > "$work/derived.tsv"
if [ "${1:-}" = --emit ]; then
    cat "$work/derived.tsv"
    exit 0
fi
[ "$#" -eq 0 ] || { echo "usage: $0 [--emit]" >&2; exit 2; }
"$inspect" > "$work/repeated.tsv"
cmp "$work/derived.tsv" "$work/repeated.tsv"
"$COMPILER" build "$tool/check.tl" --stdlib-root stdlib -o "$check" >&2

# CI uses a depth-two checkout of the synthetic PR merge, or of a pushed
# commit. Local topic branches compare against their actual fork point.
if [ "${GITHUB_ACTIONS:-}" = true ]; then
    base=$(git rev-parse --verify 'HEAD^1')
else
    base=$(git merge-base HEAD "origin/${GITHUB_BASE_REF:-main}")
fi
if [ -n "$(git ls-tree "$base" -- "$policy")" ]; then
    git show "$base:$policy" > "$work/base.tsv"
else
    # The first revision of the policy establishes the reviewed baseline.
    : > "$work/base.tsv"
fi
"$check" "$work/derived.tsv" "$policy" "$work/base.tsv"

# Every registered private fallback needs a well-typed call. Compare the
# fixture keys with the compiler table before interpreting any probe.
tab=$(printf '\t')
tr -d '\r' < "$policy" > "$work/policy-lf.tsv"
tr -d '\r' < "$tool/private-calls.tsv" > "$work/calls.tsv"
awk -F '\t' '$4 == "private-fallback" { print $1 }' "$work/derived.tsv" > "$work/private-ids"
cut -f1 "$work/calls.tsv" > "$work/probe-ids"
diff -u "$work/private-ids" "$work/probe-ids"
while IFS="$tab" read -r id expr; do
    name=${id#surface:}
    case "$expr" in "($name "*) ;; *) echo "malformed private call witness for $id" >&2; exit 1 ;; esac
    ordinary=$(awk -F '\t' -v id="$id" '$1 == id {print $7}' "$work/policy-lf.tsv")
    availability=$(awk -F '\t' -v id="$id" '$1 == id {print $15}' "$work/policy-lf.tsv")
    for route in ordinary forged foreach; do
        expected=$ordinary
        header=
        body="(begin $expr 0)"
        case "$route" in
            forged) header='(module stdlib.private_probe)' ;;
            foreach)
                body="(foreach ([lane : i64 0 1]) (begin $expr unit)) 0"
                expected=${availability##*,foreach:}
                ;;
        esac
        printf '%s\n(define (main) : i64 %s)\n' "$header" "$body" > "$work/probe.tl"
        if "$COMPILER" check "$work/probe.tl" --stdlib-root stdlib > "$work/probe.log" 2>&1; then
            actual=reachable
        elif grep -F "error[E0201]: typecheck: unbound name $name" "$work/probe.log" >/dev/null; then
            actual=unavailable
        else
            cat "$work/probe.log" >&2
            echo "$id at builtin/private-fallback: unrecognized $route admission diagnostic" >&2
            exit 1
        fi
        [ "$expected" = "$actual" ] || { echo "$id at builtin/private-fallback: $route is $actual, policy says $expected" >&2; exit 1; }
    done
done < "$work/calls.tsv"

# Drive the production verifier with a small fork of a reviewed policy. Each
# negative control must fail for its specific reason, including the identity.
sample=surface:fixture
sample_sites=builtin/fixed
sample_class=public
sample_call=-
sample_fallback=-
sample_source=unassessed
sample_issue=-
sample_decision=-
fixture() {
    printf '%s\t%s\t%s\t%s\n' "$sample" "$sample_sites" "$sample_call" "$sample_fallback" > "$work/sample.tsv"
    head -n 1 "$work/policy-lf.tsv" > "$work/review.tsv"
    printf '%s\t%s\t%s\t%s\t%s\tunassessed\t%s\tSPEC.md#6.1\t-\t-\t-\t%s\t%s\tbuiltin\tunassessed\tsrc/compiler_builtin_ids.tl\n' \
        "$sample" "$sample_sites" "$sample_call" "$sample_fallback" "$sample_class" "$sample_source" "$sample_issue" "$sample_decision" >> "$work/review.tsv"
}
expect_rejection() {
    if "$check" "$work/sample.tsv" "$work/review.tsv" "$work/previous.tsv" > "$work/rejection.log" 2>&1; then
        echo "accepted invalid policy: $1" >&2
        exit 1
    fi
    grep -F "$sample: $1" "$work/rejection.log" >/dev/null || { cat "$work/rejection.log" >&2; exit 1; }
}
fixture
cp "$work/review.tsv" "$work/previous.tsv"
"$check" "$work/sample.tsv" "$work/review.tsv" "$work/previous.tsv"
sample_sites=parser/expression
fixture
expect_rejection 'new public identity needs a language decision'
sample=surface:define
fixture
expect_rejection 'new public identity needs a language decision'
head -n 1 "$work/previous.tsv" > "$work/review.tsv"
expect_rejection 'review policy drift at parser/expression'
sample_decision=$work/decision.tsv
printf 'id\t%s\nrationale\tFixture uses compiler recognition.\n' "$sample" > "$sample_decision"
printf 'diagnostic\tsrc/tests/compiler_typecheck_tests.tl\nparser\tsrc/compiler_parse_core_tests.tl\ntypechecker\tsrc/tests/compiler_typecheck_core_tests.tl\nformatter\tsrc/format_tests.tl\ndocs\tSPEC.md\nlsp\tsrc/lsp_frame_core_tests.tl\n' >> "$sample_decision"
fixture
"$check" "$work/sample.tsv" "$work/review.tsv" "$work/previous.tsv"
sed -i 's/^formatter.*$/formatter	missing-fixture-path/' "$sample_decision"
expect_rejection 'missing evidence for formatter'
sample_decision=-
sample_class=transitional
fixture
expect_rejection 'transition needs a removal issue'
sample_issue='#7069'
fixture
expect_rejection 'transitional budget cannot grow'
sample_class=compiler-private
sample_issue=-
sample_fallback=private-fallback
sample_source=reachable
fixture
expect_rejection 'ordinary source newly resolves a private fallback'
sample_source=unavailable
sample_sites=lsp/builtin
fixture
expect_rejection 'private identity offered by language completion'
sample_sites=builtin/unsafe-call
sample_fallback=-
sample_call=unsafe-call
fixture
expect_rejection 'compiler requires unsafe'
echo "public-language-surface: deterministic registry, policy and admission checks passed"
