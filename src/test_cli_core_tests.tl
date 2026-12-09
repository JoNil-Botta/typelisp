;; test_cli_core_tests.tl - White-box tests for the test CLI: batch paths, seeded
;; shuffle and selection, harness reachability and imported-test pruning.
(import compiler_backend_state as be_state)
(import compiler_owned_view as owned_view)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.process)
(import stdlib.process_runtime)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as tltest_name_map)
(import stdlib.vector)
(import (vector.vector String) as cli_svec)
(import build_run_core)
(import compiler_ast_types as ast)
(import compiler_ast_types_tests as ast_tests)
(import compiler_builtin_ids as cbi)
(import compiler_cfg_core as cfg_core)
(import compiler_diagnostic as cdiag)
(import compiler_driver_core as driver)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_ir_types as ir)
(import compiler_load)
(import compiler_lower as lower)
(import compiler_profile_state as profile_state)
(import compiler_typecheck_api)
(import stdlib.string)
(import stdlib.time)
(import sym_i64_env)
(import test_cli_core as tltest)

(define (tltest-write-text [path : (& path str)] [contents : String]) : unit
  (io.write-file path (byte_buf.str-as-bytes (& contents))))

;; The fixture sources share the temp dir, so remove every entry in it.
;; Windows can briefly refuse to delete an image that just exited (still
;; mapped, or held by a scanner), so retry the whole cleanup a few times.
(define (tltest-clean-temp-files! [files : build_run_core.SourceToolTempFiles]) : unit
  (let
    [attempt : i64 1]
    [clean? : bool (tltest.tltest-stage-clean-files (& files))]
    (while (and (not clean?) (< attempt 5))
      (let
        [_slept (time.sleep-ms 100)]
        unit)
      (+= attempt 1)
      (set! clean? (tltest.tltest-stage-clean-files (& files))))
    (unless clean? (io.panic "test: fixture temp cleanup failed"))))

(define (tltest-eq-id) : i64
  (cbi.compiler-builtin-refresh!)
  cbi.compiler-builtin-id-eq)

(define (tltest-string-id) : i64
  (cbi.compiler-builtin-refresh!)
  cbi.compiler-builtin-id-fix-string)

(test
  test-batch-paths-vector-preserves-order
  (if (let
    [paths : cli_svec.Vec
      (tltest.tltest-batch-paths-from-text "a.tl\n\nb.tl\r\nc.tl")]
    (and
      (= (cli_svec.len (& paths)) 3)
      (string.eq (cli_svec.get (& paths) 0 "") "a.tl")
      (string.eq (cli_svec.get (& paths) 1 "") "b.tl")
      (string.eq (cli_svec.get (& paths) 2 "") "c.tl")))
    unit
    (io.panic "test: batch path vector self-test mismatch")))

(define (tltest-shuffle-golden-permutation-ok?) : bool
  (let
    [items : (__tl_dyn-array i64) (__tl_make-array i64 5)]
    [state : u64 (tltest.tltest-shuffle-initial-state (cast 42 : u64))]
    [index : i64 4]
    (set! (array-ref items 0) 0)
    (set! (array-ref items 1) 1)
    (set! (array-ref items 2) 2)
    (set! (array-ref items 3) 3)
    (set! (array-ref items 4) 4)
    (while (> index 0)
      (let
        [next-state : u64 (tltest.tltest-xorshift64-next state)]
        [other : i64 (cast (% next-state (cast (+ index 1) : u64)) : i64)]
        [saved : i64 (array-ref items index)]
        (set! state next-state)
        (set! (array-ref items index) (array-ref items other))
        (set! (array-ref items other) saved)
        (-= index 1)))
    (and
      (= (array-ref items 0) 3)
      (= (array-ref items 1) 0)
      (= (array-ref items 2) 2)
      (= (array-ref items 3) 4)
      (= (array-ref items 4) 1))))

(test
  test-cli-replayable-shuffle-and-selection
  (let
    [invocation : tltest.TestInvocation (tltest.tltest-invocation)]
    (if (and
      (match (tltest.tltest-parse-seed "0")
        [(Ok value) (= value (cast 0 : u64))]
        [_ false])
      (match (tltest.tltest-parse-seed "18446744073709551615")
        [(Ok value)
          (and
            (= value (bit-not (cast 0 : u64)))
            (string.eq (tltest.tltest-u64-decimal value) "18446744073709551615"))]
        [_ false])
      (match (tltest.tltest-parse-seed "18446744073709551616")
        [(Err _) true]
        [_ false])
      (match (tltest.tltest-parse-seed "-1")
        [(Err _) true]
        [_ false])
      (tltest-shuffle-golden-permutation-ok?)
      (match (tltest.tltest-test-selection
        (& (ast.ast-test-metadata-new (Some "reason") false 0 ""))
        (& invocation))
        [(Ignored reason) (string.eq reason "reason")]
        [_ false])
      (match (tltest.tltest-test-selection
        (& (ast.ast-test-metadata-new No true 0 ""))
        (& invocation))
        [(SlowSkipped) true]
        [_ false])
      (begin
        (set! invocation.tool.include-ignored true)
        (match (tltest.tltest-test-selection
          (& (ast.ast-test-metadata-new (Some "reason") true 0 ""))
          (& invocation))
          [(SlowSkipped) true]
          [_ false]))
      (begin
        (set! invocation.tool.include-slow true)
        (match (tltest.tltest-test-selection
          (& (ast.ast-test-metadata-new (Some "reason") true 0 ""))
          (& invocation))
          [(Run) true]
          [_ false])))
      unit
      (io.panic "test CLI replayable shuffle/selection self-test mismatch"))))

(define (tltest-path-at [paths : (& paths ast.AstDeclPathList)] [index : i64]) : String
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) ""]
    [(Cons path rest)
      (if (= index 0)
        path
        (tltest-path-at rest (- index 1)))]))

(define (tltest-path-lanes-eq?
  [paths : (& paths ast.AstDeclPathList)]
  [index : i64]
  [owner-id : i64]
  [provenance-id : i64]) : bool
  (and
    (= (ast.ast-decl-path-list-owner-id paths index -1) owner-id)
    (= (ast.ast-decl-path-list-provenance-id paths index -1) provenance-id)))

(define (tltest-decl-name [decl : ast.AstDecl]) : String
  (match decl
    [(or (Def _ name _ _) (DefFn _ name _ _ _ _) (DefMacro _ name _ _ _)
         (Extern _ name _ _ _))
      (ci.intern-str name)]
    [(Unsafe inner-box)
      (let
        [inner : ast.AstDecl (deref inner-box)]
        (tltest-decl-name inner))]
    [_ ""]))

(define (tltest-decl-name-at [decls : (& decls ast.AstDeclList)] [index : i64]) : String
  (match (ast.ast-decl-list-step decls)
    [(Nil) ""]
    [(Cons decl rest)
      (if (= index 0)
        (tltest-decl-name decl)
        (tltest-decl-name-at rest (- index 1)))]))

(define (tltest-decl-list-has-name?
  [decls : (& decls ast.AstDeclList)]
  [name : String]) : bool
  (match (ast.ast-decl-list-step decls)
    [(Nil) false]
    [(Cons decl rest)
      (if (string.eq (tltest-decl-name decl) name)
        true
        (tltest-decl-list-has-name? rest name))]))

(test
  test-cli-inline-harness-keeps-alias-qualified-base
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [span : ast.AstSourceSpan (ast.ast-source-span 1 1 1 1)]
    [dep-path : String "stdlib/string.tl"]
    [source : String "stdlib/args.tl"]
    [stdlib-string-id : i64 (ci.intern-generated-name "stdlib.string")]
    [stdlib-args-id : i64 (ci.intern-generated-name "stdlib.args")]
    [string-id : i64 (tltest-string-id)]
    [eq-id : i64 (tltest-eq-id)]
    [string-eq-id : i64
      (ci.intern-generated-dotted-name "string.eq" string-id string-id eq-id)]
    [owned-id : i64 (ci.intern-generated-name "owned")]
    [dep-fn : ast.AstDecl
      (ast.ast-decl-def-fn-id
        eq-id
        (ast.ast-param-list-new)
        (Bool)
        (ast.ast-node-push (Literal (Bool true))))]
    [source-import : ast.AstDecl
      (Import
        (ast.ast-decl-meta-runtime-with-aggregate-markers 0)
        (Spec
          (Module)
          (string.copy (& dep-path))
          (Some stdlib-string-id)
          (Some string-id)
          (box span)))]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& (ast.ast-decl-module-id stdlib-string-id))
        (&
          (ast.ast-decl-cons
            (& dep-fn)
            (&
              (ast.ast-decl-cons
                (& (ast.ast-decl-module-id stdlib-args-id))
                (&
                  (ast.ast-decl-cons
                    (& source-import)
                    (&
                      (ast.ast-decl-cons
                        (&
                          (ast.ast-decl-test-id
                            owned-id
                            (tltest.tltest-call-expr-id string-eq-id)
                            span))
                        (& (ast.ast-decl-list-new)))))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        (string.copy (& dep-path))
        (ast.ast-decl-root-path-cons
          dep-path
          (ast.ast-decl-root-path-cons
            (string.copy (& source))
            (ast.ast-decl-root-path-cons
              (string.copy (& source))
              (ast.ast-decl-root-path-cons
                (string.copy (& source))
                (ast.ast-decl-path-list-new))))))]
    (match (tltest.tltest-build-file-harness
      (& source)
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (and
              (= count 1)
              (tltest-decl-list-has-name? (deref harness-decls-box) "eq"))])]))
    unit
    (io.panic "test CLI alias-qualified reachability mismatch")))

(test
  test-cli-vector-builders-preserve-order
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [helper-name : String "__tl_fixture_helper"]
    [helper-id : i64 (ci.intern-generated-name (& helper-name))]
    [first-id : i64 (ci.intern-generated-name "first")]
    [second-id : i64 (ci.intern-generated-name "second")]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    [first-span : ast.AstSourceSpan (ast.ast-source-span 11 1 11 1)]
    [second-span : ast.AstSourceSpan (ast.ast-source-span 22 1 22 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& helper-decl)
        (&
          (ast.ast-decl-cons
            (&
              (ast.ast-decl-test-id
                first-id
                (tltest.tltest-call-expr-id helper-id)
                first-span))
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-test-id
                    second-id
                    (tltest.tltest-call-expr-id helper-id)
                    second-span))
                (& (ast.ast-decl-list-new)))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "runtime.tl"
        (ast.ast-decl-root-path-cons
          "driver.tl"
          (ast.ast-decl-root-path-cons "driver.tl" (ast.ast-decl-path-list-new))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program harness-paths count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 2)
                (string.eq (tltest-decl-name-at harness-decls 0) helper-name)
                (string.eq (tltest-decl-name-at harness-decls 1) "")
                (string.eq
                  (tltest-decl-name-at harness-decls 2)
                  "__tl_inline_test_0")
                (string.eq (tltest-decl-name-at harness-decls 3) "")
                (string.eq
                  (tltest-decl-name-at harness-decls 4)
                  "__tl_inline_test_1")
                (string.eq (tltest-decl-name-at harness-decls 5) "")
                (string.eq (tltest-decl-name-at harness-decls 6) "")
                (string.eq (tltest-decl-name-at harness-decls 7) "main")
                (string.eq (tltest-path-at harness-paths 0) "runtime.tl")
                (string.eq (tltest-path-at harness-paths 1) "driver.tl")
                (string.eq (tltest-path-at harness-paths 2) "driver.tl")
                (string.eq (tltest-path-at harness-paths 3) "driver.tl")
                (string.eq (tltest-path-at harness-paths 4) "driver.tl")
                (string.eq (tltest-path-at harness-paths 5) "driver.tl")
                (string.eq (tltest-path-at harness-paths 6) "driver.tl")
                (string.eq (tltest-path-at harness-paths 7) "driver.tl")))])]))
    unit
    (io.panic "test CLI vector builder order mismatch")))

(test
  test-cli-inline-harness-keeps-global-field-roots
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [seed : i64 (ci.intern "field-root-seed")]
    [owner : i64 (ci.intern "field-root-owner")]
    [dead : i64 (ci.intern "field-root-unrelated")]
    [field : i64 (ci.intern "field-root-owner.nested.value")]
    [unit-expr : i64 (ast.ast-node-push (Literal (Unit)))]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& (ast.ast-decl-def-id seed (No) unit-expr))
        (&
          (ast.ast-decl-cons
            (& (ast.ast-decl-def-id owner (No) (ast.ast-node-push (Var seed))))
            (&
              (ast.ast-decl-cons
                (& (ast.ast-decl-def-id dead (No) unit-expr))
                (&
                  (ast.ast-decl-cons
                    (&
                      (ast.ast-decl-test-id
                        (ci.intern "uses-global-field-root")
                        (ast.ast-node-push (Var field))
                        (ast.ast-source-span 1 1 1 1)))
                    (& (ast.ast-decl-list-new)))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "field-root.tl"
        (ast.ast-decl-root-path-cons
          "field-root.tl"
          (ast.ast-decl-root-path-cons
            "field-root.tl"
            (ast.ast-decl-root-path-cons
              "field-root.tl"
              (ast.ast-decl-path-list-new)))))]
    (match (tltest.tltest-build-file-harness
      (& "field-root.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [kept : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (tltest-decl-list-has-name? kept "field-root-owner")
                (tltest-decl-list-has-name? kept "field-root-seed")
                (not (tltest-decl-list-has-name? kept "field-root-unrelated"))))])]))
    unit
    (io.panic "test CLI global field root reachability mismatch")))

(test
  test-cli-inline-harness-keeps-structural-global-field-roots
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [owner-state : ci.InternCompatState (ci.intern-compat-state-new)]
    [root-id : i64
      (ci.intern-compat-state-intern (&mut owner-state) "structural-field-root")]
    [field-id : i64
      (ci.intern-compat-state-intern
        (&mut owner-state)
        "structural-field-root.nested.value")]
    [module-id : i64
      (ci.intern-compat-state-intern (&mut owner-state) "field-module")]
    [dead-id : i64
      (ci.intern-compat-state-intern (&mut owner-state) "unrelated-field-root")]
    [session : cis.InternStructuralSessionHandle
      (cis.intern-structural-session-handle-from-source-names
        (ci.intern-source-name-session-handle
          (ci.intern-source-name-session-from-state owner-state)))]
    [pair-id : i64
      (cis.intern-structural-key-raw
        (cis.intern-structural-session-composite-pair-key
          session
          module-id
          field-id))]
    [triple-id : i64
      (cis.intern-structural-key-raw
        (cis.intern-structural-session-composite-triple-key
          session
          module-id
          module-id
          field-id))]
    [owner-id : i64
      (cis.intern-structural-key-raw
        (cis.intern-structural-session-composite-pair-key
          session
          module-id
          root-id))]
    [marked : tltest_name_map.Map
      (tltest.tltest-reach-mark-source-name
        session
        (tltest_name_map.with-capacity 8)
        pair-id)]
    (and
      (= (tltest.tltest-reach-name-source-base-id session pair-id) field-id)
      (= (tltest.tltest-reach-name-source-base-id session triple-id) pair-id)
      (tltest.tltest-reachable-name-marked? session (& marked) owner-id)
      (not (tltest.tltest-reachable-name-marked? session (& marked) dead-id))))
    unit
    (io.panic "test CLI structural field owner reachability mismatch")))

