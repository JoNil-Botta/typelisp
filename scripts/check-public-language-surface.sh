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
"$inspect" --check-scan-order
"$inspect" > "$work/repeated.tsv"
cmp "$work/derived.tsv" "$work/repeated.tsv"
# A dynamic site is covered by recognized sites or by nothing (`-`).
awk -F '\t' -v OFS='\t' 'NR == 2 { $2 = "prelude /unsafe" } { print }' \
    "$tool/dynamic-sites.tsv" > "$work/dynamic-sites.tsv"
if "$inspect" --dynamic-sites "$work/dynamic-sites.tsv" > "$work/dynamic.log" 2>&1; then
    echo "accepted an unknown dynamic covering site" >&2
    exit 1
fi
grep -F "unknown covering site prelude /unsafe for " "$work/dynamic.log" >/dev/null || { cat "$work/dynamic.log" >&2; exit 1; }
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
"$check" "$work/derived.tsv" "$policy" "$work/base.tsv" > "$work/admissions.tsv"

# Every registered private fallback needs a well-typed call. Compare the
# fixture keys with the compiler table before interpreting any probe.
tab=$(printf '\t')
tr -d '\r' < "$policy" > "$work/policy-lf.tsv"
tr -d '\r' < "$tool/private-calls.tsv" > "$work/calls.tsv"
tr -d '\r' < "$work/admissions.tsv" > "$work/admissions-lf.tsv"
cut -f1 "$work/admissions-lf.tsv" > "$work/private-ids"
cut -f1 "$work/calls.tsv" > "$work/probe-ids"
diff -u "$work/private-ids" "$work/probe-ids"
cut -f2- "$work/calls.tsv" | paste "$work/admissions-lf.tsv" - > "$work/probes.tsv"
while IFS="$tab" read -r id ordinary foreach provider expr; do
    name=${id#surface:}
    case "$expr" in "($name "*) ;; *) echo "malformed private call witness for $id" >&2; exit 1 ;; esac
    for route in ordinary forged forged-provider foreach qualified selective lexical; do
        expected=$ordinary
        diagnostic="error[E0201]: typecheck: unbound name $name"
        header=
        body="(begin $expr 0)"
        case "$route" in
            forged) header='(module stdlib.private_probe)' ;;
            forged-provider) header="(module $provider)" ;;
            foreach)
                body="(foreach ([lane : i64 0 1]) (begin $expr unit)) 0"
                expected=$foreach
                ;;
            qualified)
                header="(import $provider as probe-provider)"
                body="(begin (probe-provider.${expr#(} 0)"
                expected=unavailable
                diagnostic="error[E0201]: typecheck: unbound name probe-provider.$name"
                ;;
            selective)
                header="(import $provider.$name)"
                expected=unavailable
                diagnostic="error[E0304]: compiler-load: module '$provider' has no selected item '$name'"
                ;;
            lexical)
                body="(let [$name : (-> i64 i64) (lambda ([value : i64]) : i64 value)] ($name 0))"
                expected=reachable
                ;;
        esac
        printf '%s\n(define (main) : i64 %s)\n' "$header" "$body" > "$work/probe.tl"
        for platform in linux windows; do
            status=0
            "$COMPILER" check "$work/probe.tl" --stdlib-root stdlib --target "$platform-x86_64" > "$work/probe.log" 2>&1 || status=$?
            if [ "$status" -eq 0 ]; then
                actual=reachable
            elif [ "$status" -eq 1 ] && tr -d '\r' < "$work/probe.log" |
                grep -Fx "$diagnostic" >/dev/null; then
                actual=unavailable
            else
                cat "$work/probe.log" >&2
                echo "$id at builtin/private-fallback: unrecognized $platform $route admission diagnostic" >&2
                exit 1
            fi
            [ "$expected" = "$actual" ] || { echo "$id at builtin/private-fallback: $platform $route is $actual, policy says $expected" >&2; exit 1; }
        done
    done
done < "$work/probes.tsv"

