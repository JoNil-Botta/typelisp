# Testing, documentation, and bootstrap

This page describes the project verification layers, self-hosting workflow,
and documentation site.

## Tests and documentation

Inline tests live next to source declarations as `(test name body...)`
items. Normal builds type-check inline tests owned by the package's own
sources (never imported stdlib or dependencies), then drop them before
production codegen. `typelisp test <file.tl>` turns a file's inline tests
into a generated harness and runs it (imported files contribute declarations,
not tests); with no file, it runs the nearest package's inline tests plus
`tests/**/*.tl` integration programs (exit 0 passes). `typelisp test --check`
type-checks harnesses and integration programs without linking.
Before running or checking package harnesses, `test` also checks the manifest
entry's production import closure, with the same target/user cfgs as package
`check`/`build` and without automatic `test` cfg. This happens even with zero
tests or no selector matches; production errors prevent harness execution.
Disconnected production modules without inline tests remain unchecked, matching
package `check`/`build`. `--list` does not run this production preflight.
The test command compiles each source once and runs selected cases in separate
child process trees. The runner reports failures and timeouts by case and
continues unless `--fail-fast` is set. An unexpected failure yields exit 1.
`--isolation in-process` runs the source's cases in one child, where a crash
ends the source run. `--show-output failures|all|none` controls captured
stdout and stderr. In-process output is grouped by source.

Tests may start with `(:ignore "reason")`, `(:slow)`, `(:timeout-ms N)`, and
`(:should-fail "reason")` metadata. `--include-ignored` and `--include-slow`
enable skipped cases. Only a completed assertion failure satisfies
`:should-fail`. Process mode uses a 60000 ms default per case. Use
`--timeout-ms N` to change the default or declaration metadata to override it.
`--suite-timeout-ms N` starts the suite budget before preparation and limits
case execution in either mode.
`--jobs <auto|N>` runs up to N case processes at once (default 1, maximum 64;
`auto` uses the worker count capped at 4 on Linux and 1 on Windows). All
selected sources compile and stage before any case runs, so one compile error
means no case runs. Output order, summaries, and exit codes are identical for
every job count. With `--fail-fast`, cases launch in waves of N and the wave
holding the first failure still finishes. Package integration programs share
the case deadline, suite budget, and 1 MiB capture limits.
`--message-format json` writes discovery, start, result, and summary records
to stdout ([CLI events](cli-events.md)). `--junit <path>` writes a JUnit XML
report atomically; both list cases in selection order for every job count.
The JUnit report keeps `system-out` and `system-err` only for cases the
effective `--show-output` policy shows (failures by default), so its memory
is bounded by the shown output rather than by every case's capture. A
nonzero exit with no failed case, such as a failed event write, adds a
`typelisp test` error case.

`--filter <substring>` selects inline-test names and package integration
paths. `--exact <name>` selects a complete name or normalized integration
path. `--list` prints names, locations, skip states, and rationales.
`--shuffle` prints its seed, and `--shuffle --seed <u64>` replays the same
portable order. Repeatable `--cfg <name>` flags compose with the automatic
test and target predicates.
Tests commonly import `stdlib/test.tl` for assertions. CI auto-discovers
inline-test-bearing files, so adding tests requires no manifest edits.

Documentation comments use `;#` (module docs) and `;:` (item docs), and can
contain checked examples:

```lisp
;# ```typelisp
;# (define (main) : i64 42)
;# ```

