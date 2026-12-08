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
# The ledger totals are reported beside the audit. Independent ledger changes
# would otherwise all rewrite the same committed lines.
"$exe" "$template" "$work/generated.md" "$work/counts"
sed 's/^/trusted boundary: /' "$work/counts" >&2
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
    audit=tools/stdlib-safety-audit
    if [ -f "$audit/ledger.tsv" ]; then
        mkdir -p "$audit/ledger.d"
        mv "$audit/ledger.tsv" "$audit/fixture.tsv"
        trap 'mv "$audit/fixture.tsv" "$audit/ledger.tsv"' EXIT
        # Every fixture owner is declared in owner.tl, the root, so all graph
        # rows share its source shard.
        shard=$audit/ledger.d/owner.tsv
        rm -f "$shard"
        awk -F '\t' -v shard="$shard" '
            $1 == "shared" || $1 == "profile" { section = $0; print; next }
            $1 == "proofs" { section = "" }
            section != "" {
                if (!(section in started)) {
                    started[section] = 1
                    print section > shard
                }
                print > shard
                next
            }
            { print }
        ' "$audit/fixture.tsv" > "$audit/ledger.tsv"
        if [ -n "${edit_fixture_shard:-}" ]; then
            sed "$edit_fixture_shard" "$shard" > "$shard.edit"
            mv "$shard.edit" "$shard"
        fi
        if [ -n "${omit_fixture_shard:-}" ]; then
            rm "$shard"
        fi
    fi
    "$ROOT/$exe" template report.md counts
)
expected() { grep -Fq "$1" "$fixture/report.md" || { echo "missing report text: $1" >&2; exit 1; }; }
# Usage: counted NAME TOTAL... checks the exact totals beside the report.
counted() {
    while [ "$#" -gt 0 ]; do
        grep -Fxq "$1	$2" "$fixture/counts" || { echo "wrong report total: $1 $2" >&2; exit 1; }
        shift 2
    done
}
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
schema	stdlib-proof-ledger-v2
scope	checked-import-closure	owner.tl
configuration	linux-0	linux	none	linux-0
configuration	linux-1	linux	compiler-backtrace	linux-1
configuration	windows-0	windows	none	linux-0
shared	linux
decl	function:example/owner	function	owner.tl	1	1	ordinary	-	-	-
profile	linux-0	linux
operation	function:example/owner	surface:Example?
profile	linux-1	linux
proofs	partial
evidence	function:example/owner	memory-validity	inline|owner.tl|example-positive|linux-0	inline|owner.tl|example-negative|linux-0
proof	function:example/owner	safe-wrapper	submitted	pre	post	-	-
LEDGER
mv "$policy" "$work/policy"
generate_fixture
expected 'The proof ledger is available. The surface policy is absent.'
mv "$work/policy" "$policy"
generate_fixture
expected 'function:example/owner` (safe-wrapper, submitted). Applicability: G1.'
expected '| G1 | shared linux |'
expected '| windows-0 | windows | none | linux-0 | shared linux |'
expected '1 of 1 distinct observed operations match the surface policy.'
expected 'policy.tsv): 1.'
expected 'Every owner in this import closure has an explicit disposition.'
expected 'No proof is blocked. Submitted proofs await substantive review.'
counted blocked-proofs 0 submitted-proofs 1
expected 'No owner is unreviewed.'
expected 'No call site is unresolved. No owner has an unresolved site. No owner has a blocked call closure.'
counted unreviewed-owners 0 unresolved-call-sites 0 owners-with-unresolved-sites 0 owners-with-blocked-call-closures 0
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
expected 'Blocked proofs remain. No submitted proof awaits substantive review.'
counted blocked-proofs 1 submitted-proofs 0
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
awk -F '\t' '$1 == "shared" {skip=1; next} $1 == "profile" {skip=0} !skip' "$work/blocked" > "$ledger"
reject_fixture 'invalid shared section reference'
sed '/^shared[[:space:]]/p' "$work/blocked" > "$ledger"
reject_fixture 'duplicate identity'
sed '/^profile[[:space:]]/p' "$work/blocked" > "$ledger"
reject_fixture 'duplicate identity'
cp "$work/blocked" "$ledger"
# Plain assignments: a POSIX shell may keep one that prefixes a function call.
omit_fixture_shard=1
reject_fixture 'unbound evidence'
omit_fixture_shard=
edit_fixture_shard='s/^profile\tlinux-0\t/profile\tlinux-9\t/'
reject_fixture 'missing or mismatched graph shard'
edit_fixture_shard='1d'
reject_fixture 'invalid graph shard record'
edit_fixture_shard=
sed 's/^profile\tlinux-0\t/profile\tlinux-invalid\t/' "$work/blocked" > "$ledger"
reject_fixture 'invalid graph shard identity'
sed '/^profile[[:space:]]/d' "$work/blocked" > "$ledger"
reject_fixture 'configuration references missing profile'
awk 'BEGIN { FS = "\t" } $1 == "proofs" { print "shared\twindows" } { print }' "$work/blocked" > "$ledger"
reject_fixture 'shared section has no profile'
# Two profiles share a call site and a blocked caller. Only the Linux
# graph declares the forwarding wrapper. Its closure contains the gap.
cat > "$fixture/owner.tl" <<'SOURCE'
(define (owner [f : (-> i64)]) : i64
  (+ (f) (+ (f) (f))))
