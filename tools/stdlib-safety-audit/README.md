# Checked stdlib proof ledger

Run `scripts/verify-stdlib-proof-ledger.sh` from a checkout with the published
stage0 installed, or set `TYPELISP_BIN` to a built compiler. Verification runs
offline. It builds the tools, checks every source census fragment and the
configuration matrix, compares the generated graph and proofs byte for byte,
and exercises synthetic drift cases. The observer reads checked facts without
running its input. Separate host fixtures execute the compile-profile, debug
frame-table and fresh-destination copy contracts. The ordered expansion
witness records checked syntax and preserves outstanding transformer-dispatch
gaps. [Runtime proof replay](runtime-proof-replay.md)

## Coverage

The `source` rows enumerate TypeLisp files under `stdlib/` outside its test
directories. Each file has one fragment under `census.d/` at the corresponding
stdlib-relative path, with `.tsv` appended. The verifier requires exactly that
file set and compares each fragment to the reader's LF records in byte sort
order. It accepts CRLF line endings in fragments on checkout. The reader
traverses ordinary and quoted forms to identify literal `cfg` predicates,
including the inactive arms. An unclassified atom fails with its spelling
and file. The compiler supplies the target aliases and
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

PR CI runs this gate only when a change selects it. The `ledger-freshness`
job of `.github/workflows/stdlib-proof-ledger-main.yml` runs it on every push to
main (`scripts/check-stdlib-proof-ledger-main.sh`). A merge that leaves the
ledger stale fails there, and the job lists the stale shards and rows.

PRs already green against a base before this gate was introduced may need
fragments for their added or changed modules when they pick up the new base.
A green result on the older base does not cover the new census. Include the
fragments and verify the combined tree before merging those changes.

The v2 ledger covers the final import closure of `roots.tl`.
It includes Arena, the runtime and FFI, profiling, I/O, filesystem and OS
helpers, and thread, synchronization and atomic APIs. Concrete imports
exercise the i64 thread handle, channel and mutex, i64 hashmap and hash,
core and full vectors, and a vector with cleanup-owning elements. The text
buffer imports instantiate both owned and borrowed builders. The JSON
record serializer import instantiates its seven serializer declarations, two
JSON aliases and the Json and JsonMember vector families. Every
`configuration` row represents an independent successful compiler check.
The cleanup vector uses the entry module's `LedgerToken`. With the imported
`fs_rooted.File` element, the observer stopped while rendering a structural
name in the generated cleanup body. That specialization remains unmeasured.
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

Configurations with identical complete fact sets share one profile. Each profile
gets its own graph before any union, so paths cannot cross mutually exclusive
configurations. Node IDs also join the profile's direct calls, SCCs, reachable
operations and proof records. A source row without a checked declaration has
no semantic coverage in this inventory.

The full verifier also runs the [production source coverage check](production-coverage.md).
It checks each census module through the eager source loader in bounded
programs for the default Linux and Windows configurations. It checks a
separate set of concrete generator invocations. These graphs have their own
per-source snapshots under `coverage.d/` and leave the v2 matrix and reviewed
family identities intact.

The replay on main `8017bad20` covers 177 production source files,
128 configurations and 32 distinct graphs. The original root observes 3,784
owners. The joined family shards record 116 submitted, 1,959 blocked and
1,709 unreviewed owners, with 5,915 owner/risk pairs and 358 reviewed generated
identities. The format, runtime and I/O deltas add 81 submissions to the 35
already on main.

| Reviewed scope | Submitted | Blocked | Unreviewed |
| --- | ---: | ---: | ---: |
| Runtime, FFI, profiling and core macros | 66 | 106 | 0 |
| Format, JSON, serialization and adjacent codecs | 27 | 416 | 214 |
| Nine I/O and OS issue modules | 4 | 567 | 466 |

See the [runtime review](runtime-proof-replay.md), [format review](format-serialization-audit.md),
and [I/O review](io-os-contract-review.md) for the applicable open obligations.
The [family evidence review](family-evidence-review.md) records the earlier
family join and its scope decisions.

## Portable records

The tracked census lives in `census.d/`. Each `source` row carries its path,
and each `predicate` row carries its path, atom and disposition.
`scripts/verify-stdlib-proof-ledger.sh --emit-ledger` verifies the fragments and
semantic snapshots, then emits a full v2 stream with the sorted census after
the configuration matrix and before the first shared graph section.

