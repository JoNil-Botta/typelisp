# Diagnostic code inventory

Published diagnostic codes are append-only. Never change the meaning of an
existing number or reuse a retired number. The executable registry lives in
`src/compiler_diagnostic.tl`. Each row has a detailed entry in
`src/diagnostic_explain_catalog.txt`, which `src/explain_cli_core.tl` embeds
compressed and decodes on lookup. Its registry test in `src/cli_core_tests.tl` rejects
missing prose, while `src/compiler_diagnostic_tests.tl` rejects empty and
duplicate rows.

| Code | Category | Kind | Owner | Public construction site | Explain |
| --- | --- | --- | --- | --- | --- |
| E0100 | parse | parse error | parser | `parse-ast-canonical-diagnostic` for a message without a kind; no command or the language server publishes it | internal fallback |
| E0200 | typecheck | unclassified typecheck error | typechecker | `tc-canonical-diagnostic` for a diagnostic without a code | internal fallback with a worked public example |
| E0201 | typecheck | unbound name | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0202 | typecheck | arity mismatch | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0203 | typecheck | non-exhaustive match | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0204 | typecheck | unknown struct field | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0205 | typecheck | region escape | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0206 | typecheck | type mismatch | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0207 | typecheck | borrow violation | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0208 | typecheck | move violation | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0209 | typecheck | unsafe context required | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0210 | typecheck | lifetime mismatch | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0211 | typecheck | resource ownership violation | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0212 | typecheck | arena ownership violation | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0213 | typecheck | invalid pattern | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0214 | typecheck | SPMD restriction | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0215 | typecheck | invalid storage place | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0216 | typecheck | control-flow misuse | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0217 | typecheck | thread-safety violation | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0218 | typecheck | compile-time constraint | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0219 | typecheck | unsafe callable effect erasure | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0220 | typecheck | global written outside its module | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0221 | typecheck | opaque representation used outside its module family | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0222 | typecheck | call may write a borrowed global | typechecker | raise-site `CompilerTypecheckKind` | detailed |
| E0101 | parse | unbalanced delimiter | reader | `token.SourceErrorKind` `DelimiterError` | detailed |
| E0102 | parse | malformed token | lexer, reader | `token.SourceErrorKind` `TokenError` | detailed |
| E0103 | parse | malformed form | parser | raise-site `CompilerParseKind` | detailed |
| E0104 | parse | invalid pattern syntax | parser | raise-site `CompilerParseKind` | detailed |
| E0301 | load | cannot read source module | loader | missing-source branches below | detailed |
| E0302 | load | cannot read included file | loader | `compiler-load-include-read-error` | detailed |
| E0303 | load | cannot resolve import or include | loader | import/include resolver and expected-identity conversion | detailed |
| E0304 | load | missing selected import item | loader | selected-item validation below | detailed |
| E0305 | load | ambiguous import binding | loader | alias and unqualified collision conversion | detailed |
| E0307 | load | duplicate module declaration | loader | module declaration validation below | detailed |
| E0501 | macro | macro namespace error | macro expander | `MacroNamespace` sites below | detailed |
| E0502 | macro | invalid macro use | macro expander | `MacroUse` sites below | detailed |
| E0503 | macro | invalid macro output | macro expander | `MacroOutput` sites below | detailed |
| E0504 | macro | macro expansion depth exceeded | macro expander | `MacroDepth` sites below | detailed |
| E0505 | comptime | explicit compile-time error | compile-time evaluator | `ComptimeAuthorError` sites below | detailed |
| E0506 | comptime | compile-time evaluation failed | compile-time evaluator | `ComptimeEvaluation` sites below | detailed |
| E0507 | comptime | compile-time evaluation limit exceeded | compile-time evaluator | `ComptimeFuel` sites below | detailed |
| E0601 | tool | invalid tool options | command options | argument and mode validation below | detailed |
| E0602 | tool | tool source discovery failed | package source tools | package and interface preparation below | detailed |
| E0603 | tool | tool input read failed | tool input | checked file reads and batch lists below | detailed |
| E0604 | tool | tool output write failed | tool output | file and stdout writes below | detailed |
| E0605 | formatter | formatter could not read source syntax | formatter | `fmt-source-error-message` | detailed |
| E0606 | formatter | source requires formatting | formatter | `fmt-format-file` in check mode | detailed |
| E0607 | lint | lint analysis failed | lint driver | package import closure and required semantic analysis below | detailed |
| E0608 | doc | documentation example failed | documentation tools | `doc-test-run-failure-render` | detailed |
| E0609 | test | test harness failed | test driver | harness preparation and execution below | detailed |
| E0610 | test | inline test failed | test driver | `tltest-report-inline-failure` | detailed |
| E0401 | package | cannot read package manifest | manifest loader | `compiler-load-capture-manifest-input`; command discovery in build, run, clean and config show; `compiler-load-package-entry-manifest-missing` | detailed |
| E0402 | package | malformed package manifest | manifest loader | `compiler-load-manifest-source-error-diagnostic` and `compiler-load-manifest-form-error` | detailed |
| E0403 | package | invalid package manifest | manifest loader | `compiler-load-manifest-setting-error`, `compiler-load-manifest-setting-expected`, `compiler-load-manifest-validation-diagnostic` | detailed |
| E0404 | package | package dependency violates policy | package dependency graph | `compiler-load-manifest-rev-error`, `compiler-load-manifest-validate-library-dependencies`; the acquired-manifest guards in `build-package-resolve-manifest-deps` and `build-package-graph-add-node` | detailed |
| E0405 | package | invalid package dependency graph | package dependency graph | `build-parse-git-dependency`, `build-package-resolve-deps-with-lock`, `build-package-load-dep-node`, `build-package-emit-graph-nodes-parallel-loop` | detailed |
| E0406 | package | invalid package lockfile | package lock | `build-load-package-lock` parse arm; `build-resolve-github-dependency-without-lock` when constructing a lock entry | detailed |
| E0407 | package | package lock does not match manifest | package lock | `build-resolve-github-dependency` missing/stale arms; `build-package-lock-policy-check` graph comparison | detailed |
| E0408 | package | package lock transaction failed | package lock | `build-load-package-lock` read arm and `build-write-package-lock` commit arm | detailed |
| E0409 | package | cannot admit package cache entry | package cache | Git checkout cache setup, staging and finalization; an absent package manifest in a checkout; missing prebuilt interface, archive or companion | detailed |
| E0410 | package | package cache integrity failure | package cache | Commit identity, checkout confinement, corrupt cache recovery and package interface/companion validation | detailed |
| E0900 | driver | error limit reached | compiler driver | `compiler-diagnostic-parse-budget-summary`, `compiler-diagnostic-typecheck-budget-summary` | detailed |
| E0701 | specialization | invalid specialization argument | specializer | spec-rewrite-specialized-args-at | detailed |
| E0702 | specialization | compile-time value used as runtime storage | specializer | spec-ctfe-value-to-expr-with-owner and substitution of variables, writes and addresses | detailed |
| E0703 | specialization | invalid generated declaration identity | generated declaration normalization | gen-incompatible-diag, generated key evaluation, registration and metadata validation | detailed |
| E0710 | lowering | unsupported reference representation | reference lowering | reference parameter admission, place borrows, callable and capture storage | detailed |
| E0711 | lowering | unsupported SIMD lowering | SPMD lowering | foreach plan rejection, numeric admission, masked operations, helper inlining and imported specialization selection | detailed |
| E0712 | lowering | invalid package SIMD specialization | package callable lowering | package-only and backend-mode admission, parameter/body validation in lower-spmd-package-specialization-function-active | detailed |
| E0713 | lowering | unsupported C aggregate ABI | C ABI lowering | aggregate argument and result classification at C calls | detailed |
| E0720 | backend | invalid native symbol | native symbol validation | compiler-backend-native-symbol-error for global, function, export and extern symbol admission | detailed |
| E0721 | backend | private SIMD calling convention limit | AVX-512 calling convention | varying value and mask parameter admission at both call and function entry | detailed |
| E0722 | backend | raw syscall requires Linux | target instruction emission | compiler-backend-emit-syscall | detailed |
| E0723 | backend | raw thread creation in a shared object | Linux shared-object code model | compiler-backend-shared-object-thread-diagnostic for calls and symbol addresses | detailed |
| E0724 | backend | executable requires main | program emission | entry validation before native symbol emission | detailed |
| E0725 | backend | external symbol in relocatable PIC output | PIC fixup planning | compiler-backend-pic-has-extern? and compiler-backend-pic-asm | detailed |
| E0730 | object | assembly rejected by object encoder | ELF and COFF assembly | source-tool-assemble-text, source-tool-assemble-archive-member-text and compiler-windows-batch-emit-lowered | detailed |
| E0801 | link | undefined native symbol | static ELF symbol resolution | graph.check-defined! after static ELF boundary planning, reported by source-tool-static-link-error | detailed |
| E0802 | link | duplicate native symbol | static ELF and PE symbol resolution | graph.add-symbol! and COFF COMDAT/weak-alias selection in linker_coff_resolve_core, reported by source-tool-static-link-error | detailed |
| E0803 | link | linked output write failed | linked image publication | static ELF publish, source-tool-publish-pe-pair and source-tool-replace-linked | detailed |
| E0804 | link | host linker failed | host linker invocation | source-tool-run-command-for with the Linker role, nonzero exit | detailed |
| E0805 | link | host linker could not be started | host linker invocation | source-tool-run-command-for with the Linker role, process start failure | detailed |
| E0105 | parse | unknown metadata or keyword | parser | raise-site `CompilerParseKind` | detailed |
| E0106 | parse | duplicate metadata | parser | raise-site `CompilerParseKind` | detailed |
| E0107 | parse | removed or deferred syntax | parser | raise-site `CompilerParseKind` | detailed |