(cfg linux (define (forward [f : (-> i64)]) : i64 (owner f)))
(cfg linux (cfg (not compiler-backtrace) (define (leaf) : i64 1)))
(cfg linux (cfg (not compiler-backtrace) (test example-positive (= (leaf) 1))))
(cfg linux (cfg (not compiler-backtrace) (test example-negative (not (= (leaf) 2)))))
SOURCE
cat > "$ledger" <<'GRAPH'
schema	stdlib-proof-ledger-v2
scope	checked-import-closure	owner.tl
configuration	linux-0	linux	none	linux-0
configuration	linux-1	linux	compiler-backtrace	linux-1
configuration	linux-2	linux	compile-profile	linux-0
configuration	windows-0	windows	none	windows-0
shared	linux
decl	function:example/owner	function	owner.tl	1	1	ordinary	-	-	-
decl	function:example/forward	function	owner.tl	3	12	ordinary	-	-	-
call	function:example/forward	function:example/owner
operation	function:example/owner	surface:+
unresolved-call	function:example/owner	unknown@2:6
unresolved-call	function:example/owner	unknown@2:13
unresolved-call	function:example/owner	unknown@2:17
blocked-call-closure	function:example/owner	unknown
blocked-call-closure	function:example/forward	unknown
shared	windows
decl	function:example/owner	function	owner.tl	1	1	ordinary	-	-	-
operation	function:example/owner	surface:+
unresolved-call	function:example/owner	unknown@2:6
unresolved-call	function:example/owner	unknown@2:13
unresolved-call	function:example/owner	unknown@2:17
blocked-call-closure	function:example/owner	unknown
profile	linux-0	linux
decl	function:example/leaf	function	owner.tl	4	12	ordinary	-	-	-
profile	linux-1	linux
profile	windows-0	windows
proofs	partial
proof	function:example/owner	safe-wrapper	blocked	-	post	-	fixture#2
coverage	function:example/forward	unreviewed
evidence	function:example/leaf	memory-validity	inline|owner.tl|example-positive|linux-0	inline|owner.tl|example-negative|linux-0
proof	function:example/leaf	safe-wrapper	submitted	pre	post	-	-
GRAPH
generate_fixture
expected 'Unresolved call sites remain. Some owners have unresolved sites. Some owners have blocked call closures.'
counted unresolved-call-sites 3 owners-with-unresolved-sites 1 owners-with-blocked-call-closures 2
expected 'Unreviewed owners remain. Blocked proofs remain. Submitted proofs await substantive review.'
counted unreviewed-owners 1 blocked-proofs 1 submitted-proofs 1
expected 'function:example/owner` (safe-wrapper, blocked). Applicability: G1.'
expected '| G1 | shared linux, shared windows |'
expected 'function:example/leaf` (safe-wrapper, submitted). Applicability: G2.'
expected '| G2 | linux-0 |'
expected '| linux-2 | linux | compile-profile | linux-0 | shared linux |'
# A graph gap persists when the affected owner has no submitted proof.
awk -F '\t' '$1 == "proof" && $2 == "function:example/owner" {
    print "coverage\t" $2 "\tunreviewed"; next
} {print}' "$ledger" > "$work/unreviewed"
cp "$work/unreviewed" "$ledger"
generate_fixture
expected 'Unreviewed owners remain. No proof is blocked. Submitted proofs await substantive review.'
counted unreviewed-owners 2 blocked-proofs 0 submitted-proofs 1
expected 'Some owners have blocked call closures.'
counted owners-with-blocked-call-closures 2
cp "$work/blocked" "$ledger"
tail -n 1 "$policy" > "$work/duplicate"
cat "$work/duplicate" >> "$policy"
reject_fixture 'surface:Example?: duplicate identity'
echo 'Trusted-boundary report consistency and drift tests passed.'
