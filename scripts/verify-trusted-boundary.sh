#!/usr/bin/env sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$ROOT"
GATE_FAIL_PREFIX='trusted boundary: '
. "$ROOT/scripts/lib-gate.sh"
gate_compiler
gate_compiler_absolute
gate_require_compiler

case ${1:-check} in
    check|--write) ;;
    *) echo 'usage: verify-trusted-boundary.sh [--write]' >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || exit 2

mkdir -p target/trusted-boundary
work=$(mktemp -d target/trusted-boundary/run.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
exe=$work/report
case $(uname -s) in MINGW*|MSYS*|CYGWIN*) exe=$exe.exe ;; esac
"$COMPILER" build tools/trusted-boundary/report.tl --stdlib-root stdlib --stdlib-root src -o "$exe"
template=tools/trusted-boundary/report.md.in
report=docs/security-boundary.md
"$exe" "$template" "$work/generated.md"
if [ "${1:-check}" = --write ]; then
    mv "$work/generated.md" "$report"
    exit 0
fi

compare_report() {
    diff -u "$1" "$work/generated.md"
}
compare_report "$report"
"$exe" "$template" "$work/repeated.md"
cmp "$work/generated.md" "$work/repeated.md"

# Mutate copies so a failed check always leaves the working tree intact.
reject_template() {
    sed "$1" "$template" > "$work/mutation.in"
    if "$exe" "$work/mutation.in" "$work/mutation.md" > "$work/log" 2>&1; then
        echo "accepted audit mutation: $2" >&2
        exit 1
    fi
    grep -F "$2" "$work/log" >/dev/null || { cat "$work/log" >&2; exit 1; }
}
reject_template 's/|tlci-loader-bind-imports!}}/|renamed-bind-imports!}}/' 'src/tlci_loader.tl: missing declaration (define (renamed-bind-imports!'
reject_template 's/{{fn|src\/tlci_pages.tl|/{{fn|missing-audit-source.tl|/' 'missing audit input: missing-audit-source.tl'
reject_template 's/Mutation through shared references | Static reject/Mutation through shared references | Defined result/' 'stale SPEC classification Mutation through shared references'
reject_template 's/|unsafe_callable_value_launder_reject}}/|unregistered_fixture}}/' 'missing check-fail registration unregistered_fixture'
reject_template 's/{{callbacks}}/{{callbacks}}{{callbacks}}/' 'expected exactly one tlci-host-callback-table'
sed 's/\*\*Blocked\.\*\*/Audited-complete./' "$report" > "$work/overclaim.md"
if compare_report "$work/overclaim.md" > "$work/diff"; then
    echo 'accepted altered release disposition' >&2
    exit 1
fi
# Exercise the two independently optional producer artifacts with benign data.
# All paths below the fixture root are local to this run.
fixture=$work/fixture
mkdir -p "$fixture/src" "$fixture/tools/public-language-surface" "$fixture/tools/stdlib-safety-audit"
cp src/compiler_embedded_stdlib_tlci.tl "$fixture/src/"
printf '%s\n' '{{audit-status}}' '{{inventories}}' '{{callbacks}}' > "$fixture/template"
generate_fixture() (
    cd "$fixture"
    "$ROOT/$exe" template report.md
)
expected() { grep -Fq "$1" "$fixture/report.md" || { echo "missing report text: $1" >&2; exit 1; }; }
generate_fixture
expected "The surface policy and proof ledger are absent."
expected '| `fuel-check` | `compiler-comptime-host-callback-fuel-check` |'
grep -Fq 'Missing input: `tools/public-language-surface/policy.tsv`' "$fixture/report.md"
grep -Fq 'Missing input: `tools/stdlib-safety-audit/ledger.tsv`' "$fixture/report.md"

