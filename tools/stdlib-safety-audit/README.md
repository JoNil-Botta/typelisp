# Checked stdlib proof ledger

Run `scripts/verify-stdlib-proof-ledger.sh` from a checkout with the published
stage0 installed, or set `TYPELISP_BIN` to a built compiler. Verification runs
offline. It builds the tools, checks every source census fragment and the
configuration matrix, compares the generated graph and proofs byte for byte,
and exercises synthetic drift cases. The gate never executes the observed
program.

## Coverage

The `source` rows enumerate TypeLisp files under `stdlib/` outside its test
directories. Each file has one fragment under `census.d/` at the corresponding
stdlib-relative path, with `.tsv` appended. The verifier requires exactly that
file set and compares each fragment to the reader's LF records in byte sort
order. It accepts CRLF line endings in fragments on checkout. The reader
traverses ordinary and quoted forms to identify
literal `cfg` predicates, including the inactive arms. An unclassified atom
fails with its spelling and file. The compiler supplies the target aliases and
the always-enabled language predicates. The four filesystem and process test
hooks and `test` are evidence-only. A macro can compute new syntax, so this
census describes cfg forms present in the checked tree.

For a new module or a change to its cfg atoms, run
`scripts/verify-stdlib-proof-ledger.sh --refresh-census stdlib/PATH.tl`. Check
and commit the resulting fragment with the source. Remove its fragment when
you remove a module. Independent modules can merge with just their own
fragments. For a reviewed graph, proof or authority change, run
`scripts/verify-stdlib-proof-ledger.sh --regenerate` after updating the relevant
fragments, and inspect the resulting snapshot diff.

PRs already green against a base before this gate was introduced may need
fragments for their added or changed modules when they pick up the new base.
A green result on the older base does not cover the new census. Include the
fragments and verify the combined tree before merging those changes.

The separate semantic inventory covers the final import closure of
`roots.tl`. Its imports exercise Arena and the concrete core i64 vector. Every
`configuration` row represents an independent successful compiler check.
The scanner and matrix driver both read `configuration.tsv`. Its production
rows assign bits in file order. The matrix crosses Linux and Windows with
all settings of six predicates.

| Bit in configuration number | Predicate |
| --- | --- |
| 0 | `compiler-backtrace` |
| 1 | `compile-profile` |
| 2 | `stage0-seed-bootstrap` |
| 3 | `compiler-build-identity` |
| 4 | `embedded-stdlib-tlci` |
| 5 | `compiler-arena-debug` |

Configurations with identical complete fact sets share one profile. A record's
availability is the set of configuration rows naming its profile. Each profile
gets its own graph before any union, so paths cannot cross mutually exclusive
configurations. Node IDs also join the profile's direct calls, SCCs, reachable
operations and proof records. A source row without a checked declaration has
no semantic coverage in this inventory.

## Portable records

`ledger.tsv` is LF-delimited, UTF-8 TSV. Its sections start with `schema`,
`profile` and `proofs`. It stores the configuration matrix, graph and proof
records. The census lives in the per-source fragments. Use
`scripts/verify-stdlib-proof-ledger.sh --emit-ledger` for the verified complete
v1 stream. Its sorted census records follow the configuration matrix as in
the original layout. The current owner is
`<kind>:<compiler-qualified declaration name>`. Unnamed entry-module members
belong to the single checked root. All observers run with repository-relative
paths. Graph IDs contain the compiler's rendered names. A specialization also
carries the exact generator, item and specialization key from
`AstGeneratedDeclMeta`. Source line and column are provenance, independent
of the owner key. A fallback span can be zero or identify the expansion site.

| Record | Fields after the record tag |
| --- | --- |
| `configuration` | configuration key, target, enabled user cfgs, profile |
| `source`, `predicate` | path for source rows, path/atom/disposition for predicate rows |
| `decl` | owner, declaration kind, defining path, line, column, checked declaration effect, generator, item, specialization key |
| `call`, `extern-link` | caller and resolved declaration owner, or extern owner and ABI link symbol |
| `operation`, `reaches-operation` | owner and a directly observed or transitively reachable `surface:<spelling>` |
| `scc` | owner and lexicographically first owner in its strongly connected component |
| `unsafe-declaration-path` | owner and `present` if it is or reaches an unsafe declaration |
| `unresolved-call`, `blocked-call-closure` | owner and unresolved site or transitive gap |
| `coverage`, `proof`, `evidence` | owner and `unreviewed`, or the corresponding reviewed shard fields |

The observer consumes final typechecker declaration and expression events.
Direct callees use the checker's call classifier and indexed symbol declaration.
Recognized constructors introduce no function edge. Unsupported call heads
produce a blocked site. Generated declarations retain their compiler provenance.
Dotted string helper imports resolve to the declaration owner, including
through a renamed import. A bare helper can have a checked primitive
signature and a declaration available to tail-call lowering. In that case
the graph records the checked operation and an `unresolved-call` naming the
candidate declaration. This blocks closure proofs for callers until the
lowered route is known. A private array or box AST operation can also arise
from public place syntax such as indexed assignment or dereference. The AST
alone cannot recover the source spelling at those sites.