The LF-delimited index `ledger.tsv` holds the matrix, section headers, and
proof dispositions. A `shared` section holds the sorted intersection for its
target. A `profile` section holds the sorted remaining records for one
representative. The graph rows live under `ledger.d/`, one file per source
that declares their owner, at the census path with `.tsv` appended
(`roots.tsv` for the checked root). Within a file, each section's rows follow
its header from the index, in index order. Independent modules therefore
change disjoint files. To recover a section, concatenate its rows from every
file in C locale sort order. To recover a configuration, look up its profile
ID in the matrix and merge that profile with its shared section. Identical
configurations across targets can reference the same profile. The two
sections are disjoint. The verifier reconstructs each configuration,
validates the union, and checks the index and the exact file set and bytes
under `ledger.d/`. `--emit-ledger` writes the complete
`stdlib-proof-ledger-v2` stream with each section inline.
The current owner is
`<kind>:<compiler-qualified declaration name>`. Unnamed entry-module members
belong to the single checked root. All observers run with repository-relative
paths. Graph IDs contain the compiler's rendered names. A specialization also
carries the exact generator, item and specialization key from
`AstGeneratedDeclMeta`. Source line and column are provenance, independent
of the owner key. A fallback span can be zero or identify the expansion site.

| Record | Fields after the record tag |
| --- | --- |
| `configuration` | configuration key, target, enabled user cfgs, profile |
| `decl` | owner, declaration kind, defining path, line, column, checked declaration effect, generator, item, specialization key |
| `call`, `extern-link` | caller and resolved declaration owner, or extern owner and ABI link symbol |
| `operation`, `reaches-operation` | owner and a directly observed or transitively reachable `surface:<spelling>` |
| `scc` | owner and lexicographically first owner in its strongly connected component |
| `unsafe-declaration-path` | owner and `present` if it is or reaches an unsafe declaration |
| `unresolved-call`, `blocked-call-closure` | owner and `unknown#N`, the unresolved site's ordinal in the owner's check order, or transitive gap |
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

Per profile, the graph admits 6,144 nodes, 10,240 resolved call edges, 16,384
direct operation edges and 65,536 distinct input events. The existing per-table
input limit is eight MiB. An excess fails the run.

## Audit cost

Each of the six offline tools samples `stdlib.profile` before writing its
diagnostic. For each phase the driver reports invocation count, charged work,
allocated payload bytes, elapsed monotonic milliseconds and the largest
per-process work, allocation and live arena peak. The 96 GiB cumulative
allocation cap covers the production invocations, including cached fixture
parses (one per distinct fixture) and the repeated Linux observation.
A work charge checks the limit immediately. A byte excess rejects the
invocation before the driver accepts its output. Tool builds, evidence lookup,
host utilities and drift tests contribute to the separate 2,048 MiB whole-gate
memory budget. Allocation request counts are unavailable from the public
runtime hooks. Samples stay on stderr.

| Phase | One charged work unit | Work cap per process | Allocated MiB cap per process | CPU ms before / after |
| --- | --- | ---: | ---: | ---: |
| configs | Reader form visit, including predicate classification | 32,768 | 48 | 2.209 / 2.208 |
| anchors | Visit to a fixture form in the assertion-site walker | 4,096 | 32 | 1.264 / 1.257 |
| observe | Compiler semantic observer callback, including filtered events | 1,048,576 | 1,024 | 1,737 / 1,616 |
| graph | Traversal edge visit, root/node scan or emitted closure observation | 32,000,000 | 96 | 426.4 / 451.7 |
| verify | Outer-loop fact, contract, risk, pin or issue row visit, including repeat passes | 131,072 | 80 | 60.75 / 62.72 |
| policy | Column, authority record or graph fact visited by the join | 98,304 | 96 | 282.7 / 305.1 |

The graph cap follows the largest coverage graph. It allocated 24.6 MB on
main before HTTPS; once the `net.http` groups reach TLS, x509 and crypto
through `http_connector`, it allocates 55.8 MB on Linux and 76.6 MB on hosted
Windows CI. The 96 MiB cap leaves about 25% headroom over the Windows peak.

CPU figures are means from interleaved executions on one Linux CPU with
byte-identical outputs written to disk. Each variant parsed the 125 sources
and 124 fixtures twice. The other tools ran six times per variant on a
fixed `linux-3` input or the complete union for verify. These times describe
the calibration machine. Work units and byte counts drive the checks.

The replay on `f7dab78f5` allocated 88,431,789,080 bytes across audited processes.
The largest observed allocator live peak was 139,971,152 bytes. Linux
regeneration took 177 seconds under the 2 GiB whole-gate cap, with a
1,182,732,288-byte cgroup peak.

### Historical calibration fixtures

Reconstruct the profiles as described above, deduplicate owner and direct-edge
identities across profiles, and count SCC representatives within each graph.
The 128 configurations of the initial fixture (`171e20bb9`) yielded one graph
with 198 owners, 215 resolved edges, 173 direct operation edges and 198 SCCs.
One generator-specialization pair produced 16 owners. All owners appeared in
every configuration. This fixture had no family rows.

The reviewed V2 fixture (`b1f391f70`) yielded 32 distinct graphs with 3,324
owners, 4,769 resolved edges and 8,539 direct operation edges in the union.
A profile had 2,981–3,036 owners, 3,992–4,102 resolved edges and 2,972–3,027
SCCs. Twelve generators and 95 generator-specialization pairs produced 379
owners. Of 629 owners absent in some configuration, 310 were Linux-only and
288 Windows-only. Within-target flag changes affected 37 owners, including
some target-only owners. The complete fixture had 1,310 contracts and 3,842
risk rows. Per-profile edge caps allow 25% growth above the largest resolved
edge count and 36% above the largest operation edge count (7,528).

