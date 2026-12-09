;; compiler_object_must_use_tests.tl - must-use declaration gates for the
;; object, unwind and machine-check modules (#7605) and for the compiler
;; driver, its command frontends and the loader (#7457).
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

(defstruct MustUseDecision
  (module String)
  (name String)
  (marked bool))

(define (must-use-inventory-enum-has-err?
  [variants : (& ast.AstVariantDefList)]) : bool
  (let
    [found false]
    (for [index (iterator.range 0 variants.len)]
      (match (array-ref variants.slots index)
        [(Def name-id _ _)
          (when (string.eq (& (ci.intern-str name-id)) "Err") (set! found true))]))
    found))

(define (must-use-inventory-check-module!
  [module : (& str)]
  [expected : (& (Slice MustUseDecision))]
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
                      (must-use-inventory-enum-has-err? (& variants))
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
                        "Must-use inventory has no entry for "
                        (string.copy module)
                        "."
                        name)))
                  (when (< slot 0) (continue))
                  (when
                    (array-ref seen slot)
                    (io.panic
                      (str_cat.str-cat "Duplicate must-use declaration " name)))
                  (unless
                    (= marked (array-ref expected slot).marked)
                    (io.panic
                      (str_cat.str-cat
                        (if marked
                          "Excluded declaration is marked must-use: "
                          "Must-use declaration missing or unmarked: ")
                        name)))
                  (set! (array-ref seen slot) true))))))])
    (ast.ast-node-pool-context-destroy-storage! pools)))

(define (must-use-inventory-check! [expected : (& (Slice MustUseDecision))]) : unit
  ;; Parse each listed module once, in the order the decisions name it.
  (let
    [seen (__tl_make-array bool (array-length expected))]
    (for [index (iterator.range 0 (array-length expected))]
      (let
        [first : bool true]
        (for [earlier (iterator.range 0 index)]
          (when
            (string.eq
              (& (array-ref expected earlier).module)
              (& (array-ref expected index).module))
            (set! first false)
            (break)))
        (when
          first
          (must-use-inventory-check-module!
            (& (array-ref expected index).module)
            expected
            (&mut seen)))))
    (for [index (iterator.range 0 (array-length expected))]
      (unless
        (array-ref seen index)
        (io.panic
          (str_cat.str-cat
            "Must-use declaration missing: "
            (string.copy (& (array-ref expected index).module))
            "."
            (string.copy (& (array-ref expected index).name))))))))

(define (compiler-object-check-must-use-inventory!) : unit
  (let
    [expected
      (array
        (MustUseDecision "compiler_object_elf" "ResultCompilerObjectElf" true)
        (MustUseDecision "compiler_object_elf" "ResultElfSectionHeader" true)
        (MustUseDecision "compiler_object_coff" "ResultCompilerObjectCoff" true)
        (MustUseDecision "compiler_object_archive" "ResultObject" true)
        (MustUseDecision "compiler_object_archive" "ResultMember" true)
        (MustUseDecision "compiler_object_archive" "ResultExport" true)
        (MustUseDecision "compiler_eh_frame" "ResultCompilerEhFrameImage" true)
        (MustUseDecision "compiler_eh_frame" "ResultCompilerEhFrameOutput" true)
        (MustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameHeaderBytes"
          true)
        (MustUseDecision "compiler_eh_frame" "ResultCompilerEhFrameHeader" true)
        (MustUseDecision "compiler_eh_frame" "ResultCompilerEhFrameRows" true)
        (MustUseDecision
          "compiler_eh_frame"
          "ResultCompilerEhFrameCieParse"
          true)
        (MustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3Image"
          true)
        (MustUseDecision "compiler_sframe_v3" "ResultCompilerSframeV3Plan" true)
        (MustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3Bytes"
          true)
        (MustUseDecision "compiler_sframe_v3" "ResultCompilerSframeV3Rule" true)
        (MustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3RowIndex"
          true)
        (MustUseDecision
          "compiler_sframe_v3"
          "ResultCompilerSframeV3RowPlan"
          true)
        (MustUseDecision "compiler_machine_x64" "MachineCheck" true)
        (MustUseDecision
          "compiler_windows_coff_core"
          "ResultCompilerWindowsBatchArtifact"
          true)
        (MustUseDecision "compiler_assemble_linux_x64" "ResultTables" true)
        ;; Exclusions: values and descriptions, not failures.
        (MustUseDecision "compiler_sframe_v3" "CompilerSframeV3Rule" false)
        (MustUseDecision "compiler_machine_x64" "MachineWidth" false)
        (MustUseDecision "compiler_machine_x64" "MachineInstr" false))]
    (must-use-inventory-check! (& expected))))