Rows are in registry order, which is append order. `E01..` codes are parse
codes, `E02..` codes are typecheck codes, and `E03..` codes are loader codes.
`E04..` codes belong to the package workflow. `E05..` codes belong to macro expansion and compile-time evaluation.
`E06..` codes belong to the public source tools, `E07..` to specialization
and native code emission, `E08..` to native linking, and `E0900` to the
driver’s per-root error limit (`--max-errors`).

Native link codes classify the cause, never host text. The host linker's
name, status and output, and the file system's reason for a failed write,
are notes. The in-process ELF and PE linkers record the failure kind on
their link graph (`linker_static_graph` `FailureKind`). Capacity and every
reader, layout, debug-information and verification failure are internal
invariants: they keep an uncoded `Error: static ELF link:` or
`Error: static PE link:` message. The linker
script, version map, ELF shared-object and COFF directive readers are not
on a public link path yet and publish no codes.

## Executable explanations and fallback codes

The public CLI transcript in `tests/cli/public-explain-examples.cases`
replays every registered entry from `typelisp explain`. It checks the code and
exit status of the failing example and runs the corrected example in the same
case directory. Entries that show only TypeLisp source use `typelisp check`.
Entries that need files, flags or another command show the setup and commands
for a POSIX shell in an empty directory. The transcript compares the exercised
codes and entry definitions with the full registry. It also checks that this
table lists the same codes and titles in registry order.

