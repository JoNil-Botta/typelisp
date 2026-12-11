# Sourced by the offline verifier. All mutations live in its private work dir.
# Production samples have been checked and reported. Evidence mutations can
# parse additional fixtures through the same resolver; give them a fresh tally.
total_allocated=0
# The self-tests are hermetic. The compiler and job count are already
# resolved, so no CI or caller TYPELISP_* setting may reach a fixture.
for _hermetic_var in $(env | sed -n 's/^\(TYPELISP_[A-Za-z0-9_]*\)=.*/\1/p'); do
    unset "$_hermetic_var"
done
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
# Exercise the same inventory and comparisons used by the production gate
# without modifying the checkout. Include a nested source and a test path.
test_census() (
    w=$(CDPATH= cd -- "$w" && pwd)
    mkdir -p "$w/census-fixture/stdlib/nested/tests" "$w/census-fixture/$tool/census.d/nested"
    cp "$tool/configuration.tsv" "$w/census-fixture/$tool/"
    cd "$w/census-fixture"
    fixture=stdlib/nested/observed.tl
    expected=$tool/census.d/nested/observed.tl.tsv
    cat > "$fixture" <<'END'
;; (cfg comment-only unit)
(define literal "(cfg string-only unit)")
(cfg (all linux (not windows) compile-profile)
  (define sample '(cfg (any test compiler-reborrow-bound test) unit)))
END
    cp "$fixture" "$w/census-fixture/original.tl"
    printf '(cfg excluded-test unit)\n' > stdlib/nested/tests/excluded.tl
    printf ';; production module with no predicates\n' > stdlib/plain.tl
    printf 'source\tstdlib/plain.tl\n' > "$tool/census.d/plain.tl.tsv"
    cat > "$w/expected-census" <<'END'
predicate	stdlib/nested/observed.tl	compile-profile	production
predicate	stdlib/nested/observed.tl	compiler-reborrow-bound	compiler-implied
predicate	stdlib/nested/observed.tl	linux	target
predicate	stdlib/nested/observed.tl	test	evidence
predicate	stdlib/nested/observed.tl	windows	target
source	stdlib/nested/observed.tl
END

    expect_failure 'missing or orphan census shard' check_census
    awk '{printf "%s\r\n", $0}' "$w/expected-census" > "$expected"
    check_census
    cat "$w/expected-census" "$tool/census.d/plain.tl.tsv" > "$w/expected-assembly"
    cmp "$w/expected-assembly" "$w/census"
    cp "$w/expected-census" "$tool/census.d/orphan.tl.tsv"
    expect_failure 'missing or orphan census shard' check_census
    rm "$tool/census.d/orphan.tl.tsv"
    cat "$w/expected-census" "$w/expected-census" > "$expected"
    expect_failure 'census drift:' check_census
    sed 's|stdlib/nested/observed.tl|stdlib/plain.tl|g' "$w/expected-census" > "$expected"
    expect_failure 'census drift:' check_census
    sed 's/test	evidence/test	production/' "$w/expected-census" > "$expected"
    expect_failure 'census drift:' check_census
    cp "$w/expected-census" "$expected"
    sed 's/compile-profile/linux/' "$w/census-fixture/original.tl" > "$fixture"
    expect_failure 'census drift:' check_census
    sed 's/compile-profile/unclassified-fixture-cfg/' "$w/census-fixture/original.tl" > "$fixture"
    expect_failure 'unclassified cfg unclassified-fixture-cfg' check_census
)
test_census

test_policy_snapshot() (
    pinned=$w/pinned-join; generated=$w/generated-join; rows=$w/join-fixture
    graph=$w/join-fixture.graph
    mkdir -p "$pinned/profiles.d/nested" "$pinned/profiles.d/authority.d" "$rows"
    printf 'decl\tfunction:%s\tfunction\t%s\t1\t1\tordinary\t-\t-\t-\n' \
        zero stdlib/zero.tl other stdlib/nested/other.tl root "$tool/roots.tl" > "$graph"
    printf 'authority-columns\tid\tsafety\n' > "$rows/linux-0.rows"
    printf 'authority\tsurface:+\tsafe\noperation\tfunction:zero\tsurface:+\tsafe\n' >> "$rows/linux-0.rows"
    printf 'missing-policy\toperation\tfunction:zero\tsurface:missing\n' >> "$rows/linux-0.rows"
    printf 'operation\tfunction:other\tsurface:+\tsafe\noperation\tfunction:root\tsurface:+\tsafe\n' >> "$rows/linux-0.rows"

    # Precomputed from the literal LF slices, including their final newlines.
    printf 'profile\tlinux-0\t3182d372b3794f1fc47e8fa8164de3170c220f5cb31a80286c34edc3b7bb227a\n' > "$pinned/profiles.d/authority.d/linux-0.tsv"
    printf 'profile\tlinux-0\t74e7ccaf70d4d17a7d9af5946d385d079efaed89ecadc71695b2fc543228cea8\n' > "$pinned/profiles.d/zero.tl.tsv"
    printf 'profile\tlinux-0\te0c71de15edf1b5af9f6de882061c7fcc7e4234410fba02137337523874ccf0c\n' > "$pinned/profiles.d/nested/other.tl.tsv"
    printf 'profile\tlinux-0\t90f5a7e569c98c3cfe4d5cc7eee5040cec944d1c8c07f6dfab0e4aa98a45af92\n' > "$pinned/profiles.d/roots.tsv"
    printf 'authority\tsurface:+\tsafe\nauthority-columns\tid\tsafety\nmissing-id\tsurface:missing\n' > "$pinned/authority.tsv"
    check_join_fixture() {
        rm -rf "$generated" "$w/join-slices"
        mkdir "$generated" "$w/join-slices"
        write_policy_authority "$rows" > "$generated/authority.tsv"
        for body in "$rows"/*.rows; do
            profile=${body##*/}; profile=${profile%.rows}
            write_policy_slices "$graph" "$body" "$profile" "$w/join-slices/$profile" \
                > "$w/join-slices/$profile.rows" || return 1
        done
        write_policy_snapshot "$generated" "$w/join-slices"/*.rows || return 1
        check_policy_snapshot "$pinned" "$generated"
    }
    check_join_fixture
    for shard in "$pinned/profiles.d/nested/other.tl.tsv" "$pinned/profiles.d/authority.d/linux-0.tsv"; do
        mv "$shard" "$w/saved-commitment"
        expect_failure 'missing or orphan policy snapshot file' check_join_fixture
        cp "$w/saved-commitment" "${shard%/*}/orphan.tsv"
        expect_failure 'missing or orphan policy snapshot file' check_join_fixture
        mv "${shard%/*}/orphan.tsv" "$shard"
        sed 's/[0-9a-f]$/0/' "$w/saved-commitment" > "$shard"
        expect_failure 'boundary projection drift' check_join_fixture
        mv "$w/saved-commitment" "$shard"
    done
    check_join_fixture
    cp "$rows/linux-0.rows" "$w/policy-original"
    for mutation in missing extra duplicate owner unowned; do
        message='boundary projection drift'
        case "$mutation" in
            missing) sed '/^operation.function:zero/d' "$w/policy-original" > "$rows/linux-0.rows" ;;
            extra)
                cp "$w/policy-original" "$rows/linux-0.rows"
                printf 'operation\tfunction:other\tsurface:-\tsafe\n' >> "$rows/linux-0.rows" ;;
            duplicate)
                cp "$w/policy-original" "$rows/linux-0.rows"
                sed -n '/^operation/p' "$w/policy-original" >> "$rows/linux-0.rows" ;;
            owner)
                message='missing or orphan policy snapshot file'
                sed 's/function:zero/function:other/' "$w/policy-original" > "$rows/linux-0.rows" ;;
            unowned)
                message='unassigned production coverage row'
                cp "$w/policy-original" "$rows/linux-0.rows"
                printf 'operation\tfunction:extra\tsurface:+\tsafe\n' >> "$rows/linux-0.rows" ;;
        esac
        expect_failure "$message" check_join_fixture
    done
    sed 's/safe/conditional/g' "$w/policy-original" > "$rows/linux-0.rows"
    expect_failure 'boundary authority drift' check_join_fixture
    mv "$rows/linux-0.rows" "$rows/windows-0.rows"
    cp "$w/policy-original" "$rows/windows-0.rows"
    expect_failure 'missing or orphan policy snapshot file' check_join_fixture
)
test_policy_snapshot
# Exercise the same charging and allocator check with a one-unit budget.
"$COMPILER" build "$tool/fixtures/cost-boundary.tl" --stdlib-root "$tool" --stdlib-root stdlib --opt-level 0 -o "$w/cost-test$suffix" >&2
"$w/cost-test$suffix" within
expect_failure 'tool work cap exceeded' "$w/cost-test$suffix" work
expect_failure 'tool allocation cap exceeded' "$w/cost-test$suffix" allocation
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

# Compare the checked call graph across import aliases. The same member of
# a different module must keep its own declaration and operation closure.
surface_fixture=$tool/fixtures/observed-surface.tl
fixture_graph "$surface_fixture" linux
# Check the declaration-edge oracle against lowered calls. The typechecker
# gives the qualified aliases the same helper signatures as bare primitives.
"$COMPILER" compile "$surface_fixture" --stdlib-root stdlib --opt-level 0 --dump-ir -o "$w/surface.ir"
awk '
    /^function @/ { name=$2; sub(/^.*::/, "", name); sub(/\(.*/, "", name) }
    /call .*::/ { target=$0; sub(/^.*call .*::/, "", target); sub(/\(.*/, "", target); print name, target }
' "$w/surface.ir" > "$w/lowered-calls"
expect_row "$w/lowered-calls" 'local-read generated.audit_helpers/char-at'
expect_row "$w/lowered-calls" 'stdlib.string/string=? stdlib.string/eq'
for mapping in measure:string-length first:char-at read-byte:string-ref same:eq; do
    expect_row "$w/lowered-calls" "${mapping%:*} stdlib.string/${mapping#*:}"
    expect_row "$w/fixture.graph" "call	function:${mapping%:*}	function:stdlib.string/${mapping#*:}"
done
expect_row "$w/fixture.graph" "reaches-operation	function:same	surface:ptr-read"
expect_row "$w/fixture.graph" "call	function:local-read	function:generated.audit_helpers/char-at"
expect_row "$w/fixture.graph" "reaches-operation	function:local-read	surface:-"
expect_row "$w/fixture.graph" "blocked-call-closure	function:local-callback	unknown"
reject_row "$w/fixture.graph" "operation	function:local-callback	surface:eq"
reject_row "$w/fixture.graph" "reaches-operation	function:local-read	surface:__tl_string_ref"
expect_row "$w/fixture.graph" "operation	function:main	surface:neg"
if grep -Fxq "operation	function:main	surface:-" "$w/fixture.graph"; then die 'unary negation reported as subtraction'; fi
expect_row "$w/fixture.graph" "unresolved-call	function:stdlib.string/string=?	function:stdlib.string/eq"
expect_row "$w/fixture.graph" "blocked-call-closure	function:stdlib.string/string=?	unknown"
expect_row "$w/fixture.graph" "operation	function:swap	surface:replace!"
reject_row "$w/fixture.graph" "operation	function:swap	surface:expr-replace"
reject_row "$w/fixture.graph" "surface:words."
awk -F '\t' '$1=="call" || $1=="operation" || $1=="reaches-operation"' "$w/fixture.graph" > "$w/alias-before"
sed 's/as words/as renamed/;s/words\./renamed./g' "$surface_fixture" > "$w/renamed.tl"
fixture_graph "$w/renamed.tl" linux
awk -F '\t' '$1=="call" || $1=="operation" || $1=="reaches-operation"' "$w/fixture.graph" > "$w/alias-after"
cmp "$w/alias-before" "$w/alias-after" || die 'string helper import alias changed graph'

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
: > "$w/test.identities"
run_proof() {
    "$w/verify$suffix" "$w/fixture.graph" "$1" "$2" "$3" "$w/test.identities"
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
# Matrix aliases and operands of one multiline assertion are one witness.
expect_failure 'opposing claims' check_pair 'inline|stdlib/arena.tl|arena-first-class-api|linux-0' 'inline|stdlib/arena.tl|arena-first-class-api|windows-0'
arena_case='fixture|tests/integration/in_arena.tl|'
restored="${arena_case}"'    (test.assert-true (arena.eq? after home) "in-arena restores active arena")'
kept="${arena_case}"'    (test.assert-string-eq (& kept) (& expected-kept) "in-arena kept result")'
check_pair "$restored" "$kept"
expect_failure 'opposing claims' check_pair "$restored" "$restored"
expect_failure 'opposing claims' check_pair "${arena_case}      (& noise)" "${arena_case}      (& expected-noise)"
expect_failure 'no source expression' check_evidence "${arena_case};; A value allocated through a bare arena parameter cannot leave the call"
gate_case='gate|scripts/verify-compiler-arena-debug.sh|'
gate_destroy="${gate_case}"'check_operation destroy 134 "tl: never-reset arena destroy"'
check_pair "$gate_destroy" "${gate_case}"'check_operation pool-install 134 "tl: never-reset arena pool install"'
expect_failure 'opposing claims' check_pair "$gate_destroy" "$gate_destroy"
expect_failure 'expected gate assertion' check_evidence "${gate_case}#!/usr/bin/env sh"
expect_failure 'expected gate assertion' check_evidence "${gate_case}set -eu"
printf 'function:outer\tmemory-validity\tsame\tsame\n' > "$w/reused.evidence"
expect_failure 'opposing claims' run_proof "$w/test.rows" "$w/reused.evidence" "$tool/open-gaps.txt"
(
    w="$ROOT/$w"
    mkdir -p "$w/decoy/scripts"
    cd "$w/decoy"
    printf '%s\n' '#!/bin/sh' 'cat <<END' 'assert_contains out decoy' 'END' > scripts/decoy.sh
    expect_failure 'inert gate assertion' check_evidence 'gate|scripts/decoy.sh|assert_contains out decoy'
)
printf 'call\tfunction:outer\tfunction:absent\n' >> "$w/fixture.events"
expect_failure 'missing checked declaration' "$w/graph$suffix" "$w/fixture.events"

# A benign mocked policy row tests the real authority join, not a local safety list.
printf 'id\tsites\tunsafe_call\tprivate_fallback\tclass\tsafety\tordinary_source\tspec\tdiagnostic\trisk\tobligation\tissue\tdecision\tcategory\tavailability\towner\n' > "$w/policy-header"
printf 'surface:+\tfixture\t-\t-\tfixture\tsafe\treachable\t-\t-\t-\t-\t-\tfixture\ttest\tlinux\tfixture.tl\n' > "$w/policy-row"
# A valid custom authority can nearly fill the 96 MiB policy budget even
# when its IDs are unreferenced. Check one miss and the last row after growth.
awk -F '\t' 'BEGIN { OFS=FS }
    { print $0, "metadata" }
    END {
        for (i=1; i<=65000; i++) {
            $1="unused" i
            for (j=2; j<=17; j++) $j="x"
            $6=(i==65000 ? "unassessed" : "safe")
            print
        }
    }
' "$w/policy-header" > "$w/large-policy"
printf 'operation\troot\tmissing\nreaches-operation\troot\tunused65000\n' > "$w/policy-facts"
{
    printf 'authority-columns\t%s\n' "$(head -n 1 "$w/large-policy")"
    printf 'missing-policy\toperation\troot\tmissing\n'
    printf 'authority\t%s\n' "$(tail -n 1 "$w/large-policy")"
    printf 'reaches-operation\troot\tunused65000\tunassessed\n'
} > "$w/expected-large-join"
"$w/policy$suffix" "$w/policy-facts" "$w/large-policy" > "$w/large-join"
cmp "$w/expected-large-join" "$w/large-join" || die 'large custom policy join differs'
cat "$w/policy-header" "$w/policy-row" > "$w/mock-policy"
"$w/policy$suffix" "$w/union" "$w/mock-policy" > "$w/join-before"
# Git's Windows checkout can give the authority table CRLF records.
awk '{printf "%s\r\n", $0}' "$w/mock-policy" > "$w/crlf-policy"
"$w/policy$suffix" "$w/union" "$w/crlf-policy" > "$w/join-crlf"
cmp "$w/join-before" "$w/join-crlf" || die 'CRLF changed the policy projection'
sed "s/	safe	/	conditional	/" "$w/mock-policy" > "$w/reclassified"
"$w/policy$suffix" "$w/union" "$w/reclassified" > "$w/join-after"
if cmp -s "$w/join-before" "$w/join-after"; then die 'policy reclassification lost'; fi
for kind in operation reaches-operation; do
    witness=$(awk -F '\t' -v kind="$kind" '$1==kind && $3=="surface:+" { print; exit }' "$w/union")
    [ -n "$witness" ] || die "missing $kind arithmetic witness"
    expect_row "$w/join-before" "$witness	safe"
    expect_row "$w/join-after" "$witness	conditional"
done
# The mock keeps ordinary_source reachable even with no safety assessment.
sed 's/	safe	/	unassessed	/' "$w/mock-policy" > "$w/unassessed-policy"
printf 'operation\tfunction:scalar\tsurface:+\noperation\tfunction:scalar\tsurface:neg\n' > "$w/scalar-graph"
"$w/policy$suffix" "$w/scalar-graph" "$w/unassessed-policy" > "$w/scalar-join"
expect_row "$w/scalar-join" "operation	function:scalar	surface:+	unassessed"
expect_row "$w/scalar-join" "missing-policy	operation	function:scalar	surface:neg"

# Use checked direct and caller observations. Compare the complete result,
# including the disposition when an authority row disappears.
fixture_graph "$surface_fixture" linux
awk -F '\t' '
    $1=="operation" && $2=="function:swap" && $3=="surface:replace!" ||
    $1=="reaches-operation" && $2=="function:main" && $3=="surface:replace!" ||
    $1=="operation" && $2=="function:main" && $3=="surface:neg" ||
    $1=="reaches-operation" && $2=="function:main" && $3=="surface:neg"
' "$w/fixture.graph" > "$w/operators"
[ "$(wc -l < "$w/operators")" -eq 4 ] || die 'missing checked operator witnesses'
for pair in conditional:safe unsafe:unassessed unassessed:unsafe safe:conditional absent:safe conditional:absent; do
    cp "$w/policy-header" "$w/mock-policy"
    : > "$w/expected-join"
    printf 'authority-columns\t%s\n' "$(cat "$w/policy-header")" >> "$w/expected-join"
    for id in surface:replace! surface:neg; do
        case "$id" in surface:replace!) safety=${pair%:*} ;; surface:neg) safety=${pair#*:} ;; esac
        if [ "$safety" != absent ]; then
            printf '%s\tfixture\t-\t-\tfixture\t%s\treachable\t-\t-\t-\t-\t-\tfixture\ttest\tlinux\tfixture.tl\n' "$id" "$safety" > "$w/policy-row"
            cat "$w/policy-row" >> "$w/mock-policy"
            printf 'authority\t%s\n' "$(cat "$w/policy-row")" >> "$w/expected-join"
        fi
    done
    while IFS= read -r observation; do
        case "$observation" in
            *"$tab"surface:replace!) safety=${pair%:*} ;;
            *"$tab"surface:neg) safety=${pair#*:} ;;
            *) die "unexpected operator: $observation" ;;
        esac
        if [ "$safety" = absent ]; then
            printf 'missing-policy\t%s\n' "$observation"
        else
            printf '%s\t%s\n' "$observation" "$safety"
        fi
    done < "$w/operators" >> "$w/expected-join"
    "$w/policy$suffix" "$w/operators" "$w/mock-policy" > "$w/join"
    sort -u "$w/expected-join" > "$w/expected"
    sort -u "$w/join" > "$w/actual"
    diff -u "$w/expected" "$w/actual" || die "wrong operator join: $pair"
