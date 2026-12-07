# Contributing to TypeLisp

Thanks for your interest! This is a learning project — all contributions welcome.

## Development Setup

1. Clone the repo: `git clone https://github.com/JoNil-Botta/typelisp`
2. Fetch the published self-hosted stage0 compiler: `scripts/fetch-stage0.sh`
   (or `powershell -ep Bypass -f scripts\fetch-stage0.ps1` on Windows). It
   installs as `target/stage0/typelisp` (Linux) or `target/stage0/typelisp.exe`
   (Windows). The minimum supported seed is a stage0 built from `4d8ae5fc4`
   or later. Refetch older stage0 binaries. The bootstrap has no compatibility
   bridges for older seeds.
3. TypeLisp assembles its own output on Linux and Windows. Linux uses GNU `ld`
   and `ar`. Windows uses `lld-link` or MSVC `link.exe`, a Windows SDK, and
   `llvm-ar` or `lib.exe` when creating archives. A published seed without the
   target assembler needs GNU `as` (Linux) or Clang (Windows) for its first
   bootstrap stage.
4. The verification gate also runs these host tools; none is a build input:
   - Linux: the rest of GNU binutils (`readelf`, `objdump`), a C compiler
     (`cc`) and `clang` for the C fixtures and baselines, `valgrind` for the
     Cachegrind instruction counts, GNU `time` with `-v` at `/usr/bin/time` (or
     set `TLCI_NATIVE_ROUTE_TIME_BIN` and `DOC_SITE_TIME_BIN` to one), and
     `jq`. On Debian or Ubuntu:
     `sudo apt install binutils gcc clang valgrind time jq`. The memory-bounded
     gates also need a systemd 254+ user manager (`systemd-run --user`) with
     cgroup v2 memory delegation and enforcement of `MemoryMax`.
   - Windows: PowerShell 7 (`pwsh`), `jq`, and Clang and LLVM tools for
     C fixtures and independent COFF/SEH checks.

   [`scripts/ci-host-tools.tsv`](scripts/ci-host-tools.tsv) lists each tool
   with the gates that run it. `scripts/ci-verify.sh` checks the tools of the
   gates it will run before the first one starts, and names every missing tool
   with its install hint.