(test
  test-cli-inline-harness-normalizes-inactive-field-owner
  (if (let
    [home : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [decoy : ci.InternCompatState (ci.intern-compat-state-new)]
    [decoy-id : i64
      (ci.intern-compat-state-intern
        (&mut decoy)
        "__tl_macro_global$probe/foreign")]
    [owner : ci.InternCompatState (ci.intern-compat-state-new)]
    [index : i64 0]
    [_fill : unit
      (while (< (ci.intern-compat-state-pool-len (& owner)) decoy-id)
        (begin
          (ci.intern-compat-state-intern
            (&mut owner)
            (& (string.int->string index)))
          unit)
        (+= index 1))]
    [field-id : i64 (ci.intern-compat-state-intern (&mut owner) "owner.field")]
    [session : cis.InternStructuralSessionHandle
      (cis.intern-structural-session-handle-from-source-names
        (ci.intern-source-name-session-handle
          (ci.intern-source-name-session-from-state owner)))]
    (unless (= decoy-id field-id) (io.panic "probe setup IDs differ"))
    (ci.intern-compat-state-install! decoy)
    (unless
      (and
        (ci.intern-qualified? field-id)
        (ci.intern-macro-global-name-id? field-id))
      (io.panic "probe setup decoy not classified"))
    (let
      [valid : bool
        (= (tltest.tltest-reach-name-source-base-id session field-id) field-id)]
      (ci.intern-compat-state-install! home)
      valid))
    unit
    (io.panic "test CLI field owner normalization consulted the installed pool")))

(test
  test-cli-inline-harness-keeps-lowered-runtime-helpers
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [unit-expr : i64 (ast.ast-node-push (Literal (Unit)))]
    [substring-id : i64 cbi.compiler-builtin-id-runtime-substring]
    [str-view-id : i64 cbi.compiler-builtin-id-runtime-str-view]
    [bytes-view-id : i64 cbi.compiler-builtin-id-tl-bytes-view-from-str-parts]
    [helper-id : i64 (ci.intern-generated-name "__tl_generated_runtime_helper")]
    [test-id : i64 (ci.intern-generated-name "keeps-generated-runtime")]
    [substring-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        substring-id
        (ast.ast-param-list-new)
        (Unit)
        unit-expr)]
    [str-view-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        str-view-id
        (ast.ast-param-list-new)
        (Unit)
        unit-expr)]
    [helper-body : i64
      (ast.ast-node-push
        (Begin
          (ast.ast-expr-cons
            (ast.ast-expr-with-scratch
              (ast.ast-expr-cons unit-expr (& (ast.ast-expr-list-new))))
            (&
              (ast.ast-expr-cons
                (tltest.tltest-call-expr-id bytes-view-id)
                (& (ast.ast-expr-cons unit-expr (& (ast.ast-expr-list-new)))))))))]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        helper-body)]
    [span : ast.AstSourceSpan (ast.ast-source-span 17 1 17 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& substring-decl)
        (&
          (ast.ast-decl-cons
            (& str-view-decl)
            (&
              (ast.ast-decl-cons
                (& helper-decl)
                (&
                  (ast.ast-decl-cons
                    (&
                      (ast.ast-decl-test-id
                        test-id
                        (tltest.tltest-call-expr-id helper-id)
                        span))
                    (& (ast.ast-decl-list-new)))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "stdlib/runtime.tl"
        (ast.ast-decl-root-path-cons
          "stdlib/runtime.tl"
          (ast.ast-decl-root-path-cons
            "driver.tl"
            (ast.ast-decl-root-path-cons
              "driver.tl"
              (ast.ast-decl-path-list-new)))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (string.eq (tltest-decl-name-at harness-decls 0) "substring")
                (string.eq (tltest-decl-name-at harness-decls 1) "str-view")
                (string.eq
                  (tltest-decl-name-at harness-decls 2)
                  "__tl_generated_runtime_helper")))])]))
    unit
    (io.panic "test CLI inline harness dropped lowered runtime helper")))

(test
  test-cli-inline-harness-keeps-lambda-runtime-helper
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [unit-expr : i64 (ast.ast-node-push (Literal (Unit)))]
    [substring-id : i64 cbi.compiler-builtin-id-runtime-substring]
    [helper-id : i64 (ci.intern-generated-name "__tl_generated_lambda_helper")]
    [test-id : i64 (ci.intern-generated-name "keeps-generated-lambda-runtime")]
    [substring-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        substring-id
        (ast.ast-param-list-new)
        (Unit)
        unit-expr)]
    [lambda-expr : i64
      (ast.ast-expr-lambda (ast.ast-param-list-new) No unit-expr)]
    [helper-body : i64
      (ast.ast-node-push
        (Begin
          (ast.ast-expr-cons
            lambda-expr
            (& (ast.ast-expr-cons unit-expr (& (ast.ast-expr-list-new)))))))]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        helper-body)]
    [span : ast.AstSourceSpan (ast.ast-source-span 18 1 18 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& substring-decl)
        (&
          (ast.ast-decl-cons
            (& helper-decl)
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-test-id
                    test-id
                    (tltest.tltest-call-expr-id helper-id)
                    span))
                (& (ast.ast-decl-list-new)))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "stdlib/runtime.tl"
        (ast.ast-decl-root-path-cons
          "driver.tl"
          (ast.ast-decl-root-path-cons "driver.tl" (ast.ast-decl-path-list-new))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (string.eq (tltest-decl-name-at harness-decls 0) "substring")
                (string.eq
                  (tltest-decl-name-at harness-decls 1)
                  "__tl_generated_lambda_helper")))])]))
    unit
    (io.panic "test CLI inline harness dropped lambda runtime helper")))

(test
  test-cli-inline-harness-keeps-substring-runtime-helper
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [unit-expr : i64 (ast.ast-node-push (Literal (Unit)))]
    [substring-id : i64 cbi.compiler-builtin-id-runtime-substring]
    [helper-id : i64
      (ci.intern-generated-name "__tl_generated_substring_helper")]
    [test-id : i64
      (ci.intern-generated-name "keeps-generated-substring-runtime")]
    [substring-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        substring-id
        (ast.ast-param-list-new)
        (Unit)
        unit-expr)]
    [helper-body : i64
      (ast.ast-node-push
        (Begin
          (ast.ast-expr-cons
            (tltest.tltest-call-expr-id substring-id)
            (& (ast.ast-expr-cons unit-expr (& (ast.ast-expr-list-new)))))))]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        helper-body)]
    [span : ast.AstSourceSpan (ast.ast-source-span 19 1 19 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& substring-decl)
        (&
          (ast.ast-decl-cons
            (& helper-decl)
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-test-id
                    test-id
                    (tltest.tltest-call-expr-id helper-id)
                    span))
                (& (ast.ast-decl-list-new)))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "stdlib/runtime.tl"
        (ast.ast-decl-root-path-cons
          "driver.tl"
          (ast.ast-decl-root-path-cons "driver.tl" (ast.ast-decl-path-list-new))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (string.eq (tltest-decl-name-at harness-decls 0) "substring")
                (string.eq
                  (tltest-decl-name-at harness-decls 1)
                  "__tl_generated_substring_helper")))])]))
    unit
    (io.panic "test CLI inline harness dropped substring runtime helper")))

(test
  test-cli-inline-harness-skips-imported-tests
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [helper-name : String "__tl_imported_skip_helper"]
    [helper-id : i64 (ci.intern-generated-name (& helper-name))]
    [owned-id : i64 (ci.intern-generated-name "owned")]
    [imported-id : i64 (ci.intern-generated-name "imported")]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    [owned-span : ast.AstSourceSpan (ast.ast-source-span 5 1 5 1)]
    [imported-span : ast.AstSourceSpan (ast.ast-source-span 9 1 9 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& helper-decl)
        (&
          (ast.ast-decl-cons
            (&
              (ast.ast-decl-test-id
                owned-id
                (tltest.tltest-call-expr-id helper-id)
                owned-span))
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-test-id
                    imported-id
                    (tltest.tltest-call-expr-id helper-id)
                    imported-span))
                (& (ast.ast-decl-list-new)))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "driver.tl"
        (ast.ast-decl-root-path-cons
          "driver.tl"
          (ast.ast-decl-root-path-cons
            "imported.tl"
            (ast.ast-decl-path-list-new))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program harness-paths count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (string.eq (tltest-decl-name-at harness-decls 0) helper-name)
                (string.eq (tltest-decl-name-at harness-decls 1) "")
                (string.eq
                  (tltest-decl-name-at harness-decls 2)
                  "__tl_inline_test_0")
                (string.eq (tltest-decl-name-at harness-decls 3) "")
                (string.eq (tltest-decl-name-at harness-decls 4) "")
                (string.eq (tltest-decl-name-at harness-decls 5) "main")
                (string.eq (tltest-path-at harness-paths 0) "driver.tl")
                (string.eq (tltest-path-at harness-paths 1) "driver.tl")
                (string.eq (tltest-path-at harness-paths 2) "driver.tl")
                (string.eq (tltest-path-at harness-paths 3) "driver.tl")
                (string.eq (tltest-path-at harness-paths 4) "driver.tl")
                (string.eq (tltest-path-at harness-paths 5) "driver.tl")))])]))
    unit
    (io.panic "test CLI inline harness kept imported test")))

(define (tltest-import-alias-preserved? [decl : ast.AstDecl]) : bool
  (match decl
    [(Import decl-meta (Spec _ _ (Some module) (Some alias) _))
      (and
        (string.eq (ci.intern-str module) "stdlib.core_macros")
        (string.eq (ci.intern-str alias) "core"))]
    [_ false]))

(test
  test-cli-inline-harness-preserves-import-aliases
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [module-id : i64 (ci.intern-generated-name "stdlib.core_macros")]
    [alias-id : i64 (ci.intern-generated-name "core")]
    [test-id : i64 (ci.intern-generated-name "uses-qualified-macro-alias")]
    [import-decl : ast.AstDecl
      (Import
        (ast.ast-decl-meta-runtime-with-aggregate-markers 0)
        (Spec
          (Module)
          "stdlib.core_macros"
          (Some module-id)
          (Some alias-id)
          (box (ast.ast-source-span 0 0 0 0))))]
    [span : ast.AstSourceSpan (ast.ast-source-span 9 1 9 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& import-decl)
        (&
          (ast.ast-decl-cons
            (&
              (ast.ast-decl-test-id
                test-id
                (ast.ast-node-push (Literal (Unit)))
                span))
            (& (ast.ast-decl-list-new)))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "alias.tl"
        (ast.ast-decl-root-path-cons "alias.tl" (ast.ast-decl-path-list-new)))]
    (match (tltest.tltest-build-file-harness
      (& "alias.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (match (ast.ast-decl-list-step (deref harness-decls-box))
              [(Cons first _)
                (and (= count 1) (tltest-import-alias-preserved? first))]
              [_ false])])]))
    unit
    (io.panic "test CLI inline harness dropped import alias")))

(test
  test-cli-inline-harness-keeps-runtime-string-helper-roots
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [dep-name : String "__tl_runtime_helper_dep"]
    [helper-name : String "substring"]
    [eq-dep-name : String "__tl_runtime_eq_dep"]
    [eq-name : String "eq"]
    [dep-id : i64 (ci.intern-generated-name (& dep-name))]
    [helper-id : i64 cbi.compiler-builtin-id-runtime-substring]
    [eq-dep-id : i64 (ci.intern-generated-name (& eq-dep-name))]
    [eq-id : i64 (tltest-eq-id)]
    [test-id : i64
      (ci.intern-generated-name "runtime-helper-not-called-by-test")]
    [dep-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        dep-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        (tltest.tltest-call-expr-id dep-id))]
    [eq-dep-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        eq-dep-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    [eq-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        eq-id
        (ast.ast-param-list-new)
        (Unit)
        (tltest.tltest-call-expr-id eq-dep-id))]
    [span : ast.AstSourceSpan (ast.ast-source-span 13 1 13 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& dep-decl)
        (&
          (ast.ast-decl-cons
            (& helper-decl)
            (&
              (ast.ast-decl-cons
                (& eq-dep-decl)
                (&
                  (ast.ast-decl-cons
                    (& eq-decl)
                    (&
                      (ast.ast-decl-cons
                        (&
                          (ast.ast-decl-test-id
                            test-id
                            (ast.ast-node-push (Literal (Unit)))
                            span))
                        (& (ast.ast-decl-list-new)))))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "stdlib/runtime.tl"
        (ast.ast-decl-root-path-cons
          "stdlib/runtime.tl"
          (ast.ast-decl-root-path-cons
            "stdlib/string.tl"
            (ast.ast-decl-root-path-cons
              "stdlib/string.tl"
              (ast.ast-decl-root-path-cons
                "driver.tl"
                (ast.ast-decl-path-list-new))))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (tltest-decl-list-has-name? harness-decls helper-name)
                (tltest-decl-list-has-name? harness-decls dep-name)
                (tltest-decl-list-has-name? harness-decls eq-name)
                (tltest-decl-list-has-name? harness-decls eq-dep-name)))])]))
    unit
    (io.panic "test CLI inline harness pruned runtime string helper root")))

(test
  test-cli-inline-harness-keeps-required-atomic-runtime-helper
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [unit-expr : i64 (ast.ast-node-push (Literal (Unit)))]
    [fetch-name : String "atomic-i64-fetch-add-ptr!"]
    [load-name : String "atomic-i64-load-ptr"]
    [wrapper-name : String "__tl_atomic_runtime_caller"]
    [fetch-id : i64 cbi.compiler-builtin-id-runtime-atomic-i64-fetch-add-ptr]
    [load-id : i64 cbi.compiler-builtin-id-runtime-atomic-i64-load-ptr]
    [wrapper-id : i64 (ci.intern-generated-name (& wrapper-name))]
    [fetch-source-id : i64 cbi.compiler-builtin-id-atomic-i64-fetch-add]
    [test-id : i64 (ci.intern-generated-name "keeps-atomic-runtime-helper")]
    [fetch-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        fetch-id
        (ast.ast-param-list-new)
        (Unit)
        unit-expr)]
    [load-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id load-id (ast.ast-param-list-new) (Unit) unit-expr)]
    [wrapper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        wrapper-id
        (ast.ast-param-list-new)
        (Unit)
        (tltest.tltest-call-expr-id fetch-source-id))]
    [span : ast.AstSourceSpan (ast.ast-source-span 20 1 20 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& fetch-decl)
        (&
          (ast.ast-decl-cons
            (& load-decl)
            (&
              (ast.ast-decl-cons
                (& wrapper-decl)
                (&
                  (ast.ast-decl-cons
                    (&
                      (ast.ast-decl-test-id
                        test-id
                        (tltest.tltest-call-expr-id wrapper-id)
                        span))
                    (& (ast.ast-decl-list-new)))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "stdlib/runtime.tl"
        (ast.ast-decl-root-path-cons
          "stdlib/runtime.tl"
          (ast.ast-decl-root-path-cons
            "driver.tl"
            (ast.ast-decl-root-path-cons
              "driver.tl"
              (ast.ast-decl-path-list-new)))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (tltest-decl-list-has-name? harness-decls fetch-name)
                (not (tltest-decl-list-has-name? harness-decls load-name))
                (tltest-decl-list-has-name? harness-decls wrapper-name)))])]))
    unit
    (io.panic "test CLI inline harness atomic runtime reachability mismatch")))