done
mkdir "$w/mock-bin"
printf '#!/bin/sh\necho CLOSED\n' > "$w/mock-bin/gh"
chmod +x "$w/mock-bin/gh"
expect_failure 'has state CLOSED' env PATH="$w/mock-bin:$PATH" scripts/verify-stdlib-proof-ledger.sh --refresh-gaps

printf '(cfg ledger-synthetic-new-feature (define answer : i64 1))\n' > "$w/new-cfg.tl"

expect_failure 'unclassified cfg ledger-synthetic-new-feature' "$w/configs$suffix" "$w/new-cfg.tl" "$tool/configuration.tsv"

# A single representative may serve both targets. Exercise the wire format
# with tiny inert facts so corrupt references and overlaps fail independently.
mkdir "$w/layout"
printf 'configuration\tlinux-0\tlinux\tnone\tlinux-0\nconfiguration\twindows-0\twindows\tnone\tlinux-0\n' > "$w/layout/matrix"
printf 'decl\troot\n' > "$w/layout/linux-0.graph"
{
    cat "$w/layout/matrix"
    printf 'shared\tlinux\ndecl\troot\nprofile\tlinux-0\tlinux\n'
} > "$w/layout/good"
check_layout() {
    check_profiles "$1" "$w/layout/matrix" "$w/layout" "$w/layout/linux-0.graph"
}
check_layout "$w/layout/good"
sed '/^profile/d' "$w/layout/good" > "$w/layout/bad"
expect_failure 'invalid shared/profile section' check_layout "$w/layout/bad"
sed 's/^profile.*$/profile\tlinux-0\twindows/' "$w/layout/good" > "$w/layout/bad"
expect_failure 'invalid shared/profile section' check_layout "$w/layout/bad"
cat "$w/layout/good" > "$w/layout/bad"
printf 'profile\tlinux-0\tlinux\n' >> "$w/layout/bad"
expect_failure 'invalid shared/profile section' check_layout "$w/layout/bad"
cat "$w/layout/good" "$w/layout/linux-0.graph" > "$w/layout/bad"
expect_failure 'profile differs for linux-0' check_layout "$w/layout/bad"
sed 's/function:outer/function:stale/' "$w/test.rows" > "$w/stale"
expect_failure 'unknown proof owner' run_proof "$w/stale" "$w/test.evidence" "$tool/open-gaps.txt"

