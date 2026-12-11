# Performance baselines

The checked tables in this directory, and the gates and scripts that own them:

| File | Owner |
| --- | --- |
| `benchmarks/<case>.tsv` | per-benchmark suite membership and exact C instruction baselines (`scripts/check-instruction-counts.sh`, `scripts/lib-benchmark.sh`) |
| `benchmarks/<case>.provenance.json` | per-benchmark C comparison provenance (`scripts/lib-c-provenance.sh`) |
| `insn-exec-declarations/pr-<N>.tsv` | PR N's declared TypeLisp instruction-count regression ceiling (`scripts/check-instruction-counts.sh`) |
| `compiler-scaling-budgets.tsv` | `linux-compiler-scaling-budgets` (`scripts/check-compiler-scaling.sh`) |
| `spmd-mode-insn-baseline.tsv`, `spmd-mode-support.tsv` | opt-in `scripts/measure-spmd-mode-instruction-counts.sh` |
| `codegen-cycle-report.md` | Same-host realistic-kernel, FP and AVX2 SPMD hardware measurements |
| `linker-benchmark-report.md` | Same-host Linux x86-64 static ELF linker benchmark baseline (`scripts/benchmark-linker.sh`) |
| `self-compile-declarations/pr-<N>.tsv` | PR N's acknowledged `self_compile` cost (`scripts/self-compile.sh check`) |
| `self-compile-ledger-resolutions.tsv`, `self-compile-ledger-checkpoint.tsv` | reviewed `self_compile` ledger resolutions and checkpoint (`scripts/self-compile.sh ledger`), when present |

Measured deltas belong in the PR that changes a row, not in this file.

## Instruction-count baselines

Per-benchmark files `perf/benchmarks/<case>.tsv` record suite membership
(`benchmark`, `optimization-opt2`, `instruction-main`, `instruction-heavy`,
`realistic-kernel`) and exact C reference counts (`benchmark/c-scalar/<case>`,
plus optional `benchmark/c/<case>` for heavy cases), paired with per-case C
provenance records in `perf/benchmarks/<case>.provenance.json`. Neither
manifest files nor provenance carry `benchmark/typelisp/*` or `self_compile/*`
rows.

TypeLisp `Ir` baselines are CI-owned: `.github/workflows/self-compile-reference.yml`
publishes the `insn-exec-reference` artifact on every push to `main` and checks
`HEAD` against `HEAD^1`. PR CI compares every `instruction-main` and
`instruction-heavy` TypeLisp benchmark against the tested merge's base parent
(`HEAD^1`):

- `head <= base` passes and auto-ratchets on merge;
- `head > base` (even `+1 Ir`) fails closed unless declared in
  `perf/insn-exec-declarations/pr-<N>.tsv` (`benchmark/typelisp/<case><TAB>+<max_delta_ir><TAB><reason>`),
  which is append-only per PR (a PR may only add its own `pr-<N>.tsv`).
- C rows (`benchmark/c-scalar/<case>`, optional `benchmark/c/<case>`) remain
  exact in both directions against `perf/benchmarks/<case>.tsv`.
- **Unbuildable-base ancestor fallback:** Both PR CI (`finalize-ci`) and
  post-merge `main-check` always try the immediate base/parent `B` first
  (hosted reference, then in-place fallback; API errors always fail closed
  immediately). Only when `B` has no valid hosted reference (`absent`, failed
  reference job, or invalid/unbound artifact — never an identity-incompatible
  valid hosted reference, which proves `B` is buildable) AND in-place fallback
  on `B` fails to build does the check walk first-parent history up to 5 commits
  (`TYPELISP_SELF_COMPILE_UNBUILDABLE_WALK_LIMIT`, default `5`) to the nearest
  buildable or referenceable ancestor `A` (never skipping an intermediate
  ancestor whose `Self-compile reference (Linux)` job published a valid hosted
  reference), applying the same `+0 Ir` / declaration gate to `M(head) - M(A)`
  (while keeping the declaration diff scoped to `B..head`). If no valid
  ancestor is found within the bound, a buildable commit fails fallback, or any
  API error occurs, the check fails closed.
- **Coalesced merges:** a merge whose push run was cancelled before `measure`
  started (a burst coalesces `measure` to the newest main commit) is measured
  once by the next run's `main-check` and checked against its own parent under
  its own declarations, exactly as its own run would have.

### Local comparison & refreshing C baselines

Compare TypeLisp counts locally by snapshotting a base checkout and checking a branch against it:

```sh
scripts/check-instruction-counts.sh --write-reference target/exp/base-ref.tsv
scripts/check-instruction-counts.sh --base-ref target/exp/base-ref.tsv
```

