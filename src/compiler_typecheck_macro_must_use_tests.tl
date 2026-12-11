;; compiler_typecheck_macro_must_use_tests.tl - must-use declaration gate for
;; the macro-expansion, hygiene, splice, materialized-import and TLCI dispatch
;; carriers of compiler_typecheck_core (#7590).
;;
;; See tests/tlci/must-use-inventory.d/macro-expansion.md for the decisions.
(import stdlib.iterator)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_parse_core as parser)
(import sym_i64_env)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct TypecheckMacroMustUseDecision
  (name String)
  (marked bool))

;; The gate covers every declaration whose name names a macro, hygiene, splice,
;; TLCI or materialization role. Within that scope every enum and every marked
;; struct needs a row; the decision itself is never inferred from the name.
(define (typecheck-macro-must-use-in-scope? [name : (& str)]) : bool
  (or
    (string.contains name "Macro")
    (string.contains name "Hygiene")
    (string.contains name "Splice")
    (string.contains name "Tlci")
    (string.contains name "Materializ")))

;; Every cfg name that guards a top-level declaration in the core. A new name
;; that hides an in-scope declaration fails the source cross-check below.
(define (typecheck-macro-must-use-source-cfgs) : sym_i64_env.SymI64Env
  (let
    [cfgs (parser.compiler-cfg-empty)]
    (set! cfgs (parser.compiler-cfg-enable cfgs "compile-profile"))
    (set! cfgs (parser.compiler-cfg-enable cfgs "test"))
    (set! cfgs (parser.compiler-cfg-enable cfgs "embedded-stdlib-tlci"))
    (set! cfgs (parser.compiler-cfg-enable cfgs "tlci-native-route-stress"))
    (set!
      cfgs
      (parser.compiler-cfg-enable cfgs "tlci-bootstrap-mutation-witness"))
    cfgs))

(define (typecheck-macro-must-use-name-end [source : (& str)] [start : i64]) : i64
  (let
    [end start]
    [n (string.string-length source)]
    (while (and
      (< end n)
      (let
        [c (string.string-ref source end)]
        (not (or (string.is-char-whitespace c) (= c '(') (= c ')')))))
      (+= end 1))
    end))

;; Cross-check the parses against the source text: every in-scope enum or
;; struct named after `(defenum` or `(defstruct` must have been visited by one
;; of the parses, so no cfg form can hide a declaration from the gate.
(define (typecheck-macro-must-use-check-visited!
  [source : (& str)]
  [visited : (& sym_i64_env.SymI64Env)]) : unit
  (let
    [at : i64 (string.index-of-byte source 0 (cast '(' : u8))]
    (while (>= at 0)
      (let
        [name-start : i64
          (cond
            [(string.is-string-prefix-at source "(defenum " at) (+ at 9)]
            [(string.is-string-prefix-at source "(defstruct " at) (+ at 11)]
            [else -1])]
        (when
          (>= name-start 0)
          (let
            [name
              (string.substring
                source
                name-start
                (-
                  (typecheck-macro-must-use-name-end source name-start)
                  name-start))]
            (when
              (and
                (typecheck-macro-must-use-in-scope? (& name))
                (not
                  (sym_i64_env.sym-i64-contains-id
                    visited
                    (ci.intern (string.copy (& name))))))
              (io.panic
                (str_cat.str-cat
                  "Macro must-use gate did not parse the declaration of "
                  name)))))
        (set! at (string.index-of-byte source (+ at 1) (cast '(' : u8)))))))