(define (tltest-generated-wrapper [item : (& str)] [decl : ast.AstDecl]) : ast.AstDecl
  (ast.ast-decl-comptime-decl-with-meta
    (Some
      "tltest-generated"
      (string.copy item)
      (ast.ast-expr-list-new)
      "tltest")
    decl))

(test
  test-cli-inline-harness-prunes-generated-wrappers
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [dep-name : String "__tl_generated_reachable_dep"]
    [live-name : String "__tl_generated_reachable_live"]
    [dead-name : String "__tl_generated_reachable_dead"]
    [dep-id : i64 (ci.intern-generated-name (& dep-name))]
    [live-id : i64 (ci.intern-generated-name (& live-name))]
    [dead-id : i64 (ci.intern-generated-name (& dead-name))]
    [test-id : i64 (ci.intern-generated-name "uses-generated-live")]
    [dep-decl : ast.AstDecl
      (tltest-generated-wrapper
        (& dep-name)
        (ast.ast-decl-def-fn-id
          dep-id
          (ast.ast-param-list-new)
          (Unit)
          (ast.ast-node-push (Literal (Unit)))))]
    [live-decl : ast.AstDecl
      (tltest-generated-wrapper
        (& live-name)
        (ast.ast-decl-def-fn-id
          live-id
          (ast.ast-param-list-new)
          (Unit)
          (tltest.tltest-call-expr-id dep-id)))]
    [dead-decl : ast.AstDecl
      (tltest-generated-wrapper
        (& dead-name)
        (ast.ast-decl-def-fn-id
          dead-id
          (ast.ast-param-list-new)
          (Unit)
          (ast.ast-node-push (Literal (Unit)))))]
    [span : ast.AstSourceSpan (ast.ast-source-span 23 1 23 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& dep-decl)
        (&
          (ast.ast-decl-cons
            (& live-decl)
            (&
              (ast.ast-decl-cons
                (& dead-decl)
                (&
                  (ast.ast-decl-cons
                    (&
                      (ast.ast-decl-test-id
                        test-id
                        (tltest.tltest-call-expr-id live-id)
                        span))
                    (& (ast.ast-decl-list-new)))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "driver.tl"
        (ast.ast-decl-root-path-cons
          "driver.tl"
          (ast.ast-decl-root-path-cons
            "driver.tl"
            (ast.ast-decl-root-path-cons
              "driver.tl"
              (ast.ast-decl-path-list-new)))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (tltest-decl-list-has-name? harness-decls live-name)
                (tltest-decl-list-has-name? harness-decls dep-name)
                (not (tltest-decl-list-has-name? harness-decls dead-name))))])]))
    unit
    (io.panic "test CLI inline harness generated reachability mismatch")))

(test
  test-cli-inline-harness-keeps-imported-generated-wrappers
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [dead-name : String "__tl_imported_generated_dead"]
    [ordinary-name : String "__tl_imported_ordinary_dead"]
    [dead-id : i64 (ci.intern-generated-name (& dead-name))]
    [ordinary-id : i64 (ci.intern-generated-name (& ordinary-name))]
    [test-id : i64 (ci.intern-generated-name "keeps-imported-generated")]
    [dead-decl : ast.AstDecl
      (tltest-generated-wrapper
        (& dead-name)
        (ast.ast-decl-def-fn-id
          dead-id
          (ast.ast-param-list-new)
          (Unit)
          (ast.ast-node-push (Literal (Unit)))))]
    [ordinary-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        ordinary-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    [span : ast.AstSourceSpan (ast.ast-source-span 29 1 29 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& dead-decl)
        (&
          (ast.ast-decl-cons
            (& ordinary-decl)
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-test-id
                    test-id
                    (ast.ast-node-push (Literal (Unit)))
                    span))
                (& (ast.ast-decl-list-new)))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "generated.tl"
        (ast.ast-decl-root-path-cons
          "generated.tl"
          (ast.ast-decl-root-path-cons "driver.tl" (ast.ast-decl-path-list-new))))]
    (match (tltest.tltest-build-file-harness
      (& "driver.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (tltest-decl-list-has-name? harness-decls dead-name)
                (not (tltest-decl-list-has-name? harness-decls ordinary-name))))])]))
    unit
    (io.panic "test CLI inline harness pruned imported generated wrapper")))

(test
  test-cli-inline-harness-keeps-macro-quasiquote-deps
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [helper-name : String "__tl_macro_generated_helper"]
    [macro-name : String "__tl_macro_generated_call"]
    [helper-id : i64 (ci.intern-generated-name (& helper-name))]
    [macro-id : i64 (ci.intern-generated-name (& macro-name))]
    [test-id : i64 (ci.intern-generated-name "uses-macro-generated-helper")]
    [helper-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        helper-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    [macro-decl : ast.AstDecl
      (ast.ast-decl-def-macro-id
        macro-id
        (ast.ast-macro-param-list-new)
        (Expr)
        (ast_tests.ast-expr-quasiquote (tltest.tltest-call-expr-id helper-id)))]
    [span : ast.AstSourceSpan (ast.ast-source-span 31 1 31 1)]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& helper-decl)
        (&
          (ast.ast-decl-cons
            (& macro-decl)
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-test-id
                    test-id
                    (tltest.tltest-call-expr-id macro-id)
                    span))
                (& (ast.ast-decl-list-new)))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-root-path-cons
        "macro-deps.tl"
        (ast.ast-decl-root-path-cons
          "macro-deps.tl"
          (ast.ast-decl-root-path-cons
            "macro-deps.tl"
            (ast.ast-decl-path-list-new))))]
    (match (tltest.tltest-build-file-harness
      (& "macro-deps.tl")
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation))
      false)
      [(Harness program _ count _)
        (match program
          [(Program harness-decls-box)
            (let
              [harness-decls : (& harness-decls-box ast.AstDeclList)
                (& harness-decls-box (deref harness-decls-box))]
              (and
                (= count 1)
                (string.eq (tltest-decl-name-at harness-decls 0) helper-name)
                (string.eq (tltest-decl-name-at harness-decls 1) macro-name)
                (string.eq (tltest-decl-name-at harness-decls 2) "")
                (string.eq
                  (tltest-decl-name-at harness-decls 3)
                  "__tl_inline_test_0")
                (string.eq (tltest-decl-name-at harness-decls 4) "")
                (string.eq (tltest-decl-name-at harness-decls 5) "")
                (string.eq (tltest-decl-name-at harness-decls 6) "main")))])]))
    unit
    (io.panic "test CLI inline harness dropped macro quasiquote dependency")))

(define (tltest-nested-module-macro-vector-typecheck-ok?
  [program : (& ast.AstProgram)]
  [harness-paths : (& ast.AstDeclPathList)]
  [roots : (& cli_svec.Vec)]
  [target : be_state.CompilerBackendTarget]) : bool
  (let
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec roots)]
    (match (compiler_typecheck_api.typecheck-compiler-program-with-paths-cache
      (tltest.tltest-program-with-print-runtime program target)
      (tltest.tltest-paths-with-print-runtime
        target
        (ast.clone-ast-decl-path-list harness-paths))
      (cli_svec.clone-vec roots)
      (tltest.tltest-cfgs target (& (tltest.tltest-invocation)))
      (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
        "typecheck-prefix-test-cli"
        legacy-roots
        (tltest.tltest-cfgs target (& (tltest.tltest-invocation)))))
      [(ResultCompilerTypecheck.Ok _) true]
      [(ResultCompilerTypecheck.Err diag)
        (io.print-error
          (driver.compiler-driver-render-source-diagnostic
            (cdiag.compiler-diagnostic-list-first (deref diag))))
        false])))

(define (tltest-function-base-defined?
  [funcs : (& funcs ir.CompilerIrFunctionSeq)]
  [base : String]) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (< index funcs.len) (not found))
      (match (owned_view.compiler-owned-element-view funcs.slots index)
        [(Function name _ _ _ _ _ _)
          (let
            [name-text : String (ir.compiler-ir-symbol-text name)]
            (if (string.contains (& name-text) (& base))
              (set! found true)
              unit))])
      (+= index 1))
    found))

(define (tltest-nested-module-macro-vector-lower-roots-ok?
  [source : String]
  [program : ast.AstProgram]
  [harness-paths : ast.AstDeclPathList]
  [roots : (& cli_svec.Vec)]
  [target : be_state.CompilerBackendTarget]) : bool
  (let
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec roots)]
    (match (lower.lower-compiler-program-with-decl-paths-mode-cache
      source
      (tltest.tltest-program-with-print-runtime (& program) target)
      (tltest.tltest-paths-with-print-runtime target harness-paths)
      (Scalar)
      (cli_svec.clone-vec roots)
      (tltest.tltest-cfgs target (& (tltest.tltest-invocation)))
      (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
        "typecheck-prefix-test-cli"
        legacy-roots
        (tltest.tltest-cfgs target (& (tltest.tltest-invocation)))))
      [(Ok lowered _ _lower-owner)
        (match lowered
          [(Program _ functions _ _authority)
            (and
              (tltest-function-base-defined? (& functions) "clone-vec")
              (not (tltest-function-base-defined? (& functions) "clone$Pair")))])]
      [(Err _) false])))

(define (tltest-nested-module-macro-vector-loaded-ok?
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : (& cli_svec.Vec)]
  [target : be_state.CompilerBackendTarget]) : bool
  (match (tltest.tltest-build-file-harness
    (& source)
    (& decls)
    (& paths)
    (& (tltest.tltest-invocation))
    false)
    [(Harness program harness-paths count _)
      (unless (= count 3) (return false))
      (unless
        (tltest-nested-module-macro-vector-typecheck-ok?
          (& program)
          (& harness-paths)
          roots
          target)
        (begin
          (io.print-error "nested module macro vector fixture failed typecheck")
          (return false)))
      (unless
        (tltest-nested-module-macro-vector-lower-roots-ok?
          source
          program
          harness-paths
          roots
          target)
        (begin
          (io.print-error
            "nested module macro vector fixture did not lower a direct Copy vector clone")
          (return false)))
      true]))

