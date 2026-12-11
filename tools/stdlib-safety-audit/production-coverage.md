# Production source coverage

`scripts/verify-stdlib-proof-ledger.sh --verify` checks both the 128-configuration
v2 ledger and the supplemental production source graphs. Use
`--verify-coverage` for the supplemental check alone, `--regenerate-coverage`
to update its reviewed snapshots, or `--emit-coverage` to verify and write the
snapshot files and complete supplemental graphs to stdout. `--emit-ledger`
retains the v2 format consumed by the trusted-boundary report.

The supplemental check builds one batch plan for both targets from the sorted
recursive census. A path's stem ends at its first underscore or at the `.tl`
suffix, and the paths sharing a stem form a family. A family of five or more
paths gets its own batches, named after the family. Smaller families share
the batches named after the pair of letters (a-b, c-d and so on) that holds
their stdlib-relative initial. Each name is cut into batches of up to six
files in census order, so a group is named, for example,
`linux-family-crypto-2` or `windows-letters-st-0`. A new module can
only move files between the batches of its own name, and the other names
keep their members. Grouping related modules lets them share their eager
dependencies and stay within the observer's existing work cap. The observer
uses the compiler's canonical path-to-module mapping, disables lazy imports,
and checks each group with the compiler semantic observer. Both target
configurations use the compiler's built-in predicates and no additional cfg
flags. A file earns coverage through at least one non-generated declaration
event with that exact defining path
in a successful check. If neither target produces such an event, verification
fails with the file path. On a single target, a zero count records that the
check has no source-declaration observation there. The gate also exercises a
mutation that retains the file in the census and drops its declaration
observations.

Each program keeps its own direct edges, SCCs, reachable operation sets and
unresolved-call facts, and derives its own boundary-policy rows. Every graph
and policy row belongs to the file that declares its first checked ID. A
generated declaration belongs to the file whose import produced it in that
program. The policy's authority rows stay together. A row without a declaring
census file fails the check, and the gate exercises that rejection for a graph
row and a policy row. Its source file counts deduplicate declaration owners
across programs within each target.

The reviewed snapshot is the directory `coverage.d/`. Each census file has a
shard at its stdlib-relative path with `.tsv` appended, as in `census.d/`. The
shard holds one `group` row for each program whose graph contains rows that
belong to the file, then the file's `module` row, as the sorted shard orders
them. A `group` row records the
SHA-256 digests of the file's exact sorted graph rows and policy rows in
that program, with `-` when it has no policy rows. Each program has its own
`authority.d/<program>.tsv` with the digest of its authority rows: those rows
copy the metadata columns of `tools/public-language-surface/policy.tsv`, which
the per-file digests do not fix. `coverage-templates.tsv` holds
the template program's specializations and its own rows. `index.tsv` holds the
fixed header. Together the digests fix the bytes of every program's graph and
policy, and an edit to one module changes only the shards of files whose
own facts change. A caller's shard changes when the set of operations it can
reach changes. The verifier regenerates the whole directory and requires
exactly the same file set and bytes. A missing, extra or stale shard fails,
and the gate exercises each of those rejections. After a reviewed change,
run `--regenerate-coverage` and commit the changed shards. If two changes
conflict in a shard, regenerate after the merge instead of merging the rows. Generated declarations retain their compiler
generator, item and specialization metadata in the graph. The separate
template program demonstrates concrete `eq`, `hash`, `option`, `queue`,
`result`, `set`, `sort` and `vector` specializations. Ordinary source groups
also include generated declarations produced by stdlib imports and
declaration-emitting macros.
`ssh_key_login.login`, like `ssh_credentials.backend`, is observed only
through its stdlib instantiations.

In the replay on main `8017bad20`, the default checks of `roots.tl` observe
52 of 177 source files across both targets. The supplemental checks observe
all 177 on each target, including declarations
under Linux and Windows cfg arms and the public test helper `stdlib/test.tl`.
The counts reflect the available declarations under an explicit eager import.
For example, `net_windows_socket.tl` contributes 11 declarations on Linux and
39 on Windows. Some files, such as `fs_rooted_linux.tl`, select their native
platform in the caller's import. Both target type checks can observe those
declarations. Native availability and linkability still follow the production
import and build routes.

| Target | Baseline source declarations | Eager source declarations |
| --- | ---: | ---: |
| Linux | 3,030 | 7,583 |
| Windows | 3,032 | 7,854 |

These are observed source declarations, including type and macro declarations.
The eight concrete specializations are listed by compiler key in
`coverage.d/coverage-templates.tsv`. Each check uses the existing per-process observer, graph
and policy bounds. The baseline observes and the groups run in parallel
under `TYPELISP_PROOF_LEDGER_JOBS`, and their outputs merge in plan order.
Each group (a baseline observe, or one batch or the template program on one
target) has a 1,106 MiB allocation budget, checked in its worker. The budget
covers one observer at a process cap of up to 1 GiB, plus the graph and
policy processes. Their largest measured sum in one group is 65.4 MiB, and
25% headroom rounds it to 82 MiB. The largest measured group allocates
602 MiB in total. The merged cost log, and then the census coverage process,
must stay within a mean budget of 400 MiB per group times the group count.
The 82 groups, the 2 baselines included, allocate 26.34 GB locally, a mean
of 306 MiB, so the cap is 32.03 GiB. Without the baselines, the 80 groups
allocate 26.03 GB locally and 25.48 to 25.82 GB on hosted CI. A single combined import program exceeded
the observer's existing work cap on both targets.

## Remaining #7463 requirements

| Requirement | Remaining work |
| --- | --- |
| Configuration and import routes | The supplemental graphs run the two default target configurations. Extend them to all production cfg combinations. The v2 matrix still runs all 128 checks of its original root. Compare the observed eager graphs with the default lazy-demand route and account for declarations the latter omits. |
| Compiled code and provenance | The supplemental observer rejects a live prebuilt TLI catalog or embedded-source fallback. It runs with the source macro evaluator. Add compiler-owned facts for hydrated declarations, embedded TLCI expansion and materialized generated bodies, then check their identity and edge parity with source. Compiled macro and archive-only operations still need authoritative execution-route facts. |
| Exhaustive declarations and templates | Compare independent compiler-owned inventories of every active source declaration, declaration template and supported materialization to the observed graph. A macro declaration event reports its identity. Each tested specialization reports one concrete expansion, with other inputs and code-generation routes still open. Stable cross-route keys must distinguish source identity, generator identity, arguments, item identity and expansion provenance. The generated cleanup vector over `fs_rooted.File` remains blocked on the observer's structural-name path. |
| Boundary identity and call completeness | The policy join projects known authoritative IDs and preserves missing IDs as gaps. Add canonical IDs at the compiler's operation and effect sites, including lowered helpers, rather than deriving them from spelling. Unknown calls stay blocked. Complete the compiler's call-site identity and effect facts so precisely resolved calls and proven safe indirect calls can be distinguished from unknown sites. |
| Proof ownership and closure | The existing v2 family shards validate reviewed owner and specialization pins, evidence, and issue references. The supplemental graphs have no new family proof rows. Complete one disjoint proof disposition set for all applicable production owners and independently derive exact per-target availability, SCCs and primitive closures on every admitted route. |
| Drift mutations and gates | The v2 mutations cover checked edges, cfgs, generated identities, evidence and authority drift. Supplemental checks include module coverage drift. Full acceptance still needs cross-route identity and declaration reconciliation mutations, a complete boundary policy and required native Windows CI and full-suite verification. |

See [issue #7463](https://github.com/JoNil-Botta/typelisp/issues/7463).