;: ```tl expect-error
;: (define (bad) : i64 true)
;: ```
(define documented : i64 1)
```

`typelisp doc --test <file.tl>` type-checks every fenced `typelisp`/`tl`
example (add `expect-error` for intended failures; a `typelisp run` fence also
compiles and runs the example and compares its exit status, stdout and
stderr). `typelisp doc input.tl
-o output.md` renders Markdown docs for the entry file and its import graph.
Bare `typelisp doc` discovers the nearest package and writes a deterministic
offline site to `target/doc/index.html`; `--open` opens that index when a
graphical platform opener is available and otherwise prints its path without
failing. `--no-deps` guarantees root-package-only output. An explicit package
`-o <out.md>` retains the single-file Markdown form.

TypeLisp names follow the project-wide convention: top-level values,
functions, macros, parameters, and local binders use kebab-case; struct and enum
types use UpperCamelCase. Macro operands declared as `type` also use
descriptive kebab-case, while one-letter type variables may use the conventional
uppercase spelling such as `T`. One leading `_` marks an intentionally unused
parameter or local. ABI-constrained and generated spellings require a targeted
lint suppression at their declaration.

Public stdlib operations that mutate caller-owned state through `&mut` use a
terminal `!`. The suffix describes the effect; it does not make ordinary calls
implicitly borrow a mutable place. Some generated APIs separately provide
place-taking bang macros that evaluate each operand once and expand through
normal checked `&mut` semantics. Consuming owners and reading or yielding views
through `&mut` do not alone require `!`, and iterator `next` / `next-mut` is the
protocol exception. See [the stdlib naming
contract](../stdlib/README.md#public-mutator-names) for examples and migration
rules.

`typelisp lint` includes staged migration rules such as
`--deprecated-string-concat`, `--redundant-function-name` and
`--redundant-begin`. `--manual-result-propagation` reports a `match` that only
passes a Result residual through to the enclosing function, using the checked
typecheck's semantic facts and the shared `try` compatibility query, and
prints one inventory summary line (candidates and rejection categories) on
stderr. Its `--fix` rewrites the match to `(try operand)`, or to
`(let [binder (try operand)] body)` when the success arm continues with a body,
keeping the operand and body text unchanged (a chain of nested candidate
matches is fixed in one pass); the fix is withheld with a stable
reason (`synthetic-origin`, `reordered-arms`, `unmappable-trivia`,
`target-dependent`, `multi-form-arm`, `noncontiguous-source`) when it cannot be
proved equivalent;
The default `covered-match-arm` rule reports a match arm that the earlier
arms together already cover (such as `_` after every variant), reading each scrutinee's
enum and its declared variants from the checked typecheck; an arm the
checker's exhaustiveness rule still needs is not reported;
the default `redundant-reborrow` rule reports a call argument `(& r)` or
`(&mut r)` whose name `r` the checked typecheck already types as a `&` (for
`(& r)`) or `&mut` reference, where the call reborrows a bare `r`, and offers
to pass `r`; `let` initializers, builtins and top-level forms that hold a
`cfg` form are not
reported;
`--prefer-dotted-field` is a deprecated no-op because dotted projection is now
the only public field syntax. `--name-case` enforces those naming conventions.
The default `noncanonical-boolean-expression` rule reports exactly `(not (= a b))`,
`(not (!= a b))`, `(if c true false)` and `(if c false true)` written with the
core operators, renders the replacement (`(!= a b)`, `(= a b)`, `c`,
`(not c)`) and attaches a machine-applicable edit unless the replaced text
holds a comment. The default `identical-if-branches` rule reports an `if`
whose two branches are structurally identical and labels the condition, which
is still evaluated. When the condition is a boolean literal or an unqualified
variable read, the edit keeps the single branch and is machine-applicable;
any other condition is kept once by a maybe-incorrect `(begin c a)` suggestion
that `scripts/lint-apply-fixes.sh` does not apply. Both rules skip quoted data, macro expansions, and the `if` forms
that `cond`, `when`, `unless`, `and` and `or` produce. All three warn by
default; the repository records its remaining findings in the lint baseline
described below.
Legacy string-path imports are rejected by the parser rather than reported by
an opt-in lint rule. Findings use rich source diagnostics by default,
including the rule ID accepted by `;; lint-allow: <rule-id>` and a suggested
remedy. Scripts that parse lint output can select the stable
`path:line:column: message` form with `--format flat`.

The default `unknown-string-escape` rule warns at each string-literal escape
other than `\n`, `\t`, `\r`, `\\` and `\"`: such an escape denotes the
literal next character (SPEC section 2.3), so `"\0"` is the character `0`. It
reads only the lexer's string tokens, so comments and character literals,
where an unknown escape is error E0102, are never reported.

The default `raw-arena-op` rule rejects direct calls to the raw arena
set/destroy/rewind helpers and their unsafe `arena` wrappers outside the
checked-in audited module allowlist. New code should use `in-arena`,
`with-scratch`, `with-arena`, `rewind-safe!`, or `destroy-safe!`; the allowlist
exists only for runtime protocols whose migration is tracked separately.

Dead-code lint treats library packages as external API roots and reports
unreachable declarations in `bin` packages.

### Cross-mode differential corpus

The required CI suite runs one compact cross-cutting semantic and ABI corpus
after its exhaustive producer gates. The checked manifest at
[`../tests/cross-mode/corpus.tsv`](../tests/cross-mode/corpus.tsv) pairs
high-risk routes across optimizer levels, internal/C ABI calls, bootstrap
generations, source/native comptime, scalar/SIMD lowering, Windows
final assembly and object serialization, and platform-independent target behavior.
The shared `verify-cross-mode-differential.sh` oracle canonicalizes only the
declared observations—exit status, exact stdout/stderr, normalized diagnostic,
or artifact digest—rather than requiring unrelated machine code to be
byte-identical.