The compiler's normalized expression-head and builtin dispatch functions
supply operation spellings. Unary negation and place replacement use the parser’s
`neg` and `replace!` identities. Operation observations include ordinary language
forms and have partial expression coverage. A declaration's unsafe effect and
an external symbol's ABI identity are separate facts.

The graph uses iterative forward and reverse walks with two reusable visit
arrays and a stack. Their intersection identifies each node's SCC. It emits
only direct declaration edges and the closure of observed operation IDs.
Limits are 4,096 nodes, 65,536 distinct input events, eight MiB of input per
table and 16 million charged graph work units. The gate reserves 2,048 MiB,
including the compiler-tool build. The local memory-bounded runner can
measure wall time and peak resident cgroup memory for the entire command.

## Authority join

`scripts/verify-stdlib-proof-ledger.sh --policy FILE` emits profile-keyed
direct and transitive observations with the public-language manifest's safety
value. Its `authority` rows copy the selected source records verbatim. The
adapter reads columns by name, joins on the exact surface ID, and emits
`missing-policy` for an unmapped observation. Consumers can select `unsafe`
for witnessed boundary reachability and retain `conditional` and `unassessed`
as separate outcomes. Source-call admission and compiler-private disposition
still depend on the authority's other columns.

Include `policy.snapshot.tsv` in the integration that first brings in
`tools/public-language-surface/policy.tsv`. Run `--regenerate` with both
trees present, inspect the profile-keyed direct, transitive, missing and
authority rows, then run `--verify`. Standalone verification works while
both inputs are absent. When either is present, verification requires both
and compares the complete projection byte for byte.

## Family shards

Add one TSV per family to `rows.d/` and `evidence.d/`. Copy the headers from
`schema.tsv` in the corresponding directory. Tabs and newlines are reserved.
A row belongs to one concrete owner across configurations. Use distinct
concrete owners for generated specializations. A class that disagrees with a
checked configuration fails. The current schema admits `safe-wrapper` and
`unsafe-public-api` claims for source nodes. Compiler-private classifications
require the separate admission proof from #7069.

For each generated owner with a family row, record its checked `decl` fields
`owner`, `generator`, `item` and `specialization` once in the family's
`identities.d/` TSV. Use the header from `identities.d/schema.tsv`.
This applies to both submitted and blocked rows, including partial evidence.
Source declarations need no identity entry. An owner may be absent from
some configurations. Every configuration in which it appears must agree
with the reviewed tuple, independently of expansion path and span.

Ordinary verification detects graph changes by comparing the ledger bytes.
Regeneration replaces those bytes, but first compares all observed identities
for reviewed owners with the family inputs. A change to any tuple field,
or a transition between source and generated, requires the family reviewer
to reassess the contract and evidence and update the identity entry. An owner
absent from the entire matrix fails the existing proof-owner check.

A `submitted` row needs preconditions, postconditions, at least one risk and
two resolving evidence IDs for each named risk. Unsafe public APIs also need
explicit caller obligations. Use `-` for an absent optional field. A
`blocked` row may have missing evidence or invariants and must cite a snapshot
issue. An unresolved call in the owner's closure blocks submission. The
`submitted` status describes evidence supplied by its reviewer. The verifier
checks the records and their references. Substantive correctness and complete
risk selection remain the family reviewer's responsibility.

Risk values are `memory-validity`, `lifetime-ownership`, `aliasing`,
`data-race-ordering`, `abi-callback`, `resource-state` and
`untrusted-input`. Each owner/risk pair occurs once. Evidence IDs support
these forms.

| ID form | Offline check |
| --- | --- |
| `inline\|stdlib/arena.tl\|arena-first-class-api\|linux-0` | Exactly one compiler-listed inline test at that path in that configuration |
| `fixture\|tests/safety/…\|exact line` or `fixture\|tests/integration/…\|exact line` | One exact source line identifies a parsed assertion site or a fixture listed in the corresponding test manifest |
| `gate\|scripts/…sh\|exact line` | One exact line identifies a shell assertion, check, comparison or failure command |

Positive and adversarial evidence for one owner/risk must identify different
tests or different assertion sites. An inline test retains its identity across
matrix variants. Two citations into one fixture must resolve to separate
checks. The fixture reader groups operands of a multiline assertion at its
start line and recognizes individual boolean conditions. A manifest-listed
negative compile test can also be identified by its diagnostic source line.
Comments, repeated exact lines and shell data such as here-documents cannot
identify assertion sites. An assertion identifies a location for human review.
The verifier does not execute the cited cases or decide whether they prove
the stated contract.

Use `JoNil-Botta/typelisp#N` for gap IDs. The explicit maintainer command
`scripts/verify-stdlib-proof-ledger.sh --refresh-gaps` collects the unique
required issues, checks each against GitHub and publishes the sorted snapshot
only after all are open. Remote issue state and timestamps never enter the
graph. The mechanics gap #7463 remains open for broader checked roots,
complete operation and indirect-call witnesses, policy integration, per-tool
allocation caps and family coverage. The initial ledger marks each owner
`unreviewed`. Family proof counts are independent of node counts.