For the 124 distinct evidence fixtures in this V2 input, `anchors` performed
29,802 visits. One file reached 2,167 visits and 28,085,584 allocated bytes.
The new caps allow another 1,929 visits and 5,468,848 bytes of allocation
above those maxima. The boundary fixture visits exactly 4,096 forms, then
adds one integer expression to exercise rejection. The parse depth limit
and the checks that resolve opposing claims to distinct witnesses still apply.

On `b1f391f70`, the unmodified and instrumented `--policy` gates produced
the same 90,149,520 bytes as the reviewed projection. Both used the same
stage3 binary, four-CPU affinity set and synchronized start. Each ran 443
production audit processes (125 configs, 124 anchors, 129 observe, 32 graph,
one verify and 32 policy). Gate-process-tree user plus system CPU increased
from 292.797 to 296.920 s (+1.41%). Wall time on the shared host was
1,302.97 / 1,422.85 s. The memory-limited runner measured 1,131,225,088 /
1,118,121,984 cgroup peak bytes. The instrumented processes charged
76,242,892,488 cumulative allocated bytes; their maximum live arena peak
was 127,855,304 bytes. Build processes and the memory sampler are outside
the audit allocator counters. The sampler is outside the paired CPU totals.

The expanded I/O family shards add 183 contracts. The final four-import
change adds 245 owners, seven generated identity pins and 20 blocked
contracts. The complete input then has 1,513 contracts, 4,378 risk rows
and 126 distinct fixture paths. Parsing those paths charged 30,662 visits
and 3,499,915,960 cumulative bytes, with the same per-file maxima. Changes
to roots can also increase callback, closure and union-verification work
without increasing the number of fixture paths.

A diagnostic build measured the cost of the semantic observer itself on
`linux-3`. It used the same compiler check request, roots and runtime counters
with the observer installed or disabled. Four interleaved executions per
variant on one Linux CPU averaged 1.639 / 1.347 process CPU seconds.
Installing the observer delivered 423,891 callbacks and wrote 2,186,068 TSV
bytes. It added 9,206,088 allocated bytes and 256,512 bytes to peak live
arena usage. This comparison includes rendering and writing the observed
facts. The checked gate always uses the observer.

## Authority join

`scripts/verify-stdlib-proof-ledger.sh --policy FILE` emits profile-keyed
direct and transitive observations with the public-language manifest's safety
value. Its `authority` rows copy the selected source records verbatim. The
adapter reads columns by name, joins on the exact surface ID, and emits
`missing-policy` for an unmapped observation. Consumers can select `unsafe`
for witnessed boundary reachability and retain `conditional` and `unassessed`
as separate outcomes. Source-call admission and compiler-private disposition
still depend on the authority's other columns.

The checked files in `policy.d/` record the verbatim authorities used by
the projection, its original column order and the distinct unmatched IDs in
`authority.tsv`, and the profile commitments under `profiles.d/`. A profile's
full sorted, unique LF body includes every direct and transitive
owner-to-operation row, its reported safety or missing status, and all
referenced authority metadata. The body is split like a production coverage
group: a row belongs to the source file that declares its first ID, and the
authority rows stay together. `profiles.d/<source>.tsv`, at the source's
stdlib-relative path (`roots.tsv` for the root program), holds one
`profile<TAB>name<TAB>SHA-256` row for each profile with rows from that
source. `profiles.d/authority.d/<profile>.tsv` commits that profile's
authority rows.
A change to one module rewrites only its own shard, so changes to independent
modules do not edit the same commitment. The stream header `profile<TAB>id`
identifies the body and is outside the hashes.

The checked policy data totals 155,900 bytes. The archived per-target shared
rows and profile deltas total 9,721,492 bytes. The compact files retain the
authority text for review and bind each source's slice of each profile with a
digest.

Strict verification always compares fresh projections with the tracked
commitments. The authority diff shows changed metadata or unmatched IDs.
The shard diff identifies the affected sources and profiles, including
changes to owner associations that leave the authority rows intact. A
missing, extra or stale shard fails. Use `--policy` to inspect a full
projection from a checkout or to compare two versions of the policy. After
reviewing the full graph and authority changes, run `--regenerate` to replace
the commitments. It also removes the shards of deleted sources.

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

Use `JoNil/typelisp#N` for gap IDs; historical rows keep the former
`JoNil-Botta/typelisp#N` form. The explicit maintainer command
`scripts/verify-stdlib-proof-ledger.sh --refresh-gaps` collects the unique
required issues, checks each against GitHub and publishes the sorted snapshot
only after all are open. Remote issue state and timestamps never enter the
graph. The mechanics gap #7463 remains open for broader checked roots,
complete operation and indirect-call witnesses, unresolved policy IDs,
and family coverage. Owners without a family row
remain `unreviewed`. Family proof counts are independent of node counts.