When a benchmark's `baseline.c` changes intentionally, refresh ONLY its C rows
and per-case provenance on Linux with the recorded tools described under
[C comparison provenance](#c-comparison-provenance):

```sh
scripts/check-instruction-counts.sh --update-c-baseline --benchmarks <case>
```

### `self_compile`

`self_compile/compile_cli_opt1` is the Cachegrind `Ir` of the bootstrap
fixpoint compiler compiling `src/main.tl` at opt1. Unlike the benchmark rows it
deliberately measures the full compiler process, and its absolute count depends
on the environment. On one host and checkout path it is bit-identical from run
to run, but the path alone changes it: a checkout path 52 characters longer
added about 10,000 Ir to a small compile, and a longer `-o` path a few hundred.
The compiler path (argv[0]) made no difference. So `self_compile` is not a row
of any committed baseline. Since #9307 it is gated main-relative.

**Measurement.** The required Linux gate `linux-self-compile-measurement` runs
`scripts/self-compile.sh measure`. It invokes the harness with its historical
command line, so its values compare directly with earlier hosted runs, and
writes a record: the value and its measurement identity. The identity is:

- the measured argv (from Cachegrind's `cmd:` line), cwd and environment;
- a hash of the measurement harness (`scripts/measure-instruction-counts.sh`
  and `scripts/lib-benchmark.sh`);
- the SHA-256 of the measured compiler, and the source commit stamped into it,
  which must be the measured commit;
- the environment reuse key: ImageOS, valgrind, `as`, `ld`, workspace path
  and architecture.

The image version, kernel and CPU model are recorded but are not part of the
key: Cachegrind counts guest user-space instructions of a static binary, and
hosted runners alternate kernels (`-aws`, `-azure`), so a kernel difference
reuses the reference instead of re-measuring it. A record published before the
kernel was recorded as `info.kernel` (it then carried `key.kernel`) stays
readable: a missing kernel is recorded as unknown and never blocks reuse.
For identity/build changes, the reference workflow's PR dry run also invokes
`scripts/verify-self-compile-stamp-invariance.sh`. It reuses the first bootstrap
and measurement, creates a local second commit of the same tree, then builds
and measures it at the same path with the same seed and harness. It requires
equal Ir, byte-identical ordinary/TLCH images, both bootstrap/provenance
fixpoints, and native compiler equality after replacing only the unique
40-byte commit field. Both commit objects, records and compilers are retained;
the synthetic record is experimental and never published as a main reference.
Measured Ir depends on the compiler's own path (sysroot discovery), so the
second bootstrap reuses the first one's work directory. The probe restores that
directory, shared image inputs and compiler/profile handoffs on every exit,
preserving original absence; its failure-injection self-test checks that
restoration without rebuilding a compiler.

Build-recipe scripts are not part of the harness hash: they shape the compiler
under test, so their effect is part of a PR's own cost. Locally the record is
`local`, and nothing local is gated or reused.

**Main reference.** `.github/workflows/self-compile-reference.yml` runs the
same gate on every push to main. It publishes the record as that commit's
reference (artifact `self-compile-reference`, kept 90 days).

**PR check.** After `ci-verify`, the Linux CI job runs
`scripts/self-compile.sh check`. It identifies the tested merge T, its first
parent B (the main it merges onto) and the PR head H. It then gates the PR's
own cost, `own = M(T) − M(B)`. The check passes if and only if
`|own × 10⁶ − d × M(B)| ≤ 4000 × M(B)`, computed in exact integers, where d is
the PR's honoured declaration in ppm, or 0. The PR window is
`TYPELISP_IR_SELF_COMPILE_TOLERANCE_PPM` (default 5000) less the class-M bound
(1000 ppm), leaving that bound as headroom to the ledger's unchanged 5000 ppm
landed window: an undeclared PR within it lands inside the landed window unless
main's cost moved between its base and its parent (a residual of about 40 ppm
per 1% of movement).

- M(B) is B's reference only when all of these hold:
  - the GitHub API shows a push-to-main run of the reviewed workflow, in this
    repository, for B;
  - that run's `Self-compile reference (Linux)` job succeeded in its latest
    executed attempt (a "re-run failed jobs" copy of a successful job counts as
    the attempt that ran it);
  - the record is the newest unexpired artifact of that name from the run (a
    re-run adds an artifact without removing the earlier attempt's) and names
    that run, attempt, commit and tree, and a compiler stamped with that commit;
  - its comparable identity (argv, cwd, env, harness hash and the environment
    reuse key) equals T's record. The compiler SHA-256 is recorded and bound to
    the commit; it is compared only between measurements of one commit.

  A pending reference is awaited for up to 30 minutes.
- Otherwise the job measures B in place. It sets T's `target/` aside and checks
  out B. It builds B's own fixpoint compiler with B's
  `ci-verify --gates bootstrap-fixpoint`, seeded from the newest permanent
  `stage0-<date>-r<run>` release built at or before B (never the mutable
  `stage0-latest`, which may have been rebuilt from a newer commit that cannot
  build B), measures it with T's harness at the same path, then restores T,
  also when the job is terminated. The rejected reference, if any, is kept
  alongside for comparison; built with the same `as` and `ld`, it must have
  measured the same compiler bytes.
- Nothing passes without a valid, comparable hosted base measurement. An API
  error fails closed immediately without walking. A missing or rejected
  reference, or a pending one that does not finish within the wait, leads to
  in-place measurement of `B`. Only when `B` has no valid hosted reference
  (`absent`, failed reference job, or invalid/unbound artifact — never an
  identity-incompatible valid hosted reference, which proves `B` is buildable)
  AND in-place fallback on `B` fails (an unbuildable `main` base), `check` and
  `ledger` walk first-parent history up to 5 commits
  (`TYPELISP_SELF_COMPILE_UNBUILDABLE_WALK_LIMIT`, default `5`) to the nearest
  buildable or referenceable ancestor `A` (never skipping an intermediate
  ancestor whose `Self-compile reference (Linux)` job published a valid hosted
  reference), validate `M(A)` against `A`'s commit, tree, hosted authority and
  comparability with `M(T)`/`M(c)`, and apply the same gate window to
  `M(T) - M(A)` / `M(c) - M(A)` (declarations stay diffed on `B..T`). In
  `ledger`, when `C` must be re-measured on a different runner identity, the
  walk runs only after `C`'s re-measurement succeeds on that runner and `P` is
  what failed. The entry records `git_parent` (`p`) and `effective_parent`
  (`A`), and the cumulative account walk telescopes directly from `c` to `A`'s
  verified account (and later attribution/reproduction repairs honor verified
  `effective_parent` and `merge_base`) so `Σstep` remains exact and the next
  merge (`c+1`) resumes normal 1-step accounting. If no valid ancestor is found
  within the bound, a buildable commit fails fallback, or any API error occurs,
  the job fails closed.
- The job summary and the `self-compile-measurement` artifact record T, B, H,
  both values, the source of M(B), the own cost in Ir and ppm, and the status.

**Declarations.** A PR whose own cost is beyond ±4000 ppm acknowledges it in
`perf/self-compile-declarations/pr-<N>.tsv`, where N is its PR number. The file
is one line:
`self_compile/compile_cli_opt1<TAB><finite signed decimal ppm><TAB><reason>`.

- It is honoured only for PR N, and only while B lacks the file. The PR may edit
  its own new declaration before merge.
- A PR fails if it adds another PR's declaration, or modifies, deletes or
  renames one already in B. A malformed declaration fails.
- A declaration only records acknowledgement. It never justifies a regression
  or waives review.

#### Reporting replaces the ratchet

There is no pin to commit. Every PR record cites the CI own cost from the job
summary: Ir, ppm, and the source of M(B). Reviewers assess it.

- Only `|own| ≤ 1000` Ir, with unchanged compiler, stdlib and workload inputs,
  may be called runner variation.
- A positive cost above +5000 ppm, declared or measured, is non-routine:
  reviewers assess its source.
- An improvement beyond −5000 ppm must have its source explained, with no work
  skipped.

#### The ledger

The `Self-compile ledger` job (`scripts/self-compile.sh ledger`) accounts for
every merge c with parent p. It uses three quantities, each subtraction taken
over values of one measurement identity:

- `step = M(c) − M(p)`;
- the merged PR's `own = M(T) − M(B)`, as its CI reported it (its own T and B
  records, in its own identity). This is the `own` the account sums;
- `A = step − own'`, where `own'` is the comparable own cost: the reported one
  when the PR's identity matches the pair's, otherwise the reproduced one
  (`own_reproduced`) measured in the pair's identity.

So, in a complete account, Σstep − Σown − ΣA is the sum of the reproduction differences
`own_reproduced − own`, which the account reports as
`sum.reproduction_delta` (0 when nothing was reproduced).

Incomparable values are never subtracted:

- When p's reference is not comparable with c's, the ledger job measures p on
  its own runner, and c as well when c's record is not comparable there.
- When the merged PR's T and B were measured in another identity, the job
  reproduces them on its runner in one identity with the pair. B is measured in
  place. T is the landed commit when the trees are equal; otherwise it is
  rebuilt with `git merge-tree` from B and the PR head and checked against the
  recorded tested tree. The original report is kept alongside.
- A mismatch that cannot be reproduced fails as a comparability failure.

Each merge is then checked as follows:

- **Class S** (the landed tree is the tested tree):
  - R = M(c) − M(T) in one identity (`r_method direct`); after a reproduction,
    R = `own_reproduced − own` (`r_method paired-delta`), two deltas of the same
    T and B trees each taken within one identity. Warn above 1,000 Ir; fail
    above 10,000 Ir.
  - T (the tested merge) and c (its squash) are different commits of one tree.
    The commit is recorded in a named static provenance field; content-derived
    labels and the compressed embedded stdlib image use source-tree identity.
    Their compilers differ only in that field, and equal trees perform equal
    measured work. Two measurements of one commit must have byte-identical
    compilers. The existing residual bounds remain the reproduction check.
  - A is recorded too. When B and p have the same tree it has the same bounds;
    otherwise it is assessed as class M.
- **Class M** (the landed tree or base differs from the tested composition):
  - R = A, recorded with the B..p merges.
  - Warn above 10,000 Ir; fail when `|R| × 10⁶ > 1000 × M(p)`.
- **Landed gate window**, on every merge: fail when
  `|step × 10⁶ − d × M(p)| > 5000 × M(p)`.
- **Missing PR record:** fails, whatever the numbers.

The merged PR is the one GitHub lists for c (`commits/c/pulls`) that merged
into main with merge commit c. GitHub can lose that association, as it did for
c418b1041 (#9611) during an incident. When it lists none, the ledger scans
closed PRs into main, newest-updated first, for that merge commit. A PR is
never last updated before it merged, so the scan stops at the first PR updated
over a day before c's commit time, or at the end of the listing. It covers at
most 10 pages of 100. The PR must be the only match, and its record gets the
same binding checks (PR, head, run, attempt, repository). A scan that hits
its page limit first is an attribution failure; a listing error is an
infrastructure failure.

The ledger's `outcome.tsv` names the result for the merge-pause rules, with
`complete` and the account state. The outcomes are `ok`, `warning`, `pending`,
`numerical-failure`, `comparability-failure`, `provenance-failure`,
`attribution-failure`, `continuity-failure`, `measurement-failure` and
`infrastructure-failure`.

M(c) is the record of the ledger's own run's `Self-compile reference (Linux)`
job, which must have succeeded. The ledger job runs after it, but GitHub's jobs
listing can lag its completion for a few seconds (#9620). So while that listing
does not yet show the job completed with a conclusion, the ledger re-lists it
at the poll interval for up to 120 seconds; each wait is at least 1 second and
at most the time left. A listed non-success, or no
conclusion by then, is a provenance failure that names the last listed status;
a listing error is an infrastructure failure.

The account is the anchor plus one compact line per merge since it, carrying
step, the reported own, `own_reproduced`, A, R, the identity and the outcome.
Each run re-folds its `summary.tsv` from those lines, including every
subthreshold value:

- Σstep, Σown (reported), ΣA and the summed reproduction differences;
- the class S and class M residuals;
- warnings, failures and merges;
- identity segments;
- merges without a measured step or without attribution. Missing values are
  never summed as zero, and either makes the totals incomplete.

Each ledger run carries the account forward from its parent's run, so the
account outlives the 90-day artifact retention as long as main merges at least
once in that period; otherwise the checkpoint below restores it. The uploaded ledger holds only
these compact records. Every unresolved failure stays listed.

- Only a reviewed row in `perf/self-compile-ledger-resolutions.tsv`
  (`commit<TAB>outcome<TAB>reference`) resolves a failure. It is refused for a
  merge whose step was never measured or whose attribution is missing.
- A missing measurement is repaired by re-running that merge's ledger job: a
  later run replaces the entry with the repaired one and re-folds every total.
- A missing attribution is repaired by the next ledger run. A re-run of that
  merge's own ledger would run that merge's older scripts. For an entry whose
  step was measured but whose PR was not found, each later ledger run looks up
  the PR again. It then recomputes the entry from the pair records that
  merge's ledger run uploaded, and the commit, parent and trees from git. The
  step must come out unchanged. The rules are the same; the repair step never
  measures, so when the PR's identity differs from the pair's the entry stays
  unattributed.
- An unreproduced `comparability-failure` whose step was measured and whose PR
  records were uploaded is repaired by a later ledger run when the runner's
  identity matches the uploaded landed record: it reuses a comparable uploaded
  reproduced base or measures the PR's base and tested merge (seeding a rebuilt
  synthetic merge from its pushed base parent) and recomputes the entry with
  unchanged step.
- If the artifact chain is lost, a reviewed
  `perf/self-compile-ledger-checkpoint.tsv` (a copy of an account) restores
  continuity.
- A merge whose newest push run was cancelled before its `measure` job started
  is coalesced: `measure` coalesces to the newest main commit, so a merge burst
  cancels the pending runs it supersedes and no run measures those merges. The
  next measured merge's entry steps from the nearest measured first-parent
  ancestor (`effective_parent`, with `git_parent` and the `coalesced` merges)
  and subtracts the coalesced merges' PR-reported own costs with its own, so
  the landed window and A bound the residual of the whole span with the same
  tolerances. A coalesced merge without a PR record fails the entry as
  attribution until a later run re-attributes it; one whose PR was measured in
  another identity has its own reported but not subtracted, and fails the entry
  as comparability with step and own recorded, so a reviewed resolution can
  clear it. Only the step's own parent is ever measured (when its reference is
  missing or incomparable), never a coalesced merge.
  An entry uploaded before this, whose parent was coalesced, is rebuilt that way
  from its uploaded landed record and its ancestor's reference. Any other merge
  without an entry (its run failed or was skipped) is never measured beyond the
  one-gap backfill.
- An `infrastructure-failure` entry measured nothing; each later ledger run
  retries it from the references of the merge and its parent (never measuring)
  until it is rebuilt.
- Records produced before the repository moved to JoNil/typelisp name
  `JoNil-Botta/typelisp`; PR attribution and reference provenance accept that
  one old slug as this repository, and no other.
- The anchor is the merge that introduced the reference workflow. Its parent is
  measured on the ledger runner.
- The ledger can backfill one first-parent gap after a recorded account when
  GitHub confirms zero push-to-main reference runs for that commit. It reuses
  the child's verified parent measurement when available and applies the usual
  PR attribution, declaration, and numerical checks before carrying the account
  forward. API errors, additional gaps, and missing evidence block backfill.

#### Local same-host deltas

Repeated runs on one host are stable, so a local reviewer can measure a
compiler change as a same-host delta. A local absolute value must never be
compared with a hosted one:

```sh
# Run on the base tree.
scripts/measure-instruction-counts.sh \
  --self-compile-only --opt-level 1 --runs 1 \
  --output target/instruction-count-base

# Run the same command on the branch tree, changing only --output.
scripts/measure-instruction-counts.sh \
  --self-compile-only --opt-level 1 --runs 1 \
  --output target/instruction-count-branch
```

Compare the `self_compile/compile_cli_opt1` rows in the two `summary.tsv` files.
`scripts/self-compile.sh measure --compiler <stage2>` writes the same record as
CI, marked `local`. The `self_compile` optimizer level is selected by
`--opt-level` (default 1) and recorded in the row name.

### What the checker measures

Unless `TYPELISP_IR_CHECK_COMPILER` names a prebuilt compiler (CI passes its
bootstrap stage2), the checker builds a fresh full CLI stage1 and stage2 under
its work directory and measures benchmarks with that fixed stage2 compiler.
Measured paths reach the counts (a C benchmark's input path, the self-compile
`-o` path), so CI's benchmark gate and the `self_compile` gate both keep their
historical paths under `target/instruction-count-check` and never run at once
(the `instruction-count` gate lock).
Benchmark binaries are built at **opt-level 2**, so the TypeLisp-vs-C rows are
a release-vs-release comparison (TypeLisp opt2 against `clang -O2`); override
with `TYPELISP_IR_BENCH_OPT_LEVEL`. A selected benchmark case must contain both
`bench.tl` and `baseline.c`.

TypeLisp deliberately does not auto-vectorize ordinary loops. Explicit SPMD
(`foreach`, `spmd-reduce`, and `spmd-scan`) is the data-parallel model.
Accordingly, every TypeLisp row (`benchmark/typelisp/<name>`) must carry its
scalar-fair counterpart `benchmark/c-scalar/<name>`, built with
`clang -O2 -fno-vectorize -fno-slp-vectorize`, and `check-instruction-counts.sh`
enforces that pairing. The measurement also runs `benchmark/c/<name>` with
ordinary `clang -O2` auto-vectorization, making the auto-vectorizer gap visible;
`ratios.tsv` reports both `typelisp_over_clang_scalar_x` and
`typelisp_over_clang_auto_x`. A baseline opts into gating the auto-vectorized
row by carrying `benchmark/c/<name>` rows: the default baseline gates only the
TypeLisp and scalar-fair rows, while the heavy baseline keeps them. Every measured run must also reproduce exact stdout, stderr, and exit status across
TypeLisp, auto-vectorized C, and scalar-fair C.

`scripts/measure-instruction-counts.sh --c-fma` adds an opt-in, informational
`benchmark/c-fma/<name>` leg built with
`clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast` (contracting FMA even
when `baseline.c` sets `#pragma STDC FP_CONTRACT OFF`). It checks exit-status
and stderr parity with TypeLisp (allowing FP-rounding stdout differences vs
TypeLisp while enforcing exact self-parity across `c-fma`'s own Cachegrind and
native `--cycles` runs), reports `c-fma` in `summary.tsv`, `ratios.tsv`
(`clang_fma_ir`, `typelisp_over_clang_fma_x`), and `--cycles` tables, stays out
of `c-provenance.json`, and is never enabled by CI or
`check-instruction-counts.sh`.

C baselines are compiled with `benchmarks/cachegrind-region.c` and run with
Cachegrind instrumentation off until the C `main` boundary. This excludes
dynamic-loader and PIE startup while retaining the benchmark, libc work reached
by the benchmark, and process-exit path. The C harness requires a Cachegrind
version and development header that provide
`CACHEGRIND_START_INSTRUMENTATION`. Its self-test compiles binaries with
different constructor workloads and requires identical nonzero measured-region
counts across both workloads and a repeated invocation; it fails with an
explicit unsupported-environment diagnostic if the request is unavailable:

```sh
scripts/measure-instruction-counts.sh --self-test
```

A clang, libc, or Valgrind change that alters instructions executed from `main`
onward is still a real, reviewable C comparison change; only pre-`main` loader
startup is excluded.

### Hardware cycles and workload geomeans

`scripts/check-instruction-counts.sh --cycles` adds native hardware samples to
the usual exact Ir check. Both measurement scripts also accept `--cycles`
directly and take `--cycle-runs N` to set the native sample count (default
five). They run the same executables and arguments under `perf stat` collecting
six whole-process user-mode events (`cycles:u`, `instructions:u`, `branches:u`,
`branch-misses:u`, `L1-dcache-load-misses:u`, `L1-icache-load-misses:u`),
including startup. Every counter must report 100% scheduled coverage with zero
multiplexing (`> 0` for `cycles:u`/`instructions:u`, `>= 0` for branch/miss
counts). On hosts with fewer than six free PMCs (such as 5 free PMCs when
`nmi_watchdog=1`), the harness probes 6-in-1 first and falls back to
un-multiplexed split groups (`5+1`, `3+3`, `2+2+2`, or `1x6`), keeping
`cycles:u` and `instructions:u` together whenever at least two PMCs are free,
and records `events` and `counter_groups` in `cycle-metadata.tsv`. Each sample
run must match the Cachegrind run's observable output and exit status. See the
[checked-in cycle report](codegen-cycle-report.md) for the commands, host
details and results.

The main measurement prints TypeLisp/Clang Ir geomeans for the
`realistic-kernel` cases listed in the benchmark manifest, with the pair
count and separate scalar and auto-vectorized C references (plus `c-fma` when
`--c-fma` is enabled). It prints the corresponding median-cycle geomeans with
`--cycles`. The group covers the compiler kernels, routing, graph, physics,
bytecode, CRC and sorting workloads. The FP probes and microbenchmarks retain
per-pair ratios. The SPMD mode matrix reports its own geomeans, including all
eight AVX2 pairs on a full AVX2 run. A filtered run aggregates the selected
pairs. The cycle reports keep their leading cycle columns and append per-counter
samples (`cycle-runs.tsv`), per-counter medians, `ipc`
(`median_instructions / median_cycles`), and `branch_miss_pct`
(`cycle-summary.tsv`), `ipc_delta` (`tl - ref`), signed `branch_misses_delta`,
`l1d_misses_delta`, `l1i_misses_delta`, and miss ratios (`n/a` when the
reference count is 0) (`cycle-ratios.tsv`), plus matching geomean/delta
aggregates (`cycle-geomeans.tsv`) and host metadata (`cycle-metadata.tsv`).
Hardware counters are host-dependent and informational. Required CI gates the
exact Ir rows.

### C comparison provenance

Each benchmark measurement writes `measure/c-provenance.json` under the
checker's output directory (`c-provenance.json` for direct measurements).
Schema 1 records the resolved compiler path, full version, executable SHA-256
and target; Valgrind and linker identities; libc version and each executable's
resolved libc path/hash; architecture, OS release, cwd and runner image/kernel
information. Each `benchmark/c/…` and `benchmark/c-scalar/…` row retains its
count, exact build/run argv, binary, C source and optimization-metadata hashes,
and hashes of file arguments such as the compiler-derived input corpus. The
instrumentation wrapper hash, Cachegrind options and clean runtime environment
are recorded too. `absent` marks an optional optimization-metadata file that
does not exist. `unknown` explicitly means unavailable; it is never a match
proving comparability. `complete:false` records an interrupted/failed run and
cannot be used as a producer record. Exact output/status checks still run
before a record becomes complete.
Disposable output directories must remain inside the checkout's `target/`;
the scripts validate that boundary before clearing a previous output.

The required CI lane that runs the Linux instruction-count gates
(`scripts/ci-gates.d/*.tsv`; today `CI lane linux-2`) uploads
`c-comparison-provenance-<lane>-r<run>-a<attempt>` on success or failure, with
both suites' records, summaries, checked rows and numerical diffs. Its
recorded repository, workflow, run ID, attempt, job and commit identify the
producer. The artifact is retained for 90 days. No host environment variable
is passed to the measured process: its environment remains `env -i LC_ALL=C`.

`<baseline>.provenance.json` describes the producer of the checked C rows.
The initial schema-1 sidecars explicitly mark historical provenance unknown;
they make no claim about which tools produced the existing values. To
establish provenance, run the complete required CI for an identified
commit, retaining that lane's `c-comparison-provenance-<lane>-r<run>-a<attempt>`
artifact and successful gate logs. Verify that **every checked C row in each suite matches exactly** and
that output parity and required case coverage passed. Copy that suite's
complete measured record into its sidecar in a reviewed, record-only PR;
include the run/attempt, job and direct artifact URL in that PR. Preserve all
baseline counts. Do not promote a subset, a failed run, or this host's metadata
as historical identity. A later TypeLisp-only row refresh needs no C metadata
refresh; a deliberate C count/source/tool change needs new authoritative
evidence and review. The sidecar's per-row counts bind its claimed producer
to the corresponding C pins; an old record never explains a different pin.

On a numerical mismatch the checker still exits nonzero in either direction.
For each affected C row it distinguishes unknown/unavailable provenance,
different recorded toolchain/commands/workload, and the same recorded identity
(which needs investigation). The record is evidence, not proof that it captures
every possible host influence. A TypeLisp row keeps its own exact failure.
Malformed records fail validation; missing historical records are diagnosed as
unknown. Neither absence nor incompatibility skips C rows, substitutes a mode,
changes tolerances, or authorizes a baseline update. The scalar/auto modes
remain separate, and the TypeLisp <=1.01x C target is unchanged.

The five added pairs and revised `borrowed_disjoint_store` were pinned in a
local Ubuntu 24.04 reproduction with Ubuntu Clang 18.1.3 (1ubuntu1), glibc
2.39, Valgrind 3.22.0, and GNU ld 2.42. The executable hashes for Clang,
Valgrind and ld and the libc hash match the existing hosted sidecar. That
sidecar still describes its original hosted run. Newly added rows have no
hosted producer there, and the old borrowed row is bound to its previous
count. Use a successful hosted artifact for a subsequent producer refresh.

To reproduce a hosted comparison locally, use a disposable VM or container
matching the record's OS/architecture, and install its exact Clang, libc,
linker and Valgrind versions **inside that environment**. Restore the named
source commit and input hashes, mount the checkout at the recorded cwd, and
use the gate's historical output paths and recorded argv. Verify executable
hashes as well as version labels; runner image/package revisions can differ
under the same version. Invoke `scripts/check-instruction-counts.sh` there
(and the heavy command above). Alternatively put an isolated tool prefix first
in PATH when libc and the other recorded inputs already match. Replacing host
tools globally or changing shared Git configuration is unnecessary. A passing
local reproduction does not replace required hosted CI.

### Suite membership

Per-benchmark manifests under `perf/benchmarks/<case>.tsv` assign positive
membership to the Linux generic `benchmark` suite, the `optimization-opt2`
optimizer-corpus suite, and the `instruction-main` and `instruction-heavy`
suites. Every `realistic-kernel` report case also belongs to `instruction-main`. `scripts/lib-benchmark.sh`
enforces that no `instruction-heavy` case is also in `benchmark`: its measured
execution already supplies output parity. An `instruction-main` case may also
be in `benchmark` or `optimization-opt2`, because each suite checks something
the others do not. `benchmark` correctness builds TypeLisp at the default
level (opt1). The opt2 corpus refuses compiler stderr and links through its
own assembler path. The instruction gate checks opt2 parity across TypeLisp,
auto and scalar C and pins the counts. The eleven original kernels are in all
the suites they were in before they were gated. Local `--cases` and `--filter`
selections are independent of CI membership.

## Compiler scaling budgets

`perf/compiler-scaling-budgets.tsv` is checked by the required Linux gate
`scripts/check-compiler-scaling.sh`. The fixed-input instruction counts above
cannot see a compiler cost that is acceptable at today's sizes and quadratic in
the size of one function, struct or module; this gate measures growth directly.

`tools/compiler-scaling` generates a deterministic program for a dimension and
a size. One dimension varies one property and a size only changes how many
units there are, never what a unit does:

| dimension | varies | each unit |
| --- | --- | --- |
| `decls` | declaration count | one small function, all reachable from `main` through eight-way callers |
| `cfg` | size of one function and its CFG | one two-armed branch on a running value, then a mask |
| `fields` | width of one struct | one `i64` field, initialized once and read once |
| `expansions` | macro expansions within one module | one `decls` function, defined by its own `: Decls` macro invocation inside one generated module |

Every program checks itself: the generator evaluates the same arithmetic while
it emits the source, and `main` returns 42 only if the compiled program
reproduces that value. The gate builds and runs every program before it
measures anything, so a miscompiled or substituted input is a failure, not a
data point.

For each budget row the gate measures the compiler under Cachegrind at three
sizes `S < M < L` and derives two numbers in which the compiler's fixed
start-up cost cancels:

- **marginal**: `(Ir(L) - Ir(M)) / (L - M)`, instructions per added unit;
- **growth**: that marginal cost divided by `(Ir(M) - Ir(S)) / (M - S)`. It is
  1.0 for a linear cost and, with sizes in ratio 1:2:4, 2.0 for a quadratic one.

Because both are differences of counts on one binary, the host's environment
and paths do not reach them, so a local run reproduces the CI values. A row
fails when the marginal cost moves more than 10% or the growth more than 0.10
from its checked value, **in either direction**, matching the instruction-count
baselines: an improvement is accepted by committing the refreshed row.

A regression always fails. An improvement is attributed **main-relative**, so
only the change that moves a counter has to refresh its row:

- Every push to main measures main itself: the `Self-compile reference (Linux)`
  job of `.github/workflows/self-compile-reference.yml` runs
  `check-compiler-scaling.sh --write-reference` on the compiler it already
  bootstrapped and uploads the `compiler-scaling-reference` artifact
  (`dimension phase S M L Ir(S) Ir(M) Ir(L)` under a `# commit <sha>` line).
- A pull_request run looks for the nearest such reference on the first-parent
  chain from the tested merge's base (up to 20 measured commits; a newer
  commit's reference may still be pending, and a coalesced run never publishes
  one) and prints `main reference: <sha>` or `main reference: none (<reason>)`.
  For each improved number of a row, the improvement is *inherited* when
  main's reference row, at the same sizes, is itself beyond the band and the
  PR's value is within the same tolerance of main's. An inherited row passes
  with a notice. Any other improvement fails as `IMPROVEMENT (refresh the
  row)` when the reference is main's measurement of the tested base itself, in
  local runs, and when the lookup failed (API errors). Against an older
  reference, or none, main may have moved since, so the improvement is not
  attributed to the PR: it passes with a notice. A number
  main measures beyond the band is also held to main from above: rising more
  than the tolerance above main's value fails as `REGRESSION against main`,
  so a stale row cannot absorb a regression.
