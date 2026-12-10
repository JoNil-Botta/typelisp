# Checked public-language surface

The [reviewed inventory](../tools/public-language-surface/policy.tsv) is a tab-separated table with one row per exact spelling. For example, look up `surface:ptr-read` for the raw pointer read, its typechecker site, SPEC section and caller obligation. The ID preserves case, punctuation, qualification and internal whitespace. Slot numbers and process-local intern IDs can change independently. A row can list several roles for the same spelling.

Run `scripts/check-public-language-surface.sh --emit` from a checkout to print the four compiler-derived columns. Set `TYPELISP_BIN` to the compiler under test. Without arguments the gate regenerates twice, checks the reviewed table and probes admission for Linux and Windows targets. It also exercises lexer-buffer reuse and policy mutations. Run `scripts/verify-public-language-surface.sh` with the same compiler to replay the provenance and safety fixtures.

| Field | How to read it |
| --- | --- |
| id | Portable key prefixed with `surface:`. Internal slots include diagnostic markers and even the empty spelling. |
| sites | Comma-separated recognition evidence. See the owners below. |
| unsafe_call | `unsafe-call` when the ordinary fallback classifier requires an unsafe context. |
| private_fallback | `private-fallback` for the compiler’s private fallback classifier. |
| class | `public`, `stdlib`, `compiler-private` or `transitional`. Compiler-private includes implementation-only labels in the intern tables. |
| safety | `unsafe` requires a caller obligation. `conditional` depends on the operand, overload or context. `safe` records a reviewed positive case. `unassessed` leaves the question open. |
| ordinary_source | `reachable`, `conditional`, `unavailable` or `unassessed`, in the recorded role. |
| spec | Repository path or numbered section of SPEC.md. Internal records may refer to a definition. |
| diagnostic, risk, obligation | Diagnostic family, hazard and caller obligation for unsafe or conditional operations. |
| issue, decision | Removal or admission tracker and path to any required public-language decision. A dash means no recorded value. |
| category, availability, owner | Reviewed category, evidenced target or phase, and defining repository path. Unassessed availability needs further analysis. |

The fixed and CTFE columns in `sites` come from [builtin intern tables](../src/compiler_builtin_ids.tl). CTFE table membership alone cannot establish that an expression executes at comptime. Parser entries come from the dispatch table and literal builtin slot reads in the [parser](../src/compiler_parse_core.tl). The [typechecker](../src/compiler_typecheck_core.tl) supplies late slice, process-entry, CPU and layout classifications. The inspector records direct literal unsafe-context guards by enclosing function. The builtin unsafe-call predicate also covers atomics and volatile operations without fixed intern slots.

Prelude sites identify the declaration path, target and explicit unsafe modifier. The inspector parses both runtime and core macro roots under the standard Linux and Windows target cfgs. It then parses them again with every other cfg name they test enabled, such as `compiler-backtrace` and `test`. A declaration visible only in that second parse has a `+cfg` site. LSP sites come from the language server’s [completion providers](../src/lsp_frame_core.tl). They report advertised labels, including the legacy completion for `export`. The `lsp/hover` sites are the spellings that builtin hover documents. A `ctfe/generated` site is a literal name that the [CTFE evaluator](../src/compiler_ctfe.tl) materializes in macro-expanded code. Some spellings are recognized solely to diagnose removed forms.

Recognition with a computed argument has no fixed spelling. Each enclosing function is listed in the reviewed [dynamic site ledger](../tools/public-language-surface/dynamic-sites.tsv), with the static site that covers its spellings, or `-` when the spelling comes from user code. The inspector fails on any unlisted or stale entry.

## Reviewing changes

1. Inspect the new or changed recognition evidence and update the reviewed row. Record the defining site, SPEC or defining document, visibility and safety contract. Cite the diagnostic and caller obligation for an unsafe route. Review context-sensitive roles together, including macro expansion and ordinary shadowing.
2. For every new public identity or added parser, builtin or typechecker recognition site on an existing public identity, set `decision` to a repository-relative TSV file. The eight rows each have a label and a value, in order. Use `id` for the exact key and `rationale` for the goal-pillar justification. Explain why an ordinary function, typed Lisp macro and comptime generation cannot express it. Supply repository evidence paths for `diagnostic`, `parser`, `typechecker`, `formatter`, `docs` and `lsp`. Each test or documentation file must contain the admitted spelling. Review the actual cases in those files.
3. Remove transitional identities as their migrations finish. Each needs its own numbered removal issue, not #7069. The gate compares against the base policy and rejects adding or reintroducing a transitional ID. This budget does not limit public feature count.
4. A new dynamic recognition site needs a ledger row explaining which static site covers its spellings. A compiler-private identity must not become `reachable` from ordinary source. A new row cannot leave safety, ordinary source or availability `unassessed`, and an assessed value cannot return to `unassessed`. The gate rejects these changes against the base policy.
5. Run the gate and the affected public-tool corpus. Inspect both the generated diff and ordinary-module behavior before approving a class or visibility change.

## Coverage limits

The qualified stdlib calls `comptime.error` and `comptime.comptime-error` abort macro evaluation with a diagnostic. Both are declared in [stdlib/comptime.tl](../stdlib/comptime.tl).

The seven private fallbacks resolve in ordinary source, including under a forged stdlib module header. Only the float fallbacks resolve directly inside `foreach`. Qualified and selected imports of the fallback spellings from the public wrapper modules are rejected, and lexical bindings with those spellings resolve normally. The fixture replay checks imported-body shadowing, public generated equality and vector modules, SPMD math, and CTFE using configured and embedded stdlib routes. A user macro that constructs a string-length call also resolves today. The replay tests cold and reused jobs, safe null operations, and unsafe macro expansion and callable diagnostics.

Definition-site authorization remains a compiler requirement. The [loader](../src/compiler_load.tl) owns canonical module and provider provenance, the [intern session](../src/compiler_intern_state.tl) retains macro definition identity, and the typechecker and [lowering](../src/compiler_lower.tl) own ordinary and SPMD dispatch. The [CTFE dispatcher and macros](../src/compiler_ctfe.tl), [TLCI string helpers](../src/tlci_core.tl) and [generated stdlib equality](../stdlib/eq.tl) consume the private string fallbacks. Their admission needs to share the same rule. [#11186](https://github.com/JoNil-Botta/typelisp/issues/11186) owns that enforcement.

Consumers can join the reviewed policy by stable `surface:` ID. Safety describes the typed operation's caller obligations. Reachability records where that operation resolves. For private fallbacks the gate probes and ratchets `ordinary_source` and the `foreach` component of `availability` against the base policy. For every other compiler-private row it ratchets the reviewed `ordinary_source` value. The second prelude parse enables all non-target cfg names together. A declaration that needs one cfg enabled and another disabled is outside that parse.

The [#7069](https://github.com/JoNil-Botta/typelisp/issues/7069) inventory is complete with this gate. Compiler-side enforcement that private intrinsics cannot resolve from user modules moved to [#11186](https://github.com/JoNil-Botta/typelisp/issues/11186). Backfilling the remaining `unassessed` safety and availability values row by row moved to [#7463](https://github.com/JoNil-Botta/typelisp/issues/7463). The `policy.tsv` rows and this page are the human-readable inventory; there is no second copy.