(test
  compiler-object-must-use-inventory
  (compiler-object-check-must-use-inventory!))

(define (compiler-driver-check-must-use-inventory!) : unit
  (let
    [expected
      (array
        (MustUseDecision "compiler_driver_core" "ResultCompilerDriver" true)
        (MustUseDecision
          "compiler_driver_core"
          "ResultCompilerDriverBuffer"
          true)
        (MustUseDecision "compiler_driver_core" "ResultCompilerDriverPic" true)
        (MustUseDecision
          "compiler_driver_core"
          "ResultCompilerDriverLowered"
          true)
        (MustUseDecision "compiler_driver_core" "ResultCompilerDriverEmit" true)
        (MustUseDecision "compiler_driver_core" "CompilerDriverEmitted" true)
        (MustUseDecision
          "compiler_driver_core"
          "ResultCompilerDriverPackagePaths"
          true)
        (MustUseDecision
          "compile_cli_core"
          "ResultCompileCliBatchEntryList"
          true)
        (MustUseDecision
          "compile_cli_core"
          "ResultCompileCliWindowsBatchEntryList"
          true)
        (MustUseDecision
          "compile_cli_core"
          "ResultCompileCliWindowsBatchEntry"
          true)
        (MustUseDecision "compile_cli_core" "ResultCompileCliConfig" true)
        (MustUseDecision "compile_cli_core" "ResultCompileCliBatchConfig" true)
        (MustUseDecision "compile_cli_core" "CompileCliAction" true)
        (MustUseDecision "clean_cli_core" "ResultCleanConfig" true)
        (MustUseDecision "cli_option_core" "ResultCliBackendMode" true)
        (MustUseDecision "repl_cli_core" "ReplLineResult" true)
        (MustUseDecision "repl_cli_core" "ResultReplString" true)
        (MustUseDecision "repl_cli_core" "ResultReplDeclList" true)
        (MustUseDecision "test_cli_core" "ResultTestConfig" true)
        (MustUseDecision "test_cli_core" "ResultTestBatchPaths" true)
        (MustUseDecision "test_cli_core" "ResultTestSeed" true)
        (MustUseDecision "test_cli_core" "ResultTestPackageTotals" true)
        (MustUseDecision "test_cli_core" "ResultTestFileCheck" true)
        (MustUseDecision "test_cli_core" "ResultTlTestPackageLinkInputs" true)
        (MustUseDecision "test_cli_core" "ResultTlTestInlineCheck" true)
        (MustUseDecision "test_cli_core" "TlTestChildOutcome" true)
        (MustUseDecision "test_cli_core" "InlineCombinedLoad" true)
        (MustUseDecision "compiler_check_core" "ResultCompilerCheck" true)
        (MustUseDecision
          "compiler_check_core"
          "ResultCompilerCheckWithPaths"
          true)
        (MustUseDecision
          "compiler_check_core"
          "ResultCompilerCheckOverlay"
          true)
        (MustUseDecision
          "compiler_check_core"
          "ResultCompilerCheckOverlayPackage"
          true)
        (MustUseDecision "check_cli_core" "ResultSelfhostCheckConfig" true)
        (MustUseDecision "header_cli_core" "ResultHeaderConfig" true)
        (MustUseDecision "package_fetch_cli_core" "ResultFetchConfig" true)
        ;; Exclusions: observations and option matches, not failures.
        (MustUseDecision "cache_cli_core" "CacheDirectory" false)
        (MustUseDecision "cli_option_core" "CliOptionMatch" false))]
    (must-use-inventory-check! (& expected))))