callback_source=src/compiler_embedded_stdlib_tlci.tl
callback_fixture=$fixture/$callback_source
reject_callback() {
    if generate_fixture > "$work/callback.log" 2>&1; then
        echo "accepted stale callback evidence: $1" >&2
        exit 1
    fi
    grep -F "$callback_source: missing callback declaration compiler-comptime-host-callback-fuel-check" "$work/callback.log" >/dev/null || {
        cat "$work/callback.log" >&2
        exit 1
    }
}
sed '/^  (compiler-comptime-host-callback-fuel-check (status))$/d' "$callback_source" > "$callback_fixture"
reject_callback missing
sed 's/^  (compiler-comptime-host-callback-fuel-check (status))$/  (compiler-comptime-host-callback-fuel-check-renamed (status))/' "$callback_source" > "$callback_fixture"
cat >> "$callback_fixture" <<'SOURCE'
; (define-host-callback (compiler-comptime-host-callback-fuel-check (status)) 0)
(define inert-callback-text : String "(define-host-callback (compiler-comptime-host-callback-fuel-check (status)) 0)")
(define inert-callback-quote `(define-host-callback (compiler-comptime-host-callback-fuel-check (status)) 0))
SOURCE
reject_callback misnamed-with-inert-mentions
sed 's/^(defmacro (define-host-callback /(defmacro (renamed-host-callback /' "$callback_source" > "$callback_fixture"
reject_callback unbound-declaration-macro
cp "$callback_source" "$callback_fixture"

policy=$fixture/tools/public-language-surface/policy.tsv
ledger=$fixture/tools/stdlib-safety-audit/ledger.tsv
cat > "$fixture/owner.tl" <<'SOURCE'
(define (owner) : i64 1)
(test example-positive (= (owner) 1))
(test example-negative (not (= (owner) 2)))
SOURCE
# Deliberately reorder policy columns. The spelling is case-sensitive and includes punctuation.
cat > "$policy" <<'POLICY'
class	id	sites	unsafe_call	private_fallback	safety	ordinary_source	spec	diagnostic	risk	obligation	issue	decision	category	availability	owner
public	surface:Example?	test	-	-	conditional	conditional	owner.tl	-	test	check the fixture	-	-	expression	parse	owner.tl
POLICY
generate_fixture
expected 'The surface policy is available. The proof ledger is absent.'
cat > "$ledger" <<'LEDGER'
schema	stdlib-proof-ledger-v1
scope	checked-import-closure	owner.tl
configuration	linux-0	linux	none	linux-0
profile	linux-0
decl	function:example/owner	function	owner.tl	1	1	ordinary	-	-	-
operation	function:example/owner	surface:Example?
proofs	partial
evidence	function:example/owner	memory-validity	inline|owner.tl|example-positive|linux-0	inline|owner.tl|example-negative|linux-0
proof	function:example/owner	safe-wrapper	submitted	pre	post	-	-
LEDGER
mv "$policy" "$work/policy"
generate_fixture
expected 'The proof ledger is available. The surface policy is absent.'
mv "$work/policy" "$policy"
generate_fixture
expected '1 of 1 distinct observed operations match the surface policy.'
expected 'policy.tsv): 1.'
expected 'Every owner in this import closure has an explicit disposition.'
expected 'Blocked proofs: 0. Submitted proofs: 1.'
expected 'operations without a matching surface ID: 0.'
cp "$ledger" "$work/matched"
awk -F '\t' '$1 != "operation"' "$work/matched" > "$ledger"
generate_fixture
expected 'The ledger records no direct operations to join.'
cp "$work/matched" "$ledger"
sed 's/submitted	pre	post	-	-/blocked	pre	post	-	fixture#2/' "$ledger" > "$work/blocked"
cp "$work/blocked" "$ledger"
generate_fixture
expected 'Every owner in this import closure has an explicit disposition.'
expected 'Blocked proofs: 1. Submitted proofs: 0.'
expected 'fixture#2'
# A change of case leaves the operation unbound.
sed 's/surface:Example?/surface:example?/' "$work/blocked" > "$ledger"
generate_fixture
expected '0 of 1 distinct observed operations match the surface policy.'
expected 'operations without a matching surface ID: 1. `surface:example?`'
reject_fixture() {
    if generate_fixture > "$work/log" 2>&1; then
        echo "accepted producer mutation: $1" >&2
        exit 1
    fi
    grep -F "$1" "$work/log" >/dev/null || { cat "$work/log" >&2; exit 1; }
}
sed 's/|example-positive|linux-0/|example-positive|absent-profile/' "$work/blocked" > "$ledger"
reject_fixture 'unbound witness'
sed 's/|owner.tl|/|absent-source.tl|/' "$work/blocked" > "$ledger"
reject_fixture 'unbound witness'
sed 's/linux-0	linux	none/linux-0		none/' "$work/blocked" > "$ledger"
reject_fixture 'missing target applicability'
# Two profiles share a call site and a blocked caller. Only the Linux
# graph declares the forwarding wrapper. Its closure contains the gap.
cat > "$fixture/owner.tl" <<'SOURCE'
(define (owner [f : (-> i64)]) : i64
  (+ (f) (+ (f) (f))))
(cfg linux (define (forward [f : (-> i64)]) : i64 (owner f)))
(cfg linux (define (leaf) : i64 1))
(cfg linux (test example-positive (= (leaf) 1)))
(cfg linux (test example-negative (not (= (leaf) 2))))
SOURCE
cat > "$ledger" <<'GRAPH'
schema	stdlib-proof-ledger-v1
scope	checked-import-closure	owner.tl
configuration	linux-0	linux	none	linux-0
configuration	linux-1	linux	compiler-backtrace	linux-0
configuration	windows-0	windows	none	windows-0
profile	linux-0
decl	function:example/owner	function	owner.tl	1	1	ordinary	-	-	-
decl	function:example/forward	function	owner.tl	3	12	ordinary	-	-	-
decl	function:example/leaf	function	owner.tl	4	12	ordinary	-	-	-
call	function:example/forward	function:example/owner
operation	function:example/owner	surface:+
unresolved-call	function:example/owner	unknown@2:6
unresolved-call	function:example/owner	unknown@2:13
unresolved-call	function:example/owner	unknown@2:17
blocked-call-closure	function:example/owner	unknown
blocked-call-closure	function:example/forward	unknown
profile	windows-0
decl	function:example/owner	function	owner.tl	1	1	ordinary	-	-	-
operation	function:example/owner	surface:+
unresolved-call	function:example/owner	unknown@2:6
unresolved-call	function:example/owner	unknown@2:13
unresolved-call	function:example/owner	unknown@2:17
blocked-call-closure	function:example/owner	unknown
proofs	partial
proof	function:example/owner	safe-wrapper	blocked	-	post	-	fixture#2
coverage	function:example/forward	unreviewed
evidence	function:example/leaf	memory-validity	inline|owner.tl|example-positive|linux-0	inline|owner.tl|example-negative|linux-0
proof	function:example/leaf	safe-wrapper	submitted	pre	post	-	-
GRAPH
generate_fixture
expected 'Distinct unresolved call sites (owner and site): 3. Owners with unresolved sites: 1. Owners with blocked call closures: 2.'
expected 'Unreviewed owners: 1. Blocked proofs: 1. Submitted proofs: 1.'
expected 'function:example/owner` (safe-wrapper, blocked). Applicability: G1.'
expected '| G1 | linux-0, windows-0 |'
expected 'function:example/leaf` (safe-wrapper, submitted). Applicability: G2.'
expected '| G2 | linux-0 |'
expected '| linux-1 | linux | compiler-backtrace | linux-0 |'
# A graph gap persists when the affected owner has no submitted proof.
awk -F '\t' '$1 == "proof" && $2 == "function:example/owner" {
    print "coverage\t" $2 "\tunreviewed"; next
} {print}' "$ledger" > "$work/unreviewed"
cp "$work/unreviewed" "$ledger"
generate_fixture
expected 'Unreviewed owners: 2. Blocked proofs: 0. Submitted proofs: 1.'
expected 'Owners with blocked call closures: 2.'
cp "$work/blocked" "$ledger"
tail -n 1 "$policy" > "$work/duplicate"
cat "$work/duplicate" >> "$policy"
reject_fixture 'surface:Example?: duplicate identity'
echo 'Trusted-boundary report consistency and drift tests passed.'