# Keep the owner and evidence fixed while changing only observed metadata.
identity_fixture=$tool/fixtures/generated-identity.tl
identity_owner=function:generated.identity_fixture/constant
identity_facts() {
    "$w/observe$suffix" "$1" "$2" > "$w/identity.events"
    awk -F '\t' -v owner="$identity_owner" '$1=="decl" && $2==owner' "$w/identity.events"
}
identity_facts "$identity_fixture" linux > "$w/decl"
identity_facts "$identity_fixture" windows > "$w/absent"
[ ! -s "$w/absent" ] || die 'fixture owner present on windows'
cut -f2,8-10 "$w/decl" | sort -u > "$w/pin"
printf '%s\tsafe-wrapper\tsubmitted\tunit input\treturns 42\t-\t-\n' "$identity_owner" > "$w/constant.rows"
printf '%s\tmemory-validity\tpositive\tadversarial\n' "$identity_owner" > "$w/constant.evidence"
check_constant() {
    "$w/verify$suffix" "$1" "$w/constant.rows" "$w/constant.evidence" "$tool/open-gaps.txt" "$2" > /dev/null
}
# One profile may omit this owner. Where present, differing spans are fine.
cat "$w/absent" "$w/decl" > "$w/several"
check_constant "$w/several" "$w/pin"
awk -F '\t' 'BEGIN {OFS=FS} {print; $5+=1; print}' "$w/decl" > "$w/several"
check_constant "$w/several" "$w/pin"
expect_failure 'unknown proof owner' check_constant "$w/empty" "$w/pin"
expect_failure 'missing reviewed generated identity' check_constant "$w/decl" "$w/empty"
# The macro deliberately ignores its argument. Changing it keeps the same
# qualified function and body while the compiler emits a new specialization.
sed 's/constant-module first/constant-module second/' "$identity_fixture" > "$w/changed.tl"
identity_facts "$w/changed.tl" linux > "$w/mutated"
expect_failure 'generated identity differs from review' check_constant "$w/mutated" "$w/pin"
cut -f2,8-10 "$w/mutated" | sort -u > "$w/reviewed"
check_constant "$w/mutated" "$w/reviewed"
for column in 8 9; do
    awk -F '\t' -v col="$column" 'BEGIN {OFS=FS} {$col=$col "-changed"; print}' "$w/decl" > "$w/mutated"
    expect_failure 'generated identity differs from review' check_constant "$w/mutated" "$w/pin"
    cat "$w/decl" "$w/mutated" > "$w/several"
    expect_failure 'generated identity differs from review' check_constant "$w/several" "$w/pin"
    cut -f2,8-10 "$w/mutated" | sort -u > "$w/reviewed"
    check_constant "$w/mutated" "$w/reviewed"