(test
  compiler-driver-must-use-inventory
  (compiler-driver-check-must-use-inventory!))

(define (compiler-load-check-must-use-inventory!) : unit
  (let
    [expected
      (array
        (MustUseDecision "compiler_load" "ResultCompilerLoad" true)
        (MustUseDecision "compiler_load" "ResultCompilerLoadWithPaths" true)
        (MustUseDecision "compiler_load" "ResultCompilerLoadFilePath" true)
        (MustUseDecision "compiler_load" "ResultPkgResolve" true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadResolvedImport"
          true)
        (MustUseDecision "compiler_load" "ResultCompilerLoadPackageEntry" true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadPackageSpmdInterface"
          true)
        (MustUseDecision "compiler_load" "ResultCompilerLoadInclude" true)
        (MustUseDecision "compiler_load" "ResultCompilerLoadModuleId" true)
        (MustUseDecision "compiler_load" "ResultCompilerLoadAliasCheck" true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadSurfaceSummary"
          true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadDependencyCatalogUnit"
          true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadPackageTliHydrate"
          true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadPackageDepImport"
          true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerLoadIncludeHistory"
          true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgLink" true)
        (MustUseDecision "compiler_load" "ResultPkgStrVec" true)
        (MustUseDecision "compiler_load" "ResultResolvedCompilerOrigin" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgField" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgOverrides" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgTarget" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgStringList" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgManifest" true)
        (MustUseDecision
          "compiler_load"
          "ResultCompilerPkgManifestDiagnostic"
          true)
        (MustUseDecision "compiler_load" "ResultPkgString" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgKind" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgDeps" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgSpannedLink" true)
        (MustUseDecision "compiler_load" "ResultCompilerPkgSettings" true)
        ;; Exclusion: classifies a macro's result shape, not a failure.
        (MustUseDecision
          "compiler_load"
          "CompilerLoadSurfaceMacroResultKind"
          false))]
    (must-use-inventory-check! (& expected))))

(test
  compiler-load-must-use-inventory
  (compiler-load-check-must-use-inventory!))

(define (cli-command-check-must-use-inventory!) : unit
  (let
    [expected
      (array
        (MustUseDecision "run_cli_core" "ResultRunCliConfig" true)
        (MustUseDecision "expand_cli_core" "ResultSelfhostExpandConfig" true)
        (MustUseDecision
          "compiler_expand_query"
          "CompilerExpandQueryResult"
          true)
        (MustUseDecision "compiler_expand_query" "CompilerExpandReport" true)
        (MustUseDecision "tli_cli_core" "TliSysrootOpenCatalog" true)
        (MustUseDecision "tli_cli_core" "TliOpenNonStdlibDir" true)
        (MustUseDecision "tli_cli_core" "ResultTliCatalogOpen" true)
        (MustUseDecision "tli_cli_core" "TliExtraCatalogOpen" true)
        (MustUseDecision "tli_cli_core" "ResultTliPackageCatalogOpen" true)
        (MustUseDecision "tli_cli_core" "ResultTliSpmdCallables" true)
        (MustUseDecision "tli_cli_core" "ResultTliPackageSourceDigest" true)
        (MustUseDecision "tli_cli_core" "TliInspectSysroot" true)
        (MustUseDecision "tli_cli_core" "TliInspectBytes" true)
        (MustUseDecision "tli_cli_core" "TliSysrootDirectory" true)
        ;; Exclusions: cached batch replay records and observations.
        (MustUseDecision "tli_cli_core" "TliBatchCatalogOutcome" false)
        (MustUseDecision "tli_cli_core" "TliBatchExtraOutcome" false)
        (MustUseDecision "tli_cli_core" "TliSysroot" false)
        (MustUseDecision "explain_cli_core" "DiagnosticExplainLookup" false))]
    (must-use-inventory-check! (& expected))))

(test cli-command-must-use-inventory (cli-command-check-must-use-inventory!))