# Safe-language trusted boundaries

This report describes the obligations a conforming TypeLisp implementation owes safe callers. Review it at the same revision as the compiler and libraries being shipped. Regenerate it with `scripts/verify-trusted-boundary.sh --write`.

## Audit status

| Question | Current disposition |
|---|---|
| Is the report consistent with this checkout? | The `trusted-boundary-report` gate regenerates it, resolves its marked evidence references, and compares the bytes. |
| Does every applicable operation and safe wrapper have a reviewed disposition? | **Incomplete.** The surface policy and proof ledger are absent. |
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

Missing input: `tools/public-language-surface/policy.tsv` (#7069). No source-operation census or disposition is available.

### Safe wrappers and unsafe declarations

Missing input: `tools/stdlib-safety-audit/ledger.tsv` (#7463). No wrapper disposition or owner-bound family evidence is available.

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
| `borrowed-owner-hook` | `compiler-comptime-host-callback-borrowed-owner-hook` |

Named callbacks: 187. The separate abort slot is at byte offset 56.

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
      [(string.eq pass "group_addrof") (Effect)]
      [(string.eq pass "aggregate_split") (Effect)]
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
      [(string.eq pass "global_gvn") (Shared)]
      [(string.eq pass "bit_length")
        (NotObservable "rewrites bit length idioms")]
      [(string.eq pass "gep_split") (Shared)]
      [(string.eq pass "cmp_sink") (NotObservable "sinks compares")]
      [(string.eq pass "successor_sink") (Shared)]
      [(string.eq pass "bool_branch_late")
        (NotObservable "rewrites branch conditions")]
      [(string.eq pass "dce") (Effect)]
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