5. Run the local preflight and affected gates described under
   [Before Submitting](#before-submitting).

TypeLisp is **fully self-hosted**: the compiler compiles itself. There is no
Rust (or other-language) compiler — see the self-perpetuating bootstrap in
[`.github/workflows/bootstrap-stage0.yml`](.github/workflows/bootstrap-stage0.yml)
and [Self-hosting and bootstrap](docs/testing-and-bootstrap.md#self-hosting-and-bootstrap).

## Zero Dependencies Rule

**TypeLisp has no third-party dependencies.** Builds use the operating system's
native toolchain for linking and archiving. TypeLisp provides the final assembly
encoder for both targets. This keeps the project simple, auditable, and free from
supply-chain risk. If you need functionality that isn't available,
implement it in TypeLisp.

## Project Goals as Review Criteria

Evaluate language, compiler, tooling, documentation, and performance changes
against the ten project pillars in [README.md](README.md#why-typelisp):
C-class control and native layout, Rust-class safety and usability,
`clang -O2`-class generated-code performance with fast compilation, Lisp
simplicity and minimal magic, Zig-style comptime expressed as Lisp macros,
ISPC-style SPMD, full self-hosting and zero package dependencies,
deterministic native Linux/Windows tooling, zero is initialization, and
arena-based allocation and reclamation.

State in the PR which pillar a change serves and, when it trades one against
another (for example optimization against compile time), why the trade is
justified. These are decision criteria and measured targets, not a status
report: do not turn aspirations such as universal `clang -O2` parity,
Rust-class usability, or complete SIMD coverage into claims that the current
implementation already meets them. Describe implemented behavior as
implemented and link remaining work to an open issue.

When adding a public builtin or special form, follow the
[public-language surface checklist](docs/public-language-surface.md#reviewing-changes).
It records the decision against the goal pillars alongside the parser,
typechecker, diagnostics, formatter, documentation and LSP evidence.

## Implementation Languages Rule

**Implementation, tooling, tests, and build logic must be written in TypeLisp
(`.tl`).** Any other programming language is not permitted for those purposes
unless a path exception below applies. This is the self-hosted direction
([#795](https://github.com/JoNil-Botta/typelisp/issues/795),
[#666](https://github.com/JoNil-Botta/typelisp/issues/666)) as an explicit,
enforced rule.

Permitted **non-code** (config/markup/data, not implementation languages):
GitHub Actions YAML, JSON / `.manifest` / `.expected` / `.in` / `.contains` test
fixtures, Markdown docs, and `.gitignore` / `.gitattributes`. Generated
artifacts (e.g. `.s`, `.o`) should not be committed.

Path exceptions:

- **`scripts/*.sh`** and **`tests/public-tools/*.sh`** - POSIX shell wrappers
  and public-tool corpus harnesses.
- **`scripts/*.ps1`** - Windows PowerShell wrappers and benchmark helpers.
- **`benchmarks/**` C sources and headers** - comparison baselines; the
  benchmark harness exists to compare TypeLisp *against* clang-compiled C.
- **`tests/fixtures/format-rust-reference/reference.rs`** - input to the
  optional maintainer replay against the pinned upstream Rust formatter.
  Builds and CI use the checked byte oracles and have no Rust dependency.
- **`tools/vs-code-extension/**`** - editor-API client code.

The `scripts/check-implementation-languages.sh` CI gate honors the path
exceptions above and **fails on any new forbidden-language file** outside them,
enforcing the TypeLisp-only policy.

## Target Directory Hygiene

Keep ad-hoc measurements, compiler comparisons, generated diagnostics, and
other disposable experiments under `target/exp/<short-name>/`. Reuse or replace
that named directory instead of adding new top-level `target/<name>/` paths.
Stable package outputs, bootstrap compilers, caches, and documented CI artifacts
retain their existing paths outside `target/exp/`.

Run `typelisp clean --experiments` to remove the nearest package root's complete
`target/exp/` subtree, or add `--manifest-path <typelisp.pkg>` to select the
package explicitly. `--dry-run` reports the selected root without deleting it.
This mode cannot select sibling paths such as `target/stage0/`, package
`target/release/` or `target/dev/` outputs, and dependency caches. For safety it
also refuses symbolic links, special filesystem nodes, and nested `.git`
metadata.

New scripts should default their disposable output below
`target/exp/<script-name>/`. A script may use another `target/` path only when
the artifact is a stable, documented part of the build or CI workflow. The
separate scripts inventory in
[#5173](https://github.com/JoNil-Botta/typelisp/issues/5173) tracks which
existing scripts are enduring gates versus archived one-off experiments.

### Extensionless build output

Not every output lands under `target/`: `typelisp compile foo.tl` writes
`foo.s` beside the source, and `typelisp build foo.tl` writes the executable
there too — `foo.exe` on Windows, and an extensionless `foo` on Linux. Git has
no glob for "name without an extension", so `.gitignore` ignores extensionless
files repo-wide and re-includes dotted names, keeping an ordinary in-tree build
out of `git status` on both hosts.

The consequence is that a **new extensionless file to track needs a one-line
negation in `.gitignore`**. `git add` refuses ignored paths with an explicit
hint, so this surfaces immediately rather than silently.
`scripts/check-gitignore.sh` gates both directions: generated paths stay
ignored, and `.gitignore` never shadows a tracked file.

## No Syntax Aliases Rule

**When you change language syntax, do not add an alias or a second parser path
for the old spelling. Migrate every existing usage to the new syntax and remove
the old form in the same change.**

Keeping the old spelling working "for compatibility" leaves two ways to write
the same thing and lets the old syntax linger indefinitely. A syntax change is
complete only when the new spelling is the *sole* spelling: update `src/`,
`stdlib/`, `examples/`, `tests/`, `SPEC.md`, `README.md`, the editor grammar
under `tools/`, and any verification scripts together, so that
`git grep <old-spelling>` returns no production code or syntax. Land the rename
as one converging change rather than an add-then-maybe-migrate-later sequence.

This overrides any "replace **or alias**" allowance in individual feature
issues. See
[#1118](https://github.com/JoNil-Botta/typelisp/issues/1118) for the policy's
origin (the `with-region` → `with-arena` convergence).

## Before Submitting

Use kebab-case for top-level values, functions, macros, parameters, and local
binders. Struct and enum types use UpperCamelCase. Descriptive operands declared
as `type` use kebab-case; one-letter type variables may use conventional
uppercase names such as `T`. A single leading `_` is allowed for an
intentionally unused parameter or local. Keep ABI-constrained or mechanically
generated spellings only when necessary, and put a targeted `lint-allow`
directive at the declaration. Omit a `(module ...)` header that only repeats the
file's inferred identity, unless the declaration itself is under test.

Before pushing, run the preflight gates:

```sh
scripts/ci-verify.sh --gates shared-view-count-ratchet,typelisp-source-formatting,typelisp-source-lint
```

Choose the affected local gates with the selector, then run its required
minimum plus focused regressions for your change:

```sh
scripts/ci-affected.sh --base origin/main
scripts/ci-affected.sh --base origin/main --run
```

The required minimum includes the preflight gates and their producer
dependencies, so running it also satisfies preflight. Follow
[`src/TESTING.md`](src/TESTING.md#ci-expectations) for the selector's path and
ownership rules, and for module self-tests, smoke drivers, inline tests and
integration coverage when changing the selfhost compiler. Add `--tier advisory`
to inspect the optional superset when planning additional checks; running the
whole advisory set locally is optional.

When a plan is full only because of harness, workflow or unknown paths, run the
`--paths FILE` required set for the other paths, plus the gates that invoke the
changed harness, plus focused tests. `--paths FILE` prints a plan without
executing it; pass its IDs as a comma-separated list to
`scripts/ci-verify.sh --gates <ids>`. Hosted CI supplies the full table.

Hosted Linux CI runs `scripts/ci-affected.sh --self-test` on every PR as the
`ci-affected-selector-self-test` gate, which needs no compiler or bootstrap. When changing
primary inventories, the map or catalog, gate commands, nested owning scripts
or translators, update the map and run this audit locally as well.

`scripts/ci-verify.sh --gates <id>` reruns one failing gate with the gates it
needs (IDs from `scripts/ci-verify.sh --list-gates linux`). The result remains
partial; required hosted CI's full gate table on the same PR head completes
the coverage and is the full-gate authority. Every required check must pass
before merge. No gate or coverage is removed by using a local subset.

For host-specific gates when the local toolchain differs, record qualified
hosted evidence for the same head and applicable inputs, identifying the host,
toolchain and passing run, rather than repeating a known incompatible local
run (for example [#7792](https://github.com/JoNil-Botta/typelisp/issues/7792)).
A failed local gate remains a failure; do not change baselines to make it pass.

A full local `scripts/ci-verify.sh` run remains available and is recommended
when hosted CI cannot exercise something or when diagnosing a failure. It is
not a mandatory duplicate of required hosted CI. Use the memory-bounded,
single-worker local invocation described in [`src/TESTING.md`](src/TESTING.md#ci-expectations)
on a shared development host.

## Picking Work

- Check [open issues](https://github.com/JoNil-Botta/typelisp/issues)
- Issues labeled [`good-first-issue`](https://github.com/JoNil-Botta/typelisp/labels/good-first-issue) are great starting points
- Comment on an issue before starting so we don't duplicate effort

## PR Process

1. Fork / branch from `main`
2. Make focused changes
3. Add tests for new functionality
4. Open a PR with a clear description
5. CI must pass before merge

## Keeping the Code Small

Extend shared code instead of adding another copy, flag, wrapper or narrative:

- **No unwired code on `main`.** Every `src/` module needs a production importer
  or an open issue chain that builds on it. Experiments live on branches.
- **No API chains.** Don't add `-with-X-and-Y` entry-point variants; add a field
  to the request struct (`TypecheckRequest`, `OptimizeRequest`). Don't add new
  `*-shared-view` wrappers.
- **No hand-written full-variant walkers.** Walk AST children through
  `ast-expr-child-ids`/`ast-expr-children` in `compiler_ast_types.tl` and IR
  operands through the operand API in `compiler_ir_types.tl`
  (`compiler-ir-instr-visit-uses`, `compiler-ir-instr-map`, ...). A full
  `match` over every variant needs a comment naming its per-variant semantics.
- **Optimizations must be general.** An optimization PR shows that the
  transformation fires outside its target benchmark (self-compile, stdlib, the
  integration corpus). Never specialize production code for benchmark shapes.
- **Diagnostic cfgs and environment modes have an owner and an expiry.**
  Delete stale ones.
- **Measurements go in PR descriptions and commit messages,** not in comments
  or Markdown. Docs keep what a reader needs to use a tool, plus invariants and
  policies.
- **Tests:** new optimizer and backend tests state their fixtures as IR text
  (read by `src/compiler_ir_text.tl`); new language tests are black-box cases
  under `tests/`.
- **Report the line delta.** A PR that grows a file by more than about 300
  lines says why.
- **No CI gate whose only job is to test CI.**

## Architecture Notes

Before changing compiler structure or a shared interface, read the
[architecture entry point](docs/compiler-architecture.md) and affected linked
decisions. Use the canonical implementation, or improve it with evidence and
update its code, consumers, decisions and checks together. Workers must correct
stale guidance as they learn; there is no permanent architecture owner or
separate design approval. Explicitly supersede obsolete rules, remove replaced
paths or state their necessary retirement condition, and retain semantic and
resource proofs. SPEC and executable evidence take precedence over a historical
design note. The entry point links the current module and API authorities.

### Compiler arena ownership

Choose an arena for compiler-internal state by the longest boundary that the
state must cross, not by whichever arena is active where the state is first
created. Transient work uses the owning scratch arena; state that crosses
scratch rewinds uses a dedicated phase arena reset at a documented boundary
(`tc-hygiene-module-env-cache-arena` in
[`src/compiler_typecheck_core.tl`](src/compiler_typecheck_core.tl)); AST and
type nodes belong to the installed `AstNodePoolContext`; and state that crosses
node-pool installs or intern resets needs its own arena for that whole lifetime
(`compiler-ir-label-arena-handle` in
[`src/compiler_ir_types.tl`](src/compiler_ir_types.tl)). Never use
`node-pool-base-arena` or the intern persistent arena as storage for an
unrelated long-lived cache or sidecar.
[`src/TESTING.md`](src/TESTING.md#compiler-arena-ownership) gives the reasons,
the regression-test recipe, and the incidents behind the rule.

See [`src/TESTING.md`](src/TESTING.md) for the testing conventions.

## Questions?

Open an issue or discussion.