(define (compiler-typecheck-macro-check-must-use-inventory!) : unit
  (let
    [expected
      (array
        ;; Expansion
        (TypecheckMacroMustUseDecision "ResultMacroCallDecl" true)
        (TypecheckMacroMustUseDecision "ResultMacroCallDeclModule" true)
        (TypecheckMacroMustUseDecision "ResultMacroExpr" true)
        (TypecheckMacroMustUseDecision "ResultMacroCompatCall" true)
        (TypecheckMacroMustUseDecision "ResultMacroExprList" true)
        (TypecheckMacroMustUseDecision "ResultMacroArms" true)
        (TypecheckMacroMustUseDecision "ResultMacroLetBindings" true)
        (TypecheckMacroMustUseDecision "ResultMacroLetBindingsBuild" true)
        (TypecheckMacroMustUseDecision "ResultMacroResourceBindings" true)
        (TypecheckMacroMustUseDecision "ResultMacroResourceBindingsBuild" true)
        (TypecheckMacroMustUseDecision "ResultMacroCheck" true)
        (TypecheckMacroMustUseDecision "ResultMacroModuleArg" true)
        (TypecheckMacroMustUseDecision "ResultMacroClause" true)
        (TypecheckMacroMustUseDecision "ResultMacroClauseList" true)
        (TypecheckMacroMustUseDecision "ResultMacroBindingClause" true)
        (TypecheckMacroMustUseDecision "ResultMacroBindingClauseList" true)
        (TypecheckMacroMustUseDecision "ResultMacroTypeArg" true)
        ;; Generated declarations and modules
        (TypecheckMacroMustUseDecision "ResultMacroDecl" true)
        (TypecheckMacroMustUseDecision "ResultMacroDeclExpansion" true)
        (TypecheckMacroMustUseDecision "ResultMacroDeclsWithPaths" true)
        (TypecheckMacroMustUseDecision "ResultMacroExpand" true)
        (TypecheckMacroMustUseDecision "ResultMacroSexpr" true)
        (TypecheckMacroMustUseDecision "ResultMacroParsedDecls" true)
        (TypecheckMacroMustUseDecision "ResultMacroModuleEnvWithSeen" true)
        ;; Transformer values, captured operands and environments
        (TypecheckMacroMustUseDecision "ResultMacroEnv" true)
        (TypecheckMacroMustUseDecision "ResultMacroValue" true)
        (TypecheckMacroMustUseDecision "ResultMacroCapturedValue" true)
        (TypecheckMacroMustUseDecision "ResultMacroCapturedOperands" true)
        (TypecheckMacroMustUseDecision "ResultMacroValueEnv" true)
        ;; Splice and materialized imports
        (TypecheckMacroMustUseDecision "ResultMacroSpliceRebuild" true)
        (TypecheckMacroMustUseDecision "MacroDeclsSpliceAdmission" true)
        (TypecheckMacroMustUseDecision "ResultMacroSpliceApply" true)
        (TypecheckMacroMustUseDecision "ResultMacroMaterializeImport" true)
        (TypecheckMacroMustUseDecision "CompilerCtfeSpliceExtensionResult" true)
        ;; TLCI dispatch
        (TypecheckMacroMustUseDecision "MacroNativeStdlibTlciResult" true)
        (TypecheckMacroMustUseDecision "MacroDirectStdlibTlciResult" true)
        (TypecheckMacroMustUseDecision "MacroTliFallbackBody" true)
        ;; Cache lookups and replay classifications
        (TypecheckMacroMustUseDecision "MacroSurfaceCallDeclCacheLookup" false)
        (TypecheckMacroMustUseDecision "MacroFlatImportTargetCacheLookup" false)
        (TypecheckMacroMustUseDecision "MacroGeneratedTargetReplayScan" false)
        (TypecheckMacroMustUseDecision "MacroGeneratedTargetReplay" false)
        ;; Absence observations
        (TypecheckMacroMustUseDecision "MacroMaybeDecl" false)
        (TypecheckMacroMustUseDecision "TcMaybeMacroCallHead" false)
        (TypecheckMacroMustUseDecision
          "MacroMaybeGeneratedModuleExtension"
          false)
        (TypecheckMacroMustUseDecision "MacroMaybeDeclList" false)
        (TypecheckMacroMustUseDecision "MacroMaybeHygieneName" false)
        (TypecheckMacroMustUseDecision "MacroMaybeAstDecl" false)
        (TypecheckMacroMustUseDecision "MacroMaybeSpliceDecls" false)
        (TypecheckMacroMustUseDecision "MacroMaybeGeneratedNormalImport" false)
        ;; Hygiene rewrites, names and guards
        (TypecheckMacroMustUseDecision "TcHygieneGlobalName" false)
        (TypecheckMacroMustUseDecision "MacroHygieneName" false)
        (TypecheckMacroMustUseDecision "MacroHygieneCallee" false)
        (TypecheckMacroMustUseDecision "MacroHygieneParams" false)
        (TypecheckMacroMustUseDecision "MacroHygieneLetBindings" false)
        (TypecheckMacroMustUseDecision "MacroHygieneResourceBindings" false)
        (TypecheckMacroMustUseDecision "MacroHygienePattern" false)
        (TypecheckMacroMustUseDecision "MacroHygienePatternList" false)
        (TypecheckMacroMustUseDecision "TcMacroAbstractGuard" false)
        ;; Plans, state and catalog values
        (TypecheckMacroMustUseDecision "MacroSpliceEnvPlan" false)
        (TypecheckMacroMustUseDecision "MacroPendingOperands" false)
        (TypecheckMacroMustUseDecision "MacroGeneratedCatalogClosure" false)
        (TypecheckMacroMustUseDecision "MacroGeneratedModuleCatalogEntry" false)
        (TypecheckMacroMustUseDecision "MacroAliasReplay" false)
        (TypecheckMacroMustUseDecision "TcMacroLazyExpected" false)
        (TypecheckMacroMustUseDecision "MacroSurfacePrefixPlan" false)
        ;; TLCI catalog route selections
        (TypecheckMacroMustUseDecision "MacroTlciResolvedCatalog" false)
        (TypecheckMacroMustUseDecision "MacroTlciCatalogSelection" false))]
    [seen (__tl_make-array bool (array-length expected))]
    [visited : sym_i64_env.SymI64Env (sym_i64_env.sym-i64-empty)]
    [source
      (byte_buf.to-string (io.read-file "src/compiler_typecheck_core.tl"))]
    ;; The parser drops a declaration whose cfg predicate is false, so the
    ;; source is parsed once with no cfg and once with every cfg it names.
    (for [pass (iterator.range 0 2)]
      (let
        [pass-seen (__tl_make-array bool (array-length expected))]
        [pools (ast.ast-node-pool-context-new-with-capacities 16 16)]
        [program
          (match (parser.parse-ast-source-with-cfg-and-pools
            (& source)
            (if (= pass 0)
              (parser.compiler-cfg-empty)
              (typecheck-macro-must-use-source-cfgs))
            pools)
            [(Err message) (io.panic message)]
            [(Ok parsed) parsed])]
        (match program
          [(Program boxed-decls)
            (let
              [decls (& (deref boxed-decls))]
              (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
                (let
                  [decl (ast.ast-decl-list-ref-borrowed decls index)]
                  [marked (ast.ast-decl-must-use? decl)]
                  [name-id
                    (match decl
                      [(or (DefEnum _ id _ _) (DefEnumLifetimes _ id _ _ _)) id]
                      [(or (DefStruct _ id _ _ _)
                           (DefStructLifetimes _ id _ _ _ _))
                        (set!
                          visited
                          (sym_i64_env.sym-i64-bind-id visited id 1))
                        (if marked
                          id
                          -1)]
                      [_ -1])]
                  (when
                    (>= name-id 0)
                    (set!
                      visited
                      (sym_i64_env.sym-i64-bind-id visited name-id 1))
                    (let
                      [name (ci.intern-str name-id)]
                      (when
                        (typecheck-macro-must-use-in-scope? (& name))
                        (let
                          [slot : i64 -1]
                          (for [candidate
                            (iterator.range 0 (array-length expected))]
                            (when
                              (string.eq
                                (& name)
                                (& (array-ref expected candidate).name))
                              (set! slot candidate)
                              (break)))
                          (when
                            (< slot 0)
                            (io.panic
                              (str_cat.str-cat
                                "Macro must-use inventory has no entry for "
                                name)))
                          (when
                            (array-ref pass-seen slot)
                            (io.panic
                              (str_cat.str-cat
                                "Duplicate macro must-use declaration "
                                name)))
                          (unless
                            (= marked (array-ref expected slot).marked)
                            (io.panic
                              (str_cat.str-cat
                                (if marked
                                  "Excluded macro declaration is marked must-use: "
                                  "Macro must-use declaration missing or unmarked: ")
                                name)))
                          (set! (array-ref pass-seen slot) true)
                          (set! (array-ref seen slot) true))))))))])
        (ast.ast-node-pool-context-destroy-storage! pools)))
    (typecheck-macro-must-use-check-visited! (& source) (& visited))
    (for [index (iterator.range 0 (array-length expected))]
      (unless
        (array-ref seen index)
        (io.panic
          (str_cat.str-cat
            "Macro must-use declaration missing: "
            (string.copy (& (array-ref expected index).name))))))))

(test
  compiler-typecheck-macro-must-use-inventory
  (compiler-typecheck-macro-check-must-use-inventory!))