- The ratchet holds on main: the workflow's `Compiler scaling ratchet` job runs
  `--main-check` on main's own record and fails while any row is outside its
  band, a stale improvement included, until a PR refreshes the row. It also
  fails when main published no record (a failed scaling measurement is
  reported by the measure job but never fails it), so the self_compile and
  insn-exec references never depend on compiler scaling.

```sh
scripts/check-compiler-scaling.sh target/bootstrap-fixpoint/stage3
scripts/check-compiler-scaling.sh --update-budgets target/bootstrap-fixpoint/stage3
```

`--update-budgets` rewrites only the two measured columns. Review the diff: a
changed number needs its measured cause in the PR, and a baseline refresh never
justifies a regression. A row whose growth is not linear names the issue that
owns the defect in its `owner` column; the PR that fixes the defect refreshes
the row, which turns the fix into a permanent regression check. New dimensions
and phases are new rows; do not widen the tolerances to admit a slower
compiler. The complete gate builds the generator, validates 15 programs and
runs 30 Cachegrind measurements.

This is the compiler-scaling half of #7773. It does not replace the
self-compile row or the memory checks: it bounds how cost grows, not how large
it is on the compiler's own sources.

## SPMD scalar/AVX2 mode matrix

`scripts/measure-spmd-mode-instruction-counts.sh` is the opt-in deterministic
mode comparison for the eight SPMD benchmarks. It builds TypeLisp explicitly at
`--opt-level 2 --backend-mode scalar|avx2`; scalar rows are paired with
`clang -O2 -fno-vectorize -fno-slp-vectorize`, while AVX2 rows are paired with
auto-vectorized `clang -O2 -mavx2 -mno-avx512f`. Thus each
benchmark/mode/implementation row lives in the same checked
`perf/spmd-mode-insn-baseline.tsv` table: scalar measures like-for-like codegen,
and AVX2 measures the explicit TypeLisp SPMD backend against clang's
auto-vectorized end-state target. Every measured pair must return the same exit
status. The checked support contract is `perf/spmd-mode-support.tsv`; an
unsupported TypeLisp row must fail with its exact recorded lowering diagnostic
and is emitted as `unsupported`, never as a missing or zero count.