done
awk -F '\t' 'BEGIN {OFS=FS} {$8=$9=$10="-"; print}' "$w/decl" > "$w/source-decl"
expect_failure 'expected generated declaration' check_constant "$w/source-decl" "$w/pin"
check_constant "$w/source-decl" "$w/empty"
cat "$w/source-decl" "$w/decl" > "$w/several"
expect_failure 'expected generated declaration' check_constant "$w/several" "$w/pin"
cat "$w/pin" "$w/pin" > "$w/duplicate"
expect_failure 'duplicate ID' check_constant "$w/decl" "$w/duplicate"
expect_failure 'identity without proof owner' "$w/verify$suffix" "$w/decl" "$w/empty" "$w/empty" "$tool/open-gaps.txt" "$w/pin"

# 102 owners suffice for 10,241 distinct resolved edges. Cross the production
# limit by changing one edge only, with every endpoint declared.
awk 'BEGIN {
    for (i=0; i<102; i++)
        printf "decl\tf%d\tfunction\ttest.tl\t1\t1\tordinary\t-\t-\t-\n", i
    for (i=0; i<10240; i++) printf "call\tf%d\tf%d\n", int(i/102), i%102
}' > "$w/edge-limit"
"$w/graph$suffix" "$w/edge-limit" >/dev/null
printf 'call\tf101\tf8\n' >> "$w/edge-limit"
expect_failure 'resolved edge cap exceeded' "$w/graph$suffix" "$w/edge-limit"
awk 'BEGIN {
    print "decl\tf\tfunction\ttest.tl\t1\t1\tordinary\t-\t-\t-"
    for (i=0; i<16384; i++) printf "operation\tf\tsurface:op%d\n", i
}' > "$w/op-limit"
"$w/graph$suffix" "$w/op-limit" >/dev/null
printf 'operation\tf\tsurface:op16384\n' >> "$w/op-limit"
expect_failure 'operation edge cap exceeded' "$w/graph$suffix" "$w/op-limit"

