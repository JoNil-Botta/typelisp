# Sourced by the offline verifier. All mutations live in its private work dir.
expect_row() {
    grep -Fxq -- "$2" "$1" || die "missing expected row in $1: $2"
}
reject_row() {
    if grep -Fq -- "$2" "$1"; then die "unexpected row in $1: $2"; fi
}
expect_failure() {
    message=$1; shift
    if ("$@") > "$w/rejected" 2>&1; then die "expected rejection: $message"; fi
    grep -Fq -- "$message" "$w/rejected" || { cat "$w/rejected" >&2; die "wrong rejection: $message"; }
}
fixture_graph() {
    "$w/observe$suffix" "$1" "$2" > "$w/fixture.raw"
    sort -u "$w/fixture.raw" > "$w/fixture.events"
    "$w/graph$suffix" "$w/fixture.events" > "$w/fixture.reach"
    sort -u "$w/fixture.events" "$w/fixture.reach" > "$w/fixture.graph"
}
calls=$tool/fixtures/calls.tl
fixture_graph "$calls" linux
expect_row "$w/fixture.graph" "call	function:bridge	function:left"
expect_row "$w/fixture.graph" "reaches-operation	function:outer	surface:+"
expect_row "$w/fixture.graph" "scc	function:cycle-b	function:cycle-a"
expect_row "$w/fixture.graph" "blocked-call-closure	function:local-call	unknown"
reject_row "$w/fixture.graph" "call	function:local-call	function:left"
expect_row "$w/fixture.graph" "call	function:platform	function:left"
fixture_graph "$calls" windows
expect_row "$w/fixture.graph" "call	function:platform	function:right"

# Genuinely checked synthetic mutations. Unchanged callers drift through closure.
sed 's/^  (left n))/  (right n))/;s/^  (cycle-a n))/  n)/' "$calls" > "$w/changed.tl"
fixture_graph "$w/changed.tl" linux
expect_row "$w/fixture.graph" "call	function:bridge	function:right"
reject_row "$w/fixture.graph" "call	function:bridge	function:left"
reject_row "$w/fixture.graph" "reaches-operation	function:outer	surface:+"
expect_row "$w/fixture.graph" "scc	function:cycle-b	function:cycle-b"
sed 's/(left n))/(let [choose : (-> i64 i64) right] (choose n)))/' "$calls" > "$w/changed.tl"
fixture_graph "$w/changed.tl" linux
expect_row "$w/fixture.graph" "blocked-call-closure	function:outer	unknown"

# The generated key and direct/indirect witnesses come from real stdlib bodies.
vector=function:stdlib.vector.generated.core.i64
expect_row "$w/union" "operation	$vector/copy-range!	surface:ptr-read"
expect_row "$w/union" "call	$vector/grow	$vector/copy-range!"
expect_row "$w/union" "reaches-operation	$vector/push-ref!	surface:ptr-read"
sed 's/as values/as renamed/;s/values\./renamed./g' "$tool/roots.tl" > "$w/alias.tl"
fixture_graph "$w/alias.tl" linux
grep '^call[[:space:]]' "$w/profiles/linux-0.events" > "$w/original.calls"
grep '^call[[:space:]]' "$w/fixture.events" > "$w/alias.calls"
cmp "$w/original.calls" "$w/alias.calls" || die 'alias changed resolved call identities'
sed 's/vector.vector i64 core/vector.vector i32 core/' "$tool/roots.tl" > "$w/changed.tl"
fixture_graph "$w/changed.tl" linux
expect_row "$w/fixture.graph" "call	function:main	function:stdlib.vector.generated.core.i32/new"
reject_row "$w/fixture.graph" "function:stdlib.vector.generated.core.i64/new"

