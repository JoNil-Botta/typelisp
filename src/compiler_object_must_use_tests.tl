;; compiler_object_must_use_tests.tl - must-use declaration gate for the
;; object, unwind and machine-check modules (#7605).
;;
;; See tests/tlci/must-use-inventory.md for the decisions.
(import stdlib.iterator)
(import compiler_ast_types as ast)
(import compiler_intern as ci)
(import compiler_parse_core as parser)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct ObjectMustUseDecision
  (module String)
  (name String)
  (marked bool))

(define (object-must-use-enum-has-err? [variants : (& ast.AstVariantDefList)]) : bool
  (let
    [found false]
    (for [index (iterator.range 0 variants.len)]
      (match (array-ref variants.slots index)
        [(Def name-id _ _)
          (when (string.eq (& (ci.intern-str name-id)) "Err") (set! found true))]))
    found))

(define (object-must-use-check-module!
  [module : (& str)]
  [expected : (& (Slice ObjectMustUseDecision))]
  [seen : (&mut (__tl_dyn-array bool))]) : unit
  (let
    [source
      (byte_buf.to-string
        (io.read-file (str_cat.str-cat "src/" (string.copy module) ".tl")))]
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
              ;; Every marked declaration and every enum with an Err variant
              ;; needs a decision; a listed exclusion must stay unmarked.
              [required : bool marked]
              [name-id
                (match decl
                  [(or (DefEnum _ id _ variants)
                       (DefEnumLifetimes _ id _ _ variants))
                    (when
                      (object-must-use-enum-has-err? (& variants))
                      (set! required true))
                    id]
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
                      (and
                        (string.eq
                          module
                          (& (array-ref expected candidate).module))
                        (string.eq
                          (& name)
                          (& (array-ref expected candidate).name)))
                      (set! slot candidate)
                      (break)))
                  (when
                    (and required (< slot 0))
                    (io.panic
                      (str_cat.str-cat
                        "Object must-use inventory has no entry for "
                        (string.copy module)
                        "."
                        name)))
                  (when (< slot 0) (continue))
                  (when
                    (array-ref seen slot)
                    (io.panic
                      (str_cat.str-cat
                        "Duplicate object must-use declaration "
                        name)))
                  (unless
                    (= marked (array-ref expected slot).marked)
                    (io.panic
                      (str_cat.str-cat
                        (if marked
                          "Excluded object declaration is marked must-use: "
                          "Object must-use declaration missing or unmarked: ")
                        name)))
                  (set! (array-ref seen slot) true))))))])
    (ast.ast-node-pool-context-destroy-storage! pools)))

(define (compiler-object-check-must-use-inventory!) : unit
  (let
    [modules
      (array
        "compiler_object_elf"
        "compiler_object_coff"
        "compiler_object_archive"
        "compiler_eh_frame"
        "compiler_sframe_v3"
        "compiler_machine_x64"
        "compiler_windows_coff_core"
        "compiler_assemble_linux_x64")]
    [expected
      (array
        (ObjectMustUseDecision
          "compiler_object_elf"
          "ResultCompilerObjectElf"
          true)
        (ObjectMustUseDecision
          "compiler_object_elf"
          "ResultElfSectionHeader"
          true)
        (ObjectMustUseDecision
          "compiler_object_coff"
          "ResultCompilerObjectCoff"
          true)
        (ObjectMustUseDecision "compiler_object_archive" "ResultObject" true)
        (ObjectMustUseDecision "compiler_object_archive" "ResultMember" true)
        (ObjectMustUseDecision "compiler_object_archive" "ResultExport" true)
        (ObjectMustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameImage"
          true)
        (ObjectMustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameOutput"
          true)
        (ObjectMustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameHeaderBytes"
          true)
        (ObjectMustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameHeader"
          true)
        (ObjectMustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameRows"
          true)
        (ObjectMustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameCieParse"
          true)
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3Image"
          true)
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3Plan"
          true)
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3Bytes"
          true)
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3Rule"
          true)
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3RowIndex"
          true)
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3RowPlan"
          true)
        (ObjectMustUseDecision "compiler_machine_x64" "MachineCheck" true)
        (ObjectMustUseDecision
          "compiler_windows_coff_core"
          "ResultCompilerWindowsBatchArtifact"
          true)
        (ObjectMustUseDecision
          "compiler_assemble_linux_x64"
          "ResultTables"
          true)
        ;; Exclusions: values and descriptions, not failures.
        (ObjectMustUseDecision
          "compiler_sframe_v3"
          "CompilerSframeV3Rule"
          false)
        (ObjectMustUseDecision "compiler_machine_x64" "MachineWidth" false)
        (ObjectMustUseDecision "compiler_machine_x64" "MachineInstr" false))]
    [seen (__tl_make-array bool (array-length expected))]
    (for [index (iterator.range 0 (array-length modules))]
      (object-must-use-check-module!
        (& (array-ref modules index))
        (& expected)
        (&mut seen)))
    (for [index (iterator.range 0 (array-length expected))]
      (unless
        (array-ref seen index)
        (io.panic
          (str_cat.str-cat
            "Object must-use declaration missing: "
            (string.copy (& (array-ref expected index).module))
            "."
            (string.copy (& (array-ref expected index).name))))))))

(test
  compiler-object-must-use-inventory
  (compiler-object-check-must-use-inventory!))