Run the full local matrix from Linux or WSL and compare it with the committed
`perf/spmd-mode-insn-baseline.tsv`:

```sh
TYPELISP_BIN=target/stage0/typelisp \
  scripts/measure-spmd-mode-instruction-counts.sh \
  --runs 1 --check-baseline
```

Use `--cases spmd_shuffle --modes scalar,avx2` for a focused run and
`--update-baseline` only for an intentional full-matrix refresh. Output under
`target/spmd-mode-instruction-counts/` includes compiler/tool/flag metadata,
raw runs, stable summaries, per-benchmark TypeLisp/clang ratios, and per-mode
geomeans. Fast mutation coverage for mode selection, C flags, unsupported
rows, missing/unstable counts, ratios, and geomeans is available cross-platform:

```sh
scripts/measure-spmd-mode-instruction-counts.sh --self-test
```

AVX-512 is never run under cachegrind because Valgrind 3.22 raises SIGILL and
records only startup instructions, so AVX-512 has no instruction-count
baseline.

The opt-in ISPC comparison corpus (`scripts/measure-ispc-spmd.sh`) is
report-only and is not mixed into these tables; see
[`benchmarks/ispc/README.md`](../benchmarks/ispc/README.md).

## Optimizer pass-firing census

`scripts/measure-pass-firing.sh <compiler>` compiles the benchmarks, examples,
integration and inline tests, the `tools/` programs and `src/main.tl` at
`--opt-level 2` and counts, per optimizer pass slot and program, the functions
the slot changed (`firing.tsv`); `summary.tsv` marks slots that change code only
in benchmark programs. The script header describes its exact (IR dump diff) and
counts (trace-only) methods and their limits.