# Strip and restore a declaration effect on an inert scalar identity function.
cat > "$w/effect.tl" <<'END'
(unsafe (define (leaf [n : i64]) : i64 n))
(define (bridge [n : i64]) : i64 (unsafe (leaf n)))
(define (outer [n : i64]) : i64 (bridge n))
(define (main) : i64 (outer 0))
END
fixture_graph "$w/effect.tl" linux
expect_row "$w/fixture.graph" "unsafe-declaration-path	function:outer	present"
sed 's/(unsafe (define (leaf \[n : i64\]) : i64 n))/(define (leaf [n : i64]) : i64 n)/;s/(unsafe (leaf n))/(leaf n)/;s/bridge/renamed/g' "$w/effect.tl" > "$w/changed.tl"
fixture_graph "$w/changed.tl" linux
reject_row "$w/fixture.graph" "unsafe-declaration-path	function:outer"
reject_row "$w/fixture.graph" "function:bridge"
expect_row "$w/fixture.graph" "call	function:outer	function:renamed"
sed 's/(define (leaf \[n : i64\]) : i64 n)/(define (leaf [n : i64]) : i64 (unsafe (ptr-read (ptr-addr-of n))))/' "$w/changed.tl" > "$w/read-local.tl"
fixture_graph "$w/read-local.tl" linux
expect_row "$w/fixture.graph" "operation	function:leaf	surface:ptr-read"
expect_row "$w/fixture.graph" "reaches-operation	function:outer	surface:ptr-read"
sed 's/(unsafe (leaf n))/(unsafe (let [f : (-> i64 i64) leaf] (f n)))/' "$w/effect.tl" > "$w/changed.tl"
expect_failure 'unsafe callable' "$w/observe$suffix" "$w/changed.tl" linux

# Blocked records retain named obligations and an offline issue relation.
printf 'function:outer\tsafe-wrapper\tblocked\t-\t-\t-\tJoNil-Botta/typelisp#7463\n' > "$w/test.rows"
printf 'function:outer\tmemory-validity\t-\t-\n' > "$w/test.evidence"
run_proof() {
    "$w/verify$suffix" "$w/fixture.graph" "$1" "$2" "$3"
}
run_proof "$w/test.rows" "$w/test.evidence" "$tool/open-gaps.txt" > "$w/test.proofs"
cat "$w/test.rows" "$w/test.rows" > "$w/duplicate"
expect_failure 'duplicate ID' run_proof "$w/duplicate" "$w/test.evidence" "$tool/open-gaps.txt"
: > "$w/empty"
expect_failure 'missing open-gap' run_proof "$w/test.rows" "$w/test.evidence" "$w/empty"
expect_failure 'without proof owner' run_proof "$w/empty" "$w/test.evidence" "$tool/open-gaps.txt"
expect_failure 'no risk record' run_proof "$w/test.rows" "$w/empty" "$tool/open-gaps.txt"
check_evidence 'inline|stdlib/arena.tl|arena-first-class-api|linux-0'
expect_failure 'unresolved inline evidence' check_evidence 'inline|stdlib/arena.tl|absent-ledger-witness|linux-0'
printf 'call\tfunction:outer\tfunction:absent\n' >> "$w/fixture.events"
expect_failure 'missing checked declaration' "$w/graph$suffix" "$w/fixture.events"

# A benign mocked policy row tests the real authority join, not a local safety list.
printf 'id\tsites\tunsafe_call\tprivate_fallback\tclass\tsafety\tordinary_source\tspec\tdiagnostic\trisk\tobligation\tissue\tdecision\tcategory\tavailability\towner\n' > "$w/policy-header"
printf 'surface:+\tfixture\t-\t-\tfixture\tsafe\treachable\t-\t-\t-\t-\t-\tfixture\ttest\tlinux\tfixture.tl\n' > "$w/policy-row"
cat "$w/policy-header" "$w/policy-row" > "$w/mock-policy"
"$w/policy$suffix" "$w/union" "$w/mock-policy" > "$w/join-before"
sed "s/	safe	/	conditional	/" "$w/mock-policy" > "$w/reclassified"
"$w/policy$suffix" "$w/union" "$w/reclassified" > "$w/join-after"
if cmp -s "$w/join-before" "$w/join-after"; then die 'policy reclassification lost'; fi
mkdir "$w/mock-bin"
printf '#!/bin/sh\necho CLOSED\n' > "$w/mock-bin/gh"
chmod +x "$w/mock-bin/gh"
expect_failure 'has state CLOSED' env PATH="$w/mock-bin:$PATH" scripts/verify-stdlib-proof-ledger.sh --refresh-gaps

printf '(cfg ledger-synthetic-new-feature (define answer : i64 1))\n' > "$w/new-cfg.tl"

expect_failure 'unclassified cfg ledger-synthetic-new-feature' "$w/configs$suffix" "$w/new-cfg.tl" "$tool/configuration.tsv"
