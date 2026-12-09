# Safe-language trusted boundaries

This report describes the obligations a conforming TypeLisp implementation owes safe callers. Review it at the same revision as the compiler and libraries being shipped. Regenerate it with `scripts/verify-trusted-boundary.sh --write`.

## Audit status

| Question | Current disposition |
|---|---|
| Is the report consistent with this checkout? | The `trusted-boundary-report` gate regenerates it, resolves its marked evidence references, and compares the bytes. |
| Does every applicable operation and safe wrapper have a reviewed disposition? | **Incomplete.** 83 of 83 distinct observed operations match the surface policy. Unreviewed owners remain. Blocked proofs remain. Submitted proofs await substantive review. Other production roots remain unassessed. |
| Is the language ready for safety stabilization? | **Blocked.** Complete dispositions, resolved findings, substantive witnesses and passing gates for both supported hosts are required. |

| Required input | Coverage in this report |
|---|---|
| Source language and standard library | See the source-operation and wrapper inventories below for the available dispositions, source reachability and missing inputs. |
| Arena invalidation (#6450, #6670, #6671) | Final arena dispositions require checked owner, borrow, mark/reset and escape evidence. |
| [Optimizer and IR contracts (#7274)](https://github.com/JoNil-Botta/typelisp/issues/7274) | Partial. The address-taken, effect and fault classifiers below are available. Complete per-transform assumptions, invalidation, witnesses and target coverage still need a disposition. |
| Release evidence | Unassessed. Release review still needs exact-revision proof results and Linux and Windows gate receipts. |

## Safe-code contract

A conforming implementation rejects invalid source before lowering, takes the specified deterministic runtime trap, or produces the specified result. These are normative outcomes. The prose in the [specification](../SPEC.md), [memory model](memory-model.md), [language guide](language-guide.md) and [standard library guide](../stdlib/README.md) provides the conditions for each outcome.

| Claim ID | Safety area in SPEC | Required outcome |
|---|---|---|
| memory.bounds | Array, string, slice, and generated collection bounds | Deterministic runtime trap |
| lifetime.escape | Borrow/reference validity and arena escape | Static reject |
| alias.shared-write | Mutation through shared references | Static reject |
| race.thread | Task-thread data-race freedom | Static reject |
| abi.raw | Raw pointers, syscalls, foreign ABI assumptions, and manual arena reset | Static reject |

An unsafe context delegates particular obligations to its author. Raw access requires live, sufficiently large and aligned storage, appropriate permissions, and a valid representation. Arena reset requires that invalidated storage is no longer reachable. Atomic access requires the declared width, alignment, storage lifetime and synchronization discipline. Foreign calls require the declared ABI, valid arguments and compatible ownership on return. Ordinary type and borrow checks still apply. A safe wrapper must establish these conditions for every safe caller, including error paths.

An unsafe declaration may be called directly inside an explicit unsafe expression. Its declaration marker survives import, aliasing and expansion. A plain function value cannot carry that call obligation. The checker exercises direct calls, imported aliases, macro expansion and first-class use in [`compiler-typecheck-unsafe-decl-tests-ok?`](../src/tests/compiler_typecheck_tests.tl). Registered rejection witnesses include [`unsafe_callable_value_launder_reject`](../tests/safety/unsafe_callable_value_launder_reject.tl) and [`decls_module_env_carry_unsafe_reject`](../tests/safety/decls_module_env_carry_unsafe_reject.tl).

## Source operations and wrapper obligations

The surface policy supplies IDs of the form `surface:<exact compiler spelling>`. Its safety field classifies the operation, while ordinary-source reachability describes which code can name it. The compiler's unsafe-call predicate, parsed unsafe declarations and typechecker checks provide different kinds of evidence for the policy. See [#7069](https://github.com/JoNil-Botta/typelisp/issues/7069).

The ledger producer resolves calls and declaration identities for its checked roots. The family audits (#7464–#7470) own the proof obligations for those declarations. The producer verifier resolves inline tests under their named configurations and checks fixture and gate selectors against the checked source. The report links those records when available. Unreviewed and submitted rows both leave substantive work outstanding. Closing a decomposition tracker such as #7275 leaves each family’s findings and witnesses to be checked. See [#7463](https://github.com/JoNil-Botta/typelisp/issues/7463).

### Source operations

Identities in the [checked policy](../tools/public-language-surface/policy.tsv): 766. 673 have unassessed safety. 7 compiler-private fallback names are reachable from ordinary source. The table includes classified safety rows and private fallbacks. For every other ID, the policy supplies its compiler spelling, defining sites and ordinary-source classification.

| Surface ID | Class | Safety | Ordinary source | Evidenced route or target | Risk and obligation | Defining sites |
|---|---|---|---|---|---|---|
| `surface:CFunc` | public | conditional | conditional | parse | foreign-call / An indirect call must obey its declared ABI, pointer mode and unsafe effect. | [builtin/ctfe,lsp/hover/lsp-builtin-hover,lsp/type,parser/dispatch,parser/type](../src/compiler_parse_core.tl) |
| `surface:__tl_array-data` | compiler-private | unsafe | unassessed | parse | borrow-escape / Keep array backing storage live and prevent reallocation or conflicting access. | [parser/dispatch,parser/expression,typechecker/unsafe-context/tc-array-data-type](../src/compiler_parse_core.tl) |
| `surface:__tl_float_from_bits` | compiler-private | unassessed | reachable | unshadowed-call,foreach:reachable | - / - | [builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:__tl_float_sqrt` | compiler-private | unassessed | reachable | unshadowed-call,foreach:reachable | - / - | [builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:__tl_float_to_bits` | compiler-private | unassessed | reachable | unshadowed-call,foreach:reachable | - / - | [builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:__tl_shared_call_value` | compiler-private | safe | conditional | comptime | - / - | [ctfe/generated/ctfe-expr-shared-call1-node-with-pools](../src/compiler_ctfe.tl) |
| `surface:__tl_shared_scope_value` | compiler-private | safe | conditional | comptime | - / - | [ctfe/generated/ctfe-expr-shared-let-scope-node](../src/compiler_ctfe.tl) |
| `surface:__tl_string_eq` | compiler-private | unassessed | reachable | unshadowed-call,foreach:unavailable | - / - | [builtin/ctfe,builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:__tl_string_length` | compiler-private | unassessed | reachable | unshadowed-call,foreach:unavailable | - / - | [builtin/ctfe,builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:__tl_string_ref` | compiler-private | unassessed | reachable | unshadowed-call,foreach:unavailable | - / - | [builtin/ctfe,builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:__tl_string_to_int` | compiler-private | unassessed | reachable | unshadowed-call,foreach:unavailable | - / - | [builtin/ctfe,builtin/fixed](../src/compiler_builtin_ids.tl) |
| `surface:abort-exit` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:abort-site-word` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | runtime-diagnostic / Supply a valid diagnostic site record for the runtime ABI and keep referenced diagnostic data readable. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:abort-write-address` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:abort-write-backtrace` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:abort-write-hex` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:abort-write-site` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | runtime-diagnostic / Supply a valid diagnostic site record for the runtime ABI and keep referenced diagnostic data readable. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:arena-debug-destroy-abort` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-arena-debug,windows-x86_64+cfg:compiler-arena-debug | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:arena-debug-pool-install-abort` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-arena-debug,windows-x86_64+cfg:compiler-arena-debug | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:arena-debug-protect-abort` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-arena-debug,windows-x86_64+cfg:compiler-arena-debug | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:arena-debug-reset-abort` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-arena-debug,windows-x86_64+cfg:compiler-arena-debug | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:array-zero` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-write / Provide a live writable range with a representable end. Large ranges must be fresh storage from the immediately preceding allocation. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-add!` | public | unsafe | conditional | unshadowed-call | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |
| `surface:atomic-cas!` | public | unsafe | conditional | unshadowed-call | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |
| `surface:atomic-fetch-add!` | public | unsafe | conditional | unshadowed-call | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |
| `surface:atomic-i32-add-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i32-cas-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i32-fetch-add-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i32-load-ptr` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i32-store-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i64-add-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i64-cas-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i64-fetch-add-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i64-load-ptr` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-i64-store-ptr!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:atomic-load` | public | unsafe | conditional | unshadowed-call | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |
| `surface:atomic-store!` | public | unsafe | conditional | unshadowed-call | atomic-memory / Provide live naturally aligned storage of the supported width with appropriate read or write access for the operation. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |
| `surface:backtrace-c-string-eq?` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / The pointer must address a live NUL-terminated byte string. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-env-entry-value` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / The entry must address a live NUL-terminated environment string. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-env-value` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:backtrace-map-find` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / The map pointer and row count must describe the live backtrace map section. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-map-word` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / Every pointer argument must address live, initialized backtrace data covering each word the helper reads. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-mode` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:backtrace-render-addresses` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / Every pointer argument must address live, initialized backtrace data covering each word the helper reads. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-row-valid?` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / Every pointer argument must address live, initialized backtrace data covering each word the helper reads. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-runtime-path?` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / Every pointer argument must address live, initialized backtrace data covering each word the helper reads. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-string-range-valid?` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:backtrace-write-frame` | stdlib | unsafe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | memory-read / Every pointer argument must address live, initialized backtrace data covering each word the helper reads. | [stdlib/runtime.tl/linux-x86_64+cfg/unsafe,stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:backtrace-write-repeat` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:c-fn-check` | public | safe | unassessed | unassessed | - / - | [builtin/fixed,lsp/builtin,lsp/hover/lsp-builtin-hover](../src/compiler_builtin_ids.tl) |
| `surface:cast` | public | conditional | conditional | parse | function-address / Preserve function lifetime, ABI and calling convention when extracting an address. | [builtin/ctfe,lsp/hover/lsp-builtin-hover,lsp/keyword,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:core-macros-user-clause-fold` | stdlib | safe | conditional | linux-x86_64+cfg:test,windows-x86_64+cfg:test | - / - | [stdlib/core_macros.tl/linux-x86_64+cfg,stdlib/core_macros.tl/windows-x86_64+cfg](../stdlib/core_macros.tl) |
| `surface:core-macros-user-fold` | stdlib | safe | conditional | linux-x86_64+cfg:test,windows-x86_64+cfg:test | - / - | [stdlib/core_macros.tl/linux-x86_64+cfg,stdlib/core_macros.tl/windows-x86_64+cfg](../stdlib/core_macros.tl) |
| `surface:core-macros-user-if-fold` | stdlib | safe | conditional | linux-x86_64+cfg:test,windows-x86_64+cfg:test | - / - | [stdlib/core_macros.tl/linux-x86_64+cfg,stdlib/core_macros.tl/windows-x86_64+cfg](../stdlib/core_macros.tl) |
| `surface:deref` | public | conditional | conditional | parse | field-projection / For a raw receiver, validate the address, lifetime, alignment and access to the projected field. | [lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:div-abort-at` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | runtime-diagnostic / Supply a valid diagnostic site record for the runtime ABI and keep referenced diagnostic data readable. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:int->ptr` | public | unsafe | conditional | parse | pointer-representation / Establish provenance, alignment, address validity and access rights before use. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:mem-copy-fwd` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-copy / Provide readable and writable live byte ranges and account for forward order if they overlap. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:mem-fill8` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-write / Provide aligned live writable storage for all count times eight bytes without address overflow. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:oob-abort-at` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | runtime-diagnostic / Supply a valid diagnostic site record for the runtime ABI and keep referenced diagnostic data readable. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:os-write` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | host-call / Provide a valid descriptor and a readable buffer for the complete byte count. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:panic-abort-at` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | runtime-diagnostic / Supply a valid diagnostic site record for the runtime ABI and keep referenced diagnostic data readable. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:program-argv` | public | unsafe | conditional | unshadowed-call | process-entry / Respect the target process-entry pointer bounds, lifetime, terminator and mutability. | [builtin/ctfe,builtin/unsafe-call,lsp/builtin,typechecker/process-entry](../src/compiler_typecheck_core.tl) |
| `surface:program-envp` | public | unsafe | conditional | unshadowed-call | process-entry / Respect the target process-entry pointer bounds, lifetime, terminator and mutability. | [builtin/ctfe,builtin/unsafe-call,lsp/builtin,typechecker/process-entry](../src/compiler_typecheck_core.tl) |
| `surface:ptr->int` | public | unsafe | conditional | parse | pointer-representation / Preserve address provenance and lifetime if the integer is converted back. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:ptr-addr-of` | public | unsafe | conditional | parse | borrow-escape / Keep the addressed place live and enforce its aliasing and mutability constraints. | [builtin/ctfe,lsp/builtin,parser/dispatch,parser/expression,typechecker/unsafe-context/tc-ptr-addr-of-expr](../src/compiler_parse_core.tl) |
| `surface:ptr-arg` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | pointer-representation / Keep the passed pointer valid for its native consumer. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:ptr-cast` | public | unsafe | conditional | parse | pointer-representation / Preserve provenance and establish alignment, mutability and extent for subsequent uses. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:ptr-null` | public | safe | conditional | parse | - / - | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:ptr-null?` | public | safe | conditional | parse | - / - | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:ptr-offset` | public | unsafe | conditional | parse | pointer-arithmetic / Keep the resulting element address within the intended live allocation before use. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression,typechecker/unsafe-context/tc-infer-selected-ptr-offset](../src/compiler_parse_core.tl) |
| `surface:ptr-read` | public | unsafe | conditional | parse | memory-read / The pointer must be live, initialized and aligned for the complete pointee. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression,typechecker/unsafe-context/tc-infer-selected-ptr-read](../src/compiler_parse_core.tl) |
| `surface:ptr-write!` | public | unsafe | conditional | parse | memory-write / Provide exclusive live writable storage aligned and sized for the pointee. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression,typechecker/unsafe-context/tc-infer-selected-ptr-write](../src/compiler_parse_core.tl) |
| `surface:runtime-arena-set` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | arena-lifetime / Install a valid live arena and restore the previous thread-local arena before retirement. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-frame-pointer` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-map-begin` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-map-end` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-stack-high` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-stack-low` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-string-begin` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-backtrace-string-end` | stdlib | safe | conditional | linux-x86_64+cfg:compiler-backtrace,windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/linux-x86_64+cfg,stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-copy-bytes!` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-copy / Provide live readable source and writable destination for the byte count and obey the memcpy overlap contract. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:runtime-test-suite-begin-with-output!` | stdlib | unsafe | conditional | linux-x86_64,windows-x86_64 | memory-write / Pass zero to retain stderr output or provide a live writable mapping of the stated nonnegative byte capacity. Keep the mapping writable until the harness seals the buffer. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:runtime-windows-capture-stack-back-trace` | stdlib | unsafe | conditional | windows-x86_64+cfg:compiler-backtrace | memory-write / frames must be writable for count entries and hash must be null or writable. | [stdlib/runtime.tl/windows-x86_64+cfg/unsafe](../stdlib/runtime.tl) |
| `surface:runtime-windows-get-environment-strings` | stdlib | safe | conditional | windows-x86_64+cfg:compiler-backtrace | - / - | [stdlib/runtime.tl/windows-x86_64+cfg](../stdlib/runtime.tl) |
| `surface:runtime-windows-write-file` | stdlib | unsafe | unassessed | windows-x86_64 | host-call / Supply a valid Windows handle, readable buffer, writable count and the required ABI. | [stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:set!` | public | conditional | conditional | parse | field-projection / For a raw field store, ensure the projected field is live, writable and correctly aligned. | [builtin/ctfe,lsp/hover/lsp-builtin-hover,lsp/keyword,parser/dispatch,parser/expression](../src/compiler_parse_core.tl) |
| `surface:shift-abort-at` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | runtime-diagnostic / Supply a valid diagnostic site record for the runtime ABI and keep referenced diagnostic data readable. | [stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:str-view` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | borrow-escape / Keep the backing text live and select an in-bounds byte range for the view. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:string-concat` | transitional | conditional | unassessed | linux-x86_64,windows-x86_64 | memory-read / For the raw runtime route, each byte range must be live and initialized and all lengths and sums representable. | [builtin/ctfe,builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:string-concat3` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-read / For the raw runtime route, each byte range must be live and initialized and all lengths and sums representable. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:string-concat4` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-read / For the raw runtime route, each byte range must be live and initialized and all lengths and sums representable. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:string-concat5` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-read / For the raw runtime route, each byte range must be live and initialized and all lengths and sums representable. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:string-data` | public | unsafe | conditional | parse | borrow-escape / Keep the string backing storage live for every access through the returned pointer. | [builtin/ctfe,lsp/builtin,lsp/hover/lsp-builtin-hover,parser/dispatch,parser/expression,typechecker/unsafe-context/tc-string-data-type](../src/compiler_parse_core.tl) |
| `surface:string-from-bytes` | public | unsafe | conditional | parse | memory-read / Provide a live initialized buffer covering the supplied byte length. | [builtin/ctfe,lsp/builtin,parser/dispatch,parser/expression,typechecker/unsafe-context/tc-string-from-bytes-type](../src/compiler_parse_core.tl) |
| `surface:substring` | stdlib | unsafe | unassessed | linux-x86_64,windows-x86_64 | memory-read / The source must remain initialized and readable for the full selected byte range. | [builtin/fixed,stdlib/runtime.tl/linux-x86_64/unsafe,stdlib/runtime.tl/windows-x86_64/unsafe](../stdlib/runtime.tl) |
| `surface:syscall` | public | unsafe | conditional | unshadowed-call | host-call / Observe the target syscall ABI and uphold each kernel argument and buffer contract. | [builtin/ctfe,builtin/unsafe-call,lsp/builtin,typechecker/process-entry,typechecker/unsafe-context/tc-builtin-start,typechecker/unsafe-context/tc-syscall-type](../src/compiler_typecheck_core.tl) |
| `surface:tls-current-arena-set!` | public | unsafe | conditional | unshadowed-call | arena-lifetime / Install a valid live arena and restore the previous thread-local arena before retirement. | [builtin/fixed,builtin/unsafe-call,typechecker/unsafe-context/tc-builtin-start](../src/compiler_typecheck_core.tl) |
| `surface:volatile-load` | public | unsafe | conditional | unshadowed-call | volatile-memory / Provide live aligned storage with appropriate access rights. Volatile access supplies no synchronization. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |
| `surface:volatile-store!` | public | unsafe | conditional | unshadowed-call | volatile-memory / Provide live aligned storage with appropriate access rights. Volatile access supplies no synchronization. | [builtin/unsafe-call](../src/compiler_builtin_ids.tl) |


### Safe wrappers and unsafe declarations

The [ledger](../tools/stdlib-safety-audit/ledger.tsv) covers the import closure of [its roots](../tools/stdlib-safety-audit/roots.tl). Other production roots remain unassessed. Its `decl` and `coverage` records identify individual owners, including generated specializations.

Disposition coverage in this import closure is incomplete. Unreviewed owners remain. Blocked proofs remain. Submitted proofs await substantive review. The ledger's `coverage` records name each unreviewed owner, and each blocked or submitted proof is listed below. Submission records an obligation and witnesses. Substantive review and execution remain release requirements.

Unresolved call sites remain. Some owners have unresolved sites. Some owners have blocked call closures. The ledger's `unresolved-call` and `blocked-call-closure` records list them. An unresolved site key is a per-owner ordinal (`unknown#N`) or names a candidate declaration.

Distinct observed operations without a matching surface ID: 0.

The ledger's `proof` and `evidence` records carry the contracts, risk classes and witness selectors for each owner. A proof group covers every configuration with a listed graph profile or shared section.

| Configuration | Host | Configuration flags | Graph profile | Shared section |
|---|---|---|---|---|
| linux-0 | linux | none | linux-0 | shared linux |
| linux-1 | linux | compiler-backtrace | linux-1 | shared linux |
| linux-2 | linux | compile-profile | linux-2 | shared linux |
| linux-3 | linux | compiler-backtrace compile-profile | linux-3 | shared linux |
| linux-4 | linux | stage0-seed-bootstrap | linux-0 | shared linux |
| linux-5 | linux | compiler-backtrace stage0-seed-bootstrap | linux-1 | shared linux |
| linux-6 | linux | compile-profile stage0-seed-bootstrap | linux-2 | shared linux |
| linux-7 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap | linux-3 | shared linux |
| linux-8 | linux | compiler-build-identity | linux-0 | shared linux |
| linux-9 | linux | compiler-backtrace compiler-build-identity | linux-1 | shared linux |
| linux-10 | linux | compile-profile compiler-build-identity | linux-2 | shared linux |
| linux-11 | linux | compiler-backtrace compile-profile compiler-build-identity | linux-3 | shared linux |
| linux-12 | linux | stage0-seed-bootstrap compiler-build-identity | linux-0 | shared linux |
| linux-13 | linux | compiler-backtrace stage0-seed-bootstrap compiler-build-identity | linux-1 | shared linux |
| linux-14 | linux | compile-profile stage0-seed-bootstrap compiler-build-identity | linux-2 | shared linux |
| linux-15 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity | linux-3 | shared linux |
| linux-16 | linux | embedded-stdlib-tlci | linux-0 | shared linux |
| linux-17 | linux | compiler-backtrace embedded-stdlib-tlci | linux-1 | shared linux |
| linux-18 | linux | compile-profile embedded-stdlib-tlci | linux-2 | shared linux |
| linux-19 | linux | compiler-backtrace compile-profile embedded-stdlib-tlci | linux-3 | shared linux |
| linux-20 | linux | stage0-seed-bootstrap embedded-stdlib-tlci | linux-0 | shared linux |
| linux-21 | linux | compiler-backtrace stage0-seed-bootstrap embedded-stdlib-tlci | linux-1 | shared linux |
| linux-22 | linux | compile-profile stage0-seed-bootstrap embedded-stdlib-tlci | linux-2 | shared linux |
| linux-23 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap embedded-stdlib-tlci | linux-3 | shared linux |
| linux-24 | linux | compiler-build-identity embedded-stdlib-tlci | linux-24 | shared linux |
| linux-25 | linux | compiler-backtrace compiler-build-identity embedded-stdlib-tlci | linux-25 | shared linux |
| linux-26 | linux | compile-profile compiler-build-identity embedded-stdlib-tlci | linux-26 | shared linux |
| linux-27 | linux | compiler-backtrace compile-profile compiler-build-identity embedded-stdlib-tlci | linux-27 | shared linux |
| linux-28 | linux | stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | linux-24 | shared linux |
| linux-29 | linux | compiler-backtrace stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | linux-25 | shared linux |
| linux-30 | linux | compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | linux-26 | shared linux |
| linux-31 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | linux-27 | shared linux |
| linux-32 | linux | compiler-arena-debug | linux-32 | shared linux |
| linux-33 | linux | compiler-backtrace compiler-arena-debug | linux-33 | shared linux |
| linux-34 | linux | compile-profile compiler-arena-debug | linux-34 | shared linux |
| linux-35 | linux | compiler-backtrace compile-profile compiler-arena-debug | linux-35 | shared linux |
| linux-36 | linux | stage0-seed-bootstrap compiler-arena-debug | linux-32 | shared linux |
| linux-37 | linux | compiler-backtrace stage0-seed-bootstrap compiler-arena-debug | linux-33 | shared linux |
| linux-38 | linux | compile-profile stage0-seed-bootstrap compiler-arena-debug | linux-34 | shared linux |
| linux-39 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-arena-debug | linux-35 | shared linux |
| linux-40 | linux | compiler-build-identity compiler-arena-debug | linux-32 | shared linux |
| linux-41 | linux | compiler-backtrace compiler-build-identity compiler-arena-debug | linux-33 | shared linux |
| linux-42 | linux | compile-profile compiler-build-identity compiler-arena-debug | linux-34 | shared linux |
| linux-43 | linux | compiler-backtrace compile-profile compiler-build-identity compiler-arena-debug | linux-35 | shared linux |
| linux-44 | linux | stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | linux-32 | shared linux |
| linux-45 | linux | compiler-backtrace stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | linux-33 | shared linux |
| linux-46 | linux | compile-profile stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | linux-34 | shared linux |
| linux-47 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | linux-35 | shared linux |
| linux-48 | linux | embedded-stdlib-tlci compiler-arena-debug | linux-32 | shared linux |
| linux-49 | linux | compiler-backtrace embedded-stdlib-tlci compiler-arena-debug | linux-33 | shared linux |
| linux-50 | linux | compile-profile embedded-stdlib-tlci compiler-arena-debug | linux-34 | shared linux |
| linux-51 | linux | compiler-backtrace compile-profile embedded-stdlib-tlci compiler-arena-debug | linux-35 | shared linux |
| linux-52 | linux | stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | linux-32 | shared linux |
| linux-53 | linux | compiler-backtrace stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | linux-33 | shared linux |
| linux-54 | linux | compile-profile stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | linux-34 | shared linux |
| linux-55 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | linux-35 | shared linux |
| linux-56 | linux | compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-56 | shared linux |
| linux-57 | linux | compiler-backtrace compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-57 | shared linux |
| linux-58 | linux | compile-profile compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-58 | shared linux |
| linux-59 | linux | compiler-backtrace compile-profile compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-59 | shared linux |
| linux-60 | linux | stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-56 | shared linux |
| linux-61 | linux | compiler-backtrace stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-57 | shared linux |
| linux-62 | linux | compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-58 | shared linux |
| linux-63 | linux | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | linux-59 | shared linux |
| windows-0 | windows | none | windows-0 | shared windows |
| windows-1 | windows | compiler-backtrace | windows-1 | shared windows |
| windows-2 | windows | compile-profile | windows-2 | shared windows |
| windows-3 | windows | compiler-backtrace compile-profile | windows-3 | shared windows |
| windows-4 | windows | stage0-seed-bootstrap | windows-0 | shared windows |
| windows-5 | windows | compiler-backtrace stage0-seed-bootstrap | windows-1 | shared windows |
| windows-6 | windows | compile-profile stage0-seed-bootstrap | windows-2 | shared windows |
| windows-7 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap | windows-3 | shared windows |
| windows-8 | windows | compiler-build-identity | windows-0 | shared windows |
| windows-9 | windows | compiler-backtrace compiler-build-identity | windows-1 | shared windows |
| windows-10 | windows | compile-profile compiler-build-identity | windows-2 | shared windows |
| windows-11 | windows | compiler-backtrace compile-profile compiler-build-identity | windows-3 | shared windows |
| windows-12 | windows | stage0-seed-bootstrap compiler-build-identity | windows-0 | shared windows |
| windows-13 | windows | compiler-backtrace stage0-seed-bootstrap compiler-build-identity | windows-1 | shared windows |
| windows-14 | windows | compile-profile stage0-seed-bootstrap compiler-build-identity | windows-2 | shared windows |
| windows-15 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity | windows-3 | shared windows |
| windows-16 | windows | embedded-stdlib-tlci | windows-0 | shared windows |
| windows-17 | windows | compiler-backtrace embedded-stdlib-tlci | windows-1 | shared windows |
| windows-18 | windows | compile-profile embedded-stdlib-tlci | windows-2 | shared windows |
| windows-19 | windows | compiler-backtrace compile-profile embedded-stdlib-tlci | windows-3 | shared windows |
| windows-20 | windows | stage0-seed-bootstrap embedded-stdlib-tlci | windows-0 | shared windows |
| windows-21 | windows | compiler-backtrace stage0-seed-bootstrap embedded-stdlib-tlci | windows-1 | shared windows |
| windows-22 | windows | compile-profile stage0-seed-bootstrap embedded-stdlib-tlci | windows-2 | shared windows |
| windows-23 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap embedded-stdlib-tlci | windows-3 | shared windows |
| windows-24 | windows | compiler-build-identity embedded-stdlib-tlci | windows-24 | shared windows |
| windows-25 | windows | compiler-backtrace compiler-build-identity embedded-stdlib-tlci | windows-25 | shared windows |
| windows-26 | windows | compile-profile compiler-build-identity embedded-stdlib-tlci | windows-26 | shared windows |
| windows-27 | windows | compiler-backtrace compile-profile compiler-build-identity embedded-stdlib-tlci | windows-27 | shared windows |
| windows-28 | windows | stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | windows-24 | shared windows |
| windows-29 | windows | compiler-backtrace stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | windows-25 | shared windows |
| windows-30 | windows | compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | windows-26 | shared windows |
| windows-31 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci | windows-27 | shared windows |
| windows-32 | windows | compiler-arena-debug | windows-32 | shared windows |
| windows-33 | windows | compiler-backtrace compiler-arena-debug | windows-33 | shared windows |
| windows-34 | windows | compile-profile compiler-arena-debug | windows-34 | shared windows |
| windows-35 | windows | compiler-backtrace compile-profile compiler-arena-debug | windows-35 | shared windows |
| windows-36 | windows | stage0-seed-bootstrap compiler-arena-debug | windows-32 | shared windows |
| windows-37 | windows | compiler-backtrace stage0-seed-bootstrap compiler-arena-debug | windows-33 | shared windows |
| windows-38 | windows | compile-profile stage0-seed-bootstrap compiler-arena-debug | windows-34 | shared windows |
| windows-39 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-arena-debug | windows-35 | shared windows |
| windows-40 | windows | compiler-build-identity compiler-arena-debug | windows-32 | shared windows |
| windows-41 | windows | compiler-backtrace compiler-build-identity compiler-arena-debug | windows-33 | shared windows |
| windows-42 | windows | compile-profile compiler-build-identity compiler-arena-debug | windows-34 | shared windows |
| windows-43 | windows | compiler-backtrace compile-profile compiler-build-identity compiler-arena-debug | windows-35 | shared windows |
| windows-44 | windows | stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | windows-32 | shared windows |
| windows-45 | windows | compiler-backtrace stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | windows-33 | shared windows |
| windows-46 | windows | compile-profile stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | windows-34 | shared windows |
| windows-47 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity compiler-arena-debug | windows-35 | shared windows |
| windows-48 | windows | embedded-stdlib-tlci compiler-arena-debug | windows-32 | shared windows |
| windows-49 | windows | compiler-backtrace embedded-stdlib-tlci compiler-arena-debug | windows-33 | shared windows |
| windows-50 | windows | compile-profile embedded-stdlib-tlci compiler-arena-debug | windows-34 | shared windows |
| windows-51 | windows | compiler-backtrace compile-profile embedded-stdlib-tlci compiler-arena-debug | windows-35 | shared windows |
| windows-52 | windows | stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | windows-32 | shared windows |
| windows-53 | windows | compiler-backtrace stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | windows-33 | shared windows |
| windows-54 | windows | compile-profile stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | windows-34 | shared windows |
| windows-55 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap embedded-stdlib-tlci compiler-arena-debug | windows-35 | shared windows |
| windows-56 | windows | compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-56 | shared windows |
| windows-57 | windows | compiler-backtrace compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-57 | shared windows |
| windows-58 | windows | compile-profile compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-58 | shared windows |
| windows-59 | windows | compiler-backtrace compile-profile compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-59 | shared windows |
| windows-60 | windows | stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-56 | shared windows |
| windows-61 | windows | compiler-backtrace stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-57 | shared windows |
| windows-62 | windows | compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-58 | shared windows |
| windows-63 | windows | compiler-backtrace compile-profile stage0-seed-bootstrap compiler-build-identity embedded-stdlib-tlci compiler-arena-debug | windows-59 | shared windows |

| Proof group | Graph profiles or shared sections |
|---|---|
| G1 | shared linux, shared windows |
| G2 | shared windows |
| G3 | shared linux |
| G4 | linux-1, linux-25, linux-27, linux-3, linux-33, linux-35, linux-57, linux-59 |
| G5 | linux-1, linux-25, linux-27, linux-3, linux-33, linux-35, linux-57, linux-59, windows-1, windows-25, windows-27, windows-3, windows-33, windows-35, windows-57, windows-59 |
| G6 | linux-0, linux-1, linux-2, linux-24, linux-25, linux-26, linux-27, linux-3, linux-32, linux-33, linux-34, linux-35, linux-56, linux-57, linux-58, linux-59, windows-0, windows-1, windows-2, windows-24, windows-25, windows-26, windows-27, windows-3, windows-32, windows-33, windows-34, windows-35, windows-56, windows-57, windows-58, windows-59 |
| G7 | windows-1, windows-25, windows-27, windows-3, windows-33, windows-35, windows-57, windows-59 |
| G8 | linux-2, linux-26, linux-27, linux-3, linux-34, linux-35, linux-58, linux-59, windows-2, windows-26, windows-27, windows-3, windows-34, windows-35, windows-58, windows-59 |
| G9 | linux-32, linux-33, linux-34, linux-35, linux-56, linux-57, linux-58, linux-59, windows-32, windows-33, windows-34, windows-35, windows-56, windows-57, windows-58, windows-59 |

- `enum:stdlib.concurrency_registry/ConcurrencyShareResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.concurrency_registry/ConcurrencyTokenResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.ffi/FfiCStringCopyResult` (safe-wrapper, submitted). Applicability: G1.

- `enum:stdlib.hashmap.generated.i64.i64/BorrowedValueLookup` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.hashmap.generated.i64.i64/Entry` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.hashmap.generated.i64.i64/EntryOrInsertResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.hashmap.generated.i64.i64/GeneratedHashmapProbe` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.hashmap.generated.i64.i64/GeneratedHashmapSlotState` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.hashmap.generated.i64.i64/Lookup` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.hashmap.generated.i64.i64/RemoveResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/Result` (safe-wrapper, submitted). Applicability: G1.

- `enum:stdlib.string/ParseI64Error` (safe-wrapper, submitted). Applicability: G1.

- `enum:stdlib.string/ResultParseI64` (safe-wrapper, submitted). Applicability: G1.

- `enum:stdlib.string_utf8/BoundaryResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/CountResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/DecodeResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/EncodeIntoResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/EncodeResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/ErrorKind` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/IterNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/ReverseResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/SliceRangeResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/SliceResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.string_utf8/ValidationResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.sync.channel.generated.i64/CreateResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.sync.channel.generated.i64/RecvResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.sync.channel.generated.i64/SendResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.sync.channel.generated.i64/ShareResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.sync.mutex.generated.i64/CreateResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.sync.mutex.generated.i64/ShareResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.text_buf/TextBufChunkList` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.text_buf_borrowed/TextBufBorrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.text_buf_borrowed/TextBufBorrowedChunk` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.text_buf_borrowed/TextBufBorrowedChunkList` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.thread.generated.i64/JoinResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread.generated.i64/SpawnResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadBoxI64JoinResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadBoxI64SpawnResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadI64VecJoinResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadI64VecSpawnResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadJoinResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadSemaphoreResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadSpawnResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadStringJoinResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadStringSpawnResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadTaskJoinResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadTaskSpawnResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.thread/ThreadWaitResult` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `enum:stdlib.vector.generated.String/IntoNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.String/IterMutNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.String/IterNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.String/Pop` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.i64/IntoNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.i64/IterMutNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.i64/IterNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.i64/Pop` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.struct_0_11_LedgerToken/IntoNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.struct_0_11_LedgerToken/IterMutNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `enum:stdlib.vector.generated.struct_0_11_LedgerToken/IterNext` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.arena/tl_arena_current` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_arena_destroy` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_arena_make` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_arena_make_atomic` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_arena_make_small` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_arena_set` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_region_mark` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.arena/tl_region_reset` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `extern:stdlib.atomic/atomic-i32-add!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i32-fetch-add!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i32-load` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i32-store!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i64-add!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i64-fetch-add!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i64-load` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.atomic/atomic-i64-store!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.byte_buf/tl_bytes_view_from_str_parts` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.crypto_random/windows-compare-paths` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.crypto_random/windows-free-library` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.crypto_random/windows-get-last-error` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.crypto_random/windows-get-module-path` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.crypto_random/windows-get-proc-address-function` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.crypto_random/windows-get-system-directory` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.crypto_random/windows-load-system-library` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.env/env-arena-current` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.env/env-arena-make` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.env/env-arena-set` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.env/env-win-get-environment-strings` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.env/env-win-set-environment-variable` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.format/format-runtime-abort-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `extern:stdlib.format_writer_core/format-writer-registry-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `extern:stdlib.fs/fs-win-are-file-apis-ansi` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-close-handle` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-create-directory` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-delete-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-find-close` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-find-first-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-find-next-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-get-file-attributes-ex` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-get-file-information` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-get-last-error` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-lock-file-ex` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-move-file-ex` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-multi-byte-to-wide-char` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-nt-create-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-remove-directory` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-set-file-information` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-sleep` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-win-unlock-file-ex` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-windows-get-current-directory` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs/fs-windows-get-current-process-id` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs_rooted_windows/file-type` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs_rooted_windows/guid-path-length` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs_rooted_windows/nt-rename-information` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs_rooted_windows/open-wide` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs_rooted_windows/query-tag` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.fs_rooted_windows/volume-info` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-linux-error-word` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-close-handle` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-create-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-exit-process` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-flush-file-buffers` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-get-file-attributes` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-get-last-error` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-get-std-handle` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-read-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-set-file-pointer-ex` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-set-last-error` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-tls-alloc` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-tls-get` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-tls-set` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io/io-win-write-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io_core/io-arena-current` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io_core/io-arena-make` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io_core/io-arena-set` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.io_core/io-runtime-alloc` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.profile/alloc-live-hook` (safe-wrapper, submitted). Applicability: G1.

- `extern:stdlib.profile/alloc-peak-hook` (safe-wrapper, submitted). Applicability: G1.

- `extern:stdlib.profile/alloc-reset-peak-hook` (safe-wrapper, submitted). Applicability: G1.

- `extern:stdlib.profile/alloc-total-hook` (safe-wrapper, submitted). Applicability: G1.

- `extern:stdlib.profile/windows-query-performance-counter` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.profile/windows-query-performance-frequency` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.random/windows-get-current-process-id` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.random/windows-get-current-thread-id` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.random/windows-get-system-time-as-file-time` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.random/windows-query-performance-counter` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.runtime/array-zero` (unsafe-public-api, submitted). Applicability: G1.

- `extern:stdlib.runtime/mem-copy-fwd` (unsafe-public-api, submitted). Applicability: G1.

- `extern:stdlib.runtime/mem-fill8` (unsafe-public-api, submitted). Applicability: G1.

- `extern:stdlib.runtime/runtime-alloc` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-arena-current` (safe-wrapper, submitted). Applicability: G1.

- `extern:stdlib.runtime/runtime-arena-make-atomic` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-arena-set` (unsafe-public-api, submitted). Applicability: G1.

- `extern:stdlib.runtime/runtime-backtrace-frame-pointer` (safe-wrapper, submitted). Applicability: G4.

- `extern:stdlib.runtime/runtime-backtrace-map-begin` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-backtrace-map-end` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-backtrace-stack-high` (safe-wrapper, submitted). Applicability: G4.

- `extern:stdlib.runtime/runtime-backtrace-stack-low` (safe-wrapper, submitted). Applicability: G4.

- `extern:stdlib.runtime/runtime-backtrace-string-begin` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-backtrace-string-end` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-copy-bytes!` (unsafe-public-api, submitted). Applicability: G6.

- `extern:stdlib.runtime/runtime-windows-capture-stack-back-trace` (unsafe-public-api, blocked). Applicability: G7. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-windows-exit-process` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-windows-get-environment-strings` (safe-wrapper, blocked). Applicability: G7. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-windows-get-std-handle` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.runtime/runtime-windows-write-file` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `extern:stdlib.string/string-runtime-alloc` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.string/string-runtime-copy-bytes!` (unsafe-public-api, blocked). Applicability: G6. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.string/string-runtime-index-of-byte` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.string/tl_oob_abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.string/tl_str_view` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.sync/atomic-i64-add-ptr!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/atomic-i64-cas-ptr!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/atomic-i64-fetch-add-ptr!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/atomic-i64-load-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/atomic-i64-store-ptr!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/sync-windows-exit-process` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/sync-windows-virtual-alloc` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.sync/sync-windows-virtual-free` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.text_buf_family/text-buf-family-copy-bytes!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `extern:stdlib.thread/thread-linux-backtrace-stack-set` (unsafe-public-api, blocked). Applicability: G4. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-linux-clone` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-linux-runtime-init` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-active-processor-count` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-close-handle` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-create-semaphore` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-create-thread` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-entry` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-release-semaphore` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-switch-to-thread` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.thread/thread-windows-wait-single` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `extern:stdlib.time/windows-get-system-time-as-file-time` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.time/windows-query-performance-counter` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.time/windows-query-performance-frequency` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.time/windows-sleep` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `extern:stdlib.vector/tl_oob_abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.arena/current` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/destroy` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/destroy-safe!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/eq?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.arena/from-raw-handle` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.arena/make` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/make-atomic` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/mark` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/mark-eq?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.arena/mark-from-raw-handle` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.arena/mark-raw-handle` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.arena/phase` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/raw-handle` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.arena/rewind` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/rewind-safe!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.arena/set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `function:stdlib.atomic/i32-buffer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.atomic/i32-buffer-length` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.atomic/i64-buffer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.atomic/i64-buffer-length` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.byte_buf/append-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/append-bytes-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/append-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/append-string-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/as-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/as-mut-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/byte-buf-copy-slots-range-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-data` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-mut-data` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-mut-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-mut-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-mut-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-mut-slice-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-slice-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/bytes-to-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/check-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/clear` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/clear!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/clone-byte-buf` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/debug` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/debug-byte-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/format-write-capability` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/format-write-raw` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/format-writer-cell` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/from-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/from-array-prefix` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/from-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/from-bytes-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/from-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/from-string-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/grow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/grow-to` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/len` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.byte_buf/length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/push` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/reserve` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/str-as-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/to-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/to-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf/with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-append-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-append-array-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-append-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-append-string-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-check-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-copy-array-range-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-copy-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-finish-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-finish-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-grow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-grow-to` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-len` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.byte_buf_core/byte-buf-builder-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-push` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-reserve` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-to-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-to-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.byte_buf_core/byte-buf-builder-with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.concurrency_registry/concurrency-acquire` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-authority-address` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-authority-at-address?` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-authority-token` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-authority-token-cleanup` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-cleanup-authority-slot` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-find-free` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-issue-token` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-lock!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-acquire` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-begin-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-detach` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-field` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-generation` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-lease` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-leases` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-register-row` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-resource` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-resource-token` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-row-in-state` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-locked-row-token` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-make-table` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-owned-box-identity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-publish-resource` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-ref` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-register` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-release` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-reserve-resource` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-share` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-share-identity-token` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-share-token` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-stats` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-token-address` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-unlock!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-unreserve-resource` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.concurrency_registry/concurrency-validated-resource` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.crypto_random/fill-failure!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/fill-random!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/fill-random-with!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/linux-random-step` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/pointer-range-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/windows-bcrypt-fill` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/windows-check-bcrypt-path` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/windows-random-step` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.crypto_random/wipe!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/array-u64-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/array-u8-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/c-string-length` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/copy-c-string` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/env-getenv-ptr-windows` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/getenv-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/getenv-ptr-linux` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-control-create` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-control-slot` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-entry-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-environ` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-futex-wait` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-futex-wake-all` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-lock!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-mutate!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-nonmatching-count` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-publication-gate-pass!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-publication-gate-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-rebuild!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/linux-unlock!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/match-entry` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-join` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-join-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-join-vec-tail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-join-vec-with-separator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-join-with-separator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-list-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-split` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-split-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-split-with-separator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/path-split-with-separator-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/string-list-cons` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/string-list-from-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/string-list-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/string-list-to-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/string-list-to-vec-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/test-assert-owned-string-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/unset!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/valid-name?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/valid-value?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/var-exists?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/var-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/windows-set!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.env/windows-unset!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.eq.generated.String/eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.eq.generated.String/eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.eq.generated.i64/eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.eq.generated.i64/eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.ffi/c-bytes-alloc` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-bytes-copy!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-bytes-copy-bytes!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-bytes-interior-nul?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-bytes-required-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-string-alloc` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-string-copy!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-string-copy-bytes!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-string-interior-nul?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/c-string-required-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/cbytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/cstr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/test-assert-copy-ok` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/test-assert-interior-nul` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/test-assert-too-small` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/test-assert-u8-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/test-fail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.ffi/test-read-const-u8` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.ffi/test-read-u8` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.ffi/test-string-with-nul` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.ffi/test-write-u8!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.format/arguments-renderer-call-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/arguments-string-write-capability` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/arguments-string-write-raw` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-add` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-bit-set?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/bn-cmp` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-cmp-mul-u32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-decimal-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-div-digit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-div-u32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-from-u64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-from-u64-cap` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-low-bits-nonzero?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/bn-mul-pow10` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-mul-pow5` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-mul-u32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-norm-len` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/bn-round-shr-even` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-shl-bits` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-shr-bits` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-sub` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-zero` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/bn-zero-cap` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-builder` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-builder-after!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-builder-before!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-builder-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-byte-list-open?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-byte-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-bytes-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-entry-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-float32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-float64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-formatter-ready?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/debug-indent!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-integer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-list-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-map` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-map-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-note-result!` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/debug-pointer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-render-bytes!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-render-mut-bytes!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-render-str!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-set` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-set-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-struct` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-struct-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-tuple` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-tuple-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/debug-variant` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-apply-options` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-array-const-ptr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-char-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-copy-rendered-range!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-debug-byte-class` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/format-debug-byte-width` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/format-debug-bytes-core` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-debug-char-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-debug-checked-length-add` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-debug-hex-digit` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/format-debug-rendered-length` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-debug-source-byte` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.format/format-debug-string-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-debug-write-byte!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.format/format-debug-write-code!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.format/format-exponent-layout` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-exponent-normalize` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-f32-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-f32-debug-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-f32-exponent-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-f32-fixed-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-debug-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-exponent-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-exponent-exact` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-fixed-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-fixed-parts` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-float-parts` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-i64-exponent-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-layout` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-pointer-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-precision-count-runtime` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-rendered-display-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-u64-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-u64-digit-count` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/format-u64-exponent-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-u64-radix-core` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-u64-radix-digit-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-width-count-runtime` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-write-fill!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/format-write-layout!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/formatter-borrow` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/formatter-result` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/formatter-result-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/formatter-resume!` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/formatter-status-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/formatter-write-raw!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/formatter-write-raw-at!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/formatter-write-string!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/formatter-write-string-at!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-fixed-output-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-floor-div` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-msb-index` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.format/ftoa-pow10-u64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-render` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-render-fixed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-shortest` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-strip-zeros` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format/ftoa-zeros` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-acquire-address` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-register` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-find-free-from` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-i64-ref` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-i64-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-key-ref` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-key-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-lock!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-make-i64-table` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-make-key-table` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-registry-unlock!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-release` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.format_writer_core/format-writer-unregister` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.fs/atomic-replace-status-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/basename` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/c-string-byte` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/create-temp-dir-loop` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/current-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/current-dir-loop` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/current-dir-next-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/current-dir-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/current-dir-status-loop` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/dirname` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/extension` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-identity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-identity-from-path` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-kind-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-kind-status-no-follow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-kind-status-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-lock-acquire` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-lock-close-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-lock-open-owned` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-lock-release` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-metadata-probe` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-metadata-probe-with-links` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-size` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/file-size-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-atomic-path-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-atomic-replace` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-file-metadata-probe` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-file-size-from-data` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-find-data-name` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-finish-atomic-replace` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-last-error-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-legacy-atomic-replace` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-metadata-error-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-mkdir` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-nt-create-result-from-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-read-dir` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-read-dir-pattern` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-read-dir-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-rename` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-replace-with-info` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-rmdir` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-transient-retry-pause` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/fs-windows-unlink` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-dirent-name` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-dirent-reclen` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-file-metadata-probe` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-open-dir-owned` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-read-dir` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-read-dir-append-page!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-read-dir-status` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-flock` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-getcwd` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-getdents64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-getpid` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-mkdir` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-newfstatat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-openat` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-rename` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-rmdir` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/linux-syscall-unlink` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/metadata-read-i64-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/metadata-read-u32-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/mkdir-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/mkdir-status-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-drive-qualified?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-join` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-join-owned-pair` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-normalize` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-normalize-segment` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-normalized-escapes?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-refers-to-stdout?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-safe-relative?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-segment-vec-render` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-segment-vec-render-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-separator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-separator-char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/path-unc-anchor-end` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/process-id` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-append-bounded-entry!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-append-entry!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-bytes-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-dot-entry?` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-payload` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-split` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-split-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/read-dir-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/regular-file-matches?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/remove-dir-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/remove-dir-status-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/remove-file-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/remove-file-status-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/rename-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/rename-status-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/status-from-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/string-vector-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/string-vector-push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/temp-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/temp-root` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-atomic-replace` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-create-temp-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-create-temp-dir-in` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-current-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-file-kind` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-file-kind-no-follow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-file-metadata` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-file-metadata-no-follow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-mkdir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-mkdir-if-missing` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-read-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-read-dir-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-remove-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-remove-dir-if-exists` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-remove-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-remove-file-if-exists` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-remove-read-only-file` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/try-rename` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/windows-full-path-units` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/windows-nt-create-file-relative` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs/windows?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/close-directory!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/close-file!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/create-directory` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/create-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/directory-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/file-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/finish!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/linux-component-outcome` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted/open-root` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-acquire-directory` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-after-mkdir` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-apply-mode` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-c-string` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-close-fd-once` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-component-valid?` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-create-directory` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-create-file` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-directory-close!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-directory-close-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-directory-flush` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-directory-open?` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-directory-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-discard-fd` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-effective-user` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-directory` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-directory-after-close` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-file` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-file-after-close` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-guard` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-guard-after-close` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-read-file` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-failed-read-file-after-close` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-fd-source-snapshot` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-file-close!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-file-close-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-file-finish!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-file-finish-with-source-permissions!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-file-open?` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-file-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-flush-directory-fd` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-flush-fd` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-acquire` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-close-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-locked?` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-release!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-revalidate` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-sidecar-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-state-cleanup` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-state-new` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-state-read` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-guard-state-write!` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-open-root` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-ptr-arg` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-close` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-directory-fsync` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-fchmod` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-fstat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-fsync` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-guard-openat2` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-lock` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-mkdirat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-openat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-openat2` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-read` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-renameat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-renameat2-noreplace` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-reopen-directory-at2` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-reopenat2` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-rewind` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-rmdirat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-unlinkat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-unlock` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-raw-write` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-check-length` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-chunk!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-close!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-close-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-into!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-metadata` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-open?` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-result` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-rewind!` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-read-file-source-snapshot` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-remove-empty-directory` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-rename-no-replace` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-rename-replace` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-reopen-directory` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-reopen-file` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-root-path-valid?` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-source-compare` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-source-revalidate` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-source-snapshot-from-stat` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-stage-ownership` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-stat-i64` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-stat-u32` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-stat-u64` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-state-cleanup` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-state-close-result` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-state-new` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-state-new-after-close` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-state-read` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-state-write!` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-unlink-entry` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-verify-kind` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-verify-stage-mode` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_linux/linux-rooted-write-all` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/acquire-child` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/admit` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/close-directory!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/close-file!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/close-reader!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/close-state!` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/create-directory` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/create-file` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/directory-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/dispose-child!` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/drop-state` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/file-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/finish!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/flush-handle` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/local-publication-volume?` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/new-state` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/open-reader` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/open-root` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/read-into!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/reader-status` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/remove-directory!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/remove-file!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/rename-child!` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/rename-directory!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/rename-file!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/rewind!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/verify-kind` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/wide-name` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/write-chunk` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/write-contents` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.fs_rooted_windows/write-file!` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.hash.generated.i64/hash` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/bool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/combine` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/combine-normalized` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/key-bool-eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/key-char-eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/key-i64-eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/key-string-eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/modulus` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/multiplier` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/normalize` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hash/string-key` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/borrowed-value-found` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/borrowed-value-found?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/borrowed-value-missing` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/capacity-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/clear-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/clone-map` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/contains-borrowed?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/contains?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/deleted` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/entry-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/entry-or-insert-inserted?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/entry-or-insert-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/entry-or-insert-value-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/entry-value-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/find-index` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/get-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/get-mut-entry` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/get-mut-entry-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/get-value-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/get-value-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/grow!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/growth-limit-for` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/hash-key` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.hashmap.generated.i64.i64/insert-if-absent-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/insert-or-update-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/insert-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/is-empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/key-eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/len` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/lookup-value-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/mark-occupied-tombstone!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/mut-entry-present?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/mut-entry-set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/mut-entry-value-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/needs-grow?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/next-occupied` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/probe` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/publish-occupied!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/remove-borrowed-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/remove-ok?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/remove-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/round-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/set-occupied-value!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/slot-index` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.hashmap.generated.i64.i64/slot-value-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap.generated.i64.i64/with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap/aggregate-key-descriptor-key` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap/i64-key-descriptor-key` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.hashmap/string-key-descriptor-key` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.io/append-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/append-file-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/arg` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/c-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/c-string-length` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/copy-c-string` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/copy-path` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.io/error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/error-from-label` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/error-from-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/error-message` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-close` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-close-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-exists-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-exists?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-flush` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-flush-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-nonempty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-open` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-open-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-read-chunk` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-read-chunk-bytes` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-read-chunk-eof?` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-read-chunk-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-seek` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-write` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/file-write-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/format-stderr-write-piece!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/format-stderr-write-raw` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/format-stdio-write-piece!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/format-stdout-write-piece!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/format-stdout-write-raw` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/format-write-raw-FileHandle` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/invalid-path-error` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.io/io-windows-access` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-close` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-error-index-for-write` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-exit` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-fd-handle` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-flush` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-lseek` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-open` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-open-descriptor` (safe-wrapper, submitted). Applicability: G2.

- `function:stdlib.io/io-windows-published-error-index` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-read` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/io-windows-write` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/last-error-code` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-exit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-ptr-arg` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-access` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-fsync` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-lseek` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-open` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-read` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/linux-syscall-write` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/panic` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-access` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-exit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-flush` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-lseek` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-open` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-read` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/platform-write` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/print-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/read-fd-to-byte-buf` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/read-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/read-file-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/read-file-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/read-stdin-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/read-stdin-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/set-error-code` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/stderr-write` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/stderr-write-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/stdin-read-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/stdin-read-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/stdout-write` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/stdout-write-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/string-const-ptr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/try-append-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/try-file-exists?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/try-read-fd-to-byte-buf` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/try-read-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/try-write-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-all-fd-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-bytes-fd-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-file-failure-message` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-file-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-path-status` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-bool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-f32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-f64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-piece` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-signed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-print-unsigned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io/write-string-fd-status` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_caller_result/read-file-or-borrowed-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_caller_result/read-file-or-owned-result-like` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_caller_result/read-file-or-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_caller_result/read-file-or-result-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-alloc-handle!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-bool-ref` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-bool-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-byte-buf-ref` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-byte-buf-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-eofs-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-fds-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-handle-clear!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-i64-ref` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-i64-set!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-last-bytes-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-last-ready-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-modes-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-ptr-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-states-ptr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.io_core/io-file-table-init!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.json/char-code` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.json/char-code-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/char-code-eq-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/clone-json` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/clone-json-member` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/clone-json-member-seq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/clone-json-seq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/codepoint-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/composite-item-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/consume-digits` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/control-escape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/digit-at?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/digit-code?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.json/escape-char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/escape-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/f32->number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/f32->number-text` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/f64->number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/f64->number-text` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/hex-value` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.json/i64->number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-concat` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-cons` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-count-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-get-index` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-get-index-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-rest` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/list-reverse` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-cons` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-count-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-get-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-get-value-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-list-reverse` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/member-vec-to-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number->f32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number->f64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number->i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number->u64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-decimal-f64-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-digit-value` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.json/number-digits-gt-limit?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-exponent-code?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.json/number-i64-range?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-integer-text?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-owned->i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-owned->u64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-shape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-text-result->json` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/number-validated-text` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/object-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/object-get-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/object-get-value-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/object-get-value-owned-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-escape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-keyword` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-object` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-unicode-escape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/parse-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/skip-ws` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/space-code?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.json/stdlib-inline-test-assert-bool-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-codepoint` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-f64-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-found-number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-i64-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-json-f32-as-f64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-json-f32-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-json-f64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-json-f64-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-json-number-text` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-missing` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-owned-string-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-array-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-escape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-object-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-value-bool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-parse-value-number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-assert-true` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-char-code-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-char-code-eq-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-consume-digits` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-digit-at?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-escape-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-escaped` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-member-list-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-nested` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-number-f32` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-number-f64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-numbers` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-object-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-array` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-escape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-keyword` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-object` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-unicode-escape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-parse-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-prefix-at?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stdlib-inline-test-skip-ws` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/string-prefix-at?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-list-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-list-into-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-list-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-members` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-members-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-members-into-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-members-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/stringify-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/u64->number` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/unicode-code-unit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/unicode-escape-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.json/vec-to-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.msvc/auto-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/configured-result` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/dir-exists-owned?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/env-or-default-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/env-or-empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/env-or-empty-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-on-path` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-sdk` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-sdk-in-root` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-sdk-roots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-tool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-tool-auto` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-tool-configured` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-toolset` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-toolset-in-parent` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/find-toolset-parents` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/host-windows?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-exists-owned?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-exists?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-join` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-join3` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-join4` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-join5` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-join6` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-list-join2-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-list-join3-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-list-join3-with-tail-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-list-join4-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-list-join4-with-tail-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/path-list-prepend-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/program-files` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/program-files-x86` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-candidate-newer?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-include-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-root-candidates` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-scan-entries` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-ucrt-lib-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-um-lib-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-version-root` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/sdk-version-usable?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/search-dirs` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/search-dirs-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/search-dirs-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/search-dirs-vec-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/search-dirs-vec-owned-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/supported-target?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-assert-sdk-scan` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-assert-string-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-candidates-main` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-make-sdk-version` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-make-toolset-version` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-mkdir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-mkdir-sdk-version-roots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-mkdir-toolset-bin` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-sdk-scan-main` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-toolset-find-main` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-toolset-fixture-main` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-toolset-read-dir-main` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-toolset-scan-entries-main` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/test-write` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/tool-executable` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/tool-include` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/tool-lib` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/tool-path` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/tool-process-env` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/tool-process-env-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/toolset-bin-dir` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/toolset-candidate-newer?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/toolset-parent-candidates` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/toolset-scan-entries` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/toolset-tool-path` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/version-greater-owned?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/version-read-segment` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.msvc/vs-toolset-parent` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.net.http_head_codec/append-request-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/apply-content-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/apply-response-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/apply-trailer-names` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/apply-transfer-encoding` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/byte-range-eq-ascii-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/bytes-eq-ascii-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/canonicalize-content-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/connection-option-forbidden?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/emit-request-head` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/field-value-offset` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/name-eq-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/parse-status-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/process-completed-response-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/request-field-replaced?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/request-output-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/response-parser-feed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/serialize-request-head` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/skip-ows` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/skip-token` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/skip-transfer-quoted-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/validate-connection-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/validate-request-field-shape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/validate-request-headers` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_head_codec/validate-request-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer/process-completed-response-trailer-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer/response-trailer-declared-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer/response-trailer-parser-feed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer/response-trailer-parser-new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/clone-http-trailer-policy` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/clone-http-trailer-policy-entry` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-field-disposition` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-name-forbidden-bytes?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-name-forbidden?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-name-normalized?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-name-seen-before?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-name-syntax-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-policy-add` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-policy-find` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-policy-find-unchecked` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/trailer-policy-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/validate-request-trailer-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/validate-response-trailer-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_trailer_policy/validate-trailer-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/bytes-eq-ascii-case` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-chunked-authorization` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-header-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-header-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-header-name-set` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-header-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-headers` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-reason` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/clone-http-request-body-plan` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/copy-byte-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/copy-field-line-parts` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/head-limits-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-bytes-known-sensitive?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-known-sensitive?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-set-add` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-set-contains?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-set-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-name-set-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/header-value-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/headers-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/headers-find` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/method-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/reason-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/request-target-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/validate-field-line` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/validate-field-line-parts` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/validate-field-parts` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.http_types/validate-typed-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/ip-from-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/ip-to-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/ipv4-from-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/ipv4-to-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/ipv6-from-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/ipv6-to-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/parse-ip` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/parse-ipv4` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/parse-ipv4-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/parse-ipv6` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/parse-ipv6-part` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.net.ip/range-has-dot?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.process/apply-capture-limits` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/args-append` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/args-cons` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/args-copy-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/args-from-string-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/args-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/capture-sizes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/clone-process-command` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/clone-process-env-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/clone-process-env-policy` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/clone-process-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/clone-process-maybe-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/clone-process-string-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-argv` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-env` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-env-policy` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-executable` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-from-argv-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-arg` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-args` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-args-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-argv-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-env` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-env-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-exact-env` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/command-with-exact-env-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-cons` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-copy-into` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-name-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-step` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-value-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-append!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-to-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-to-list-fill` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-validation-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-validation-error-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/env-vec-with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/inherit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/output` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/output-mask-shared-writes` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/output-stderr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/output-stdout` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/output-with-creation-mask` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/process-checked-count-add` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/process-child-authority-cleanup` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/result-output-eq?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/result-stderr-nonempty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/run` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/runtime-args` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/runtime-args-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/runtime-command` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/runtime-command-env` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/runtime-env` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/runtime-env-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/start` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/start-bounded` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/start-contained` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/start-test-harness` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/string-step` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/terminate-and-wait` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/terminate-and-wait-capture` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/test-env-dense-api` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/wait` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/wait-for` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.process/wait-for-capture` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil/typelisp#7469.

- `function:stdlib.profile/alloc-live` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.profile/alloc-peak` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.profile/alloc-reset-peak` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.profile/alloc-total` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.profile/compile-wide-peak-current` (safe-wrapper, submitted). Applicability: G8.

- `function:stdlib.profile/compile-wide-peak-finish!` (safe-wrapper, submitted). Applicability: G8.

- `function:stdlib.profile/compile-wide-peak-note!` (safe-wrapper, submitted). Applicability: G8.

- `function:stdlib.profile/compile-wide-peak-start!` (safe-wrapper, submitted). Applicability: G8.

- `function:stdlib.profile/linux-now-ms` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/linux-now-ticks` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/linux-ticks-per-second` (safe-wrapper, submitted). Applicability: G3.

- `function:stdlib.profile/now-ms` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/now-ticks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/test-allocation` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.profile/test-assert` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/test-fail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/ticks-per-second` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/windows-now-ms` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/windows-now-ticks` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.profile/windows-ticks-per-second` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.random/from-system` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/linux-syscall-getrandom` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/linux-system-seed` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/system-seed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-bounded-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-bounded-ok` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-bounded-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-i64-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-owned-string-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-sequence-from-one` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-system-seed-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-system-seed-ok` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-true` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-weighted-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-assert-weighted-ok` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-weighted-negative-vector` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-weighted-vector-fixture` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/test-weighted-zero-vector` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.random/windows-system-seed` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.runtime/abort-exit` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-site-word` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/abort-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-address` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-backtrace` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-decimal` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-hex` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-negative-decimal` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-signed-decimal` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-site` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/abort-write-word` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/arena-debug-destroy-abort` (safe-wrapper, blocked). Applicability: G9. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/arena-debug-pool-install-abort` (safe-wrapper, blocked). Applicability: G9. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/arena-debug-protect-abort` (safe-wrapper, blocked). Applicability: G9. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/arena-debug-reset-abort` (safe-wrapper, blocked). Applicability: G9. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/atomic-i32-add-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i32-cas-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i32-fetch-add-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i32-load-ptr` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i32-store-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i64-add-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i64-cas-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i64-fetch-add-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i64-load-ptr` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/atomic-i64-store-ptr!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/backtrace-c-string-eq?` (unsafe-public-api, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/backtrace-env-entry-value` (unsafe-public-api, submitted). Applicability: G5.

- `function:stdlib.runtime/backtrace-env-value` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/backtrace-map-find` (unsafe-public-api, submitted). Applicability: G5.

- `function:stdlib.runtime/backtrace-map-word` (unsafe-public-api, submitted). Applicability: G5.

- `function:stdlib.runtime/backtrace-mode` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/backtrace-render-addresses` (unsafe-public-api, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/backtrace-row-valid?` (unsafe-public-api, submitted). Applicability: G5.

- `function:stdlib.runtime/backtrace-runtime-path?` (unsafe-public-api, submitted). Applicability: G5.

- `function:stdlib.runtime/backtrace-string-range-valid?` (safe-wrapper, submitted). Applicability: G5.

- `function:stdlib.runtime/backtrace-write-frame` (unsafe-public-api, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/backtrace-write-repeat` (safe-wrapper, blocked). Applicability: G5. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/c-function-null-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/div-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/div-abort-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/int-to-string` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/oob-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/oob-abort-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/oom-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/os-exit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/os-write` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/panic-abort-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/ptr-arg` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/region-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-assertion-failure!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-case-begin!` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-case-finish!` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-output-byte-count` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-output-exceeded?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-output-lock!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-output-unlock!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-seal-output!` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-suite-begin!` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-suite-begin-with-output!` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/runtime-test-suite-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-suite-finish-counts` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-suite-finish-with-skips` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-test-write-output!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/runtime-windows-fd-handle` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/shift-abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/shift-abort-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/str-view` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/str-view-arena-get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.runtime/string-concat` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/string-concat3` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/string-concat4` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/string-concat5` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/string-length` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.runtime/substring` (unsafe-public-api, submitted). Applicability: G1.

- `function:stdlib.runtime/windows-allocation-abort` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7464.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/decode` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/encode` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/encode-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/error-or` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/from-json` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/is-ok?` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/to-json` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.serialize.generated.stdlib.json.struct_0_15_AuditJsonRecord/value-or` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.serialize/copy-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `function:stdlib.string/>int` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/append` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/char-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/char-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat-all` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat3` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat3-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat4` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat4-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat5` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/concat5-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/contains` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/contains-char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/copy` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/index-of-byte` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/int->string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/int->string-negative-digit-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/int->string-write-byte!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/int->string-write-negative-digits!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/is-char-whitespace` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/is-string-prefix-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/parse-i64` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.string/replace` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/slice` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/slice-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/str-copy-borrowed-bytes-into` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/str-copy-bytes-into` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/str-copy-owned-bytes-into` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/string-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/string-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/string=?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/substring` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/substring-bounds-check` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/substring-copy-checked` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/substring-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/trim` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/trim-left` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/trim-left-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/trim-right` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/trim-right-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string/trim-view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/boundary-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/decode-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/decode-before` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/decode-prefix-at` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/encode` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/encode-scalar` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/error-kind-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/next-back` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/slice` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/slice-range` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.string_utf8/validate` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.sync.channel.generated.i64/close` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/create` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/family` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/load-raw` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/max-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/raw-field-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/recv` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/send` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/share` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.channel.generated.i64/store-raw!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/add!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/close` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/create` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/create-initial-ok?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/create-initial-or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/family` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/load-raw` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/lock` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/raw-field-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/register-initial` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/replace!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/share` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/store-raw!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/unlock-grant` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync.mutex.generated.i64/value-slot` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/abort` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/addr->mut-i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/addr-slot->i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/addr-slot->mut-i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/atomic-i64-add!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/atomic-i64-cas!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/atomic-i64-fetch-add!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/atomic-i64-load` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/atomic-i64-store!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-commit` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-dispose` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-fault?` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-new-semaphore` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-post` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-register` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-reserve` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-restore` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-wait` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/channel-wait-step` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-allocate` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-guard-payload` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-holder-cell-locked` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-lock-grant` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-register` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-token-at` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/mutex-unlock-grant` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/read-i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/runtime-alloc` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/runtime-free` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/semaphore` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/semaphore-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/semaphore-post` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/semaphore-wait` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/test-assert` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/test-fail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.sync/write-i64!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.text_buf/append` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/append-buffer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/append-char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/append-int` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/batched-write-threshold` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/char-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/chunk-cons` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/chunk-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/chunk-list-concat` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/chunks-fill-array-rev` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/clear` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/clear-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/clone-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/clone-text-buf` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/copy-chunk-into` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/fill-rev-into` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/format-write-capability` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/format-write-raw` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/format-writer-cell` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/int-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/render` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/render-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/render-small-chunk-limit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/reset` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/text-buf-empty-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/text-buf-store-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/text-buf-store-commit-slow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/text-buf-store-copy-and-commit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/text-buf-store-new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/text-buf-store-string-stride` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/write-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf/write-file` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-buffer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-char` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-char-supported?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-copy` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-slice` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-slice-chunks` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/append-slice-unchecked` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/chunk-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/chunk-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/chunk-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/chunks-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/chunks-to-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/clone-text-buf-borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/clone-text-buf-borrowed-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/copy-byte-range-into` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/empty-like` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/render` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/single` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/slice-valid?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/test-fail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/test-render` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-append-buffer-dense` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-append-tail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-copy-prefix` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-copy-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-empty-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-empty-owned-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-render-chunks` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-render-list` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-tail-end` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_borrowed/text-buf-borrowed-view` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_family/text-buf-family-arena-owner-root` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.text_buf_family/text-buf-family-string-stride` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.thread.generated.i64/join` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread.generated.i64/join-value-or` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.thread.generated.i64/spawn` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread.generated.i64/wait-for` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/addr->mut-i32` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/addr->mut-i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/addr->mut-i64-vec` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/addr->mut-string` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/array-i64-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/array-i64-vec-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/array-string-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/array-u64-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/array-u8-addr` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/count-affinity-bytes` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/count-byte-bits` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/default-worker-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/handle-spawn-bool` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/handle-spawn-i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/handle-spawn-unit` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/i64-vec-copy` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/join` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/join-box-i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/join-i64-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/join-result-value-or` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.thread/join-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-child-entry` (unsafe-public-api, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-child-main` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-clone-flags` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-default-worker-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-exit-current` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-futex-wait` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-futex-wait-for` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-futex-wake` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-join` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-monotonic-ms` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-spawn` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-spawn-protected` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-stack-unmap` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-wait-for` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-wait-i32-change` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/linux-wait-retry?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/read-i32` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/read-i64` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/read-i64-vec` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/read-string` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/semaphore-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/semaphore-create` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/semaphore-create-handle-or` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/semaphore-post` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/semaphore-wait` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-box-i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-i64-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-result-clear-tid-addr-or` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-result-handle-or` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-result-ok?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-result-result-addr-or` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-result-thread-or` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/spawn-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-acquire` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-close` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-join` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-locked-row` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-spawn` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-wait-for` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/task-yield` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/test-assert` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/test-assert-i64-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/test-assert-semaphore-err` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/test-fail` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/thread-windows-default-worker-count` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/thread-windows-join` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/thread-windows-spawn` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/thread-windows-start-native` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/thread-windows-wait-for` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/thread-windows-wait-started` (unsafe-public-api, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/wait-for` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/wait-for-box-i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/wait-for-i64-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/wait-for-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/write-i32!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/write-i64!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/write-i64-vec!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.thread/write-string!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `function:stdlib.time/linux-clock-ms` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/linux-sleep-ms` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/monotonic-ms` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/sleep-ms` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/test-assert-result-error-shape` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/test-assert-string-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/test-assert-unit-error` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/timespec-from-ms!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/timespec-ms` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.time/unix-ms` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/windows-monotonic-ms` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/windows-sleep-ms` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.time/windows-unix-ms` (safe-wrapper, blocked). Applicability: G2. Issue: JoNil-Botta/typelisp#7468.

- `function:stdlib.vector.generated.String/allocate-slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/clone-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/contains?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/copy-from-slice!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/copy-range!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/eq-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/fold` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/fold-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/from-slice` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/grow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/into-iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/into-live-slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/into-next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/is-empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/iterator-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/last` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/len` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/len-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/map` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/map-build-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/map-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/next-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/pop-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/push-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/reverse-range!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/reverse-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/set-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/slots-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/view-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.String/with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/allocate-slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/capacity` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.vector.generated.core.i64/copy-range!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/grow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/len` (safe-wrapper, submitted). Applicability: G1.

- `function:stdlib.vector.generated.core.i64/new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/push-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/set-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/view-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.core.i64/with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/allocate-slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/clone-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/contains?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/copy-from-slice!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/copy-range!` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/eq-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/fold` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/fold-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/from-slice` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/get` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/grow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/into-iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/into-live-slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/into-next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/is-empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/iterator-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/last` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/len` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/len-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/map` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/map-build-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/map-from` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/next-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/pop-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/push-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/reverse-range!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/reverse-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/set-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/slots-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/view-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.i64/with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/cleanup-into-iter-state` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/cleanup-slot-state` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/into-iter-state-null?` (unsafe-public-api, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/into-iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/into-next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/into-remaining-len` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/is-empty?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/iterator` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/iterator-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/len` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/new` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/next-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/push-owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/push-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/set-ref!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/slots` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/view` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/view-mut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `function:stdlib.vector.generated.struct_0_11_LedgerToken/with-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.core_macros/+=` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/-=` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/__tl-box-place` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/__tl-clone-out` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/__tl-project-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/__tl-project-field-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/__tl-project-set-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/__tl-project-set-field-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/all?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/and` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/any?` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/cond` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/for` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/or` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/unless` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.core_macros/when` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `macro:stdlib.eq/enum-eq-dispatch` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/enum-eq-payloads` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/eq-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/eq-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/gen` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/gen-named` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/inline-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/inline-fixed-array-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/owner-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/owner-hook-call` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/owner-hook-name` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/struct-eq-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.eq/tuple-eq-elements` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.format/args` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-arguments!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-box-element!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-builder-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-builder-render!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-child!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-child-dispatch!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-child-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-list-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-map-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-owner-call!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-owner-dispatch!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-projection!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-registered!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-registration-call!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-render-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-set-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-struct-field!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/debug-tuple-entry!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-arguments-materialize` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-arguments-package` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-arguments-render-at!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-arguments-render-at-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-classified-call` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-classify-precision` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-classify-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-classify-width` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-count-resolved` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-debug-at!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-debug-root-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-direct-hook-call-at!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-direct-hook-materialize` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-expand` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-expand-arguments-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-expand-call` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-materialize-at!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-parse` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-select-plain-template` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-stream-direct-owner-at-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-stream-plan!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-stream-value-at!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-stream-value-at-default-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-stream-value-at-resolved!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-value-resolved` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-write-callback-dispatch` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-write-expand` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/format-write-literal-callback` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/named` (safe-wrapper, submitted). Applicability: G1.

- `macro:stdlib.format/write!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format/writeln!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.format_writer_core/format-writer-key` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.hash/enum-hash-dispatch` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/enum-hash-payloads` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/gen` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/gen-named` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/hash` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/hash-ref` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/hash-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/inline-fixed-array-hash` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/inline-hash` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/owner-hash` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/struct-hash-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hash/tuple-hash-elements` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap.generated.i64.i64/entry-or-insert!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap.generated.i64.i64/insert!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap.generated.i64.i64/insert-if-absent!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap.generated.i64.i64/insert-or-update!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap.generated.i64.i64/remove!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap.generated.i64.i64/remove-borrowed!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.hashmap/hashmap` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.io/array-const-ptr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/array-ptr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/eprint` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/eprintln` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/print` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/print-default-to-fd` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/print-format` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/print-positional-to-fd` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/print-to-fd` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/print-to-fd-resolved` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/println` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/println-to-fd` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.io/println-to-fd-resolved` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `macro:stdlib.json/checked-live-prefix-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/decode-bool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/decode-float` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/decode-int` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/decode-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/encode-bool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/encode-float` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/encode-int` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/encode-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/expect-object` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/extra-decls` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/field-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/object-empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/object-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/object-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/sequence-element` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/sequence-element-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/sequence-empty` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/sequence-finish` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.json/sequence-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/array-fixed-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/decode-enum-payload-items` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/decode-enum-variants` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/decode-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/decode-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/decode-tuple-items` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/decode-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/encode-enum-dispatch` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/encode-enum-payload-elements` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/encode-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/encode-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/encode-tuple-elements` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/encode-value` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/enum-source-import` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/nested-import-for-type` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/nested-imports` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/nested-imports-for-enum` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/nested-imports-for-enum-payloads` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/nested-imports-for-tuple` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.serialize/serialize` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `macro:stdlib.string/string-bytes-copy!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.string/string-bytes-eq` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.sync/channel` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `macro:stdlib.sync/mutex` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `macro:stdlib.text_buf/append!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf/append-char!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf/append-int!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf/clear!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf/reset!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf_borrowed/borrowed` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf_family/owned` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf_family/text-buf-owned-store-commit!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.text_buf_family/text-buf-owned-store-write!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.thread/handle` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `macro:stdlib.vector.generated.String/pop!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.String/push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.String/reverse!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.String/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.core.enum_13_stdlibZ2ejson4_Json/push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.core.enum_13_stdlibZ2ejson4_Json/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.core.i64/push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.core.i64/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.core.struct_13_stdlibZ2ejson10_JsonMember/push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.core.struct_13_stdlibZ2ejson10_JsonMember/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.i64/pop!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.i64/push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.i64/reverse!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.i64/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.struct_0_11_LedgerToken/push!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector.generated.struct_0_11_LedgerToken/set!` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `macro:stdlib.vector/vector` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.arena/Arena` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `struct:stdlib.arena/ArenaMark` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7465.

- `struct:stdlib.arena/ArenaPhase` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#6450.

- `struct:stdlib.atomic/AtomicI32Buffer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.atomic/AtomicI64Buffer` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.byte_buf/ByteBuf` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.byte_buf_core/ByteBufBuilder` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.concurrency_registry/ConcurrencyAuthority` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.concurrency_registry/ConcurrencyBoxIdentity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.concurrency_registry/ConcurrencyClaim` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.concurrency_registry/ConcurrencyLease` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.concurrency_registry/ConcurrencyStats` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.hashmap.generated.i64.i64/GeneratedHashmapSlot` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.hashmap.generated.i64.i64/Map` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.hashmap.generated.i64.i64/MutEntry` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.string_utf8/DecodeError` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.string_utf8/Iter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.string_utf8/UnicodeScalar` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.sync.channel.generated.i64/Channel` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.sync.mutex.generated.i64/Guard` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.sync.mutex.generated.i64/Mutex` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.sync/ChannelPollFd` (safe-wrapper, blocked). Applicability: G3. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.text_buf/TextBuf` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.text_buf/TextBufStringStore` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.thread.generated.i64/Handle` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.thread/Thread` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.thread/ThreadBoxI64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.thread/ThreadI64Vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.thread/ThreadSemaphore` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.thread/ThreadString` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `struct:stdlib.vector.generated.String/IntoIter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.String/Iter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.String/IterMut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.String/Vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.core.i64/Vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.i64/IntoIter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.i64/Iter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.i64/IterMut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.i64/Vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.struct_0_11_LedgerToken/IntoIter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.struct_0_11_LedgerToken/IntoIterState` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.struct_0_11_LedgerToken/Iter` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.struct_0_11_LedgerToken/IterMut` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.struct_0_11_LedgerToken/SlotState` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `struct:stdlib.vector.generated.struct_0_11_LedgerToken/Vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `value:stdlib.concurrency_registry/concurrency-authority-box-address` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-authority-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-authority-generation` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-authority-next` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-authority-resource-generation` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-authority-resource-slot` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-authority-state` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-family-semaphore` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-family-thread` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-lock` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-max-authority-generation` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-max-resource-generation` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-next-authority` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-next-resource` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-authority-head` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-family` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-field-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-fields` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-generation` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-leases` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.concurrency_registry/concurrency-resource-state` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.env/env-linux-control-addr` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `value:stdlib.env/env-linux-persistent-arena` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7468.

- `value:stdlib.format_writer_core/format-writer-registry-addresses` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `value:stdlib.format_writer_core/format-writer-registry-generations` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `value:stdlib.format_writer_core/format-writer-registry-keys` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `value:stdlib.format_writer_core/format-writer-registry-states` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7467.

- `value:stdlib.profile/compile-wide-peak-active` (safe-wrapper, submitted). Applicability: G8.

- `value:stdlib.profile/compile-wide-peak-best` (safe-wrapper, submitted). Applicability: G8.

- `value:stdlib.profile/compile-wide-peak-start-live` (safe-wrapper, submitted). Applicability: G8.

- `value:stdlib.runtime/runtime-str-view-arena` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `value:stdlib.runtime/runtime-test-case-failed` (safe-wrapper, submitted). Applicability: G1.

- `value:stdlib.runtime/runtime-test-failed-count` (safe-wrapper, submitted). Applicability: G1.

- `value:stdlib.runtime/runtime-test-output-address` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `value:stdlib.runtime/runtime-test-output-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `value:stdlib.runtime/runtime-test-output-length` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `value:stdlib.runtime/runtime-test-output-lock` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `value:stdlib.runtime/runtime-test-output-overflow` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7464.

- `value:stdlib.runtime/runtime-test-suite-active` (safe-wrapper, submitted). Applicability: G1.

- `value:stdlib.sync.channel.generated.i64/family-marker` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync.mutex.generated.i64/family-marker` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/channel-max-capacity` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/mutex-cell-bytes-slot` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/mutex-cell-grant-slot` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/mutex-cell-holder-slot` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/mutex-cell-payload-slot` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/mutex-raw-field-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.sync/mutex-registry-field-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.text_buf/text-buf-ascii-printable-table` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7466.

- `value:stdlib.thread/default-stack-size` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/semaphore-max-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-field-count` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-bool` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-box-i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-field` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-i64` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-i64-vec` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-string` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/task-kind-unit` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/windows-wait-infinite` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/windows-wait-max-finite-ms` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/windows-wait-object-0` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.

- `value:stdlib.thread/windows-wait-timeout` (safe-wrapper, blocked). Applicability: G1. Issue: JoNil-Botta/typelisp#7470.


## Native compile-time images

Native TLCI executes machine code inside the compiler process. Admission assumes a trusted native producer and a compatible host. Parsing an image and validating its imports cannot establish the behavior of arbitrary machine code. Both supported x86-64 hosts use these checks for code-bearing images. Metadata-only inspection has a separate path.

1. **Identify the image.** [`tlci-parse-image`](../src/tlci_core.tl) checks the container. Compiler-private surface hydration checks the producer with [`tlci-producer-identity-admit`](../src/tlci_core.tl). Package loading uses [`tlci-package-source-binding-admit`](../src/tlci_core.tl) to compare the source binding. [`tlci-image-admit-host`](../src/tlci_core.tl) classifies native code for the running host. The core corpus includes [`tlci-core-parse-emit-round-trip`](../src/tlci_core_tests.tl).
2. **Admit the host table.** At the host entry point [`tlci-validate-host-callback-table`](../src/tlci_core.tl) checks the table before the registered load. The compiled-in registry can use [`tlci-loader-load-from-bytes-with-checked-registry`](../src/tlci_loader.tl) once its immutable registry has passed validation. [`tlci-loader-old-callback-abi-rejected`](../src/tlci_loader_tests.tl) exercises version rejection.
3. **Validate and map.** [`tlci-loader-load-parsed`](../src/tlci_loader.tl) selects an entry using [`tlci-loader-find-entry-code-offset`](../src/tlci_loader.tl) for the entry-symbol route. [`tlci-loader-validate-fixups`](../src/tlci_loader.tl) and [`tlci-loader-validate-imports`](../src/tlci_loader.tl) check records before [`tlci-pages-allocate-data`](../src/tlci_pages.tl) reserves writable pages. [`tlci-pages-copy-from-array!`](../src/tlci_pages.tl) copies the image into them.
4. **Bind and protect.** [`tlci-loader-apply-fixups!`](../src/tlci_loader.tl) relocates the image and [`tlci-loader-bind-imports!`](../src/tlci_loader.tl) resolves its imports. [`tlci-loader-protect-rodata`](../src/tlci_loader.tl) sets read-only protection and [`tlci-loader-protect-code`](../src/tlci_loader.tl) installs executable protection. Mapped resources require rollback on failure. See [`tlci-loader-rollback-fault-matrix`](../src/tlci_loader_tests.tl).
5. **Register and dispatch.** [`tlci-loader-finish-registration`](../src/tlci_loader.tl) invokes the image entry and checks the result with [`tlci-validate-image-registration`](../src/tlci_core.tl). The native-table route uses [`tlci-loader-install-native-table`](../src/tlci_loader.tl). Both index entries with [`tlci-loader-index-macro-entries`](../src/tlci_loader.tl). [`tlci-loader-validate-macro-entries`](../src/tlci_loader.tl) exposes that validation, and [`tlci-loader-dispatch-resolved-macro`](../src/tlci_loader.tl) dispatches a resolved entry. See [`tlci-loader-native-table-index-rollback`](../src/tlci_loader_tests.tl) and [`tlci-loader-explicit-release-revokes-copied-handles`](../src/tlci_loader_tests.tl).

Replay evidence comes from the [TLCI corpus](../tests/tlci/README.md), [container verifier](../scripts/verify-tlci-corpus.sh), [native-route stress gate](../scripts/verify-tlci-native-route-stress.sh) and [package-native TLCI gate](../scripts/verify-package-native-tlci.sh).

### Host callbacks

The native producer and host consume the same callback collector. Imports bind by ABI name. The host implementation must honor its session and argument contract for every invocation. The table identifies these trusted implementations. Per-callback safety proofs remain unassessed. The fixed abort slot targets [`compiler-comptime-host-callback-abort`](../src/compiler_embedded_stdlib_tlci.tl). The inventory ordering witness is [`tlci-host-callback-row-indices`](../src/tlci_core_tests.tl).

| Callback ABI name | Host implementation |
|---|---|
| `fuel-check` | `compiler-comptime-host-callback-fuel-check` |
| `diagnostic` | `compiler-comptime-host-callback-diagnostic` |
| `scratch-alloc` | `compiler-comptime-host-callback-scratch-alloc` |
| `scratch-reset` | `compiler-comptime-host-callback-scratch-reset` |
| `expr-string` | `compiler-comptime-host-callback-expr-string` |
| `expr-var` | `compiler-comptime-host-callback-expr-var` |
| `expr-struct-get` | `compiler-comptime-host-callback-expr-struct-get` |
| `expr-tuple-ref` | `compiler-comptime-host-callback-expr-tuple-ref` |
| `expr-struct-set` | `compiler-comptime-host-callback-expr-struct-set` |
| `string-eq` | `compiler-comptime-host-callback-string-eq` |
| `string-append` | `compiler-comptime-host-callback-string-append` |
| `int->string` | `compiler-comptime-host-callback-int->string` |
| `expr-splice` | `compiler-comptime-host-callback-expr-splice` |
| `expr-if` | `compiler-comptime-host-callback-expr-if` |
| `pattern-wildcard` | `compiler-comptime-host-callback-pattern-wildcard` |
| `pattern-binding` | `compiler-comptime-host-callback-pattern-binding` |
| `pattern-variant` | `compiler-comptime-host-callback-pattern-variant` |
| `pattern-list-empty` | `compiler-comptime-host-callback-pattern-list-empty` |
| `pattern-list-cons` | `compiler-comptime-host-callback-pattern-list-cons` |
| `pattern-list-cons-from-values` | `compiler-comptime-host-callback-pattern-list-cons-from-values` |
| `match-arm` | `compiler-comptime-host-callback-match-arm` |
| `match-arm-list-empty` | `compiler-comptime-host-callback-match-arm-list-empty` |
| `match-arm-list-cons` | `compiler-comptime-host-callback-match-arm-list-cons` |
| `expr-match` | `compiler-comptime-host-callback-expr-match` |
| `expr-type` | `compiler-comptime-host-callback-expr-type` |
| `type-expr` | `compiler-comptime-host-callback-type-expr` |
| `module-name` | `compiler-comptime-host-callback-module-name` |
| `module-hook` | `compiler-comptime-host-callback-module-hook` |
| `type-kind` | `compiler-comptime-host-callback-type-kind` |
| `type-key` | `compiler-comptime-host-callback-type-key` |
| `struct-field-count` | `compiler-comptime-host-callback-struct-field-count` |
| `struct-field-name` | `compiler-comptime-host-callback-struct-field-name` |
| `struct-field-type` | `compiler-comptime-host-callback-struct-field-type` |
| `enum-variant-count` | `compiler-comptime-host-callback-enum-variant-count` |
| `enum-variant-name` | `compiler-comptime-host-callback-enum-variant-name` |
| `enum-variant-payload-count` | `compiler-comptime-host-callback-enum-variant-payload-count` |
| `enum-variant-payload-type` | `compiler-comptime-host-callback-enum-variant-payload-type` |
| `array-element-type` | `compiler-comptime-host-callback-array-element-type` |
| `box-element-type` | `compiler-comptime-host-callback-box-element-type` |
| `array-length` | `compiler-comptime-host-callback-array-length` |
| `array-dynamic?` | `compiler-comptime-host-callback-array-dynamic?` |
| `tuple-element-count` | `compiler-comptime-host-callback-tuple-element-count` |
| `tuple-element-type` | `compiler-comptime-host-callback-tuple-element-type` |
| `function-param-count` | `compiler-comptime-host-callback-function-param-count` |
| `function-param-type` | `compiler-comptime-host-callback-function-param-type` |
| `function-return-type` | `compiler-comptime-host-callback-function-return-type` |
| `expr-list-length` | `compiler-comptime-host-callback-expr-list-length` |
| `expr-list-nth` | `compiler-comptime-host-callback-expr-list-nth` |
| `expr-list-type-nth` | `compiler-comptime-host-callback-expr-list-type-nth` |
| `expr-binding-clause-name` | `compiler-comptime-host-callback-expr-binding-clause-name` |
| `expr-binding-clause-has-type?` | `compiler-comptime-host-callback-expr-binding-clause-has-type?` |
| `expr-binding-clause-type` | `compiler-comptime-host-callback-expr-binding-clause-type` |
| `expr-binding-clause-init` | `compiler-comptime-host-callback-expr-binding-clause-init` |
| `expr-binding-clause-init-callee` | `compiler-comptime-host-callback-expr-binding-clause-init-callee` |
| `expr-call-args` | `compiler-comptime-host-callback-expr-call-args` |
| `expr-binding-clause-list-length` | `compiler-comptime-host-callback-expr-binding-clause-list-length` |
| `expr-binding-clause-list-nth` | `compiler-comptime-host-callback-expr-binding-clause-list-nth` |
| `pattern-list-bindings` | `compiler-comptime-host-callback-pattern-list-bindings` |
| `type-cleanup-owning?` | `compiler-comptime-host-callback-type-cleanup-owning?` |
| `type-cleanup-function` | `compiler-comptime-host-callback-type-cleanup-function` |
| `module-value?` | `compiler-comptime-host-callback-module-value?` |
| `module-value-type` | `compiler-comptime-host-callback-module-value-type` |
| `module-value-expr` | `compiler-comptime-host-callback-module-value-expr` |
| `function-shared-borrow-returns-string?` | `compiler-comptime-host-callback-function-shared-borrow-returns-string?` |
| `reference-element-type` | `compiler-comptime-host-callback-reference-element-type` |
| `expr-list-empty` | `compiler-comptime-host-callback-expr-list-empty` |
| `expr-list-cons` | `compiler-comptime-host-callback-expr-list-cons` |
| `expr-list-append` | `compiler-comptime-host-callback-expr-list-append` |
| `push-operand` | `compiler-comptime-host-callback-push-operand` |
| `expr-call` | `compiler-comptime-host-callback-expr-call` |
| `expr-shared-call1` | `compiler-comptime-host-callback-expr-shared-call1` |
| `commit-result` | `compiler-comptime-host-callback-commit-result` |
| `expr-span` | `compiler-comptime-host-callback-expr-span` |
| `expr-span-unquoted` | `compiler-comptime-host-callback-expr-span-unquoted` |
| `expr-array-ref` | `compiler-comptime-host-callback-expr-array-ref` |
| `expr-array-take` | `compiler-comptime-host-callback-expr-array-take` |
| `expr-array-push` | `compiler-comptime-host-callback-expr-array-push` |
| `expr-replace` | `compiler-comptime-host-callback-expr-replace` |
| `expr-make-array` | `compiler-comptime-host-callback-expr-make-array` |
| `expr-fixed-make-array` | `compiler-comptime-host-callback-expr-fixed-make-array` |
| `operand-type-kind-eq` | `compiler-comptime-host-callback-operand-type-kind-eq` |
| `expr-bool-literal` | `compiler-comptime-host-callback-expr-bool-literal` |
| `expr-int-literal` | `compiler-comptime-host-callback-expr-int-literal` |
| `expr-list-fold-if` | `compiler-comptime-host-callback-expr-list-fold-if` |
| `expr-clause-list-fold-if` | `compiler-comptime-host-callback-expr-clause-list-fold-if` |
| `pattern-binding-typed` | `compiler-comptime-host-callback-pattern-binding-typed` |
| `expr-resource-scope` | `compiler-comptime-host-callback-expr-resource-scope` |
| `expr-let-scope` | `compiler-comptime-host-callback-expr-let-scope` |
| `expr-shared-let-scope` | `compiler-comptime-host-callback-expr-shared-let-scope` |
| `expr-for-owned` | `compiler-comptime-host-callback-expr-for-owned` |
| `expr-set-var` | `compiler-comptime-host-callback-expr-set-var` |
| `expr-begin-unit` | `compiler-comptime-host-callback-expr-begin-unit` |
| `expr-not` | `compiler-comptime-host-callback-expr-not` |
| `expr-while` | `compiler-comptime-host-callback-expr-while` |
| `syntax-name-fresh` | `compiler-comptime-host-callback-syntax-name-fresh` |
| `expr-begin` | `compiler-comptime-host-callback-expr-begin` |
| `expr-binary-op` | `compiler-comptime-host-callback-expr-binary-op` |
| `expr-unary-op` | `compiler-comptime-host-callback-expr-unary-op` |
| `expr-char-literal` | `compiler-comptime-host-callback-expr-char-literal` |
| `expr-unit-literal` | `compiler-comptime-host-callback-expr-unit-literal` |
| `local-set` | `compiler-comptime-host-callback-local-set` |
| `local-get` | `compiler-comptime-host-callback-local-get` |
| `expr-var-from-value` | `compiler-comptime-host-callback-expr-var-from-value` |
| `expr-bracket-clause` | `compiler-comptime-host-callback-expr-bracket-clause` |
| `expr-borrow` | `compiler-comptime-host-callback-expr-borrow` |
| `string-value` | `compiler-comptime-host-callback-string-value` |
| `diagnostic-from-value` | `compiler-comptime-host-callback-diagnostic-from-value` |
| `pattern-var` | `compiler-comptime-host-callback-pattern-var` |
| `expr-array-set` | `compiler-comptime-host-callback-expr-array-set` |
| `let-binding` | `compiler-comptime-host-callback-let-binding` |
| `let-binding-list-empty` | `compiler-comptime-host-callback-let-binding-list-empty` |
| `let-binding-list-cons` | `compiler-comptime-host-callback-let-binding-list-cons` |
| `expr-let` | `compiler-comptime-host-callback-expr-let` |
| `expr-lambda` | `compiler-comptime-host-callback-expr-lambda` |
| `expr-lambda1` | `compiler-comptime-host-callback-expr-lambda1` |
| `type-var` | `compiler-comptime-host-callback-type-var` |
| `let-binding-typed` | `compiler-comptime-host-callback-let-binding-typed` |
| `type-scalar` | `compiler-comptime-host-callback-type-scalar` |
| `expr-int-from-data` | `compiler-comptime-host-callback-expr-int-from-data` |
| `operand-expr-call?` | `compiler-comptime-host-callback-operand-expr-call?` |
| `operand-expr-call-callee` | `compiler-comptime-host-callback-operand-expr-call-callee` |
| `operand-expr-call-args` | `compiler-comptime-host-callback-operand-expr-call-args` |
| `operand-expr-int?` | `compiler-comptime-host-callback-operand-expr-int?` |
| `operand-expr-int-value` | `compiler-comptime-host-callback-operand-expr-int-value` |
| `local-expr-int?` | `compiler-comptime-host-callback-local-expr-int?` |
| `local-expr-int-value` | `compiler-comptime-host-callback-local-expr-int-value` |
| `local-expr-list-length` | `compiler-comptime-host-callback-local-expr-list-length` |
| `local-expr-list-nth` | `compiler-comptime-host-callback-local-expr-list-nth` |
| `local-expr-string?` | `compiler-comptime-host-callback-local-expr-string?` |
| `local-expr-var?` | `compiler-comptime-host-callback-local-expr-var?` |
| `local-expr-var-name` | `compiler-comptime-host-callback-local-expr-var-name` |
| `local-expr-begin?` | `compiler-comptime-host-callback-local-expr-begin?` |
| `local-expr-begin-items` | `compiler-comptime-host-callback-local-expr-begin-items` |
| `local-bool-value` | `compiler-comptime-host-callback-local-bool-value` |
| `value-bool` | `compiler-comptime-host-callback-value-bool` |
| `expr-return` | `compiler-comptime-host-callback-expr-return` |
| `expr-box` | `compiler-comptime-host-callback-expr-box` |
| `expr-box-get` | `compiler-comptime-host-callback-expr-box-get` |
| `expr-box-take` | `compiler-comptime-host-callback-expr-box-take` |
| `expr-float-literal` | `compiler-comptime-host-callback-expr-float-literal` |
| `operand-expr-type-kind-eq` | `compiler-comptime-host-callback-operand-expr-type-kind-eq` |
| `operand-type-key-eq` | `compiler-comptime-host-callback-operand-type-key-eq` |
| `expr-cast` | `compiler-comptime-host-callback-expr-cast` |
| `expr-ann` | `compiler-comptime-host-callback-expr-ann` |
| `expr-unsafe` | `compiler-comptime-host-callback-expr-unsafe` |
| `expr-ptr-read` | `compiler-comptime-host-callback-expr-ptr-read` |
| `expr-ptr-addr-of` | `compiler-comptime-host-callback-expr-ptr-addr-of` |
| `expr-ptr-to-int` | `compiler-comptime-host-callback-expr-ptr-to-int` |
| `expr-int-to-ptr` | `compiler-comptime-host-callback-expr-int-to-ptr` |
| `expr-string-data` | `compiler-comptime-host-callback-expr-string-data` |
| `expr-ptr-write` | `compiler-comptime-host-callback-expr-ptr-write` |
| `expr-ptr-offset` | `compiler-comptime-host-callback-expr-ptr-offset` |
| `expr-string-from-bytes` | `compiler-comptime-host-callback-expr-string-from-bytes` |
| `expr-array-data` | `compiler-comptime-host-callback-expr-array-data` |
| `expr-ptr-cast` | `compiler-comptime-host-callback-expr-ptr-cast` |
| `operand-expr-string-value` | `compiler-comptime-host-callback-operand-expr-string-value` |
| `expr-string-value` | `compiler-comptime-host-callback-expr-string-value` |
| `operand-expr-var?` | `compiler-comptime-host-callback-operand-expr-var?` |
| `operand-expr-var-name` | `compiler-comptime-host-callback-operand-expr-var-name` |
| `value-i64` | `compiler-comptime-host-callback-value-i64` |
| `value-unit` | `compiler-comptime-host-callback-value-unit` |
| `value-select` | `compiler-comptime-host-callback-value-select` |
| `local-string-length` | `compiler-comptime-host-callback-local-string-length` |
| `local-string-ref` | `compiler-comptime-host-callback-local-string-ref` |
| `local-string-slice` | `compiler-comptime-host-callback-local-string-slice` |
| `expr-string-from-value` | `compiler-comptime-host-callback-expr-string-from-value` |
| `operand-expr-string?` | `compiler-comptime-host-callback-operand-expr-string?` |
| `type-ptr` | `compiler-comptime-host-callback-type-ptr` |
| `type-box` | `compiler-comptime-host-callback-type-box` |
| `type-dyn-array` | `compiler-comptime-host-callback-type-dyn-array` |
| `type-array` | `compiler-comptime-host-callback-type-array` |
| `type-ref` | `compiler-comptime-host-callback-type-ref` |
| `type-slice` | `compiler-comptime-host-callback-type-slice` |
| `type-tuple` | `compiler-comptime-host-callback-type-tuple` |
| `type-var-args` | `compiler-comptime-host-callback-type-var-args` |
| `expr-struct-get-from-value` | `compiler-comptime-host-callback-expr-struct-get-from-value` |
| `expr-struct-set-from-value` | `compiler-comptime-host-callback-expr-struct-set-from-value` |
| `expr-set-from-place` | `compiler-comptime-host-callback-expr-set-from-place` |
| `pattern-variant-from-value` | `compiler-comptime-host-callback-pattern-variant-from-value` |
| `match-arm-list-cons-from-values` | `compiler-comptime-host-callback-match-arm-list-cons-from-values` |
| `expr-tuple` | `compiler-comptime-host-callback-expr-tuple` |
| `expr-array` | `compiler-comptime-host-callback-expr-array` |
| `expr-break` | `compiler-comptime-host-callback-expr-break` |
| `expr-continue` | `compiler-comptime-host-callback-expr-continue` |
| `run-ops` | `compiler-comptime-host-callback-run-ops` |
| `expr-comptime` | `compiler-comptime-host-callback-expr-comptime` |
| `expr-scoped-list` | `compiler-comptime-host-callback-expr-scoped-list` |
| `expr-binder-node` | `compiler-comptime-host-callback-expr-binder-node` |
| `expr-with-resource` | `compiler-comptime-host-callback-expr-with-resource` |
| `borrowed-owner-hook` | `compiler-comptime-host-callback-borrowed-owner-hook` |

Named callbacks: 190. The separate abort slot is at byte offset 56.

## Compiler and backend assumptions

The optimizer relies on IR facts about memory effects, checked failures and aliasing. A pass moving an instruction must preserve the order of observable effects and faults on paths that execute it. The following excerpts come directly from the defining functions. Their scope is the shared IR or optimizer test configuration, across Linux and Windows.

### IR effects and faults

Effect classification distinguishes reads, writes, control flow and calls. The fault classification is independent. For instance, an arithmetic operation can have no memory effect and still trap for particular operands. See [`compiler-ir-effect-predicates-ok?`](../src/tests/compiler_ir_types_smoke.tl) and [`compiler-ir-fault-rows-ok?`](../src/tests/compiler_ir_types_smoke.tl).

[`compiler-ir-instr-effect`](../src/compiler_ir_types.tl)

```lisp
(define (compiler-ir-instr-effect [instr : (& CompilerIrInstr)]) : CompilerIrEffect
  (match instr
    [(or (Mov _ _ _) (AddrOf _ _ _) (Gep _ _ _ _) (Cast _ _ _ _)
         (Bitcast _ _ _ _) (BinOp _ _ _ _ _) (UnOp _ _ _ _) (Phi _ _ _)
         (LaneId _ _ _) (Splat _ _ _ _) (VectorBinOp _) (VectorUnOp _)
         (VectorPrefix _) (VectorReduce _ _ _ _ _) (VectorCompare _)
         (MaskBinOp _ _ _ _ _) (MaskNot _ _ _) (MaskReduce _ _ _ _) (Select _)
         (TailMask _ _ _ _) (Pack _ _ _) (Word _ _ _ _))
      Pure]
    [(or (Load _ _ _) (VectorLoad _ _ _ _ _) (PredicatedLoad _) (GatherLoad _)
         (EntryArgc _) (EntryArgv _) (EntryEnvp _))
      MemoryRead]
    [(or (StoreOwned _ _ _) (Alloc _ _) (StorePtr _ _ _) (CopyBytes _ _ _)
         (Store _ _ _) (VectorStore _) (PredicatedStore _))
      MemoryWrite]
    ;; Selector validation may call the standard nonreturning OOB abort path,
    ;; but the valid path falls through like an ordinary instruction. Unknown
    ;; keeps it effectful without classifying it as a CFG terminator.
    [(or (VectorShuffle _) (Syscall _ _) (CallIndirect _) (CallIndirectC _)
         (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _) (SpmdCall _))
      Unknown]
    [(or (CpuId _ _ _ _) (Xgetbv _ _)) CpuProbe]
    [(Call _ name _ _) (compiler-ir-direct-call-effect-id name)]
    [(or (BoundsCheck _ _ _) (TailCall _ _ _) (Jump _) (Branch _ _ _)
         (TotalEnumBranch _ _ _) (Return _) (TailCallIndirect _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      ControlFlow]))
```

[`compiler-ir-instr-fault`](../src/compiler_ir_types.tl)

```lisp
(define (compiler-ir-instr-fault [instr : (& CompilerIrInstr)]) : CompilerIrFault
  (match instr
    [(BinOp _ op _ _ _) (compiler-ir-binop-fault (& op))]
    [(VectorBinOp payload-box)
      (compiler-ir-binop-fault (& (deref payload-box).op))]
    ;; Selector validation takes the out-of-bounds abort path.
    [(or (VectorShuffle _) (BoundsCheck _ _ _)) Check]
    [(or (Syscall _ _) (Call _ _ _ _) (CallIndirect _) (CallIndirectC _)
         (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _) (SpmdCall _)
         (TailCall _ _ _) (TailCallIndirect _ _ _))
      Call]
    ;; Safe code reaches a memory access only through its explicit checks.
    [(or (Mov _ _ _) (AddrOf _ _ _) (Gep _ _ _ _) (Cast _ _ _ _)
         (Bitcast _ _ _ _) (UnOp _ _ _ _) (Phi _ _ _) (LaneId _ _ _)
         (Splat _ _ _ _) (VectorUnOp _) (VectorPrefix _)
         (VectorReduce _ _ _ _ _) (VectorCompare _) (MaskBinOp _ _ _ _ _)
         (MaskNot _ _ _) (MaskReduce _ _ _ _) (Select _) (TailMask _ _ _ _)
         (Load _ _ _) (StoreOwned _ _ _) (VectorLoad _ _ _ _ _)
         (PredicatedLoad _) (GatherLoad _) (EntryArgc _) (EntryArgv _)
         (EntryEnvp _) (CpuId _ _ _ _) (Xgetbv _ _) (Alloc _ _) (StorePtr _ _ _)
         (CopyBytes _ _ _) (Store _ _ _) (VectorStore _) (PredicatedStore _)
         (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _) (Return _) (Pack _ _ _)
         (Word _ _ _ _) (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      None]))
```

[`compiler-ir-binop-fault`](../src/compiler_ir_types.tl)

```lisp
(define (compiler-ir-binop-fault [op : (& CompilerIrBinOp)]) : CompilerIrFault
  (match op
    ;; SafeDiv and SafeMod are emitted only once the divisor is proven neither
    ;; zero nor MIN / -1.
    [(or (Add) (Sub) (Mul) (SafeDiv) (SafeMod) (Eq) (Ne) (Lt) (Le) (Gt) (Ge)
         (BitTestEq) (BitTestNe) (And) (Or) (BitAnd) (BitOr) (BitXor) (Rotr))
      None]
    [(or (Div) (Mod) (ShlI8) (ShlI16) (ShlI32) (ShlI64) (ShlU8) (ShlU16)
         (ShlU32) (ShlU64) (ShlOther) (ShrI8) (ShrI16) (ShrI32) (ShrI64) (ShrU8)
         (ShrU16) (ShrU32) (ShrU64) (ShrOther))
      Operands]))
```

### Address-taken locals

A stage can use the installed set, use its loop-taint closure, invalidate the set, or justify why the set is unobservable. The test build checks stage declarations against the transformed IR. See [`opt-addr-taken-check-stage!`](../src/compiler_optimize.tl) and [`opt-addr-taken-check-stage-catches-contract-breaks`](../src/compiler_optimize_tests.tl).

[`opt-addr-taken-contract`](../src/compiler_optimize.tl)

```lisp
(define (opt-addr-taken-contract [pass : (& pass str)]) : OptAddrTakenContract
    (cond
      [(string.eq pass "fold") (Effect)]
      [(string.eq pass "affine") (Shared)]
      [(string.eq pass "ctor_fwd") (Effect)]
      [(string.eq pass "slot_fwd") (Effect)]
      [(string.eq pass "copy_fwd") (Effect)]
      [(string.eq pass "nrvo") (Effect)]
      [(string.eq pass "group_addrof") (Effect)]
      [(string.eq pass "aggregate_split") (Effect)]
      [(string.eq pass "loop_promote")
        (NotObservable "moves array lanes to vars, never an addr_of")]
      [(string.eq pass "counter_sink") (Shared)]
      [(string.eq pass "rotation") (Shared)]
      [(string.eq pass "group_split")
        (NotObservable
          "splits group defs; an addr_of source is not a group def")]
      [(string.eq pass "ssa")
        (NotObservable "renames values, never an addr_of source")]
      [(string.eq pass "global_snapshot") (Shared)]
      [(string.eq pass "gvn") (Shared)]
      [(string.eq pass "bounds_dom") (Shared)]
      [(string.eq pass "bounds_narrow") (Taint)]
      [(string.eq pass "cvp_range") (Shared)]
      [(string.eq pass "sccp") (NotObservable "folds constants and phis")]
      [(string.eq pass "bool_branch")
        (NotObservable "rewrites branch conditions")]
      [(string.eq pass "thread_branch") (NotObservable "retargets jumps")]
      [(string.eq pass "cfg") (Effect)]
      [(string.eq pass "bit_test") (NotObservable "rewrites bit tests")]
      [(string.eq pass "switch") (Shared)]
      [(string.eq pass "cast_hoist") (Shared)]
      [(string.eq pass "preheaders")
        (NotObservable "splits edges, moves instructions")]
      [(string.eq pass "rotate_ssa") (Shared)]
      [(string.eq pass "scratch_reset") (NotObservable "resets scratch slots")]
      [(string.eq pass "dead_phi") (NotObservable "drops dead phis")]
      [(string.eq pass "induction") (Taint)]
      [(string.eq pass "flag_exit") (Taint)]
      [(string.eq pass "fill_call") (Taint)]
      [(string.eq pass "copy_call") (Taint)]
      [(string.eq pass "unroll") (Taint)]
      [(string.eq pass "load_combine") (Shared)]
      [(string.eq pass "lftr") (Taint)]
      [(string.eq pass "post_lftr_licm") (Shared)]
      [(string.eq pass "gep_offset") (Taint)]
      [(string.eq pass "phi_pre") (Shared)]
      [(string.eq pass "global_gvn") (Shared)]
      [(string.eq pass "bit_length")
        (NotObservable "rewrites bit length idioms")]
      [(string.eq pass "gep_split") (Shared)]
      [(string.eq pass "cmp_sink") (NotObservable "sinks compares")]
      [(string.eq pass "successor_sink") (Shared)]
      [(string.eq pass "bool_branch_late")
        (NotObservable "rewrites branch conditions")]
      [(string.eq pass "bitfold")
        (NotObservable "rewrites bitwise trees, never an addr_of")]
      [(string.eq pass "dce") (Effect)]
      [(string.eq pass "commute_order") (Shared)]
      [(string.eq pass "load_sink") (Shared)]
      [else (Missing)]))
```

The bounded LICM field-range proof uses [`opt-load-ranges-disjoint?`](../src/compiler_optimize.tl). See [`licm-disjoint-field`](../src/tests/compiler_optimize_smoke.tl) and [`licm-disjoint-field-pipeline`](../src/tests/compiler_optimize_smoke.tl). Transitive managed-fatal capability remains a separate [#7608 obligation](https://github.com/JoNil-Botta/typelisp/issues/7608).

### Native lowering

Lowering must preserve bounds checks, call effects, object layout and target calling conventions. The [target dispatch inventory](../scripts/codegen-target-dispatch.d/compiler_lower.tsv) identifies target-specific code. The [semantic and ABI differential](../scripts/verify-cross-mode-differential.sh) compares implementations. The [by-value ABI shape corpus](../tests/codegen/by-value-aggregate-abi.cases) has a Linux-only gate. Its results cannot establish Windows ABI coverage.

## Resource state and untrusted inputs

A valid reference can still designate a resource whose protocol has ended. Resource owners must define when release, cleanup and transfer happen and how failure unwinds acquisitions. The TLCI rollback and release tests above cover two such transitions. Resource leaks, quotas, malformed input handling and protocol limits need their own evidence. The [ELF reader oracle](../scripts/verify-elf-object-reader-oracle.sh), [archive verification](../scripts/verify-owned-archives.sh) and [HTTP body decoding corpus](../tests/integration/manifest.d/http-body-decode.manifest) exercise their respective boundaries. Receiving untrusted bytes alone confers no unsafe language capability.

## Reviewing a change

Run `scripts/verify-trusted-boundary.sh` to compare a clean regeneration and exercise benign drift checks. Set `TYPELISP_BIN` to an installed self-hosted compiler to run offline. With no override, the repository resolver fetches the published seed. The report reads its evidence from the checkout. Review changed callback identities with their host implementations and changed classifier clauses with their compiler witnesses. The SPEC claim rows are checked classifications. Changes to the meaning of surrounding prose require human review.

For stabilization, use the exact source revision and targets under review. Reconcile all producer rows and open findings, run the underlying witnesses and required Linux and Windows gates, then record the evidence for that revision. Publication uses the [matching bootstrap revision](../.github/workflows/docs-pages.yml).