## Compile-profile optimizer escape capture

Use the compile-profile verifier to build a profile-enabled CLI, then capture an
optimized self-compile stderr log:

```sh
scripts/verify-compile-profile.sh
target/compile-profile-verify/<host>/typelisp-profile compile src/main.tl \
  -o target/compile-profile-verify/<host>/self-profile.s \
  --target <target> \
  --cfg <host-cfg> \
  --stdlib-root stdlib \
  --stdlib-root src \
  --opt-level 1 \
  2> target/compile-profile-verify/<host>/self-profile.stderr
grep -E 'compile-profile\|optimize\.functions\||compile-profile-detail\|optimize\.escape\.' \
  target/compile-profile-verify/<host>/self-profile.stderr
```

Use the same target and cfgs that match the host being measured. The escape rows
are `compile-profile-detail|optimize.escape.<phase>|elapsed_ms|opt_level|function`
with phases `body`, `dce_escape`, `compact`, `clone`, and `restore`.

## CI timing artifacts

Pull-request CI uploads one `ci-timing-Linux` and one `ci-timing-Windows`
artifact per run (`target/ci-timing/<host>.tsv`, written by `ci-verify.sh` when
`TYPELISP_CI_TIMING=1`). Each host's required-check aggregator merges them
from its two CI lanes (`scripts/README.md`, CI lanes): each gate's rows come
from the lane that owns it, and the complete-verification row is the slowest
lane's verification time. Each lane also uploads its own rows as
`ci-timing-<lane>-r<run>-a<attempt>`. They record every gate's wall time and
finer rows such as the four build-invariance selfhost compiles
(`opt1-built:selfhost_main_opt1`, `opt2-built:selfhost_main_opt2`, ...). They
are evidence for performance work; CI applies no wall-clock budget to them.
Linux also retains build-invariance's authoritative corpus, both producers'
case/entry/alias plans, pool queue and chunk metrics in the
`backend-memory-linux-1-r<run>-a<attempt>` artifact of the lane that runs
build-invariance. Its `provenance.txt` identifies the source,
compiler binaries, common invocation flags and worker count. Those are the
same plans the local gate validates and executes; there is no artifact cache
in the comparison gate.