# The same small, valid graph must fail when the run has spent its byte budget.
spent_budget() {
    total_allocated=$((96 * 1024 * 1024 * 1024))
    head -n 1 "$w/op-limit" > "$w/one-node"
    measure graph "$w/one-node" >/dev/null
}
expect_failure 'production tool allocation cap exceeded after graph' spent_budget

# A coverage worker charges each group against its own budget. A program
# that the observer accepts must still fail when the budget is one byte.
mkdir "$w/coverage-budget"
printf '(define (main) : i64 0)\n' > "$w/coverage-budget/seed.tl"
printf 'linux-budget|linux|%s|--eager\n' "$w/coverage-budget/seed.tl" > "$w/coverage-budget/tasks"
group_over_budget() {
    coverage_group_budget=1
    coverage_worker "$w/coverage-budget"
}
expect_failure 'coverage group linux-budget allocation budget exceeded after observe' group_over_budget
[ ! -e "$w/coverage-budget/linux-budget.rc" ] || die 'coverage group over budget left a result marker'
# Every group stays within its 3-byte budget, but the merged log and then
# the census are charged against the mean budget times the group count.
printf 'audit-cost\tcoverage\t1\t1\t1\t1\n' > "$w/coverage-sample"
charge_two_groups() {
    coverage_group_budget=3
    coverage_group_mean_budget=2
    check_coverage_allocation "$w/coverage-costs" 2
    cost_log=$w/coverage-census-costs
    for census in "$@"; do record_measure coverage "$w/coverage-sample" 0; done
}
printf 'observe\t1\t3\t1\t1\n' > "$w/coverage-costs"
(charge_two_groups 1)
expect_failure 'production coverage allocation cap exceeded after coverage: 5 bytes' charge_two_groups 1 2
printf 'observe\t1\t2\t1\t1\n' >> "$w/coverage-costs"
expect_failure 'production coverage allocation cap exceeded for 2 groups: 5 bytes' charge_two_groups