# Drive the production verifier with a small fork of a reviewed policy. Each
# negative control must fail for its specific reason, including the identity.
sample=surface:fixture
sample_sites=builtin/fixed
sample_class=public
sample_call=-
sample_fallback=-
sample_safety=safe
sample_availability=parse
sample_source=unavailable
sample_issue=-
sample_decision=-
fixture() {
    printf '%s\t%s\t%s\t%s\n' "$sample" "$sample_sites" "$sample_call" "$sample_fallback" > "$work/sample.tsv"
    head -n 1 "$work/policy-lf.tsv" > "$work/review.tsv"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\tSPEC.md#6.1\t-\t-\t-\t%s\t%s\tbuiltin\t%s\tsrc/compiler_builtin_ids.tl\n' \
        "$sample" "$sample_sites" "$sample_call" "$sample_fallback" "$sample_class" "$sample_safety" "$sample_source" "$sample_issue" "$sample_decision" "$sample_availability" >> "$work/review.tsv"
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
sample_sites=builtin/fixed,parser/dispatch
fixture
cp "$work/review.tsv" "$work/previous.tsv"
for role in parser/declaration parser/type parser/pattern parser/operator parser/expression builtin/ctfe; do
    sample_sites=builtin/fixed,parser/dispatch,$role
    fixture
    expect_rejection 'new public identity needs a language decision'
done
sample_sites=typechecker/layout-query
fixture
cp "$work/review.tsv" "$work/previous.tsv"
sample_sites=typechecker/layout-query,typechecker/process-entry
fixture
expect_rejection 'new public identity needs a language decision'
sample_sites=builtin/fixed,typechecker/layout-query
fixture
expect_rejection 'new public identity needs a language decision'
sample_sites=parser/expression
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
sample_availability=unshadowed-call,foreach:unavailable
sample_source=reachable
fixture
expect_rejection 'ordinary source newly resolves a private fallback'
sample_source=unavailable
fixture
cp "$work/review.tsv" "$work/previous.tsv"
sample_availability=unshadowed-call,foreach:reachable
fixture
expect_rejection 'foreach newly resolves a private fallback'
cp "$work/review.tsv" "$work/previous.tsv"
"$check" "$work/sample.tsv" "$work/review.tsv" "$work/previous.tsv" > "$work/sample-admissions.tsv"
printf '%s\tunavailable\treachable\n' "$sample" > "$work/expected.tsv"
tr -d '\r' < "$work/sample-admissions.tsv" | diff -u "$work/expected.tsv" -
for invalid in reachable foreach:reachable unshadowed-call,foreach:reachable-extra \
    unshadowed-call,foreach:unavailable,foreach:reachable unshadowed-call,foreach:reachable,foreach:unavailable; do
    sample_availability=$invalid
    fixture
    expect_rejection 'expected unshadowed-call and exactly one canonical foreach admission'
done
cp "$work/review.tsv" "$work/previous.tsv"
sample_availability=unshadowed-call,foreach:reachable
fixture
expect_rejection 'expected unshadowed-call and exactly one canonical foreach admission'
cp "$work/review.tsv" "$work/previous.tsv"
sample_sites=lsp/builtin
fixture
expect_rejection 'private identity offered by language completion'
sample_sites=builtin/unsafe-call
sample_fallback=-
sample_call=unsafe-call
fixture
expect_rejection 'compiler requires unsafe'
# Exposure, assessment and transitional-owner ratchets against the base row.
sample=surface:fixture
sample_sites=builtin/fixed
sample_call=-
sample_availability=parse
sample_source=unavailable
fixture
cp "$work/review.tsv" "$work/previous.tsv"
for exposed in reachable conditional; do
    sample_source=$exposed
    fixture
    expect_rejection 'ordinary source exposure grows for a compiler-private identity at builtin/fixed'
done
sample_source=unassessed
fixture
cp "$work/review.tsv" "$work/previous.tsv"
sample_source=conditional
fixture
expect_rejection 'ordinary source exposure grows for a compiler-private identity at builtin/fixed'
sample_source=unavailable
fixture
cp "$work/review.tsv" "$work/previous.tsv"
sample_class=stdlib
sample_source=reachable
fixture
expect_rejection 'compiler-private identity reclassified'
sample_class=compiler-private
# A newly inventoried exposure needs an owner issue other than #7069.
head -n 1 "$work/policy-lf.tsv" > "$work/previous.tsv"
sample_source=conditional
for owner in - '#7069'; do
    sample_issue=$owner
    fixture
    expect_rejection 'ordinary source exposure grows for a compiler-private identity at builtin/fixed'
done
sample_issue='#11186'
fixture
"$check" "$work/sample.tsv" "$work/review.tsv" "$work/previous.tsv"
sample_issue=-
sample_source=unavailable
fixture
cp "$work/review.tsv" "$work/previous.tsv"
sample_source=unavailable
sample_safety=unassessed
fixture
expect_rejection 'assess safety, ordinary source and availability'
head -n 1 "$work/policy-lf.tsv" > "$work/previous.tsv"
expect_rejection 'assess safety, ordinary source and availability'
sample_safety=safe
sample_class=transitional
sample_issue='#11189'
fixture
cp "$work/review.tsv" "$work/previous.tsv"
"$check" "$work/sample.tsv" "$work/review.tsv" "$work/previous.tsv"
for inventory in '#7069' '#07069'; do
    sample_issue=$inventory
    fixture
    expect_rejection 'transition needs its own removal issue'
done
echo "public-language-surface: deterministic registry, policy and admission checks passed"