Exact instruction counts guard performance instead. Use
`scripts/benchmark-compile-cli.sh` for phase-level local investigation of a
compile-time change, and `scripts/benchmark-compile-vs-clang.sh` for the
compile-lane reference: it builds the benchmark pairs with the compiler at
opt1/opt2 and clang at `-O0`/`-O2`, then reports the geomean TypeLisp/clang
wall-time and peak-RSS ratios from `target/compile-vs-clang/results.tsv`. Where
Linux perf can count `instructions:u`, it also runs one extra build per leg
under `perf stat -x, -e instructions:u`, appends the exact counts as the
`tl_opt1_insns`, `clang_O0_insns`, `tl_opt2_insns` and `clang_O2_insns`
columns, and reports their geomeans in the headline. `--no-perf` (or a host
without a usable counter) leaves those columns `n/a`.
`scripts/benchmark-size-vs-clang.sh` is the size-lane reference: it builds the
same pairs with the compiler at `--opt-level s` by default (`--opt-level LEVEL`
accepts `0`, `1`, `2` or `s`) and clang at `-Os`/`-O2`, reads `.text`, user
`.text`, `.rodata` and `.data` from the unstripped binaries, strips them, and
reports the geomean, sum and worst-five TypeLisp/clang ratios for the stripped
bytes and each section from `target/size-vs-clang/results.tsv`.