# A one-expression begin in a typed main visits six forms. Each extra integer
# adds exactly one visit. Both files are complete programs.
anchor_limit_program() {
    awk -v extra="$1" 'BEGIN {
        print "(define (main) : i64 (begin"
        for (i=0; i<extra; i++) print "  0"
        print "  0))"
    }' > "$w/anchor-limit.tl"
}
anchor_limit_program 4090
"$w/anchors$suffix" "$w/anchor-limit.tl" >/dev/null
anchor_limit_program 4091
expect_failure 'tool work cap exceeded' "$w/anchors$suffix" "$w/anchor-limit.tl"

# These cfgs change the host implementation exercised by a proof witness.
# The ordinary integration cases cover the default allocation and copy paths.
run_runtime_witness() (
    fixture=$1
    shift
    binary=$w/runtime-witness$suffix
    "$COMPILER" build "tests/integration/$fixture.tl" --stdlib-root stdlib \
        --no-prebuilt-stdlib --opt-level 2 "$@" -o "$binary"
    status=0
    "$binary" || status=$?
    [ "$status" -eq 42 ] || die "$fixture exited $status with $*"
)
run_runtime_witness profile_accounting_jobs --cfg compile-profile
run_runtime_witness runtime_frame_table_contract --backtrace
run_runtime_witness runtime_owned_copy_results --cfg compiler-build-identity --cfg embedded-stdlib-tlci
run_runtime_witness runtime_raw_copy_slots --cfg compiler-build-identity --cfg embedded-stdlib-tlci