(define (tltest-nested-module-macro-vector-self-test?) : bool
  (match (build_run_core.source-tool-create-temp-dir
    "tltest-nested-module-macro-vector")
    [(Err _) false]
    [(Ok dir)
      (let
        [source : String
          (build_run_core.source-tool-fs-path-join dir "nested_vector.tl")]
        [roots : cli_svec.Vec (tltest-roots-for-self-test)]
        [target : be_state.CompilerBackendTarget (Linux)]
        (tltest-write-text
          source
          "(import stdlib.vector)
(import (vector.vector String) as cli_svec)

(defstruct Pair
  (value i64))

(define (eq-pair [left : (& left Pair)] [right : (& right Pair)]) : bool
  (= left.value right.value))

(defmacro (slice-user [T : type]) : Module
  (let
    [module-name : Expr
      (expr-var (string-append \"generated.native_slice_user.\" (type-key T)))]
    `(begin
      (module ,module-name)
      (import (vector.vector ,T) as vec)
      (define (score [first : ,T] [fallback : ,T]) : i64
        (let
          [items : vec.Vec (vec.new)]
        (begin
          (vec.push-ref! (&mut items) first)
          (let
            [has-one : bool
              (let
                [view : (& items (Slice ,T)) (vec.view (& items))]
                (= (array-length view) 1))]
            (if has-one
              (let
                [copied : vec.Vec (vec.clone-vec (& items))]
                (match (vec.pop-ref! (&mut copied))
                  [(vec.Pop.Ok _) 42]
                  [(vec.Pop.Empty) 0]))
              0))))))))

(import (slice-user i64) as user)
(import (slice-user Pair) as pair-user)

(test
  generated-module-body-uses-native-slice-i64
  (begin
    (user.score 7 0)
    unit))

(test
  generated-module-body-uses-native-slice-struct
  (begin
    (pair-user.score (Pair 7) (Pair 0))
    unit))

(cfg test
  (test
    generated-module-body-file-cfg-enabled
    unit))")
        (match (driver.compiler-driver-load-file-with-runtime
          (string.copy (& source))
          (cli_svec.clone-vec (& roots))
          (tltest.tltest-cfgs target (& (tltest.tltest-invocation))))
          [(Err _) false]
          [(Ok decls paths _ _)
            (tltest-nested-module-macro-vector-loaded-ok?
              source
              decls
              paths
              (& roots)
              target)]))]))

(test
  test-cli-inline-harness-nested-module-macro-vector-import
  (if (tltest-nested-module-macro-vector-self-test?)
    unit
    (io.panic "test CLI nested module macro vector import mismatch")))

;; #7920: harness pruning precedes macro expansion, so a declaration a macro
;; names through `comptime.expr-var` must survive it.
(define (tltest-expr-var-pruned-defines?
  [decls : (& ast.AstDeclList)]
  [name : (& str)]) : bool
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (match (ast.ast-decl-list-get
      decls
      index
      (ast.ast-decl-module-id cbi.compiler-builtin-id-fix-empty))
      [(DefFn _ decl-name _ _ _ _)
        (when (string.eq (ci.intern-str decl-name) name) (return true))]
      [_ unit]))
  false)

;; Prune a fixture whose `gen` macro builds `callee` and whose only test calls
;; the generated `probe`. `kept`, `helper` here or `lib-helper` in the sibling
;; `xlib` module IMPORT-LINE names, must survive and `unused` must not.
(define (tltest-expr-var-prune-ok?
  [label : String]
  [import-line : String]
  [callee : String]
  [kept : (& str)]) : bool
  (match (build_run_core.source-tool-create-temp-dir label)
    [(Err _) false]
    [(Ok dir)
      (let
        [source : String
          (build_run_core.source-tool-fs-path-join dir "expr_var.tl")]
        [roots : cli_svec.Vec (tltest-roots-for-self-test)]
        (tltest-write-text
          (build_run_core.source-tool-fs-path-join dir "xlib.tl")
          "(module xlib)
(define (lib-helper [x : i64]) : i64
  (+ x 1))
")
        (tltest-write-text
          source
          (str_cat.str-cat
            "(import stdlib.comptime)
(import stdlib.io)
"
            import-line
            "
(define (helper [x : i64]) : i64
  (+ x 1))
(define (unused [x : i64]) : i64
  x)
(defmacro (gen [name : Expr]) : Decls
  (let
    [callee : Expr "
            callee
            "]
    `(begin
      (define (,name [x : i64]) : i64
        (,callee x)))))
(gen probe)
(test probe-works
  (if (= (probe 41) 42) unit (io.panic \"mismatch\")))
"))
        (match (driver.compiler-driver-load-file-with-runtime
          (string.copy (& source))
          (cli_svec.clone-vec (& roots))
          (tltest.tltest-cfgs (Linux) (& (tltest.tltest-invocation))))
          [(Err _) false]
          [(Ok decls paths _ _)
            (match (tltest.tltest-collect-file
              (& source)
              (& decls)
              (& paths)
              (& (tltest.tltest-invocation)))
              [(Collect runtime-decls runtime-paths tests)
                (match (tltest.tltest-prune-runtime-decls
                  (tltest.tltest-active-structural-session)
                  (& source)
                  runtime-decls
                  runtime-paths
                  (& tests))
                  [(Decls pruned _)
                    (and
                      (tltest-expr-var-pruned-defines? (& pruned) kept)
                      (not
                        (tltest-expr-var-pruned-defines? (& pruned) "unused")))])])]))]))

;; A literal name is marked like a reference: `helper` is reached only through
;; it, and nothing else is kept.
(test
  test-cli-inline-harness-expr-var-literal-head
  (if (tltest-expr-var-prune-ok?
    "tltest-expr-var-literal"
    ""
    "(comptime.expr-var \"helper\")"
    "helper")
    unit
    (io.panic "a literal expr-var name was pruned from the test harness")))

;; Runtime declarations use the bare leaf: a module-qualified or import-alias
;; literal marks it too.
(test
  test-cli-inline-harness-expr-var-qualified-literal
  (if (and
    (tltest-expr-var-prune-ok?
      "tltest-expr-var-qualified"
      "(import xlib)"
      "(comptime.expr-var \"xlib.lib-helper\")"
      "lib-helper")
    (tltest-expr-var-prune-ok?
      "tltest-expr-var-alias"
      "(import xlib as x)"
      "(comptime.expr-var \"x.lib-helper\")"
      "lib-helper"))
    unit
    (io.panic "a qualified expr-var name was pruned from the test harness")))

(define (tltest-nested-generated-result-helper-loaded-ok?
  [source : String]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [roots : (& cli_svec.Vec)]
  [target : be_state.CompilerBackendTarget]) : bool
  (match (tltest.tltest-build-file-harness
    (& source)
    (& decls)
    (& paths)
    (& (tltest.tltest-invocation))
    false)
    [(Harness program harness-paths count _)
      (unless (= count 1) (return false))
      (tltest-nested-module-macro-vector-typecheck-ok?
        program
        harness-paths
        roots
        target)]))

(define (tltest-nested-generated-result-helper-self-test?) : bool
  (match (build_run_core.source-tool-create-temp-dir
    "tltest-nested-generated-result-helper")
    [(Err _) false]
    [(Ok dir)
      (let
        [source : String
          (build_run_core.source-tool-fs-path-join dir "nested_result.tl")]
        [roots : cli_svec.Vec (tltest-roots-for-self-test)]
        [target : be_state.CompilerBackendTarget (Linux)]
        (tltest-write-text
          source
          "(module test.nested_result_user)

(import stdlib.comptime)
(import stdlib.result)
(import stdlib.test)

(cfg
  test
  (defmacro (result-user [T : type] [E : type]) : Module
    (let
      [module-name : comptime.Expr
        (comptime.expr-var \"generated.result_user\")]
      `(begin
        (module ,module-name)
        (import stdlib.result)
        (import (result.result ,T ,E) as local_result)
        (define (value-or [value : local_result.Result] [fallback : ,T]) : ,T
          (local_result.value-or value fallback))))))

(cfg test (import (result.result i64 String) as result_i64_string))
(cfg test (import (result-user i64 String) as user))

(cfg
  test
  (test
    nested-generated-result-helper-value-or
    (test.assert-i64-eq
      (user.value-or (result_i64_string.ok 21) 0)
      21
      \"nested generated result helper should stay rooted\")))")
        (match (driver.compiler-driver-load-file-with-runtime
          (string.copy (& source))
          (cli_svec.clone-vec (& roots))
          (tltest.tltest-cfgs target (& (tltest.tltest-invocation))))
          [(Err _) false]
          [(Ok decls paths _ _)
            (tltest-nested-generated-result-helper-loaded-ok?
              source
              decls
              paths
              (& roots)
              target)]))]))

(test
  test-cli-inline-harness-nested-generated-result-helper
  (if (tltest-nested-generated-result-helper-self-test?)
    unit
    (io.panic "test CLI nested generated result helper import mismatch")))

(test
  test-cli-enables-test-cfg
  (cfg test unit (io.panic "test CLI did not enable test cfg")))

(define (tltest-roots-for-self-test) : cli_svec.Vec
  (let
    [roots : cli_svec.Vec (cli_svec.new)]
    (cli_svec.push-ref! (&mut roots) "stdlib")
    (cli_svec.push-ref! (&mut roots) "src")
    roots))

(test
  test-cli-package-loader-enables-test-cfg
  (unless
    (match (build_run_core.source-tool-create-temp-dir "tltest-package-cfg")
      [(Err _) false]
      [(Ok dir)
        (let
          [source : String
            (build_run_core.source-tool-fs-path-join dir "cfg_inline.tl")]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          (tltest-write-text
            source
            "(cfg test (test package-cfg-inline unit))\n")
          (let
            [legacy-roots : cli_svec.Vec (cli_svec.clone-vec (& roots))]
            (match (driver.compiler-driver-load-package-file-with-runtime-owned-cfg
              (string.copy (& source))
              (cli_svec.clone-vec (& roots))
              "."
              "tltest"
              (compiler_load.compiler-pkg-deps-empty)
              true
              (tltest.tltest-cfgs (Linux) (& (tltest.tltest-invocation))))
              [(Err _) false]
              [(Ok decls paths _ _)
                (let
                  [owned-source : String
                    (compiler_load.compiler-load-package-owned-path
                      "tltest"
                      "."
                      (& legacy-roots)
                      source)]
                  (match (tltest.tltest-build-file-harness
                    (& owned-source)
                    (& decls)
                    (& paths)
                    (& (tltest.tltest-invocation))
                    false)
                    [(Harness _ _ count _) (= count 1)]))])))])
    (io.panic "test CLI package loader did not enable test cfg")))

(test
  test-cli-stdlib-io-import-lowers-bytes-surface
  (unless
    (match (build_run_core.source-tool-create-temp-dir "tltest-stdlib-io-lower")
      [(Err _) false]
      [(Ok dir)
        (let
          [source : String
            (build_run_core.source-tool-fs-path-join dir "io_run.tl")]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          [target : be_state.CompilerBackendTarget (Linux)]
          (tltest.tltest-inline-reset-load-state!)
          (tltest-write-text
            source
            "(import stdlib.io)
(import stdlib.byte_buf)

(define (main) : i64
  (begin
    (let
      [text : String \"ok\"]
      (io.stdout-write (byte_buf.str-as-bytes (& text))))
    0))
")
          (match (driver.compiler-driver-load-file-with-runtime
            (string.copy (& source))
            (cli_svec.clone-vec (& roots))
            (tltest.tltest-cfgs target (& (tltest.tltest-invocation))))
            [(Err diag)
              (io.print-error
                (driver.compiler-driver-render-source-diagnostic (deref diag)))
              false]
            [(Ok decls paths _ _)
              (match (lower.lower-compiler-program-with-decl-paths-mode-cache
                (string.copy (& source))
                (ast.ast-program decls)
                paths
                (Scalar)
                (cli_svec.clone-vec (& roots))
                (tltest.tltest-cfgs target (& (tltest.tltest-invocation)))
                (tltest-typecheck-cache-scope (& roots) target))
                [(Ok _ _ owner)
                  (lower.compiler-lower-arena-state-release!
                    (lower.compiler-lower-state-arenas owner))
                  true]
                [(Err diag)
                  (io.print-error
                    (driver.compiler-driver-render-source-diagnostic
                      (tltest.tltest-diagnostic-with-source-fallback
                        source
                        (deref diag))))
                  false])]))])
    (io.panic "stdlib/io imported stdout-write failed to lower string helper")))

(define (tltest-typecheck-cache-scope
  [roots : (& cli_svec.Vec)]
  [backend-target : be_state.CompilerBackendTarget]) : String
  (let
    [legacy-roots : cli_svec.Vec (cli_svec.clone-vec roots)]
    (compiler_typecheck_api.compiler-typecheck-prefix-cache-scope
      "typecheck-prefix-test-cli"
      legacy-roots
      (tltest.tltest-cfgs backend-target (& (tltest.tltest-invocation))))))

(define (tltest-run-executable-error-message-self-test?) : bool
  (let
    [bin-path : String "target/typelisp-missing-test-executable-2619.exe"]
    [temp-dir : String "target/typelisp-test-2619"]
    [message : String
      (tltest.tltest-run-executable-error-message
        bin-path
        temp-dir
        (ProcessSpawnFailed "process: spawn failed"))]
    [missing-detail : String "test executable is missing after link"]
    [preserve-detail : String
      "preserving test artifacts in 'target/typelisp-test-2619'"]
    (and
      (string.contains (& message) (& missing-detail))
      (string.contains (& message) (& preserve-detail)))))

(test
  test-cli-spawn-error-preserves-artifacts
  (unless
    (tltest-run-executable-error-message-self-test?)
    (io.panic "test CLI spawn error diagnostic did not preserve artifacts")))

(define (tltest-stdlib-env-fixture-self-test?) : bool
  (and
    (tltest.tltest-stdlib-env-fixture-source? "stdlib/env.tl")
    (tltest.tltest-stdlib-env-fixture-source? "stdlib\\env.tl")
    (tltest.tltest-stdlib-env-fixture-source? "stdlib/tests/env_api.tl")
    (tltest.tltest-stdlib-env-fixture-source? "stdlib\\tests\\env_api.tl")
    (not (tltest.tltest-stdlib-env-fixture-source? "stdlib/process.tl"))
    (string.eq
      (tltest.tltest-stdlib-env-fixture-path (Windows))
      "one;two;three")
    (string.eq (tltest.tltest-stdlib-env-fixture-path (Linux)) "one:two:three")))

(test
  test-cli-stdlib-env-fixture-is-target-aware
  (unless
    (tltest-stdlib-env-fixture-self-test?)
    (io.panic "test CLI stdlib/env fixture routing mismatch")))

;: The stdlib path a CWD-relative or absolute PATH names under ROOT.
(define (tltest-entry-identity-owned-path
  [cwd : (& str)]
  [path : String]
  [root : String]) : String
  (let
    [roots : cli_svec.Vec (cli_svec.new)]
    (cli_svec.push-ref! (&mut roots) root)
    (compiler_load.compiler-load-stdlib-owned-path-at cwd path (& roots))))

;: Every spelling of one entry under one root names the same module (#9233).
(define (tltest-entry-identity-self-test?) : bool
  (and
    (string.eq
      (tltest-entry-identity-owned-path
        "/w"
        "/w/lib/stdlib/qmac.tl"
        "lib/stdlib")
      "stdlib/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path
        "/w"
        "lib/./stdlib/qmac.tl"
        "/w/lib/stdlib/")
      "stdlib/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path
        "/w/lib/stdlib"
        "qmac.tl"
        "/w/lib/stdlib")
      "stdlib/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path
        "/w/other"
        "../lib/stdlib/nested/qmac.tl"
        "../lib/stdlib")
      "stdlib/nested/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path
        "C:\\w"
        "C:\\w\\lib\\stdlib\\qmac.tl"
        "lib\\stdlib")
      "stdlib/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path
        "C:/w"
        "lib\\stdlib\\qmac.tl"
        "C:\\w\\lib\\stdlib")
      "stdlib/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path "" "stdlib/math.tl" "stdlib")
      "stdlib/math.tl")
    (string.eq
      (tltest-entry-identity-owned-path "/w/stdlib" "stdlib/x.tl" ".")
      "stdlib/x.tl")
    (string.eq
      (tltest-entry-identity-owned-path
        "/w"
        "/w/lib/stdlibx/qmac.tl"
        "/w/lib/stdlib")
      "/w/lib/stdlibx/qmac.tl")
    (string.eq
      (tltest-entry-identity-owned-path "/w" "/w/lib/mystd/qmac.tl" "lib/mystd")
      "/w/lib/mystd/qmac.tl")
    (string.eq
      (compiler_load.compiler-load-canonical-module-id-from-path
        (&
          (tltest-entry-identity-owned-path
            "/w/other"
            "/w/lib/stdlib/qmac.tl"
            "../lib/stdlib")))
      "stdlib.qmac")))

(test
  test-cli-entry-identity-is-spelling-independent
  (unless
    (tltest-entry-identity-self-test?)
    (io.panic "test CLI entry module identity depends on the entry spelling")))

(define (tltest-package-integration-filter-self-test?) : bool
  (let
    [tests-prefix : String (tltest.tltest-package-tests-prefix "repo")]
    [integration-source : String
      (compiler_load.compiler-load-normalize-path
        "repo/tests/integration/hello.tl")]
    (and
      (tltest.tltest-package-reserved-fixture-source?
        (string.copy (& integration-source))
        (& tests-prefix)
        true)
      (not
        (tltest.tltest-package-reserved-fixture-source?
          integration-source
          (& tests-prefix)
          false))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/format_golden/char_literal.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/golden/tl_emit_program.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/inline/auto_discovery.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/no-libc/probe.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/public-tools/fixture.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/safety/array_bounds_trap.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/spmd/masked_if_i64.tl"
          (& tests-prefix)))
      (not
        (tltest.tltest-package-integration-source?
          "repo/tests/tlci/corpus_emit.tl"
          (& tests-prefix)))
      (tltest.tltest-package-integration-source?
        "repo/tests/integration/hello.tl"
        (& tests-prefix))
      (tltest.tltest-package-integration-source?
        "repo/tests/basic.tl"
        (& tests-prefix))
      (tltest.tltest-package-integration-source?
        "repo/tests/nested/more.tl"
        (& tests-prefix))
      (tltest.tltest-package-integration-source?
        "repo/tests/safety_extra/example.tl"
        (& tests-prefix))
      (tltest.tltest-package-integration-source?
        "repo/tests/tlci_extra/example.tl"
        tests-prefix))))

(test
  test-cli-package-integration-skips-reserved-fixtures
  (if (tltest-package-integration-filter-self-test?)
    unit
    (io.panic "test CLI package integration filter mismatch")))

(define (tltest-maybe-string-some? [value : tltest.TestMaybeString]) : bool
  (match value
    [(Some _) true]
    [(No) false]))

(test
  test-cli-backend-mode-host-isa-policy
  (unless
    (and
      (not
        (tltest-maybe-string-some?
          (tltest.tltest-host-isa-refusal (Scalar) false false)))
      (tltest-maybe-string-some?
        (tltest.tltest-host-isa-refusal (Avx2) false true))
      (not
        (tltest-maybe-string-some?
          (tltest.tltest-host-isa-refusal (Avx2) true false)))
      (tltest-maybe-string-some?
        (tltest.tltest-host-isa-refusal (Avx512) true false))
      (not
        (tltest-maybe-string-some?
          (tltest.tltest-host-isa-refusal (Avx512) true true))))
    (io.panic "test CLI host-ISA refusal policy mismatch"))
  (unless
    (and
      (tltest.tltest-backend-mode-executes? (Avx512) Run false)
      (not (tltest.tltest-backend-mode-executes? (Avx512) Check false))
      (not (tltest.tltest-backend-mode-executes? (Avx512) Run true))
      (not (tltest.tltest-backend-mode-executes? (Scalar) Run false)))
    (io.panic "test CLI backend-mode execution policy mismatch")))

(define (tltest-lower-mode-tag [mode : lower.CompilerLowerMode]) : i64
  (match mode
    [(Scalar) 0]
    [(LinuxAvx2) 1]
    [(WindowsAvx2) 2]
    [(LinuxAvx512) 3]
    [(WindowsAvx512) 4]
    [(LinuxScalar) 5]
    [(WindowsScalar) 6]
    [_ -1]))

(test
  test-cli-backend-mode-selects-paired-lower-mode
  (unless
    (and
      (=
        (tltest-lower-mode-tag
          (tltest.tltest-harness-lower-mode (Linux) (Scalar)))
        5)
      (=
        (tltest-lower-mode-tag
          (tltest.tltest-harness-lower-mode (Windows) (Scalar)))
        6)
      (=
        (tltest-lower-mode-tag
          (tltest.tltest-harness-lower-mode (Linux) (Avx2)))
        1)
      (=
        (tltest-lower-mode-tag
          (tltest.tltest-harness-lower-mode (Windows) (Avx2)))
        2)
      (=
        (tltest-lower-mode-tag
          (tltest.tltest-harness-lower-mode (Linux) (Avx512)))
        3)
      (=
        (tltest-lower-mode-tag
          (tltest.tltest-harness-lower-mode (Windows) (Avx512)))
        4))
    (io.panic "test CLI backend mode did not select its paired lower mode")))

;; #8813: a named module of the implicit prelude gets its own stdlib root unless
;; a configured root already resolves it; other sources keep their roots.
(test
  test-cli-prelude-source-roots-name-the-source-root
  (let
    [configured-in : cli_svec.Vec (cli_svec.new)]
    [_ : unit (cli_svec.push-ref! (&mut configured-in) "stdlib")]
    [own : cli_svec.Vec
      (tltest.tltest-source-roots "stdlib/core_macros.tl" (cli_svec.new))]
    [dotted : cli_svec.Vec
      (tltest.tltest-source-roots "./stdlib/runtime.tl" (cli_svec.new))]
    [configured : cli_svec.Vec
      (tltest.tltest-source-roots "stdlib/core_macros.tl" configured-in)]
    [ordinary : cli_svec.Vec
      (tltest.tltest-source-roots "stdlib/math.tl" (cli_svec.new))]
    (unless
      (and
        (= (cli_svec.len (& own)) 1)
        (string.eq (cli_svec.get (& own) 0 "") "stdlib/")
        (= (cli_svec.len (& dotted)) 1)
        (string.eq (cli_svec.get (& dotted) 0 "") "stdlib/")
        (= (cli_svec.len (& configured)) 1)
        (string.eq (cli_svec.get (& configured) 0 "") "stdlib")
        (= (cli_svec.len (& ordinary)) 0))
      (io.panic "test CLI prelude source roots mismatch"))))

(define (tltest-paths-all-implicit-prelude?
  [paths : (& paths ast.AstDeclPathList)]) : bool
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) true]
    [(Cons path rest)
      (and
        (compiler_load.compiler-load-implicit-prelude-module-path? path)
        (tltest-paths-all-implicit-prelude? rest))]))

(define (tltest-paths-contain?
  [paths : (& paths ast.AstDeclPathList)]
  [want : (& want str)]) : bool
  (match (ast.ast-decl-path-list-step paths)
    [(Nil) false]
    [(Cons path rest)
      (or (string.eq path want) (tltest-paths-contain? rest want))]))

;; The implicit prelude module set is written out beside the prelude paths.
;; Keep it equal to what a test-configured prelude load actually reads, so a
;; new prelude import cannot silently lose its inline tests again (#8813).
(test
  test-cli-implicit-prelude-module-set-matches-prelude-load
  (let
    [roots : cli_svec.Vec (cli_svec.new)]
    [_ : unit (cli_svec.push-ref! (&mut roots) "stdlib")]
    [cfgs : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-enable (cfg_core.compiler-cfg-empty) "test")]
    (match (driver.compiler-driver-load-runtime-prelude-cold-and-profile-state
      roots
      cfgs
      (profile_state.compiler-profile-state-new))
      [(Ok _ paths _ _)
        (unless
          (and
            (tltest-paths-all-implicit-prelude? (& paths))
            (tltest-paths-contain? (& paths) "stdlib/runtime.tl")
            (tltest-paths-contain? (& paths) "stdlib/core_macros.tl")
            (tltest-paths-contain? (& paths) "stdlib/clone.tl")
            (tltest-paths-contain? (& paths) "stdlib/comptime.tl"))
          (io.panic
            "test CLI implicit prelude module set drifted from the prelude load"))]
      [(Err _) (io.panic "test CLI implicit prelude load failed")])))

(test
  test-cli-diagnostic-source-excludes-module-markers
  (if (let
    [owner : i64 (ci.intern "marker-owner")]
    [physical : i64 (ci.intern "physical/source.tl")]
    [display : i64 (ci.intern "display/source.tl")]
    [decls : ast.AstDeclList (ast.ast-decl-list-with-capacity 2)]
    [paths : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity 2)]
    (ast.ast-decl-list-push
      (&mut decls)
      (ast.ast-decl-def-fn-id
        owner
        (ast.ast-param-list-new)
        (Bool)
        (ast.ast-node-push (Literal (Bool true)))))
    (ast.ast-decl-list-push (&mut decls) (ast.ast-decl-module-id owner))
    (ast.ast-decl-path-list-push-with-owner-and-provenance-id
      (&mut paths)
      "display/source.tl"
      owner
      physical)
    (ast.ast-decl-path-list-push-with-owner-id
      (&mut paths)
      "display/source.tl"
      owner)
    (let
      [snapshot : tltest.TlTestDiagnosticSource
        (tltest.tltest-diagnostic-source "entry.tl" (& decls) (& paths))]
      [marker-decls : ast.AstDeclList (ast.ast-decl-list-with-capacity 1)]
      [marker-paths : ast.AstDeclPathList
        (ast.ast-decl-path-list-with-capacity 1)]
      (ast.ast-decl-list-push
        (&mut marker-decls)
        (ast.ast-decl-module-id owner))
      (ast.ast-decl-path-list-push-with-owner-id
        (&mut marker-paths)
        "display/source.tl"
        owner)
      (let
        [marker-only : tltest.TlTestDiagnosticSource
          (tltest.tltest-diagnostic-source
            "entry.tl"
            (& marker-decls)
            (& marker-paths))]
        (and
          (=
            (sym_i64_env.sym-i64-lookup-id-or (& snapshot.paths) display -1)
            physical)
          (=
            (sym_i64_env.sym-i64-lookup-id-or (& marker-only.paths) display -1)
            -1)))))
    unit
    (io.panic "test: diagnostic source marker exclusion mismatch")))

;; Owner and physical provenance are independent lanes. A module owner id, a
;; package-owned display path and the physical source path must all stay
;; distinct through collection, reachability pruning and harness generation.
(test
  test-cli-inline-provenance-lanes-survive-collect-prune-and-harness
  (if (let
    [_builtin-init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [display : String "pkg/provenance_display.tl"]
    [imported-display : String "pkg/provenance_imported.tl"]
    [display-id : i64 (ci.intern (string.copy (& display)))]
    [owner-id : i64 (ci.intern "provenance-owner-module")]
    [provenance-id : i64 (ci.intern "physical/provenance_source.tl")]
    [imported-provenance-id : i64 (ci.intern "physical/provenance_imported.tl")]
    [harness-provenance-id : i64
      (tltest.tltest-generated-harness-provenance-id)]
    [runtime-provenance-id : i64
      (ci.intern-generated-canonical-name "<generated test runtime>")]
    [empty-id : i64 cbi.compiler-builtin-id-fix-empty]
    [span : ast.AstSourceSpan (ast.ast-source-span 3 1 3 1)]
    [helper-id : i64 (ci.intern-generated-name "__tl_provenance_helper")]
    [decls : ast.AstDeclList
      (ast.ast-decl-cons
        (& (ast.ast-decl-module-id owner-id))
        (&
          (ast.ast-decl-cons
            (&
              (Import
                (ast.ast-decl-meta-runtime-with-aggregate-markers 0)
                (Spec
                  (Module)
                  (string.copy (& imported-display))
                  (Some owner-id)
                  (Some owner-id)
                  (box span))))
            (&
              (ast.ast-decl-cons
                (&
                  (ast.ast-decl-def-fn-id
                    helper-id
                    (ast.ast-param-list-new)
                    (Unit)
                    (ast.ast-node-push (Literal (Unit)))))
                (&
                  (ast.ast-decl-cons
                    (&
                      (ast.ast-decl-test-id
                        (ci.intern "provenance-lane-case")
                        (tltest.tltest-call-expr-id helper-id)
                        span))
                    (& (ast.ast-decl-list-new)))))))))]
    [paths : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-and-provenance-id
        (string.copy (& display))
        owner-id
        provenance-id
        (ast.ast-decl-path-cons-with-owner-and-provenance-id
          imported-display
          owner-id
          imported-provenance-id
          (ast.ast-decl-path-cons-with-owner-and-provenance-id
            (string.copy (& display))
            owner-id
            provenance-id
            (ast.ast-decl-path-cons-with-owner-and-provenance-id
              (string.copy (& display))
              owner-id
              provenance-id
              (ast.ast-decl-path-list-new)))))]
    (match (tltest.tltest-collect-file
      (& display)
      (& decls)
      (& paths)
      (& (tltest.tltest-invocation)))
      [(Collect runtime-decls runtime-paths tests)
        (and
          (not (= display-id owner-id))
          (not (= display-id provenance-id))
          (not (= owner-id provenance-id))
          (= (array-length tests) 1)
          (tltest-path-lanes-eq? (& runtime-paths) 0 owner-id provenance-id)
          (tltest-path-lanes-eq?
            (& runtime-paths)
            1
            owner-id
            imported-provenance-id)
          (tltest-path-lanes-eq? (& runtime-paths) 2 owner-id provenance-id)
          (match (tltest.tltest-prune-runtime-decls
            (tltest.tltest-active-structural-session)
            (& display)
            runtime-decls
            runtime-paths
            (& tests))
            [(Decls pruned-decls pruned-paths)
              (and
                (= (ast.ast-decl-list-len (& pruned-decls)) 3)
                (tltest-path-lanes-eq?
                  (& pruned-paths)
                  0
                  owner-id
                  provenance-id)
                (tltest-path-lanes-eq?
                  (& pruned-paths)
                  1
                  owner-id
                  imported-provenance-id)
                (tltest-path-lanes-eq?
                  (& pruned-paths)
                  2
                  owner-id
                  provenance-id)
                (let
                  [generated : ast.AstDeclPathList
                    (tltest.tltest-generated-test-paths
                      (string.copy (& display))
                      tests)]
                  [full : ast.AstDeclPathList
                    (tltest.tltest-paths-with-print-runtime
                      (Linux)
                      (compiler_load.compiler-load-decl-path-list-append
                        (& pruned-paths)
                        (& generated)))]
                  (and
                    (tltest-path-lanes-eq?
                      (& full)
                      0
                      runtime-provenance-id
                      harness-provenance-id)
                    (tltest-path-lanes-eq?
                      (& full)
                      1
                      runtime-provenance-id
                      harness-provenance-id)
                    (tltest-path-lanes-eq? (& full) 2 owner-id provenance-id)
                    (tltest-path-lanes-eq?
                      (& full)
                      3
                      owner-id
                      imported-provenance-id)
                    (tltest-path-lanes-eq? (& full) 4 owner-id provenance-id)
                    (tltest-path-lanes-eq? (& full) 5 owner-id provenance-id)
                    (tltest-path-lanes-eq? (& full) 6 owner-id provenance-id)
                    (tltest-path-lanes-eq?
                      (& full)
                      7
                      empty-id
                      harness-provenance-id)
                    (tltest-path-lanes-eq?
                      (& full)
                      8
                      empty-id
                      harness-provenance-id)
                    (tltest-path-lanes-eq?
                      (& full)
                      9
                      empty-id
                      harness-provenance-id)
                    (string.eq (tltest-path-at (& full) 5) display))))]))]))
    unit
    (io.panic "test CLI inline provenance lane mismatch")))

(test
  test-cli-combined-config-and-naming
  (let
    [used : tltest_name_map.Map (tltest_name_map.with-capacity 8)]
    [roots : cli_svec.Vec (tltest-roots-for-self-test)]
    [rel-roots : cli_svec.Vec (cli_svec.new)]
    [_r0 : unit (cli_svec.push-ref! (&mut rel-roots) "stdlib")]
    [_r1 : unit (cli_svec.push-ref! (&mut rel-roots) "src")]
    [mod-std : String
      (tltest.tltest-combined-canonical-module-name
        "stdlib/tests/env_api.tl"
        "/repo"
        (& roots)
        0
        (&mut used))]
    [mod-src : String
      (tltest.tltest-combined-canonical-module-name
        "src/tests/foo_smoke.tl"
        "/repo"
        (& roots)
        1
        (&mut used))]
    [mod-inline : String
      (tltest.tltest-combined-canonical-module-name
        "tests/inline/foo.tl"
        "/repo"
        (& rel-roots)
        2
        (&mut used))]
    [mod-src-foo : String
      (tltest.tltest-combined-canonical-module-name
        "src/foo.tl"
        "/repo"
        (& rel-roots)
        3
        (&mut used))]
    [mod-src-foo-dup : String
      (tltest.tltest-combined-canonical-module-name
        "src/tests/foo.tl"
        "/repo"
        (& rel-roots)
        4
        (&mut used))]
    [mod-abs-bar : String
      (tltest.tltest-combined-canonical-module-name
        "/repo/src/bar.tl"
        "/repo"
        (& rel-roots)
        5
        (&mut used))]
    [abs-paths : cli_svec.Vec (cli_svec.new)]
    [_p0 : unit (cli_svec.push-ref! (&mut abs-paths) "/repo/src/bar.tl")]
    [tmap : tltest_name_map.Map
      (tltest.tltest-combined-target-map (& abs-paths) "/repo" (& rel-roots))]
    (unless
      (and
        (not
          (tltest-maybe-string-some?
            (tltest.tltest-combined-config-error false false false Run)))
        (not
          (tltest-maybe-string-some?
            (tltest.tltest-combined-config-error true true false Run)))
        (tltest-maybe-string-some?
          (tltest.tltest-combined-config-error true false false Run))
        (tltest-maybe-string-some?
          (tltest.tltest-combined-config-error true true true Run))
        (tltest-maybe-string-some?
          (tltest.tltest-combined-config-error true true false Check))
        (string.eq (& mod-std) "stdlib.tests.env_api")
        (string.eq (& mod-src) "foo_smoke")
        (string.eq (& mod-inline) "__tl_combined_file_mod_2")
        (string.eq (& mod-src-foo) "foo")
        (string.eq (& mod-src-foo-dup) "__tl_combined_file_mod_4")
        (string.eq (& mod-abs-bar) "bar")
        (=
          (tltest.tltest-combined-path-file-index (& tmap) "/repo" "src/bar.tl")
          0)
        (=
          (tltest.tltest-combined-path-file-index
            (& tmap)
            "/repo"
            "/repo/src/bar.tl")
          0)
        (string.eq (tltest.tltest-combined-failure-label 1) "load failed")
        (string.eq
          (tltest.tltest-combined-failure-label 2)
          "typecheck/lower failed")
        (string.eq
          (tltest.tltest-combined-failure-label 3)
          "assemble/link failed"))
      (io.panic "test: --combined config/naming self-test mismatch"))))

(define (tltest-combined-host-target) : be_state.CompilerBackendTarget
  (cfg windows (Windows) (Linux)))

(define (tltest-combined-compile-fixture
  [paths : (& cli_svec.Vec)]
  [roots : (& cli_svec.Vec)]
  [files : (& build_run_core.SourceToolTempFiles)]
  [counts : (&mut (__tl_dyn-array i64))]
  [target : be_state.CompilerBackendTarget]) : i64
  (let
    [length : i64 (cli_svec.len paths)]
    [cases : (__tl_dyn-array (__tl_dyn-array tltest.InlineTest))
      (__tl_make-array (__tl_dyn-array tltest.InlineTest) length)]
    [status : i64
      (tltest.tltest-combined-compile-in-entry
        paths
        roots
        files
        (&mut cases)
        0
        (Scalar)
        target
        (& (tltest.tltest-invocation)))]
    (when
      (= status 0)
      (let
        [index : i64 0]
        (while (< index length)
          (set! (array-ref counts index) (array-length (array-ref cases index)))
          (+= index 1))))
    status))

(define (tltest-combined-run-index
  [target : be_state.CompilerBackendTarget]
  [bin-path : (& str)]
  [index : i64]
  [want-status : i64]
  [want-message : (& str)]) : bool
  (let
    [command : process.ProcessCommand
      (build_run_core.source-tool-command-for-target
        target
        (process.command (string.copy bin-path) (process.args-empty)))]
    (match (tltest.tltest-run-harness-child command index 0 0 false 60000)
      [(Exited output completion)
        (and
          (= output.status want-status)
          (match completion
            [(Complete message exceeded?)
              (and
                (< want-status 2)
                (not exceeded?)
                (if (= want-status 0)
                  (string.eq (& message) "")
                  (string.contains (& message) want-message)))]
            [(Missing) (= want-status 2)]
            [_ false]))]
      [_ false])))

(test
  test-cli-combined-dispatch-and-process-isolation
  (unless
    (match (build_run_core.source-tool-create-temp-dir "tltest-combined-iso")
      [(Err _) false]
      [(Ok dir)
        (let
          [file-a : String
            (build_run_core.source-tool-fs-path-join (& dir) "iso_a.tl")]
          [file-b : String
            (build_run_core.source-tool-fs-path-join (& dir) "iso_b.tl")]
          [paths : cli_svec.Vec (cli_svec.new)]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          [target : be_state.CompilerBackendTarget
            (tltest-combined-host-target)]
          [files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "combined_iso.tl"
              target)]
          [file-counts : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          (tltest-write-text
            (& file-a)
            "(import stdlib.test)\n(define shared-counter : i64 0)\n(define (local-value) : i64 11)\n(test iso-a\n  (test.assert-i64-eq shared-counter 0 \"a initial\")\n  (set! shared-counter 99)\n  (test.assert-i64-eq shared-counter 99 \"a mutated\")\n  (test.assert-i64-eq (local-value) 11 \"a helper\"))\n")
          (tltest-write-text
            (& file-b)
            "(import stdlib.test)\n(define shared-counter : i64 0)\n(define (local-value) : i64 22)\n(test iso-b\n  (test.assert-i64-eq shared-counter 0 \"b initial\")\n  (set! shared-counter 77)\n  (test.assert-i64-eq shared-counter 77 \"b mutated\")\n  (test.assert-i64-eq (local-value) 22 \"b helper\"))\n")
          (cli_svec.push-ref! (&mut paths) file-a)
          (cli_svec.push-ref! (&mut paths) file-b)
          (driver.compiler-driver-reset-file-state!)
          (let
            [entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
            [entry-result : i64
              (in-arena
                entry.owner
                (tltest-combined-compile-fixture
                  (& paths)
                  (& roots)
                  (& files)
                  (&mut file-counts)
                  target))]
            [compile-status : i64
              (tltest.tltest-entry-finish entry entry-result)]
            [ok : bool
              (and
                (= compile-status 0)
                (= (array-ref file-counts 0) 1)
                (= (array-ref file-counts 1) 1)
                (tltest-combined-run-index target (& files.bin) 0 0 "")
                (tltest-combined-run-index target (& files.bin) 1 0 "")
                (tltest-combined-run-index target (& files.bin) 99 2 ""))]
            (tltest-clean-temp-files! files)
            (driver.compiler-driver-reset-file-state!)
            ok))])
    (io.panic "test: --combined dispatch/isolation self-test failed")))

(test
  test-cli-combined-failure-and-load-error-fallback
  (unless
    (match (build_run_core.source-tool-create-temp-dir "tltest-combined-fail")
      [(Err _) false]
      [(Ok dir)
        (let
          [pass-file : String
            (build_run_core.source-tool-fs-path-join (& dir) "pass_case.tl")]
          [fail-file : String
            (build_run_core.source-tool-fs-path-join (& dir) "fail_case.tl")]
          [missing-file : String
            (build_run_core.source-tool-fs-path-join (& dir) "missing_case.tl")]
          [paths : cli_svec.Vec (cli_svec.new)]
          [bad-paths : cli_svec.Vec (cli_svec.new)]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          [target : be_state.CompilerBackendTarget
            (tltest-combined-host-target)]
          [files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "combined_fail.tl"
              target)]
          [bad-files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "combined_bad.tl"
              target)]
          [file-counts : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          [bad-counts : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          (tltest-write-text
            (& pass-file)
            "(import stdlib.test)\n(test pass-ok (test.assert-i64-eq 2 2 \"ok\"))\n")
          (tltest-write-text
            (& fail-file)
            "(import stdlib.test)\n(test fail-bad (test.assert-i64-eq 1 2 \"boom\"))\n")
          (cli_svec.push-ref! (&mut paths) (string.copy (& pass-file)))
          (cli_svec.push-ref! (&mut paths) fail-file)
          (cli_svec.push-ref! (&mut bad-paths) pass-file)
          (cli_svec.push-ref! (&mut bad-paths) missing-file)
          (driver.compiler-driver-reset-file-state!)
          (let
            [entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
            [entry-result : i64
              (in-arena
                entry.owner
                (tltest-combined-compile-fixture
                  (& paths)
                  (& roots)
                  (& files)
                  (&mut file-counts)
                  target))]
            [compile-status : i64
              (tltest.tltest-entry-finish entry entry-result)]
            [run-ok : bool
              (and
                (= compile-status 0)
                (tltest-combined-run-index target (& files.bin) 0 0 "")
                (tltest-combined-run-index target (& files.bin) 1 1 "boom"))]
            (tltest-clean-temp-files! files)
            (driver.compiler-driver-reset-file-state!)
            (let
              [bad-entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
              [bad-result : i64
                (in-arena
                  bad-entry.owner
                  (tltest-combined-compile-fixture
                    (& bad-paths)
                    (& roots)
                    (& bad-files)
                    (&mut bad-counts)
                    target))]
              [bad-status : i64
                (tltest.tltest-entry-finish bad-entry bad-result)]
              (tltest-clean-temp-files! bad-files)
              (driver.compiler-driver-reset-file-state!)
              (and run-ok (= bad-status 1)))))])
    (io.panic "test: --combined failure/fallback self-test failed")))

(test
  test-cli-combined-duplicate-module-fails-closed
  (unless
    (match (build_run_core.source-tool-create-temp-dir "tltest-combined-dupmod")
      [(Err _) false]
      [(Ok dir)
        (let
          [file-a : String
            (build_run_core.source-tool-fs-path-join (& dir) "demo_a.tl")]
          [file-b : String
            (build_run_core.source-tool-fs-path-join (& dir) "demo_b.tl")]
          [paths : cli_svec.Vec (cli_svec.new)]
          [single-a : cli_svec.Vec (cli_svec.new)]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          [target : be_state.CompilerBackendTarget
            (tltest-combined-host-target)]
          [files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "combined_dupmod.tl"
              target)]
          [single-files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "single_demo_a.tl"
              target)]
          [file-counts : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          [single-counts : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          (tltest-write-text
            (& file-a)
            "(module demo)\n(import stdlib.test)\n(test demo-a-fails (test.assert-i64-eq 1 2 \"must fail\"))\n")
          (tltest-write-text
            (& file-b)
            "(module demo)\n(import stdlib.test)\n(test demo-b-passes (test.assert-i64-eq 2 2 \"ok\"))\n")
          (cli_svec.push-ref! (&mut paths) (string.copy (& file-a)))
          (cli_svec.push-ref! (&mut paths) file-b)
          (cli_svec.push-ref! (&mut single-a) file-a)
          (driver.compiler-driver-reset-file-state!)
          (let
            [entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
            [entry-result : i64
              (in-arena
                entry.owner
                (tltest-combined-compile-fixture
                  (& paths)
                  (& roots)
                  (& files)
                  (&mut file-counts)
                  target))]
            [compile-status : i64
              (tltest.tltest-entry-finish entry entry-result)]
            (driver.compiler-driver-reset-file-state!)
            (let
              [single-entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
              [single-result : i64
                (in-arena
                  single-entry.owner
                  (tltest-combined-compile-fixture
                    (& single-a)
                    (& roots)
                    (& single-files)
                    (&mut single-counts)
                    target))]
              [single-status : i64
                (tltest.tltest-entry-finish single-entry single-result)]
              [single-fails? : bool
                (and
                  (= single-status 0)
                  (= (array-ref single-counts 0) 1)
                  (tltest-combined-run-index
                    target
                    (& single-files.bin)
                    0
                    1
                    "must fail"))]
              (tltest-clean-temp-files! single-files)
              (tltest-clean-temp-files! files)
              (driver.compiler-driver-reset-file-state!)
              (and (= compile-status 1) single-fails?))))])
    (io.panic
      "test: --combined duplicate (module demo) must fail closed and fail")))

(test
  test-cli-combined-stem-collision-src-and-inline
  (unless
    (match (build_run_core.source-tool-create-temp-dir "tltest-combined-stem")
      [(Err _) false]
      [(Ok dir)
        (let
          [src-dir : String
            (build_run_core.source-tool-fs-path-join (& dir) "src")]
          [tests-dir : String
            (build_run_core.source-tool-fs-path-join (& dir) "tests")]
          [inline-dir : String
            (build_run_core.source-tool-fs-path-join (& tests-dir) "inline")]
          [_m0 : i64 (fs.mkdir-status (& src-dir))]
          [_m1 : i64 (fs.mkdir-status (& tests-dir))]
          [_m2 : i64 (fs.mkdir-status (& inline-dir))]
          [src-foo : String
            (build_run_core.source-tool-fs-path-join (& src-dir) "foo.tl")]
          [inline-foo : String
            (build_run_core.source-tool-fs-path-join (& inline-dir) "foo.tl")]
          [paths : cli_svec.Vec (cli_svec.new)]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          [target : be_state.CompilerBackendTarget
            (tltest-combined-host-target)]
          [files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "combined_stem.tl"
              target)]
          [file-counts : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          (tltest-write-text
            (& src-foo)
            "(import stdlib.test)\n(define (local-val) : i64 42)\n(test src-foo-ok (test.assert-i64-eq (local-val) 42 \"src foo\"))\n")
          (tltest-write-text
            (& inline-foo)
            "(import stdlib.test)\n(define (local-val) : i64 99)\n(test inline-foo-ok (test.assert-i64-eq (local-val) 99 \"inline foo\"))\n")
          (cli_svec.push-ref! (&mut roots) src-dir)
          (cli_svec.push-ref! (&mut paths) src-foo)
          (cli_svec.push-ref! (&mut paths) inline-foo)
          (driver.compiler-driver-reset-file-state!)
          (let
            [entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
            [entry-result : i64
              (in-arena
                entry.owner
                (tltest-combined-compile-fixture
                  (& paths)
                  (& roots)
                  (& files)
                  (&mut file-counts)
                  target))]
            [compile-status : i64
              (tltest.tltest-entry-finish entry entry-result)]
            [ok : bool
              (and
                (= compile-status 0)
                (= (array-ref file-counts 0) 1)
                (= (array-ref file-counts 1) 1)
                (tltest-combined-run-index target (& files.bin) 0 0 "")
                (tltest-combined-run-index target (& files.bin) 1 0 ""))]
            ;; A failure here leaves the temp dir non-empty, and the next
            ;; cleanup reports it.
            (let
              [fixture-src : String
                (build_run_core.source-tool-fs-path-join (& dir) "src")]
              (fs.try-remove-file-if-exists
                (&
                  (build_run_core.source-tool-fs-path-join
                    (& fixture-src)
                    "foo.tl")))
              (fs.try-remove-file-if-exists
                (&
                  (build_run_core.source-tool-fs-path-join
                    (& inline-dir)
                    "foo.tl")))
              (fs.try-remove-dir-if-exists (& inline-dir))
              (fs.try-remove-dir-if-exists (& tests-dir))
              (fs.try-remove-dir-if-exists (& fixture-src)))
            (tltest-clean-temp-files! files)
            (driver.compiler-driver-reset-file-state!)
            ok))])
    (io.panic
      "test: --combined src/foo.tl + tests/inline/foo.tl stem collision failed")))

(test
  test-cli-combined-duplicate-batch-path-falls-back
  (unless
    (match (build_run_core.source-tool-create-temp-dir
      "tltest-combined-duppath")
      [(Err _) false]
      [(Ok dir)
        (let
          [file-a : String
            (build_run_core.source-tool-fs-path-join (& dir) "dup_a.tl")]
          [file-a-alias : String
            (build_run_core.source-tool-fs-path-join
              (& (build_run_core.source-tool-fs-path-join (& dir) "."))
              "dup_a.tl")]
          [file-b : String
            (build_run_core.source-tool-fs-path-join (& dir) "dup_b.tl")]
          [paths : cli_svec.Vec (cli_svec.new)]
          [exact-dup : cli_svec.Vec (cli_svec.new)]
          [distinct : cli_svec.Vec (cli_svec.new)]
          [roots : cli_svec.Vec (tltest-roots-for-self-test)]
          [target : be_state.CompilerBackendTarget
            (tltest-combined-host-target)]
          [files : build_run_core.SourceToolTempFiles
            (build_run_core.source-tool-temp-files
              (string.copy (& dir))
              "combined_duppath.tl"
              target)]
          [file-counts : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          (tltest-write-text
            (& file-a)
            "(import stdlib.test)\n(test dup-ok (test.assert-i64-eq 3 3 \"ok\"))\n")
          (cli_svec.push-ref! (&mut paths) (string.copy (& file-a)))
          (cli_svec.push-ref! (&mut paths) file-a-alias)
          (cli_svec.push-ref! (&mut exact-dup) (string.copy (& file-a)))
          (cli_svec.push-ref! (&mut exact-dup) (string.copy (& file-a)))
          (cli_svec.push-ref! (&mut distinct) file-a)
          (cli_svec.push-ref! (&mut distinct) file-b)
          (driver.compiler-driver-reset-file-state!)
          (let
            [entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
            [entry-result : i64
              (in-arena
                entry.owner
                (tltest-combined-compile-fixture
                  (& paths)
                  (& roots)
                  (& files)
                  (&mut file-counts)
                  target))]
            [alias-status : i64 (tltest.tltest-entry-finish entry entry-result)]
            [exact-entry : tltest.TlTestEntry (tltest.tltest-entry-new)]
            [exact-result : i64
              (in-arena
                exact-entry.owner
                (tltest-combined-compile-fixture
                  (& exact-dup)
                  (& roots)
                  (& files)
                  (&mut file-counts)
                  target))]
            [exact-status : i64
              (tltest.tltest-entry-finish exact-entry exact-result)]
            [exact-load-message : String
              (match (tltest.tltest-combined-load
                (& exact-dup)
                (& dir)
                (& roots)
                (&
                  (tltest.tltest-combined-target-map
                    (& exact-dup)
                    (& dir)
                    (& roots)))
                (tltest.tltest-cfgs target (& (tltest.tltest-invocation))))
                [(CombinedLoadErr message) message]
                [(CombinedLoaded _ _) ""])]
            [ok : bool
              (and
                (tltest.tltest-combined-has-duplicate-paths? (& paths) (& dir))
                (tltest.tltest-combined-has-duplicate-paths?
                  (& exact-dup)
                  (& dir))
                (not
                  (tltest.tltest-combined-has-duplicate-paths?
                    (& distinct)
                    (& dir)))
                (= alias-status 1)
                (= exact-status 1)
                (string.eq exact-load-message "duplicate batch path"))]
            (tltest-clean-temp-files! files)
            (driver.compiler-driver-reset-file-state!)
            ok))])
    (io.panic "test: --combined duplicate batch path fallback failed")))

(test
  tltest-prebuilt-stdlib-cfg-and-path-filter
  (let
    [cfgs : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-enable
        (cfg_core.compiler-cfg-enable
          (cfg_core.compiler-cfg-enable (cfg_core.compiler-cfg-empty) "linux")
          "test")
        "custom-user-flag")]
    [filtered : sym_i64_env.SymI64Env (tltest.tltest-stdlib-tli-cfgs cfgs)]
    [non-std-paths : cli_svec.Vec (cli_svec.new)]
    [mixed-paths : cli_svec.Vec (cli_svec.new)]
    (cli_svec.push-ref! (&mut non-std-paths) "src/test_cli_core.tl")
    (cli_svec.push-ref! (&mut non-std-paths) "tests/inline/sample.tl")
    (cli_svec.push-ref! (&mut mixed-paths) "src/test_cli_core.tl")
    (cli_svec.push-ref! (&mut mixed-paths) "stdlib/hashmap.tl")
    (when
      (or
        (cfg_core.compiler-cfg-enabled? filtered (ci.intern "test"))
        (not (cfg_core.compiler-cfg-enabled? filtered (ci.intern "linux")))
        (not
          (cfg_core.compiler-cfg-enabled?
            filtered
            (ci.intern "custom-user-flag")))
        (not (cfg_core.compiler-cfg-enabled? cfgs (ci.intern "test")))
        (not (tltest.tltest-stdlib-source-path? "stdlib/io.tl"))
        (not (tltest.tltest-stdlib-source-path? "./stdlib/net/ip.tl"))
        (not (tltest.tltest-stdlib-source-path? "/repo/stdlib/hashmap.tl"))
        (not (tltest.tltest-stdlib-source-path? "C:\\repo\\stdlib\\io.tl"))
        (tltest.tltest-stdlib-source-path? "src/test_cli_core.tl")
        (tltest.tltest-stdlib-source-path? "tests/inline/sample.tl")
        (tltest.tltest-any-stdlib-source-path? (& non-std-paths))
        (not (tltest.tltest-any-stdlib-source-path? (& mixed-paths))))
      (io.panic "test: prebuilt stdlib cfg/path filter check failed"))))

(test
  tltest-tli-hydrated-extern-decl-guards-and-matches
  (let
    [sym-id : i64 (ci.intern "c_helper")]
    [sym-intern-id : ci.InternId (ci.intern-id-from-renderable sym-id)]
    [std-prov-id : i64 (ci.intern "<tli-stdlib>:io.tl")]
    [plain-owner-id : i64 (ci.intern "app.plain")]
    [c-extern : ast.AstDecl
      (ast.ast-decl-extern-id
        sym-id
        (Function)
        (Metadata
          (C)
          sym-intern-id
          (ast.ast-extern-link-input-list-new)
          0
          ast.AstImportedSpmdMetadata.No)
        (Unit))]
    [tl-extern : ast.AstDecl
      (ast.ast-decl-extern-id
        sym-id
        (Function)
        (Metadata
          (TypeLisp)
          sym-intern-id
          (ast.ast-extern-link-input-list-new)
          0
          ast.AstImportedSpmdMetadata.No)
        (Unit))]
    [unsafe-c-extern : ast.AstDecl
      (Unsafe
        (box
          (ast.ast-decl-extern-id
            sym-id
            (Function)
            (Metadata
              (C)
              sym-intern-id
              (ast.ast-extern-link-input-list-new)
              0
              ast.AstImportedSpmdMetadata.No)
            (Unit))))]
    [fn-decl : ast.AstDecl
      (ast.ast-decl-def-fn-id
        sym-id
        (ast.ast-param-list-new)
        (Unit)
        (ast.ast-node-push (Literal (Unit))))]
    (when
      (or
        (tltest.tltest-tli-hydrated-extern-decl? (& c-extern) "app.tl" -1 -1)
        (tltest.tltest-tli-hydrated-extern-decl?
          (& c-extern)
          "app.tl"
          plain-owner-id
          -1)
        (not
          (tltest.tltest-tli-hydrated-extern-decl?
            (& c-extern)
            "<tli-stdlib>:io.tl"
            -1
            -1))
        (not
          (tltest.tltest-tli-hydrated-extern-decl?
            (& c-extern)
            "app.tl"
            -1
            std-prov-id))
        (not
          (tltest.tltest-tli-hydrated-extern-decl? (& tl-extern) "app.tl" -1 -1))
        (tltest.tltest-tli-hydrated-extern-decl?
          (& unsafe-c-extern)
          "app.tl"
          -1
          -1)
        (not
          (tltest.tltest-tli-hydrated-extern-decl?
            (& unsafe-c-extern)
            "<tli-stdlib>:io.tl"
            -1
            -1))
        (tltest.tltest-tli-hydrated-extern-decl?
          (& fn-decl)
          "<tli-stdlib>:io.tl"
          -1
          std-prov-id))
      (io.panic "test: tltest-tli-hydrated-extern-decl? guard/match failed"))))

(test
  test-cli-jobs-values-and-effective-bound
  (unless
    (and
      (= (tltest.tltest-parse-jobs "auto") -1)
      (= (tltest.tltest-parse-jobs "64") 64)
      (= (tltest.tltest-parse-jobs "65") 0)
      (= (tltest.tltest-parse-jobs "0") 0)
      (= (tltest.tltest-parse-jobs "+2") 0)
      (= (tltest.tltest-parse-jobs "-2") 0)
      (= (tltest.tltest-parse-jobs "1.5") 0)
      (= (tltest.tltest-parse-jobs "18446744073709551618") 0)
      (= (tltest.tltest-effective-jobs 0 42 32 4) 1)
      (= (tltest.tltest-effective-jobs 64 1 32 4) 1)
      (= (tltest.tltest-effective-jobs -1 42 32 4) 4)
      (= (tltest.tltest-effective-jobs -1 42 2 4) 2)
      (= (tltest.tltest-effective-jobs -1 1 32 4) 1)
      (= (tltest.tltest-effective-jobs -1 0 32 4) 0))
    (io.panic "test CLI jobs bound or parsing mismatch")))

(test
  test-cli-staging-count-and-byte-boundaries
  (let
    [limits : tltest.TlTestStageLimits (tltest.TlTestStageLimits 2 10 1)]
    [wide : tltest.TlTestStageLimits
      (tltest.TlTestStageLimits 0x7fffffffffffffff 0x7fffffffffffffff 1)]
    (unless
      (and
        (tltest.tltest-stage-fits? (& limits) 1 4 6)
        (not (tltest.tltest-stage-fits? (& limits) 2 4 6))
        (not (tltest.tltest-stage-fits? (& limits) 1 4 7))
        (not (tltest.tltest-stage-fits? (& limits) 1 4 -1))
        (tltest.tltest-stage-fits? (& wide) 0 0x7ffffffffffffffe 1)
        (not (tltest.tltest-stage-fits? (& wide) 0 0x7ffffffffffffffe 2))
        (not (tltest.tltest-stage-fits? (& wide) 0x7fffffffffffffff 0 1)))
      (io.panic "test CLI staging ledger boundary mismatch"))))

(define (tltest-stage-fixture [text : String]) : build_run_core.SourceToolTempFiles
  (match (build_run_core.source-tool-create-temp-dir "tltest-stage-fixture")
    [(Err message) (io.panic message)]
    [(Ok dir)
      (let
        [files : build_run_core.SourceToolTempFiles
          (build_run_core.source-tool-temp-files dir "fixture.tl" (Linux))]
        (tltest-write-text (& files.bin) text)
        files)]))

(define (tltest-check-stage-cleanup [limits : tltest.TlTestStageLimits]) : unit
  (let
    [invocation : tltest.TestInvocation (tltest.tltest-invocation)]
    [first : build_run_core.SourceToolTempFiles (tltest-stage-fixture "abc")]
    [second : build_run_core.SourceToolTempFiles (tltest-stage-fixture "def")]
    [extra : build_run_core.SourceToolTempFiles (tltest-stage-fixture "g")]
    (set! invocation.staging.limits limits)
    (let
      [first-index : i64
        (tltest.tltest-stage-executable
          (&mut invocation.staging)
          (& first)
          (Linux))]
      [second-index : i64
        (tltest.tltest-stage-executable
          (&mut invocation.staging)
          (& second)
          (Linux))]
      [extra-index : i64
        (tltest.tltest-stage-executable
          (&mut invocation.staging)
          (& extra)
          (Linux))]
      [retained : i64 invocation.staging.bytes]
      [clean? : bool (tltest.tltest-stage-clean! (& invocation.staging))]
      (unless
        (and
          (= first-index 0)
          (= second-index 1)
          (= extra-index -1)
          (= retained 6)
          clean?
          (> (fs.file-kind-status (& first.dir)) 0)
          (> (fs.file-kind-status (& second.dir)) 0)
          (> (fs.file-kind-status (& extra.dir)) 0))
        (io.panic
          "test CLI staging rejection left artifacts or changed the ledger")))))

(test
  test-cli-staging-rejection-cleans-earlier-and-rejected-artifacts
  (tltest-check-stage-cleanup (tltest.TlTestStageLimits 2 7 1))
  (tltest-check-stage-cleanup (tltest.TlTestStageLimits 3 6 1)))

;; A small XML 1.0 well-formedness check for the JUnit writer. The
;; repository has no independent XML parser, so this checks what the writer
;; must guarantee: valid UTF-8 of XML Char scalars, an optional declaration,
;; one balanced root element, double-quoted attributes without raw `<`, and
;; no raw `<` or bare `&` in text.
(define (tltest-xml-name-char? [c : char]) : bool
  (or
    (and (>= c 'a') (<= c 'z'))
    (and (>= c 'A') (<= c 'Z'))
    (and (>= c '0') (<= c '9'))
    (= c '-')
    (= c '_')
    (= c '.')
    (= c ':')))

(define (tltest-xml-space? [c : char]) : bool
  (or (= c ' ') (= c '\n') (= c '\t') (= c '\r')))

;; Index after the reference that starts at `&`, or -1.
(define (tltest-xml-reference-end [text : (& str)] [index : i64]) : i64
  (let
    [length : i64 (string.string-length text)]
    [end : i64 (+ index 1)]
    (while (and (< end length) (not (= (string.string-ref text end) ';')))
      (+= end 1))
    (if (>= end length)
      -1
      (let
        [name : String (string.substring text (+ index 1) (- end (+ index 1)))]
        [size : i64 (string.string-length (& name))]
        (cond
          [(or
              (string.eq (& name) "amp")
              (string.eq (& name) "lt")
              (string.eq (& name) "gt")
              (string.eq (& name) "quot")
              (string.eq (& name) "apos"))
            (+ end 1)]
          [(and (> size 1) (= (string.string-ref (& name) 0) '#'))
            (let
              [value : i64 0]
              (for [digit (iterator.range 1 size)]
                (let
                  [c : char (string.string-ref (& name) digit)]
                  (if (and (>= c '0') (<= c '9') (< value 0x110000))
                    (set!
                      value
                      (+ (* value 10) (- (cast c : i64) (cast '0' : i64))))
                    (return -1))))
              (if (tltest.tltest-xml-char? value)
                (+ end 1)
                -1))]
          [else -1])))))

(define (tltest-xml-name-end [text : (& str)] [index : i64]) : i64
  (let
    [length : i64 (string.string-length text)]
    [end : i64 index]
    (while (and
      (< end length)
      (tltest-xml-name-char? (string.string-ref text end)))
      (+= end 1))
    end))

(define (tltest-xml-skip-space [text : (& str)] [index : i64]) : i64
  (let
    [length : i64 (string.string-length text)]
    [end : i64 index]
    (while (and (< end length) (tltest-xml-space? (string.string-ref text end)))
      (+= end 1))
    end))

;; Index after a start tag's `>` (or `/>`), -1 when malformed. `self-closed`
;; reports whether the tag ended with `/>`.
(define (tltest-xml-start-tag-end
  [text : (& str)]
  [index : i64]
  [self-closed : (&mut bool)]) : i64
  (let
    [length : i64 (string.string-length text)]
    [at : i64 (tltest-xml-name-end text (+ index 1))]
    (when (= at (+ index 1)) (return -1))
    (while (< at length)
      (let
        [after-space : i64 (tltest-xml-skip-space text at)]
        (when (>= after-space length) (return -1))
        (let
          [c : char (string.string-ref text after-space)]
          (cond
            [(= c '>')
              (set! (deref self-closed) false)
              (return (+ after-space 1))]
            [(= c '/')
              (if (and
                (< (+ after-space 1) length)
                (= (string.string-ref text (+ after-space 1)) '>'))
                (begin
                  (set! (deref self-closed) true)
                  (return (+ after-space 2)))
                (return -1))]
            [(= after-space at) (return -1)]
            [else
              (let
                [name-end : i64 (tltest-xml-name-end text after-space)]
                (when
                  (or
                    (= name-end after-space)
                    (>= (+ name-end 1) length)
                    (not (= (string.string-ref text name-end) '='))
                    (not (= (string.string-ref text (+ name-end 1)) '"')))
                  (return -1))
                (set! at (+ name-end 2))
                (while (and
                  (< at length)
                  (not (= (string.string-ref text at) '"')))
                  (let
                    [v : char (string.string-ref text at)]
                    (cond
                      [(= v '<') (return -1)]
                      [(= v '&')
                        (let
                          [next : i64 (tltest-xml-reference-end text at)]
                          (when (< next 0) (return -1))
                          (set! at next))]
                      [else (+= at 1)])))
                (when (>= at length) (return -1))
                (+= at 1))]))))
    -1))

(define (tltest-xml-slice-eq?
  [text : (& str)]
  [start : i64]
  [end : i64]
  [expected : (& str)]) : bool
  (let
    [slice : String (string.substring text start (- end start))]
    (string.eq (& slice) expected)))

(define (tltest-xml-well-formed? [text : (& str)]) : bool
  (unless (tltest.tltest-xml-text? text) (return false))
  (let
    [length : i64 (string.string-length text)]
    [index : i64 0]
    [stack : (__tl_dyn-array String) (__tl_make-array String 64)]
    [depth : i64 0]
    [roots : i64 0]
    (when
      (and (> length 5) (tltest-xml-slice-eq? text 0 5 "<?xml"))
      (while (and
        (< (+ index 1) length)
        (not
          (and
            (= (string.string-ref text index) '?')
            (= (string.string-ref text (+ index 1)) '>'))))
        (+= index 1))
      (when (>= (+ index 1) length) (return false))
      (+= index 2))
    (while (< index length)
      (let
        [c : char (string.string-ref text index)]
        (cond
          [(= c '<')
            (if (and
              (< (+ index 1) length)
              (= (string.string-ref text (+ index 1)) '/'))
              (let
                [name-end : i64 (tltest-xml-name-end text (+ index 2))]
                (when
                  (or
                    (= depth 0)
                    (>= name-end length)
                    (not (= (string.string-ref text name-end) '>'))
                    (not
                      (tltest-xml-slice-eq?
                        text
                        (+ index 2)
                        name-end
                        (& (array-ref stack (- depth 1))))))
                  (return false))
                (-= depth 1)
                (set! index (+ name-end 1)))
              (let
                [self-closed : bool false]
                [end : i64
                  (tltest-xml-start-tag-end text index (&mut self-closed))]
                (when
                  (or (< end 0) (and (= depth 0) (> roots 0)) (>= depth 64))
                  (return false))
                (when (= depth 0) (+= roots 1))
                (unless
                  self-closed
                  (set!
                    (array-ref stack depth)
                    (string.substring
                      text
                      (+ index 1)
                      (- (tltest-xml-name-end text (+ index 1)) (+ index 1))))
                  (+= depth 1))
                (set! index end)))]
          [(= c '&')
            (let
              [next : i64 (tltest-xml-reference-end text index)]
              (when (< next 0) (return false))
              (set! index next))]
          [(and (= depth 0) (not (tltest-xml-space? c))) (return false)]
          [else (+= index 1)])))
    (and (= depth 0) (= roots 1))))

(define (tltest-bytes-text [values : (& (Slice i64))]) : String
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 (length values))]
    (for [index (iterator.range 0 (length values))]
      (set! (array-ref bytes index) (cast (array-ref values index) : u8)))
    (byte_buf.to-string (byte_buf.from-array bytes))))

(define (tltest-captured [stdout : String] [stderr : String]) : process.ProcessCapturedOutput
  (let
    [out-length : i64 (string.string-length (& stdout))]
    [err-length : i64 (string.string-length (& stderr))]
    (process.ProcessCapturedOutput
      0
      (process_runtime.ProcessCapturePrefix
        (byte_buf.from-string stdout)
        out-length
        out-length
        false)
      (process_runtime.ProcessCapturePrefix
        (byte_buf.from-string stderr)
        err-length
        err-length
        false))))

(test
  test-cli-xml-checker-rejects-malformed-documents
  (let
    [nul-document : String
      (str_cat.str-cat "<a>" (tltest-bytes-text (& (array 0 65))) "</a>")]
    (unless
      (and
        (tltest-xml-well-formed?
          "<?xml version=\"1.0\"?>\n<a x=\"1&amp;\"><b/>t &#13;</a>\n")
        (not (tltest-xml-well-formed? "<a><b></a></b>"))
        (not (tltest-xml-well-formed? "<a x=1/>"))
        (not (tltest-xml-well-formed? "<a>x & y</a>"))
        (not (tltest-xml-well-formed? "<a>x < y</a>"))
        (not (tltest-xml-well-formed? "<a x=\"<\"/>"))
        (not (tltest-xml-well-formed? "<a/><b/>"))
        (not (tltest-xml-well-formed? "<a>&#0;</a>"))
        (not (tltest-xml-well-formed? (& nul-document))))
      (io.panic "test: XML checker accepted or rejected the wrong document"))))

;; Hostile names, assertion text and output: markup, quotes, newlines, CR,
;; NUL and invalid UTF-8. Text that XML cannot carry exactly is base64.
(define tltest-hostile-case-golden : String
  "    <testcase classname=\"a&amp;b.tl\" name=\"n&lt;&quot;&amp;'&gt;\" file=\"p.tl\" line=\"7\" time=\"1.234\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"3\"/>
        <property name=\"typelisp.status\" value=\"fail\"/>
        <property name=\"typelisp.exit-code\" value=\"1\"/>
        <property name=\"typelisp.system-out.encoding\" value=\"base64\"/>
      </properties>
      <failure type=\"fail\" message=\"x&#10;y\">assert &lt;a&gt; &amp; &quot;b&quot;&#13;
</failure>
      <system-out>QQD/Qg==</system-out>
      <system-err>line1
line2 &lt;&amp;&gt;
</system-err>
    </testcase>
")

(define (tltest-hostile-report) : tltest.TlTestCaseReport
  (let
    [report : tltest.TlTestCaseReport
      (tltest.tltest-integration-case-report "n<\"&'>" (Fail) "x\ny")]
    (set! report.path "p.tl")
    (set! report.line 7)
    (set! report.detail "assert <a> & \"b\"\r\n")
    (set! report.assertion true)
    (set! report.exit-code 1)
    (set! report.duration-ms 1234)
    (tltest.tltest-captured-case-report
      report
      (tltest-captured
        (tltest-bytes-text (& (array 65 0 255 66)))
        "line1\nline2 <&>\n"))))

(test
  test-cli-junit-escapes-hostile-case
  (let
    [report : tltest.TlTestCaseReport (tltest-hostile-report)]
    [text : String (tltest.tltest-junit-case-xml 3 "a&b.tl" (& report) true)]
    (unless
      (string.eq (& text) (& tltest-hostile-case-golden))
      (io.print-error text)
      (io.panic "test: hostile JUnit case differs from its golden"))))

(define tltest-statuses-golden : String
  "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<testsuites name=\"typelisp\" tests=\"6\" failures=\"0\" errors=\"2\" skipped=\"2\" time=\"0.045\">
  <testsuite name=\"s.tl\" tests=\"6\" failures=\"0\" errors=\"2\" skipped=\"2\" time=\"0.045\">
    <properties>
      <property name=\"typelisp.seed\" value=\"42\"/>
    </properties>
    <testcase classname=\"s.tl\" name=\"ok\" file=\"s.tl\" time=\"0.005\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"0\"/>
        <property name=\"typelisp.status\" value=\"pass\"/>
      </properties>
    </testcase>
    <testcase classname=\"s.tl\" name=\"expected\" file=\"s.tl\" time=\"0.010\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"1\"/>
        <property name=\"typelisp.status\" value=\"should-fail\"/>
      </properties>
    </testcase>
    <testcase classname=\"s.tl\" name=\"skip\" file=\"s.tl\" time=\"0.000\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"2\"/>
        <property name=\"typelisp.status\" value=\"ignored\"/>
      </properties>
      <skipped message=\"flaky &lt;host&gt;\"/>
    </testcase>
    <testcase classname=\"s.tl\" name=\"slow\" file=\"s.tl\" time=\"0.030\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"3\"/>
        <property name=\"typelisp.status\" value=\"timeout\"/>
      </properties>
      <error type=\"timeout\" message=\"timed out after 30 ms\"/>
    </testcase>
    <testcase classname=\"s.tl\" name=\"crash\" file=\"s.tl\" time=\"0.000\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"4\"/>
        <property name=\"typelisp.status\" value=\"crash\"/>
        <property name=\"typelisp.exit-code\" value=\"3\"/>
        <property name=\"typelisp.system-err.encoding\" value=\"base64\"/>
      </properties>
      <error type=\"crash\" message=\"missing or invalid completion (exit 3)\"/>
      <system-err>AA==</system-err>
    </testcase>
    <testcase classname=\"s.tl\" name=\"later\" file=\"s.tl\" time=\"0.000\">
      <properties>
        <property name=\"typelisp.ordinal\" value=\"5\"/>
        <property name=\"typelisp.status\" value=\"not-run\"/>
      </properties>
      <skipped message=\"fail-fast\"/>
    </testcase>
  </testsuite>
</testsuites>
")

(define (tltest-status-report
  [name : (& str)]
  [status : tltest.TlTestStatus]
  [reason : (& str)]
  [duration : i64]) : tltest.TlTestCaseReport
  (let
    [report : tltest.TlTestCaseReport
      (tltest.tltest-integration-case-report name status (string.copy reason))]
    (set! report.path "s.tl")
    (set! report.duration-ms duration)
    report))

(define (tltest-add-case
  [counts : (&mut tltest.TlTestStatusCounts)]
  [cases : String]
  [ordinal : i64]
  [report : tltest.TlTestCaseReport]) : String
  (tltest.tltest-status-counts-add! counts (& report))
  (str_cat.str-cat
    cases
    (tltest.tltest-junit-case-xml ordinal "s.tl" (& report) true)))

(test
  test-cli-junit-document-maps-every-status
  (let
    [crash : tltest.TlTestCaseReport
      (tltest-status-report
        "crash"
        (Crash)
        "missing or invalid completion (exit 3)"
        -1)]
    [counts : tltest.TlTestStatusCounts (tltest.tltest-status-counts-new)]
    [cases : String ""]
    (set! crash.exit-code 3)
    (set!
      crash
      (tltest.tltest-captured-case-report
        crash
        (tltest-captured "" (tltest-bytes-text (& (array 0))))))
    (set!
      cases
      (tltest-add-case
        (&mut counts)
        cases
        0
        (tltest-status-report "ok" (Pass) "" 5)))
    (set!
      cases
      (tltest-add-case
        (&mut counts)
        cases
        1
        (tltest-status-report "expected" (ShouldFail) "" 10)))
    (set!
      cases
      (tltest-add-case
        (&mut counts)
        cases
        2
        (tltest-status-report "skip" (Ignored) "flaky <host>" -1)))
    (set!
      cases
      (tltest-add-case
        (&mut counts)
        cases
        3
        (tltest-status-report "slow" (Timeout) "timed out after 30 ms" 30)))
    (set! cases (tltest-add-case (&mut counts) cases 4 crash))
    (set!
      cases
      (tltest-add-case
        (&mut counts)
        cases
        5
        (tltest-status-report "later" (NotRun) "fail-fast" -1)))
    (let
      [document : String
        (tltest.tltest-junit-document
          (& counts)
          (& (tltest.tltest-junit-suite-xml "s.tl" (& counts) "42" (& cases))))]
      (unless
        (string.eq (& document) (& tltest-statuses-golden))
        (io.print-error document)
        (io.panic "test: JUnit status document differs from its golden"))
      (let
        [hostile : String
          (str_cat.str-cat
            "<x>\n"
            (string.copy (& tltest-hostile-case-golden))
            "</x>\n")]
        (unless
          (and
            (tltest-xml-well-formed? (& document))
            (tltest-xml-well-formed? (& hostile)))
          (io.panic "test: JUnit golden is not well-formed XML"))))))

(test
  test-cli-junit-command-failure-report-is-well-formed
  (let
    [document : String (tltest.tltest-junit-command-failure 1)]
    (unless
      (tltest-xml-well-formed? (& document))
      (io.panic "test: command-failure JUnit report is not well-formed XML"))))

;; The public transcript goldens (tests/cli/public-test-report.cases) are
;; checked here with the same well-formedness rules.
(include-str tltest-report-junit-golden "../tests/fixtures/test-report/report.junit.xml")
(include-str tltest-report-fail-fast-golden "../tests/fixtures/test-report/report-fail-fast.junit.xml")
(include-str tltest-command-failure-golden "../tests/fixtures/test-report/command-failure.junit.xml")

(define (tltest-command-failure-golden-matches?) : bool
  (let
    [document : String (tltest.tltest-junit-command-failure 2)]
    (string.eq (& tltest-command-failure-golden) (& document))))

(test
  test-cli-junit-transcript-goldens-are-well-formed
  (unless
    (and
      (tltest-xml-well-formed? (& tltest-report-junit-golden))
      (tltest-xml-well-formed? (& tltest-report-fail-fast-golden))
      (tltest-xml-well-formed? (& tltest-command-failure-golden))
      (tltest-command-failure-golden-matches?))
    (io.panic "test: a JUnit transcript golden is not well-formed XML")))