## Linker benchmark harness

`scripts/benchmark-linker.sh` benchmarks TypeLisp's internal Linux x86-64 static
ELF linker (`typelisp-static-elf-v1`, driven by `tools/linker-bench/driver.tl`)
against installed host linkers (`ld.bfd`, `ld.lld` single- and multi-threaded,
`ld.gold` single- and multi-threaded) across deterministic synthetic ELF64
workloads (`tools/linker-bench/gen.tl`) and real hydrated compiler objects plus
`libstdlib.a`. See [`tools/linker-bench/README.md`](../tools/linker-bench/README.md)
for workload shapes and output schemas, and the
[checked-in linker benchmark report](linker-benchmark-report.md) for the
recorded same-host baseline and ranked bottleneck audit.

Key measurement invariants:

- **Physical disk required:** refuses `tmpfs`/`ramfs` `--out` directories by
  default (`--allow-tmpfs` to override explicitly).
- **Fresh output per run:** removes the linked binary before every warmup,
  timed, and `perf` invocation so VFS overwrite behavior cannot skew linkers
  and `typelisp-static-elf-v1`'s `O_CREAT|O_EXCL` publication contract holds.
- **Explicit cache mode and interleaving:** defaults to `--cache-mode warm`
  with interleaved round-robin warmup and timed rounds (`--cache-mode cold-drop`
  fails closed without `/proc/sys/vm/drop_caches` permission).
- **Un-multiplexed hardware counters:** `--perf` runs a separate six-event
  `perf stat` pass via `scripts/lib-benchmark-cycles.sh` (never nested with GNU
  `time`), requiring full counter scheduling coverage with zero multiplexing.
- **Mandatory execution parity:** every linked executable is executed outside
  the timer and checked byte-for-byte against expected stdout, empty stderr,
  and expected exit status.
- **Honest debug and build-id accounting:** compares `typelisp-static-elf-v1`
  against `-S` host linkers on `synth_debug_large` (`strip-debug`), records
  unstripped `full-dwarf` and `stage0_debug_hydrated` (`tl_backtrace_map_data`)
  as `unsupported` rather than omitting them, and isolates GNU build-id hashing
  overhead with `--build-id-sensitivity` and per-phase timing with
  `--phase-profile`.

```sh
# Fast CI smoke test (exercised by stage2-linker-benchmark-smoke)
scripts/benchmark-linker.sh --self-test

# Full local benchmark run against a bootstrapped compiler
scripts/benchmark-linker.sh --workloads all --perf --phase-profile \
  --build-id-sensitivity --out target/exp/linker-bench \
  target/bootstrap-fixpoint/stage3
```