The corpus deliberately reuses binaries and observations left by integration,
TLCI, SPMD, and Windows COFF gates. Each row names its producer's gate ID,
and the cross-mode gate's entry in `scripts/ci-gates.d/` needs those gates, so
`scripts/ci-verify.sh --gates stage2-cross-mode-semantic-abi-differential`
runs them first. Its only fresh
compiles are one compact fixture with the previous and successor compiler
binaries already built by the same bootstrap. Host and ISA exclusions are written to
`target/cross-mode-differential/applicability.tsv`; an absent prerequisite for
an active row is a failure, never a silent skip. Run a retained failing row
with:

```sh
TYPELISP_BIN=path/to/successor \
TYPELISP_CROSS_MODE_PREVIOUS_COMPILER=path/to/previous \
scripts/verify-cross-mode-differential.sh --case CASE
```

`scripts/verify-cross-mode-differential.sh --self-test` applies controlled
changes to both sides of every manifest pair and requires the oracle to report
the first differing axis, observation, route, and reproduction command.
Feature-local gates remain authoritative for exhaustive coverage; this corpus
only supplies representative cross-mode witnesses.

## Self-hosting and bootstrap

The compiler front end, IR, optimizer, backends, and all tooling under
[`../src/`](../src) are written in TypeLisp; compiler self-test conventions are
documented in [`../src/TESTING.md`](../src/TESTING.md). The repository root is
itself a package: from a checkout, `typelisp build` builds the unified
selfhost CLI from `src/main.tl` into `target/dev/`. Use `typelisp build --release`
for the optimized compiler in `target/release/`.

The published stage0 is a single self-hosted binary per OS
(`typelisp-stage0-linux`, `typelisp-stage0-windows.exe`). The
[`Bootstrap Stage0`](../.github/workflows/bootstrap-stage0.yml) workflow is
self-perpetuating: on each merge to `main` it fetches the previously
published stage0, uses *that* compiler to build the next stage0 from
`src/main.tl`, and publishes the result — each stage0 builds its own
successor. Reproduce locally:

```sh
scripts/fetch-stage0.sh
scripts/build-stage0.sh target/stage0/typelisp typelisp-stage0-linux            # Linux
scripts/build-stage0.sh target/stage0/typelisp.exe typelisp-stage0-windows.exe # Windows (Git Bash)
```

`build-stage0.sh` compiles `src/main.tl` to assembly and links each stage
through the host linker. The compiler that emitted the assembly also assembles
it. Use `typelisp assemble <file.s> -o <file.o>` for ELF or add
`--target windows-x86_64` and write a `.obj` for COFF. If the published seed
lacks the target assembler, the first stage uses GNU `as` for ELF or Clang
for COFF. The fixpoint gate compares the emitted `.s` files byte for byte and
also compares the converged ELF or COFF objects byte for byte. The sysroot builder
assembles each module for its requested target and archives the objects.

`--version` records the source commit. `--producer-identity` reports its Git
tree object name, which keys exact frontend-surface and embedded TLCI admission.
The commit occupies a named static byte array, separate from content-derived
literal labels and the compressed image. Different commits of an identical
tree therefore retain distinct provenance while compiling the same workload.

The serialized publisher uploads a complete private candidate before replacing
the convenience release. It moves `stage0-latest` to the new commit without
deleting that tag: delayed GitHub tag-deletion events can make a replacement
release draft. Publication logs identify each successful tag move or creation.
A retry can replace a leftover older release or recreate a missing release
after the tag moves.
The existing verifier checks the published payload and stable compiler URLs;
permanent releases remain available during the short release replacement.

The shell and PowerShell fetchers recover when `stage0-latest` returns 404,
including when GitHub hides it as a draft. They select the newest published
`stage0-YYYYMMDD-HHMMSS-r<run>` release with the host asset and `SHA256SUMS`,
verify the actual tag commit is on `main`, and require its checksum before
installing. The selected fallback tag is reported. Explicit tags retain their
original behavior; a checksum mismatch does not select a different release.
The shell fallback needs `jq`. The editor uses the same selection contract.

The shell fetcher's `--at-commit COMMIT` mode selects the newest permanent
generation built from COMMIT or an ancestor of it, so a stage0 exists that can
build those older sources. It verifies the release the same way and never falls
back to `stage0-latest`; with no such generation it fails and explains why. The
self-compile ledger uses it to reproduce (in-place measure) an old base whose
identity differs from the runner's, since `stage0-latest` may have been
republished from a newer commit whose stricter compiler rejects that base.