E0200 is the internal typecheck fallback. It can reach users:
`tc-unresolved-dotted-name-message` currently returns an untagged message,
so an out-of-scope qualified call reaches `tc-canonical-diagnostic` without
a specific code. The public check and cold-generated-import transcripts cover
ordinary code, macro templates and cold/warm imports. A producer migration
should update these expectations and the worked example together.
The safety corpus rejects E0200 and E0100 on both host and Windows-target
checks: every parser raise site states its family (#6953).
Source excerpts and secondary labels cannot authorize a generic header.
This ratchet covers observed rejections. An unexercised raise site that
forwards an untagged message still needs producer-side classification.

`scripts/check-generic-diagnostic-code-sites.sh` covers the construction
sites. It lists each compiler definition that can construct E0100 or E0200:
a call of `compiler-diagnostic-code-parse` or `compiler-diagnostic-code-typecheck`,
an unclassified kind, or the literal code or kind tag. Test modules are
excluded. The check fails when a site is missing from
`scripts/generic-diagnostic-code-sites.tsv`, when an entry no longer matches
a site, or when an entry's reason does not name its owning issue.

## Macro expansion and compile-time evaluation

Every `ctfe-diagnostic-at-expr` call supplies a `CompilerMacroKind` at its
raise/conversion site. Existing tagged errors retain their original code;
an author's `comptime-error` String is data and always receives E0505, even
when its text resembles an internal tag. No classification examines natural
language prefixes. Native callbacks preserve codes when converting diagnostic
values into the session's String slot, and the native status boundary selects
fuel exhaustion from the status value.

| Code | Public raise/conversion families |
| --- | --- |
| E0501 | `compiler-symbols-duplicate-macro-message`; qualified/source/hygiene macro lookup; `macro-call-not-macro-diag`, including missing generated declarations and unfinished imported macro namespaces |
| E0502 | identity-key and signature operand validation; type/module/clause/binding-clause strategies; variadic parameter capture and binding; macro call position and compatibility checks |
| E0503 | `macro-output-syntax-diag` for non-parser output failures; expression result validation; `macro-module-incompatible-output-diag`; `macro-expand-module-generated-decls` module count/order validation |
| E0504 | `macro-expand-produced-node`, `macro-expand-node-with-fire-decision`, `macro-expand-expr` depth guards |
| E0505 | `ctfe-eval-comptime-error-call` after its String argument succeeds; native `compiler-comptime-host-callback-diagnostic-from-value` |
| E0506 | CTFE literal, variable, call, unary/binary, cast, local mutation, aggregate/array/string indexing, syntax construction/quotation, reflection and unsupported expression failures; native request/result/status failures other than fuel exhaustion |
| E0507 | `compiler-ctfe-eval`, `ctfe-eval-dotted-var-source`, `ctfe-fold-result` and `ctfe-eval-pattern-list-bindings-call` fuel guards; native `macro-try-stdlib-tlci-native-resolved` fuel-exhausted status |

The existing E0218 compile-time value/constraint rules and E0202 arity rules
are unchanged. A genuine parse/typecheck/load error encountered while
expanding a macro retains its code and producing category through located,
rich and nested expansion-frame transports. Generated declaration parsing
uses the parser's tagged result before its legacy text-only adapter strips
the tag. Loader failures reached through generated imports retain loader
codes; ordinary load-once cycles remain valid. Missing ordinary expression
names remain E0201 when no macro position or signature establishes a macro
lookup.

Canonicalization changes code/category metadata only. Primary and secondary
paths/spans, help, generated-identity notes and declaration/invocation labels
remain owned by the escaped diagnostic across later compiler jobs. JSON and
LSP payload schemas are unchanged.

## Loader and import error families

`compiler-diagnostic-load` assigns the code and `load` category from a
`CompilerLoadKind` at these construction sites in `compiler_load.tl`. Resolver
helpers keep plain internal messages; their caller knows the cause when it
attaches the import span. Classification never examines message wording.
Forwarded parse/typecheck diagnostics do not enter this conversion and retain
their code, category, primary/secondary paths and spans, help and notes.

| Code | Public construction sites |
| --- | --- |
| E0301 | `compiler-load-surface-summary-load-with-pools`; `compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current`; `compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-fallback-with-pools`; `compiler-load-package-file-with-paths-and-roots-expect-cache-current-fallback` |
| E0302 | `compiler-load-include-read-error` (all four include kinds) |
| E0303 | `compiler-load-expand-include-with-pools`; `compiler-load-package-expand-include`; resolver-error arms of `compiler-load-decls-with-module-and-roots-cfg-root-with-pools-at-special-head` and `compiler-load-package-decls-with-module-and-roots`; `compiler-load-check-expected-module`; `compiler-load-seen-expected-module-with-paths` |
| E0304 | `compiler-load-check-unqualified-imports`; selected-item arms of `compiler-load-decls-with-module-and-roots-cfg-root-with-pools-at-special-head` and `compiler-load-package-decls-with-module-and-roots` |
| E0305 | `compiler-load-import-alias-collision-result`; both import/import and import/local arms of `compiler-load-unqualified-import-collision-result` |
| E0307 | `compiler-load-decls-module-id-loop`; duplicate module-body arm of `compiler-load-decls-with-module-and-roots-cfg-root-with-pools-at-special-head` |

Missing-source diagnostics identify the resolved source path; selected and
ambiguous imports identify the importing form. A collision with a recorded
local declaration retains its secondary label. Repeated imports and ordinary
import cycles remain valid under load-once semantics. The macro-table cycle
failure belongs to macro expansion, rather than ordinary loader resolution.

Explicit expected-identity checks are internal loader-API resolution contracts
and use E0303. A source module declaration may override its inferred file
identity. There is no separate published E0306 code for that valid override.
Package-qualified includes with unknown dependency aliases also use E0303;
E0302 covers failure to read a successfully resolved include path.


## Package error families

`compiler-diagnostic-package` assigns the `package` category and code
from a `CompilerPackageKind`. Manifest diagnostics are constructed in
`compiler_load.tl`, Git, lock and graph diagnostics in `build_cli_core.tl`,
and prebuilt dependency diagnostics in `tli_cli_core.tl` and
`compiler_load.tl`. The lower-level readers, filesystem helpers and lock
transaction return messages or typed status to the owner that knows which
operation failed. The construction site selects each code from that cause.

| Code | Public construction sites |
| --- | --- |
| E0401 | `compiler-load-capture-manifest-input` read branch, `compiler-load-parse-manifest-source` hash branch and `compiler-load-package-entry-manifest-missing`; `compiler-load-missing-package-manifest-diagnostic` for implicit discovery in build, run, clean and config show |
| E0402 | `compiler-load-manifest-source-error-diagnostic` for lexer/reader errors, including truncated forms; `compiler-load-manifest-form-error` for an invalid outer form |
| E0403 | `compiler-load-manifest-setting-error` and `compiler-load-manifest-setting-expected` for fields, duplicates, values, and field help; `compiler-load-manifest-validation-diagnostic` for entry/kind inference failures |
| E0404 | `compiler-load-manifest-rev-error`, `compiler-load-manifest-validate-library-dependencies`, `build-package-resolve-manifest-deps` and `build-package-graph-add-node` |
| E0405 | `build-parse-git-dependency` normalized declaration checks, `build-package-resolve-deps-with-lock` inconsistent resolved aliases, `build-package-load-dep-node` binary supplier rejection, `build-package-emit-graph-nodes-parallel-loop` no-progress guard |
| E0406 | `build-load-package-lock` parse/validation branch and `build-resolve-github-dependency-without-lock` lock-entry construction |
| E0407 | `build-resolve-github-dependency` missing and stale locked entries; `build-package-lock-policy-check` compares the resolved graph with the whole lock |
| E0408 | `build-load-package-lock` read transaction and `build-write-package-lock` staging, validation, contention and replacement transaction |
| E0409 | `build-ensure-github-cache-parent`, `build-ensure-package-cache-root`, `build-package-cache-staging-path`, `build-package-cache-hit-result`, `build-package-cache-finalize-staged`, `build-package-cache-write-marker`, `build-package-cache-prepare-entry-parents-result`, `build-package-cache-fetch-staged` and `build-fetch-github-dependency-legacy`; `build-package-artifact-status-failure` missing output; `compiler-load-package-dependency-import!` missing interface; `tli-open-package-bundle-for-session!`, `tli-load-package-spmd-callables`, `tli-package-source-digest` and `tli-check-overlay-dep-tlci-walk!` unreadable or missing artifact/input |
| E0410 | `build-resolve-git-head` noncanonical object ID, `build-verify-git-head` mismatched commit, `build-package-cache-move-conflict-attempt` corrupt entry recovery, `build-package-checkout-result` and `build-package-link-confine-search-paths` checkout confinement, `build-package-artifact-status-failure` invalid output; `compiler-load-session-state-tli-hydrate-package-file!`, `tli-open-package-bundle-for-session!`, `tli-package-companion-error`, `tli-package-source-digest` and `tli-check-overlay-dep-tlci-walk!` validation/admission of an existing artifact or its source binding |

Build, run and clean consume `build-load-manifest`; check, fmt, doc and
lint use the typed package source result. Config show preserves the diagnostic
code and coordinates in its redacted text. Package source discovery retains
E0602 for a missing manifest or a failed source scan. The test command's
existing tool-discovery boundary renders the manifest diagnostic inside that
boundary. Worker input capture retains the original rendered diagnostic
when reporting a rejected manifest.

The ordinary dotted and explicit `pkg:` resolvers can return a manifest
diagnostic. Ordinary source imports attach the requesting form as a
secondary label. Generated imports attach their generated import location.
Both package source import paths forward the failing manifest's diagnostic
through the loader. Prebuilt dependency walks and their driver/check callers
forward it across bundle and job lifetimes. Parser, loader, typecheck and
macro diagnostics in dependency sources keep the producing subsystem's
code and primary/secondary provenance.

`--locked` mismatch never rewrites the lock. `--update-lock` still parses
any existing lock before resolution. Cache metadata misses and recoverable
corruption can trigger a refetch, and recoverable package-artifact staleness
can trigger a rebuild. Those successful recoveries emit no error.

| Boundary | Operational or forwarding sites |
| --- | --- |
| CLI and private worker options | `build-config-from`, `build-cli-config-from`, `build-package-worker-config-from`, and the run, clean, config show and source tool option handlers. Duplicate `--locked`/`--update-lock` flags are usage errors. |
| Native package fetch | `build-package-cache-checkout` and `build-resolve-git-pin-remote` report a failed native fetch or ref listing with its phase and a closed reason, never the remote or server text. `build-run-captured` reports the compiler identity lookup's Git startup and exit status. |
| Package workers | `source-tool-worker-append-input` forwards a captured manifest failure with its alias. `source-tool-build-package-deps-only!`, `build-package-wait-worker`, `build-package-emit-graph-nodes-serial-mode` and `build-package-run-doctest-worker` preserve child text and report launch, wait or exit failures. `build-package-start-worker` carries a launch failure as `OperationalFailure`. |
| Artifact production and cleanup | Native tool launch/exit, output staging and rollback I/O, and `build-package-dependency-catalog-finish` mapping release use their operational reports. A worker that reports success with missing or invalid output is checked by `build-package-artifact-status-failure`. |
| Catalog fallback | `compiler-dependency-tlci-prepare-dep-transitive!` and `compiler-dependency-tlci-prepare-source-set!` record unavailable native metadata for source fallback. When a prebuilt input is required, the loader and TLI admission paths supply E0409 or E0410. |

These routes use the existing command, worker and batch text framing. The
rich borrow path rendering issue in
[#8836](https://github.com/JoNil-Botta/typelisp/issues/8836) has its own scope.

## Parse error families

Every public lexer, reader and parser error belongs to one family below. The
code follows the family stated where the error is raised, never the wording:
a parser raise site tags its message with a `CompilerParseKind`
(`parse-kind-message`), and a lexer or reader error carries a
`token.SourceErrorKind`. `parse-ast-canonical-diagnostic` keeps that code and
gives an error without one `E0100`, which no public parser path reaches. Recovery keeps every diagnostic's span and
source order; a lexer error is fatal, so it is the only diagnostic for its
file.

| Family | Examples | Code | Owner | Explain |
| --- | --- | --- | --- | --- |
| Unbalanced delimiter | `reader: unterminated list`, `reader: unexpected ')'`, `reader: mismatched delimiter`, `reader: unexpected end of input` | E0101 | reader | detailed |
| Malformed token | every `lexer:` error (unexpected character, malformed integer literal, unterminated string or character literal, unknown escape in a character literal, unterminated escape); `reader:` dotted field access with an empty or numeric field | E0102 | lexer, reader | detailed |
| Malformed form | `parse: malformed <form>`, `<form> expects ...`, `<form> requires ...`, `... is missing ...`, `expected ':' in ...`, `expected type`, `expected declaration`, a part of the wrong syntactic kind, metadata before the items it must precede | E0103 | parser | detailed |
| Invalid pattern syntax | `parse: expected pattern`, slice-pattern `&` rest errors, `(or ...)` with fewer than two alternatives, malformed `(fields ...)` entries | E0104 | parser | detailed |
| Unknown metadata or keyword | `unknown <form> metadata`, `unknown extern ABI`, `unknown defdispatch ISA`, `unknown struct repr`, `unsupported <op> operator`, `CFunc mode must be ...`, `:spmd-callable` class keywords, unknown macro `:kind` names and constraint forms | E0105 | parser | detailed |
| Duplicate metadata | `duplicate <form> <key> metadata`, duplicate `:spmd-callable` fields and specializations, duplicate macro `:kind` names, `foreach domain bindings must use distinct names` | E0106 | parser | detailed |
| Removed or deferred syntax | `... was removed; use ...`, `... is retired`, `no longer supported`, `:consume`, `packed repr is reserved`, source-level generics or traits | E0107 | parser | detailed |
| Constraints, type position, REPL input and internal shapes | `unknown type constructor ...` and the deferred public SPMD source types (`varying`, `Vector`, `Mask`), reported through the type-argument parser's malformed-form tag; `field :align metadata requires struct (:repr c) metadata`, `:align value must be a power of two ...`, `lanes must be greater than one`, `... cannot be used on functions with comptime parameters`, `expected REPL input`, `trailing tokens after REPL input`, `malformed internal resolved type ...` | E0103 | parser | detailed |

An unknown escape is E0102 only in a character literal (SPEC §5.1). In a
string literal any escape other than `\n`, `\t`, `\r`, `\\` and `\"`
denotes the next character literally (SPEC §2.3), so `"\0"` is the
character `0`; `typelisp lint` reports it as `unknown-string-escape`.

A parser error handed to other code through legacy text adapters
(`parse-ast-source`, `parse-ast-expr`, `parse-ast-decl-maybe`) has no tag.
Generated declarations use the tagged parser result directly, preserving
syntax errors in macro output as parse diagnostics.

## Public source tool failures

A source tool assigns a code where it knows which operation failed. Compiler
diagnostics forwarded from loading, parsing, macro expansion, typechecking or
lowering keep their original codes and source locations. Tool-specific
messages add code information to stderr. Lint finding output, test listing
and summaries, generated docs, and diffs retain their existing formats.

| Command | Code | Public construction and forwarding sites |
| --- | --- | --- |
| `fmt` | E0601 | `fmt-run-from` reports invalid arguments, shared compile options and incompatible path/manifest selection. |
| `fmt` | E0602, E04xx | `fmt-package` reports source discovery errors and forwards manifest diagnostics. |
| `fmt` | E0603 / E0604 | `fmt-format-file` reads via `cli-tool-read-source`; `fmt-write-formatted-file` reports rewrite failures. |
| `fmt` | E0605 / E0606 | `fmt-source-error-message` reports formatter lexer/CST errors with their source location; `fmt-format-file` reports a required rewrite before printing the check diff. |
| `lint` | E0601 / E0602, E04xx | `selfhost-lint-run-from` reports config errors. `selfhost-lint-package` reports discovery and forwards manifest diagnostics. |
| `lint` | E0603 | `selfhost-lint-file` and `selfhost-lint-file-with-package-dead` read input; `selfhost-lint-unsafe-surface-lookup`, dead-code scans, and compile-manifest scans read analysis inputs via `cli-tool-read-source`. |
| `lint`, `doc`, `test` | E0604 | `cli-tool-write-report` reports a failed stdout write on stderr and exits with status 134. |
| `lint` | E0607 | `selfhost-lint-package-dead-import-paths-from-decls` reports failure to resolve the package lint graph; the per-file drivers report required typed analysis and extra-interface failures with the nested compiler diagnostic. |
| `lint` | E01xx, forwarded compiler codes, lint rule IDs | Per-file and package graph parse errors keep parser codes. `selfhost-lint-finding-diagnostic` uses the rule's existing suppression ID and remedy from `lint-rule-registry` in `lint_core.tl`. The lint rule registry owns the finding messages and fixes. |
| `doc` | E0601 / E0602, E04xx | `doc-main-default`, `doc-main-load`, `doc-main-test`, and the missing-path helpers report option/usage errors. `doc-generate-package` and `doc-test-package` report discovery errors and forward manifest, dependency and link-input diagnostics. |
| `doc` | E0603 | `doc-generate-file`, `doc-generate-html-file`, `doc-extract-file` (explicit, loaded and package graphs), `doc-test-run-file-with-roots`, and `doc-main-test` report source and batch-list read errors. `doc-generate-package-local-site` reports source digest read errors. |
| `doc` | E0604 | `doc-write-text` reports Markdown, HTML and site file write errors; `doc-ensure-directory` reports directory creation errors. |
| `doc` | E0608 and forwarded compiler codes | `doc-test-run-failure-render` reports fence extraction, expectation, target, preparation, compile, execution, status and output mismatch failures. `doc-test-public-diagnostic-render` and runnable assembly builders retain nested source codes. `doc-generate-loaded-file` and `doc_expand.tl` retain loader and generated-document expansion codes. |
| `test` | E0601 | `tltest-run-from` reports option validation; `tltest-run-config-ready`, `tltest-run-direct-with-entry`, and batch entry points report target selection errors. `tltest-host-isa-permits?` reports an unsuitable execution host. |
| `test` | E0602 / E0603 | `tltest-run-package` reports package, dependency and integration discovery failures; single-file, batch, combined and package load paths report prebuilt stdlib interface preparation failures. `tltest-run-from` reports batch-list read errors, and `tltest-scan-source-for-inline-tests?` reports required source read failures. |
| `test` | E0609 | `tltest-run-direct-with-entry` and `tltest-run-batch-run-paths-combined` report temp-directory, link and spawn errors; `tltest-harness-compile-diagnostic` codes otherwise uncoded harness compilation failures; `tltest-report-child-status` reports an abnormal child exit; `tltest-package-run-one` reports marker mismatches; integration checks/runs report missing `main`; `tltest-prepare-shuffle!` reports seed acquisition failures. |
| `test` | E0610 and forwarded compiler codes | `tltest-report-inline-failure` identifies a child run with failed assertions in ordinary and combined modes. Single-file, package, check, batch and combined source diagnostics retain their compiler codes via the driver and `tltest-render-source-diagnostic`. Package and batch context lines accompany those messages. |

The exit status follows the command's existing rules. For example, explicit
whole-file read and documentation file write failures retain status 134,
formatter checks that would reformat retain status 1, and inline test child
crashes retain status 2. Optional package doctest probes can skip files that
disappear, a combined test run can fall back to single-file mode, and a
documentation index can still be generated if its browser launch fails.
Successful operations, advisory messages and best-effort probes follow their
existing reporting paths.

## Native emission boundaries

Specialization keeps parser, evaluator and macro errors intact. Its own
argument checks run before substitution. When generating declarations, the
conflicting payload and declaration identity belong to the same diagnostic as
the original span and expansion frames. Lowering likewise forwards encoded
typechecker errors and selects its own codes at failed source-feature checks.

Native symbol admission covers invalid or reserved export names and collisions
with emitted definitions, the runtime and externs. Instruction-level failures
use the instruction span when the callee supplied only the default location.
The backend result clone copies the complete diagnostic across scratch storage.

The public `assemble` command and the assembly routes used by builds select
E0730 after the target encoder rejects input, and carry the encoder's reason
as a note. Archive member validation runs after encoding and reports its own
name or size error. Assembly input reads use E0603. Standalone object writes and
Windows batch object/result-plan writes use E0604. The Windows batch forwards
backend diagnostics with the input path before attempting COFF assembly.

The ELF and COFF serializers validate compiler-owned section IDs, alignment,
record kinds and relocation layout. Their validators return details to the
encoder. A failure on unmodified compiler-generated assembly warrants a
compiler report. Internal IR consistency checks, such as contradictory return
storage, unavailable physical mask homes and unmappable compiler-generated PIC
fixups, have no public source-remedy code. Their diagnostic category is
`internal`. Specialization's post-validation substitution count and value
checks use the same category. Successful scalar fallbacks, COFF assembly
fallback plans and speculative lowering probes produce no error code.

Native link admission and native tool exit failures remain open under #7137.

When adding a code:

1. Add its constructor and exactly one registry row in
   `src/compiler_diagnostic.tl`.
2. Assign it at the category's canonical diagnostic conversion point and pin
   representative real messages, including macro or cross-file spans where
   relevant. A typecheck code also gets a `CompilerTypecheckKind` variant, and
   every site that raises that error tags its message with it
   (`tc-kind-message`); a parse code gets a `CompilerParseKind` variant the
   same way (`parse-kind-message`). The code never depends on the wording.
3. Add `Description`, `Minimal failing example`, `Fix`, `Corrected example`
   and `See also` sections in the corresponding explain module. Add the code to its
   executable example corpus. The public transcript reads
   both programs or shell sessions directly from the rendered entry.
4. Add a public CLI or safety-corpus assertion that observes the code without
   changing JSON, LSP, or other machine-output schemas.

## Error results and generated code

Public source-facing compiler errors are `CompilerDiagnostic` values, or pass
through an adapter that keeps the path, span, category, code, labels, notes and
help. Internal parser and typechecker helpers may return `String` errors when
every caller attaches source context before the error leaves the phase.
Operational failures without a source span can be reported using the code
chosen by the command boundary.
Structured stdlib and tool errors stay domain-specific and are adapted only at
a boundary with enough context. New source-facing package, load or tool errors
use `CompilerDiagnostic` rather than a new public `Err... String` variant;
migrate one public boundary at a time, with tests that prove its path and span
survive.

A diagnostic in generated or comptime code points at the nearest concrete
source span of the generated payload. The generated origin goes into notes,
not the message: `generated identity: <key>` when the identity is known, and
`generated declaration: <item> from <generator>`. Without a concrete span, the
same notes use the phase fallback span at line 1, column 1; there are no
virtual generated file names.
