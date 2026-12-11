# Repository scripts

The `scripts/` directory contains CI entry points, focused verification gates,
bootstrap helpers, benchmarks, and optional local diagnostics. A filename
prefix alone does not determine whether a script is required by CI.

## What is a CI gate?

The workflow files are authoritative:

- `.github/workflows/ci.yml` runs each host's gates in two CI lane jobs
  (`scripts/ci-gates.d/*.tsv`, [CI lanes](#ci-lanes)): every lane runs
  `ci-verify.sh --gates` with the gates it owns, and one lane per host also
  runs `check-implementation-languages.sh` and `check-gitignore.sh`. The lane
  that runs `linux-self-compile-measurement` then runs `self-compile.sh check`,
  which gates the PR's own `self_compile` cost against main (`perf/README.md`).
  The last lane of each host to finish proves every gate passed in its owning
  lane, uploads the `ci-timing-<host>` artifact and posts the host's required
  check under its existing name.
- `.github/workflows/self-compile-reference.yml` runs on every push to main:
  `ci-verify.sh --gates linux-self-compile-measurement` publishes the commit's
  `self_compile` reference, and `self-compile.sh ledger` accounts for the merge.
- `.github/workflows/bootstrap-stage0.yml` runs the stage0 fetch/build/smoke
  and bootstrap-fixpoint scripts.
- `.github/workflows/docs-pages.yml` runs after a successful
  `Bootstrap Stage0`, downloads that exact run's Linux artifact, checks out the
  same main commit, and runs `verify-doc-site.sh`. Manual dispatch names a
  successful bootstrap run ID, so it uses the same exact source/compiler pair.

`ci-verify.sh` is the full pull-request development gate. It bootstraps a
branch compiler and runs every gate of `scripts/ci-gates.d/*.tsv`: the source hygiene,
deterministic codegen, compiler/profile, public-tool, integration, stdlib,
documentation, SPMD, benchmark, and instruction-count gates. A helper such as
`measure-instruction-counts.sh` can therefore be CI-critical even though its
own header calls it a measurement harness: `check-instruction-counts.sh` owns
the policy and invokes that helper.

When changing a script, check both direct workflow references and transitive
references from the gate entry points:

```sh
rg -n 'scripts/[^ ]+\.(sh|ps1)' .github/workflows scripts/ci-gates.d scripts/ci-verify.sh
rg -n 'scripts/<script-name>' .
```

A required gate is a fragment file `scripts/ci-gates.d/<id>.tsv`; `ci-verify.sh` rejects a gate whose
command names a missing script or `gate_*` function. Optional local tools
should use a `benchmark-`, `measure-`, or `analyze-` name.

## Linux instruction-count packages

The shared `.github/actions/linux-instruction-count-tools` action installs
valgrind and libc6-dbg in required Linux CI and the self-compile reference
measurement. The ledger first runs `self-compile.sh ledger --prepare` to
validate its reference and PR records. Only a required fallback or reproduction
runs the shared action, before `self-compile.sh ledger` probes the installed
runner identity or measures anything. The prepared inputs stay in this job's
workspace, bound to its commit, run and attempt; they are never a package cache.
Record-only ledgers skip package resolution, restore, transfer and installation.
On Ubuntu noble, libc6-dbg is a hard dependency of valgrind;
`--no-install-recommends` excludes gdb, not libc6-dbg. Windows is unchanged.

`ci-linux-tools.sh` resolves exact versions against the runner's apt indexes.
Its cache key hashes the distro release, dpkg architecture, runner OS,
ImageOS, ImageVersion, both package versions and their SHA-256 hashes. There
are no partial restore keys. Only the two archives are cached: the package
plan, hashes and installed state are recreated on each runner. Restored files
must match the apt-index SHA-256 hashes before entering fresh private staging.
The pinned `apt-get --download-only` install authenticates the plan against
apt's trusted indexes before a separate `--no-download` install; neither
unauthenticated packages nor insecure repositories are permitted. Both
installed versions must equal the resolution, and are logged.

A missing, corrupt or mismatched archive uses the normal trusted apt download.
A failed acquisition refreshes authenticated indexes and resolves again in
fresh staging; failure of that attempt or installation fails the job. A new
version or runner image gets a new key. Cache restore/save errors cannot skip
installation. A corrupt immutable entry can be removed with GitHub's cache
administration, or invalidated by changing the action's key schema version;
until then each use falls back safely.

The existing push-to-main self-compile measurement job populates the
default-branch cache immediately after a successful package installation,
before its measurement begins. The ledger and new PRs can restore that
main-scoped entry; PR-scoped entries alone cannot serve another PR's first
run. Every main push refreshes an absent version/image key, and ordinary cache
eviction needs no special recovery. Initial cross-PR reach is verified after
this population path lands, before closing #9305.

Each invocation uploads `linux-instruction-tools-<job>` (CI lanes append
`-<lane>-r<run>-a<attempt>`) with package identities,
source URIs, trusted-index hashes, cache result and `timing.tsv`. Resolution,
index refresh when needed, cache verification, apt package acquisition and
installation have separate rows. Acquisition includes apt planning; apt's
`Fetched` line reports transfer time itself. Restore/save wall timers also
include intervening Actions step startup, so they conservatively measure cache
overhead. GitHub job timestamps supply total step time, queue time, execution
critical path and runner-minutes; these must be reported separately.

## AVX-512 test execution

CI downloads Intel SDE 10.13.1 from Intel's distribution page through
`fetch-sde.sh`. Its Linux and Windows archives have pinned SHA-256 digests;
cache hits are verified again and extracted afresh with all license notices.
The maintainer approved Intel's Simplified Software License for this CI use
in #8664. See [Intel's download and license page](https://www.intel.com/content/www/us/en/download/684897/intel-software-development-emulator.html).

`lib-simd-execution.sh` keeps the native CPUID/OS probe unchanged. The codegen,
SPMD comparison, package-call and cross-mode differential harnesses select
native execution when available, or SDE's Sapphire Rapids (`-spr`) model for AVX-512. Compiler
builds and performance measurements stay native. Existing cases, optimization
levels, exit statuses, stderr assertions and negative paths remain required.
Each AVX-512 execution has a route receipt; each execution harness reports
native, emulated and skipped totals. Cross-mode checks validate the producing
SPMD receipt. With `CI=true`, missing both routes is an error. Local runs may
still report unavailable execution explicitly. CLI transcript `if-isa` checks
and runtime-dispatch selection continue to test the actual native host,
including the CLI's unsupported-host diagnostics.

On native AVX-512 hosts, the four `stage2-sde-fallback-*` gates (#9460)
execute the SPMD, lane/broadcast, package and cross-mode suites under SDE: the
same four commands with `TYPELISP_AVX512_EXECUTION=sde`, each under its own
8192 MiB cap and `target/sde-fallback-<suite>.memory` report. Each gate needs
the ordinary gate(s) of its suite, so it overwrites their native observations
only after they were consumed. Because the forced policy moves only AVX-512
executions, each gate sets `TYPELISP_SIMD_MODE_FILTER=avx512`: the suite builds
and runs only the AVX-512 cases, while every other mode's compile and run is
left to the ordinary gate it would repeat unchanged. The forced SPMD gate
writes `target/spmd-simd-verify-sde` with those AVX-512 observations, takes its
scalar reference from the ordinary run's root, and the forced cross-mode gate
reads native observations from that same ordinary root, so it runs beside the
ordinary cross-mode gate without disturbing the native observations that gate
consumes; the package gate holds `spmd-package`; the forced cross-mode gate
also needs the forced SPMD gate because it validates that gate's SDE
receipts. Hosts without native support already use SDE in the canonical gates;
there each gate passes as not applicable only after proving that the ordinary
route for AVX-512 is SDE, and a failed ISA detection fails it. Thus both
operating systems exercise the fallback on every required run, while native
dispatch and execution coverage is retained. A local run without
`TYPELISP_SDE_BIN` reports each forced-SDE suite as unavailable, as the other
harnesses report unavailable execution; `CI=true` requires them.

To validate the emulator route even on an AVX-512 host, run the existing corpus:

```sh
export TYPELISP_SDE_BIN=$(sh scripts/fetch-sde.sh)
TYPELISP_AVX512_EXECUTION=sde scripts/verify-spmd-simd.sh
```

`TYPELISP_AVX512_EXECUTION=sde` requires SDE even when native execution is
available; its consumer is this forced-emulation validation. Omit it for the
normal native-first route. Fetching SDE downloads software under Intel's
license, so local users should review that license before running the fetcher.

## Core development loop

`analyze-stage0-size.sh BINARY` decodes the version-3 payload frames directly
from the linked binary. It requires exact equality with the source
declarations: the embedded-stdlib manifests plus all top-level
`include-str-lzss` declarations in the production `src/*.tl` modules. The
inventory is conservative: a declaration in an unlinked module fails the
count rather than being silently excluded. A token walk recognizes whitespace,
comments, strings and character delimiters; escaped or multiline input paths
fail explicitly. `--compiler-sources "file ..."`
can specify a known source set for a different compiler, together with
`--embedded-stdlib "file ..."`. The report lists declaration categories and
input paths; its aggregate LZSS byte totals include every counted stream,
including the executable-template catalog. Catalog-envelope accounting and the
existing stdlib file buckets remain separate.

Use the source checkout that built the binary. An older binary with a
different declaration set (such as the 8d29 seed, whose catalog was not
compressed) fails with an explicit expected/found count diagnostic against
current sources. A binary built by an older compiler carries the earlier
framing, and the analyzer rejects it with the same expected/found diagnostic. `verify-stage0-lzss-scanner.sh` derives its fixtures from the compiler it
runs, and covers malformed and truncated frames, catalog envelopes, and
declaration/count/path failures. The required size gate
runs these fixtures and the analyzer on the already bootstrapped compiler on
Linux and Windows, without building another compiler. Payload/publication
changes also trigger the Bootstrap Stage0 build, smoke and fixpoint jobs on
the exact PR head; only a push to main can publish releases.

| Purpose | Entry point |
| --- | --- |
| Fetch the published seed | `fetch-stage0.sh` / `fetch-stage0.ps1` |
| Build a successor compiler | `build-stage0.sh` |
| Prove self-host and same-commit TLCI handoff convergence | `check-bootstrap-fixpoint.sh` (`TYPELISP_BOOTSTRAP_PHASE=compiler`, then `parity`) |
| Run the complete local CI suite | `ci-verify.sh`; `ci-affected.sh` selects the local minimum, and its `--self-test` map audit is the Linux gate `ci-affected-selector-self-test` |
| Check TypeLisp formatting and lint | `check-tl-format.sh`, `verify-format-large-crlf.sh`, `check-tl-lint.sh` |
| Check compiler-source coverage | `verify-selfhost-compile-manifest.sh`, `verify-inline-tests.sh` |
| Check ownership semantics | `verify-safety-corpus.sh` (located source diagnostics and runtime twins), `verify-ownership-model.sh` (independent finite model and typed-core comparisons at opt0/1/2), `verify-arena-sanitizer-selfhost.sh` (the compiler's check, opt1 self-compile and a batch of inline-test sessions under an arena-sanitizer build, Linux) |
| Check the shared IR dependency boundary | `verify-core-ir-dependencies.sh` (canonical resolved closure, explicit module policy, source and fact-stream fixtures; bounded on both hosts) |
| Check process-tree memory limiting | `verify-linux-memory-limit.sh` (covers `lib-linux-memory-limit.sh`), `verify-windows-memory-limit.ps1` (covers `run-bounded-process.ps1`) |
| Check structural migration invariants | `check-zero-cons.sh` (`--fixtures` in CI; `--full` for the production backlog), `check-compiler-state-schema.sh` (packed compiler state stays behind its schema's typed accessors), `check-shared-view-count.sh` (the `*-shared-view` call count may only fall, compared against the git base commit via merge-base, or `HEAD`/`HEAD^1` when on the base branch; it also reports, without gating, the count weighted by the call sites of the function or macro that holds each view, with thin wrappers transparent so a copy weighs the same inside an accessor or at its call sites) |
| Compare diagnostics between two compilers | `compare-check-diagnostics.sh` (runs `check` with a base and a head compiler on every `tests/**/*.tl` and diffs the reports; a refactor that must keep diagnostics and their spans reports zero differing files) |
| Check public CLI behavior | `verify-public-tools.sh` (`cli-transcripts-1` to `cli-transcripts-3` and `corpora`, one gate per part; the transcript parts are the `tests/cli/public-*.cases` transcripts in three balanced groups), `verify-selfhost-cli-build-run.sh`, `check-stage1-wrapper.sh` (CLI transcripts in `tests/cli/`, run by `verify-codegen-cases.sh`) |
| Check application workflows | `verify-app-corpus.sh` (the projects and scenario manifest in `tests/apps/`; see `tests/apps/README.md`) |
| Check TLCI containers and package catalogs | `verify-tlci-corpus.sh`, `verify-tlci-native-route-stress.sh`, `verify-stdlib-tlci-identity-differential.sh` (all embedded identities; called by compile-profile), `verify-embedded-stdlib-tlci-resources.sh`, `verify-package-metadata-tlci.sh`, `verify-package-native-tlci.sh`, `verify-package-surface-tlci.sh` |
| Check native behavior | `verify-integration.sh` (the native manifest corpus, one gate per `--shard` row; `integration_shards` in the script), `verify-native-link-linux.sh` (`tests/codegen/native-link.cases`), `verify-addr-taken-matrix.sh` (`tests/addr-taken-matrix/` at opt0/1/2 against each program's declared exit, Linux), `verify-native-link-windows.sh`, `verify-win64-seh-unwind.sh` (Windows unwind rows and a virtual unwind through framed prologues, `tests/fixtures/win64-seh/`), `verify-fs-rooted-linux.sh`, `verify-process-runtime-linux.sh` |
| Check codegen shape and parity | `verify-cross-mode-differential.sh` (budgeted cross-gate semantic/ABI witnesses), `verify-codegen-cases.sh` (table-driven compile/run/asm-shape cases and CLI transcripts in `tests/codegen/` and `tests/cli/`), `check-codegen-target-parity.sh`, `check-backend-target-asm-parity.sh` |
| Check SPMD behavior | `verify-spmd-simd.sh`, `verify-spmd-runtime-dispatch.sh`, `verify-spmd-package-calls.sh`, `verify-codegen-cases.sh tests/spmd/gang-width.cases` |
| Check ISPC corpus contracts | `verify-codegen-cases.sh tests/codegen/ispc.cases` (one gate per case) |
| Check docs and stdlib | `verify-doc-site.sh`, `verify-doc-tests.sh`, `verify-stdlib.sh` (owns `check-stdlib-concat-lint.sh`), `verify-stdlib-selfhost.sh`, `verify-stdlib-docs.sh` |
| Check handwritten x86-64 template ownership | `check-x64-executable-template-registry.sh` pins every runtime/startup composition gate, all target-owned opaque byte helpers, structured contribution boundaries, and Windows data-only unwind relations. |
| Check performance policy | `check-instruction-counts.sh` (exact benchmark rows), `self-compile.sh` (`self_compile` measurement, the main-relative PR check, the reference record and the ledger; logic in `lib-self-compile.sh`, fixtures in `self-compile-self-test.sh`), `check-compiler-scaling.sh` (compiler cost growth per input dimension against `perf/compiler-scaling-budgets.tsv`), `check-opt2-cli-regression.sh`, `check-build-invariance.sh`, `check-tlci-native-route-size.sh`, `check-stage0-size.sh` (the stage0 size ratchet against `stage0-size-policy.tsv`), `bench.sh`, `run-optimization-benchmarks.sh` |

`scripts/ci-gates.d/<id>.tsv` holds the unified gate table: one file per gate
(filename stem matching `id`), loaded and validated by `scripts/lib-ci-gates.sh`
in Kahn topological order `(priority desc, id asc)`, with its stable `id`,
`priority`, `hosts` (`all`, `linux` or `windows`), `label` (the display and
ci-timing name), `needs`, `compiler`, `memory`, `locks`, `command`,
`linux_lane`, `windows_lane`, `input_classes`, and `input_reason`.
`ci-verify.sh` runs the rows for its host in scheduled order (under `--jobs`, the
order in which ready gates start) and starts no gate after the first failure.
List either host without a compiler or side effects, optionally narrowed to a
dependency-closed selection:

```sh
sh scripts/ci-verify.sh --list-gates linux
sh scripts/ci-verify.sh --list-gates windows
sh scripts/ci-verify.sh --list-gates linux --gates stage2-deterministic-assembly
```

The listing has `id`, `hosts`, `label`, `needs`, `memory` and `locks` columns,
and checks the whole table first: the header, field count, unique IDs, hosts,
compiler kinds, needs, memory, locks, and that every command's `scripts/` files
and `gate_*` functions exist.

`--gates ID[,ID...]` runs a dependency-closed subset of the same table: the
named gates of this host plus every gate their `needs` reach, in table order.
It is the local reproduction command for one gate:

```sh
sh scripts/ci-verify.sh --gates stage2-deterministic-assembly
```

That example runs `bootstrap-fixpoint`, `stage2-selfhost-compile-manifest` and
then the named gate. Empty, unknown, duplicate and other-host IDs fail before
any gate starts. The seed is resolved only when the closure contains
`bootstrap-compiler`. Unless the closure is the whole host inventory, the run
ends with `CI verification partial: ...`: it records no verification-complete
timing row and never prints the success message.

`needs` is `-` or a comma-separated list of earlier gates whose outputs the
gate uses (a compiler, an assembly reference, a work directory). `id@linux` /
`id@windows` limits an edge to one host. A need must name an earlier gate that
runs wherever the consumer does, so table order is a topological order.

`compiler` is the `TYPELISP_BIN` the command sees: `stage2` for the converged
bootstrap compiler, `profile` for the compile-profile CLI that
`stage2-compile-profile-verifier` publishes, and `-` for a path under
`target/ci-verify-unproduced/` that cannot exist, so a gate that uses a
compiler without naming one fails instead of resolving the fetched seed. A
produced compiler whose gate did not run is such a path too, so its consumers
fail. `command` is shell text evaluated from the checkout root; it may use
`$ROOT`, `$STAGE1_BIN` and `$STAGE2_BIN`. A gate whose setup or handoff does
not fit one line is a `gate_*` function in `ci-verify.sh`. A new gate is one
row, plus a function only when it needs one.

`ci-host-tools.tsv` lists the host tools gates run beyond the build toolchain.
Each row names the `tool`, the `hosts` and `gates` that use it, a `check` (shell
text that succeeds when the tool is usable), and an `install` hint. Before
the first gate starts and before fetching the seed, `ci-verify.sh` runs the
checks of every selected gate and fails with each missing tool, its gates and
its hint, so a host without GNU `time` fails at once instead of after the
bootstrap and every gate before the two RSS guards. A missing tool never skips
a gate. A gate that starts running a new host tool adds its ID to that tool's
row. The listing validates this table too: its header, five fields, hosts, and
that each gate exists and runs on every host of its row.

Producers hand required outputs to later gates through plain path files under
`target/` (the bootstrap compilers, build-invariance's opt1 reference
assembly, the compile-profile CLI). A gate receives an output only from a
producer among its own `needs`; any other names a path that cannot exist, so a
gate that uses an output without needing its producer fails in every run
order. A `stage2` gate must need `bootstrap-compiler` and a `profile` gate
`stage2-compile-profile-verifier`. Consumers check that what they reuse exists
and fail otherwise.

Source lint can reuse build-invariance's compared opt2-built `src_core.tli`
when its receipt matches the host, compiler, sources, and bundle bytes.
Lint emits its own interface when the receipt is absent or mismatched.

`--jobs N --memory-mib MIB` runs up to N gates at once, each in its own
subshell, through the bounded pool of `lib-bounded-pool.sh`. A gate starts
once every gate it needs passed, while no running gate holds one of its
`locks`, and while the `memory` of the running gates plus its own fits MIB;
among the gates that may start, the earliest in the table starts first. Each
gate's output is kept in `target/ci-verify-pool/logs/` and printed whole when
it finishes; timing rows are merged in table order. After the first failure
the running gates finish and no further gate starts, and the run lists every
failed, unfinished and not-started gate. `--jobs 1` (the default) runs and
streams the table in order. Hosted CI runs the complete inventory in one job
per host with `--jobs 4 --memory-mib 14336`.

`memory` is the MiB a gate reserves while it runs: its measured process-tree
peak on Linux with about a quarter of headroom, rounded up to 256 MiB. The pool
admits by these reservations but does not enforce them; pools inside a gate
still run every chunk under its own enforced cap, and the reservation covers
those caps' measured use, not their sum. The peak is the largest sum of
resident memory over every process whose working directory or executable lies
in the checkout, sampled while the gate runs alone under `--jobs 1`; that
includes the transient services of its bounded jobs. A gate whose peak grows
past its reservation needs a new measured value in the same change.

`locks` is `-` or a comma-separated list of shared checkout paths the gate
writes, or reads while another gate may write them. Gates that share a lock
never run at once:

| Lock | Shared path |
| --- | --- |
| `build-stamp` | `target/build-stage0/git-hash.txt` and `tree-hash.txt`, which compile with `compiler-build-identity` includes (the bootstrap parity recompile among them) and root package builds rewrite (the CLI smoke poisons them on purpose) |
| `embedded-image` | `target/embedded-stdlib-tlci/`, which compiles with `embedded-stdlib-tlci` include (the bootstrap parity recompile among them) and the image and resource gates rebuild in place |
| `embedded-payload` | `target/embedded-stdlib-payload-verify/`, which the payload gate and the stdlib gate (through `verify-embedded-stdlib-payload.sh`) both reset |
| `instruction-count` | `target/instruction-count-check/`, where the benchmark instruction-count gate (which resets it) and the `self_compile` gate both measure at their historical paths, because measured paths reach the counts |
| `root-release` | `target/release/`, the root package release build's output |
| `spmd-package` | `tests/spmd/package_callable/target/` and `tests/spmd/package_consumer/target/` |

A gate whose work files are private to it needs no lock. When one script
serves several gates, each mode keeps its own work directory where it can:
`verify-codegen-cases.sh --only`, `run-optimization-benchmarks.sh
--tl-opt-level`, the `verify-integration.sh`, `check-tl-format.sh` and
`verify-cross-mode-differential.sh` self-tests, and the integration corpus's
`--shard` rows (see below). That matters beyond collisions:
the cross-mode differential reuses artifacts the integration corpus leaves in
`target/integration-verify/<host>/`, so no other gate may reset that
directory. A generated input that several gates write whole through a
temporary file and `mv` is safe to share.

The public tool surface is such a family. `verify-public-tools.sh` takes one
part per gate: the `cli-transcripts-*` groups and `corpora` (package artifact
freshness, the LSP and REPL corpora, and the `SPEC.md` metadata examples in
series). The transcript groups list their case files instead of globbing
them, and every part checks that the three groups still cover each
`tests/cli/public-*.cases` file exactly once, so a new transcript file fails
the gate until it joins a group. No lock is needed: `verify-codegen-cases.sh`
keeps a work directory per case file, and `corpora` still runs the
`run-corpus.sh` modes in series as one gate.

The native integration corpus is one gate per shard of `integration_shards` in
`verify-integration.sh`: a shard is a list of the manifest's batch groups, and
it compiles, stages and runs only those rows in a work root of its own. Shards
run as separate gates so the scheduler gives each its own pool, and the table
refuses a group that two shards own or none does, so a new batch group cannot
fall out of CI. The `default` shard keeps the historical
`target/integration-verify/<host>/` path, because the cross-mode differential
reads the cases and the host fixture corpora publish there, and it runs every
host-level check that needs those default-level binaries (the fixture corpora
and the Windows queued/one-shot runner differential); the other shards stage
under `target/integration-verify/<host><shard suffix>/`. Every shard validates
the whole host manifest, and lists its heaviest group first so the batch pool's
longest chunk starts on an idle worker.

`verify-cross-mode-differential.sh` and its manifest are described under
[Cross-mode differential corpus](../docs/testing-and-bootstrap.md#cross-mode-differential-corpus).

Linux memory limits (`lib-linux-memory-limit.sh`, used directly by the focused
inline profile-summary and large CRLF formatter probes) need a usable
user-systemd manager that delegates cgroup v2 memory, with systemd 254 or newer
(`DelegateSubgroup=`, `--expand-environment=`). It provides a hard `memory.max`
over the complete process tree with swap disabled. A host without one fails
closed; there is no unbounded or RSS-polling fallback, and nothing uses
`RLIMIT_AS` or treats virtual reservations as resident memory.

Nested calls stay inside every enclosing cap. A top-level call is a transient
service with memory delegated to it. Its command runs in the leaf
`workload/tlmem-run`, and the `workload` node carries the requested
`memory.max`, no swap and `memory.oom.group=1`. A library or wrapper call made
from a `tlmem-run` leaf starts no unit of its own, because the user manager
would place that unit beside the outer one, outside its cap. It creates a node
`tlmem-<pid>-<n>` beside the caller's leaf with its own limits, runs its
command there as an ordinary child, and kills and removes the node afterwards.
The kernel charges every nested call, concurrent ones included, to every
enclosing workload node. Inner limits still apply, and the outer cap bounds
their aggregate. Each node's `memory.peak` is a measured peak of its whole
subtree. An outer OOM, timeout or unit stop also ends the nested work. Units
use `OOMPolicy=continue`, since systemd would count an inner node's OOM kill
against the outer unit; `memory.oom.group` keeps an OOM at a workload node's
own limit fatal to that whole node. Nesting is decided from the caller's own
`/proc/self/cgroup`. The inherited `TYPELISP_LINUX_MEMORY_LIMIT_NODE` only
detects a lost hierarchy: a caller that has it but has left its `tlmem-run`
leaf fails closed, as does a workload node that cannot give a nested node
memory limits. The Windows Job Object backend nests natively: a job created
inside a bounded job stays under that job's limits.

`run-memory-bounded.sh` gives gates one fail-closed interface to that Linux
backend and the Windows Job Object wrapper. On Linux the sampled route's
delegated unit, or nested node, contains a sampler leaf and the workload node.
The workload keeps the exact requested `memory.max`, with swap disabled; its
entire subtree is killed on OOM. The sampler has a separate 64 MiB limit, and
the containing unit or node is capped at the requested bytes plus that monitor
headroom. This headroom does not raise the workload's ceiling. Missing
delegation fails before user code starts. The sampler measures the process
group's RSS from outside its OOM domain and watches the `oom_kill` count of the
workload's own leaf, which a nested call's OOM at its own limit leaves alone.
On OOM it terminates the complete workload node with `cgroup.kill` and reports
its `memory.peak` before exiting 137. Otherwise its peak is the larger of the
RSS samples and that `memory.peak`, which also covers nested calls. The stop-post
hook and systemd summary remain additional peak evidence. Direct
`lib-linux-memory-limit.sh` callers start in a `launch` leaf that builds the
same workload node, and an `ExecStopPost` hook records their peak. The Windows helper tests retain a
one-second timeout classification case and separately check descendant cleanup
with delayed child creation and a ten-second bounded startup/cleanup deadline.
Its stable key/value record
distinguishes command failure, timeout, memory termination, wrapper/setup
failure, and success. `verify-embedded-stdlib-tlci-resources.sh` runs its
builds under that interface; `src/TESTING.md` (Embedded stdlib and TLCI gates)
describes its caps and reports.

Linux success also requires an invocation-owned terminal status: the unit's
private waiter publishes it only after its command's wait completes. A zero
`systemd-run --wait` status or a positive memory peak alone proves no workload
completion. Missing, malformed or foreign terminal evidence reports
`wrapper-failure` regardless of peak measurement, including direct library calls
without metrics (`LINUX_MEMORY_LIMIT_REASON`). A zero launcher status becomes
exit 2; an actual workload exit 2 remains `command-failure`. Known nonzero launcher statuses,
OOM evidence (137) and timeouts (124) keep their established precedence. Nested
calls use ordinary child waits inside their enclosing cap. Terminal records are
fresh per invocation, passed to the waiter through arguments rather than the
workload's environment, and removed with that invocation's stderr/peak scratch.
Direct calls without metrics now also retain stop-post OOM evidence while
streaming stderr directly. A known OOM returns 137;
systemd's generic failure status alone does not identify an OOM.

Integration, inline-test and selfhost-manifest pools validate the complete
bounded report against the waited status, host and admitted cap before using
outputs. Cancellation and invalid completion stop further pool admission and
fail the gate. Integration may replay ordinary failures and known panic/crash
exits (including `os-exit 134` and native Windows exceptions) for per-entry
diagnostics. Replay is labelled diagnostic-only: every failed batch remains a
gate failure even if all standalone entries succeed. Standalone compiles retain
the chunk memory cap, swap policy and timeout, and their completion is checked
before diagnostics are used. Replay assembly cannot supply passing native
results. Refusal reasons reach the gate console even when
compile streams are redirected. Interrupted chunks cannot supply passing
evidence through replay.

Linux pool self-tests exhaust both report encodings and all completion faults.
Windows runs representative native reports through each real worker, reader and
diagnostic path, retaining cancellation, invalid/missing completion, ordinary
failure, panic, native exception and success cases. Native Ctrl-C and nonzero
exits truncated to shell zero are included. Both hosts keep admission-stop,
output-rejection, bounded-replay and console-reason assertions. Report parsing
and fixture verdicts use the same host-independent shell/AWK code; the full
Linux matrix includes Windows CRLF and native status mappings. Hosted Windows
workloads additionally exercise actual MSYS launches and Job Object reports.
Native exception replay remains conditional on the observed shell mapping.

The existing pool self-tests print same-run cost attribution for the new
completion matrices beside the unchanged fixture portion. With CI timing
enabled these are sub-phase rows, preserving the canonical gate inventory;
they are not a paired causal base/head measurement.

`verify-selfhost-cli-build-run.sh` caps its complete public build/run corpus,
including the root opt0 build, at 8192 MiB and writes
`target/selfhost-build-run.memory`. The root release build in
`check-opt2-cli-regression.sh` has the same cap and writes
`target/opt2-cli-regression/build.memory`. Either gate fails on a capped
termination. CI retains these reports on both hosts in its root-build-memory
artifact, including reports from failed builds.

On Linux, `TYPELISP_LINUX_MEMORY_LIMIT_METRICS_FILE` is an invocation-local
output destination for the limiting helper. The helper removes it from the
workload's environment; its own sampler receives the destination explicitly.
Nested callers can request their own metrics file or `--report` path. They do
not inherit or remove their parent's evidence. Systemd stderr uses a private
temporary directory beside the metrics destination, cleaned up after success or
failure. This preserves its filesystem: moving a large capture to tmpfs would
charge it against the workload's memory cap. Without metrics only the tiny
terminal/stop-post records use `TMPDIR`. The helper
self-test covers nested library calls, explicit inner reports and the hierarchy
cases without building another compiler: overlapping, concurrent and inner-OOM
allocations, outer timeout and cancellation, and fail-closed hierarchies. Run
from inside another bounded workload, every call it makes nests, and it names
the top-level-only cases it could not run; hosted CI runs it at top level.

On Windows, `verify-integration.sh` sends independent manifest links through
`windows-integration-linker.ps1`. The measured default is four concurrent
`lld-link` children; set `TYPELISP_WINDOWS_LINK_JOBS=1` for serial debugging or
to another value from 1 through 64 for a host-specific measurement.

Some gate-owned helpers deliberately retain measurement-oriented names:

| Helper | Owning gate |
| --- | --- |
| `measure-instruction-counts.sh` | `check-instruction-counts.sh`, `self-compile.sh` (gate `linux-self-compile-measurement`) and gate `c-measured-region-instruction-harness-self-tests` |
| `measure-spmd-mode-instruction-counts.sh` | gate `spmd-mode-instruction-count-harness-self-tests` and SPMD baseline checks |
| `measure-compile-batch-memory.ps1` | `verify-compile-profile.sh` |
| `measure-heavy-closure-profile.sh` | `verify-compile-profile.sh` |
| `analyze-stage0-size.sh` | `verify-stage0-smoke.sh` report and required PR `stage0-size-ratchet` gate on both hosts |
| `analyze-selfhost-build-asm-size.sh` | gate `selfhost-linked-size-attribution-parser-self-tests`; optional linked-size report |

Keep these at the top level while their owning gate references them.

## Everything else

- `check-*` scripts normally enforce a policy or invariant.
- `verify-*` scripts normally exercise one behavior or corpus.
- `benchmark-*`, `measure-*`, and `analyze-*` scripts are optional local tools
  unless a workflow or gate entry point invokes them.
- `lib-*` files are sourced support code and are not standalone commands.
  `lib-gate.sh` holds the `fail` helper (prefixed by `GATE_FAIL_PREFIX`) and
  the `TYPELISP_BIN`/stage0 compiler resolution most gate scripts share;
  `lib-c-provenance.sh` owns C benchmark producer records, validation and
  diagnostics. It is loaded only for benchmarks or their self-tests, keeping
  the two-file `self_compile` procedure usable over older checkouts.
  `lib-benchmark.sh` holds the benchmark harnesses' metadata, build and
  Cachegrind helpers and the CI benchmark case manifest reader.
- `generate-*` scripts refresh reviewed test vectors or other checked inputs.
- Data files next to scripts are owned by the gate that reads them.

Active optional tools stay at the top level when they support recurring work:
the compiler and CLI benchmarks, selfhost size report, instruction-count
runners, the SFrame v3 codec scale measurement, ISPC/SPMD comparisons, LSP
latency, and the `run-bounded-process.ps1` job-memory cap wrapper. See
`src/TESTING.md`, `perf/README.md`, and `benchmarks/README.md` for their
workload-specific instructions.

`scripts/benchmark-compile-vs-clang.sh` is the compile lane's reference
instrument beside the phase-level `scripts/benchmark-compile-cli.sh`. It builds
every `benchmarks/<name>/` pair that carries both `bench.tl` and `baseline.c`
the way the benchmark harnesses do -- TypeLisp at `--opt-level 1` and `2`,
clang at `-O0` and `-O2` -- records the fastest of `--runs` builds and its peak
RSS per leg in `target/compile-vs-clang/results.tsv`, counts exact user-space
instructions per leg when Linux perf can, and prints the geomean TypeLisp/clang
time, peak-memory and instruction ratios for `opt1:-O0` and `opt2:-O2`.

`scripts/benchmark-size-vs-clang.sh` is the size lane's counterpart. It builds
the same pairs at `--opt-level s` by default (`--opt-level LEVEL` accepts `0`,
`1`, `2` or `s`) and with clang at `-Os` and `-O2`, reads each binary's
`.text`, user `.text`, `.rodata` and `.data` sizes before stripping it, records
their byte, section and TypeLisp/clang ratio columns in
`target/size-vs-clang/results.tsv`, and prints the geomeans, sums and five
largest `-Os` ratios for the stripped bytes and each section.

## Moving a script

Before moving or deleting a script:

1. Search workflows, `ci-verify.sh`, other scripts, documentation, and test
   manifests for its path.
2. Keep live gate helpers at the top level even when their name begins with
   `measure-`.
3. Delete closed, one-off experiments instead of archiving them; name the
   owning issue in the commit message so the script stays recoverable from
   history.
4. Run shell/PowerShell syntax checks for moved files and the focused gate for
   every changed live reference.
5. Run `check-implementation-languages.sh` and `git diff --check`.

## CI lanes

Required CI runs each host's gates in two lane jobs, `CI lane linux-1`,
`CI lane linux-2`, `CI lane windows-1` and `CI lane windows-2` (#7767 slice 2).
Each gate fragment `scripts/ci-gates.d/<id>.tsv`
holds the one assignment: every gate, on each host it runs on, has exactly one
owning lane (`linux_lane` and `windows_lane`). A lane
runs `ci-verify.sh --gates` with the gates it owns, which adds their needs:
the scheduler, its memory admission, locks and dependency closure are the same
as in a local full run, which is unchanged. A lane bootstraps its own
compiler from the published stage0 unless its sibling lane of the same run
attempt uploaded its converged bootstrap set
(`lib-ci-bootstrap-transport.sh`). The `bootstrap-compiler` gate looks for
that `ci-bootstrap-<lane>-r<run>-a<attempt>` artifact first; on a miss, it
queries the current attempt's job statuses and start timestamps and polls
under a deadlock-free strict total order on `delta = my_start - sibling_start`
(`linux-2`/`windows-1` wait when the sibling is `in_progress` and `delta > -180`;
`linux-1`/`windows-2` wait only when `in_progress` and `delta >= 180`).
The transport set is slim: it carries `stage1`, `stage2`, `lib/`,
`stage2-embedded-stdlib/`, `prelude-surface-*`, receipts/stamps and
`sealed-outputs.sha256` (binding the omitted `stage2.s`, `stage3.s`,
stage2/stage3 objects, `stage3` binary and duplicate `embedded-stdlib-tlci/stdlib.tlci`).
The set digest is the SHA-256 of the set's `SHA256SUMS` (which covers
`sealed-outputs.sha256`), so it names the contents and never tar metadata. A
consumer checks the set against its producer's digest, its own `SHA256SUMS`
(which must list every file), `sealed-outputs.sha256` and its HEAD/tree stamps,
then reproduces stage3 on its own runner (`check-bootstrap-fixpoint.sh` phase
`transported`): the transported stage2 recompiles `stage3.s`, the runner's
toolchain assembles and links stage3, the rebuilt outputs and route receipt
must match the producer's sealed digests byte for byte, and the verified
outputs populate `stage2.s`, stage2's object path and
`embedded-stdlib-tlci/stdlib.tlci`. A stage4 fallback
is never transported. A lane that bootstraps packs its set and, through
`ci-lane.sh verify-start`, `verify-bootstrap-set`, `verify-finish` and
`verify-stop`, uploads it while `ci-verify.sh` keeps running in the background;
a failed export or upload only makes the sibling bootstrap. A gate
that a lane runs only because its owned gates need it is a duplicate, and
its lane column must declare it (`OWNER+LANE`). `bootstrap-compiler` runs in both
lanes of each host that way, and `bootstrap-fixpoint` is declared with `LANE!`:
the lane requests it, so both runners of a host bootstrap and prove the fixpoint
and the aggregate compares their converged compilers. Lane 1 also proves
same-producer embedded parity, over a transported set too. The aggregate
requires its successful parity receipt and matches the stage2 producer and
`stage3.s` digests across lanes. Each receipt's `transport.tsv` says whether the
lane `built`, `exported` or `transported` its bootstrap; a consumer needs a
passing `transported-proof` timing row and the set digest its sibling sealed as
exported in the attempt the aggregate binds, and at most one lane of a host
consumes. A producer that failed after exporting and re-ran must export the
same contents again; otherwise its consumer must be re-run too.
Standalone and mutation bootstraps run their own embedded parity checks.

`ci-lane.sh check` validates the affected-path map. It also fails when a gate
is unassigned, assigned twice, unknown or assigned to a host it does not run
on, when a duplicate is undeclared or a
declaration is stale, when a host has more than two lanes, or when
`SC_CI_JOB_NAME` (`lib-self-compile.sh`) does not name the lane that runs
`linux-self-compile-measurement`. Every lane runs it, so a new
`scripts/ci-gates.d/<id>.tsv` file needs a lane before CI can pass. `ci-lane.sh setup LANE`
gives the workflow a lane's gates and needs. Build-invariance uses four workers
on the four-vCPU `linux-1` runner. It reserves the full 14336 MiB lane budget
so those workers run without competing with other gates. Local runs keep their
own worker settings.

Each lane seals a receipt into its compiler stage envelope: its plan, its
`--gates` request, every planned gate's result (`ci-verify.sh` writes
`target/ci-verify-results.tsv`), its timing rows, its checkout path and its
compilers' hashes. Uploading the envelope is a lane's last failable step, so
an envelope of the current attempt means its lane passed every step. No
separate job aggregates (it waited for a free runner): each lane then runs
`ci-lane.sh finish`, which lists the run's jobs and artifacts and returns
`ready=0` while a host lane still runs without its envelope. A lane uploads
before it lists, so the last of a host's lanes to finish sees every envelope;
two finishing together both prove the same envelopes. That lane fetches each
lane's envelope by artifact id, requires the archive digest the server
recorded at upload, and runs `ci-lane.sh aggregate` on its own checkout bytes
(a Windows lane for Windows). The lane then posts the required check run
(`Test + Integration` or `Test + Integration (windows-latest)`, a GitHub
Actions check through `GITHUB_TOKEN`) on the PR head: `success` only from a
passing aggregate. A failed or cancelled lane posts `failure` or `cancelled`
for its host, and the latest check run of a name counts, so a passing
"Re-run failed jobs" supersedes it. A pull request from a fork gets a
read-only token, so its lanes cannot post the check and it stays blocked. The aggregate requires every lane job to
have succeeded, or to be still running in this attempt after its envelope,
binds each lane to the attempt that executed its job (a
"Re-run failed jobs" copy keeps the attempt that ran it), reads its envelope
back against the trusted run context on the producing host, and requires the
receipt to plan and pass exactly the lane's assignment and its closure. It
requires one converged compiler across the lanes and records each lane's
stage0 seed: a seed race between lanes is allowed only with an equal compiler,
and a different compiler is a determinism defect, never re-run away. Both
hosts compare the raw payload bytes: every Windows link through
`lib-native-link.sh` writes a fixed COFF TimeDateStamp (0 by default) rather
than the link time, so independent lanes link byte-identical compilers. Lanes whose
native toolchains differ (runner image skew) fail with that diagnosis. The
converged compiler also embeds its checkout path (the embedded stdlib image
records it), so the lanes of one host must share the workspace path: each
receipt records it, and the aggregate fails when the lanes' paths differ. It
then merges the lanes' timing
into the host's `ci-timing-<host>` artifact: each gate's rows from its owning
lane in table order, the lanes' ungated rows, and one complete-verification
row timed as the slowest lane (`partial-verification` rows mark lane runs).

The assignment follows the D-C42 scheduler replay of measured gate times
(`ci-verify.sh --jobs 4 --memory-mib 14336`, validated against hosted runs).
Rebalance by editing the lane columns in `scripts/ci-gates.d/*.tsv`; keep a lane's duplicates small, because
each duplicated gate costs runner time in every run.

## Same-run compiler stage envelopes (D-C27 slice 1)

`ci-compiler-artifact.sh` restores #6883's canonical provenance namespace
(#6909, removed in #8118). The envelope is version 4 (version 3 plus the CI
lane: its job, plan and receipt, [CI lanes](#ci-lanes)); its provenance key keeps
#6883's schema-1 field order, LF framing and normalized `{root}` paths. There
is no new producer identity: `lib-build-provenance.sh` still defines the commit
stamp and `HEAD^{tree}` producer identity. A golden-vector fixture checks the
legacy key. `ci-compiler-artifacts.tsv` lists only the two envelope roles;
it does not claim to recreate the removed full producer census.
The implementation uses the original POSIX shell provenance primitives and
the existing `jq`/coreutils tools; it adds no implementation-language exception.

When `TYPELISP_CI_COMPILER_ENVELOPES=1`, `ci-verify.sh` records the actual
successful compiler argv and freezes the completed bootstrap compiler,
previous-stage compiler and generated inputs before dependent gates can mutate
shared files. Linux additionally freezes the fully compared opt1 reference.
The source-set manifest conservatively binds tracked `src/`, `stdlib/` and
`tests/`; generated stamps, image/surface/module files and invocation recipes
are bound separately. Relevant environment values are hashed, not disclosed.
Seed and independent fixpoint/parity proofs retain their distinct roles.

Publication uses fresh owned directories and rename commit points. A final
bundle index binds every file and role. A lane publishes each role whose
producer gate is in its plan. The host's aggregate binds each bundle to the
archive digest the artifact service recorded when the lane uploaded it, and
checks trusted checkout/event/workflow/run, the lane and the attempt that
executed the lane's job, successful (or, in this attempt, still running)
producer job metadata, artifact creation window and content/provenance keys.
A later attempt can use
an earlier attempt's bundle only when its lane job is a copy of the one that
produced it; a lane that re-ran must supply its own. Missing or partial data
fails. Each host's aggregate runs on a lane of that host and verifies its own
checkout bytes, so Windows reads the CRLF checkout it produced. This
avoids a separate normalized-source identity. The workflow has four jobs, the
lanes. The complete fixture suite runs on Linux, including static Windows
envelopes, both coreutils digest markers, planted LF/CRLF checkouts and the
aggregator's assignment, coverage, attempt and identity cases. Real Windows
publication and readback validate that host's bytes and native tool behavior.

No compiler or gate consumes a transported envelope. All existing path-file
handoffs, compiler choices, gate dependencies, comparisons and limits remain;
the lanes' compilers are compared, and only a sibling's bootstrap set (above)
is shared.
Transport does not preserve executable permission bits, so readback is static:
it verifies bytes and ELF/PE target headers and never runs a downloaded binary.
A future consumer must restore its declared executable mode only after checking
the entire envelope. Cross-run caching is outside this contract.

`scripts/verify-ci-compiler-artifacts.sh [fresh-owned-output]` runs compiler-free
fail-closed fixtures, including substitution, corruption, partial publication,
path escape, stale attempts and transported bootstrap sets (tampered digests,
mismatched `stage3.s`, a set nobody exported). The
`ci-compiler-artifact-envelope-self-tests` gate runs it. Explicit `init-local`/`verify-local` modes
support affected local preflight, are marked local and are forbidden as a CI
fallback. The hosted verifier always derives expected context independently.
Packaging has `artifact-record` and `artifact-snapshot` timing rows; sealing,
upload/readback steps and per-role metadata report the additional cost. These
are overhead observations, not a speed gain.