The seed must be built from `4d8ae5fc4` or later, as in the releases published
from 2026-11-28 onward. Bootstrap uses the seed's inline `String` and
dynamic-buffer layouts directly with the same flags as every later stage. A compiler change that the current
`stage0-latest` cannot compile therefore lands in two steps: first the compiler
support, then, once `stage0-latest` has been republished with it, the sources
that use it.
`scripts/ci-verify.sh` runs the same gates as CI: the published compiler seeds a
stage1->stage2->stage3 bootstrap fixpoint (`bootstrap-compiler`, where
`scripts/check-bootstrap-fixpoint.sh` compares stage2 and stage3 assembly), and
every remaining gate runs on the freshly bootstrapped compiler. `bootstrap-fixpoint`
is the rest of that proof - the embedded-provenance parity compile - so it runs
beside those gates and still fails the run and the lane receipt when it fails. On
Windows the fixpoint script runs from Git Bash and links with `lld-link` by
default. Set `TYPELISP_WINDOWS_LINK` to override that linker. The script only
consults `TYPELISP_WINDOWS_CLANG` for a published seed whose assembler help
lacks the Windows target. The Windows package archive gate also requires
`llvm-ar` and checks
the deterministic `TYPELISP_WINDOWS_LIB` contract documented in
[`packages.md`](../docs/packages.md).

`sh scripts/ci-verify.sh --list-gates linux` (or `windows`) lists the required
gates without running tests or fetching a compiler, and
`sh scripts/ci-verify.sh --gates <id>[,<id>...]` reproduces one gate locally
together with the gates it needs, ending with a partial result rather than
verification success. The gate table,
[`scripts/ci-gates.d/`](../scripts/ci-gates.d), is described in
[`scripts/README.md`](../scripts/README.md#core-development-loop).

The `hosted-runner-syntax` gate
([`scripts/check-hosted-runner-syntax.sh`](../scripts/check-hosted-runner-syntax.sh))
catches shell and jq syntax that a hosted runner's tools reject although a
newer local tool accepts it. On Linux it parses every tracked script run by `sh`,
including `sh` steps and shell blocks of `*.cases` files and shebang heredocs,
with `sh -n`. On the hosted Ubuntu runner that is dash, the strictest shell any
host runs these scripts with. Windows runs them with MSYS bash, which accepts
dash's syntax, so Windows skips this part to save runner time. On every host it
compiles, without running, every jq filter in tracked `*.sh`, `*.cases` and
workflow `run:` blocks with the host's jq in one process, and fails when a
`grep -w jq` word is not explained by the collector, counted per line so a
line with two calls needs both. Locally it uses the host's
tools, which may accept more: the hosted tools are authoritative. To reproduce
a hosted result, pass an official jq release and Ubuntu's dash by absolute
path with `--jq` and `--sh`. The hosted versions are pinned in
[`scripts/hosted-runner-syntax.tsv`](../scripts/hosted-runner-syntax.tsv) and
checked on GitHub Actions after the tree check, which always runs and reports
first. A jq whose major.minor differs from the pin, or a Linux `/bin/sh` that
is not dash, fails the gate; a jq patch release (for example 1.8.2 to 1.8.3)
only emits a `::warning::`, because a runner image rolls out over days and
must not turn every PR red. Update the row from the image manifest in the PR
that makes the tree pass with the new version.

## Documentation site

A static language-reference and stdlib/API site is generated entirely in
TypeLisp by [`../tools/doc-site/doc_site.tl`](../tools/doc-site/doc_site.tl) and
published to GitHub Pages at <https://jonil-botta.github.io/typelisp/> on
every push to `main`; pull requests build and validate it without publishing.
Build locally with
`typelisp run tools/doc-site/doc_site.tl --stdlib-root stdlib --stdlib-root src -- target/site`,
or run `scripts/verify-doc-site.sh` to build and validate links the way CI
does. The generated site includes an offline static search index and a
keyboard-accessible search box (`/` focuses it). Results cover guide headings,
modules, declaration names, signatures, and documentation text. API entries
link to their exact source line at the recorded source revision, while page
metadata records the compiler, source, and package identities used for the
build. The verifier rejects broken links, duplicate anchors/search identities,
stale page/index identity pairs, missing search records, and an unexpectedly
large index. Guide links resolve relative to their Markdown source directory,
including `.`/`..` segments. Registered sources link to generated pages and
retain fragments; other repository paths link to the recorded source revision.
Heading aliases support fragments such as `#cli` while preserving existing
`tl-...` anchors and search identities. The verifier also rejects missing
repository source paths and reports the owning guide.
