;; compiler_specialize_must_use_tests.tl - must-use declaration gate for the
;; specialization and generated-program normalization carriers (#7592).
;;
;; See tests/tlci/must-use-inventory.d/specialize.md for the decisions.
(import stdlib.iterator)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_parse_core as parser)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct SpecializeMustUseDecision
  (name String)
  (marked bool))

;; Every enum in compiler_specialize, and every marked struct, needs a row; the
;; decision is never inferred from a name prefix.
(define (compiler-specialize-check-must-use-inventory!) : unit
  (let
    [expected
      (array
        ;; Specialization and substitution
        (SpecializeMustUseDecision "ResultSpecProgram" true)
        (SpecializeMustUseDecision "ResultSpecProgramWithPaths" true)
        (SpecializeMustUseDecision "ResultSpecDecls" true)
        (SpecializeMustUseDecision "ResultSpecDeclsWithPaths" true)
        (SpecializeMustUseDecision "ResultSpecDecl" true)
        (SpecializeMustUseDecision "ResultSpecArgs" true)
        (SpecializeMustUseDecision "ResultSpecBuild" true)
        (SpecializeMustUseDecision "ResultSpecSubExpr" true)
        (SpecializeMustUseDecision "ResultSpecSubLetBindingList" true)
        (SpecializeMustUseDecision "ResultSpecSubMatchArmList" true)
        ;; Generated-program normalization
        (SpecializeMustUseDecision "ResultGenKey" true)
        (SpecializeMustUseDecision "ResultGenDecl" true)
        (SpecializeMustUseDecision "ResultGenProgram" true)
        (SpecializeMustUseDecision "ResultGenDeclsWithPaths" true)
        (SpecializeMustUseDecision "ResultGenProgramWithPaths" true)
        ;; Absence observations
        (SpecializeMustUseDecision "SpecMaybeTemplate" false)
        (SpecializeMustUseDecision "SpecMaybeString" false)
        (SpecializeMustUseDecision "SpecMaybeId" false)
        (SpecializeMustUseDecision "SpecMaybeDecl" false)
        (SpecializeMustUseDecision "SpecMaybeSourceSpan" false)
        (SpecializeMustUseDecision "GenMaybeEntry" false)
        ;; Values, bindings and walk state
        (SpecializeMustUseDecision "SpecTemplate" false)
        (SpecializeMustUseDecision "SpecCallTarget" false)
        (SpecializeMustUseDecision "SpecValueBinding" false)
        (SpecializeMustUseDecision "SpecTypeBinding" false)
        (SpecializeMustUseDecision "SpecHeldFailure" false)
        (SpecializeMustUseDecision "SpecBinderScope" false))]
    [seen (__tl_make-array bool (array-length expected))]
    [source (byte_buf.to-string (io.read-file "src/compiler_specialize.tl"))]
    [pools (ast.ast-node-pool-context-new-with-capacities 16 16)]
    [program
      (match (parser.parse-ast-source-with-cfg-and-pools
        (& source)
        (parser.compiler-cfg-empty)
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
                  [(or (DefStruct _ id _ _ _) (DefStructLifetimes _ id _ _ _ _))
                    (if marked
                      id
                      -1)]
                  [_ -1])]
              (when
                (>= name-id 0)
                (let
                  [name (ci.intern-str name-id)]
                  [slot : i64 -1]
                  (for [candidate (iterator.range 0 (array-length expected))]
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
                        "Specialization must-use inventory has no entry for "
                        name)))
                  (when
                    (array-ref seen slot)
                    (io.panic
                      (str_cat.str-cat
                        "Duplicate specialization must-use declaration "
                        name)))
                  (unless
                    (= marked (array-ref expected slot).marked)
                    (io.panic
                      (str_cat.str-cat
                        (if marked
                          "Excluded specialization declaration is marked must-use: "
                          "Specialization must-use declaration missing or unmarked: ")
                        name)))
                  (set! (array-ref seen slot) true))))))])
    (ast.ast-node-pool-context-destroy-storage! pools)
    (for [index (iterator.range 0 (array-length expected))]
      (unless
        (array-ref seen index)
        (io.panic
          (str_cat.str-cat
            "Specialization must-use declaration missing: "
            (string.copy (& (array-ref expected index).name))))))))

(test
  compiler-specialize-must-use-inventory
  (compiler-specialize-check-must-use-inventory!))