# Compare ordered checked expansion frames and the operations inside them.
# A local template mutation adds a benign conversion of the null address.
# Pin the call inside that template frame in addition to the emitted operation.
core_fixture=$tool/fixtures/core-expansions.tl
for platform in linux windows; do
    measure observe "$core_fixture" "$platform" --expanded-body > "$w/core-trace"
    compare_snapshot "$tool/fixtures/core-expansions.tsv" "$w/core-trace" 'core expansion drift'
done
sed 's/^  `0)/  `(unsafe (runtime.ptr-arg (ptr-null : (Ptr u8)))))/' \
    "$core_fixture" > "$w/core-mutant.tl"
measure observe "$w/core-mutant.tl" linux --expanded-body > "$w/mutant-trace"
awk -F '\t' '
    $1 == "enter" && $5 == "initial-total" { inside = $3 }
    $1 == "leave" && $2 == inside { inside = 0 }
    inside && $1 == "call" && $3 == "function:stdlib.runtime/ptr-arg" { call = 1 }
    inside && $1 == "operation" && $3 == "surface:unsafe" { effect = 1 }
    END { exit !(call && effect) }
' "$w/mutant-trace" || die 'missing template-attributed operation'

# Every checked declaration from the four modules must have a reviewed row,
# including declarations available in only one of the representative graphs.
awk -F '\t' '
    FNR == NR { if ($1 == "proof") reviewed[$2] = 1; next }
    $1 == "decl" && $4 ~ /^stdlib\/(runtime|ffi|profile|core_macros)\.tl$/ {
        modules[$4] = 1
        if (!($2 in reviewed)) { print "missing #7464 row for " $2 > "/dev/stderr"; missing = 1 }
    }
    END { for (module in modules) count++; exit (missing || count != 4) }
' "$w/proofs" "$w/union" || die 'incomplete runtime, FFI, profiling or core-macro coverage'
