;; compiler_typecheck_core_tests.tl - White-box tests for the typechecker core:
;; state isolation between jobs, environment and cache smokes, and inline tests.
(import stdlib.iterator)
(import stdlib.io)
(import stdlib.arena)
(import stdlib.hashmap)
(import compiler_symbols as csym)
(cfg test (import compiler_global_effects as global_effects))
(cfg test (import compiler_check_core as check))
(cfg test (import compiler_semantic_lint_facts as facts))
(import (vector.vector i64 core) as effect_words)
(import compiler_load as cload)
(import compiler_ast_types as ast)
(import compiler_ast_types_tests as ast_tests)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_diagnostic as cdiag)
(import compiler_ctfe as ctfe_support)
(import compiler_specialize as spec)
(import (hashmap.hashmap i64 i64) as tc_i64_i64_map)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import stdlib.option)
(import (option.option i64) as option_i64)
(import (vector.vector String) as svec)
(import token)
(cfg test (import stdlib.test))
(cfg test (import stdlib.profile))
(cfg test (import compiler_allocation_profile as alloc_profile))
(import sym_i64_env)
(import compiler_typecheck_core as tc_core)
(import compiler_parse_core as parser)
(import read as reader)
(import lex as lexer)
(import compiler_owned_view as owned_view)
(import compiler_typed_occurrence as typed)
(import compiler_ownership_core as ownership)
(import compiler_ownership_normalize as ownership_normalize)

;; Layout queries need the struct names unqualified. Lint does not count a use
;; inside `(type ...)`.
;; lint-allow: unused-import
(import compiler_typecheck_core.TcTypeEnvBinding)

;; lint-allow: unused-import
(import compiler_typecheck_core.TcTypeEnvCache)

;; lint-allow: unused-import
(import compiler_typecheck_core.TcTypeEnvStore)

(define (tc-module-carry-test-decls
  [pools : ast.AstNodePoolContext]
  [source : (& str)]) : ast.AstDeclList
  (match (parser.parse-ast-source-with-cfg-and-pools
    source
    (parser.compiler-cfg-empty)
    pools)
    [(Ok (Program decls)) (deref decls)]
    [_ (io.panic "module carry fixture did not parse")]))

(define (tc-test-copy-decl-list [items : (& items ast.AstDeclList)]) : ast.AstDeclList
  (let
    [out : ast.AstDeclList
      (ast.ast-decl-list-with-capacity (ast.ast-decl-list-len items))]
    (ast.ast-decl-list-append-from (&mut out) items 0)
    out))

(define (tc-module-carry-test-rebuild-part
  [ctx : tc_core.TcContext]
  [env : tc_core.TcTypeEnv]
  [seen : (&mut seen tc_i64_i64_map.Map)]
  [decls : (& decls ast.AstDeclList)]) : tc_core.TcTypeEnv
  (let
    [out : tc_core.TcTypeEnv env]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (set!
        out
        (match (tc_core.tc-module-local-env-add-decl
          ctx
          out
          seen
          (ast.ast-decl-list-ref decls index))
          [(Ok value) value]
          [_ (io.panic "canonical module-view rebuild failed")])))
    out))

;; The oracle always walks every source row, starting from a fresh name
;; map; it never reads or carries a cached module view.
(define (tc-module-carry-test-rebuild
  [ctx : tc_core.TcContext]
  [base : tc_core.TcTypeEnv]
  [old : (& old ast.AstDeclList)]
  [delta : (& delta ast.AstDeclList)]) : tc_core.TcTypeEnv
  (let
    [seen : tc_i64_i64_map.Map (tc_i64_i64_map.with-capacity 4)]
    [env : tc_core.TcTypeEnv
      (tc-module-carry-test-rebuild-part
        ctx
        (tc-module-carry-test-rebuild-part ctx base (&mut seen) old)
        (&mut seen)
        delta)]
    (tc_core.tc-env-with-cache-layer-over-explicit env)))

(define (tc-module-carry-test-lookup-equal?
  [left : tc_core.TcTypeEnv]
  [right : tc_core.TcTypeEnv]
  [name : i64]) : bool
  (match (tc_core.tc-lookup-unsafe-key-id left name)
    [(Ok ty unsafe?)
      (match (tc_core.tc-lookup-unsafe-key-id right name)
        [(Ok expected expected-unsafe?)
          (and (= unsafe? expected-unsafe?) (tc_core.tc-type-eq ty expected))]
        [_ false])]
    [(Err _)
      (match (tc_core.tc-lookup-unsafe-key-id right name)
        [(Err _) true]
        [_ false])]))

(test
  macro-module-env-carry-rebuild-fallback-and-scratch-ownership
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [cases
      (array
        "fresh"
        "unsafe"
        "growth"
        "collision"
        "dotted"
        "nominal"
        "pending"
        "flat"
        "store"
        "unresolved"
        "arena"
        "root"
        "head"
        "detached"
        "generation"
        "absent")]
    (for [case-index (iterator.range 0 (array-length cases))]
      (let
        [mode : (& cases str) (& (array-ref cases case-index))]
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-new-with-capacities 8 8)]
        [_install : unit
          (unsafe
            (ast.ast-node-pool-context-install! pools))]
        [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [module-id : i64 (ci.intern "carry-owner")]
        [ctx : tc_core.TcContext
          (tc_core.tc-context-new-with-source-names-and-job-state
            (ast.ast-program (ast.ast-decl-list-new))
            (csym.compiler-symbols-empty)
            (csym.compiler-registries-empty)
            "carry-owner"
            module-id
            pools
            (ci.intern-source-name-session-capture-active-handle)
            job)]
        [state : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job)]
        [old : ast.AstDeclList
          (tc-module-carry-test-decls
            pools
            "(unsafe (define (kept) : i64 19))\n(define (carry-owner/shadow) : bool true)")]
        [source : String
          (cond
            [(string.eq mode "unsafe") "(unsafe (define (fresh) : bool true))"]
            [(string.eq mode "collision") "(define (kept) : bool true)"]
            [(string.eq mode "dotted") "(define (other.fresh) : bool true)"]
            [(string.eq mode "nominal") "(defstruct NewType (x i64))"]
            [else "(define (fresh) : bool true)"])]
        [_grow : unit
          (when
            (string.eq mode "growth")
            (for [index (iterator.range 0 70)]
              (set!
                source
                (str_cat.str-cat
                  source
                  "\n(define (fresh-"
                  (string.int->string index)
                  ") : i64 1)"))))]
        [delta : ast.AstDeclList (tc-module-carry-test-decls pools (& source))]
        [base : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job)
            (tc_core.tc-module-name-id-by-id module-id (ci.intern "kept"))
            (tc_core.tc-fn0 (I64)))]
        ;; The ordinary top-env keys are independent from the local overlay.
        [top : tc_core.TcTypeEnv
          (if (string.eq mode "nominal")
            (tc_core.tc-bind-id base (ci.intern "canonical-top-delta") (Bool))
            (match (tc_core.tc-extend-top-env-for-splice
              ctx
              base
              (& delta)
              "carry-owner"
              module-id)
              [(Ok env) env]
              [_ (io.panic "canonical top-env delta failed")]))]
        [home : arena.Arena (arena.current)]
        [scratch : arena.Arena (arena.make)]
        [seen : tc_i64_i64_map.Map (tc_i64_i64_map.with-capacity 4)]
        [_enter-old-view : unit
          (unsafe
            (arena.set! scratch))]
        [view : tc_core.TcTypeEnv
          (match (tc_core.macro-module-env-add-rows
            ctx
            base
            (&mut seen)
            (& old))
            [(Ok env) env]
            [_ (io.panic "initial module view failed")])]
        (when
          (string.eq mode "unresolved")
          (set!
            view
            (tc_core.tc-bind-id
              view
              (ci.intern "waiting")
              (Var (ci.intern "later.T")))))
        (when
          (string.eq mode "detached")
          (set! view (tc_core.tc-empty-env-with-job-state job)))
        (tc_core.tc-macro-module-env-cache-storage-ensure! state)
        (let
          [data : (MutPtr tc_core.TcMacroModuleEnvStateData)
            (tc_core.tc-macro-module-env-state-ptr state)]
          (unsafe
            (set! (deref data).macro-cache-store base.store)
            (set!
              (deref data).macro-cache-head
              (if (string.eq mode "head")
                (+ base.head 1)
                base.head))))
        (tc_core.tc-macro-module-env-cache-insert!
          state
          module-id
          (tc_core.tc-env-with-cache-layer-over-explicit view)
          (if (string.eq mode "pending")
            (ci.intern "later.T")
            -1)
          (tc_core.tc-macro-module-env-seen-own base (& seen))
          (if (string.eq mode "flat")
            0
            1))
        (when
          (string.eq mode "generation")
          (tc_core.tc-top-env-resolution-inputs-changed!))
        (when
          (string.eq mode "absent")
          (tc_core.tc-macro-module-env-cache-clear! state))
        (when
          (string.eq mode "store")
          (set! top (tc_core.tc-empty-env-with-job-state job)))
        (unless
          (string.eq mode "arena")
          (unsafe
            (arena.set! home)))
        (tc_core.macro-module-env-carry!
          ctx
          base
          top
          (& delta)
          "carry-owner"
          (if (string.eq mode "root")
            cbi.compiler-builtin-id-fix-empty
            module-id))
        (unsafe
          (arena.set! home))
        (unsafe
          (arena.destroy scratch))
        (let
          [data : tc_core.TcMacroModuleEnvStateData
            (tc_core.tc-macro-module-env-state-data state)]
          [carried? : bool
            (and
              (= data.macro-cache-store top.store)
              (= data.macro-cache-head top.head)
              (= data.macro-cache-len 1))]
          [expected-carry? : bool (< case-index 3)]
          (test.assert-true (= carried? expected-carry?) (string.copy mode))
          (when
            carried?
            (let
              [actual : tc_core.TcTypeEnv (array-ref data.macro-cache-values 0)]
              [expected : tc_core.TcTypeEnv
                (tc-module-carry-test-rebuild ctx top (& old) (& delta))]
              [names
                (array
                  (ci.intern "kept")
                  (ci.intern "fresh")
                  (ci.intern "missing")
                  (tc_core.tc-module-name-id-by-id
                    module-id
                    (ci.intern "fresh")))]
              (for [index (iterator.range 0 (array-length names))]
                (test.assert-true
                  (tc-module-carry-test-lookup-equal?
                    actual
                    expected
                    (array-ref names index))
                  (string.copy mode)))
              (let
                [continued : (& data tc_i64_i64_map.Map)
                  (& (array-ref data.macro-cache-seen 0))]
                (test.assert-true
                  (not
                    (tc_core.macro-module-env-splice-fresh?
                      ctx
                      continued
                      (& delta)))
                  "continued names survive scratch retirement"))
              ;; The first carry retires the scratch-owned overlay. Each
              ;; later carry must preserve that view and every intervening
              ;; top delta, rather than copying the old module again.
              (let
                [all-rows : ast.AstDeclList
                  (ast.ast-decl-list-with-capacity
                    (+
                      (ast.ast-decl-list-len (& old))
                      (ast.ast-decl-list-len (& delta))
                      3))]
                [names (array "carried-0" "carried-1" "carried-2")]
                (ast.ast-decl-list-append-from (&mut all-rows) (& old) 0)
                (ast.ast-decl-list-append-from (&mut all-rows) (& delta) 0)
                (for [pass (iterator.range 0 3)]
                  (let
                    [name : (& names str) (& (array-ref names pass))]
                    [source : String
                      (str_cat.str-cat
                        "(unsafe (define ("
                        (string.copy name)
                        ") : i64 7))")]
                    [next-rows : ast.AstDeclList
                      (tc-module-carry-test-decls pools (& source))]
                    [next-top : tc_core.TcTypeEnv
                      (match (tc_core.tc-extend-top-env-for-splice
                        ctx
                        top
                        (& next-rows)
                        "carry-owner"
                        module-id)
                        [(Ok value) value]
                        [_ (io.panic "continued top delta failed")])]
                    (tc_core.macro-module-env-carry!
                      ctx
                      top
                      next-top
                      (& next-rows)
                      "carry-owner"
                      module-id)
                    (let
                      [continued : tc_core.TcMacroModuleEnvStateData
                        (tc_core.tc-macro-module-env-state-data state)]
                      [expected : tc_core.TcTypeEnv
                        (tc-module-carry-test-rebuild
                          ctx
                          next-top
                          (& all-rows)
                          (& next-rows))]
                      [keys
                        (array
                          (ci.intern "kept")
                          (ci.intern "fresh")
                          (tc_core.tc-module-name-id-by-id
                            module-id
                            (ci.intern "shadow"))
                          (ci.intern "carried-0")
                          (ci.intern "carried-1")
                          (ci.intern "carried-2")
                          (tc_core.tc-module-name-id-by-id
                            module-id
                            (ci.intern (string.copy name))))]
                      (test.assert-true
                        (and
                          (= continued.macro-cache-head next-top.head)
                          (= continued.macro-cache-len 1)
                          (= (array-ref continued.macro-cache-carry-state 0) 2))
                        "owned view continues across repeated deltas")
                      (for [key (iterator.range 0 (array-length keys))]
                        (test.assert-true
                          (tc-module-carry-test-lookup-equal?
                            (array-ref continued.macro-cache-values 0)
                            expected
                            (array-ref keys key))
                          "continued lookup and unsafe marker match rebuild")))
                    (ast.ast-decl-list-append-from
                      (&mut all-rows)
                      (& next-rows)
                      0)
                    (set! top next-top)))
                (let
                  [boundary-cases
                    (array "qualified-local" "unresolved-top" "detached-top")]
                  (for [boundary
                    (iterator.range 0 (array-length boundary-cases))]
                    (let
                      [next-rows : ast.AstDeclList
                        (tc-module-carry-test-decls
                          pools
                          "(define (shadow) : i64 42)")]
                      [next-top : tc_core.TcTypeEnv
                        (match (tc_core.tc-extend-top-env-for-splice
                          ctx
                          top
                          (& next-rows)
                          "carry-owner"
                          module-id)
                          [(Ok value) value]
                          [_ (io.panic "rejected top delta failed")])]
                      (let
                        [data : tc_core.TcMacroModuleEnvStateData
                          (tc_core.tc-macro-module-env-state-data state)]
                        (test.assert-true
                          (tc_i64_i64_map.contains?
                            (& (array-ref data.macro-cache-seen 0))
                            (tc_core.tc-module-name-id-by-id
                              module-id
                              (ci.intern "shadow")))
                          "collision fixture uses the exact qualified top key"))
                      (cond
                        [(= boundary 1)
                          (set!
                            next-top
                            (tc_core.tc-bind-id
                              next-top
                              (ci.intern "waiting-top")
                              (Var (ci.intern "later.T"))))]
                        [(= boundary 2)
                          (set!
                            next-top
                            (tc_core.tc-empty-env-with-job-state job))]
                        [else unit])
                      (tc_core.macro-module-env-carry!
                        ctx
                        top
                        next-top
                        (& next-rows)
                        "carry-owner"
                        module-id)
                      (test.assert-true
                        (=
                          (tc_core.tc-macro-module-env-state-data state).macro-cache-head
                          top.head)
                        (string.copy (& (array-ref boundary-cases boundary)))))))))))
        (tc_core.tc-job-state-retire-owned-storage! job)
        (unsafe
          (ast.ast-node-pool-context-install! installed))
        (ast.ast-node-pool-context-destroy-storage! pools)))))

(define (tc-hygiene-span-line?
  [pools : ast.AstNodePoolContext]
  [id : i64]
  [canonical? : bool]
  [line : i64]) : bool
  (match (if canonical?
    (ast_tests.ast-node-pool-context-expr-canonical-span pools id)
    (ast.ast-node-pool-context-expr-view-span pools id))
    [(Some span) (= (ast.ast-source-span-start-line span) line)]
    [_ false]))

(define (tc-hygiene-span-case? [mode : (& mode str)] [prefix : i64]) : bool
  (let
    [previous : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [home : arena.Arena (arena.current)]
    [owner : arena.Arena (arena.make)]
    [scratch : arena.Arena (arena.make)]
    [_enter : unit
      (unsafe
        (arena.set! owner))]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 1 1)]
    [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [state : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job)]
    [nested? : bool (string.eq mode "nested")]
    [alternate? : bool (or nested? (string.eq mode "alternate"))]
    [expansion? : bool (string.eq mode "expansion")]
    [captured-child? : bool (or expansion? (string.eq mode "captured-child"))]
    [shared? : bool (string.eq mode "shared-root")]
    [copy? : bool
      (or (string.eq mode "captured-root") (string.eq mode "invalid-floor"))]
    [rename? : bool (string.eq mode "rename")]
    [base : i64 -1]
    [captured-view : i64 -1]
    [name : i64 -1]
    [renamed : i64 -1]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (unless
      alternate?
      (for [index (iterator.range 0 prefix)]
        (let
          [literal : i64
            (ast.ast-node-pool-context-expr-push
              pools
              (Literal (ast.ast-lit-int index)))]
          (ast.ast-expr-source-view-with-pools
            pools
            literal
            (ast.ast-source-span (+ index 10) 1 (+ index 10) 2)))))
    (when
      captured-child?
      (set!
        base
        (ast.ast-node-pool-context-expr-push
          pools
          (Literal (ast.ast-lit-int 7))))
      (set!
        captured-view
        (ast.ast-expr-source-view-with-pools
          pools
          base
          (ast.ast-source-span 1 1 1 2))))
    (tc_core.macro-hygiene-produced-eval-start-with-pools! state pools)
    (when
      rename?
      (let
        [source : i64 (ci.intern "owned-span-original")]
        [source-state : ci.InternCompatState
          (ci.intern-compat-state-capture-active)]
        [_bind : unit
          (tc_core.tc-macro-state-bind-source-names!
            state
            (ci.intern-source-name-session-handle-from-state source-state))]
        (set!
          name
          (cis.intern-template-source-identity-raw
            (cis.intern-structural-session-template-source-identity
              (tc_core.tc-macro-state-structural-session state)
              source)))
        (set! renamed (ci.intern "owned-span-renamed"))))
    (unless
      captured-child?
      (set!
        base
        (ast.ast-node-pool-context-expr-push
          pools
          (if rename?
            (Var name)
            (Literal (ast.ast-lit-int 7))))))
    (when
      alternate?
      (let
        [_canonical : i64
          (ast.ast-expr-source-view-with-pools
            pools
            base
            (ast.ast-source-span 1 1 1 2))]
        unit)
      (for [index (iterator.range 0 prefix)]
        (ast.ast-expr-source-view-with-pools
          pools
          base
          (ast.ast-source-span (+ index 100) 1 (+ index 100) 2))))
    (let
      [child : i64
        (if expansion?
          (ast.ast-node-pool-context-expr-push
            pools
            (MacroExpansion captured-view 0 0))
          (if nested?
            (ast.ast-expr-source-view-with-pools
              pools
              base
              (ast.ast-source-span 3 1 3 2))
            base))]
      [view : i64
        (ast.ast-expr-source-view-with-pools
          pools
          child
          (ast.ast-source-span 2 1 2 2))]
      [root : i64
        (if shared?
          (let
            [items : ast.AstExprList (ast.ast-expr-list-new)]
            (ast.ast-expr-list-push (&mut items) view)
            (ast.ast-expr-list-push (&mut items) view)
            (ast.ast-node-pool-context-expr-push pools (Begin items)))
          view)]
      (when
        copy?
        (tc_core.macro-hygiene-produced-eval-start-with-pools! state pools))
      (when
        (string.eq mode "invalid-floor")
        (unsafe
          (set!
            (deref (tc_core.tc-macro-hygiene-produced-state-ptr state)).floor
            (+ (ast.ast-node-pool-context-expr-len pools) 1))))
      (ast.ast-node-pool-context-publish-to-compat! pools)
      (let
        [before : i64 (ast.ast-node-pool-context-expr-len pools)]
        [respans : i64 (ast.ast-node-pool-context-expr-respan-count pools)]
        [env : tc_core.MacroHygieneEnv
          (tc_core.macro-hygiene-env-empty state pools)]
        [_bind : unit
          (when
            rename?
            (set! env (tc_core.macro-hygiene-env-bind-raw env name renamed)))]
        [context : tc_core.MacroHygieneContext
          (tc_core.MacroHygieneContext
            -1
            -1
            -1
            (tc_core.TcContext 0 (tc_core.TcJobState 0) 0 0 0 0 0))]
        [_scratch : unit
          (unsafe
            (arena.set! scratch))]
        [result
          : i64
          ;; Compound child lists live in the output owner, as at the real
          ;; expansion boundary. Scalar span commits also tolerate scratch.
          ;; One `in-arena` per arm: an `if` choosing between the two
          ;; move-only handles would move `owner` before it is reinstalled.
          (if shared?
            (in-arena
              owner
              (unsafe
                ;; unsafe: installs global AST pool state; replaced before this arena ends
                (tc_core.macro-hygiene-produced-expr root env context 0)))
            (in-arena
              scratch
              (unsafe
                ;; unsafe: installs global AST pool state; replaced before this arena ends
                (tc_core.macro-hygiene-produced-expr root env context 0))))]
        [_leave : unit
          (unsafe
            (arena.set! owner))]
        [_retire : unit
          (unsafe
            (arena.destroy scratch))]
        [out-view : i64
          (if shared?
            (match (ast.ast-node-pool-context-expr-get pools result)
              [(Begin items) (ast.ast-expr-list-get (& items) 0 -1)]
              [_ -1])
            result)]
        [out-child : i64
          (tc_core.tc-expr-span-wrapper-inner (& pools) out-view)]
        [ok : bool
          (and
            (if copy?
              (>= result before)
              (= result root))
            (if shared?
              (>= out-view before)
              (= out-view result))
            (=
              (ast.ast-node-pool-context-expr-source-owner pools out-view)
              out-view)
            (tc-hygiene-span-line? pools out-view false 2)
            (tc-hygiene-span-line?
              pools
              out-child
              true
              (if (or expansion? alternate?)
                1
                2))
            (=
              (ast.ast-node-pool-context-expr-respan-count pools)
              (+
                respans
                (if nested?
                  2
                  (if (or expansion? alternate?)
                    1
                    0))))
            (if nested?
              (and
                (= out-child child)
                (=
                  (ast.ast-node-pool-context-expr-source-owner pools child)
                  child)
                (tc-hygiene-span-line? pools child false 3))
              true)
            (if (or copy? shared?)
              (= (ast.ast-node-pool-context-expr-source-owner pools view) view)
              true)
            (if captured-child?
              (and
                (=
                  (ast.ast-node-pool-context-expr-source-owner pools base)
                  captured-view)
                (tc-hygiene-span-line? pools base true 1))
              true)
            (if expansion?
              (match (ast.ast-node-pool-context-expr-get pools out-child)
                [(MacroExpansion inner _ _) (= inner captured-view)]
                [_ false])
              true)
            (if rename?
              (match (ast.ast-node-pool-context-expr-get pools out-child)
                [(Var actual) (= actual renamed)]
                [_ false])
              true)
            (ast.ast-node-pool-context-expr-span-oracle-ok? pools))]
        [unrelated : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (Literal (ast.ast-lit-int 99)))]
        [_unrelated-view : i64
          (ast.ast-expr-source-view-with-pools
            pools
            unrelated
            (ast.ast-source-span 99 1 99 2))]
        (set!
          ok
          (and
            ok
            (=
              (ast.ast-node-pool-context-expr-source-owner pools out-view)
              out-view)
            (tc-hygiene-span-line? pools out-view false 2)
            (ast.ast-node-pool-context-expr-span-oracle-ok? pools)))
        (tc_core.tc-job-state-retire-owned-storage! job)
        (unsafe
          (ast.ast-node-pool-context-install! previous))
        (ast.ast-node-pool-context-destroy-storage! pools)
        (unsafe
          (arena.set! home))
        (unsafe
          (arena.destroy owner))
        ok))))

(test
  tc-hygiene-owned-span
  (let
    [modes : (Array String 8)
      (array
        "owned"
        "captured-child"
        "captured-root"
        "shared-root"
        "expansion"
        "nested"
        "rename"
        "invalid-floor")]
    (for [index (iterator.range 0 (array-length modes))]
      (let
        [mode : (& modes str) (& (array-ref modes index))]
        (test.assert-true
          (tc-hygiene-span-case? mode 0)
          (str_cat.str-cat "hygiene span owner: " (string.copy mode)))))))

(test
  tc-hygiene-span-growth
  (let
    [prefixes : (Array i64 4) (array 0 62 63 64)]
    (for [index (iterator.range 0 (array-length prefixes))]
      (let
        [prefix : i64 (array-ref prefixes index)]
        (test.assert-true
          (tc-hygiene-span-case? "captured-child" prefix)
          (str_cat.str-cat
            "hygiene canonical growth: "
            (string.int->string prefix)))
        (test.assert-true
          (tc-hygiene-span-case? "alternate" prefix)
          (str_cat.str-cat
            "hygiene alternate growth: "
            (string.int->string prefix)))))))

(test
  tc-hygiene-span-interleaved-pools
  (let
    [previous : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 1 1)]
    [literal : i64
      (ast.ast-node-pool-context-expr-push pools (Literal (ast.ast-lit-int 42)))]
    [view : i64
      (ast.ast-expr-source-view-with-pools
        pools
        literal
        (ast.ast-source-span 42 1 42 2))]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (let
      [other-ok? : bool
        (and
          (tc-hygiene-span-case? "captured-child" 64)
          (tc-hygiene-span-case? "alternate" 64))]
      [restored : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      (test.assert-true
        (and
          other-ok?
          (= (ast.ast-node-pool-len) 2)
          (=
            (ast.ast-node-pool-context-expr-source-owner restored literal)
            view)
          (= (ast.ast-node-pool-context-expr-len pools) 2)
          (= (ast.ast-node-pool-context-expr-source-owner pools literal) view)
          (tc-hygiene-span-line? pools literal true 42)
          (tc-hygiene-span-line? pools view false 42)
          (ast.ast-node-pool-context-expr-span-oracle-ok? pools))
        "hygiene on another pool must preserve the installed owner"))
    (unsafe
      (ast.ast-node-pool-context-install! previous))
    (ast.ast-node-pool-context-destroy-storage! pools)))

;; Copies of core's walk-state field macros: a type named in a macro template
;; resolves where the macro expands, so core's own copies work only inside core.
(defmacro (tc-macro-walk-field [state : Expr] [field : Expr]) : Expr
  `(let
    [data : tc_core.TcMacroWalkStateData
      (tc_core.tc-macro-walk-state-data ,state)]
    (__tl-project-field data ,field)))

(defmacro (tc-macro-walk-set! [state : Expr] [field : Expr] [value : Expr]) : Expr
  `(let
    [data : tc_core.TcMacroWalkStateData
      (tc_core.tc-macro-walk-state-data ,state)]
    (__tl-project-set-field data ,field ,value)
    (tc_core.tc-macro-walk-state-data-set! ,state data)))

(defenum TcTypeHandleCacheLookup
  (Miss)
  (Hit i64))

(defenum TcTypeEnvLookupStep
  (Missing)
  (Miss tc_core.TcTypeEnv)
  (Found ast.AstType))

(defenum TcTypeEnvUnsafeLookupStep
  (Missing)
  (Miss tc_core.TcTypeEnv)
  (Found ast.AstType bool))

(defenum TcTypeEnvScopedMarkerLookup
  (Missing)
  (Found i64 ast.AstType i64 i64))

(define (tc-checked-let-binding-fact-count
  [state : tc_core.TcCheckedLetBindingFactState]) : i64
  (__tl-project-field
    (tc_core.tc-checked-let-binding-fact-state-data state)
    len))

(define (tc-checked-let-binding-facts-self-test) : bool
  (let
    [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [job-c : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [a : tc_core.TcCheckedLetBindingFactState
      (tc_core.tc-job-state-checked-let-binding-facts job-a)]
    [b : tc_core.TcCheckedLetBindingFactState
      (tc_core.tc-job-state-checked-let-binding-facts job-b)]
    [c : tc_core.TcCheckedLetBindingFactState
      (tc_core.tc-job-state-checked-let-binding-facts job-c)]
    [ordinary : tc_core.TcCheckedLetBindingTransition
      (tc_core.TcCheckedLetBindingTransition 1 -1)]
    [special : tc_core.TcCheckedLetBindingTransition
      (tc_core.TcCheckedLetBindingTransition 2 91)]
    (tc_core.tc-checked-let-binding-facts-begin! a true)
    (tc_core.tc-checked-let-binding-facts-begin! b true)
    (tc_core.tc-checked-let-binding-facts-begin! c true)
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! a 7)
    ;; Reused init ids and same-spelled bindings remain distinct by enclosing
    ;; body and ordinal. Re-recording the same proof does not grow the store.
    (tc_core.tc-checked-let-binding-fact-record! a 11 0 13 17 (I64) ordinary)
    (tc_core.tc-checked-let-binding-fact-record! a 12 0 13 17 (Bool) special)
    (tc_core.tc-checked-let-binding-fact-record! a 11 0 13 17 (I64) ordinary)
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! b 7)
    (tc_core.tc-checked-let-binding-fact-record! b 11 0 13 17 (I64) ordinary)
    ;; A conflicting contextual proof fails closed without altering job A.
    (tc_core.tc-checked-let-binding-fact-record! b 11 0 13 17 (Bool) ordinary)
    ;; Grow both retained containers while an unrelated scratch arena is
    ;; active, then destroy that scratch. Every fact and hashmap slot must
    ;; remain owned by the fact generation and storage stays one entry per
    ;; successful binding.
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! c 19)
    (let
      [scratch : i64 (arena.tl_arena_make)]
      (in-arena
        (unsafe
          (arena.from-raw-handle scratch))
        (for [index (iterator.range 0 257)]
          (tc_core.tc-checked-let-binding-fact-record!
            c
            (+ 100 index)
            index
            (+ 200 index)
            (+ 300 index)
            (I64)
            ordinary)))
      (unsafe
        (arena.tl_arena_destroy scratch)))
    (let
      [initial : bool
        (and
          (= (tc-checked-let-binding-fact-count a) 2)
          (= (tc-checked-let-binding-fact-count b) 1)
          (match (tc_core.tc-checked-let-binding-fact-lookup a 7 11 0 13 17)
            [(Hit (I64) transition)
              (tc_core.tc-checked-let-binding-transition-eq?
                transition
                ordinary)]
            [_ false])
          (match (tc_core.tc-checked-let-binding-fact-lookup a 7 12 0 13 17)
            [(Hit (Bool) transition)
              (tc_core.tc-checked-let-binding-transition-eq? transition special)]
            [_ false])
          (match (tc_core.tc-checked-let-binding-fact-lookup a 8 11 0 13 17)
            [(Missing) true]
            [_ false])
          (match (tc_core.tc-checked-let-binding-fact-lookup b 7 11 0 13 17)
            [(Inconsistent) true]
            [_ false])
          (= (tc-checked-let-binding-fact-count c) 257)
          (match (tc_core.tc-checked-let-binding-fact-lookup
            c
            19
            356
            256
            456
            556)
            [(Hit (I64) transition)
              (tc_core.tc-checked-let-binding-transition-eq?
                transition
                ordinary)]
            [_ false]))]
      (tc_core.tc-checked-let-binding-facts-finish! a)
      (tc_core.tc-checked-let-binding-facts-finish! b)
      (tc_core.tc-checked-let-binding-facts-finish! c)
      (let
        [cleared : bool
          (and
            (= (tc-checked-let-binding-fact-count a) 0)
            (not (tc_core.tc-checked-let-binding-facts-enabled? a))
            (match (tc_core.tc-checked-let-binding-fact-lookup a 7 11 0 13 17)
              [(Missing) true]
              [_ false]))]
        ;; A second generation must not see the first generation's keys.
        (tc_core.tc-checked-let-binding-facts-begin! a true)
        (tc_core.tc-checked-let-binding-facts-set-current-declaration! a 8)
        (tc_core.tc-checked-let-binding-fact-record!
          a
          11
          0
          13
          17
          (Bool)
          ordinary)
        (let
          [reused : bool
            (and
              (match (tc_core.tc-checked-let-binding-fact-lookup a 7 11 0 13 17)
                [(Missing) true]
                [_ false])
              (match (tc_core.tc-checked-let-binding-fact-lookup a 8 11 0 13 17)
                [(Hit (Bool) _) true]
                [_ false]))]
          (tc_core.tc-checked-let-binding-facts-finish! a)
          (and initial cleared reused))))))

(cfg
  test
  (test
    tc-checked-let-binding-facts-identity-reset
    (unless
      (tc-checked-let-binding-facts-self-test)
      (io.panic "typecheck: checked let-binding fact identity/reset failed"))))

(cfg
  test
  (test
    tc-checked-let-binding-facts-frozen-consumer
    (let
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [facts : tc_core.TcCheckedLetBindingFactState
        (tc_core.tc-job-state-checked-let-binding-facts job)]
      [module-a : i64 (ci.intern "checked-let-module-a")]
      [module-b : i64 (ci.intern "checked-let-module-b")]
      [decl-body-id : i64 (ast.ast-node-push (Literal (ast.ast-lit-int 0)))]
      [decl : ast.AstDecl
        (ast.ast-decl-def-fn-id
          (ci.intern "checked-let-function")
          (ast.ast-param-list-new)
          (I64)
          decl-body-id)]
      [transition : tc_core.TcCheckedLetBindingTransition
        (tc_core.TcCheckedLetBindingTransition 0 -1)]
      (tc_core.tc-checked-let-binding-facts-begin! facts false)
      (test.assert-true
        (not (tc_core.tc-checked-let-binding-facts-complete-required? facts))
        "lowering consumers preserve trusted surface hydration")
      (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 7)
      (tc_core.tc-checked-let-binding-facts-record-declaration!
        facts
        module-a
        (& decl))
      (tc_core.tc-checked-let-binding-fact-record!
        facts
        11
        0
        13
        17
        (I64)
        transition)
      (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 19)
      (tc_core.tc-checked-let-binding-facts-record-declaration!
        facts
        module-b
        (& decl))
      (tc_core.tc-checked-let-binding-fact-record!
        facts
        11
        0
        13
        17
        (Bool)
        transition)
      (test.assert-true
        (and
          (=
            (tc_core.tc-checked-let-binding-facts-declaration-ordinal
              facts
              module-a
              (& decl))
            7)
          (=
            (tc_core.tc-checked-let-binding-facts-declaration-ordinal
              facts
              module-b
              (& decl))
            19))
        "source declaration identity survives pruning and module changes")
      (test.assert-true
        (and
          (match (tc_core.tc-checked-let-binding-fact-lookup facts 7 11 0 13 17)
            [(Hit (I64) _) true]
            [_ false])
          (match (tc_core.tc-checked-let-binding-fact-lookup
            facts
            19
            11
            0
            13
            17)
            [(Hit (Bool) _) true]
            [_ false]))
        "shared body nodes retain each declaration's checked type")
      (let
        [wrapped : ast.AstDecl
          (Unsafe
            (box
              (ast.ast-decl-def-fn-id
                (ci.intern "checked-let-function")
                (ast.ast-param-list-new)
                (I64)
                decl-body-id)))]
        (test.assert-true
          (=
            (tc_core.tc-checked-let-binding-facts-declaration-ordinal
              facts
              module-b
              (& wrapped))
            19)
          "unsafe wrappers preserve source declaration identity"))
      (tc_core.tc-checked-let-binding-facts-record-declaration!
        facts
        module-a
        (& decl))
      (test.assert-true
        (=
          (tc_core.tc-checked-let-binding-facts-declaration-ordinal
            facts
            module-a
            (& decl))
          -1)
        "ambiguous source names require inference")
      (let
        [scratch : i64 (arena.tl_arena_make)]
        (in-arena
          (unsafe
            (arena.from-raw-handle scratch))
          (for [index (iterator.range 0 257)]
            (tc_core.tc-checked-let-binding-facts-set-current-declaration!
              facts
              index)
            (tc_core.tc-checked-let-binding-facts-record-declaration!
              facts
              (+ 100000 index)
              (& decl))))
        (unsafe
          (arena.tl_arena_destroy scratch)))
      (for [index (iterator.range 0 257)]
        (test.assert-true
          (=
            (tc_core.tc-checked-let-binding-facts-declaration-ordinal
              facts
              (+ 100000 index)
              (& decl))
            index)
          "grown declaration map survives scratch teardown"))
      (tc_core.tc-checked-let-binding-facts-freeze! facts)
      (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 7)
      (tc_core.tc-checked-let-binding-facts-record-declaration!
        facts
        module-b
        (& decl))
      (tc_core.tc-checked-let-binding-fact-record!
        facts
        11
        0
        13
        17
        (Bool)
        transition)
      (test.assert-true
        (and
          (match (tc_core.tc-checked-let-binding-fact-lookup facts 7 11 0 13 17)
            [(Hit (I64) _) true]
            [_ false])
          (=
            (tc_core.tc-checked-let-binding-facts-declaration-ordinal
              facts
              module-b
              (& decl))
            19))
        "lowering queries cannot overwrite checked facts")
      (tc_core.tc-checked-let-binding-facts-finish! facts)
      (test.assert-true
        (=
          (tc_core.tc-checked-let-binding-facts-declaration-ordinal
            facts
            module-b
            (& decl))
          -1)
        "released generations retain no source identity"))))

;; Freezing copies the live facts, their persisted types and both maps into a
;; fresh generation, dropping the doubling history of the array and maps.
(test
  checked-binary-facts-distinguish-roles-and-declarations
  (let
    [pools (ast.ast-node-pool-context-new-with-capacities 2048 8)]
    [ctx
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools)]
    [facts
      (tc_core.tc-job-state-checked-let-binding-facts
        (tc_core.tc-context-job-state ctx))]
    [left
      (ast.ast-node-pool-context-expr-push pools (Var (ci.intern "operand-a")))]
    [right
      (ast.ast-node-pool-context-expr-push pools (Var (ci.intern "operand-b")))]
    [filler (ci.intern "filler")]
    [op : ast.AstBinOp (Add)]
    [expr : ast.AstExpr (Binary op left right)]
    [i32-tag (tc_core.tc-checked-binary-scalar-tag (& (ast.AstType.I32)))]
    [i64-tag (tc_core.tc-checked-binary-scalar-tag (& (ast.AstType.I64)))]
    (for [_index (iterator.range 2 1025)]
      (ast.ast-node-pool-context-expr-push pools (Var filler)))
    (tc_core.tc-checked-let-binding-facts-begin! facts false)
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 7)
    (tc_core.tc-checked-binary-fact-record!
      ctx
      (& expr)
      (& op)
      0
      (& (I64))
      (& (I64))
      (& (I64)))
    (tc_core.tc-checked-binary-fact-record!
      ctx
      (& expr)
      (& op)
      i32-tag
      (& (I32))
      (& (I32))
      (& (I32)))
    ;; These two left IDs start in the same bucket before growth. Record
    ;; both, and poison one lane before enough new keys arrive to rehash.
    (tc_core.tc-checked-binary-fact-record!
      ctx
      (& (Binary op (+ left 1024) right))
      (& op)
      0
      (& (I64))
      (& (I64))
      (& (I64)))
    (tc_core.tc-checked-binary-fact-record!
      ctx
      (& (Binary op (+ left 2) right))
      (& op)
      0
      (& (I64))
      (& (I64))
      (& (I64)))
    (tc_core.tc-checked-binary-fact-record!
      ctx
      (& (Binary op (+ left 2) right))
      (& op)
      0
      (& (I32))
      (& (I32))
      (& (I32)))
    (for [index (iterator.range 3 513)]
      (tc_core.tc-checked-binary-fact-record!
        ctx
        (& (Binary op (+ left index) right))
        (& op)
        0
        (& (I64))
        (& (I64))
        (& (I64))))
    (tc_core.tc-checked-binary-fact-record!
      ctx
      (& (Binary op (+ left 2) right))
      (& op)
      0
      (& (I64))
      (& (I64))
      (& (I64)))
    (unless
      (unsafe
        (=
          (array-length
            (deref (tc_core.tc-checked-let-binding-fact-state-view facts)).binary-facts)
          2048))
      (io.panic "checked binary facts did not grow past half capacity"))
    (tc_core.tc-checked-let-binding-facts-freeze! facts)
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 7)
    (unless
      (and
        (match (tc_core.tc-checked-binary-fact-types
          (tc_core.tc-checked-binary-fact-lookup ctx left right (& op) 0))
          [(TcBinOpTypes (I64) (I64) (I64)) true]
          [_ false])
        (match (tc_core.tc-checked-binary-fact-types
          (tc_core.tc-checked-binary-fact-lookup ctx left right (& op) i32-tag))
          [(TcBinOpTypes (I32) (I32) (I32)) true]
          [_ false])
        (=
          (tc_core.tc-checked-binary-fact-lookup ctx left right (& op) i64-tag)
          0)
        (=
          (tc_core.tc-checked-binary-fact-lookup
            ctx
            left
            right
            (& (ast.AstBinOp.Sub))
            0)
          0)
        (= (tc_core.tc-checked-binary-fact-lookup ctx right left (& op) 0) 0)
        (=
          (tc_core.tc-checked-binary-fact-lookup ctx (+ left 2) right (& op) 0)
          -1)
        (=
          (tc_core.tc-checked-binary-fact-lookup
            ctx
            (+ left 1024)
            right
            (& op)
            0)
          (tc_core.tc-checked-binary-fact-lookup ctx left right (& op) 0)))
      (io.panic
        "checked binary fact confused a role, expected type, operator or child"))
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 8)
    (unless
      (= (tc_core.tc-checked-binary-fact-lookup ctx left right (& op) 0) 0)
      (io.panic "checked binary fact crossed declarations"))
    (tc_core.tc-checked-let-binding-facts-finish! facts)))

(define (tc-checked-nominal-test-context
  [pools : ast.AstNodePoolContext]
  [job : tc_core.TcJobState]
  [source : (& str)]) : tc_core.TcContext
  (let
    [program (ast.ast-program (tc-module-carry-test-decls pools source))]
    [symbols
      (match (csym.build-compiler-symbols (& program))
        [(Ok value) value]
        [(Err message) (io.panic message)])]
    [registries
      (match (csym.build-compiler-registries-with-symbols
        (& program)
        (& symbols))
        [(Ok value) value]
        [(Err message) (io.panic message)])]
    (tc_core.tc-context-new-with-source-names-and-job-state
      program
      symbols
      registries
      ""
      cbi.compiler-builtin-id-fix-empty
      pools
      (ci.intern-source-name-session-capture-active-handle)
      job)))

(test
  inline-constructor-keeps-both-field-regions
  (let
    [pools (ast.ast-node-pool-context-capture-active)]
    [ctx
      (tc-checked-nominal-test-context
        pools
        (tc_core.tc-job-state-new)
        "(defstruct Pair (first i64) (second i64))")]
    [top-env
      (match (tc_core.tc-build-top-env ctx (tc_core.tc-context-program ctx))
        [(Ok env) env]
        [(Err message) (io.panic message)])]
    [outer (ci.intern "outer")]
    [inner (ci.intern "inner")]
    [scratch (ci.intern (tc_core.tc-scratch-region-name-prefix))]
    [scalar : ast.AstType ast.AstType.I64]
    [scope
      (tc_core.tc-push-region-id
        (tc_core.tc-push-region-id
          (tc_core.tc-push-region-id top-env outer)
          inner)
        scratch)]
    [x-env
      (tc_core.tc-bind-id
        scope
        (ci.intern "x")
        (ast.ast-ty-region outer (& scalar)))]
    [env
      (tc_core.tc-bind-id
        x-env
        (ci.intern "y")
        (ast.ast-ty-region inner (& scalar)))]
    [call
      (match (parser.parse-ast-expr-with-pools
        (parser.compiler-parse-dispatch-env)
        pools
        (macro-output-source-sexpr "(Pair x y)"))
        [(Ok value) value]
        [(Err _) (io.panic "pair constructor must parse")])]
    (match (tc_core.tc-expr-id ctx env call)
      [(Ok ty)
        (let
          [regions (tc_core.tc-type-collect-regions (& ty))]
          (unless
            (and
              (tc_core.tc-name-id-list-contains regions outer)
              (tc_core.tc-name-id-list-contains regions inner)
              (not (tc_core.tc-name-id-list-contains regions scratch)))
            (io.panic
              "inline pair must carry both field regions across scratch")))]
      [(Err message) (io.panic message)])))

(test
  ordinary-identity-call-keeps-active-result-region
  (let
    [pools (ast.ast-node-pool-context-capture-active)]
    [ctx
      (tc-checked-nominal-test-context
        pools
        (tc_core.tc-job-state-new)
        "(defstruct Small (value i64))\n(define (identity [x : Small]) : Small x)")]
    [top-env
      (match (tc_core.tc-build-top-env ctx (tc_core.tc-context-program ctx))
        [(Ok env) env]
        [(Err message) (io.panic message)])]
    [region (ci.intern (tc_core.tc-scratch-region-name-prefix))]
    [small (tc_core.tc-resolve-type ctx (ast.AstType.Var (ci.intern "Small")))]
    [env
      (tc_core.tc-push-region-id
        (tc_core.tc-bind-id
          top-env
          (ci.intern "x")
          (ast.ast-ty-region region (& small)))
        region)]
    [call
      (match (parser.parse-ast-expr-with-pools
        (parser.compiler-parse-dispatch-env)
        pools
        (macro-output-source-sexpr "(identity x)"))
        [(Ok value) value]
        [(Err _) (io.panic "identity call must parse")])]
    (match (tc_core.tc-expr-id ctx env call)
      [(Ok (Region owner inner))
        (unless
          (and
            (= owner region)
            (tc_core.tc-type-eq (ast.ty-node-get inner) small))
          (io.panic "identity call changed result region or type"))]
      [(Err message) (io.panic message)]
      [_ (io.panic "identity call must retain the active result region")])))

;; #10788: a plain Copy result has no allocation in the active arena at any
;; size, so a three-word constructor or argument-free call takes no tag.
(test
  plain-copy-results-take-no-active-region
  (let
    [pools (ast.ast-node-pool-context-capture-active)]
    [ctx
      (tc-checked-nominal-test-context
        pools
        (tc_core.tc-job-state-new)
        "(defstruct Triple (a i64) (b i64) (c i64))\n(define (make) : Triple (Triple 1 2 3))")]
    [top-env
      (match (tc_core.tc-build-top-env ctx (tc_core.tc-context-program ctx))
        [(Ok env) env]
        [(Err message) (io.panic message)])]
    [env (tc_core.tc-push-region-id top-env (ci.intern "phase"))]
    [constructor
      (match (parser.parse-ast-expr-with-pools
        (parser.compiler-parse-dispatch-env)
        pools
        (macro-output-source-sexpr "(Triple 1 2 3)"))
        [(Ok value) value]
        [(Err _) (io.panic "triple constructor must parse")])]
    [call
      (match (parser.parse-ast-expr-with-pools
        (parser.compiler-parse-dispatch-env)
        pools
        (macro-output-source-sexpr "(make)"))
        [(Ok value) value]
        [(Err _) (io.panic "make call must parse")])]
    (match (tc_core.tc-expr-id ctx env constructor)
      [(Ok ty)
        (unless
          (tc_core.tc-name-id-list-empty?
            (tc_core.tc-type-collect-regions (& ty)))
          (io.panic "plain triple constructor must not carry the active region"))]
      [(Err message) (io.panic message)])
    (match (tc_core.tc-expr-id ctx env call)
      [(Ok ty)
        (unless
          (tc_core.tc-name-id-list-empty?
            (tc_core.tc-type-collect-regions (& ty)))
          (io.panic "plain triple call result must not carry the active region"))]
      [(Err message) (io.panic message)])))

(test
  raw-field-store-retargets-unspanned-variant
  (let
    [pools (ast.ast-node-pool-context-capture-active)]
    [job (tc_core.tc-job-state-new)]
    [ctx
      (tc-checked-nominal-test-context
        pools
        job
        "(defenum A (Empty))\n(defenum B (Empty))\n(defstruct Holder (state A))")]
    [top-env
      (match (tc_core.tc-build-top-env ctx (tc_core.tc-context-program ctx))
        [(Ok env) env]
        [(Err message) (io.panic message)])]
    [macro-state (tc_core.tc-context-macro-state ctx)]
    [pointer (ci.intern "p")]
    [holder
      (tc_core.tc-resolve-type ctx (ast.AstType.Var (ci.intern "Holder")))]
    [env
      (tc_core.tc-enter-unsafe
        (tc_core.tc-bind-id
          top-env
          pointer
          (ast.ast-ty-mut-ptr-with-pools pools (& holder))))]
    ;; Build `(set! (. (deref p) state) Empty)` with a direct, unspanned RHS.
    [receiver
      (ast.ast-expr-box-take-with-pools
        pools
        (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var pointer)))]
    [value
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Var (ci.intern "Empty")))]
    [store
      (ast.ast-expr-struct-set-id-with-pools
        pools
        receiver
        (ci.intern "state")
        value)]
    (tc_core.tc-hygiene-reset-active-top-env! macro-state top-env)
    (match (tc_core.tc-expr-id ctx env store)
      [(Ok (Unit)) unit]
      [(Err message) (io.panic message)]
      [_ (io.panic "raw field store must have type unit")])
    (match (tc_core.tc-context-expr-get ctx value)
      [(Var name)
        (unless
          (=
            (tc_core.macro-hygiene-global-source-name-id-or
              (tc_core.tc-context-structural-session ctx)
              name
              name)
            (ci.intern "A.Empty"))
          (io.panic "raw field store did not retarget Empty to A.Empty"))]
      [_ (io.panic "raw field store changed the variant expression form")])
    (tc_core.tc-hygiene-clear-active-top-env! macro-state)))

(test
  checked-nominal-facts-reject-replaced-symbol-owners
  (let
    [pools (ast.ast-node-pool-context-capture-active)]
    [job (tc_core.tc-job-state-new)]
    [struct-ctx
      (tc-checked-nominal-test-context
        pools
        job
        "(defstruct CheckedOwner (x i64))")]
    [enum-ctx
      (tc-checked-nominal-test-context
        pools
        job
        "(defenum CheckedOwner (Empty))")]
    [facts (tc_core.tc-job-state-checked-let-binding-facts job)]
    [name (ci.intern "CheckedOwner")]
    (tc_core.tc-checked-let-binding-facts-begin! facts false)
    (match (tc_core.tc-resolve-type-rebuild struct-ctx (Var name))
      [(Struct _) unit]
      [_ (io.panic "checked nominal fixture did not resolve its struct")])
    (tc_core.tc-checked-let-binding-facts-freeze! facts)
    ;; Reset the older name-to-handle cache so the fallback sees the new map.
    (tc_core.tc-resolve-type-name-cache-reset-for-state!
      (tc_core.tc-job-state-nominal-cache job))
    (match (tc_core.tc-resolve-type-rebuild enum-ctx (Var name))
      [(Enum _) unit]
      [_ (io.panic "checked nominal fact crossed symbol map owners")])
    (tc_core.tc-checked-let-binding-facts-begin! facts false)
    (tc_core.tc-resolve-type-name-cache-reset-for-state!
      (tc_core.tc-job-state-nominal-cache job))
    (tc_core.tc-resolve-type-rebuild struct-ctx (Var name))
    (tc_core.tc-resolve-type-name-cache-reset-for-state!
      (tc_core.tc-job-state-nominal-cache job))
    (tc_core.tc-resolve-type-rebuild enum-ctx (Var name))
    (tc_core.tc-resolve-type-name-cache-reset-for-state!
      (tc_core.tc-job-state-nominal-cache job))
    (tc_core.tc-resolve-type-rebuild struct-ctx (Var name))
    (tc_core.tc-checked-let-binding-facts-freeze! facts)
    (unsafe
      (let
        [data (tc_core.tc-checked-let-binding-fact-state-view facts)]
        [fact
          (tc_core.tc-checked-nominal-fact-slot
            (ptr-cast
              (__tl_array-data (deref data).nominal-facts)
              : (Ptr tc_core.TcCheckedNominalFact))
            (- (array-length (deref data).nominal-facts) 1)
            struct-ctx.module-id
            struct-ctx.type-module-id
            name)]
        (unless
          (= (deref fact).tag -1)
          (io.panic "checked nominal disagreement became usable again"))))
    (tc_core.tc-checked-let-binding-facts-finish! facts)))

(test
  tc-checked-let-binding-facts-freeze-compacts
  (let
    [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [facts : tc_core.TcCheckedLetBindingFactState
      (tc_core.tc-job-state-checked-let-binding-facts job)]
    [transition : tc_core.TcCheckedLetBindingTransition
      (tc_core.TcCheckedLetBindingTransition 0 -1)]
    [func-ty : ast.AstType
      (ast.ast-ty-func
        (ast.ast-type-cons (& (I64)) (& (ast.ast-type-list-new)))
        (& (Bool)))]
    (tc_core.tc-checked-let-binding-facts-begin! facts false)
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 3)
    (for [index (iterator.range 0 1000)]
      (tc_core.tc-checked-let-binding-fact-record!
        facts
        index
        0
        13
        17
        (if (= (% index 2) 0)
          (deref (& func-ty))
          (I64))
        transition))
    (let
      [before : i64
        (alloc_profile.compiler-allocation-profile-arena-bump-bytes
          (tc_core.tc-checked-let-binding-fact-state-data facts).payload-arena)]
      [_freeze : unit (tc_core.tc-checked-let-binding-facts-freeze! facts)]
      [after : i64
        (alloc_profile.compiler-allocation-profile-arena-bump-bytes
          (tc_core.tc-checked-let-binding-fact-state-data facts).payload-arena)]
      (test.assert-true (< after before) "freezing drops the growth history")
      (for [index (iterator.range 0 1000)]
        (test.assert-true
          (match (tc_core.tc-checked-let-binding-fact-lookup
            facts
            3
            index
            0
            13
            17)
            [(Hit ty _)
              (ast.ast-type-eq?
                ty
                (if (= (% index 2) 0)
                  (deref (& func-ty))
                  (I64)))]
            [_ false])
          "every compacted fact keeps its checked type")))
    (tc_core.tc-checked-let-binding-facts-finish! facts)))

(test
  tc-checked-let-binding-facts-region-conflict
  (let
    [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [facts : tc_core.TcCheckedLetBindingFactState
      (tc_core.tc-job-state-checked-let-binding-facts job)]
    [inner : i64 (ast.ast-node-pool-reader-type-push (& (String)))]
    [transition : tc_core.TcCheckedLetBindingTransition
      (tc_core.TcCheckedLetBindingTransition 0 -1)]
    (tc_core.tc-checked-let-binding-facts-begin! facts true)
    (tc_core.tc-checked-let-binding-facts-set-current-declaration! facts 7)
    (tc_core.tc-checked-let-binding-fact-record!
      facts
      11
      0
      13
      17
      (Region 77 inner)
      transition)
    (tc_core.tc-checked-let-binding-fact-record!
      facts
      11
      0
      13
      17
      (Region 78 inner)
      transition)
    (tc_core.tc-checked-let-binding-fact-record!
      facts
      12
      0
      13
      17
      (Bool)
      transition)
    (test.assert-true
      (match (tc_core.tc-checked-let-binding-fact-lookup facts 7 11 0 13 17)
        [(Inconsistent) true]
        [_ false])
      "different allocation regions are conflicting checked proofs")
    (test.assert-true
      (match (tc_core.tc-checked-let-binding-fact-lookup facts 7 12 0 13 17)
        [(Hit (Bool) _) true]
        [_ false])
      "a conflicting proof cannot disable an unrelated binding")
    (tc_core.tc-checked-let-binding-facts-finish! facts)))

(define (tc-job-state-set-topenv-membership-enabled!
  [state : tc_core.TcJobState]
  [enabled : bool]) : unit
  (let
    [membership : tc_core.TcTopEnvMembershipState
      (tc_core.tc-job-state-topenv-membership state)]
    [data : tc_core.TcTopEnvMembershipStateData
      (tc_core.tc-topenv-membership-state-data membership)]
    (set! data.accelerator-enabled enabled)
    (tc_core.tc-topenv-membership-state-data-set! membership data)))

(define (tc-job-state-set-thread-name-kind-enabled!
  [state : tc_core.TcJobState]
  [enabled : bool]) : unit
  (let
    [thread-state : tc_core.TcThreadNameKindState
      (tc_core.tc-job-state-thread-name-kind state)]
    [data : tc_core.TcThreadNameKindStateData
      (tc_core.tc-thread-name-kind-state-data thread-state)]
    (set! data.accelerator-enabled enabled)
    (tc_core.tc-thread-name-kind-state-data-set! thread-state data)))

(define (tc-body-state-new-with-job-state [job-state : tc_core.TcJobState]) : tc_core.TcBodyState
  (tc_core.tc-body-state-new-with-job-state-and-source-names
    job-state
    (ci.intern-source-name-session-capture-active-handle)))

(define (tc-body-state-new) : tc_core.TcBodyState
  (tc-body-state-new-with-job-state (tc_core.tc-serial-job-state)))

(define (tc-body-state-storage-arena-value [state : tc_core.TcBodyState]) : i64
  (__tl-project-field
    (tc_core.tc-body-state-data-value state)
    type-fact-storage-arena))

(define (tc-body-state-type-fact-capacity [state : tc_core.TcBodyState]) : i64
  (array-length
    (__tl-project-field
      (tc_core.tc-body-state-data-value state)
      type-fact-types)))

(define (tc-body-state-early-exit-source-limit [state : tc_core.TcBodyState]) : i64
  (__tl-project-field
    (tc_core.tc-body-state-data-value state)
    early-exit-source-expr-limit))

(define (tc-body-early-exit-suppress-push! [state : tc_core.TcBodyState]) : unit
  (let
    [data : tc_core.TcBodyStateData (tc_core.tc-body-state-data-value state)]
    (when
      data.early-exit-facts-collecting
      (+= data.early-exit-suppress-depth 1)
      (tc_core.tc-body-state-data-set! state data))))

(define (tc-body-early-exit-suppress-pop! [state : tc_core.TcBodyState]) : unit
  (let
    [data : tc_core.TcBodyStateData (tc_core.tc-body-state-data-value state)]
    (when
      data.early-exit-facts-collecting
      (-= data.early-exit-suppress-depth 1)
      (tc_core.tc-body-state-data-set! state data))))

(define (tc-body-state-type-fact-i64-hit?
  [state : tc_core.TcBodyState]
  [expr-id : i64]) : bool
  (match (tc_core.tc-body-type-fact-lookup state expr-id)
    [(Hit (I64)) true]
    [_ false]))

(define (tc-body-state-type-fact-bool-hit?
  [state : tc_core.TcBodyState]
  [expr-id : i64]) : bool
  (match (tc_core.tc-body-type-fact-lookup state expr-id)
    [(Hit (Bool)) true]
    [_ false]))

(define (tc-body-state-early-exit-known?
  [state : tc_core.TcBodyState]
  [body-id : i64]
  [expected : bool]) : bool
  (match (tc_core.tc-body-early-exit-fact state body-id)
    [(Known actual) (= actual expected)]
    [(Unknown) false]))

;; Exercise the state surface directly so the isolation invariant is covered
;; independently from the serial whole-compiler smoke. A and B deliberately
;; interleave record/consume modes and use disjoint source-id ranges. The reused
;; state takes a controlled error path with nested suppression before starting a
;; fresh body, matching the lifecycle used by the checked entrypoint.
(define (tc-body-state-isolation-self-test) : bool
  (let
    [a : tc_core.TcBodyState (tc-body-state-new)]
    [b : tc_core.TcBodyState (tc-body-state-new)]
    [reused : tc_core.TcBodyState (tc-body-state-new)]
    (tc_core.tc-body-early-exit-facts-start-with-limit! a 128)
    (tc_core.tc-body-early-exit-facts-start-with-limit! b 32)
    (tc_core.tc-body-early-exit-function-start! a)
    (tc_core.tc-body-type-facts-start-recording! a)
    (tc_core.tc-body-type-fact-record! a 70 (I64))
    (tc_core.tc-body-early-exit-function-start! b)
    (tc_core.tc-body-type-facts-start-recording! b)
    (tc_core.tc-body-type-fact-record! b 7 (Bool))
    (tc_core.tc-body-type-facts-start-consuming! a)
    (let
      [a-hit : bool (tc-body-state-type-fact-i64-hit? a 70)]
      [a-cross-miss : bool
        (match (tc_core.tc-body-type-fact-lookup a 7)
          [(Miss) true]
          [_ false])]
      (tc_core.tc-body-type-facts-start-consuming! b)
      (let
        [b-hit : bool (tc-body-state-type-fact-bool-hit? b 7)]
        [b-cross-miss : bool
          (match (tc_core.tc-body-type-fact-lookup b 70)
            [(Miss) true]
            [_ false])]
        (tc_core.tc-body-early-exit-note! a)
        (tc_core.tc-body-early-exit-function-finish! a 70)
        (tc-body-early-exit-suppress-push! b)
        (tc_core.tc-body-early-exit-note! b)
        (tc-body-early-exit-suppress-pop! b)
        (tc_core.tc-body-early-exit-function-finish! b 7)
        (tc_core.tc-body-type-facts-clear! a)
        (tc_core.tc-body-type-facts-clear! b)
        (tc_core.tc-body-early-exit-facts-finish! a)
        (tc_core.tc-body-early-exit-facts-finish! b)
        (tc_core.tc-body-early-exit-facts-start-with-limit! reused 64)
        (tc_core.tc-body-early-exit-function-start! reused)
        (tc_core.tc-body-type-facts-start-recording! reused)
        (tc_core.tc-body-type-fact-record! reused 31 (I64))
        (tc_core.tc-body-type-facts-start-consuming! reused)
        (match (tc_core.ResultTcUnit.Err "controlled body diagnostic")
          [(Ok) unit]
          [(Err _)
            (tc_core.tc-body-type-facts-clear! reused)
            (tc_core.tc-body-early-exit-facts-abort! reused)])
        (tc_core.tc-body-early-exit-facts-start-with-limit! reused 16)
        (tc_core.tc-body-early-exit-function-start! reused)
        (tc_core.tc-body-type-facts-start-recording! reused)
        (tc_core.tc-body-type-fact-record! reused 5 (Bool))
        (tc_core.tc-body-type-facts-start-consuming! reused)
        (let
          [reuse-hit : bool (tc-body-state-type-fact-bool-hit? reused 5)]
          (tc-body-early-exit-suppress-push! reused)
          (tc-body-early-exit-suppress-push! reused)
          (tc_core.tc-body-early-exit-note! reused)
          (tc-body-early-exit-suppress-pop! reused)
          (tc_core.tc-body-early-exit-note! reused)
          (tc-body-early-exit-suppress-pop! reused)
          (tc_core.tc-body-early-exit-note! reused)
          (tc_core.tc-body-early-exit-function-finish! reused 5)
          (tc_core.tc-body-type-facts-clear! reused)
          (tc_core.tc-body-early-exit-facts-finish! reused)
          (and
            a-hit
            a-cross-miss
            b-hit
            b-cross-miss
            reuse-hit
            (tc-body-state-early-exit-known? a 70 true)
            (tc-body-state-early-exit-known? b 7 false)
            (tc-body-state-early-exit-known? reused 5 true)
            (= (tc-body-state-storage-arena-value a) 0)
            (= (tc-body-state-storage-arena-value b) 0)
            (= (tc-body-state-storage-arena-value reused) 0)
            (= (tc-body-state-type-fact-capacity a) 1)
            (= (tc-body-state-type-fact-capacity b) 1)
            (= (tc-body-state-type-fact-capacity reused) 1)
            (= (tc-body-state-early-exit-source-limit a) 128)
            (= (tc-body-state-early-exit-source-limit b) 32)
            (= (tc-body-state-early-exit-source-limit reused) 16)))))))

(define (tc-agg-layout-cache-slot-empty-for-state?
  [state : tc_core.TcAggLayoutCacheState]
  [index : i64]) : bool
  (let
    [data : tc_core.TcAggLayoutCacheStateData
      (tc_core.tc-agg-layout-cache-state-data state)]
    [slots : (__tl_dyn-array tc_core.TcAggLayoutCacheSlot)
      data.agg-layout-cache]
    (if (or (< index 0) (>= index (array-length slots)))
      false
      (match (& (array-ref slots index))
        [(Empty) true]
        [(Full _ _) false]))))

(define (macro-prepare-test-ctx [pools : ast.AstNodePoolContext]) : tc_core.TcContext
  (tc_core.tc-context-new
    (ast.ast-program (ast.ast-decl-list-new))
    (csym.compiler-symbols-empty)
    (csym.compiler-registries-empty)
    ""
    cbi.compiler-builtin-id-fix-empty
    pools))

;; A proof still pending when its body closes had no certificate to discharge
;; it: the otherwise checked body is rejected, and the closed state holds no
;; proof and defers none.
(test
  tc-body-sync-proof-pending-at-finish-rejects
  (let
    [ctx : tc_core.TcContext
      (macro-prepare-test-ctx (ast.ast-node-pool-context-capture-active))]
    [state : tc_core.TcBodyState (tc-body-state-new)]
    [call : i64 (ast.ast-node-push (Literal (ast.ast-lit-int 0)))]
    (test.assert-true
      (not (tc_core.tc-body-sync-proof-defer! state call))
      "a closed body defers no owner proof")
    (tc_core.tc-body-sync-proof-open! state true)
    (test.assert-true
      (and
        (tc_core.tc-body-sync-proof-defer! state call)
        (tc_core.tc-body-sync-proof-defer! state call))
      "an open body defers the owner proof of a publication call")
    (test.assert-true
      (match (tc_core.tc-body-sync-proof-finish! ctx state (Ok))
        [(Err message)
          (string.contains
            (& message)
            (& (tc_core.tc-sync-owner-proof-message)))]
        [(Ok) false])
      "a pending owner proof fails a body that has no certificate")
    (test.assert-true
      (match (tc_core.tc-body-sync-proof-finish! ctx state (Ok))
        [(Ok) (not (tc_core.tc-body-sync-proof-defer! state call))]
        [(Err _) false])
      "a finished body holds no proof and defers none")))

(test
  tc-dotted-alias-variant-source-name-boundary
  (let
    [owner : i64 (ci.intern "variant-boundary-owner")]
    [name : i64 (ci.intern "missing.variant")]
    [session : cis.InternStructuralSessionHandle
      (cis.intern-structural-session-handle-from-source-names
        (ci.intern-source-name-session-capture-active-handle))]
    [pair : i64 (csym.compiler-composite-pair-key-id owner name)]
    [triple : i64 (csym.compiler-composite-triple-key-id owner name name)]
    [fresh : i64
      (cis.intern-fresh-local-identity-raw
        (cis.intern-structural-session-fresh-local-identity session 17 name))]
    [ids : (Array i64 6) (array -1 (ci.intern-capacity) pair triple fresh name)]
    [ctx : tc_core.TcContext
      (macro-prepare-test-ctx (ast.ast-node-pool-context-capture-active))]
    (for [index (iterator.range 0 (array-length ids))]
      (let
        [id : i64 (array-ref ids index)]
        (test.assert-true
          (match (tc_core.tc-dotted-alias-variant-key-id ctx "" id)
            [(None) true]
            [_ false])
          "an absent alias key never indexes metadata with a structural id")
        (test.assert-true
          (match (tc_core.tc-dotted-alias-variant-handle ctx "" id)
            [(None) true]
            [_ false])
          "the variant handle fallback preserves the source-name boundary")))
    (test.assert-true
      (match (tc_core.tc-expr ctx (tc_core.tc-empty-env) (Var pair))
        [(Err message)
          (let
            [diag : cdiag.CompilerDiagnostic (tc_core.tc-diag-at-start message)]
            (string.eq
              (cdiag.compiler-diagnostic-code-or-empty (& diag))
              "E0201"))]
        [_ false])
      "a missing structural variable reports an unbound-name diagnostic")))

(test
  tc-poison-module-env-cache-identity-and-suffix
  (let
    [saved-poison-observed : bool tc_core.tc-poison-observed]
    [env : tc_core.TcTypeEnv (tc_core.tc-empty-env)]
    [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [other : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job)]
    [names : tc_core.TcPoisonNameList
      (tc_core.TcPoisonNameList (__tl_make-array i64 2) 0)]
    [cached : tc_core.TcPoisonModuleEnvs (tc_core.tc-poison-module-envs-new)]
    [first-name : i64 (ci.intern "poison-cache-first")]
    [second-name : i64 (ci.intern "poison-cache-second")]
    [visible-name : i64 (ci.intern "poison-cache-visible")]
    (set! (array-ref names.slots 0) first-name)
    (set! (array-ref names.slots 1) second-name)
    (set! names.len 1)
    (let
      [first : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter! (&mut cached) 7 env env (& names))]
      [same : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter! (&mut cached) 7 env env (& names))]
      (unless
        (and
          (= first.global-env.head same.global-env.head)
          (= first.local-env.head same.local-env.head))
        (io.panic "typecheck: poison cache rebound an unchanged prefix")))
    (set! names.len 2)
    (let
      [extended : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter! (&mut cached) 7 env env (& names))]
      [changed : tc_core.TcTypeEnv (tc_core.tc-bind-id env visible-name (Bool))]
      [replaced : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter!
          (&mut cached)
          7
          changed
          changed
          (& names))]
      (for [name (iterator.range 0 2)]
        (unless
          (match (tc_core.tc-lookup-id
            extended.local-env
            (array-ref names.slots name))
            [(Ok ty) (tc_core.tc-poison-type? ty)]
            [_ false])
          (io.panic "typecheck: poison cache lost an appended name")))
      (unless
        (match (tc_core.tc-lookup-id replaced.local-env visible-name)
          [(Ok ty) (tc_core.tc-type-eq ty (Bool))]
          [_ false])
        (io.panic "typecheck: poison cache reused a changed source head")))
    (let
      [different-store : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter!
          (&mut cached)
          7
          other
          other
          (& names))]
      [different-scope : tc_core.TcTypeEnv
        (tc_core.TcTypeEnv other.store other.head env.abi-pad)]
      [global-scope : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter!
          (&mut cached)
          7
          different-scope
          other
          (& names))]
      [local-scope : tc_core.TcPoisonModuleEnv
        (tc_core.tc-poison-module-envs-enter!
          (&mut cached)
          7
          different-scope
          different-scope
          (& names))]
      (unless
        (and
          (= different-store.global-env.store other.store)
          (= different-store.local-env.store other.store)
          (= global-scope.global-env.abi-pad env.abi-pad)
          (= local-scope.local-env.abi-pad env.abi-pad))
        (io.panic
          "typecheck: poison cache reused a changed store or scoped state")))
    (tc_core.tc-job-state-retire-owned-storage! job)
    (if saved-poison-observed
      (tc_core.tc-poison-observation-note! (tc_core.tc-poison-type))
      (tc_core.tc-poison-observation-reset!))))

;; Preparing a transformer compares the owned pools with the installed pool's
;; lengths (#7937). An owned context that argument normalisation extended past
;; the installed one, in either pool, is installed; an owned context that is not
;; longer takes a capture of the installed state; under an explicit
;; compatibility context nothing changes.
(test
  macro-prepare-transformer-pools-length-decision
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [older : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [owned : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [ctx : tc_core.TcContext (macro-prepare-test-ctx owned)]
    [_older-root : i64 (ast.ast-node-pool-context-expr-push older (Var 1))]
    [_owned-root : i64 (ast.ast-node-pool-context-expr-push owned (Var 2))]
    [_owned-next : i64 (ast.ast-node-pool-context-expr-push owned (Var 3))]
    [_install-older : unit
      (unsafe
        (ast.ast-node-pool-context-install! older))]
    [_prepare-longer : unit (tc_core.macro-prepare-transformer-pools! ctx)]
    [longer-installed? : bool (ast.ast-node-pool-context-expr-installed? owned)]
    [_older-grows : i64
      (begin
        (ast.ast-node-pool-context-expr-push older (Var 4))
        (ast.ast-node-pool-context-expr-push older (Var 5)))]
    [_reinstall-older : unit
      (unsafe
        (ast.ast-node-pool-context-install! older))]
    [_prepare-shorter : unit (tc_core.macro-prepare-transformer-pools! ctx)]
    [shorter-captured? : bool
      (and
        (ast.ast-node-pool-context-expr-installed? older)
        (= (ast.ast-node-pool-context-expr-len owned) 3)
        (= (ast.ast-node-pool-len) 3))]
    [type-older : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [type-owned : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [type-ctx : tc_core.TcContext (macro-prepare-test-ctx type-owned)]
    [_type-owned-node : i64
      (ast.ast-node-pool-context-type-push type-owned (Array 0 7937))]
    [_install-type-older : unit
      (unsafe
        (ast.ast-node-pool-context-install! type-older))]
    [_prepare-type : unit (tc_core.macro-prepare-transformer-pools! type-ctx)]
    [type-longer-installed? : bool
      (ast.ast-node-pool-context-expr-installed? type-owned)]
    [_install-compat-older : unit
      (unsafe
        (ast.ast-node-pool-context-install! older))]
    [compat-unchanged? : bool
      (begin
        (unsafe
          (ast.ast-node-pool-compat-context-use! type-older))
        (tc_core.macro-prepare-transformer-pools! type-ctx)
        (let
          [unchanged? : bool
            (not (ast.ast-node-pool-context-expr-installed? type-owned))]
          (ast.ast-node-pool-compat-context-clear!)
          unchanged?))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if (and
      longer-installed?
      shorter-captured?
      type-longer-installed?
      compat-unchanged?)
      unit
      (io.panic "typecheck: macro transformer pool preparation failed"))))

(test
  tc-context-expression-pool-isolation
  (let
    [installed-len : i64 (ast.ast-node-pool-len)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [root-a : i64 (ast.ast-node-pool-context-expr-push pools-a (Var 101))]
    [root-b : i64 (ast.ast-node-pool-context-expr-push pools-b (Var 202))]
    [ctx-a : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-a)]
    [ctx-b : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-b)]
    [next-a : i64 (ast.ast-node-pool-context-expr-push pools-a (Var 303))]
    [next-b : i64 (ast.ast-node-pool-context-expr-push pools-b (Var 404))]
    [a-root-ok? : bool
      (match (tc_core.tc-context-expr-get ctx-a root-a)
        [(Var name) (= name 101)]
        [_ false])]
    [b-root-ok? : bool
      (match (tc_core.tc-context-expr-get ctx-b root-b)
        [(Var name) (= name 202)]
        [_ false])]
    [a-next-ok? : bool
      (match (tc_core.tc-context-expr-get ctx-a next-a)
        [(Var name) (= name 303)]
        [_ false])]
    [b-next-ok? : bool
      (match (tc_core.tc-context-expr-get ctx-b next-b)
        [(Var name) (= name 404)]
        [_ false])]
    [compat-ok? : bool
      (begin
        (unsafe
          (ast.ast-node-pool-compat-context-use! pools-a))
        (let
          [ok?
            : bool
            ;; A compatibility pool context does not redirect typechecker
            ;; reads, and no typecheck context may be created under one.
            (and
              (match (tc_core.tc-context-expr-get ctx-b root-a)
                [(Var name) (= name 202)]
                [_ false])
              (=
                (tc_core.tc-context-expr-bases ctx-b)
                (ast.ast-node-pool-context-expr-segment-bases (& pools-b)))
              (>
                (string.string-length (tc_core.tc-context-compat-guard-message))
                0))]
          (ast.ast-node-pool-compat-context-clear!)
          (and
            ok?
            (=
              (string.string-length (tc_core.tc-context-compat-guard-message))
              0))))]
    [installed-ok? : bool
      (let
        [saved : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        ;; Neither does an ordinary install of another pool.
        (unsafe
          (ast.ast-node-pool-context-install! pools-b))
        (let
          [ok? : bool
            (match (tc_core.tc-context-expr-get ctx-a root-b)
              [(Var name) (= name 101)]
              [_ false])]
          (unsafe
            (ast.ast-node-pool-context-install! saved))
          ok?))]
    (if (and
      (= root-a root-b)
      (= next-a next-b)
      a-root-ok?
      b-root-ok?
      a-next-ok?
      b-next-ok?
      compat-ok?
      installed-ok?
      (= (ast.ast-node-pool-context-expr-len pools-a) 2)
      (= (ast.ast-node-pool-context-expr-len pools-b) 2)
      (= (ast.ast-node-pool-len) installed-len))
      unit
      (io.panic "typecheck: context expression pool isolation failed"))))

(cfg
  test
  (test
    compiler-tc-reinfer-body-fact-profile-job-isolation
    (let
      [left-metrics : (__tl_dyn-array i64)
        (tc_core.compiler-tc-private-profile-metrics-new)]
      [right-metrics : (__tl_dyn-array i64)
        (tc_core.compiler-tc-private-profile-metrics-new)]
      [left : tc_core.TcJobState
        (tc_core.tc-job-state-new-with-profile-metrics-address
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data left-metrics) : (Ptr i64)))))]
      [right : tc_core.TcJobState
        (tc_core.tc-job-state-new-with-profile-metrics-address
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data right-metrics) : (Ptr i64)))))]
      [left-address : u64 (tc_core.compiler-tc-profile-metrics-address left)]
      [right-address : u64 (tc_core.compiler-tc-profile-metrics-address right)]
      [site : String "move.call_func"]
      [index : i64
        (tc_core.compiler-tc-reinfer-profile-site-index (string.copy site))]
      (tc_core.compiler-tc-reinfer-profile-reset left)
      (tc_core.compiler-tc-reinfer-profile-reset right)
      (tc_core.compiler-tc-body-fact-profile-reset left)
      (tc_core.compiler-tc-body-fact-profile-reset right)
      (tc_core.compiler-tc-reinfer-profile-note left (string.copy site) 7 11 13)
      (tc_core.compiler-tc-body-fact-profile-hit left (string.copy site))
      (tc_core.compiler-tc-reinfer-profile-note
        right
        (string.copy site)
        17
        19
        23)
      (tc_core.compiler-tc-body-fact-profile-miss right (string.copy site))
      (tc_core.compiler-tc-reinfer-profile-reset right)
      (tc_core.compiler-tc-body-fact-profile-reset right)
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          (+ tc_core.compiler-tc-reinfer-profile-calls-start index))
        1
        "left reinference count survives right reset")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          (+ tc_core.compiler-tc-reinfer-profile-ms-start index))
        7
        "left reinference timing uses its owner")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          (+ tc_core.compiler-tc-reinfer-profile-alloc-start index))
        11
        "left reinference allocation delta uses its owner")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          (+ tc_core.compiler-tc-reinfer-profile-live-start index))
        13
        "left reinference live delta uses its owner")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          (+ tc_core.compiler-tc-body-fact-profile-hits-start index))
        1
        "left body-fact hit survives right reset")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          (+ tc_core.compiler-tc-reinfer-profile-calls-start index))
        0
        "right reinference count resets independently")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          (+ tc_core.compiler-tc-body-fact-profile-misses-start index))
        0
        "right body-fact miss resets independently"))))

(cfg
  test
  (test
    compiler-tc-splice-profile-job-isolation
    (let
      [left-metrics : (__tl_dyn-array i64)
        (tc_core.compiler-tc-private-profile-metrics-new)]
      [right-metrics : (__tl_dyn-array i64)
        (tc_core.compiler-tc-private-profile-metrics-new)]
      [left : tc_core.TcJobState
        (tc_core.tc-job-state-new-with-profile-metrics-address
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data left-metrics) : (Ptr i64)))))]
      [right : tc_core.TcJobState
        (tc_core.tc-job-state-new-with-profile-metrics-address
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data right-metrics) : (Ptr i64)))))]
      [left-macro : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state left)]
      [right-macro : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state right)]
      [left-address : u64 (tc_core.compiler-tc-profile-metrics-address left)]
      [right-address : u64 (tc_core.compiler-tc-profile-metrics-address right)]
      (tc_core.compiler-tc-splice-profile-reset left)
      (tc_core.compiler-tc-splice-profile-reset right)
      ;; Interleave the two jobs' notes on the same slot names.
      (tc_core.compiler-tc-walk-segment-fallback-flatten-note! left-macro 2)
      (tc_core.compiler-tc-walk-segment-fallback-flatten-note! right-macro 1)
      (tc_core.compiler-tc-walk-segment-fallback-flatten-note! left-macro 2)
      (tc_core.compiler-tc-macro-profile-metric-add!
        left-macro
        tc_core.tc-profile-segment-delta-decls
        5)
      (tc_core.compiler-tc-macro-profile-metric-add!
        right-macro
        tc_core.tc-profile-segment-final-flattens
        1)
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-segment-fallback-file-flattens)
        2
        "left file flattens count only left notes")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-segment-fallback-alias-flattens)
        0
        "right alias flatten is not left's")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          tc_core.tc-profile-segment-fallback-flattens)
        1
        "right counts its own flatten")
      (tc_core.compiler-tc-splice-profile-reset right)
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          tc_core.tc-profile-segment-final-flattens)
        0
        "right reset clears the family's last slot")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-segment-fallback-flattens)
        2
        "right reset leaves left's flattens")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-segment-delta-decls)
        5
        "right reset leaves left's delta declarations")
      ;; The family sits between the reinference/body-fact columns and the
      ;; driver ledger's first slot.
      (test.assert-true
        (and
          (>=
            tc_core.compiler-tc-splice-profile-first
            (+
              tc_core.compiler-tc-body-fact-profile-misses-start
              tc_core.compiler-tc-reinfer-profile-site-count))
          (<= tc_core.compiler-tc-splice-profile-end 108))
        "splice slots do not overlap another family"))))

(cfg
  test
  (test
    compiler-tc-macro-program-profile-job-isolation
    (let
      [left-metrics : (__tl_dyn-array i64)
        (tc_core.compiler-tc-private-profile-metrics-new)]
      [right-metrics : (__tl_dyn-array i64)
        (tc_core.compiler-tc-private-profile-metrics-new)]
      [left : tc_core.TcJobState
        (tc_core.tc-job-state-new-with-profile-metrics-address
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data left-metrics) : (Ptr i64)))))]
      [right : tc_core.TcJobState
        (tc_core.tc-job-state-new-with-profile-metrics-address
          (unsafe
            (ptr->int (ptr-cast (__tl_array-data right-metrics) : (Ptr i64)))))]
      [left-macro : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state left)]
      [right-macro : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state right)]
      [left-address : u64 (tc_core.compiler-tc-profile-metrics-address left)]
      [right-address : u64 (tc_core.compiler-tc-profile-metrics-address right)]
      (tc_core.compiler-tc-macro-program-profile-reset left)
      (tc_core.compiler-tc-macro-program-profile-reset right)
      ;; Interleave the two jobs' counts and maxima on the same slot names.
      (tc_core.compiler-tc-macro-profile-metric-add!
        left-macro
        tc_core.tc-profile-generated-decl-checks
        2)
      (tc_core.compiler-tc-macro-profile-metric-max!
        right-macro
        tc_core.tc-profile-live-symbols-max-bytes
        7)
      (tc_core.compiler-tc-macro-profile-metric-max!
        left-macro
        tc_core.tc-profile-live-symbols-max-bytes
        100)
      (tc_core.compiler-tc-macro-profile-metric-max!
        left-macro
        tc_core.tc-profile-live-symbols-max-bytes
        40)
      (tc_core.compiler-tc-macro-profile-metric-add!
        right-macro
        tc_core.tc-profile-stdlib-catalog-hits
        1)
      (tc_core.compiler-tc-macro-profile-metric-add!
        left-macro
        tc_core.tc-profile-splice-generation-rotations
        3)
      (tc_core.compiler-tc-profile-metric-set!
        right-address
        tc_core.tc-profile-stdlib-entry-invoke-start-ns
        9)
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-generated-decl-checks)
        2
        "left counts its own generated declaration checks")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          tc_core.tc-profile-generated-decl-checks)
        0
        "left's checks are not right's")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-live-symbols-max-bytes)
        100
        "a smaller sample does not lower left's maximum")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          tc_core.tc-profile-live-symbols-max-bytes)
        7
        "right keeps its own maximum")
      (tc_core.compiler-tc-macro-program-profile-reset right)
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          tc_core.tc-profile-stdlib-entry-invoke-start-ns)
        0
        "right reset clears the family's last, unreported slot")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          right-address
          tc_core.tc-profile-stdlib-catalog-hits)
        0
        "right reset clears its catalog hits")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-splice-generation-rotations)
        3
        "right reset leaves left's splice rotations")
      (test.assert-i64-eq
        (tc_core.compiler-tc-profile-metric-value
          left-address
          tc_core.tc-profile-live-symbols-max-bytes)
        100
        "right reset leaves left's maximum")
      ;; The family follows the splice counters and ends before the driver
      ;; ledger's first slot.
      (test.assert-true
        (and
          (>=
            tc_core.compiler-tc-macro-program-profile-first
            tc_core.compiler-tc-splice-profile-end)
          (<= tc_core.compiler-tc-macro-program-profile-end 108))
        "macro-program slots do not overlap another family"))))

;; Every span-bearing diagnostic builder below a typecheck error, rendered for
;; one expression root through one pool context.
(define (tc-diagnostic-span-isolation-transcript
  [pools : (& pools ast.AstNodePoolContext)]
  [session : cis.InternStructuralSessionHandle]
  [root-id : i64]) : String
  (let
    [root : ast.AstExpr (ast.ast-node-pool-context-expr-get pools root-id)]
    [outer : ast.AstSourceSpan (ast.ast-source-span 1 1 1 2)]
    [located : String
      (tc_core.tc-locate-error-at-expr-id
        pools
        root-id
        "typecheck: span isolation")]
    [expr-diag : cdiag.CompilerDiagnostic
      (tc_core.tc-expr-id-diag pools root-id "typecheck: span isolation")]
    [decl-diag : cdiag.CompilerDiagnostic
      (tc_core.tc-decl-diag
        pools
        (ast.ast-decl-def-id (ci.intern "span-isolation/decl") (No) root-id)
        "typecheck: span isolation")]
    [escape : String
      (match (tc_core.tc-spanned-escape-error
        pools
        session
        (ast.ast-expr-clone-node (& root))
        outer
        "typecheck: reference value would escape lexical scope")
        [(Some rich) rich]
        [(No) "<no escape diagnostic>"])]
    [escape-at : String
      (tc_core.tc-rich-escape-at-expr
        pools
        (ast.ast-expr-clone-node (& root))
        "typecheck: reference value would escape lexical scope"
        "span isolation")]
    [pattern : String
      (tc_core.tc-locate-match-pattern-error
        pools
        root-id
        "typecheck: span isolation")]
    (str_cat.str-cat
      located
      "\n"
      (cdiag.compiler-diagnostic-render expr-diag)
      "\n"
      (cdiag.compiler-diagnostic-render decl-diag)
      "\n"
      escape
      "\n"
      escape-at
      "\n"
      pattern)))

(define (tc-diagnostic-span-isolation-expect-message
  [ctx : tc_core.TcContext]
  [root : ast.AstExpr]) : String
  (match (tc_core.tc-expect-at-expr
    ctx
    root
    (I64)
    (Bool)
    "typecheck: span isolation")
    [(Err message) message]
    [(Ok) "<no mismatch>"]))

;; Pools A and B hold the same numeric ids with different source spans. With B
;; installed as a decoy, every diagnostic built for an A node must carry A's
;; span, byte-identical to the serial rendering with A installed, and must
;; leave B installed and both pools unchanged.
(test
  tc-diagnostic-span-pool-isolation
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [name-id : i64 (ci.intern "span-isolation/value")]
    [leaf-a : i64 (ast.ast-node-pool-context-expr-push pools-a (Var name-id))]
    [leaf-b : i64 (ast.ast-node-pool-context-expr-push pools-b (Var name-id))]
    [spanned-a : i64
      (ast.ast-expr-source-view-with-pools
        pools-a
        leaf-a
        (ast.ast-source-span 7 5 7 12))]
    [spanned-b : i64
      (ast.ast-expr-source-view-with-pools
        pools-b
        leaf-b
        (ast.ast-source-span 99 3 99 9))]
    [root-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Return spanned-a))]
    [root-b : i64
      (ast.ast-node-pool-context-expr-push pools-b (Return spanned-b))]
    [ctx-a : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-a)]
    [session : cis.InternStructuralSessionHandle
      (tc_core.tc-context-structural-session ctx-a)]
    [bases-a : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools-a))]
    [root-expr : ast.AstExpr (ast.ast-expr-segment-bases-get bases-a root-a)]
    [_install-owner : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-a))]
    [serial : String
      (tc-diagnostic-span-isolation-transcript
        (& (ast.ast-node-pool-context-capture-active))
        session
        root-a)]
    [serial-expect : String
      (tc-diagnostic-span-isolation-expect-message
        ctx-a
        (ast.ast-expr-clone-node (& root-expr)))]
    [_install-decoy : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [isolated : String
      (tc-diagnostic-span-isolation-transcript (& pools-a) session root-a)]
    [isolated-expect : String
      (tc-diagnostic-span-isolation-expect-message ctx-a root-expr)]
    [decoy : String
      (tc-diagnostic-span-isolation-transcript (& pools-b) session root-b)]
    [owner-line? : bool
      (match (tc_core.tc-expr-id-maybe-span-with-pools (& pools-a) root-a)
        [(Some span) (= (ast.ast-source-span-start-line span) 7)]
        [(No) false])]
    [decoy-line? : bool
      (match (tc_core.tc-expr-id-maybe-span-installed root-b)
        [(Some span) (= (ast.ast-source-span-start-line span) 99)]
        [(No) false])]
    [decoy-still-installed? : bool
      (ast.ast-node-pool-context-expr-installed? pools-b)]
    [ok? : bool
      (and
        (= root-a root-b)
        owner-line?
        decoy-line?
        (string.eq serial isolated)
        (string.eq serial-expect isolated-expect)
        (not (string.eq isolated decoy))
        (not (string.eq isolated-expect "<no mismatch>"))
        decoy-still-installed?
        (= (ast.ast-node-pool-context-expr-len pools-a) 3)
        (= (ast.ast-node-pool-context-expr-len pools-b) 3))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if ok?
      unit
      (io.panic "typecheck: diagnostic span pool isolation failed"))))

;; One decoy-pool fixture for macro expression reads (#8199): `(head name 1)`
;; whose name is a spanned child. Pools A and B push the same shapes, so ids
;; collide, but A builds `(define alpha 1)` and B `(begin beta 1)`.
(define (macro-read-pool-call
  [pools : ast.AstNodePoolContext]
  [head-id : i64]
  [name-id : i64]) : i64
  (let
    [name : i64 (ast.ast-node-pool-context-expr-push pools (Var name-id))]
    [spanned : i64
      (ast.ast-expr-source-view-with-pools
        pools
        name
        (ast.ast-source-span 3 1 3 6))]
    [value : i64
      (ast.ast-node-pool-context-expr-push pools (Literal (Int 1 "1")))]
    [head : i64 (ast.ast-node-pool-context-expr-push pools (Var head-id))]
    [args : ast.AstExprList (ast.ast-expr-list-new)]
    (ast.ast-expr-list-push (&mut args) spanned)
    (ast.ast-expr-list-push (&mut args) value)
    (ast.ast-node-pool-context-expr-push pools (Call head args))))

;; The name id of the single `define` a macro output parses to, or -1.
(define (macro-read-pool-parsed-name [parsed : tc_core.ResultMacroParsedDecls]) : i64
  (match parsed
    [(Ok decls)
      (match (ast.ast-decl-list-step decls)
        [(Cons decl _)
          (match decl
            [(Def _ name _ _) name]
            [_ -1])]
        [(Nil) -1])]
    [(Err _) -1]))

;; With decoy pool B installed, macro call naming, sexpr conversion and output
;; declaration parsing of A's nodes read A through its segment bases.
(test
  macro-expression-read-pool-isolation
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [alpha-id : i64 (ci.intern "macro-read-isolation/alpha")]
    [beta-id : i64 (ci.intern "macro-read-isolation/beta")]
    [call-a : i64 (macro-read-pool-call pools-a (ci.intern "define") alpha-id)]
    [call-b : i64 (macro-read-pool-call pools-b (ci.intern "begin") beta-id)]
    [ctx-a : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-a)]
    [session : cis.InternStructuralSessionHandle
      (tc_core.tc-context-structural-session ctx-a)]
    [dispatch : sym_i64_env.SymI64Env (parser.compiler-parse-dispatch-env)]
    [bases-a : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools-a))]
    [call-expr : ast.AstExpr (ast.ast-expr-segment-bases-get bases-a call-a)]
    [owner : tc_core.MacroSexprOwner
      (tc_core.macro-sexpr-owner-with-pools pools-a session)]
    ;; The spanned name is the define's first argument, pushed second.
    [spanned-expr : ast.AstExpr
      (ast.ast-expr-segment-bases-get bases-a (- call-a 3))]
    ;; Parsing an output form installs the parser's pools, so the decoy is
    ;; reinstalled before each read under test.
    [_decoy-for-name : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [callee-name : String
      (match (tc_core.macro-call-callee-name bases-a session spanned-expr)
        [(Some name) name]
        [(No) ""])]
    [_decoy-for-sexpr : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [sexpr-name : i64
      (match (tc_core.macro-expr-to-spanned-sexpr
        (& owner)
        (ast.ast-expr-clone-node (& call-expr))
        (ast.ast-expr-clone-node (& call-expr)))
        [(Ok form)
          (match (parser.parse-ast-decl-maybe dispatch form)
            [(SomeDecl decl)
              (match decl
                [(Def _ name _ _) name]
                [_ -1])]
            [_ -1])]
        [(Err _) -1])]
    [_decoy-for-parse : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [parsed-name : i64
      (macro-read-pool-parsed-name
        (tc_core.macro-parse-decls-from-expr-id
          (& owner)
          dispatch
          call-a
          call-expr))]
    [ok? : bool
      (and
        (= call-a call-b)
        (string.eq callee-name "macro-read-isolation/alpha")
        (string.eq
          (tc_core.tc-env-key-display session sexpr-name)
          "macro-read-isolation/alpha")
        (string.eq
          (tc_core.tc-env-key-display session parsed-name)
          "macro-read-isolation/alpha"))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if ok?
      unit
      (io.panic "typecheck: macro expression read pool isolation failed"))))

;; --- #9505: the CTFE prescan settles both facts and stops only then -------
;;
;; Clear both prescan facts so a probe starts with neither decided.
(define (ctfe-prescan-test-clear! [state : tc_core.TcMacroState]) : unit
  (tc-macro-walk-set! state ctfe-needs-metadata false)
  (ctfe_support.ctfe-module-value-reflection-enable-for-state!
    (tc_core.tc-macro-ctfe-state state)
    false))

(define (ctfe-prescan-test-node!
  [bases : i64]
  [state : tc_core.TcMacroState]
  [id : i64]) : bool
  (ctfe-prescan-test-clear! state)
  (tc_core.ctfe-prescan-node! bases state id))

(define (ctfe-prescan-test-node-type-literal?
  [bases : i64]
  [state : tc_core.TcMacroState]
  [id : i64]) : bool
  (ctfe-prescan-test-node! bases state id)
  (tc-macro-walk-field state ctfe-needs-metadata))

;; Prescan SOURCE with neither fact preset. Bit 1: type literal (metadata);
;; bit 2: module-value query; bit 4: the walk reported both facts decided.
(define (ctfe-prescan-test-program-facts [source : (& str)]) : i64
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 64 64)]
    [decls : ast.AstDeclList (tc-module-carry-test-decls pools source)]
    [state : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new))]
    [_ (ctfe-prescan-test-clear! state)]
    [decided? : bool
      (tc_core.ctfe-prescan-program!
        (ast.ast-node-pool-context-expr-segment-bases (& pools))
        state
        (& decls))]
    [facts : i64
      (+
        (if (tc-macro-walk-field state ctfe-needs-metadata)
          1
          0)
        (if (ctfe_support.ctfe-module-value-reflection-enabled-for-state?
          (tc_core.tc-macro-ctfe-state state))
          2
          0)
        (if decided?
          4
          0))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    facts))

(test
  ctfe-prescan-finds-a-deeply-nested-type-literal
  (test.assert-i64-eq
    (ctfe-prescan-test-program-facts
      "(define (f [x : i64]) : i64\n  (let [a : i64 (if (> x 0) (begin (+ x (match x [_ (comptime (size-of (type i64)))]))) 1)]\n    a))\n")
    1
    "a type literal deep inside let/if/begin/match/comptime enables metadata only")
  (test.assert-i64-eq
    (ctfe-prescan-test-program-facts
      "(define (f [x : i64]) : i64\n  (let [a : i64 (if (> x 0) (begin (+ x (match x [_ 7]))) 1)]\n    a))\n")
    0
    "the same program without the type literal decides nothing"))

(test
  ctfe-prescan-finds-a-module-value-query-alone
  (test.assert-i64-eq
    (ctfe-prescan-test-program-facts
      "(define (g) : bool\n  (comptime (module-value? \"m\" \"x\")))\n")
    2
    "a module-value query enables the signature index but not metadata"))

(test
  ctfe-prescan-type-literal-does-not-hide-a-later-module-value-query
  (test.assert-i64-eq
    (ctfe-prescan-test-program-facts
      "(define a : i64 (comptime (size-of (type i64))))\n(define (g) : bool\n  (comptime (module-value? \"m\" \"x\")))\n")
    7
    "a type literal in an earlier declaration still lets the walk reach a later query")
  (test.assert-i64-eq
    (ctfe-prescan-test-program-facts
      "(define (g) : bool\n  (begin (size-of (type i64)) (module-value? \"m\" \"x\")))\n")
    7
    "a type literal earlier in the same expression still lets the walk reach the query"))

;; --- #8200: typecheck and CTFE-predicate reads use the owning pool ----------
;;
;; Two fresh pools take the same push sequence, so each probed node has the same
;; id in both. Pool B is installed as the ambient decoy while A's segment bases
;; are passed explicitly; a read that fell back to the installed pool would see
;; B's node and answer differently.
;; Three filler nodes, then LAST; LAST's id. The same calls on two fresh pools
;; return the same ids.
(define (owned-read-pool-node
  [pools : ast.AstNodePoolContext]
  [last : ast.AstExpr]) : i64
  (ast.ast-node-pool-context-expr-push pools (ProgramArgc))
  (ast.ast-node-pool-context-expr-push pools (ProgramArgc))
  (ast.ast-node-pool-context-expr-push pools (ProgramArgc))
  (ast.ast-node-pool-context-expr-push pools last))

(test
  typecheck-expression-reads-use-owning-pool
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [span : ast.AstSourceSpan (ast.ast-source-span 2 1 2 9)]
    ;; call classification: a call in A, a literal at the same id in B
    [call-a : i64
      (owned-read-pool-node pools-a (Call 0 (ast.ast-expr-list-new)))]
    [call-b : i64 (owned-read-pool-node pools-b (Literal (Int 1 "1")))]
    ;; CTFE predicate: a type literal in A, a plain literal in B
    [type-a : i64 (owned-read-pool-node pools-a (TypeLiteral 0))]
    [type-b : i64 (owned-read-pool-node pools-b (Literal (Int 2 "2")))]
    [spanned-call-a : i64
      (ast.ast-expr-source-view-with-pools pools-a call-a span)]
    [bases-a : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools-a))]
    [macro-state : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new))]
    [_decoy : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [call? : bool
      (tc_core.tc-call-expr?
        bases-a
        (ast.ast-node-pool-context-expr-get pools-a spanned-call-a))]
    [typed? : bool
      (begin
        (ctfe-prescan-test-node! bases-a macro-state type-a)
        (tc-macro-walk-field macro-state ctfe-needs-metadata))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (test.assert-true
      (and (= call-a call-b) (= type-a type-b))
      "the two pools give the probed nodes the same ids")
    (test.assert-true
      call?
      "call classification (tc-call-expr?) reads the call from its owning pool, not the installed decoy")
    (test.assert-true
      typed?
      "the CTFE type-literal predicate reads the node from its owning pool, not the installed decoy")))

(test
  tuple-ref-visitors-follow-only-the-receiver
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [first : i64
      (ast.ast-node-pool-context-expr-push pools (Literal (Int 7 "7")))]
    [decoy : i64 (ast.ast-node-pool-context-expr-push pools (TypeLiteral 0))]
    [second : i64
      (ast.ast-node-pool-context-expr-push pools (Literal (Int 42 "42")))]
    [items : ast.AstExprList (ast.ast-expr-list-new)]
    [_ (ast.ast-expr-list-push (&mut items) first)]
    [_ (ast.ast-expr-list-push (&mut items) second)]
    [receiver : i64 (ast.ast-node-pool-context-expr-push pools (Tuple items))]
    [tuple-ref : i64
      (ast.ast-node-pool-context-expr-push pools (TupleRef receiver 1))]
    [bases : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools))]
    [macro-state : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new))]
    (test.assert-i64-eq
      decoy
      1
      "the field index coincides with an occupied node slot")
    (test.assert-true
      (not (ctfe-prescan-test-node-type-literal? bases macro-state tuple-ref))
      "CTFE skips the unrelated type literal at node 1")
    (ast.ast-node-pool-context-expr-set! pools second (& (TypeLiteral 0)))
    (test.assert-true
      (ctfe-prescan-test-node-type-literal? bases macro-state tuple-ref)
      "CTFE visits the tuple receiver")
    (ast.ast-node-pool-context-expr-set!
      pools
      second
      (& (Literal (Int 42 "42"))))
    (ast.ast-node-pool-context-expr-set! pools decoy (& (SpmdProgramIndex)))
    (test.assert-true
      (match (tc_core.tc-spmd-scan-body-no-nested-spmd
        bases
        (TupleRef receiver 1))
        [(Ok) true]
        [(Err _) false])
      "the SPMD scan skips the unrelated program-index at node 1")
    (ast.ast-node-pool-context-expr-set! pools decoy (& (Literal (Int 0 "0"))))
    (ast.ast-node-pool-context-expr-set! pools second (& (SpmdProgramIndex)))
    (test.assert-true
      (match (tc_core.tc-spmd-scan-body-no-nested-spmd
        bases
        (TupleRef receiver 1))
        [(Ok) false]
        [(Err _) true])
      "the SPMD scan visits the tuple receiver")))

;; --- #7918: expression forms in Decls/Module macro output -------------------
;;
;; A Decls or Module macro's output reaches the declaration parser through
;; `macro-expr-to-spanned-sexpr`, which spells each expression node back as the
;; syntax the parser reads. Its match has no fallback, so the typechecker keeps
;; it total over `AstExpr`; this test checks that the spelling is right: every
;; form below converts, re-parses as the same kind of expression, and converts
;; again to the same syntax, with the expected head.
;; Span-insensitive syntax equality.
(define (macro-output-sexpr-eq?
  [a : reader.SpannedSexpr]
  [b : reader.SpannedSexpr]) : bool
  (match (reader.spanned-sexpr-view a)
    [(Int av _ _)
      (match (reader.spanned-sexpr-view b)
        [(Int bv _ _) (= av bv)]
        [_ false])]
    [(Sym as _)
      (match (reader.spanned-sexpr-view b)
        [(Sym bs _)
          (= (ci.intern-syntax-id-value as) (ci.intern-syntax-id-value bs))]
        [_ false])]
    [(List items _)
      (match items
        [(slice)
          (match (reader.spanned-sexpr-view b)
            [(List (slice) _) true]
            [_ false])]
        [(slice ahead & _)
          (let
            [atail (reader.spanned-sexpr-drop a 1)]
            (match (reader.spanned-sexpr-view b)
              [(List (slice bhead & _) _)
                (let
                  [btail (reader.spanned-sexpr-drop b 1)]
                  (and
                    (macro-output-sexpr-eq? ahead bhead)
                    (macro-output-sexpr-eq? atail btail)))]
              [_ false]))])]
    [(Str aid _)
      (match (reader.spanned-sexpr-view b)
        [(Str bid _) (= (ci.intern-id-value aid) (ci.intern-id-value bid))]
        [_ false])]
    [(Char ac _)
      (match (reader.spanned-sexpr-view b)
        [(Char bc _) (= ac bc)]
        [_ false])]
    [(Float at _)
      (match (reader.spanned-sexpr-view b)
        [(Float bt _) (string.eq at bt)]
        [_ false])]
    [(BracketList _ _)
      (let
        [aitems (reader.spanned-sexpr-drop a 0)]
        (match (reader.spanned-sexpr-view b)
          [(BracketList _ _)
            (let
              [bitems (reader.spanned-sexpr-drop b 0)]
              (macro-output-sexpr-eq? aitems bitems))]
          [_ false]))]))

(define (macro-output-sexpr-head? [form : reader.SpannedSexpr] [head : String]) : bool
  (match (reader.spanned-sexpr-view form)
    [(List (slice (Sym name _) & _) _)
      (= (ci.intern-syntax-id-value name) (ci.intern head))]
    [_ false]))

;; The body of `(define (probe) : i64 FORM)`, parsed into the active pools.
(define (macro-output-probe-body [form : String]) : i64
  (match (parser.parse-ast-source
    (& (str_cat.str-cat "(define (probe) : i64 " form ")")))
    [(Ok (Program decls-box))
      (match (ast.ast-decl-list-step (deref decls-box))
        [(Cons (DefFn _ _ _ _ body-box _) _) body-box]
        [_ -1])]
    [(Err _) -1]))

;; FORM as the reader reads it, or an empty list when it does not read.
(define (macro-output-source-sexpr [form : String]) : reader.SpannedSexpr
  (match (lexer.spanned-result (& form))
    [(Ok toks)
      (match (reader.spanned-result (& toks))
        [(Ok sexpr) sexpr]
        [(Err _)
          (reader.spanned-sexpr-list-from-builder
            (reader.spanned-sexpr-builder-new)
            (token.SourceSpan 0 0 0 0))])]
    [(Err _)
      (reader.spanned-sexpr-list-from-builder
        (reader.spanned-sexpr-builder-new)
        (token.SourceSpan 0 0 0 0))]))

;; Probe PROBE's form converts to exactly the syntax it was written as, with
;; the expected head; that re-parses as the same kind of expression and
;; converts again to the same syntax.
(define (macro-output-form-round-trips?
  [session : cis.InternStructuralSessionHandle]
  [probe : i64]) : bool
  (let
    [body-id : i64 (macro-output-probe-body (macro-output-form probe))]
    (if (< body-id 0)
      false
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [bases : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools))]
        [first-expr : ast.AstExpr
          (ast.ast-expr-segment-bases-get bases body-id)]
        [owner : tc_core.MacroSexprOwner
          (tc_core.macro-sexpr-owner-with-pools pools session)]
        (match (tc_core.macro-expr-id-to-spanned-sexpr
          (& owner)
          body-id
          (ast.ast-expr-clone-node (& first-expr)))
          [(Err _) false]
          [(Ok first)
            (match (parser.parse-ast-expr-with-pools
              (parser.compiler-parse-dispatch-env)
              pools
              first)
              [(Err _) false]
              [(Ok second-id)
                (let
                  [second-pools : ast.AstNodePoolContext
                    (ast.ast-node-pool-context-capture-active)]
                  [second-bases : i64
                    (ast.ast-node-pool-context-expr-segment-bases
                      (& second-pools))]
                  [second-expr : ast.AstExpr
                    (ast.ast-expr-segment-bases-get second-bases second-id)]
                  [second-owner : tc_core.MacroSexprOwner
                    (tc_core.macro-sexpr-owner-with-pools second-pools session)]
                  (match (tc_core.macro-expr-id-to-spanned-sexpr
                    (& second-owner)
                    second-id
                    (ast.ast-expr-clone-node (& second-expr)))
                    [(Err _) false]
                    [(Ok second)
                      (and
                        (macro-output-sexpr-head?
                          first
                          (macro-output-form-head probe))
                        (macro-output-sexpr-eq?
                          first
                          (macro-output-source-sexpr (macro-output-form probe)))
                        (macro-output-sexpr-eq? first second)
                        (string.eq
                          (ctfe_support.ctfe-describe-expr
                            (&
                              (ast.ast-expr-unspan-with-segment-bases
                                bases
                                (& first-expr))))
                          (ctfe_support.ctfe-describe-expr
                            (&
                              (ast.ast-expr-unspan-with-segment-bases
                                second-bases
                                (& second-expr))))))]))])])))))

;; The probed forms, in order; the last wraps a converted form in a `let`.
(define (macro-output-form [i : i64]) : String
  (cond
    [(= i 0) "(in-arena a 41 42)"]
    [(= i 1) "(with-escape s 42)"]
    [(= i 2) "(with-scratch 41 42)"]
    [(= i 3) "(with-arena r 41 42)"]
    [(= i 4) "(with ([h (open-h) close-h] [g (open-g h) close-g]) (use h) 42)"]
    [(= i 5) "(break)"]
    [(= i 6) "(continue)"]
    [(= i 7) "(comptime (+ 40 2))"]
    [(= i 8) "(lambda ([x : i64] [y : i64]) : i64 (+ x y))"]
    [(= i 9) "(lambda ([x : i64]) x)"]
    [(= i 10) "(foreach ([i : i64 0 n]) (touch out i))"]
    [(= i 11) "(foreach-active [lane : i64] (lane-value lane))"]
    [(= i 12) "(spmd-reduce sum ([i : i64 0 n]) 0 (array-ref xs i))"]
    [(= i 13)
      "(spmd-scan max ([i : i64 0 n] [acc : i64 0]) (array-ref xs i) (touch out i acc))"]
    [(= i 14)
      "(spmd-compact ([i : i64 0 n] [slot : i64 0]) (> (array-ref xs i) 0) (touch out slot i))"]
    [(= i 15) "(spmd-broadcast v 0)"]
    [(= i 16) "(spmd-shuffle v lane)"]
    [(= i 17) "(program-index)"]
    [(= i 18) "(program-count)"]
    [(= i 19) "(lane-value v)"]
    [(= i 20) "(__tl_for-owned-state src idx source body)"]
    [(= i 21) "(__tl_for-owned-step src idx item done body)"]
    [(= i 22) "(__tl_for-owned-step-typed src idx item (type i64) done body)"]
    [(= i 23) "(foreach ([y : i64 0 h] [x : i64 1 w]) (touch out y x))"]
    [else "(let [x : i64 41] (in-arena a (+ x 1)))"]))

;; The head each probed form converts to.
(define (macro-output-form-head [i : i64]) : String
  (cond
    [(= i 0) "in-arena"]
    [(= i 1) "with-escape"]
    [(= i 2) "with-scratch"]
    [(= i 3) "with-arena"]
    [(= i 4) "with"]
    [(= i 5) "break"]
    [(= i 6) "continue"]
    [(= i 7) "comptime"]
    [(= i 8) "lambda"]
    [(= i 9) "lambda"]
    [(= i 10) "foreach"]
    [(= i 11) "foreach-active"]
    [(= i 12) "spmd-reduce"]
    [(= i 13) "spmd-scan"]
    [(= i 14) "spmd-compact"]
    [(= i 15) "spmd-broadcast"]
    [(= i 16) "spmd-shuffle"]
    [(= i 17) "program-index"]
    [(= i 18) "program-count"]
    [(= i 19) "lane-value"]
    [(= i 20) "__tl_for-owned-state"]
    [(= i 21) "__tl_for-owned-step"]
    [(= i 22) "__tl_for-owned-step-typed"]
    [(= i 23) "foreach"]
    [else "let"]))

(define (macro-output-forms-failed
  [session : cis.InternStructuralSessionHandle]) : String
  (let
    [failed : String ""]
    (for [i (iterator.range 0 25)]
      (if (macro-output-form-round-trips? session i)
        unit
        (set! failed (str_cat.str-cat failed " " (macro-output-form i)))))
    failed))

;; A move-aware resource scope has no declaration spelling; converting one must
;; fail instead of re-parsing as a plain `with` that keeps its cleanup armed.
(define (macro-output-move-aware-rejected?
  [session : cis.InternStructuralSessionHandle]) : bool
  (let
    [body-id : i64 (macro-output-probe-body (macro-output-form 4))]
    (if (< body-id 0)
      false
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [bases : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools))]
        [parsed : ast.AstExpr (ast.ast-expr-segment-bases-get bases body-id)]
        [owner : tc_core.MacroSexprOwner
          (tc_core.macro-sexpr-owner-with-pools pools session)]
        (match (ast.ast-expr-unspan-with-segment-bases bases (& parsed))
          [(WithResource resource-box)
            (match (__tl-box-place resource-box)
              [(WithResource bindings body)
                (let
                  [moved : ast.AstResourceBindingList
                    (ast.ast-resource-binding-list-new)]
                  (for [index
                    (iterator.range
                      0
                      (ast.ast-resource-binding-list-len (& bindings)))]
                    (match (ast.ast-resource-binding-list-get
                      (& bindings)
                      index
                      (ast.ast-resource-binding-fallback))
                      [(Binding name init cleanup _)
                        (ast.ast-resource-binding-list-push
                          (&mut moved)
                          (ast.AstResourceBinding.Binding
                            name
                            init
                            cleanup
                            true))]))
                  (let
                    [move-aware : ast.AstExpr
                      (WithResource
                        (box (ast.AstWithResource.WithResource moved body)))]
                    (match (tc_core.macro-expr-to-spanned-sexpr
                      (& owner)
                      (ast.ast-expr-clone-node (& move-aware))
                      move-aware)
                      [(Err _) true]
                      [(Ok _) false])))])]
          [_ false])))))

(test
  macro-output-expression-forms-round-trip
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        (ast.ast-node-pool-context-capture-active))]
    [failed : String
      (macro-output-forms-failed (tc_core.tc-context-structural-session ctx))]
    [move-aware-rejected? : bool
      (macro-output-move-aware-rejected?
        (tc_core.tc-context-structural-session ctx))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (test.assert-string-eq
      failed
      ""
      "every expression form the parser accepts in a function body -- the scoped arena, scratch, escape and resource forms, break and continue, comptime, typed and untyped lambdas, rank-1 and rank-2 foreach and the SPMD forms, and the compiler-private owned-iteration steps in both spellings -- converts from Decls/Module macro output back to syntax that re-parses as the same kind of expression and converts again to the same syntax")
    (test.assert-true
      move-aware-rejected?
      "a move-aware resource scope in Decls/Module macro output is rejected, not spelled as a plain `with` whose cleanup stays armed")))

(define (tc-type-env-lookup-step [env : tc_core.TcTypeEnv] [name-id : i64]) : TcTypeEnvLookupStep
  (match (tc_core.tc-type-env-view env)
    [(Nil) (Missing)]
    [(Cache cache-ptr _ partial _ below)
      (let
        [ids : tc_i64_i64_map.Map
          (tc_core.tc-type-env-cache-field-at cache-ptr ids tc_i64_i64_map.Map)]
        [values : (__tl_dyn-array ast.AstType)
          (tc_core.tc-type-env-cache-field-at
            cache-ptr
            values
            (__tl_dyn-array ast.AstType))]
        (match (tc_i64_i64_map.get (& ids) name-id)
          [(LookupFound index)
            ;; AstType reads must stay `array-ref` because inline-by-value
            ;; AstType values are multi-word.
            (Found (deref (& (array-ref values index))))]
          [(LookupMissing)
            (if partial
              (Miss below)
              (Missing))]))]
    [(Bind key ty rest)
      (if (= key name-id)
        (Found ty)
        (Miss rest))]))

(define (tc-type-env-unsafe-lookup-step
  [env : tc_core.TcTypeEnv]
  [name-id : i64]) : TcTypeEnvUnsafeLookupStep
  (match (tc_core.tc-type-env-view env)
    [(Nil) (Missing)]
    [(Cache cache-ptr _ partial _ below)
      (let
        [ids : tc_i64_i64_map.Map
          (tc_core.tc-type-env-cache-field-at cache-ptr ids tc_i64_i64_map.Map)]
        [values : (__tl_dyn-array ast.AstType)
          (tc_core.tc-type-env-cache-field-at
            cache-ptr
            values
            (__tl_dyn-array ast.AstType))]
        [unsafe-flags : (__tl_dyn-array i64)
          (tc_core.tc-type-env-cache-field-at
            cache-ptr
            unsafe-flags
            (__tl_dyn-array i64))]
        (match (tc_i64_i64_map.get (& ids) name-id)
          [(LookupFound index)
            ;; AstType read must stay `array-ref`; the unsafe flag is a
            ;; scalar i64 and keeps the previous raw read path.
            (Found
              (deref (& (array-ref values index)))
              (=
                (unsafe
                  (ptr-read
                    (ptr-offset
                      (ptr-cast (__tl_array-data unsafe-flags) : (Ptr i64))
                      index)))
                1))]
          [(LookupMissing)
            (if partial
              (Miss below)
              (Missing))]))]
    [(Bind key ty rest)
      (if (= key name-id)
        (Found ty (tc_core.tc-binding-unsafe-marker-head-id? rest name-id))
        (Miss rest))]))

(cfg
  test
  (define (tc-topenv-membership-job-owned-capacity-smoke?) : bool
    (let
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-a : tc_core.TcTopEnvMembershipState
        (tc_core.tc-job-state-topenv-membership job-a)]
      [state-b : tc_core.TcTopEnvMembershipState
        (tc_core.tc-job-state-topenv-membership job-b)]
      [env-a : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job-a)]
      [env-b : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job-b)]
      [renderable : i64 (ci.intern "membership-job-owned")]
      [renderable-overflow : i64
        (+ tc_core.tc-topenv-renderable-table-capacity 1)]
      [alias-id : i64 (ci.intern "membership-ab-alias")]
      [structural-base : i64 (* (ci.intern-capacity) (ci.intern-capacity))]
      [stress-count : i64 65537]
      (tc_core.tc-topenv-membership-begin! state-a env-a 101 201)
      (tc_core.tc-topenv-membership-begin! state-b env-b 102 202)
      (tc_core.tc-topenv-membership-mark-bound! state-a renderable)
      ;; One more entry than the removed fixed overflow table proves structural
      ;; membership has no hidden 65,536-key ceiling.
      (for [index (iterator.range 0 stress-count)]
        (tc_core.tc-topenv-membership-mark-bound!
          state-a
          (+ structural-base index)))
      (let
        [isolated? : bool
          (and
            (tc_core.tc-topenv-membership-bound? state-a renderable)
            (not (tc_core.tc-topenv-membership-maybe? state-b renderable))
            (tc_core.tc-topenv-membership-bound? state-a structural-base)
            (tc_core.tc-topenv-membership-bound?
              state-a
              (+ structural-base (- stress-count 1)))
            (not (tc_core.tc-topenv-membership-maybe? state-b structural-base)))]
        [enabled-env : tc_core.TcTypeEnv
          (tc_core.tc-bind-alias-id-if-free
            (tc_core.tc-bind-alias-id-if-free env-a alias-id (I64))
            alias-id
            (Bool))]
        [overflow-safe? : bool
          (begin
            ;; A typed ID above the dense prefix remains exact in the
            ;; renderable overflow map; it never enters the structural path.
            (tc_core.tc-topenv-membership-mark-bound!
              state-a
              renderable-overflow)
            (and
              (tc_core.tc-topenv-membership-maybe? state-a renderable)
              (tc_core.tc-topenv-membership-maybe? state-a renderable-overflow)
              (tc_core.tc-topenv-membership-bound? state-a renderable)
              (tc_core.tc-topenv-membership-bound? state-a renderable-overflow)))]
        (tc-job-state-set-topenv-membership-enabled! job-b false)
        (tc_core.tc-topenv-membership-begin! state-b env-b 102 202)
        (let
          [disabled-env : tc_core.TcTypeEnv
            (tc_core.tc-bind-alias-id-if-free
              (tc_core.tc-bind-alias-id-if-free env-b alias-id (I64))
              alias-id
              (Bool))]
          (tc_core.tc-topenv-membership-end! state-a)
          (tc_core.tc-topenv-membership-end! state-b)
          (and
            isolated?
            overflow-safe?
            (match (tc_core.tc-lookup-id enabled-env alias-id)
              [(Ok (I64)) true]
              [_ false])
            (match (tc_core.tc-lookup-id disabled-env alias-id)
              [(Ok (I64)) true]
              [_ false])))))))

(cfg
  test
  (test
    tc-topenv-membership-job-owned-capacity
    (if (tc-topenv-membership-job-owned-capacity-smoke?)
      unit
      (io.panic "typecheck: job-owned top-env membership/capacity smoke failed"))))

(cfg
  test
  (define (tc-env-cache-explicit-head? [env : tc_core.TcTypeEnv]) : bool
    (match (tc_core.tc-type-env-view env)
      [(Cache _ scan-through _ _ _) (not scan-through)]
      [_ false])))

(define (tc-type-env-scoped-stack-with-capacity
  [slot-capacity : i64]
  [mark-capacity : i64]) : tc_core.TcTypeEnvScopedStack
  (tc_core.tc-type-env-scoped-stack-with-capacity-for-state
    (tc_core.tc-job-state-type-env-scoped-state (tc_core.tc-serial-job-state))
    slot-capacity
    mark-capacity))

(define (tc-type-env-scoped-stack-mark-count
  [stack : (& stack tc_core.TcTypeEnvScopedStack)]) : i64
  stack.mark-count)

(define (tc-type-env-scoped-stack-scope-depth
  [stack : (& stack tc_core.TcTypeEnvScopedStack)]) : i64
  stack.scope-depth)

(define (tc-type-env-scoped-empty-mark) : tc_core.TcTypeEnvScopedMark
  (tc_core.TcTypeEnvScopedMark 0 0 0 0))

(define (tc-type-env-scoped-stack-reserve-marks!
  [stack : (&mut stack tc_core.TcTypeEnvScopedStack)]
  [min-capacity : i64]) : unit
  (while (< (array-length stack.marks) min-capacity)
    (__tl_array-push! stack.marks (tc-type-env-scoped-empty-mark)))
  unit)

(define (tc-type-env-scoped-stack-bind-flags-id!
  [stack : (&mut stack tc_core.TcTypeEnvScopedStack)]
  [name-id : i64]
  [ty : ast.AstType]
  [flags : i64]) : unit
  (tc_core.tc-type-env-scoped-stack-push-slot! stack name-id ty flags None))

(define (tc-type-env-scoped-stack-save!
  [stack : (&mut stack tc_core.TcTypeEnvScopedStack)]) : tc_core.TcTypeEnvScopedMark
  (let
    [index : i64 stack.mark-count]
    [mark : tc_core.TcTypeEnvScopedMark
      (tc_core.TcTypeEnvScopedMark
        stack.slot-count
        index
        stack.scope-depth
        stack.cache-generation)]
    (tc-type-env-scoped-stack-reserve-marks! stack (+ index 1))
    (set! (array-ref stack.marks index) mark)
    (set! stack.mark-count (+ index 1))
    (+= stack.scope-depth 1)
    mark))

(define (tc-type-env-scoped-stack-marker-lookup-from
  [stack : (& stack tc_core.TcTypeEnvScopedStack)]
  [marker-kind : tc_core.TcTypeEnvScopedMarkerKind]
  [index : i64]) : TcTypeEnvScopedMarkerLookup
  (if (< index 0)
    Missing
    (let
      [slot : (& stack tc_core.TcTypeEnvScopedSlot)
        (& (array-ref stack.slots index))]
      (if (and
        (tc_core.tc-type-env-scoped-flag?
          slot.flags
          tc_core.tc-type-env-scoped-flag-marker)
        (=
          slot.marker-kind-tag
          (tc_core.tc-type-env-scoped-marker-kind-tag marker-kind)))
        (Found
          slot.name-id
          (deref (& slot.ty))
          slot.scope-depth
          slot.generation)
        (tc-type-env-scoped-stack-marker-lookup-from
          stack
          marker-kind
          (- index 1))))))

(define (tc-type-env-scoped-stack-marker-lookup
  [stack : (& stack tc_core.TcTypeEnvScopedStack)]
  [marker-kind : tc_core.TcTypeEnvScopedMarkerKind]) : TcTypeEnvScopedMarkerLookup
  (tc-type-env-scoped-stack-marker-lookup-from
    stack
    marker-kind
    (- stack.slot-count 1)))

(define (tc-type-env-scoped-sidecar-new) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-from-env (tc_core.tc-empty-env)))

(define (tc-type-env-scoped-sidecar-save!
  [sidecar : (&mut sidecar tc_core.TcTypeEnvScopedSidecar)]) : tc_core.TcTypeEnvScopedMark
  (tc-type-env-scoped-stack-save! (&mut sidecar.stack)))

(define (tc-type-env-scoped-sidecar-enter-unsafe
  [sidecar : tc_core.TcTypeEnvScopedSidecar]) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-bind-marker-id
    sidecar
    (tc_core.tc-unsafe-marker-id)
    (Unit)
    UnsafeContext))

(define (tc-type-env-scoped-sidecar-bind-default-boundary
  [sidecar : tc_core.TcTypeEnvScopedSidecar]) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-bind-marker-id
    sidecar
    (tc_core.tc-default-boundary-id)
    (Unit)
    DefaultBoundary))

(define (tc-type-env-scoped-sidecar-push-region
  [sidecar : tc_core.TcTypeEnvScopedSidecar]
  [region : i64]) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-bind-marker-id
    sidecar
    (tc_core.tc-region-marker-id)
    (Var region)
    Region))

(define (tc-type-env-scoped-sidecar-bind-cleanup-owner
  [sidecar : tc_core.TcTypeEnvScopedSidecar]
  [name-id : i64]) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-bind-marker-id
    sidecar
    (tc_core.tc-cleanup-owner-marker-id)
    (Var name-id)
    CleanupOwner))

(define (tc-type-env-scoped-sidecar-bind-ordinary-arena-owner
  [sidecar : tc_core.TcTypeEnvScopedSidecar]
  [name-id : i64]) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-bind-marker-id
    sidecar
    (tc_core.tc-ordinary-arena-owner-marker-id)
    (Var name-id)
    OrdinaryArenaOwner))

(define (tc-type-env-scoped-sidecar-bind-atomic-arena-owner
  [sidecar : tc_core.TcTypeEnvScopedSidecar]
  [name-id : i64]) : tc_core.TcTypeEnvScopedSidecar
  (tc_core.tc-type-env-scoped-sidecar-bind-marker-id
    sidecar
    (tc_core.tc-atomic-arena-owner-marker-id)
    (Var name-id)
    AtomicArenaOwner))

(define (tc-type-env-scoped-sidecar-bind-unsafe-id
  [sidecar : tc_core.TcTypeEnvScopedSidecar]
  [name-id : i64]
  [ty : ast.AstType]) : tc_core.TcTypeEnvScopedSidecar
  (let
    [next : tc_core.TcTypeEnvScopedSidecar sidecar]
    (tc_core.tc-type-env-scoped-stack-bind-marker-id!
      (&mut next.stack)
      (tc_core.tc-unsafe-decl-marker-id name-id)
      (Unit)
      UnsafeDecl)
    (tc-type-env-scoped-stack-bind-flags-id!
      (&mut next.stack)
      name-id
      ty
      tc_core.tc-type-env-scoped-flag-unsafe)
    next))

(define (tc-type-env-scoped-carrier-new) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-from-env (tc_core.tc-empty-env)))

(define (tc-type-env-scoped-carrier-sidecar
  [carrier : tc_core.TcTypeEnvScopedCarrier]) : tc_core.TcTypeEnvScopedSidecar
  carrier.sidecar)

(define (tc-type-env-scoped-carrier-enter-unsafe
  [carrier : tc_core.TcTypeEnvScopedCarrier]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-enter-unsafe carrier.sidecar)))

(define (tc-type-env-scoped-carrier-bind-default-boundary
  [carrier : tc_core.TcTypeEnvScopedCarrier]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-bind-default-boundary carrier.sidecar)))

(define (tc-type-env-scoped-carrier-push-region
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [region : i64]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-push-region carrier.sidecar region)))

(define (tc-type-env-scoped-carrier-bind-cleanup-owner
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-bind-cleanup-owner carrier.sidecar name-id)))

(define (tc-type-env-scoped-carrier-bind-ordinary-arena-owner
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-bind-ordinary-arena-owner
      carrier.sidecar
      name-id)))

(define (tc-type-env-scoped-carrier-bind-atomic-arena-owner
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-bind-atomic-arena-owner carrier.sidecar name-id)))

(define (tc-type-env-scoped-carrier-bind-unsafe-id
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]
  [ty : ast.AstType]) : tc_core.TcTypeEnvScopedCarrier
  (tc_core.tc-type-env-scoped-carrier-with-sidecar
    (tc_core.tc-global-shared-view carrier)
    (tc-type-env-scoped-sidecar-bind-unsafe-id carrier.sidecar name-id ty)))

(define (tc-type-env-scoped-carrier-lookup-id
  [carrier : (& carrier tc_core.TcTypeEnvScopedCarrier)]
  [name-id : i64]) : tc_core.ResultTcType
  (let
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (owned_view.compiler-owned-reference-shared-view carrier)]
    [sidecar : tc_core.TcTypeEnvScopedSidecar carrier.sidecar]
    [index : i64
      (tc_core.tc-type-env-scoped-stack-lookup-index (& sidecar.stack) name-id)]
    (if (>= index 0)
      (Ok
        (deref
          (& (__tl-project-field (array-ref sidecar.stack.slots index) ty))))
      (tc_core.tc-lookup-persistent-id
        (tc_core.tc-type-env-scoped-sidecar-persistent sidecar)
        name-id))))

(define (tc-type-env-scoped-carrier-name-bound-id?
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : bool
  (let
    [sidecar : tc_core.TcTypeEnvScopedSidecar carrier.sidecar]
    (if (>=
      (tc_core.tc-type-env-scoped-stack-lookup-index (& sidecar.stack) name-id)
      0)
      true
      (tc-name-bound-persistent-id?
        (tc_core.tc-type-env-scoped-sidecar-persistent sidecar)
        name-id))))

(define (tc-type-env-scoped-carrier-bind-alias-id-if-free
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]
  [ty : ast.AstType]) : tc_core.TcTypeEnvScopedCarrier
  (if (tc-type-env-scoped-carrier-name-bound-id?
    (tc_core.tc-global-shared-view carrier)
    name-id)
    carrier
    (tc_core.tc-type-env-scoped-carrier-bind-id carrier name-id ty)))

(define (tc-type-env-scoped-carrier-lookup-unsafe-id
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : tc_core.ResultTcTypeUnsafe
  (let
    [sidecar : tc_core.TcTypeEnvScopedSidecar carrier.sidecar]
    [index : i64
      (tc_core.tc-type-env-scoped-stack-lookup-index (& sidecar.stack) name-id)]
    (if (>= index 0)
      (Ok
        (deref
          (& (__tl-project-field (array-ref sidecar.stack.slots index) ty)))
        (tc_core.tc-type-env-scoped-flag?
          (__tl-project-field (array-ref sidecar.stack.slots index) flags)
          tc_core.tc-type-env-scoped-flag-unsafe))
      (tc-lookup-unsafe-persistent-id
        (tc_core.tc-type-env-scoped-sidecar-persistent sidecar)
        name-id))))

(define (tc-type-env-scoped-carrier-binding-unsafe-id?
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : bool
  (match (tc-type-env-scoped-carrier-lookup-unsafe-id carrier name-id)
    [(Ok _ unsafe) unsafe]
    [(Err _) false]))

(define (tc-type-env-scoped-carrier-ordinary-arena-owner-active?
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : bool
  (tc_core.tc-type-env-scoped-carrier-arena-owner-active?
    carrier
    name-id
    (tc_core.tc-ordinary-arena-owner-marker-id)))

(define (tc-type-env-scoped-carrier-atomic-arena-owner-active?
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : bool
  (tc_core.tc-type-env-scoped-carrier-arena-owner-active?
    carrier
    name-id
    (tc_core.tc-atomic-arena-owner-marker-id)))

(cfg
  test
  (define (tc-stdlib-comptime-syntax-test-is?
    [name-id : i64]
    [want : ast.AstType]) : bool
    (match (tc_core.tc-stdlib-comptime-syntax-type-id
      (tc_core.tc-stdlib-comptime-type-key-id "" name-id))
      [(Some ty) (tc_core.tc-type-eq ty want)]
      [(No) false])))

(cfg
  test
  (define (tc-stdlib-comptime-syntax-test-none? [canonical-id : i64]) : bool
    (match (tc_core.tc-stdlib-comptime-syntax-type-id canonical-id)
      [(Some _) false]
      [(No) true])))

;; The decomposition must agree with the key constructor for every syntax type
;; and reject every other shape that carries one of the same ids.
(test
  tc-stdlib-comptime-syntax-type-id-decomposes-key
  (unless
    (and
      (begin
        (cbi.compiler-builtin-initialize-for-parse!)
        true)
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-Expr
        (Expr))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-ExprList
        (ExprList))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-ExprClause
        (tc_core.tc-macro-expr-clause-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-ExprClauseList
        (tc_core.tc-macro-expr-clause-list-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-ExprBindingClause
        (tc_core.tc-macro-expr-binding-clause-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-ExprBindingClauseList
        (tc_core.tc-macro-expr-binding-clause-list-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-Pattern
        (tc_core.tc-macro-pattern-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-PatternList
        (tc_core.tc-macro-pattern-list-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-MatchArm
        (tc_core.tc-macro-match-arm-type))
      (tc-stdlib-comptime-syntax-test-is?
        cbi.compiler-builtin-id-fix-MatchArmList
        (tc_core.tc-macro-match-arm-list-type))
      ;; A bare base id, the right base under another module, a non-syntax base
      ;; under the right module, a triple key and an invalid id are all misses.
      (tc-stdlib-comptime-syntax-test-none? cbi.compiler-builtin-id-fix-Expr)
      (tc-stdlib-comptime-syntax-test-none?
        (tc_core.tc-qualified-name-key-id
          cbi.compiler-builtin-id-fix-stdlib
          cbi.compiler-builtin-id-fix-Expr))
      (tc-stdlib-comptime-syntax-test-none?
        (tc_core.tc-stdlib-comptime-type-key-id
          ""
          cbi.compiler-builtin-id-fix-string))
      (tc-stdlib-comptime-syntax-test-none?
        (csym.compiler-composite-triple-key-id
          cbi.compiler-builtin-id-fix-stdlib_dot_comptime
          cbi.compiler-builtin-id-fix-Expr
          cbi.compiler-builtin-id-fix-Expr))
      (tc-stdlib-comptime-syntax-test-none? -1))
    (io.panic
      "typecheck: stdlib comptime syntax type key decomposition disagrees")))

(define (tc-name-bound-persistent-id? [env : tc_core.TcTypeEnv] [name-id : i64]) : bool
  (tc_core.tc-name-bound-persistent-key-id?
    env
    (tc_core.tc-env-name-key-id
      (tc_core.tc-type-env-structural-session env)
      name-id)))

(define (tc-lookup-unsafe-persistent-id
  [env : tc_core.TcTypeEnv]
  [name-id : i64]) : tc_core.ResultTcTypeUnsafe
  (tc_core.tc-lookup-unsafe-persistent-key-id
    env
    (tc_core.tc-env-name-key-id
      (tc_core.tc-type-env-structural-session env)
      name-id)
    name-id))

(define (tc-lookup-hygiene-global-id [env : tc_core.TcTypeEnv] [name-id : i64]) : tc_core.ResultTcType
  (tc_core.tc-lookup-hygiene-global-key-scan
    env
    env
    (tc_core.tc-env-name-key-id
      (tc_core.tc-type-env-structural-session env)
      name-id)
    name-id))

(define (tc-lookup-dotted-source-visible
  [ctx : tc_core.TcContext]
  [env : tc_core.TcTypeEnv]
  [name : String]
  [name-id : i64]) : tc_core.ResultTcType
  (tc_core.tc-lookup-dotted-source-visible-mode
    ctx
    env
    ctx
    env
    name
    name-id
    false))

(define (tc-bind-cleanup-owner [env : tc_core.TcTypeEnv] [name-id : i64]) : tc_core.TcTypeEnv
  (tc_core.tc-bind-runtime-marker-id
    env
    (tc_core.tc-cleanup-owner-marker-id)
    (Var name-id)
    CleanupOwner))

(test
  tc-lifetime-render-validates-syntax-owner
  (let
    [previous : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [left : ci.InternCompatState (ci.intern-compat-state-new)]
    [right : ci.InternCompatState (ci.intern-compat-state-new)]
    [source : i64 (ci.intern-compat-state-intern (&mut left) "shadowed")]
    [required : i64 (ci.intern-compat-state-intern (&mut left) "keep")]
    [other : i64 (ci.intern-compat-state-intern (&mut right) "other")]
    [session : cis.InternStructuralSessionHandle
      (cis.intern-structural-session-handle-from-source-names
        (ci.intern-source-name-session-handle-from-state (& left)))]
    [foreign-session : cis.InternStructuralSessionHandle
      (cis.intern-structural-session-handle-from-source-names
        (ci.intern-source-name-session-handle-from-state (& right)))]
    [definition : cis.InternMacroDefinitionIdentity
      (cis.intern-structural-session-macro-definition-identity
        session
        source
        source)]
    [local : i64
      (cis.intern-macro-local-identity-raw
        (cis.intern-structural-session-macro-local-identity
          session
          definition
          0
          source))]
    [foreign-definition : cis.InternMacroDefinitionIdentity
      (cis.intern-structural-session-macro-definition-identity
        foreign-session
        other
        other)]
    [foreign : i64
      (cis.intern-macro-local-identity-raw
        (cis.intern-structural-session-macro-local-identity
          foreign-session
          foreign-definition
          0
          other))]
    [template : i64
      (cis.intern-template-source-identity-raw
        (cis.intern-structural-session-template-source-identity session source))]
    [fresh : i64
      (cis.intern-fresh-local-identity-raw
        (cis.intern-structural-session-fresh-local-identity
          session
          1125899906842624
          source))]
    [invalid : i64
      (cis.intern-structural-key-raw
        (cis.intern-structural-session-key
          session
          (ci.intern-structural-kind-macro-local)
          (cis.intern-macro-definition-identity-raw foreign-definition)
          0
          source))]
    [invalid-source : i64
      (cis.intern-structural-key-raw
        (cis.intern-structural-session-key
          session
          (ci.intern-structural-kind-macro-local)
          (cis.intern-macro-definition-identity-raw definition)
          0
          (ci.intern-capacity)))]
    [_install : unit (ci.intern-compat-state-install! (& left))]
    [names : (__tl_dyn-array i64)
      (__tl_make-array
        source
        local
        template
        fresh
        foreign
        invalid
        invalid-source
        (cis.intern-macro-definition-identity-raw definition)
        -2)]
    [expected : (__tl_dyn-array String)
      (__tl_make-array
        "shadowed"
        "shadowed"
        "shadowed"
        "shadowed"
        (str_cat.str-cat "<id:" (string.int->string foreign) ">")
        (str_cat.str-cat "<id:" (string.int->string invalid) ">")
        (str_cat.str-cat "<id:" (string.int->string invalid-source) ">")
        (str_cat.str-cat
          "<id:"
          (string.int->string
            (cis.intern-macro-definition-identity-raw definition))
          ">")
        "<id:-2>")]
    [want : ast.AstType (ast.ast-ty-ref required (& (I64)))]
    [got : ast.AstType (ast.ast-ty-ref local (& (I64)))]
    [nested : ast.AstType (ast.ast-ty-mut-ref local (& (I64)))]
    [details : (__tl_dyn-array String)
      (__tl_make-array
        (tc_core.tc-lifetime-coercion-outlives-detail local required)
        (tc_core.tc-lifetime-coercion-invariant-detail
          "mutable reference referent type"
          want
          got)
        (tc_core.tc-lifetime-coercion-variance-detail
          "function parameter/result variance"
          (ast.ast-ty-ref required (& (I64)))
          (ast.ast-ty-ref local (& (I64))))
        (tc_core.tc-type-render (ast.ast-ty-ref required (& nested))))]
    [expected-details : (__tl_dyn-array String)
      (__tl_make-array
        (str_cat.str-cat
          (cdiag.compiler-diagnostic-typecheck-tag (LifetimeMismatch))
          "; source lifetime `shadowed` (from macro `shadowed/shadowed`) does not outlive required lifetime `keep`")
        "; source lifetime `shadowed` (from macro `shadowed/shadowed`) cannot satisfy required lifetime `keep` because mutable reference referent type is invariant"
        "; source lifetime `shadowed` (from macro `shadowed/shadowed`) cannot satisfy required lifetime `keep` because function parameter/result variance failed"
        "(& keep (&mut shadowed i64))")]
    [same-slot? : bool
      (=
        (bit-and local (ci.intern-structural-key-index-mask))
        (bit-and foreign (ci.intern-structural-key-index-mask)))]
    [records : (__tl_dyn-array (__tl_dyn-array i64))
      (__tl_make-array
        (__tl_make-array
          (ci.intern-structural-kind-macro-global)
          0
          9
          source
          source)
        (__tl_make-array
          (ci.intern-structural-kind-macro-global)
          1
          9
          source
          source)
        (__tl_make-array
          (ci.intern-structural-kind-macro-global)
          2
          9
          source
          source)
        (__tl_make-array
          (ci.intern-structural-kind-macro-global)
          3
          9
          source
          source)
        (__tl_make-array
          (ci.intern-structural-kind-macro-global)
          4
          9
          source
          source)
        (__tl_make-array (ci.intern-structural-kind-macro-global) 5 9 source -1)
        (__tl_make-array
          (ci.intern-structural-kind-template-source)
          1
          0
          source
          -1)
        (__tl_make-array
          (ci.intern-structural-kind-template-source)
          0
          1
          source
          -1)
        (__tl_make-array (ci.intern-structural-kind-fresh-local) -1 0 source -1)
        (__tl_make-array (ci.intern-structural-kind-fresh-local) 0 1 source -1)
        (__tl_make-array
          (ci.intern-structural-kind-macro-local)
          template
          0
          source
          -1))]
    [record-actual : (__tl_dyn-array String)
      (__tl_make-array String (array-length records))]
    [record-expected : (__tl_dyn-array String)
      (__tl_make-array String (array-length records))]
    (for [index (iterator.range 0 (array-length records))]
      (let
        [row : (& records (__tl_dyn-array i64)) (& (array-ref records index))]
        [raw : i64
          (cis.intern-structural-key-raw
            (cis.intern-structural-session-key
              session
              (array-ref row 0)
              (array-ref row 1)
              (array-ref row 2)
              (array-ref row 3)))]
        (set!
          (array-ref record-actual index)
          (tc_core.tc-lifetime-name-render raw))
        (set!
          (array-ref record-expected index)
          (if (= (array-ref row 4) source)
            "shadowed"
            (str_cat.str-cat "<id:" (string.int->string raw) ">")))))
    (let
      [actual : (__tl_dyn-array String)
        (__tl_make-array String (array-length names))]
      (for [index (iterator.range 0 (array-length names))]
        (set!
          (array-ref actual index)
          (tc_core.tc-lifetime-name-render (array-ref names index))))
      (ci.intern-compat-state-reset! (&mut left))
      (let
        [replacement : i64
          (ci.intern-compat-state-intern (&mut left) "replacement")]
        [next-session : cis.InternStructuralSessionHandle
          (cis.intern-structural-session-handle-from-source-names
            (ci.intern-source-name-session-handle-from-state (& left)))]
        [next-definition : cis.InternMacroDefinitionIdentity
          (cis.intern-structural-session-macro-definition-identity
            next-session
            replacement
            replacement)]
        [next-local : i64
          (cis.intern-macro-local-identity-raw
            (cis.intern-structural-session-macro-local-identity
              next-session
              next-definition
              0
              replacement))]
        [stale : String (tc_core.tc-lifetime-name-render local)]
        [current : String (tc_core.tc-lifetime-name-render next-local)]
        [expected-stale : String
          (str_cat.str-cat "<id:" (string.int->string local) ">")]
        [reused-slot? : bool
          (=
            (bit-and local (ci.intern-structural-key-index-mask))
            (bit-and next-local (ci.intern-structural-key-index-mask)))]
        (ci.intern-compat-state-install! (& previous))
        (test.assert-true same-slot? "foreign identity reuses the same slot")
        (test.assert-true reused-slot? "reset identity reuses the same slot")
        (for [index (iterator.range 0 (array-length records))]
          (test.assert-string-eq
            (& (array-ref record-actual index))
            (& (array-ref record-expected index))
            "compatibility rendering validates syntax record components"))
        (for [index (iterator.range 0 (array-length names))]
          (test.assert-string-eq
            (& (array-ref actual index))
            (& (array-ref expected index))
            "lifetime spelling requires a valid syntax owner and definition"))
        (for [index (iterator.range 0 (array-length details))]
          (test.assert-string-eq
            (& (array-ref details index))
            (& (array-ref expected-details index))
            "lifetime coercion details render the source spelling"))
        (test.assert-string-eq
          (& stale)
          (& expected-stale)
          "stale lifetime cannot alias a reused slot")
        (test.assert-string-eq
          (& current)
          "replacement"
          "current lifetime retains its own spelling")))))

(test
  tc-type-render-hides-elaborated-lifetimes
  (let
    [hidden : i64 (tc_core.tc-elided-lifetime-name 0)]
    [named : i64 (ci.intern "named")]
    (if (and
      (string.eq
        (tc_core.tc-type-render (ast.ast-ty-ref hidden (& (I64))))
        "(& i64)")
      (string.eq
        (tc_core.tc-type-render (ast.ast-ty-mut-ref hidden (& (I64))))
        "(&mut i64)")
      (string.eq
        (tc_core.tc-type-render (ast.ast-ty-ref named (& (I64))))
        "(& named i64)"))
      unit
      (io.panic "typecheck: elaborated lifetime leaked through type rendering"))))

;; The storage of the parameter list eliding a `count`-parameter signature, or
;; -1 when elision fails or changes the count.
(define (tc-elided-signature-param-capacity [count : i64]) : i64
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-active-live)]
    [params : ast.AstParamList (ast.ast-param-list-with-capacity 0)]
    (for [index (iterator.range 0 count)]
      (ast.ast-param-list-push
        (&mut params)
        (ast.ast-param-id (ci.intern "elided") (I64) false)))
    (match (tc_core.tc-elide-function-signature
      (ast.ast-node-pool-context-type-segment-bases pools)
      params
      (I64))
      [(Ok signature)
        (if (= (ast.ast-param-list-len (& signature.params)) count)
          (array-length signature.params.slots)
          -1)]
      [(Err _) -1])))

;; Elision reserves the elided list at its final length, so it leaves no
;; outgrown storage behind (#7943).
(test
  tc-elided-signature-params-reserve-exactly
  (if (and
    (= (tc-elided-signature-param-capacity 0) 0)
    (= (tc-elided-signature-param-capacity 1) 1)
    (= (tc-elided-signature-param-capacity 3) 3)
    (= (tc-elided-signature-param-capacity 9) 9))
    unit
    (io.panic
      "typecheck: an elided parameter list should reserve exactly its length")))

(define (tc-resolve-type-list-with-pools
  [ctx : tc_core.TcContext]
  [pools : ast.AstNodePoolContext]
  [types : ast.AstTypeList]) : ast.AstTypeList
  (let
    [type-bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
    (if (tc_core.tc-type-list-needs-resolution-for-job-and-pools?
      (tc_core.tc-context-job-state ctx)
      pools
      type-bases
      types)
      (tc-resolve-type-list-at-with-pools ctx pools (& types) 0)
      types)))

(define (tc-resolve-type-list-at-with-pools
  [ctx : tc_core.TcContext]
  [pools : ast.AstNodePoolContext]
  [types : (& types ast.AstTypeList)]
  [index : i64]) : ast.AstTypeList
  (if (>= index (ast.ast-type-list-len types))
    (ast.ast-type-list-new)
    (ast.ast-type-cons-with-pools
      pools
      (&
        (tc-resolve-type-with-pools
          ctx
          pools
          (ast.ast-node-pool-context-type-get
            pools
            (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))))
      (& (tc-resolve-type-list-at-with-pools ctx pools types (+ index 1))))))

;; Standalone helpers retain their serial compatibility surface. Production
;; typecheck paths use the explicit job/pool or context variants below.
(define (tc-type-needs-resolution-id? [ty-id : i64]) : bool
  (let
    [state : tc_core.TcTypeResolutionCacheState
      (tc_core.tc-job-state-type-resolution-cache (tc_core.tc-serial-job-state))]
    (tc_core.tc-type-resolution-cache-bind-active-for-state! state)
    (tc_core.tc-type-needs-resolution-id-for-state? state ty-id)))

;; Uncached explicit-pool compatibility twin. Production contexts use the
;; job-owned memo below; standalone pool-isolation tests retain this raw worker.
(define (tc-type-list-needs-resolution-with-bases?
  [type-bases : i64]
  [types : ast.AstTypeList]) : bool
  (tc-type-list-needs-resolution-at-with-bases? type-bases (& types)))

(define (tc-type-list-needs-resolution-at-with-bases?
  [type-bases : i64]
  [types : (& types ast.AstTypeList)]) : bool
  (for [index (iterator.range 0 (ast.ast-type-list-len types))]
    (when
      (tc-type-needs-resolution-id-with-bases?
        type-bases
        (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))
      (return true)))
  false)

(define (tc-type-needs-resolution-id-with-bases?
  [type-bases : i64]
  [ty-id : i64]) : bool
  (tc-type-needs-resolution-with-bases?
    type-bases
    (ast.ast-type-segment-bases-get type-bases ty-id)))

(define (tc-type-needs-resolution-with-bases?
  [type-bases : i64]
  [ty : ast.AstType]) : bool
  (match ty
    [(Func args ret)
      (if (tc-type-list-needs-resolution-with-bases?
        type-bases
        (ast.ty-node-type-list args))
        true
        (tc-type-needs-resolution-id-with-bases? type-bases ret))]
    [(Tuple elems)
      (tc-type-list-needs-resolution-with-bases?
        type-bases
        (ast.ty-node-type-list elems))]
    [(Array elem _) (tc-type-needs-resolution-id-with-bases? type-bases elem)]
    [(DynArray elem) (tc-type-needs-resolution-id-with-bases? type-bases elem)]
    [(Slice elem) (tc-type-needs-resolution-id-with-bases? type-bases elem)]
    [(Box elem) (tc-type-needs-resolution-id-with-bases? type-bases elem)]
    [(Ptr elem) (tc-type-needs-resolution-id-with-bases? type-bases elem)]
    [(MutPtr elem) (tc-type-needs-resolution-id-with-bases? type-bases elem)]
    [(Ref _ inner) (tc-type-needs-resolution-id-with-bases? type-bases inner)]
    [(MutRef _ inner)
      (tc-type-needs-resolution-id-with-bases? type-bases inner)]
    [(Region _ inner)
      (tc-type-needs-resolution-id-with-bases? type-bases inner)]
    [(VarArgs _ _) true]
    [(Var _) true]
    [_ false]))

(test
  tc-source-slash-qualified-negative-name
  (test.assert-false
    (tc_core.tc-source-slash-qualified-id?
      (cis.InternStructuralSessionHandle 0)
      "__internal"
      -1)
    "negative internal names stay outside intern metadata"))

(define (tc-source-dotted-alias-key-cache-get [module-id : i64] [name-id : i64]) : i64
  (tc_core.tc-source-dotted-alias-key-cache-get-for-state
    (& (tc_core.tc-job-state-source-key-cache (tc_core.tc-serial-job-state)))
    (ci.intern-active-table-id)
    (ci.intern-generation)
    module-id
    name-id))

(define (tc-source-dotted-full-path-key-cache-get
  [module-id : i64]
  [name-id : i64]) : i64
  (tc_core.tc-source-dotted-full-path-key-cache-get-for-state
    (& (tc_core.tc-job-state-source-key-cache (tc_core.tc-serial-job-state)))
    (ci.intern-active-table-id)
    (ci.intern-generation)
    module-id
    name-id))

(define (tc-source-qualified-variant-key-cache-get
  [registry-id : i64]
  [module-id : i64]
  [name-id : i64]) : i64
  (tc_core.tc-source-qualified-variant-key-cache-get-for-state
    (& (tc_core.tc-job-state-source-key-cache (tc_core.tc-serial-job-state)))
    (ci.intern-active-table-id)
    (ci.intern-generation)
    registry-id
    module-id
    name-id))

(define (tc-source-dotted-alias-key-cache-put!
  [module-id : i64]
  [name-id : i64]
  [value : i64]) : unit
  (tc_core.tc-source-dotted-alias-key-cache-put-for-state!
    (& (tc_core.tc-job-state-source-key-cache (tc_core.tc-serial-job-state)))
    (ci.intern-active-table-id)
    (ci.intern-generation)
    module-id
    name-id
    value))

(define (tc-source-dotted-full-path-key-cache-put!
  [module-id : i64]
  [name-id : i64]
  [value : i64]) : unit
  (tc_core.tc-source-dotted-full-path-key-cache-put-for-state!
    (& (tc_core.tc-job-state-source-key-cache (tc_core.tc-serial-job-state)))
    (ci.intern-active-table-id)
    (ci.intern-generation)
    module-id
    name-id
    value))

(define (tc-source-qualified-variant-key-cache-put!
  [registry-id : i64]
  [module-id : i64]
  [name-id : i64]
  [value : i64]
  [handle : i64]) : unit
  (tc_core.tc-source-qualified-variant-key-cache-put-for-state!
    (& (tc_core.tc-job-state-source-key-cache (tc_core.tc-serial-job-state)))
    (ci.intern-active-table-id)
    (ci.intern-generation)
    registry-id
    module-id
    name-id
    value
    handle))

(define (tc-lazy-import-summary-backed-stub-count-for-state
  [state : tc_core.TcMacroState]) : i64
  (let
    [lazy-state : tc_core.TcLazyImportState
      (tc_core.tc-macro-state-lazy-import state)]
    [_ready : unit
      (tc_core.tc-lazy-import-stubs-ensure-for-state! state lazy-state)]
    (__tl-project-field
      (tc_core.tc-lazy-import-state-data lazy-state)
      summary-backed-count)))

;; Standalone source APIs and focused smokes use the serial compatibility job.
(define (tc-lazy-import-stub-count) : i64
  (tc_core.tc-lazy-import-stub-count-for-state
    (tc_core.tc-job-state-macro-state (tc_core.tc-serial-job-state))))

(define (tc-lazy-import-summary-backed-stub-count) : i64
  (tc-lazy-import-summary-backed-stub-count-for-state
    (tc_core.tc-job-state-macro-state (tc_core.tc-serial-job-state))))

(define (tc-lazy-import-summary-macro-force-count) : i64
  (tc_core.tc-lazy-import-summary-macro-force-count-for-state
    (tc_core.tc-job-state-macro-state (tc_core.tc-serial-job-state))))

(define (tc-type-handle-cache-entry-lookup
  [state : tc_core.TcTypeHandleCacheState]
  [key : i64]) : TcTypeHandleCacheLookup
  (let
    [data : tc_core.TcTypeHandleCacheStateData
      (tc_core.tc-type-handle-cache-state-data state)]
    (if (> data.keys-address 0)
      (let
        [slot : i64 (tc_core.tc-type-handle-cache-slot key)]
        [keys : (Ptr i64)
          (unsafe
            (int->ptr (cast data.keys-address : u64) : (Ptr i64)))]
        [handles : (Ptr i64)
          (unsafe
            (int->ptr (cast data.handles-address : u64) : (Ptr i64)))]
        (if (=
          (unsafe
            (ptr-read (ptr-offset keys slot)))
          key)
          (Hit
            (unsafe
              (ptr-read (ptr-offset handles slot))))
          Miss))
      Miss)))

(cfg
  test
  (test
    tc-type-handle-cache-job-isolation-and-symbol-rebinding
    (let
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-growth : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-a : tc_core.TcNominalCacheState
        (tc_core.tc-job-state-nominal-cache job-a)]
      [state-b : tc_core.TcNominalCacheState
        (tc_core.tc-job-state-nominal-cache job-b)]
      [state-growth : tc_core.TcNominalCacheState
        (tc_core.tc-job-state-nominal-cache job-growth)]
      [name-id : i64 137]
      [cache-key : i64 name-id]
      [map-key : i64 (csym.compiler-symbol-name-id-key name-id)]
      [symbols-a : csym.CompilerSymbols
        (csym.compiler-symbols-add-type-alias-key-id
          (& (csym.compiler-symbols-empty))
          map-key
          101)]
      [symbols-b : csym.CompilerSymbols
        (csym.compiler-symbols-add-type-alias-key-id
          (& (csym.compiler-symbols-empty))
          map-key
          202)]
      [symbols-growth : csym.CompilerSymbols (csym.compiler-symbols-empty)]
      [stamp-a : csym.CompilerSymbolsMapStamp
        (csym.compiler-symbols-type-map-stamp (& symbols-a))]
      [stamp-b : csym.CompilerSymbolsMapStamp
        (csym.compiler-symbols-type-map-stamp (& symbols-b))]
      [positive-a : i64
        (tc_core.tc-type-handle-lookup-id
          state-a
          (& symbols-a)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [positive-a-hit : i64
        (tc_core.tc-type-handle-lookup-id
          state-a
          (& symbols-a)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [positive-a-entry? : bool
        (match (tc-type-handle-cache-entry-lookup
          (tc_core.tc-nominal-cache-type-handles state-a)
          cache-key)
          [(Hit handle) (= handle 101)]
          [(Miss) false])]
      [positive-b : i64
        (tc_core.tc-type-handle-lookup-id
          state-b
          (& symbols-b)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [positive-b-hit : i64
        (tc_core.tc-type-handle-lookup-id
          state-b
          (& symbols-b)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [negative : i64
        (tc_core.tc-type-handle-lookup-id
          state-growth
          (& symbols-growth)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [negative-hit : i64
        (tc_core.tc-type-handle-lookup-id
          state-growth
          (& symbols-growth)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [negative-entry? : bool
        (match (tc-type-handle-cache-entry-lookup
          (tc_core.tc-nominal-cache-type-handles state-growth)
          cache-key)
          [(Hit handle) (= handle -1)]
          [(Miss) false])]
      [growth-before : csym.CompilerSymbolsMapStamp
        (csym.compiler-symbols-type-map-stamp (& symbols-growth))]
      [symbols-growth-next : csym.CompilerSymbols
        (csym.compiler-symbols-add-type-alias-key-id
          (& symbols-growth)
          map-key
          303)]
      [growth-after : csym.CompilerSymbolsMapStamp
        (csym.compiler-symbols-type-map-stamp (& symbols-growth-next))]
      [after-add : i64
        (tc_core.tc-type-handle-lookup-id
          state-growth
          (& symbols-growth-next)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [owner-rebound : i64
        (tc_core.tc-type-handle-lookup-id
          state-a
          (& symbols-b)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [owner-returned : i64
        (tc_core.tc-type-handle-lookup-id
          state-a
          (& symbols-a)
          name-id
          tc_core.tc-type-handle-lookup-caller-resolver)]
      [data-a : tc_core.TcTypeHandleCacheStateData
        (tc_core.tc-type-handle-cache-state-data
          (tc_core.tc-nominal-cache-type-handles state-a))]
      [data-b : tc_core.TcTypeHandleCacheStateData
        (tc_core.tc-type-handle-cache-state-data
          (tc_core.tc-nominal-cache-type-handles state-b))]
      [data-growth : tc_core.TcTypeHandleCacheStateData
        (tc_core.tc-type-handle-cache-state-data
          (tc_core.tc-nominal-cache-type-handles state-growth))]
      (if (and
        (not (= state-a.address state-b.address))
        (not (= stamp-a.owner stamp-b.owner))
        (= positive-a 101)
        (= positive-a-hit 101)
        positive-a-entry?
        (= positive-b 202)
        (= positive-b-hit 202)
        (= negative -1)
        (= negative-hit -1)
        negative-entry?
        (= growth-before.owner growth-after.owner)
        (= growth-after.generation (+ growth-before.generation 1))
        (= after-add 303)
        (= owner-rebound 202)
        (= owner-returned 101)
        (= data-a.symbols-owner stamp-a.owner)
        (= data-a.symbols-generation stamp-a.generation)
        (= data-b.symbols-owner stamp-b.owner)
        (= data-b.symbols-generation stamp-b.generation)
        (= data-growth.symbols-owner growth-after.owner)
        (= data-growth.symbols-generation growth-after.generation))
        unit
        (io.panic
          "typecheck: type-handle cache isolation/rebinding self-test failed")))))

;; The first id after START whose cache slot equals KEY's, so a lookup of it
;; evicts KEY's entry.
(define (tc-type-handle-cache-colliding-id [key : i64] [start : i64]) : i64
  (if (and
    (not (= start key))
    (=
      (tc_core.tc-type-handle-cache-slot start)
      (tc_core.tc-type-handle-cache-slot key)))
    start
    (tc-type-handle-cache-colliding-id key (+ start 1))))

(cfg
  test
  (test
    tc-type-handle-cache-move-kind-lane-follows-key-and-stamp
    (let
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state : tc_core.TcNominalCacheState
        (tc_core.tc-job-state-nominal-cache job)]
      [name-id : i64 137]
      [map-key : i64 (csym.compiler-symbol-name-id-key name-id)]
      [symbols-a : csym.CompilerSymbols
        (csym.compiler-symbols-add-type-alias-key-id
          (& (csym.compiler-symbols-empty))
          map-key
          101)]
      [symbols-b : csym.CompilerSymbols
        (csym.compiler-symbols-add-type-alias-key-id
          (& (csym.compiler-symbols-empty))
          map-key
          202)]
      ;; An unbound cache neither answers nor records a kind.
      [unbound-set : unit
        (tc_core.tc-type-handle-cache-move-kind-set!
          state
          (& symbols-a)
          name-id
          2)]
      [unbound : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-a) name-id)]
      [_bind : i64
        (tc_core.tc-type-handle-lookup-id
          state
          (& symbols-a)
          name-id
          tc_core.tc-type-handle-lookup-caller-move-kind)]
      [fresh : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-a) name-id)]
      [_record : unit
        (tc_core.tc-type-handle-cache-move-kind-set!
          state
          (& symbols-a)
          name-id
          2)]
      [recorded : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-a) name-id)]
      ;; A key that is not the slot's current key is not recorded.
      [other-id : i64 (tc-type-handle-cache-colliding-id name-id 1)]
      [_absent-set : unit
        (tc_core.tc-type-handle-cache-move-kind-set!
          state
          (& symbols-a)
          other-id
          1)]
      [still-recorded : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-a) name-id)]
      ;; Another stamp neither sees the kind nor, once rebound, keeps it.
      [other-stamp : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-b) name-id)]
      [_rebind : i64
        (tc_core.tc-type-handle-lookup-id
          state
          (& symbols-b)
          name-id
          tc_core.tc-type-handle-lookup-caller-move-kind)]
      [rebound : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-b) name-id)]
      [_record-b : unit
        (tc_core.tc-type-handle-cache-move-kind-set!
          state
          (& symbols-b)
          name-id
          1)]
      ;; Evicting the slot resets the kind for both the old and the new key.
      [_evict : i64
        (tc_core.tc-type-handle-lookup-id
          state
          (& symbols-b)
          other-id
          tc_core.tc-type-handle-lookup-caller-move-kind)]
      [evicted : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-b) name-id)]
      [evictor : i64
        (tc_core.tc-type-handle-cache-move-kind state (& symbols-b) other-id)]
      (if (and
        (= unbound 0)
        (= fresh 0)
        (= recorded 2)
        (= still-recorded 2)
        (= other-stamp 0)
        (= rebound 0)
        (= evicted 0)
        (= evictor 0))
        unit
        (io.panic
          "typecheck: type-handle cache move-kind lane self-test failed")))))

(define (tc-resolve-type-with-pools
  [ctx : tc_core.TcContext]
  [pools : ast.AstNodePoolContext]
  [ty : ast.AstType]) : ast.AstType
  (let
    [type-bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
    (if (tc_core.tc-type-needs-resolution-for-job-and-pools?
      (tc_core.tc-context-job-state ctx)
      pools
      type-bases
      (deref (& ty)))
      (match ty
        [(Func args ret)
          (ast.ast-ty-func-with-pools
            pools
            (tc-resolve-type-list-with-pools
              ctx
              pools
              (ast.ast-node-pool-context-type-list pools args))
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools ret))))]
        [(Tuple elems)
          (ast.ast-ty-tuple-with-pools
            pools
            (tc-resolve-type-list-with-pools
              ctx
              pools
              (ast.ast-node-pool-context-type-list pools elems)))]
        [(Array elem len)
          (ast.ast-ty-array-with-pools
            pools
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools elem)))
            len)]
        [(DynArray elem)
          (ast.ast-ty-dyn-array-with-pools
            pools
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools elem))))]
        [(Slice elem)
          (ast.ast-ty-slice-with-pools
            pools
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools elem))))]
        [(Box elem)
          (ast.ast-ty-box-with-pools
            pools
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools elem))))]
        [(Ptr elem)
          (ast.ast-ty-ptr-with-pools
            pools
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools elem))))]
        [(MutPtr elem)
          (ast.ast-ty-mut-ptr-with-pools
            pools
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools elem))))]
        [(Ref region inner)
          (ast.ast-ty-ref-with-pools
            pools
            region
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools inner))))]
        [(MutRef region inner)
          (ast.ast-ty-mut-ref-with-pools
            pools
            region
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools inner))))]
        [(Region region inner)
          (ast.ast-ty-region-with-pools
            pools
            region
            (&
              (tc-resolve-type-with-pools
                ctx
                pools
                (ast.ast-node-pool-context-type-get pools inner))))]
        [(VarArgs name lifetimes)
          (tc_core.tc-resolve-type-name-with-args
            ctx
            (tc_core.tc-hygiene-name-text-id-for-session
              (tc_core.tc-context-structural-session ctx)
              name)
            name
            (ast.ast-lifetime-list-from-store
              (ast.ast-node-pool-context-type-segment-bases (& pools))
              lifetimes))]
        [(Var name)
          (tc_core.tc-resolve-type-name
            ctx
            (tc_core.tc-hygiene-name-text-id-for-session
              (tc_core.tc-context-structural-session ctx)
              name)
            name)]
        [_ ty])
      ty)))

(define (tc-spmd-env-pop [env : tc_core.TcSpmdEnv] [count : i64]) : tc_core.TcSpmdEnv
  (if (<= count 0)
    env
    (let
      [next-len : i64 (- (tc_core.tc-spmd-env-len env) count)]
      (tc_core.tc-spmd-env-restore env (tc_core.TcSpmdEnvMark next-len)))))

(define (tc-type-env-cache-raw-fields-match? [env : tc_core.TcTypeEnv]) : bool
  (let
    [cache-ptr : (Ptr tc_core.TcTypeEnvCache)
      (tc_core.tc-type-env-cache-ptr
        env.store
        (tc_core.tc-type-env-cache-index env.head))]
    [cache : tc_core.TcTypeEnvCache (tc_core.tc-type-env-cache-at cache-ptr)]
    [raw-shadow : (__tl_dyn-array i64)
      (tc_core.tc-type-env-cache-field-at
        cache-ptr
        shadow-flags
        (__tl_dyn-array i64))]
    (and
      (unsafe
        (=
          (ptr->int (__tl_array-data raw-shadow))
          (ptr->int (__tl_array-data cache.shadow-flags))))
      (=
        (tc_core.tc-type-env-cache-field-at cache-ptr scan-through bool)
        cache.scan-through)
      (=
        (tc_core.tc-type-env-cache-field-at cache-ptr partial bool)
        cache.partial)
      (= (tc_core.tc-type-env-cache-field-at cache-ptr rest i64) cache.rest)
      (= (tc_core.tc-type-env-cache-field-at cache-ptr below i64) cache.below))))

(define (tc-type-env-cache-raw-fields-smoke?) : bool
  (let
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id
          (tc_core.tc-empty-env)
          (ci.intern "raw-cache-base")
          (I64)))]
    [layer : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache-layer-over-explicit
        (tc_core.tc-bind-id base (ci.intern "raw-cache-layer") (Bool)))]
    (and
      (tc-type-env-cache-raw-fields-match? base)
      (tc-type-env-cache-raw-fields-match? layer))))

(define (tc-type-env-raw-layout-smoke?) : bool
  (let
    [dyn-bindings : i64
      (comptime (size-of (type (__tl_dyn-array TcTypeEnvBinding))))]
    [dyn-caches : i64
      (comptime (size-of (type (__tl_dyn-array TcTypeEnvCache))))]
    [caches-base : i64 (+ dyn-bindings 16)]
    [tail-base : i64 (+ (+ caches-base dyn-caches) 16)]
    (and
      (tc-type-env-cache-raw-fields-smoke?)
      (= (comptime (offset-of (type TcTypeEnvBinding) name-id)) 0)
      (= (comptime (offset-of (type TcTypeEnvBinding) ty)) 8)
      (= (comptime (offset-of (type TcTypeEnvBinding) parent)) 32)
      (= (comptime (offset-of (type TcTypeEnvStore) bindings)) 0)
      (=
        (comptime (offset-of (type TcTypeEnvStore) binding-capacity))
        dyn-bindings)
      (=
        (comptime (offset-of (type TcTypeEnvStore) binding-len))
        (+ dyn-bindings 8))
      (= (comptime (offset-of (type TcTypeEnvStore) owner-arena)) tail-base)
      (=
        (comptime
          (offset-of (type TcTypeEnvStore) topenv-membership-state-address))
        (+ tail-base 8))
      (=
        (comptime (offset-of (type TcTypeEnvStore) chain-state))
        (+ tail-base 16))
      (=
        (comptime (offset-of (type TcTypeEnvStore) structural-session-address))
        (+ tail-base 24))
      (=
        (comptime
          (offset-of (type TcTypeEnvStore) type-resolution-cache-state-address))
        (+ tail-base 32))
      ;; The structural top-env index reads these four through raw word offsets,
      ;; so they must stay first and stay one word wide.
      (= (comptime (offset-of (type TcTypeEnvCache) chain-depth)) 0)
      (= (comptime (offset-of (type TcTypeEnvCache) chain-seq)) 8)
      (= (comptime (offset-of (type TcTypeEnvCache) chain-jumps-address)) 16)
      (= (comptime (offset-of (type TcTypeEnvCache) chain-prev-address)) 24))))

(define (tc-type-env-owner-arena-smoke?) : bool
  (let
    [base-id : i64 (ci.intern "owner-arena-base")]
    [filler-id : i64 (ci.intern "owner-arena-filler")]
    [home : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make_small)]
    [scratch : i64 (arena.tl_arena_make_small)]
    [_owner-current : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) base-id (String))]
    [first-cache : tc_core.TcTypeEnv (tc_core.tc-env-with-cache base)]
    [grown : tc_core.TcTypeEnv
      (tc_core.TcTypeEnv base.store base.head base.abi-pad)]
    [latest-cache : tc_core.TcTypeEnv
      (tc_core.TcTypeEnv first-cache.store first-cache.head first-cache.abi-pad)]
    [binding-restored? : bool false]
    [latest-cache-valid? : bool false]
    (unsafe
      (arena.tl_arena_set scratch))
    ;; Extend a store created in `owner` while an unrelated scratch arena is
    ;; current. Segment allocation must use the store owner and restore the
    ;; scratch arena before returning.
    (for [index
      (iterator.range 0 (+ (tc_core.tc-type-env-binding-segment-capacity) 8))]
      (set! grown (tc_core.tc-bind-id grown filler-id (I64))))
    (set! binding-restored? (= (arena.tl_arena_current) scratch))
    ;; Exercise cache-segment rollover through the same owner switch. The
    ;; newer cache payloads intentionally live only until scratch is
    ;; destroyed; `first-cache` was built in owner and must remain valid.
    (for [cache-index
      (iterator.range 0 (+ (tc_core.tc-type-env-cache-segment-capacity) 2))]
      (set! latest-cache (tc_core.tc-env-with-cache grown)))
    (set!
      latest-cache-valid?
      (match (tc_core.tc-lookup-id latest-cache base-id)
        [(Ok (String)) true]
        [_ false]))
    (let
      [scratch-restored? : bool (= (arena.tl_arena_current) scratch)]
      (unsafe
        (arena.tl_arena_set home)
        (arena.tl_arena_destroy scratch))
      ;; Destroying scratch must not invalidate either the retained
      ;; first-segment snapshot or the head in the later owner segment.
      (let
        [base-alive? : bool
          (match (tc_core.tc-lookup-id base base-id)
            [(Ok (String)) true]
            [_ false])]
        [grown-alive? : bool
          (match (tc_core.tc-lookup-id grown base-id)
            [(Ok (String)) true]
            [_ false])]
        [first-cache-alive? : bool
          (match (tc_core.tc-lookup-id first-cache base-id)
            [(Ok (String)) true]
            [_ false])]
        (unsafe
          (arena.tl_arena_set home)
          (arena.tl_arena_destroy owner))
        (and
          binding-restored?
          scratch-restored?
          latest-cache-valid?
          base-alive?
          grown-alive?
          first-cache-alive?)))))

;; Entries in STORE-HANDLE's chain index, or -1 without one.
(define (tc-type-env-chain-index-len [store-handle : i64]) : i64
  (let
    [address : i64 (tc_core.tc-chain-state-address store-handle)]
    (if (> address 0)
      (let
        [state : tc_core.TcChainIndex (tc_core.tc-chain-state-read address)]
        (tc_i64_i64_map.len (& state.map)))
      -1)))

;; A function-local store fork (#8375) grows its bindings, cache layers and
;; chain index in the current scratch, sees every parent binding through the
;; inherited head, shares the parent's index until its first layer, and leaves
;; the parent's store, index and lookups unchanged after the scratch is
;; rewound. A parent without an index keeps none.
(define (tc-type-env-function-store-fork-smoke?) : bool
  (let
    [base-id : i64 (ci.intern "fork-parent-base")]
    [kept-id : i64 (ci.intern "fork-parent-kept")]
    [local-id : i64 (ci.intern "fork-local")]
    [home : i64 (arena.tl_arena_current)]
    [owner : i64 (arena.tl_arena_make_small)]
    [scratch : i64 (arena.tl_arena_make_small)]
    [_owner-current : unit
      (unsafe
        (arena.tl_arena_set owner))]
    [parent : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id
          (tc_core.tc-bind-id (tc_core.tc-empty-env) base-id (String))
          kept-id
          (I64)))]
    [plain : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) base-id (String))]
    [parent-store : tc_core.TcTypeEnvStore
      (tc_core.tc-type-env-store-read parent.store)]
    [parent-chain : i64 (tc_core.tc-chain-state-address parent.store)]
    [parent-chain-len : i64 (tc-type-env-chain-index-len parent.store)]
    [fork-ok : bool false]
    (unsafe
      (arena.tl_arena_set scratch))
    (let
      [mark : i64 (arena.tl_region_mark)]
      [reader : tc_core.TcTypeEnv
        (tc_core.tc-type-env-fork-function-store parent)]
      [fork : tc_core.TcTypeEnv
        (tc_core.tc-type-env-fork-function-store parent)]
      [plain-fork : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-type-env-fork-function-store plain))]
      ;; Shadow a parent name, then cross two binding segments and several
      ;; cache segments.
      (set! fork (tc_core.tc-bind-id fork base-id (Bool)))
      (for [index
        (iterator.range 0 (+ (tc_core.tc-type-env-binding-segment-capacity) 8))]
        (set! fork (tc_core.tc-bind-id fork local-id (I64))))
      (for [index
        (iterator.range 0 (+ (tc_core.tc-type-env-cache-segment-capacity) 2))]
        (set! fork (tc_core.tc-env-with-cache fork)))
      (set!
        fork-ok
        (and
          (match (tc_core.tc-lookup-id fork base-id)
            [(Ok (Bool)) true]
            [_ false])
          (match (tc_core.tc-lookup-id fork kept-id)
            [(Ok (I64)) true]
            [_ false])
          (match (tc_core.tc-lookup-id fork local-id)
            [(Ok (I64)) true]
            [_ false])
          (match (tc_core.tc-lookup-id reader base-id)
            [(Ok (String)) true]
            [_ false])
          (= (tc_core.tc-chain-state-address reader.store) parent-chain)
          (= (tc_core.tc-chain-store-owner fork.store) scratch)
          (> (tc_core.tc-chain-state-address fork.store) 0)
          (not (= (tc_core.tc-chain-state-address fork.store) parent-chain))
          (>= (tc-type-env-chain-index-len fork.store) parent-chain-len)
          (> (tc_core.tc-chain-state-address plain-fork.store) 0)
          (match (tc_core.tc-lookup-id plain-fork base-id)
            [(Ok (String)) true]
            [_ false])))
      (unsafe
        (arena.tl_region_reset mark)))
    (unsafe
      (arena.tl_arena_set home)
      (arena.tl_arena_destroy scratch))
    (let
      [after : tc_core.TcTypeEnvStore
        (tc_core.tc-type-env-store-read parent.store)]
      [after-chain : i64 (tc_core.tc-chain-state-address parent.store)]
      [result : bool
        (and
          fork-ok
          (> parent-chain-len 0)
          (= after.binding-len parent-store.binding-len)
          (= after.cache-len parent-store.cache-len)
          (= after-chain parent-chain)
          (= (tc-type-env-chain-index-len parent.store) parent-chain-len)
          (= (tc_core.tc-chain-state-address plain.store) 0)
          (match (tc_core.tc-lookup-id parent base-id)
            [(Ok (String)) true]
            [_ false])
          (match (tc_core.tc-lookup-id parent kept-id)
            [(Ok (I64)) true]
            [_ false])
          (match (tc_core.tc-lookup-id parent local-id)
            [(Ok _) false]
            [_ true]))]
      (unsafe
        (arena.tl_arena_set home)
        (arena.tl_arena_destroy owner))
      result)))

(test
  tc-type-env-function-store-fork
  (test.assert-true
    (tc-type-env-function-store-fork-smoke?)
    "a function-local store fork never touches its parent's store or index"))

(define (tc-type-env-segmented-snapshot-smoke?) : bool
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [branch-id : i64 (ci.intern "branch")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) (ci.intern "base") (String))]
    [left : tc_core.TcTypeEnv (tc_core.tc-bind-id base branch-id (I64))]
    [right : tc_core.TcTypeEnv (tc_core.tc-bind-id base branch-id (Bool))]
    [left-cached : tc_core.TcTypeEnv (tc_core.tc-env-with-cache left)]
    [right-cached : tc_core.TcTypeEnv (tc_core.tc-env-with-cache right)]
    [segment-id : i64 (ci.intern "segment-base")]
    [segment-base : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) segment-id (String))]
    [segment-grown : tc_core.TcTypeEnv
      (tc_core.TcTypeEnv
        segment-base.store
        segment-base.head
        segment-base.abi-pad)]
    [cache-segment-id : i64 (ci.intern "cache-segment-base")]
    [cache-segment-base : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) cache-segment-id (String))]
    [cache-segment-first : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache cache-segment-base)]
    [cache-segment-latest : tc_core.TcTypeEnv
      (tc_core.TcTypeEnv
        cache-segment-first.store
        cache-segment-first.head
        cache-segment-first.abi-pad)]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-return-type
        (tc_core.tc-bind-id
          (tc_core.tc-bind-id
            (tc_core.tc-push-region-id
              (tc_core.tc-empty-env)
              (ci.intern "arena"))
            (ci.intern "x")
            (I64))
          (ci.intern "x")
          (Bool))
        (I64))]
    [cached : tc_core.TcTypeEnv (tc_core.tc-env-with-cache env)]
    ;; Force more than one binding segment, then branch from the retained
    ;; first-segment snapshot after the store has advanced.
    (for [segment-index
      (iterator.range 0 (+ (tc_core.tc-type-env-binding-segment-capacity) 8))]
      (set!
        segment-grown
        (tc_core.tc-bind-id
          segment-grown
          (ci.intern
            (str_cat.str-cat "segment-" (string.int->string segment-index)))
          (I64))))
    (for [cache-segment-index
      (iterator.range 0 (+ (tc_core.tc-type-env-cache-segment-capacity) 2))]
      (set!
        cache-segment-latest
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            cache-segment-base
            (ci.intern
              (str_cat.str-cat
                "cache-segment-"
                (string.int->string cache-segment-index)))
            (I64)))))
    (let
      [segment-sibling : tc_core.TcTypeEnv
        (tc_core.tc-bind-id segment-base segment-id (Bool))]
      (and
        (tc-type-env-raw-layout-smoke?)
        (tc-type-env-owner-arena-smoke?)
        (match (tc_core.tc-lookup-id base branch-id)
          [(Err _) true]
          [_ false])
        (match (tc_core.tc-lookup-id left branch-id)
          [(Ok (I64)) true]
          [_ false])
        (match (tc_core.tc-lookup-id right branch-id)
          [(Ok (Bool)) true]
          [_ false])
        (match (tc_core.tc-lookup-id left-cached branch-id)
          [(Ok (I64)) true]
          [_ false])
        (match (tc_core.tc-lookup-id right-cached branch-id)
          [(Ok (Bool)) true]
          [_ false])
        (match (tc_core.tc-lookup-id segment-base segment-id)
          [(Ok (String)) true]
          [_ false])
        (match (tc_core.tc-lookup-id segment-grown segment-id)
          [(Ok (String)) true]
          [_ false])
        (match (tc_core.tc-lookup-id segment-sibling segment-id)
          [(Ok (Bool)) true]
          [_ false])
        (match (tc_core.tc-lookup-id cache-segment-first cache-segment-id)
          [(Ok (String)) true]
          [_ false])
        (match (tc_core.tc-lookup-id cache-segment-latest cache-segment-id)
          [(Ok (String)) true]
          [_ false])
        (= (tc_core.tc-env-cache-count cached) 4)
        (match (tc_core.tc-lookup-id cached (ci.intern "x"))
          [(Ok (Bool)) true]
          [_ false])
        (match (tc_core.tc-current-return-type env)
          [(Ok (I64)) true]
          [_ false])
        (match (tc_core.tc-active-region env)
          [(Some region) (= region (ci.intern "arena"))]
          [_ false])
        (tc_core.tc-lifetime-visible-id? env (ci.intern "arena"))))))

(test
  tc-type-env-segmented-snapshots
  (if (tc-type-env-segmented-snapshot-smoke?)
    unit
    (io.panic "typecheck: segmented environment snapshot smoke failed")))

(define (tc-type-env-cache-head? [env : tc_core.TcTypeEnv]) : bool
  (match (tc_core.tc-type-env-view env)
    [(Cache _ _ _ _ _) true]
    [_ false]))

(define (tc-type-env-cache-partial-head? [env : tc_core.TcTypeEnv]) : bool
  (match (tc_core.tc-type-env-view env)
    [(Cache _ _ partial _ _) partial]
    [_ false]))

(define (tc-type-env-bind-many [env : tc_core.TcTypeEnv] [count : i64]) : tc_core.TcTypeEnv
  (let
    [out : tc_core.TcTypeEnv env]
    (for [i (iterator.range 0 count)]
      (set!
        out
        (tc_core.tc-bind-id
          out
          (ci.intern (str_cat.str-cat "local" (string.int->string i)))
          (I64))))
    out))

(defstruct TcTypeEnvBindManyEndpoints
  (env tc_core.TcTypeEnv)
  (first-id i64)
  (last-id i64))

(define (tc-type-env-bind-many-endpoints
  [env : tc_core.TcTypeEnv]
  [count : i64]) : TcTypeEnvBindManyEndpoints
  (let
    [out : tc_core.TcTypeEnv env]
    [first-id : i64 -1]
    [last-id : i64 -1]
    (for [i (iterator.range 0 count)]
      (let
        [name-id : i64
          (ci.intern (str_cat.str-cat "local" (string.int->string i)))]
        (if (= i 0)
          (set! first-id name-id)
          unit)
        (set! last-id name-id)
        (set! out (tc_core.tc-bind-id out name-id (I64)))))
    (TcTypeEnvBindManyEndpoints out first-id last-id)))

(define (tc-type-env-local-cache-behavior-smoke?) : bool
  (let
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id
          (tc_core.tc-empty-env)
          (ci.intern "global")
          (String)))]
    [marked : tc_core.TcTypeEnv
      (tc_core.tc-bind-return-type
        (tc_core.tc-bind-unsafe-id
          (tc_core.tc-push-region-id base (ci.intern "arena"))
          (ci.intern "danger")
          (I64))
        (I64))]
    [shadowed : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-bind-id marked (ci.intern "shadow") (I64))
        (ci.intern "shadow")
        (Bool))]
    [cached : tc_core.TcTypeEnv
      (tc-type-env-bind-many shadowed (- (tc_core.tc-local-cache-threshold) 6))]
    (and
      (tc-type-env-cache-head? cached)
      (match (tc_core.tc-lookup-id cached (ci.intern "shadow"))
        [(Ok (Bool)) true]
        [_ false])
      (match (tc_core.tc-lookup-id cached (ci.intern "global"))
        [(Ok (String)) true]
        [_ false])
      (match (tc_core.tc-lookup-unsafe-id cached (ci.intern "danger"))
        [(Ok (I64) unsafe) unsafe]
        [_ false])
      (match (tc_core.tc-lookup-id cached (ci.intern "missing"))
        [(Err message)
          (string.eq
            message
            (cdiag.compiler-diagnostic-typecheck-tagged
              (UnboundName)
              "typecheck: unbound name missing"))]
        [_ false])
      (match (tc_core.tc-current-return-type cached)
        [(Ok (I64)) true]
        [_ false])
      (match (tc_core.tc-active-region cached)
        [(Some region) (= region (ci.intern "arena"))]
        [_ false])
      (tc_core.tc-lifetime-visible-id? cached (ci.intern "shadow")))))

(define (tc-type-env-local-cache-default-shadow-smoke?) : bool
  (let
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache (tc_core.tc-default-env))]
    [shadowed : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        base
        (ci.intern "__tl_string_length")
        (tc_core.tc-fn1 (I64) (I64)))]
    [cached : tc_core.TcTypeEnv
      (tc-type-env-bind-many shadowed (- (tc_core.tc-local-cache-threshold) 1))]
    (and
      (tc-type-env-cache-head? cached)
      (not
        (tc_core.tc-default-builtin-unshadowed-id?
          cached
          cbi.compiler-builtin-id-tl-private-string-length)))))

(define (tc-type-env-local-cache-partial-layer-smoke?) : bool
  (let
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id
          (tc_core.tc-empty-env)
          (ci.intern "global")
          (String)))]
    [layer1 : tc_core.TcTypeEnv
      (tc-type-env-bind-many base (tc_core.tc-local-cache-threshold))]
    [older-shadow : tc_core.TcTypeEnv
      (tc_core.tc-bind-id layer1 (ci.intern "shadow") (I64))]
    [layer2 : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        older-shadow
        (- (tc_core.tc-local-cache-threshold) 1))]
    [newer-shadow : tc_core.TcTypeEnv
      (tc_core.tc-bind-id layer2 (ci.intern "shadow") (Bool))]
    [layer3 : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        newer-shadow
        (- (tc_core.tc-local-cache-threshold) 1))]
    (and
      (tc-type-env-cache-partial-head? layer1)
      (tc-type-env-cache-partial-head? layer2)
      (tc-type-env-cache-partial-head? layer3)
      (= (tc_core.tc-env-partial-layer-depth layer3) 3)
      (match (tc_core.tc-lookup-id layer3 (ci.intern "global"))
        [(Ok (String)) true]
        [_ false])
      (match (tc_core.tc-lookup-id layer2 (ci.intern "shadow"))
        [(Ok (I64)) true]
        [_ false])
      (match (tc_core.tc-lookup-id layer3 (ci.intern "shadow"))
        [(Ok (Bool)) true]
        [_ false]))))

(define (tc-type-env-local-cache-default-shadow-partial-miss-smoke?) : bool
  (let
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache (tc_core.tc-default-env))]
    [shadowed : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        base
        (ci.intern "__tl_string_length")
        (tc_core.tc-fn1 (I64) (I64)))]
    [shadow-layer : tc_core.TcTypeEnv
      (tc-type-env-bind-many shadowed (- (tc_core.tc-local-cache-threshold) 1))]
    [miss-layer : tc_core.TcTypeEnv
      (tc-type-env-bind-many shadow-layer (tc_core.tc-local-cache-threshold))]
    [clear-layer : tc_core.TcTypeEnv
      (tc-type-env-bind-many base (tc_core.tc-local-cache-threshold))]
    (and
      (tc-type-env-cache-partial-head? shadow-layer)
      (tc-type-env-cache-partial-head? miss-layer)
      (tc-type-env-cache-partial-head? clear-layer)
      (not
        (tc_core.tc-default-builtin-unshadowed-id?
          shadow-layer
          cbi.compiler-builtin-id-tl-private-string-length))
      (not
        (tc_core.tc-default-builtin-unshadowed-id?
          miss-layer
          cbi.compiler-builtin-id-tl-private-string-length))
      (tc_core.tc-default-builtin-unshadowed-id?
        clear-layer
        cbi.compiler-builtin-id-tl-private-string-length))))

(define (tc-type-env-local-cache-depth-cap-smoke?) : bool
  (let
    [global-id : i64 (ci.intern "global")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id (tc_core.tc-empty-env) global-id (String)))]
    [bound : TcTypeEnvBindManyEndpoints
      (tc-type-env-bind-many-endpoints
        base
        (*
          (tc_core.tc-local-cache-threshold)
          (+ (tc_core.tc-local-cache-partial-layer-cap) 1)))]
    [deep : tc_core.TcTypeEnv bound.env]
    [layered : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache-layer-over-explicit deep)]
    (and
      (tc-type-env-cache-head? deep)
      (tc-type-env-cache-partial-head? deep)
      (= (tc_core.tc-env-partial-layer-depth deep) 1)
      (=
        (tc_core.tc-env-partial-local-covered-count deep)
        (*
          (tc_core.tc-local-cache-threshold)
          (+ (tc_core.tc-local-cache-partial-layer-cap) 1)))
      (match (tc_core.tc-type-env-view (tc_core.tc-env-partial-local-base deep))
        [(Cache _ scan-through _ _ _) (not scan-through)]
        [_ false])
      (match (tc_core.tc-lookup-id deep global-id)
        [(Ok (String)) true]
        [_ false])
      (match (tc_core.tc-lookup-id deep bound.first-id)
        [(Ok (I64)) true]
        [_ false])
      (match (tc_core.tc-lookup-id deep bound.last-id)
        [(Ok (I64)) true]
        [_ false])
      ;; Explicitly layering a module-sized prefix must flatten all partial
      ;; windows without absorbing the global cache below them.
      (match (tc_core.tc-type-env-view layered)
        [(Cache _ scan-through _ _ _) (not scan-through)]
        [_ false])
      (tc-type-env-cache-partial-head? layered)
      (match (tc_core.tc-lookup-id layered global-id)
        [(Ok (String)) true]
        [_ false])
      (match (tc_core.tc-lookup-id layered bound.first-id)
        [(Ok (I64)) true]
        [_ false])
      (match (tc_core.tc-lookup-id layered bound.last-id)
        [(Ok (I64)) true]
        [_ false]))))

;; Markers buried below MORE THAN ONE compaction window. The behavior
;; smoke above only crosses one threshold, so the head cache is unwrapped and
;; the markers are reached by the plain bind walk; with two stacked
;; compaction caches the scans must recurse through scan-through cache nodes
;; or the markers disappear (with-arena escape checking was silently disabled
;; past 32 local binds). Scans must still terminate at the explicit
;; non-scan-through base cache.
(define (tc-arena-phase-nested-structural-record-smoke?) : bool
  (let
    [owner-a : i64 (ci.intern "arena-phase-owner-a")]
    [owner-b : i64 (ci.intern "arena-phase-owner-b")]
    [token-a : i64 (ci.intern "arena-phase-token-a")]
    [token-b : i64 (ci.intern "arena-phase-token-b")]
    [base : tc_core.TcTypeEnv (tc_core.tc-empty-env)]
    [outer-markers : tc_core.TcTypeEnv
      (tc_core.tc-bind-arena-phase-token base token-a owner-a)]
    [outer : tc_core.TcTypeEnv (tc_core.tc-bind-id outer-markers token-a (I64))]
    [outer-region : i64 (tc_core.tc-arena-phase-region-id base owner-a token-a)]
    ;; Shadow the same phase token under a different owner, then nest a second
    ;; token under that owner. Persistent snapshots model the rewind boundary:
    ;; querying `outer` after constructing `inner` must recover outer records.
    [shadow-markers : tc_core.TcTypeEnv
      (tc_core.tc-bind-arena-phase-token outer token-a owner-b)]
    [shadow : tc_core.TcTypeEnv
      (tc_core.tc-bind-id shadow-markers token-a (I64))]
    [shadow-region : i64
      (tc_core.tc-arena-phase-region-id base owner-b token-a)]
    [inner-markers : tc_core.TcTypeEnv
      (tc_core.tc-bind-arena-phase-token shadow token-b owner-b)]
    [inner : tc_core.TcTypeEnv (tc_core.tc-bind-id inner-markers token-b (I64))]
    ;; The inner phase was taken while `shadow`'s was current, so its id carries
    ;; that parent: read it from the binding, not from `base`.
    [inner-region : i64
      (match (tc_core.tc-arena-phase-token-region-active inner token-b)
        [(Some region) region]
        [_ -1])]
    [deep : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        inner
        (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
    [current-marker : i64
      (tc_core.tc-arena-phase-current-region-marker-id base owner-b)]
    [owner-marker : i64
      (tc_core.tc-arena-phase-token-owner-marker-id base token-b)]
    [region-marker : i64
      (tc_core.tc-arena-phase-token-region-marker-id base token-b)]
    (and
      (not (= inner-region shadow-region))
      (not (= inner-region current-marker))
      (not (= current-marker owner-marker))
      (not (= owner-marker region-marker))
      (tc_core.tc-arena-region-owned-by-id? deep owner-b inner-region)
      (not (tc_core.tc-arena-region-owned-by-id? deep owner-a inner-region))
      (= (tc_core.tc-current-arena-owner-region outer owner-a) outer-region)
      (= (tc_core.tc-current-arena-owner-region shadow owner-b) shadow-region)
      (= (tc_core.tc-current-arena-owner-region deep owner-b) inner-region)
      (match (tc_core.tc-arena-phase-token-owner-active deep token-a)
        [(Some owner) (= owner owner-b)]
        [_ false])
      (match (tc_core.tc-arena-phase-token-region-active deep token-a)
        [(Some region) (= region shadow-region)]
        [_ false])
      (match (tc_core.tc-arena-phase-token-owner-active deep token-b)
        [(Some owner) (= owner owner-b)]
        [_ false])
      (match (tc_core.tc-arena-phase-token-region-active deep token-b)
        [(Some region) (= region inner-region)]
        [_ false]))))

(define (tc-arena-phase-cache-pair?
  [env : tc_core.TcTypeEnv]
  [token : i64]
  [owner : i64]
  [region : i64]) : bool
  (and
    (match (tc_core.tc-arena-phase-token-owner-active env token)
      [(Some actual) (= actual owner)]
      [_ false])
    (match (tc_core.tc-arena-phase-token-region-active env token)
      [(Some actual) (= actual region)]
      [_ false])))

(define (tc-arena-phase-cache-boundaries?) : bool
  (let
    [owner : i64 (ci.intern "phase-cache-boundary-owner")]
    [token : i64 (ci.intern "phase-cache-boundary-token")]
    [other : i64 (ci.intern "phase-cache-boundary-other")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id (tc_core.tc-empty-env) other (I64)))]
    [threshold : i64 (tc_core.tc-local-cache-threshold)]
    [layer-cap : i64 (tc_core.tc-local-cache-partial-layer-cap)]
    [region : i64 (tc_core.tc-arena-phase-region-id base owner token)]
    [owner-marker : i64
      (tc_core.tc-arena-phase-token-owner-marker-id base token)]
    [region-marker : i64
      (tc_core.tc-arena-phase-token-region-marker-id base token)]
    ;; Sweep automatic compaction through every marker/binding boundary and
    ;; past the partial-layer collapse, retaining the original snapshot.
    (for [count (iterator.range 0 (+ (* threshold (+ layer-cap 1)) 4))]
      (let
        [prefix : tc_core.TcTypeEnv (tc-type-env-bind-many base count)]
        [marked : tc_core.TcTypeEnv
          (tc_core.tc-bind-arena-phase-token prefix token owner)]
        [bound : tc_core.TcTypeEnv (tc_core.tc-bind-id marked token (I64))]
        ;; Compaction needs the explicit cache below this prefix. Check every
        ;; full window, including depth reset with wider coverage on collapse.
        (when
          (and (> count 0) (= (% count threshold) 0))
          (unless
            (and
              (tc-type-env-cache-partial-head? prefix)
              (=
                (tc_core.tc-env-partial-layer-depth prefix)
                (if (> count (* threshold layer-cap))
                  1
                  (/ count threshold)))
              (= (tc_core.tc-env-partial-local-covered-count prefix) count))
            (io.panic
              "typecheck: phase boundary sweep did not compact or collapse")))
        (unless
          (tc-arena-phase-cache-pair? bound token owner region)
          (return false))))
    ;; An explicit transparent cache at either adjacent marker boundary must
    ;; behave like the raw spine. Opaque caches and intervening bindings stop it.
    (for [split (iterator.range 0 2)]
      (let
        [owner-env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id base owner-marker (Var owner))]
        [region-env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (if (= split 0)
              (tc_core.tc-env-with-local-cache owner-env)
              owner-env)
            region-marker
            (Var region))]
        [marked : tc_core.TcTypeEnv
          (if (= split 1)
            (tc_core.tc-env-with-local-cache region-env)
            region-env)]
        [bound : tc_core.TcTypeEnv (tc_core.tc-bind-id marked token (I64))]
        [inner : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-bind-arena-phase-token bound token other)
            token
            (I64))]
        [inner-region : i64 (tc_core.tc-arena-phase-region-id base other token)]
        [shadow : tc_core.TcTypeEnv (tc_core.tc-bind-id bound token (Bool))]
        [opaque : tc_core.TcTypeEnv
          (tc_core.tc-bind-id (tc_core.tc-env-with-cache marked) token (I64))]
        [interposed : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-env-with-local-cache
              (tc_core.tc-bind-id marked other (I64)))
            token
            (I64))]
        (unless
          (and
            (tc-arena-phase-cache-pair? bound token owner region)
            (tc-arena-phase-cache-pair? inner token other inner-region)
            (match (tc_core.tc-arena-phase-token-region-active shadow token)
              [(No) true]
              [_ false])
            (match (tc_core.tc-arena-phase-token-owner-active shadow token)
              [(No) true]
              [_ false])
            (match (tc_core.tc-arena-phase-token-region-active opaque token)
              [(No) true]
              [_ false])
            (match (tc_core.tc-arena-phase-token-owner-active opaque token)
              [(No) true]
              [_ false])
            (match (tc_core.tc-arena-phase-token-region-active interposed token)
              [(No) true]
              [_ false])
            (match (tc_core.tc-arena-phase-token-owner-active interposed token)
              [(No) true]
              [_ false])
            (tc-arena-phase-cache-pair? bound token owner region))
          (return false))))
    true))

(test
  tc-arena-phase-token-cache-boundaries
  (if (tc-arena-phase-cache-boundaries?)
    unit
    (io.panic "typecheck: direct phase token lost at a local cache boundary")))

(define (tc-type-env-local-cache-deep-scan-smoke?) : bool
  (let
    [global-id : i64 (ci.intern "global")]
    [arena-id : i64 (ci.intern "arena")]
    [atomic-arena-id : i64 (ci.intern "atomic-arena")]
    [phase-id : i64 (ci.intern "phase")]
    [resource-id : i64 (ci.intern "resource")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id (tc_core.tc-empty-env) global-id (String)))]
    [phase-region-id : i64
      (tc_core.tc-arena-phase-region-id base arena-id phase-id)]
    [marked : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc-bind-cleanup-owner
          (tc_core.tc-bind-id
            (tc_core.tc-bind-arena-phase-token
              (tc_core.tc-bind-id
                (tc_core.tc-bind-atomic-arena-owner
                  (tc_core.tc-bind-id
                    (tc_core.tc-bind-ordinary-arena-owner
                      (tc_core.tc-bind-return-type
                        (tc_core.tc-enter-unsafe
                          (tc_core.tc-push-region-id base arena-id))
                        (I64))
                      arena-id)
                    arena-id
                    (I64))
                  atomic-arena-id)
                atomic-arena-id
                (I64))
              phase-id
              arena-id)
            phase-id
            (I64))
          resource-id)
        resource-id
        (String))]
    [deep : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        marked
        (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
    [resource-shadow : tc_core.TcTypeEnv
      (tc_core.tc-bind-id deep resource-id (Bool))]
    [shadow-layer : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        resource-shadow
        (- (tc_core.tc-local-cache-threshold) 1))]
    [below-base : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        base
        (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
    (and
      (match (tc_core.tc-active-region deep)
        [(Some region) (= region arena-id)]
        [_ false])
      (match (tc_core.tc-current-return-type deep)
        [(Ok (I64)) true]
        [_ false])
      (tc_core.tc-in-unsafe? deep)
      (tc_core.tc-ordinary-arena-owner-active-id? deep arena-id)
      (tc_core.tc-atomic-arena-owner-active-id? deep atomic-arena-id)
      (match (tc_core.tc-arena-phase-token-region-active deep phase-id)
        [(Some region) (= region phase-region-id)]
        [_ false])
      (match (tc_core.tc-arena-phase-token-owner-active deep phase-id)
        [(Some owner) (= owner arena-id)]
        [_ false])
      (tc_core.tc-name-id-list-contains
        (tc_core.tc-active-cleanup-owners deep)
        resource-id)
      (tc_core.tc-lifetime-visible-id? deep arena-id)
      (tc_core.tc-lifetime-visible-id? deep resource-id)
      (tc_core.tc-lifetime-outlives-binding-id? deep arena-id resource-id)
      (not (tc_core.tc-lifetime-outlives-binding-id? deep resource-id arena-id))
      (tc_core.tc-lifetime-outlives-lifetime-id? deep arena-id resource-id)
      (not
        (tc_core.tc-lifetime-outlives-lifetime-id? deep resource-id arena-id))
      (not (tc_core.tc-cleanup-owner-active-id? shadow-layer resource-id))
      (tc_core.tc-ordinary-arena-owner-active-id? shadow-layer arena-id)
      (tc_core.tc-atomic-arena-owner-active-id? shadow-layer atomic-arena-id)
      (tc_core.tc-region-outlives-or-matches deep arena-id arena-id)
      (match (tc_core.tc-active-region below-base)
        [(No) true]
        [_ false])
      (not (tc_core.tc-lifetime-visible-id? below-base (ci.intern "global"))))))

(define (tc-type-env-c-function-value-shape? [ty : ast.AstType]) : bool
  (match ty
    [(CFunc signature mode)
      (and
        (= (ast.ast-c-function-mode-key mode) 1)
        (tc_core.tc-type-eq (ast.ty-node-get signature) (tc_core.tc-fn0 (I64))))]
    [_ false]))

(define (tc-type-env-has-c-function-value?
  [env : tc_core.TcTypeEnv]
  [name-id : i64]) : bool
  (match (tc_core.tc-lookup-unsafe-key-id env name-id)
    [(Ok ty _) (tc-type-env-c-function-value-shape? ty)]
    [_ false]))

(define (tc-type-env-scoped-has-c-function-value?
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [name-id : i64]) : bool
  (let
    [index : i64
      (tc_core.tc-type-env-scoped-carrier-lookup-index carrier name-id)]
    (if (>= index 0)
      (match (tc_core.tc-type-env-scoped-stack-lookup-id-at
        carrier.sidecar.stack
        index)
        [(Found ty _ _ _ _) (tc-type-env-c-function-value-shape? ty)]
        [_ false])
      (match (tc_core.tc-lookup-unsafe-persistent-key-id
        (tc_core.tc-type-env-scoped-sidecar-persistent carrier.sidecar)
        name-id
        name-id)
        [(Ok ty _) (tc-type-env-c-function-value-shape? ty)]
        [_ false]))))

(define (tc-type-env-local-cache-c-function-smoke?) : bool
  (let
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache (tc_core.tc-empty-env))]
    [callback-ty : ast.AstType
      (ast_tests.ast-ty-c-func (ast.ast-type-list-new) (I64) NonNull)]
    [marked : tc_core.TcTypeEnv
      (tc_core.tc-bind-id base (ci.intern "callback") (deref (& callback-ty)))]
    [both : tc_core.TcTypeEnv
      (tc_core.tc-bind-unsafe-id
        marked
        (ci.intern "danger-callback")
        callback-ty)]
    [deep : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        both
        (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
    (and
      (tc-type-env-has-c-function-value? deep (ci.intern "callback"))
      (not (tc_core.tc-binding-unsafe-id? deep (ci.intern "callback")))
      (tc-type-env-has-c-function-value? deep (ci.intern "danger-callback"))
      (tc_core.tc-binding-unsafe-id? deep (ci.intern "danger-callback"))
      (match (tc_core.tc-lookup-unsafe-id deep (ci.intern "danger-callback"))
        [(Ok (CFunc _ _) unsafe) unsafe]
        [_ false]))))

(cfg
  test
  (define (tc-source-leading-segment-scoped-result-is?
    [carrier : tc_core.TcTypeEnvScopedCarrier]
    [name-id : i64]
    [prefix-id : i64]
    [expected : bool]) : bool
    (let
      [env : tc_core.TcTypeEnv (tc_core.tc-type-env-scoped-carrier-env carrier)]
      [runtime-save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
      [actual : bool
        (tc_core.tc-source-leading-segment-wins-over-exact-id?
          env
          name-id
          prefix-id)]
      (tc_core.tc-type-env-scoped-runtime-restore! runtime-save)
      (= actual expected))))

(cfg
  test
  (define (tc-source-leading-segment-raw-ordering-smoke?) : bool
    (let
      [module-id : i64 (ci.intern "dotted-order-module")]
      [base-name-id : i64 (ci.intern "dotted-order-a.b")]
      [name-id : i64 (ci.intern "dotted-order-module/dotted-order-a.b")]
      [prefix-id : i64 (ci.intern "dotted-order-module/dotted-order-a")]
      [structural-name-id : i64
        (tc_core.tc-env-name-key-id
          (cis.InternStructuralSessionHandle 0)
          name-id)]
      [structural-prefix-id : i64
        (tc_core.tc-env-name-key-id
          (cis.InternStructuralSessionHandle 0)
          prefix-id)]
      [layer-id : i64 (ci.intern "dotted-order-layer")]
      [exact-below : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id (tc_core.tc-empty-env) name-id (I64)))]
      [prefix-above : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit
          (tc_core.tc-bind-id exact-below prefix-id (Bool)))]
      [prefix-below : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id (tc_core.tc-empty-env) prefix-id (Bool)))]
      [exact-above : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit
          (tc_core.tc-bind-id prefix-below name-id (I64)))]
      [prefix-wins-tail : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-bind-id (tc_core.tc-empty-env) name-id (I64))
            prefix-id
            (Bool)))]
      [prefix-wins-recursive-layer : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-prefix-layer
          (tc_core.tc-bind-id prefix-wins-tail layer-id (Unit))
          1
          true
          prefix-wins-tail)]
      [exact-wins-tail : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-bind-id (tc_core.tc-empty-env) prefix-id (Bool))
            name-id
            (I64)))]
      [exact-wins-recursive-layer : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-prefix-layer
          (tc_core.tc-bind-id exact-wins-tail layer-id (Unit))
          1
          true
          exact-wins-tail)]
      [structural-exact-only : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-bind-id (tc_core.tc-empty-env) prefix-id (Bool))
            structural-name-id
            (I64)))]
      [scoped-prefix-wins : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-bind-id
            (tc-type-env-scoped-carrier-new)
            name-id
            (I64))
          prefix-id
          (Bool))]
      [scoped-exact-wins : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-bind-id
            (tc-type-env-scoped-carrier-new)
            prefix-id
            (Bool))
          name-id
          (I64))]
      (and
        (ci.intern-qualified? name-id)
        (= (ci.intern-qualified-module-id name-id) module-id)
        (= (ci.intern-qualified-base-id name-id) base-name-id)
        (= (ci.intern-leading-dot-id name-id) prefix-id)
        (not (= structural-name-id name-id))
        (not (= structural-prefix-id prefix-id))
        (=
          structural-name-id
          (tc_core.tc-module-name-id-by-id module-id base-name-id))
        (tc-type-env-cache-partial-head? prefix-above)
        (tc-type-env-cache-partial-head? exact-above)
        (tc-env-cache-explicit-head? prefix-above)
        (tc-env-cache-explicit-head? exact-above)
        (tc_core.tc-source-leading-segment-wins-over-exact-persistent-id?
          prefix-above
          name-id
          prefix-id)
        (not
          (tc_core.tc-source-leading-segment-wins-over-exact-persistent-id?
            exact-above
            name-id
            prefix-id))
        (tc-type-env-cache-partial-head? prefix-wins-recursive-layer)
        (tc-type-env-cache-partial-head? exact-wins-recursive-layer)
        (tc_core.tc-source-leading-segment-wins-over-exact-persistent-id?
          prefix-wins-recursive-layer
          name-id
          prefix-id)
        (not
          (tc_core.tc-source-leading-segment-wins-over-exact-persistent-id?
            exact-wins-recursive-layer
            name-id
            prefix-id))
        ;; This structural top-env key has the same source spelling as the raw
        ;; exact candidate, but it must not participate in local ordering.
        (tc_core.tc-source-leading-segment-wins-over-exact-persistent-id?
          structural-exact-only
          name-id
          prefix-id)
        (tc-source-leading-segment-scoped-result-is?
          scoped-prefix-wins
          name-id
          prefix-id
          true)
        (tc-source-leading-segment-scoped-result-is?
          scoped-exact-wins
          name-id
          prefix-id
          false)
        ;; With no scoped candidates, ordering falls back to the persistent
        ;; tail, including its older partial-cache recursion path.
        (tc-source-leading-segment-scoped-result-is?
          (tc_core.tc-type-env-scoped-carrier-from-env
            prefix-wins-recursive-layer)
          name-id
          prefix-id
          true)
        (tc-source-leading-segment-scoped-result-is?
          (tc_core.tc-type-env-scoped-carrier-from-env
            exact-wins-recursive-layer)
          name-id
          prefix-id
          false)))))

(cfg
  test
  (define (tc-type-env-c-function-selected-key-smoke?) : bool
    (let
      [module-id : i64 (ci.intern "selected-key-module")]
      [name-id : i64 (ci.intern "selected-key-callback")]
      [qualified-id : i64
        (ci.intern "selected-key-module/selected-key-callback")]
      [structural-key : i64 (tc_core.tc-module-name-id-by-id module-id name-id)]
      [normalized-key : i64
        (tc_core.tc-env-name-key-id
          (cis.InternStructuralSessionHandle 0)
          qualified-id)]
      [local-id : i64 (ci.intern "selected-key-local")]
      [layer-id : i64 (ci.intern "selected-key-layer")]
      [callback-ty : ast.AstType
        (ast_tests.ast-ty-c-func (ast.ast-type-list-new) (I64) NonNull)]
      [structural-base : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env)
            structural-key
            (deref (& callback-ty))))]
      [structural-layer : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit
          (tc_core.tc-bind-id structural-base layer-id (Bool)))]
      [qualified-raw : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env)
            qualified-id
            (deref (& callback-ty))))]
      [local-raw : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env)
            local-id
            (deref (& callback-ty))))]
      [tail-carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-from-env structural-layer)]
      [scoped-carrier : tc_core.TcTypeEnvScopedCarrier
        (tc-type-env-scoped-carrier-bind-unsafe-id
          (tc_core.tc-type-env-scoped-carrier-from-env (tc_core.tc-empty-env))
          structural-key
          callback-ty)]
      [was-active : bool
        (tc_core.tc-type-env-scoped-runtime-active? structural-layer)]
      [runtime-save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter!
          (tc_core.tc-global-shared-view tail-carrier))]
      [runtime-ok : bool
        (and
          (tc-type-env-has-c-function-value? structural-layer structural-key)
          (not
            (tc-type-env-has-c-function-value? structural-layer qualified-id)))]
      (tc_core.tc-type-env-scoped-runtime-restore! runtime-save)
      (and
        (not was-active)
        (ci.intern-qualified? qualified-id)
        (= structural-key normalized-key)
        (not (= structural-key qualified-id))
        (tc-env-cache-explicit-head? structural-layer)
        (tc-type-env-cache-partial-head? structural-layer)
        (tc-type-env-has-c-function-value? structural-layer structural-key)
        (not (tc-type-env-has-c-function-value? structural-layer qualified-id))
        (tc-type-env-has-c-function-value? qualified-raw qualified-id)
        (not (tc-type-env-has-c-function-value? qualified-raw normalized-key))
        (tc-type-env-has-c-function-value? local-raw local-id)
        (tc-type-env-scoped-has-c-function-value?
          (tc_core.tc-global-shared-view tail-carrier)
          structural-key)
        (not
          (tc-type-env-scoped-has-c-function-value? tail-carrier qualified-id))
        (tc-type-env-scoped-has-c-function-value?
          (tc_core.tc-global-shared-view scoped-carrier)
          structural-key)
        (not
          (tc-type-env-scoped-has-c-function-value? scoped-carrier qualified-id))
        runtime-ok))))

(cfg
  test
  (define (tc-type-env-explicit-cache-layering-lookup-smoke?) : bool
    (let
      [base-id : i64 (ci.intern "base")]
      [dup-id : i64 (ci.intern "dup")]
      [missing-id : i64 (ci.intern "missing")]
      [base : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id (tc_core.tc-empty-env) base-id (I64)))]
      [older : tc_core.TcTypeEnv (tc_core.tc-bind-id base dup-id (I64))]
      [newer : tc_core.TcTypeEnv (tc_core.tc-bind-id older dup-id (Bool))]
      [layer : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit newer)]
      (and
        (= (tc_core.tc-env-uncached-prefix-to-explicit-cache-count newer) 2)
        (tc-env-cache-explicit-head? layer)
        (tc-type-env-cache-partial-head? layer)
        (match (tc_core.tc-lookup-id layer dup-id)
          [(Ok (Bool)) true]
          [_ false])
        (match (tc_core.tc-lookup-id layer base-id)
          [(Ok (I64)) true]
          [_ false])
        (match (tc_core.tc-lookup-id layer missing-id)
          [(Err message)
            (string.eq
              message
              (cdiag.compiler-diagnostic-typecheck-tagged
                (UnboundName)
                "typecheck: unbound name missing"))]
          [_ false])))))

(cfg
  test
  (define (tc-type-env-explicit-cache-layering-flags-smoke?) : bool
    (let
      [callback-ty : ast.AstType
        (ast_tests.ast-ty-c-func (ast.ast-type-list-new) (I64) NonNull)]
      [base-callback-id : i64 (ci.intern "base-callback")]
      [danger-callback-id : i64 (ci.intern "danger-callback")]
      [base : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env)
            base-callback-id
            (deref (& callback-ty))))]
      [layer-source : tc_core.TcTypeEnv
        (tc_core.tc-bind-unsafe-id base danger-callback-id callback-ty)]
      [layer : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit layer-source)]
      (and
        (tc-env-cache-explicit-head? layer)
        (tc-type-env-cache-partial-head? layer)
        (tc-type-env-has-c-function-value? layer base-callback-id)
        (not (tc_core.tc-binding-unsafe-id? layer base-callback-id))
        (tc-type-env-has-c-function-value? layer danger-callback-id)
        (tc_core.tc-binding-unsafe-id? layer danger-callback-id)
        (match (tc_core.tc-lookup-unsafe-id layer danger-callback-id)
          [(Ok (CFunc _ _) unsafe) unsafe]
          [_ false])))))

(cfg
  test
  (define (tc-type-env-explicit-cache-layering-marker-smoke?) : bool
    (let
      [base : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-push-region (tc_core.tc-default-env) (ci.intern "hidden")))]
      [shadowed : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          base
          (ci.intern "__tl_string_length")
          (tc_core.tc-fn1 (I64) (I64)))]
      [layer : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit shadowed)]
      (and
        (tc-env-cache-explicit-head? layer)
        (tc-type-env-cache-partial-head? layer)
        (tc_core.tc-default-builtin-unshadowed-id?
          base
          cbi.compiler-builtin-id-tl-private-string-length)
        (not
          (tc_core.tc-default-builtin-unshadowed-id?
            layer
            cbi.compiler-builtin-id-tl-private-string-length))
        (match (tc_core.tc-active-region layer)
          [(No) true]
          [_ false])
        (not (tc_core.tc-lifetime-visible-id? layer (ci.intern "hidden")))))))

(define (tc-type-env-local-cache-lambda-capture-smoke?) : bool
  (let
    [expr-bases : i64 (ast.ast-node-pool-active-expr-segment-bases)]
    [body : ast.AstExpr (Var (ci.intern "captured"))]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache (tc_core.tc-empty-env))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-push-region-id base (ci.intern "outer"))
        (ci.intern "captured")
        (ast.ast-ty-ref (ci.intern "outer") (& (I64))))]
    [deep : tc_core.TcTypeEnv
      (tc-type-env-bind-many env (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
    [scoped : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-from-marker-visible-env deep)]
    (and
      (tc_core.tc-lambda-captures-reference?
        expr-bases
        deep
        (ast.ast-param-list-new)
        (ast.ast-expr-clone-node (& body)))
      (tc_core.tc-type-env-scoped-carrier-lambda-captures-reference?
        expr-bases
        scoped
        (ast.ast-param-list-new)
        (ast.ast-expr-clone-node (& body)))
      (match (tc_core.tc-check-lambda-region-captures
        expr-bases
        deep
        (ast.ast-param-list-new)
        (ast.ast-expr-clone-node (& body)))
        [(Err message)
          (string.eq
            message
            (cdiag.compiler-diagnostic-typecheck-tagged
              (RegionEscape)
              "typecheck: lambda cannot capture immutable reference; reference value would escape lexical scope"))]
        [_ false])
      (match (tc_core.tc-check-lambda-region-captures-allow-refs
        expr-bases
        deep
        (ast.ast-param-list-new)
        body)
        [(Ok) true]
        [_ false]))))

(define (tc-type-env-scoped-stack-grow-smoke?) : bool
  (let
    [stack : tc_core.TcTypeEnvScopedStack
      (tc-type-env-scoped-stack-with-capacity 1 1)]
    [a-id : i64 (ci.intern "scoped-grow-a")]
    [b-id : i64 (ci.intern "scoped-grow-b")]
    [c-id : i64 (ci.intern "scoped-grow-c")]
    (tc_core.tc-type-env-scoped-stack-bind-id! (&mut stack) a-id (I64))
    (let
      [outer : tc_core.TcTypeEnvScopedMark
        (tc-type-env-scoped-stack-save! (&mut stack))]
      (tc_core.tc-type-env-scoped-stack-bind-id! (&mut stack) b-id (Bool))
      (let
        [inner : tc_core.TcTypeEnvScopedMark
          (tc-type-env-scoped-stack-save! (&mut stack))]
        (tc_core.tc-type-env-scoped-stack-bind-id! (&mut stack) c-id (String))
        (tc_core.tc-type-env-scoped-stack-restore! (&mut stack) inner)
        (let
          [after-inner : bool
            (and
              (= (tc_core.tc-type-env-scoped-stack-len stack) 2)
              (= (tc-type-env-scoped-stack-mark-count stack) 1)
              (= (tc-type-env-scoped-stack-scope-depth stack) 1)
              (match (tc_core.tc-type-env-scoped-stack-lookup-id stack c-id)
                [(Missing) true]
                [_ false])
              (match (tc_core.tc-type-env-scoped-stack-lookup-id stack b-id)
                [(Found (Bool) unsafe _ depth _) (and (not unsafe) (= depth 1))]
                [_ false]))]
          (tc_core.tc-type-env-scoped-stack-restore! (&mut stack) outer)
          (and
            after-inner
            (= (tc_core.tc-type-env-scoped-stack-len stack) 1)
            (= (tc-type-env-scoped-stack-mark-count stack) 0)
            (= (tc-type-env-scoped-stack-scope-depth stack) 0)
            (match (tc_core.tc-type-env-scoped-stack-lookup-id stack b-id)
              [(Missing) true]
              [_ false])
            (match (tc_core.tc-type-env-scoped-stack-lookup-id stack a-id)
              [(Found (I64) unsafe marker-kind depth _)
                (and
                  (not unsafe)
                  (tc_core.tc-type-env-scoped-marker-kind-same?
                    marker-kind
                    None)
                  (= depth 0))]
              [_ false])))))))

(define (tc-type-env-scoped-stack-sparse-cache-repair-smoke?) : bool
  (let
    [stack : tc_core.TcTypeEnvScopedStack
      (tc-type-env-scoped-stack-with-capacity 1 1)]
    [name-id : i64 (+ tc_core.tc-type-env-scoped-dense-lookup-capacity 17)]
    (tc_core.tc-type-env-scoped-stack-bind-id! (&mut stack) name-id (I64))
    (let
      [mark : tc_core.TcTypeEnvScopedMark
        (tc-type-env-scoped-stack-save! (&mut stack))]
      (tc_core.tc-type-env-scoped-stack-bind-id! (&mut stack) name-id (Bool))
      (let
        [shadowed : bool
          (match (tc_core.tc-type-env-scoped-stack-lookup-id stack name-id)
            [(Found (Bool) _ _ _ _) true]
            [_ false])]
        (tc_core.tc-type-env-scoped-stack-restore! (&mut stack) mark)
        (let
          [restored : bool
            (match (tc_core.tc-type-env-scoped-stack-lookup-id stack name-id)
              [(Found (I64) _ _ _ _) true]
              [_ false])]
          [repaired-index : i64
            (match (tc_i64_i64_map.get
              (& (__tl-box-place stack.lookup-cache))
              name-id)
              [(LookupFound index) index]
              [(LookupMissing) -1])]
          [restored-again : bool
            (match (tc_core.tc-type-env-scoped-stack-lookup-id stack name-id)
              [(Found (I64) _ _ _ _) true]
              [_ false])]
          (and shadowed restored (= repaired-index 0) restored-again))))))

(define (tc-type-env-scoped-sidecar-smoke?) : bool
  (let
    [sidecar : tc_core.TcTypeEnvScopedSidecar (tc-type-env-scoped-sidecar-new)]
    [value-id : i64 (ci.intern "scoped-value")]
    [fn-id : i64 (ci.intern "scoped-callback")]
    (set!
      sidecar
      (tc_core.tc-type-env-scoped-sidecar-bind-id sidecar value-id (I64)))
    (let
      [stack-mark : tc_core.TcTypeEnvScopedMark
        (tc-type-env-scoped-sidecar-save! (&mut sidecar))]
      [mark : tc_core.TcTypeEnvScopedSidecarMark
        (tc_core.tc-type-env-scoped-sidecar-mark
          (tc_core.tc-global-shared-view sidecar)
          stack-mark)]
      [generation-before : i64
        (tc_core.tc-type-env-scoped-stack-cache-generation sidecar.stack)]
      (set!
        sidecar
        (tc_core.tc-type-env-scoped-sidecar-bind-id sidecar value-id (Bool)))
      (set!
        sidecar
        (tc-type-env-scoped-sidecar-bind-unsafe-id sidecar fn-id (I64)))
      (let
        [before-restore : bool
          (and
            (match (tc_core.tc-type-env-scoped-sidecar-lookup-id
              sidecar
              value-id)
              [(Found (Bool) unsafe marker-kind depth generation)
                (and
                  (not unsafe)
                  (tc_core.tc-type-env-scoped-marker-kind-same?
                    marker-kind
                    None)
                  (= depth 1)
                  (= generation generation-before))]
              [_ false])
            (match (tc_core.tc-type-env-scoped-sidecar-lookup-id sidecar fn-id)
              [(Found (I64) unsafe _ depth generation)
                (and unsafe (= depth 1) (= generation generation-before))]
              [_ false])
            (match (tc-type-env-scoped-stack-marker-lookup
              sidecar.stack
              UnsafeDecl)
              [(Found marker-id (Unit) depth generation)
                (and
                  (= marker-id (tc_core.tc-unsafe-decl-marker-id fn-id))
                  (= depth 1)
                  (= generation generation-before))]
              [_ false])
            (match (tc_core.tc-lookup-id
              (tc_core.tc-type-env-scoped-sidecar-persistent
                (tc_core.tc-global-shared-view sidecar))
              value-id)
              [(Err _) true]
              [_ false])
            (match (tc_core.tc-lookup-unsafe-id
              (tc_core.tc-type-env-scoped-sidecar-materialize
                (tc_core.tc-global-shared-view sidecar))
              fn-id)
              [(Ok (I64) unsafe) unsafe]
              [_ false])
            (match (tc_core.tc-lookup-id
              (tc_core.tc-type-env-scoped-sidecar-materialize
                (tc_core.tc-global-shared-view sidecar))
              value-id)
              [(Ok (Bool)) true]
              [_ false]))]
        (tc_core.tc-type-env-scoped-sidecar-restore! (&mut sidecar) mark)
        (and
          before-restore
          (= (tc_core.tc-type-env-scoped-stack-len sidecar.stack) 1)
          (= (tc-type-env-scoped-stack-mark-count sidecar.stack) 0)
          (=
            (tc_core.tc-type-env-scoped-stack-cache-generation sidecar.stack)
            (+ generation-before 1))
          (match (tc_core.tc-type-env-scoped-sidecar-lookup-id sidecar fn-id)
            [(Missing) true]
            [_ false])
          (match (tc_core.tc-type-env-scoped-sidecar-lookup-id sidecar value-id)
            [(Found (I64) unsafe marker-kind depth _)
              (and
                (not unsafe)
                (tc_core.tc-type-env-scoped-marker-kind-same? marker-kind None)
                (= depth 0))]
            [_ false])
          (match (tc_core.tc-lookup-id
            (tc_core.tc-type-env-scoped-sidecar-materialize
              (tc_core.tc-global-shared-view sidecar))
            value-id)
            [(Ok (I64)) true]
            [_ false])
          (match (tc_core.tc-lookup-id
            (tc_core.tc-type-env-scoped-sidecar-materialize sidecar)
            fn-id)
            [(Err _) true]
            [_ false]))))))

(define (tc-type-env-scoped-carrier-bind-many
  [carrier : tc_core.TcTypeEnvScopedCarrier]
  [count : i64]) : tc_core.TcTypeEnvScopedCarrier
  (let
    [out : tc_core.TcTypeEnvScopedCarrier carrier]
    (for [i (iterator.range 0 count)]
      (let
        [name : String (str_cat.str-cat "carrier-local" (string.int->string i))]
        (set!
          out
          (tc_core.tc-type-env-scoped-carrier-bind-id
            out
            (tc_core.tc-generated-name-id name)
            (I64)))))
    out))

(define (tc-type-env-scoped-carrier-region-matches-env?
  [carrier : tc_core.TcTypeEnvScopedCarrier]) : bool
  (match (tc_core.tc-type-env-scoped-carrier-active-region
    (tc_core.tc-global-shared-view carrier))
    [(Some sidecar-region)
      (match (tc_core.tc-active-region
        (tc_core.tc-type-env-scoped-carrier-env carrier))
        [(Some env-region) (= sidecar-region env-region)]
        [_ false])]
    [(No)
      (match (tc_core.tc-active-region
        (tc_core.tc-type-env-scoped-carrier-env carrier))
        [(No) true]
        [_ false])]))

(define (tc-type-env-scoped-carrier-return-matches-env?
  [carrier : tc_core.TcTypeEnvScopedCarrier]) : bool
  (match (tc_core.tc-type-env-scoped-carrier-current-return-type
    (tc_core.tc-global-shared-view carrier))
    [(Ok carrier-ty)
      (match (tc_core.tc-current-return-type
        (tc_core.tc-type-env-scoped-carrier-env carrier))
        [(Ok env-ty) (tc_core.tc-type-eq carrier-ty env-ty)]
        [_ false])]
    [(Err _)
      (match (tc_core.tc-current-return-type
        (tc_core.tc-type-env-scoped-carrier-env carrier))
        [(Err _) true]
        [_ false])]))

(define (tc-type-env-scoped-carrier-smoke?) : bool
  (let
    [_outer-id : i64 (ci.intern "outer")]
    [_inner-id : i64 (ci.intern "inner")]
    [_resource-id : i64 (ci.intern "resource")]
    [_arena-id : i64 (ci.intern "arena")]
    [_atomic-id : i64 (ci.intern "atomic")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-push-region-id
          (tc_core.tc-empty-env)
          (ci.intern "cached-base")))]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-from-env base)]
    [fn-id : i64 (ci.intern "carrier-callback")]
    [callback-ty : ast.AstType (tc_core.tc-fn0 (I64))]
    (set! carrier (tc-type-env-scoped-carrier-bind-default-boundary carrier))
    (set! carrier (tc-type-env-scoped-carrier-push-region carrier _outer-id))
    (set! carrier (tc-type-env-scoped-carrier-enter-unsafe carrier))
    (set!
      carrier
      (tc_core.tc-type-env-scoped-carrier-bind-return-type carrier (I64)))
    (set!
      carrier
      (tc-type-env-scoped-carrier-bind-cleanup-owner carrier _resource-id))
    (set!
      carrier
      (tc_core.tc-type-env-scoped-carrier-bind-id carrier _resource-id (String)))
    (set!
      carrier
      (tc-type-env-scoped-carrier-bind-ordinary-arena-owner carrier _arena-id))
    (set!
      carrier
      (tc_core.tc-type-env-scoped-carrier-bind-id carrier _arena-id (I64)))
    (set!
      carrier
      (tc-type-env-scoped-carrier-bind-atomic-arena-owner carrier _atomic-id))
    (set!
      carrier
      (tc_core.tc-type-env-scoped-carrier-bind-id carrier _atomic-id (I64)))
    (let
      [_outer-snapshot-smoke : i64 0]
      (set! carrier (tc-type-env-scoped-carrier-push-region carrier _inner-id))
      (set!
        carrier
        (tc-type-env-scoped-carrier-bind-unsafe-id carrier fn-id callback-ty))
      (let
        [deep : tc_core.TcTypeEnvScopedCarrier
          (tc-type-env-scoped-carrier-bind-many
            carrier
            (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
        [snapshot : tc_core.TcTypeEnvScopedCarrier
          (tc_core.tc-type-env-scoped-carrier-from-marker-visible-env
            (tc_core.tc-type-env-scoped-carrier-env deep))]
        [deep-sidecar : tc_core.TcTypeEnvScopedSidecar
          (tc-type-env-scoped-carrier-sidecar
            (tc_core.tc-global-shared-view deep))]
        [before-restore : bool
          (and
            (tc-type-env-scoped-carrier-region-matches-env?
              (tc_core.tc-global-shared-view deep))
            (tc-type-env-scoped-carrier-return-matches-env?
              (tc_core.tc-global-shared-view deep))
            (tc_core.tc-type-env-scoped-carrier-in-unsafe?
              (tc_core.tc-global-shared-view deep))
            (tc_core.tc-in-unsafe?
              (tc_core.tc-type-env-scoped-carrier-env deep))
            (match (tc_core.tc-type-env-scoped-carrier-active-region
              (tc_core.tc-global-shared-view deep))
              [(Some region) (= region _inner-id)]
              [_ false])
            (tc_core.tc-cleanup-owner-active-id?
              (tc_core.tc-type-env-scoped-carrier-env deep)
              _resource-id)
            (tc_core.tc-ordinary-arena-owner-active-id?
              (tc_core.tc-type-env-scoped-carrier-env deep)
              _arena-id)
            (tc_core.tc-atomic-arena-owner-active-id?
              (tc_core.tc-type-env-scoped-carrier-env deep)
              _atomic-id)
            (tc_core.tc-type-env-scoped-carrier-in-unsafe?
              (tc_core.tc-global-shared-view snapshot))
            (match (tc_core.tc-type-env-scoped-carrier-active-region
              (tc_core.tc-global-shared-view snapshot))
              [(Some region) (= region _inner-id)]
              [_ false])
            (match (tc_core.tc-type-env-scoped-carrier-current-return-type
              (tc_core.tc-global-shared-view snapshot))
              [(Ok (I64)) true]
              [_ false])
            (tc_core.tc-type-env-scoped-carrier-cleanup-owner-active?
              (tc_core.tc-global-shared-view snapshot)
              _resource-id)
            (tc-type-env-scoped-carrier-ordinary-arena-owner-active?
              (tc_core.tc-global-shared-view snapshot)
              _arena-id)
            (tc-type-env-scoped-carrier-atomic-arena-owner-active?
              (tc_core.tc-global-shared-view snapshot)
              _atomic-id)
            (tc_core.tc-type-env-scoped-carrier-lifetime-visible-id?
              (tc_core.tc-global-shared-view snapshot)
              _arena-id)
            (tc_core.tc-type-env-scoped-carrier-lifetime-visible-id?
              (tc_core.tc-global-shared-view snapshot)
              _resource-id)
            (tc_core.tc-type-env-scoped-carrier-lifetime-outlives-binding-id?
              (tc_core.tc-global-shared-view snapshot)
              _resource-id
              _arena-id)
            (not
              (tc_core.tc-type-env-scoped-carrier-lifetime-outlives-binding-id?
                (tc_core.tc-global-shared-view snapshot)
                _arena-id
                _resource-id))
            (tc_core.tc-type-env-scoped-carrier-lifetime-outlives-lifetime-id?
              (tc_core.tc-global-shared-view snapshot)
              base
              _resource-id
              _arena-id)
            (not
              (tc_core.tc-type-env-scoped-carrier-lifetime-outlives-lifetime-id?
                snapshot
                base
                _arena-id
                _resource-id))
            (tc_core.tc-binding-unsafe-id?
              (tc_core.tc-type-env-scoped-carrier-env deep)
              fn-id)
            (match (tc_core.tc-type-env-scoped-sidecar-lookup-id
              deep-sidecar
              fn-id)
              [(Found (Func _ _) unsafe _ _ _) (and unsafe)]
              [_ false])
            (match (tc-type-env-scoped-stack-marker-lookup
              deep-sidecar.stack
              DefaultBoundary)
              [(Found marker-id (Unit) _ _)
                (= marker-id (tc_core.tc-default-boundary-id))]
              [_ false])
            (match (tc-type-env-scoped-stack-marker-lookup
              deep-sidecar.stack
              CleanupOwner)
              [(Found marker-id (Var owner) _ _)
                (and
                  (= marker-id (tc_core.tc-cleanup-owner-marker-id))
                  (string.eq (ci.intern-str owner) "resource"))]
              [_ false])
            (match (tc-type-env-scoped-stack-marker-lookup
              deep-sidecar.stack
              OrdinaryArenaOwner)
              [(Found marker-id (Var owner) _ _)
                (and
                  (= marker-id (tc_core.tc-ordinary-arena-owner-marker-id))
                  (string.eq (ci.intern-str owner) "arena"))]
              [_ false])
            (match (tc-type-env-scoped-stack-marker-lookup
              deep-sidecar.stack
              AtomicArenaOwner)
              [(Found marker-id (Var owner) _ _)
                (and
                  (= marker-id (tc_core.tc-atomic-arena-owner-marker-id))
                  (string.eq (ci.intern-str owner) "atomic"))]
              [_ false]))]
        before-restore))))

(cfg
  test
  (define (tc-type-env-scoped-runtime-smoke?) : bool
    (let
      [was-active : bool
        (tc_core.tc-type-env-scoped-runtime-active? (tc_core.tc-default-env))]
      [outer-id : i64 (ci.intern "outer")]
      [inner-id : i64 (ci.intern "inner")]
      [resource-id : i64 (ci.intern "resource")]
      [runtime-tail-id : i64 (ci.intern "runtime-tail")]
      [runtime-unsafe-id : i64 (ci.intern "runtime-unsafe")]
      [runtime-callback-id : i64 (ci.intern "runtime-callback")]
      [base-env : tc_core.TcTypeEnv
        (tc_core.tc-bind-return-type
          (tc_core.tc-push-region-id
            (tc_core.tc-enter-unsafe
              (tc_core.tc-bind-id
                (tc_core.tc-default-env)
                runtime-tail-id
                (String)))
            outer-id)
          (I64))]
      [carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-from-env base-env)]
      [outer-save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
      [runtime-env : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          (tc-bind-cleanup-owner base-env resource-id)
          resource-id
          (String))]
      [scope-save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-save runtime-env)]
      [unsafe-env : tc_core.TcTypeEnv
        (tc_core.tc-bind-unsafe-id runtime-env runtime-unsafe-id (I64))]
      [c-abi-env : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          unsafe-env
          runtime-callback-id
          (tc_core.tc-fn0 (I64)))]
      [shadow-env : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          c-abi-env
          cbi.compiler-builtin-id-tl-private-string-length
          (tc_core.tc-fn1 (I64) (I64)))]
      [inner-env : tc_core.TcTypeEnv
        (tc_core.tc-push-region-id shadow-env inner-id)]
      [inner-ok : bool
        (and
          (match (tc_core.tc-active-region inner-env)
            [(Some region) (= region inner-id)]
            [_ false])
          (match (tc_core.tc-lookup-id inner-env runtime-tail-id)
            [(Ok (String)) true]
            [_ false])
          (match (tc_core.tc-lookup-id inner-env runtime-unsafe-id)
            [(Ok (I64)) true]
            [_ false])
          (tc_core.tc-name-bound-id? inner-env runtime-unsafe-id)
          (match (tc_core.tc-lookup-unsafe-id inner-env runtime-unsafe-id)
            [(Ok (I64) unsafe) unsafe]
            [_ false])
          (not
            (tc_core.tc-default-builtin-unshadowed-id?
              inner-env
              cbi.compiler-builtin-id-tl-private-string-length)))]
      (tc_core.tc-type-env-scoped-runtime-restore! scope-save)
      (let
        [restored-ok : bool
          (and
            (match (tc_core.tc-active-region runtime-env)
              [(Some region) (= region outer-id)]
              [_ false])
            (match (tc_core.tc-current-return-type runtime-env)
              [(Ok (I64)) true]
              [_ false])
            (tc_core.tc-in-unsafe? runtime-env)
            (tc_core.tc-cleanup-owner-active-id? runtime-env resource-id)
            (match (tc_core.tc-lookup-id runtime-env runtime-tail-id)
              [(Ok (String)) true]
              [_ false])
            (match (tc_core.tc-lookup-id runtime-env runtime-unsafe-id)
              [(Err _) true]
              [_ false])
            (not (tc_core.tc-name-bound-id? runtime-env runtime-unsafe-id))
            (tc_core.tc-default-builtin-unshadowed-id?
              runtime-env
              cbi.compiler-builtin-id-tl-private-string-length))]
        (tc_core.tc-type-env-scoped-runtime-restore! outer-save)
        (and
          (not was-active)
          (not (tc_core.tc-type-env-scoped-runtime-active? runtime-env))
          inner-ok
          restored-ok)))))

(cfg
  test
  (define (tc-type-env-scoped-job-isolation-smoke?) : bool
    (let
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [lazy-before : bool
        (and
          (= (tc_core.tc-job-state-type-env-scoped-state-address job-a) 0)
          (= (tc_core.tc-job-state-type-env-scoped-state-address job-b) 0))]
      [name-a : i64 (ci.intern "scoped-job-a")]
      [name-b : i64 (ci.intern "scoped-job-b")]
      [lifetime-a : i64 (ci.intern "scoped-job-lifetime-a")]
      [lifetime-a-inner : i64 (ci.intern "scoped-job-lifetime-a-inner")]
      [base-a : tc_core.TcTypeEnv
        (tc_core.tc-push-region-id
          (tc_core.tc-push-region-id
            (tc_core.tc-empty-env-with-job-state job-a)
            lifetime-a)
          lifetime-a-inner)]
      [base-b : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job-b)]
      [state-a : tc_core.TcTypeEnvScopedState
        (tc_core.tc-job-state-type-env-scoped-state job-a)]
      [state-b : tc_core.TcTypeEnvScopedState
        (tc_core.tc-job-state-type-env-scoped-state job-b)]
      [save-a : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter!
          (tc_core.tc-type-env-scoped-carrier-from-env base-a))]
      [env-a : tc_core.TcTypeEnv (tc_core.tc-bind-id base-a name-a (I64))]
      ;; Entering B while A is live must select B's carrier without suspending A.
      [save-b : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter!
          (tc_core.tc-type-env-scoped-carrier-from-env base-b))]
      [env-b : tc_core.TcTypeEnv (tc_core.tc-bind-id base-b name-b (Bool))]
      [interleaved : bool
        (and
          lazy-before
          (not (= state-a.address state-b.address))
          (tc_core.tc-type-env-scoped-runtime-active? env-a)
          (tc_core.tc-type-env-scoped-runtime-active? env-b)
          (match (tc_core.tc-lookup-id env-a name-a)
            [(Ok (I64)) true]
            [_ false])
          (match (tc_core.tc-lookup-id env-a name-b)
            [(Err _) true]
            [_ false])
          (match (tc_core.tc-lookup-id env-b name-b)
            [(Ok (Bool)) true]
            [_ false])
          (match (tc_core.tc-lookup-id env-b name-a)
            [(Err _) true]
            [_ false])
          ;; These two queries populate equal-shaped visibility memo cells in
          ;; different states; B's miss must not replace A's hit.
          (tc_core.tc-lifetime-visible-id? env-a lifetime-a)
          (not (tc_core.tc-lifetime-visible-id? env-b lifetime-a))
          (tc_core.tc-lifetime-visible-id? env-a lifetime-a)
          ;; Exercise the other two independently stored memo cells with the
          ;; same A-hit/B-miss/A-hit pattern.
          (tc_core.tc-lifetime-outlives-binding-id? env-a lifetime-a name-a)
          (not
            (tc_core.tc-lifetime-outlives-binding-id? env-b lifetime-a name-a))
          (tc_core.tc-lifetime-outlives-binding-id? env-a lifetime-a name-a)
          (tc_core.tc-lifetime-outlives-lifetime-id?
            env-a
            lifetime-a
            lifetime-a-inner)
          (not
            (tc_core.tc-lifetime-outlives-lifetime-id?
              env-b
              lifetime-a
              lifetime-a-inner))
          (tc_core.tc-lifetime-outlives-lifetime-id?
            env-a
            lifetime-a
            lifetime-a-inner))]
      (tc_core.tc-job-state-reset-derived-caches! job-b)
      (let
        [reset-isolated : bool
          (and
            interleaved
            (tc_core.tc-type-env-scoped-runtime-active? env-a)
            (not (tc_core.tc-type-env-scoped-runtime-active? env-b))
            (match (tc_core.tc-lookup-id env-a name-a)
              [(Ok (I64)) true]
              [_ false])
            (tc_core.tc-lifetime-visible-id? env-a lifetime-a))]
        (tc_core.tc-type-env-scoped-runtime-restore! save-b)
        (tc_core.tc-job-state-release-type-env-scoped-state! job-b)
        (let
          [release-isolated : bool
            (and
              reset-isolated
              (= (tc_core.tc-job-state-type-env-scoped-state-address job-b) 0)
              (tc_core.tc-type-env-scoped-runtime-active? env-a))]
          [next-b : tc_core.TcTypeEnv
            (tc_core.tc-empty-env-with-job-state job-b)]
          [state-b-next : tc_core.TcTypeEnvScopedState
            (tc_core.tc-job-state-type-env-scoped-state job-b)]
          (tc_core.tc-type-env-scoped-runtime-restore! save-a)
          (and
            release-isolated
            (> state-b-next.address 0)
            (=
              (tc_core.tc-job-state-type-env-scoped-state-address job-b)
              state-b-next.address)
            (= next-b.abi-pad state-b-next.address)
            (not (tc_core.tc-type-env-scoped-runtime-active? next-b))
            (not (tc_core.tc-type-env-scoped-runtime-active? env-a))))))))

(cfg
  test
  (test
    tc-type-env-scoped-job-isolation
    (if (tc-type-env-scoped-job-isolation-smoke?)
      unit
      (io.panic "typecheck: scoped environment job isolation smoke failed"))))

(define (tc-type-env-scoped-primary-storage-smoke?) : bool
  (let
    [tail-only-id : i64 (tc_core.tc-generated-name-id "tail-only")]
    [shadow-id : i64 (tc_core.tc-generated-name-id "shadow")]
    [alias-id : i64 (tc_core.tc-generated-name-id "alias")]
    [hygiene-id : i64 (tc_core.tc-generated-name-id "hygiene-value")]
    [mirrored-id : i64 (tc_core.tc-generated-name-id "mirrored")]
    [fresh-id : i64 (tc_core.tc-generated-name-id "fresh")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id (tc_core.tc-empty-env) tail-only-id (String)))]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-from-env base)]
    [fn-id : i64 (tc_core.tc-generated-name-id "scoped-primary-fn")]
    (set!
      carrier
      (tc_core.tc-type-env-scoped-carrier-bind-id carrier shadow-id (I64)))
    (set!
      carrier
      (tc_core.tc-type-env-scoped-carrier-bind-id carrier shadow-id (Bool)))
    (set!
      carrier
      (tc-type-env-scoped-carrier-bind-alias-id-if-free
        carrier
        shadow-id
        (String)))
    (set!
      carrier
      (tc-type-env-scoped-carrier-bind-alias-id-if-free carrier alias-id (I64)))
    (set!
      carrier
      (tc-type-env-scoped-carrier-bind-unsafe-id
        carrier
        fn-id
        (tc_core.tc-fn0 (I64))))
    (let
      [snapshot : tc_core.TcTypeEnv
        (tc_core.tc-type-env-scoped-carrier-env carrier)]
      [default-carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-from-env
            (tc_core.tc-env-with-cache (tc_core.tc-default-env)))
          cbi.compiler-builtin-id-tl-private-string-length
          (tc_core.tc-fn1 (I64) (I64)))]
      [hygiene-carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-from-env
            (tc_core.tc-hygiene-global-env
              (tc_core.tc-bind-id (tc_core.tc-empty-env) hygiene-id (I64))))
          hygiene-id
          (Bool))]
      [mirrored-carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-from-marker-visible-env
            (tc_core.tc-bind-id (tc_core.tc-empty-env) mirrored-id (I64)))
          fresh-id
          (Bool))]
      [mirrored-snapshot : tc_core.TcTypeEnv
        (tc_core.tc-type-env-scoped-carrier-env mirrored-carrier)]
      (and
        (match (tc-type-env-scoped-carrier-lookup-id carrier tail-only-id)
          [(Ok (String)) true]
          [_ false])
        (match (tc-type-env-scoped-carrier-lookup-id carrier shadow-id)
          [(Ok (Bool)) true]
          [_ false])
        (match (tc-type-env-scoped-carrier-lookup-id carrier alias-id)
          [(Ok (I64)) true]
          [_ false])
        (tc-type-env-scoped-carrier-binding-unsafe-id? carrier fn-id)
        (match (tc_core.tc-lookup-id snapshot tail-only-id)
          [(Ok (String)) true]
          [_ false])
        (match (tc_core.tc-lookup-id snapshot shadow-id)
          [(Ok (Bool)) true]
          [_ false])
        (tc_core.tc-binding-unsafe-id? snapshot fn-id)
        (not
          (tc_core.tc-default-builtin-unshadowed-id?
            (tc_core.tc-type-env-scoped-carrier-env default-carrier)
            cbi.compiler-builtin-id-tl-private-string-length))
        (match (tc-lookup-hygiene-global-id
          (tc_core.tc-type-env-scoped-carrier-env hygiene-carrier)
          hygiene-id)
          [(Ok (I64)) true]
          [_ false])
        (=
          (tc_core.tc-ordinary-binding-rank-id-from
            mirrored-snapshot
            fresh-id
            0)
          0)
        (=
          (tc_core.tc-ordinary-binding-rank-id-from
            mirrored-snapshot
            mirrored-id
            0)
          1)))))

(define (tc-type-env-scoped-stack-smoke?) : bool
  (cbi.compiler-builtin-initialize-for-parse!)
  (and
    (tc-type-env-scoped-stack-grow-smoke?)
    (tc-type-env-scoped-stack-sparse-cache-repair-smoke?)
    (tc-type-env-scoped-sidecar-smoke?)
    (tc-type-env-scoped-carrier-smoke?)
    (tc-type-env-scoped-primary-storage-smoke?)
    (cfg test (tc-type-env-scoped-runtime-smoke?) true)))

(test
  tc-type-env-scoped-stack
  (if (tc-type-env-scoped-stack-smoke?)
    unit
    (io.panic "typecheck: scoped type env smoke failed")))

(define (tc-type-env-walker-api-smoke?) : bool
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [lookup-base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-bind-id
          (tc_core.tc-empty-env)
          (ci.intern "global")
          (String)))]
    [lookup-local : tc_core.TcTypeEnv
      (tc_core.tc-bind-id lookup-base (ci.intern "local") (I64))]
    [lookup-deep : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        lookup-local
        (+ (tc_core.tc-local-cache-threshold) 4))]
    [marker-base : tc_core.TcTypeEnv
      (tc_core.tc-env-with-cache
        (tc_core.tc-push-region-id (tc_core.tc-empty-env) (ci.intern "outer")))]
    [inner-id : i64 (ci.intern "inner")]
    [marker-local : tc_core.TcTypeEnv
      (tc_core.tc-push-region-id marker-base inner-id)]
    [marker-deep : tc_core.TcTypeEnv
      (tc-type-env-bind-many
        marker-local
        (+ (* (tc_core.tc-local-cache-threshold) 2) 8))]
    [marker-scoped : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-from-marker-visible-env marker-deep)]
    [unsafe-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-unsafe-id
        (tc_core.tc-empty-env)
        (ci.intern "unsafe-value")
        (I64))]
    [hygiene-top : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) (ci.intern "visible") (I64))]
    [hygiene-root : tc_core.TcTypeEnv
      (tc_core.tc-hygiene-global-env hygiene-top)]
    [hygiene-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id hygiene-root (ci.intern "visible") (Bool))]
    (and
      (match (tc-type-env-lookup-step lookup-local (ci.intern "local"))
        [(Found (I64)) true]
        [_ false])
      (match (tc-type-env-lookup-step lookup-local (ci.intern "global"))
        [(Miss rest-env)
          (match (tc-type-env-lookup-step rest-env (ci.intern "global"))
            [(Found (String)) true]
            [_ false])]
        [_ false])
      (match (tc_core.tc-type-env-marker-step
        (tc_core.tc-type-env-marker-start marker-local))
        [(Bind key (Var region) _)
          (and (= key (tc_core.tc-region-marker-id)) (= region inner-id))]
        [_ false])
      (match (tc_core.tc-type-env-scoped-marker-step
        (tc_core.tc-type-env-scoped-carrier-marker-cursor marker-scoped))
        [(Bind key (I64) _)
          (=
            key
            (ci.intern
              (str_cat.str-cat
                "local"
                (string.int->string
                  (- (+ (* (tc_core.tc-local-cache-threshold) 2) 8) 1)))))]
        [_ false])
      (match (tc-type-env-unsafe-lookup-step
        unsafe-env
        (ci.intern "unsafe-value"))
        [(Found (I64) unsafe) unsafe]
        [_ false])
      (match (tc_core.tc-ptr-addr-of-local-lookup
        hygiene-env
        (ci.intern "visible"))
        [(Ok (Bool)) true]
        [_ false])
      (match (tc_core.tc-ptr-addr-of-local-lookup
        hygiene-root
        (ci.intern "visible"))
        [(Err _) true]
        [_ false])
      (match (tc_core.tc-lookup-id lookup-deep (ci.intern "global"))
        [(Ok (String)) true]
        [_ false])
      (match (tc_core.tc-lookup-id lookup-deep (ci.intern "local"))
        [(Ok (I64)) true]
        [_ false])
      (match (tc_core.tc-active-region marker-deep)
        [(Some region) (= region (ci.intern "inner"))]
        [_ false])
      (tc_core.tc-lifetime-visible-id? marker-deep (ci.intern "inner"))
      (not (tc_core.tc-lifetime-visible-id? marker-deep (ci.intern "outer")))
      (match (tc_core.tc-lookup-id hygiene-env (ci.intern "visible"))
        [(Ok (Bool)) true]
        [_ false])
      (match (tc-lookup-hygiene-global-id hygiene-env (ci.intern "visible"))
        [(Ok (I64)) true]
        [_ false]))))

(test
  tc-type-env-walker-api
  (if (tc-type-env-walker-api-smoke?)
    unit
    (io.panic "typecheck: env walker api smoke failed")))

;; #8998: a binding whose own type carries its name (`[a : (& a T)]`) is a
;; self-named carrier, not the binding of its lifetime `a`; that lifetime is an
;; older binding spelled `a`. A local cache window keeps only the newest binding
;; of a name, so lookups past the carrier still reach the older one, whether the
;; window holds both or only the carrier, as on the uncached spine.
(define (tc-type-env-carrier-shadow-cache-smoke?) : bool
  (let
    [name : i64 (ci.intern "carrier-shadowed")]
    [outer : i64 (ci.intern "carrier-outer")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) outer (I64))]
    [older : tc_core.TcTypeEnv (tc_core.tc-bind-id base name (I64))]
    [ok : bool true]
    (for [gap (iterator.range 0 2)]
      (let
        [before : tc_core.TcTypeEnv
          (tc-type-env-bind-many
            older
            (if (= gap 0)
              3
              (+ (tc_core.tc-local-cache-threshold) 4)))]
        [raw : tc_core.TcTypeEnv
          (tc-type-env-bind-many
            (tc_core.tc-bind-id before name (ast.ast-ty-ref name (& (I64))))
            4)]
        [cached : tc_core.TcTypeEnv (tc_core.tc-env-with-local-cache raw)]
        (unless
          (and
            (tc-type-env-cache-head? cached)
            (tc_core.tc-lifetime-visible-id? raw name)
            (tc_core.tc-lifetime-visible-id? cached name)
            (>= (tc_core.tc-ordinary-binding-rank-id-from raw name 0) 0)
            (=
              (tc_core.tc-ordinary-binding-rank-id-from raw name 0)
              (tc_core.tc-ordinary-binding-rank-id-from cached name 0))
            ;; The older binding is newer than `outer`, as on the raw spine.
            (tc_core.tc-lifetime-outlives-lifetime-id? raw outer name)
            (tc_core.tc-lifetime-outlives-lifetime-id? cached outer name)
            (not (tc_core.tc-lifetime-outlives-lifetime-id? raw name outer))
            (not (tc_core.tc-lifetime-outlives-lifetime-id? cached name outer)))
          (set! ok false))))
    ok))

;; #8998: the unconstrained lifetime outlives every lifetime and none outlives
;; it, not even an unshadowed `program`; it is visible everywhere and is never
;; rendered by its internal spelling.
(define (tc-unconstrained-lifetime-order-smoke?) : bool
  (let
    [free : i64 (tc_core.tc-unconstrained-lifetime-id)]
    [ordinary : i64 (ci.intern "unconstrained-order-ordinary")]
    [program : i64 (ci.intern "program")]
    [temporary : i64 (tc_core.tc-call-temporary-lifetime-id)]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) ordinary (I64))]
    [shadowed : tc_core.TcTypeEnv (tc_core.tc-bind-id env program (I64))]
    (and
      (tc_core.tc-lifetime-outlives-lifetime-id? env free free)
      (tc_core.tc-lifetime-outlives-lifetime-id? env free ordinary)
      (not (tc_core.tc-lifetime-outlives-lifetime-id? env ordinary free))
      (not (tc_core.tc-lifetime-outlives-lifetime-id? env program free))
      (not (tc_core.tc-lifetime-outlives-lifetime-id? shadowed program free))
      (tc_core.tc-lifetime-outlives-lifetime-id? env free temporary)
      (not (tc_core.tc-lifetime-outlives-lifetime-id? env temporary free))
      (tc_core.tc-lifetime-visible-id? env free)
      (string.eq
        (tc_core.tc-lifetime-diagnostic-name "source" free)
        "an unconstrained lifetime"))))

(define (tc-wide-nominal-context-ok?) : bool
  (let
    [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-with-capacity 128)]
    [fields : ast.AstTypeList (ast.ast-type-list-with-capacity 1)]
    (for [i (iterator.range 0 128)]
      (ast.ast-lifetime-list-push (&mut lifetimes) i))
    (let
      [node : i64
        (ast.ty-node-push-raw
          (& (ast.ast-ty-struct-args (ci.intern "Inner") lifetimes)))]
      (ast.ast-type-list-push (&mut fields) node)
      (let
        [same : ast.AstTypeList
          (tc_core.tc-constructor-context-params
            (tc_core.tc-lifetime-subst-push Nil 127 127)
            (& fields))]
        [renamed : ast.AstTypeList
          (tc_core.tc-constructor-context-params
            (tc_core.tc-lifetime-subst-push Nil 127 128)
            (& fields))]
        (and
          (= node (ast.ast-type-list-get (& same) 0 -1))
          (match (ast.ty-node-get (ast.ast-type-list-get (& renamed) 0 -1))
            [(StructArgs _ args)
              (let
                [ok : bool (= 128 (ast.ty-node-list-len args))]
                (for [i (iterator.range 0 128)]
                  (unless
                    (=
                      (ast.ty-node-list-get args i)
                      (if (= i 127)
                        128
                        i))
                    (set! ok false)))
                ok)]
            [_ false]))))))

;; #8998: the hidden-collision substitution expands each distinct node of a
;; shared type graph once and keeps shared children shared: over
;; `T0 = (& r i64)`, `Td = (Tuple T(d-1) T(d-1))` (d + 2 distinct nodes) it
;; expands and creates at most d + 2 nodes, and an identity renames nothing.
(define (tc-lifetime-subst-shared-dag-smoke?) : bool
  (let
    [from : i64 (ci.intern "shared-dag-from")]
    [to : i64 (ci.intern "shared-dag-to")]
    [rename : tc_core.TcLifetimeSubst
      (tc_core.tc-lifetime-subst-push tc_core.TcLifetimeSubst.Nil from to)]
    [same : tc_core.TcLifetimeSubst
      (tc_core.tc-lifetime-subst-push tc_core.TcLifetimeSubst.Nil to to)]
    [ok : bool true]
    (for [step (iterator.range 0 3)]
      (let
        [depth : i64
          (if (= step 0)
            8
            (if (= step 1)
              16
              32))]
        [leaf : i64 (ast.ty-node-push-raw (& (I64)))]
        [node : i64 (ast.ty-node-push-raw (& (ast.AstType.Ref from leaf)))]
        (for [_level (iterator.range 0 depth)]
          (let
            [elems : ast.AstTypeList (ast.ast-type-list-with-capacity 2)]
            (ast.ast-type-list-push (&mut elems) node)
            (ast.ast-type-list-push (&mut elems) node)
            (set! node (ast.ty-node-push-raw (& (ast.ast-ty-tuple elems))))))
        (let
          [expansions : i64 tc_core.tc-lifetime-subst-shared-expansions]
          [created : i64 tc_core.tc-lifetime-subst-shared-new-nodes]
          [fields : ast.AstTypeList (ast.ast-type-list-with-capacity depth)]
          (for [_field (iterator.range 0 depth)]
            (ast.ast-type-list-push (&mut fields) node))
          (let
            [absent : ast.AstTypeList
              (tc_core.tc-constructor-context-params Nil (& fields))]
            [hints : ast.AstTypeList
              (tc_core.tc-constructor-context-params rename (& fields))]
            [out : i64 (ast.ast-type-list-get (& hints) 0 -1)]
            [expanded : i64
              (- tc_core.tc-lifetime-subst-shared-expansions expansions)]
            [new-nodes : i64
              (- tc_core.tc-lifetime-subst-shared-new-nodes created)]
            [before-identity : i64 tc_core.tc-lifetime-subst-shared-new-nodes]
            [identity : ast.AstTypeList
              (tc_core.tc-constructor-context-params same (& fields))]
            (unless
              (and
                (<= expanded (+ depth 2))
                (<= new-nodes (+ depth 2))
                (!= out node)
                (ast.ast-type-list-empty? (& absent))
                (= hints.len depth)
                (= out (ast.ast-type-list-get (& hints) (- depth 1) -1))
                (= node (ast.ast-type-list-get (& identity) 0 -1))
                (= tc_core.tc-lifetime-subst-shared-new-nodes before-identity)
                (match (ast.ty-node-get out)
                  [(Tuple elems)
                    (=
                      (ast.ast-type-list-get
                        (& (ast.ty-node-type-list elems))
                        0
                        -1)
                      (ast.ast-type-list-get
                        (& (ast.ty-node-type-list elems))
                        1
                        -2))]
                  [_ false]))
              (set! ok false))))))
    ok))

;; #8998: the ENV that `tc-lifetime-lookup-paths-agree-smoke?` builds over BASE:
;; an ordinary `outer`, one combined signature marker for `m1` and `m2`, an
;; ordinary `shadowed`, FILL bindings, then a self-named carrier also spelled
;; `shadowed`, a `local` and FILL more.
(define (tc-lifetime-agree-env [base : tc_core.TcTypeEnv] [fill : i64]) : tc_core.TcTypeEnv
  (let
    [markers : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    (ast.ast-lifetime-list-push (&mut markers) (ci.intern "agree-m1"))
    (ast.ast-lifetime-list-push (&mut markers) (ci.intern "agree-m2"))
    (let
      [outer : tc_core.TcTypeEnv
        (tc_core.tc-bind-id base (ci.intern "agree-outer") (I64))]
      [signed : tc_core.TcTypeEnv
        (tc_core.tc-bind-signature-lifetime-markers
          outer
          (ast.AstMaybeType.Some
            (ast.ast-ty-var-args
              (tc_core.tc-signature-lifetime-marker-id)
              markers)))]
      [older : tc_core.TcTypeEnv
        (tc-type-env-bind-many
          (tc_core.tc-bind-id signed (ci.intern "agree-shadowed") (I64))
          fill)]
      [carrier : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          older
          (ci.intern "agree-shadowed")
          (ast.ast-ty-ref (ci.intern "agree-shadowed") (& (I64))))]
      (tc-type-env-bind-many
        (tc_core.tc-bind-id carrier (ci.intern "agree-local") (I64))
        fill))))

;; Whether every outlives and visibility answer over the agreement names is the
;; same in ENV and REFERENCE.
(define (tc-lifetime-answers-agree?
  [env : tc_core.TcTypeEnv]
  [reference : tc_core.TcTypeEnv]) : bool
  (let
    [names : (Array i64 9)
      (array
        (ci.intern "agree-outer")
        (ci.intern "agree-m1")
        (ci.intern "agree-m2")
        (ci.intern "agree-shadowed")
        (ci.intern "agree-local")
        (ci.intern "agree-missing")
        (ci.intern "program")
        (tc_core.tc-unconstrained-lifetime-id)
        (tc_core.tc-call-temporary-lifetime-id))]
    [ok : bool true]
    (for [value (iterator.range 0 (array-length names))]
      (unless
        (=
          (tc_core.tc-lifetime-visible-id? env (array-ref names value))
          (tc_core.tc-lifetime-visible-id? reference (array-ref names value)))
        (set! ok false))
      (for [target (iterator.range 0 (array-length names))]
        (unless
          (=
            (tc_core.tc-lifetime-outlives-lifetime-id?
              env
              (array-ref names value)
              (array-ref names target))
            (tc_core.tc-lifetime-outlives-lifetime-id?
              reference
              (array-ref names value)
              (array-ref names target)))
          (set! ok false))))
    ok))

;; #8998: lifetime lookups agree between the uncached spine, local cache
;; windows (one holding both `shadowed` bindings, and one holding only the
;; carrier) and the scoped runtime, before and after a scope is popped; the
;; markers are incomparable, a missing name is invisible, and the carrier's
;; lifetime is the older `shadowed`.
(define (tc-lifetime-lookup-paths-agree-smoke?) : bool
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [ok : bool true]
    (for [step (iterator.range 0 2)]
      (let
        [fill : i64
          (if (= step 0)
            2
            40)]
        [raw : tc_core.TcTypeEnv
          (tc-lifetime-agree-env (tc_core.tc-default-env) fill)]
        [cached : tc_core.TcTypeEnv (tc_core.tc-env-with-local-cache raw)]
        [carrier : tc_core.TcTypeEnvScopedCarrier
          (tc_core.tc-type-env-scoped-carrier-from-env (tc_core.tc-default-env))]
        [outer-save : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
        [scope-save : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-save (tc_core.tc-default-env))]
        [scoped : tc_core.TcTypeEnv
          (tc-lifetime-agree-env (tc_core.tc-default-env) fill)]
        [scoped-ok : bool
          (and
            (tc_core.tc-type-env-scoped-runtime-active? scoped)
            (tc-lifetime-answers-agree? scoped raw))]
        (tc_core.tc-type-env-scoped-runtime-restore! scope-save)
        (let
          [popped-ok : bool
            (and
              (not
                (tc_core.tc-lifetime-visible-id?
                  (tc_core.tc-default-env)
                  (ci.intern "agree-m1")))
              (not
                (tc_core.tc-lifetime-visible-id?
                  (tc_core.tc-default-env)
                  (ci.intern "agree-shadowed")))
              (not
                (tc_core.tc-lifetime-visible-id?
                  (tc_core.tc-default-env)
                  (ci.intern "agree-local")))
              (tc_core.tc-lifetime-visible-id?
                (tc_core.tc-default-env)
                (ci.intern "program")))]
          (tc_core.tc-type-env-scoped-runtime-restore! outer-save)
          (unless
            (and
              scoped-ok
              popped-ok
              (tc-lifetime-answers-agree? cached raw)
              (not
                (tc_core.tc-lifetime-outlives-lifetime-id?
                  raw
                  (ci.intern "agree-m1")
                  (ci.intern "agree-m2")))
              (not
                (tc_core.tc-lifetime-visible-id?
                  raw
                  (ci.intern "agree-missing")))
              (tc_core.tc-lifetime-outlives-lifetime-id?
                raw
                (ci.intern "agree-shadowed")
                (ci.intern "agree-local"))
              (not
                (tc_core.tc-lifetime-outlives-lifetime-id?
                  raw
                  (ci.intern "agree-shadowed")
                  (ci.intern "agree-outer"))))
            (set! ok false)))))
    ok))

(define (tc-type-env-local-cache-smoke?) : bool
  (cbi.compiler-builtin-initialize-for-parse!)
  (and
    (tc-type-env-local-cache-behavior-smoke?)
    (tc-type-env-local-cache-default-shadow-smoke?)
    (tc-type-env-local-cache-partial-layer-smoke?)
    (tc-type-env-local-cache-default-shadow-partial-miss-smoke?)
    (tc-type-env-local-cache-depth-cap-smoke?)
    (tc-arena-phase-nested-structural-record-smoke?)
    (tc-type-env-local-cache-deep-scan-smoke?)
    (tc-type-env-local-cache-c-function-smoke?)
    (tc-type-env-local-cache-lambda-capture-smoke?)
    (tc-type-env-scoped-stack-smoke?)
    (tc-type-env-carrier-shadow-cache-smoke?)
    (tc-unconstrained-lifetime-order-smoke?)
    (tc-wide-nominal-context-ok?)
    (tc-lifetime-subst-shared-dag-smoke?)
    (tc-lifetime-lookup-paths-agree-smoke?)
    (tc-type-env-walker-api-smoke?)))

(test
  tc-type-env-local-cache
  (if (tc-type-env-local-cache-smoke?)
    unit
    (io.panic "typecheck: local env cache smoke failed")))

(test
  tc-source-leading-segment-raw-ordering
  (if (tc-source-leading-segment-raw-ordering-smoke?)
    unit
    (io.panic "typecheck: raw dotted-local ordering smoke failed")))

(test
  tc-type-env-explicit-cache-layering
  (cbi.compiler-builtin-initialize-for-parse!)
  (if (tc-type-env-explicit-cache-layering-lookup-smoke?)
    unit
    (io.panic "typecheck: explicit env cache lookup layering smoke failed"))
  (if (tc-type-env-explicit-cache-layering-flags-smoke?)
    unit
    (io.panic "typecheck: explicit env cache flag layering smoke failed"))
  (if (tc-type-env-explicit-cache-layering-marker-smoke?)
    unit
    (io.panic "typecheck: explicit env cache marker layering smoke failed"))
  (if (tc-type-env-c-function-selected-key-smoke?)
    unit
    (io.panic "typecheck: selected C ABI fnptr key smoke failed")))

(test
  tc-type-env-intern-builtin-fixture-state
  (cbi.compiler-builtin-initialize-for-parse!)
  (let
    [caller : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [caller-table : i64 (ci.intern-active-table-id)]
    [caller-generation : i64 (ci.intern-generation)]
    [caller-alloc : i64 cbi.compiler-builtin-id-tl-alloc]
    [caller-name : i64 (ci.intern "fixture-caller")]
    [caller-count : i64 (ci.intern-pool-len)]
    (ast_tests.with-test-interns
      (let
        [table-a : i64 (ci.intern-active-table-id)]
        [generation-a : i64 (ci.intern-generation)]
        (test.assert-false (= table-a caller-table) "fixture owns its table")
        (ci.intern-reset!)
        (test.assert-false
          (cbi.compiler-builtin-table-current?)
          "reset invalidates the previous builtin generation")
        (let
          [_prefix : i64 (ci.intern "fixture-a-prefix")]
          [reset-generation : i64 (ci.intern-generation)]
          ;; The minimized failing prefix: reset, then synthetic cache setup.
          (test.assert-true
            (tc-type-env-local-cache-smoke?)
            "synthetic cache fixtures initialize their builtin IDs")
          (test.assert-false
            (= generation-a reset-generation)
            "fixture reset advances its generation")
          (let
            [alloc-a : i64 cbi.compiler-builtin-id-tl-alloc]
            [builtins-a : cbi.CompilerBuiltinIdsState (cbi.state-capture)]
            (ast_tests.with-test-interns
              (test.assert-false
                (= (ci.intern-active-table-id) table-a)
                "nested fixture owns another table")
              (test.assert-false
                (= cbi.compiler-builtin-id-tl-alloc alloc-a)
                "different prefixes produce different builtin IDs")
              (cbi.state-install! builtins-a)
              (test.assert-false
                (cbi.compiler-builtin-table-current?)
                "equal-looking IDs cannot substitute for builtin ownership")
              (cbi.compiler-builtin-initialize-for-parse!))
            (cbi.compiler-builtin-refresh!)
            (test.assert-i64-eq (ci.intern-active-table-id) table-a "restore A")
            (test.assert-i64-eq
              (ci.intern-generation)
              reset-generation
              "restore A's reset generation")
            (test.assert-i64-eq
              cbi.compiler-builtin-id-tl-alloc
              alloc-a
              "restore A's matching builtins")))))
    (cbi.compiler-builtin-refresh!)
    (test.assert-i64-eq
      (ci.intern-active-table-id)
      caller-table
      "restore caller")
    (test.assert-i64-eq
      (ci.intern-generation)
      caller-generation
      "preserve caller generation")
    (test.assert-i64-eq
      (ci.intern-pool-len)
      caller-count
      "preserve caller pool")
    (test.assert-i64-eq
      cbi.compiler-builtin-id-tl-alloc
      caller-alloc
      "restore caller builtins")
    (test.assert-true
      (string.eq (ci.intern-str caller-name) "fixture-caller")
      "preserve caller spellings")
    (test.assert-i64-eq
      (ci.intern-compat-state-table-id caller)
      caller-table
      "caller snapshot still identifies the same owner")))

(define (tc-spmd-env-box-smoke?) : bool
  (let
    [lane-id : i64 (ci.intern "lane")]
    [idx-id : i64 (ci.intern "idx")]
    [x-id : i64 (ci.intern "x")]
    [flag-id : i64 (ci.intern "flag")]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-bind-id (tc_core.tc-empty-env) x-id (I64))
        flag-id
        (Bool))]
    [shadow-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-bind-id (tc_core.tc-empty-env) x-id (I64))
        x-id
        (Bool))]
    [shadow-spmd : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-from-type-env shadow-env)]
    [outer : tc_core.TcSpmdEnv (tc_core.tc-spmd-env-from-type-env env)]
    [local : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-bind-id outer lane-id (I64) Varying Local)]
    [updated : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-set-local-class-id local lane-id Uniform)]
    [indexed : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-bind-role-id
        updated
        idx-id
        (I64)
        Uniform
        Local
        ForeachIndex)]
    [marked-outer : tc_core.TcSpmdEnv (tc_core.tc-spmd-env-mark-outer indexed)]
    [branch-right : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-set-local-class-id indexed lane-id Varying)]
    [merged : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-merge-classes indexed branch-right)]
    [restore-mark : tc_core.TcSpmdEnvMark (tc_core.tc-spmd-env-mark outer)]
    [restored : tc_core.TcSpmdEnv
      (tc_core.tc-spmd-env-restore updated restore-mark)]
    (and
      (match (tc_core.tc-spmd-env-lookup-id updated lane-id)
        [(Found (I64) (Uniform) (Local) (Value)) true]
        [_ false])
      (tc_core.tc-spmd-env-has-local-id? updated lane-id)
      (match (tc_core.tc-spmd-env-lookup-id updated x-id)
        [(Found (I64) (Uniform) (Outer) (Value)) true]
        [_ false])
      (match (tc_core.tc-spmd-env-lookup-id shadow-spmd x-id)
        [(Found (Bool) (Uniform) (Outer) (Value)) true]
        [_ false])
      (match (tc_core.tc-spmd-env-lookup-id marked-outer idx-id)
        [(Found (I64) (Uniform) (Outer) (ForeachIndex)) true]
        [_ false])
      (not (tc_core.tc-spmd-env-has-local-id? marked-outer lane-id))
      (match (tc_core.tc-spmd-env-lookup-id marked-outer lane-id)
        [(Found (I64) (Uniform) (Outer) (Value)) true]
        [_ false])
      (match (tc_core.tc-spmd-env-lookup-id merged lane-id)
        [(Found (I64) (Varying) (Local) (Value)) true]
        [_ false])
      (match (tc_core.tc-spmd-env-lookup-id merged idx-id)
        [(Found (I64) (Uniform) (Local) (ForeachIndex)) true]
        [_ false])
      (match (tc_core.tc-spmd-env-lookup-id (tc-spmd-env-pop updated 1) lane-id)
        [(Missing) true]
        [_ false])
      (match (tc_core.tc-spmd-env-lookup-id restored lane-id)
        [(Missing) true]
        [_ false]))))

(cfg
  test
  (define (tc-import-alias-summary-index-test-slot-or
    [index : (& index tc_core.TcImportAliasSummaryIndex)]
    [module-id : i64]
    [fallback : i64]) : i64
    (match (tc_core.tc-import-alias-summary-index-lookup index module-id)
      [(Found slot) slot]
      [(Missing) fallback])))

(cfg
  test
  (define (tc-import-alias-summary-index-test-def-at?
    [decls : (& ast.AstDeclList)]
    [index : i64]
    [expected-name : i64]
    [expected-value : i64]) : bool
    (match (ast.ast-decl-list-ref decls index)
      [(Def _ name _ value)
        (and (= name expected-name) (= value expected-value))]
      [_ false])))

(cfg
  test
  (define (tc-import-alias-summary-index-borrowed-rows-smoke?) : bool
    (let
      [module-a : i64 (ci.intern "summary-index-module-a")]
      [module-b : i64 (ci.intern "summary-index-module-b")]
      [root-name : i64 (ci.intern "summary-index-root")]
      [generated-name : i64 (ci.intern "summary-index-generated")]
      [test-name : i64 (ci.intern "summary-index-test")]
      [bin-name : i64 (ci.intern "summary-index-bin")]
      [str-name : i64 (ci.intern "summary-index-str")]
      [last-a-name : i64 (ci.intern "summary-index-last-a")]
      [b-name : i64 (ci.intern "summary-index-b")]
      [base : ast.AstDeclList (ast.ast-decl-list-with-capacity 1)]
      [_dummy : unit (ast.ast-decl-list-push (&mut base) (Module -101))]
      [_module-a : unit (ast.ast-decl-list-push (&mut base) (Module module-a))]
      [_generated : unit
        (ast.ast-decl-list-push
          (&mut base)
          (ast.ast-decl-comptime-decl-with-meta
            (Some
              "summary-generator"
              "summary-item"
              (ast.ast-expr-list-new)
              "summary-key")
            (ast.ast-decl-def-id generated-name (No) 21)))]
      [_test : unit
        (ast.ast-decl-list-push
          (&mut base)
          (ast.ast-decl-test-id test-name 22 (ast.ast-source-span 1 2 3 4)))]
      [_bin : unit
        (ast.ast-decl-list-push (&mut base) (IncludeBin bin-name "summary.bin"))]
      [_str : unit
        (ast.ast-decl-list-push (&mut base) (IncludeStr str-name "summary.txt"))]
      [_last-a : unit
        (ast.ast-decl-list-push
          (&mut base)
          (ast.ast-decl-def-id last-a-name (No) 25))]
      [_module-b : unit (ast.ast-decl-list-push (&mut base) (Module module-b))]
      [_b : unit
        (ast.ast-decl-list-push
          (&mut base)
          (ast.ast-decl-def-id b-name (No) 31))]
      ;; Tail shares grown source storage but is not prependable. Rebuilding a
      ;; root row in front gives the index a non-zero-offset source and mirrors
      ;; the generated-list prepend/rebuild shapes used by macro expansion.
      [tail : ast.AstDeclList (ast_tests.ast-decl-list-tail base)]
      [all-decls : ast.AstDeclList
        (ast.ast-decl-list-prepend-builder
          (ast.ast-decl-def-id root-name (No) 11)
          tail)]
      [summary : tc_core.TcImportAliasSummaryIndex
        (tc_core.tc-import-alias-summary-index-build-current all-decls)]
      [root-slot : i64
        (tc-import-alias-summary-index-test-slot-or
          (& summary)
          cbi.compiler-builtin-id-fix-empty
          -1)]
      [a-slot : i64
        (tc-import-alias-summary-index-test-slot-or (& summary) module-a -1)]
      [b-slot : i64
        (tc-import-alias-summary-index-test-slot-or (& summary) module-b -1)]
      [root-decls : ast.AstDeclList
        (unsafe
          (ptr-read (ptr-offset (__tl_array-data summary.decls) root-slot)))]
      [a-decls : ast.AstDeclList
        (unsafe
          (ptr-read (ptr-offset (__tl_array-data summary.decls) a-slot)))]
      [b-decls : ast.AstDeclList
        (unsafe
          (ptr-read (ptr-offset (__tl_array-data summary.decls) b-slot)))]
      [generated-meta-ok : bool
        (match (let
          [decl (ast.ast-decl-list-ref a-decls 0)]
          (ast.ast-decl-generated-meta decl))
          [(Some _ _ _ key) (string.eq key "summary-key")]
          [(No) false])]
      ;; A later source-slot write must not affect the owned per-module list.
      [_rewrite-source : unit
        (set!
          (array-ref all-decls.slots (+ all-decls.offset 2))
          (ast.ast-decl-def-id generated-name (No) 99))]
      [empty-summary : tc_core.TcImportAliasSummaryIndex
        (tc_core.tc-import-alias-summary-index-build-current
          (& (ast.ast-decl-list-new)))]
      (and
        (> all-decls.offset 0)
        (= summary.count 3)
        (>= root-slot 0)
        (>= a-slot 0)
        (>= b-slot 0)
        (match (tc_core.tc-import-alias-summary-index-lookup (& summary) -202)
          [(Missing) true]
          [_ false])
        (= (ast.ast-decl-list-len (& root-decls)) 1)
        (tc-import-alias-summary-index-test-def-at?
          (& root-decls)
          0
          root-name
          11)
        (= (ast.ast-decl-list-len (& a-decls)) 5)
        (tc-import-alias-summary-index-test-def-at?
          (& a-decls)
          0
          generated-name
          21)
        generated-meta-ok
        (match (ast.ast-decl-list-ref a-decls 1)
          [(Test name body _ span)
            (and
              (= name test-name)
              (= body 22)
              (= (ast.ast-source-span-start-line span) 1)
              (= (ast.ast-source-span-end-line span) 3))]
          [_ false])
        (match (ast.ast-decl-list-ref a-decls 2)
          [(IncludeBin name path)
            (and (= name bin-name) (string.eq path "summary.bin"))]
          [_ false])
        (match (ast.ast-decl-list-ref a-decls 3)
          [(IncludeStr name path)
            (and (= name str-name) (string.eq path "summary.txt"))]
          [_ false])
        (tc-import-alias-summary-index-test-def-at?
          (& a-decls)
          4
          last-a-name
          25)
        (= (ast.ast-decl-list-len (& b-decls)) 1)
        (tc-import-alias-summary-index-test-def-at? (& b-decls) 0 b-name 31)
        (= empty-summary.count 0)
        (match (tc_core.tc-import-alias-summary-index-lookup
          (& empty-summary)
          module-a)
          [(Missing) true]
          [_ false])))))

(cfg
  test
  (test
    import_alias_summary_index_borrowed_rows
    (if (tc-import-alias-summary-index-borrowed-rows-smoke?)
      unit
      (io.panic "typecheck: import alias summary row borrowing failed"))))

(cfg
  test
  (define (tc-literal-pool-test-root
    [pools : ast.AstNodePoolContext]
    [literal : ast.AstLiteral]
    [line : i64]) : i64
    (let
      [leaf : i64 (ast.ast-node-pool-context-expr-push pools (Literal literal))]
      [original : i64
        (ast.ast-expr-source-view-with-pools
          pools
          leaf
          (ast.ast-source-span line 3 line 9))]
      [expanded : i64
        (ast.ast-node-pool-context-expr-push
          pools
          (MacroExpansion original 0 0))]
      (ast.ast-expr-source-view-with-pools
        pools
        expanded
        (ast.ast-source-span (+ line 10) 5 (+ line 10) 11)))))

(cfg
  test
  (define (tc-literal-pool-test-context [pools : ast.AstNodePoolContext]) : tc_core.TcContext
    (tc_core.tc-context-new
      (ast.ast-program (ast.ast-decl-list-new))
      (csym.compiler-symbols-empty)
      (csym.compiler-registries-empty)
      ""
      cbi.compiler-builtin-id-fix-empty
      pools)))

(test
  tc-literal-expression-pool-isolation
  (let
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-c : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [root-a : i64 (tc-literal-pool-test-root pools-a (Int 17 "17") 7)]
    [root-b : i64 (tc-literal-pool-test-root pools-b (Float "3.5") 41)]
    [root-c : i64 (tc-literal-pool-test-root pools-c (Float "1e100") 83)]
    [ctx-a : tc_core.TcContext (tc-literal-pool-test-context pools-a)]
    [ctx-b : tc_core.TcContext (tc-literal-pool-test-context pools-b)]
    [ctx-c : tc_core.TcContext (tc-literal-pool-test-context pools-c)]
    [saved : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [owned-ok? : bool false]
    [compat-ok? : bool false]
    [integer-ok? : bool false]
    ;; All roots have identical integer ids. The installed integer pool must
    ;; not turn the other owners' float syntax into an integer literal.
    (unsafe
      (ast.ast-node-pool-context-install! pools-a))
    (set!
      owned-ok?
      (and
        (= root-a root-b)
        (= root-a root-c)
        (tc_core.tc-float-literal-expr?
          ctx-b
          (tc_core.tc-context-expr-get ctx-b root-b))
        (not
          (tc_core.tc-integer-literal-expr?
            ctx-b
            (tc_core.tc-context-expr-get ctx-b root-b)))
        (match (tc_core.tc-float-literal-expr-with-expected
          ctx-b
          (tc_core.tc-context-expr-get ctx-b root-b)
          (F32))
          [(Ok ty) (tc_core.tc-type-eq ty (F32))]
          [_ false])
        ;; Literal validation returns raw errors; the diagnostic boundary
        ;; attaches locations. Check rejection and retained provenance
        ;; separately rather than decoding raw text as a located diagnostic.
        (match (tc_core.tc-float-literal-expr-with-expected
          ctx-c
          (tc_core.tc-context-expr-get ctx-c root-c)
          (F32))
          [(Err message)
            (string.eq
              message
              (cdiag.compiler-diagnostic-typecheck-tagged
                (TypeMismatch)
                "typecheck: non-finite f32 literal is not supported"))]
          [_ false])
        (match (ast_tests.ast-node-pool-context-expr-canonical-span
          pools-c
          root-c)
          [(Some span)
            (and
              (= (ast.ast-source-span-start-line span) 83)
              (= (ast.ast-source-span-start-col span) 3))]
          [_ false])
        (match (ast.ast-node-pool-context-expr-view-span pools-c root-c)
          [(Some span)
            (and
              (= (ast.ast-source-span-start-line span) 93)
              (= (ast.ast-source-span-start-col span) 5))]
          [_ false])
        (ast.ast-node-pool-context-expr-span-oracle-ok? pools-c)))
    (unsafe
      (ast.ast-node-pool-context-install! pools-b))
    (set!
      integer-ok?
      (and
        (tc_core.tc-integer-literal-expr?
          ctx-a
          (tc_core.tc-context-expr-get ctx-a root-a))
        (not
          (tc_core.tc-float-literal-expr?
            ctx-a
            (tc_core.tc-context-expr-get ctx-a root-a)))
        (match (tc_core.tc-integer-literal-expr-with-expected
          ctx-a
          (tc_core.tc-context-expr-get ctx-a root-a)
          (I64))
          [(Ok ty) (tc_core.tc-type-eq ty (I64))]
          [_ false])
        (not (tc_core.tc-integer-literal-expr? ctx-a (Literal (Bool true))))
        (not (tc_core.tc-float-literal-expr? ctx-a (Literal (Bool true))))))
    ;; A compatibility pool context does not redirect typechecker reads: the
    ;; owner-A context still reads its integer literal at the shared id.
    (unsafe
      (ast.ast-node-pool-compat-context-use! pools-b))
    (set!
      compat-ok?
      (and
        (tc_core.tc-integer-literal-expr?
          ctx-a
          (tc_core.tc-context-expr-get ctx-a root-b))
        (not
          (tc_core.tc-float-literal-expr?
            ctx-a
            (tc_core.tc-context-expr-get ctx-a root-b)))
        (match (tc_core.tc-integer-literal-expr-with-expected
          ctx-a
          (tc_core.tc-context-expr-get ctx-a root-b)
          (I64))
          [(Ok ty) (tc_core.tc-type-eq ty (I64))]
          [_ false])))
    (ast.ast-node-pool-compat-context-clear!)
    (unsafe
      (ast.ast-node-pool-context-install! saved))
    (unless
      (and owned-ok? integer-ok? compat-ok?)
      (io.panic
        "typecheck: literal owner, contextual type, or source provenance changed"))))

(cfg
  test
  (test
    tc-unbound-edit-distance-adjacent-transposition
    (let
      [len : i64 5]
      [previous-previous-row : (__tl_dyn-array i64) (__tl_make-array i64 len)]
      [previous-row : (__tl_dyn-array i64) (__tl_make-array i64 len)]
      [current-row : (__tl_dyn-array i64) (__tl_make-array i64 len)]
      (unless
        (and
          (=
            (tc_core.tc-unbound-edit-distance
              "emti"
              "emit"
              (&mut previous-previous-row)
              (&mut previous-row)
              (&mut current-row))
            1)
          (=
            (tc_core.tc-unbound-edit-distance
              "emit"
              "emit"
              (&mut previous-previous-row)
              (&mut previous-row)
              (&mut current-row))
            0))
        (io.panic "typecheck: adjacent-transposition distance failed")))))

(cfg
  test
  (test
    tc-unbound-visible-name-persistent-and-qualified
    (ast_tests.with-test-interns
      (ci.intern-reset!)
      (cbi.compiler-builtin-initialize-for-parse!)
      (let
        [module-id : i64 (ci.intern "suggest-module")]
        [other-module-id : i64 (ci.intern "suggest-other")]
        [candidate-id : i64 (ci.intern "render-value")]
        [wanted-id : i64 (ci.intern "render-valuf")]
        [qualified-wanted-id : i64 (ci.intern "alias.render-valuf")]
        [plain-id : i64 (ci.intern "plain-value")]
        [plain-wanted-id : i64 (ci.intern "plain-valuf")]
        [qualified-plain-wanted-id : i64 (ci.intern "alias.plain-valuf")]
        [base : tc_core.TcTypeEnv (tc_core.tc-empty-env)]
        [session : cis.InternStructuralSessionHandle
          (tc_core.tc-type-env-structural-session base)]
        [candidate-key : i64
          (tc_core.tc-module-name-id-by-id-for-session
            session
            module-id
            candidate-id)]
        [other-key : i64
          (tc_core.tc-module-name-id-by-id-for-session
            session
            other-module-id
            (ci.intern "render-valve"))]
        ;; Repeated bindings collapse to one cache entry and must produce one
        ;; source candidate, independent of hash-table iteration order.
        [env : tc_core.TcTypeEnv
          (tc_core.tc-env-with-cache
            (tc_core.tc-bind-id
              (tc_core.tc-bind-id
                (tc_core.tc-bind-id
                  (tc_core.tc-bind-id base candidate-key (I64))
                  candidate-key
                  (Bool))
                other-key
                (String))
              plain-id
              (I64)))]
        [visible : tc_core.TcUnboundVisibleNames
          (tc_core.tc-unbound-visible-names true module-id false env)]
        [unqualified : String
          (tc_core.tc-unbound-near-miss
            true
            module-id
            env
            "render-valuf"
            wanted-id)]
        [qualified : String
          (tc_core.tc-unbound-near-miss
            true
            module-id
            env
            "alias.render-valuf"
            qualified-wanted-id)]
        [plain : String
          (tc_core.tc-unbound-near-miss
            true
            module-id
            env
            "plain-valuf"
            plain-wanted-id)]
        [qualified-plain : String
          (tc_core.tc-unbound-near-miss
            true
            module-id
            env
            "alias.plain-valuf"
            qualified-plain-wanted-id)]
        (unless
          (and
            (= visible.len 2)
            (string.eq unqualified "render-value")
            (string.eq qualified "alias.render-value")
            (string.eq plain "plain-value")
            (string.eq qualified-plain ""))
          (io.panic
            "typecheck: persistent/qualified visible-name enumeration failed"))
        (ci.intern-reset!)
        (cbi.compiler-builtin-initialize-for-parse!)
        (let
          [hidden-id : i64 (ci.intern "__alpha")]
          [hidden-wanted-id : i64 (ci.intern "alpha")]
          [hidden-env : tc_core.TcTypeEnv
            (tc_core.tc-bind-id (tc_core.tc-empty-env) hidden-id (I64))]
          [hidden-result : String
            (tc_core.tc-unbound-near-miss
              false
              -1
              hidden-env
              "alpha"
              hidden-wanted-id)]
          (unless
            (string.eq hidden-result "")
            (io.panic "typecheck: visible-name reset isolation failed"))
          (ci.intern-reset!)
          (cbi.compiler-builtin-initialize-for-parse!))))))

(cfg
  test
  (test
    tc-unbound-visible-name-structural-and-scoped-reset
    (ast_tests.with-test-interns
      (ci.intern-reset!)
      (cbi.compiler-builtin-initialize-for-parse!)
      (let
        [module-id : i64 (ci.intern "macro-module")]
        [macro-source-id : i64 (ci.intern "macro-value")]
        [structural-source-id : i64 (ci.intern "structural-name")]
        [base : tc_core.TcTypeEnv (tc_core.tc-empty-env)]
        [session : cis.InternStructuralSessionHandle
          (tc_core.tc-type-env-structural-session base)]
        [macro-id : i64
          (tc_core.macro-hygiene-global-id
            session
            module-id
            macro-source-id
            false)]
        [structural-id : i64
          (cis.intern-fresh-local-identity-raw
            (cis.intern-structural-session-fresh-local-identity
              session
              7
              structural-source-id))]
        [persistent : tc_core.TcTypeEnv
          (tc_core.tc-env-with-cache
            (tc_core.tc-bind-id
              (tc_core.tc-bind-id base macro-id (I64))
              structural-id
              (Bool)))]
        [macro-result : String
          (tc_core.tc-unbound-near-miss
            true
            module-id
            persistent
            "m.macro-valuf"
            (ci.intern "m.macro-valuf"))]
        [structural-result : String
          (tc_core.tc-unbound-near-miss
            false
            -1
            persistent
            "structural-namf"
            (ci.intern "structural-namf"))]
        [carrier-before : tc_core.TcTypeEnvScopedCarrier
          (tc_core.tc-type-env-scoped-carrier-from-env persistent)]
        [mark : tc_core.TcTypeEnvScopedCarrierMark
          (tc_core.tc-type-env-scoped-carrier-snapshot-mark
            (tc_core.tc-global-shared-view carrier-before))]
        [scoped-id : i64 (ci.intern "scoped-value")]
        [scoped-wanted-id : i64 (ci.intern "scoped-valuf")]
        [inactive-scoped-result : String
          (tc_core.tc-unbound-near-miss
            false
            -1
            persistent
            "scoped-valuf"
            scoped-wanted-id)]
        [carrier-after : tc_core.TcTypeEnvScopedCarrier
          (tc_core.tc-type-env-scoped-carrier-bind-id
            carrier-before
            scoped-id
            (String))]
        [active-save : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-enter!
            (tc_core.tc-global-shared-view carrier-after))]
        [scoped-result : String
          (tc_core.tc-unbound-near-miss
            false
            -1
            persistent
            "scoped-valuf"
            scoped-wanted-id)]
        (tc_core.tc-type-env-scoped-runtime-restore! active-save)
        (let
          [restored : tc_core.TcTypeEnvScopedCarrier
            (tc_core.tc-type-env-scoped-carrier-restore carrier-after mark)]
          [restored-save : tc_core.TcTypeEnvScopedRuntimeSave
            (tc_core.tc-type-env-scoped-runtime-enter! restored)]
          [restored-result : String
            (tc_core.tc-unbound-near-miss
              false
              -1
              persistent
              "scoped-valuf"
              scoped-wanted-id)]
          (tc_core.tc-type-env-scoped-runtime-restore! restored-save)
          (unless
            (and
              (string.eq macro-result "m.macro-value")
              (string.eq structural-result "structural-name")
              (string.eq inactive-scoped-result "")
              (string.eq scoped-result "scoped-value")
              (string.eq restored-result ""))
            (io.panic
              "typecheck: structural/scoped visible-name enumeration failed"))
          (ci.intern-reset!)
          (cbi.compiler-builtin-initialize-for-parse!))))))

(cfg
  test
  (test
    tc-unbound-visible-name-two-job-isolation
    (ast_tests.with-test-interns
      (ci.intern-reset!)
      (cbi.compiler-builtin-initialize-for-parse!)
      (let
        [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [env-a : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job-a)]
        [env-b : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job-b)]
        [name-a : i64 (ci.intern "job-alpha")]
        [name-b : i64 (ci.intern "job-bravo")]
        [carrier-a : tc_core.TcTypeEnvScopedCarrier
          (tc_core.tc-type-env-scoped-carrier-bind-id
            (tc_core.tc-type-env-scoped-carrier-from-env env-a)
            name-a
            (I64))]
        [carrier-b : tc_core.TcTypeEnvScopedCarrier
          (tc_core.tc-type-env-scoped-carrier-bind-id
            (tc_core.tc-type-env-scoped-carrier-from-env env-b)
            name-b
            (Bool))]
        [save-a : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-enter! carrier-a)]
        [save-b : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-enter! carrier-b)]
        [result-a : String
          (tc_core.tc-unbound-near-miss
            false
            -1
            env-a
            "job-alphb"
            (ci.intern "job-alphb"))]
        [result-b : String
          (tc_core.tc-unbound-near-miss
            false
            -1
            env-b
            "job-bravp"
            (ci.intern "job-bravp"))]
        (tc_core.tc-type-env-scoped-runtime-restore! save-b)
        (tc_core.tc-type-env-scoped-runtime-restore! save-a)
        (unless
          (and
            (string.eq result-a "job-alpha")
            (string.eq result-b "job-bravo"))
          (io.panic "typecheck: visible-name job isolation failed"))
        (ci.intern-reset!)
        (cbi.compiler-builtin-initialize-for-parse!)))))

(cfg
  test
  (test
    tc-unbound-near-miss-stable-and-tie-broken
    (ast_tests.with-test-interns
      (ci.intern-reset!)
      (cbi.compiler-builtin-initialize-for-parse!)
      (let
        [alpha-id : i64 (ci.intern "alpha")]
        [wanted-id : i64 (ci.intern "alphi")]
        [env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id (tc_core.tc-empty-env) alpha-id (I64))]
        [first : String
          (tc_core.tc-unbound-near-miss false -1 env "alphi" wanted-id)]
        ;; A repeat with the same inputs gives the same suggestion.
        (unless
          (string.eq
            first
            (tc_core.tc-unbound-near-miss false -1 env "alphi" wanted-id))
          (io.panic "typecheck: near-miss scan changed a stable result"))
        (unless
          (string.eq first "alpha")
          (io.panic "typecheck: near-miss scan result wrong"))
        ;; A candidate interned and bound later is found by the next scan:
        ;; at the same distance the alphabetically smaller name wins.
        (let
          [alph-id : i64 (ci.intern "alph")]
          [env2 : tc_core.TcTypeEnv (tc_core.tc-bind-id env alph-id (I64))]
          [after : String
            (tc_core.tc-unbound-near-miss false -1 env2 "alphi" wanted-id)]
          (unless
            (string.eq after "alph")
            (io.panic
              "typecheck: near-miss scan ignored a newly bound candidate"))
          (unless
            (string.eq
              after
              (tc_core.tc-unbound-near-miss false -1 env2 "alphi" wanted-id))
            (io.panic "typecheck: near-miss scan changed the updated result"))
          (ci.intern-reset!)
          (cbi.compiler-builtin-initialize-for-parse!))))))

(define (tc-dotted-identity-refused?
  [ctx : tc_core.TcContext]
  [env : tc_core.TcTypeEnv]
  [key : i64]) : bool
  (and
    (match (tc_core.tc-dotted-alias-flat-variant-key-id ctx env "" key)
      [(option_i64.None) true]
      [_ false])
    (match (tc_core.tc-dotted-alias-variant-key-id ctx "" key)
      [(option_i64.None) true]
      [_ false])
    (match (tc_core.tc-dotted-alias-variant-handle ctx "" key)
      [(option_i64.None) true]
      [_ false])
    (match (tc_core.tc-dotted-alias-variant-handle-for-enum-id
      ctx
      key
      (ci.intern "Choice")
      (ci.intern "Some"))
      [(option_i64.None) true]
      [_ false])))

(define (tc-dotted-identity-diagnostic?
  [ctx : tc_core.TcContext]
  [env : tc_core.TcTypeEnv]
  [key : i64]) : bool
  (match (tc_core.tc-locate-spanned-error-with-context
    ctx
    env
    (ast.AstExpr.Var key)
    (ast.ast-source-span 7 3 7 9)
    (str_cat.str-cat (tc_core.tc-unbound-name-message-prefix) "api.Choice.Some"))
    [(tc_core.ResultTcType.Err message)
      (string.eq
        message
        (tc_core.tc-located-error
          (ast.ast-source-span 7 3 7 9)
          (str_cat.str-cat
            (tc_core.tc-unbound-name-message-prefix)
            "api.Choice.Some")))]
    [_ false]))

(define (tc-dotted-identity-boundary-self-test) : bool
  (ci.intern-reset!)
  (let
    [definition : i64 (ci.intern "definition")]
    [use-module : i64 (ci.intern "use")]
    [definition-target : i64 (ci.intern "definition.target")]
    [use-target : i64 (ci.intern "use.target")]
    [alias : i64 (ci.intern "api")]
    [source : i64 (ci.intern "api.Choice.Some")]
    [bare : i64 (ci.intern "missing")]
    [enum-id : i64 (ci.intern "Choice")]
    [variant : i64 (ci.intern "Some")]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [ctx : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        "use"
        use-module
        pools)]
    [session : cis.InternStructuralSessionHandle
      (tc_core.tc-context-structural-session ctx)]
    [global : i64
      (tc_core.macro-hygiene-global-id session definition source false)]
    [global-bare : i64
      (tc_core.macro-hygiene-global-id session definition bare false)]
    [macro-definition : cis.InternMacroDefinitionIdentity
      (cis.intern-structural-session-macro-definition-identity
        session
        definition
        (ci.intern "fixture"))]
    [local : i64
      (cis.intern-macro-local-identity-raw
        (cis.intern-structural-session-macro-local-identity
          session
          macro-definition
          0
          source))]
    [fresh : i64
      (cis.intern-fresh-local-identity-raw
        (cis.intern-structural-session-fresh-local-identity session 1 source))]
    [composite : i64
      (cis.intern-structural-key-raw
        (cis.intern-structural-session-composite-pair-key
          session
          definition
          source))]
    [slack : i64 (+ (ci.intern-pool-len) 100)]
    [bad-source : i64
      (tc_core.macro-hygiene-global-id session definition slack false)]
    [bad-module : i64
      (tc_core.macro-hygiene-global-id session slack source false)]
    [definition-key : i64
      (csym.compiler-symbol-module-key-id-by-id
        definition-target
        (csym.compiler-enum-qualified-variant-name-id enum-id variant))]
    [use-key : i64
      (csym.compiler-symbol-module-key-id-by-id
        use-target
        (csym.compiler-enum-qualified-variant-name-id enum-id variant))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-bind-id
          (tc_core.tc-empty-env)
          definition-key
          (ast.AstType.I64))
        use-key
        (ast.AstType.I64))]
    (tc_core.tc-lazy-import-stub-record-for-job!
      (tc_core.tc-context-job-state ctx)
      definition
      alias
      definition-target
      false)
    (tc_core.tc-lazy-import-stub-record-for-job!
      (tc_core.tc-context-job-state ctx)
      use-module
      alias
      use-target
      false)
    (let
      [valid? : bool
        (and
          (=
            (tc_core.tc-unbound-suggestion-scope-module-id ctx source)
            use-target)
          (=
            (tc_core.tc-unbound-suggestion-scope-module-id ctx global)
            definition-target)
          (=
            (tc_core.tc-unbound-suggestion-scope-module-id ctx global-bare)
            definition)
          (=
            (tc_core.tc-unbound-suggestion-scope-module-id ctx local)
            use-module)
          (=
            (tc_core.tc-unbound-suggestion-scope-module-id ctx fresh)
            use-module)
          (match (tc_core.tc-dotted-alias-flat-variant-key-id ctx env "" source)
            [(option_i64.Some key) (= key use-key)]
            [_ false])
          (match (tc_core.tc-dotted-alias-flat-variant-key-id ctx env "" global)
            [(option_i64.Some key) (= key definition-key)]
            [_ false])
          (tc-dotted-identity-refused? ctx env local)
          (tc-dotted-identity-refused? ctx env fresh)
          (tc-dotted-identity-refused? ctx env composite)
          (tc-dotted-identity-refused? ctx env slack)
          (tc-dotted-identity-refused? ctx env bad-source)
          (tc-dotted-identity-refused? ctx env bad-module)
          (tc-dotted-identity-refused? ctx env 9223372036854775807)
          (tc-dotted-identity-diagnostic? ctx env local)
          (match (tc_core.tc-var-expr-after-local-field-check
            ctx
            env
            local
            "api.Choice.Some")
            [(tc_core.ResultTcType.Err message)
              (tc_core.tc-unbound-name-message? message)]
            [_ false])
          (tc-dotted-identity-diagnostic? ctx env bad-source)
          (tc-dotted-identity-diagnostic? ctx env bad-module))]
      [saved : ci.InternCompatState (ci.intern-compat-state-capture-active)]
      [decoy : ci.InternCompatState (ci.intern-compat-state-new)]
      [_install : unit (ci.intern-compat-state-install! (& decoy))]
      [foreign? : bool
        (and
          (= (tc_core.tc-unbound-suggestion-scope-module-id ctx global) -1)
          (tc-dotted-identity-refused? ctx env global))]
      [_restore : unit (ci.intern-compat-state-install! (& saved))]
      [restored? : bool
        (=
          (tc_core.tc-unbound-suggestion-scope-module-id ctx global)
          definition-target)]
      [_reset : unit (ci.intern-reset!)]
      [stale? : bool
        (and
          (= (tc_core.tc-unbound-suggestion-scope-module-id ctx global) -1)
          (tc-dotted-identity-refused? ctx env global))]
      (and valid? foreign? restored? stale?))))

(cfg
  test
  (test
    tc-dotted-identity-boundary
    (test.assert-true
      (tc-dotted-identity-boundary-self-test)
      "dotted diagnostics preserve source ownership, definition scopes and invalid-key rejection")))

(cfg
  test
  (test
    tc-unbound-suggestion-suppression-scope
    (ast_tests.with-test-interns
      (ci.intern-reset!)
      (cbi.compiler-builtin-initialize-for-parse!)
      (let
        [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [alpha-id : i64 (ci.intern "alpha")]
        [wanted-id : i64 (ci.intern "alphq")]
        [env-a : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job-a)
            alpha-id
            (I64))]
        [env-b : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job-b)
            alpha-id
            (I64))]
        (unless
          (string.eq
            (tc_core.tc-unbound-near-miss false -1 env-a "alphq" wanted-id)
            "alpha")
          (io.panic "typecheck: near-miss fixture did not suggest alpha"))
        ;; Scopes nest; only the owning job is silenced, and a reported
        ;; diagnostic outside every scope gets its suggestion back.
        (tc_core.tc-unbound-suggestions-suppress-push! env-a)
        (tc_core.tc-unbound-suggestions-suppress-push! env-a)
        (unless
          (and
            (= (tc_core.tc-unbound-suggestion-suppress-depth env-a) 2)
            (= (tc_core.tc-unbound-suggestion-suppress-depth env-b) 0)
            (string.eq
              (tc_core.tc-unbound-near-miss false -1 env-a "alphq" wanted-id)
              "")
            (string.eq
              (tc_core.tc-unbound-near-miss false -1 env-b "alphq" wanted-id)
              "alpha"))
          (io.panic "typecheck: suppression scope leaked or did not suppress"))
        (match (tc_core.tc-unbound-suggestion false -1 env-a "alphq" wanted-id)
          [(No) unit]
          [_ (io.panic "typecheck: suppressed scope still built a suggestion")])
        (tc_core.tc-unbound-suggestions-suppress-pop! env-a)
        (unless
          (string.eq
            (tc_core.tc-unbound-near-miss false -1 env-a "alphq" wanted-id)
            "")
          (io.panic "typecheck: inner pop ended the outer suppression scope"))
        (tc_core.tc-unbound-suggestions-suppress-pop! env-a)
        (unless
          (and
            (= (tc_core.tc-unbound-suggestion-suppress-depth env-a) 0)
            (string.eq
              (tc_core.tc-unbound-near-miss false -1 env-a "alphq" wanted-id)
              "alpha"))
          (io.panic "typecheck: suggestion did not return after the scope"))
        (ci.intern-reset!)
        (cbi.compiler-builtin-initialize-for-parse!)))))

(cfg
  test
  (test
    tc-lifetime-substitution-rewrites-region-wrapper
    (match (tc_core.tc-lifetime-subst-type
      (One 101 202)
      (ast.ast-ty-region 101 (& (String))))
      [(Region region inner)
        (if (and
          (= region 202)
          (match (ast.ty-node-get inner)
            [(String) true]
            [_ false]))
          unit
          (io.panic "typecheck: region lifetime substitution test failed"))]
      [_ (io.panic "typecheck: region lifetime substitution test failed")])))

(cfg
  test
  ;; Seven nodes with identical ids in every pool built here. `owner?` selects
  ;; which payloads the colliding views and expansion wrappers point at, so the
  ;; same copied argument names a different valid fact key in each pool:
  ;;   id  owner                 decoy
  ;;   0   Bool padding          Int 42
  ;;   1   Int 17                Bool padding
  ;;   2   view of 1             view of 0
  ;;   3   view of 2 (nested)    view of 1
  ;;   4   expansion of 3        expansion of 2
  ;;   5   expansion of 4        expansion of 4
  ;;   6   Unit (not a view)     view of 0
  (define (tc-call-arg-fact-test-pool
    [pools : ast.AstNodePoolContext]
    [owner? : bool]) : i64
    (let
      [first : i64
        (ast.ast-node-pool-context-expr-push
          pools
          (if owner?
            (Literal (Bool true))
            (Literal (Int 42 "42"))))]
      [second : i64
        (ast.ast-node-pool-context-expr-push
          pools
          (if owner?
            (Literal (Int 17 "17"))
            (Literal (Bool true))))]
      [line : i64
        (if owner?
          7
          41)]
      [view : i64
        (ast.ast-expr-source-view-with-pools
          pools
          (if owner?
            second
            first)
          (ast.ast-source-span line 3 line 5))]
      [nested : i64
        (ast.ast-expr-source-view-with-pools
          pools
          (if owner?
            view
            second)
          (ast.ast-source-span (+ line 1) 3 (+ line 1) 5))]
      [expanded : i64
        (ast.ast-node-pool-context-expr-push
          pools
          (MacroExpansion
            (if owner?
              nested
              view)
            0
            0))]
      [chained : i64
        (ast.ast-node-pool-context-expr-push
          pools
          (MacroExpansion expanded 0 0))]
      [tail : i64
        (if owner?
          (ast.ast-node-pool-context-expr-push pools (Literal (Unit)))
          (ast.ast-expr-source-view-with-pools
            pools
            first
            (ast.ast-source-span (+ line 2) 3 (+ line 2) 5)))]
      (if (and
        (= first 0)
        (= second 1)
        (= view 2)
        (= nested 3)
        (= expanded 4)
        (= chained 5)
        (= tail 6))
        tail
        (io.panic "typecheck: call-argument fact fixture ids do not collide")))))

(cfg
  test
  (define (tc-call-arg-fact-test-type-is?
    [ctx : tc_core.TcContext]
    [env : tc_core.TcTypeEnv]
    [arg : ast.AstExpr]
    [want : ast.AstType]) : bool
    (match (tc_core.tc-call-arg-expr-type ctx env arg)
      [(Ok ty) (tc_core.tc-type-eq ty want)]
      [(Err _) false])))

(cfg
  test
  ;; The owner's expansion arguments select keys 1 and 2; read through the decoy
  ;; they select key 0, whose seeded fact is Bool.
  (define (tc-call-arg-fact-test-owning-facts?
    [ctx : tc_core.TcContext]
    [env : tc_core.TcTypeEnv]) : bool
    (and
      (tc-call-arg-fact-test-type-is? ctx env (MacroExpansion 2 0 0) (I64))
      (tc-call-arg-fact-test-type-is? ctx env (MacroExpansion 3 0 0) (F64))
      (tc-call-arg-fact-test-type-is? ctx env (MacroExpansion 5 0 0) (F64))
      (tc-call-arg-fact-test-type-is?
        ctx
        env
        (tc_core.tc-context-expr-get ctx 2)
        (I64)))))

(test
  tc-call-arg-fact-key-pool-isolation
  (let
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [_tail-a : i64 (tc-call-arg-fact-test-pool pools-a true)]
    [_tail-b : i64 (tc-call-arg-fact-test-pool pools-b false)]
    [ctx-a : tc_core.TcContext (tc-literal-pool-test-context pools-a)]
    [ctx-b : tc_core.TcContext (tc-literal-pool-test-context pools-b)]
    [state : tc_core.TcBodyState (tc_core.tc-context-body-state ctx-a)]
    [env : tc_core.TcTypeEnv (tc_core.tc-type-env-new)]
    [saved : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [keys-ok? : bool false]
    [compat-ok? : bool false]
    [recording-ok? : bool false]
    [consuming-ok? : bool false]
    [cleared-ok? : bool false]
    [restart-ok? : bool false]
    ;; Every argument below is a copied owner-A expression. The unrelated
    ;; installed pool holds other valid views at the same ids.
    (unsafe
      (ast.ast-node-pool-context-install! pools-b))
    (set!
      keys-ok?
      (and
        ;; A direct source view is its own immediate payload and reads no pool.
        (=
          (tc_core.tc-call-arg-fact-key
            ctx-a
            (& (ast.ast-node-pool-context-expr-get pools-a 2)))
          1)
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 2 0 0))) 1)
        ;; A nested view keys on its immediate payload, not the deepest leaf.
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 3 0 0))) 2)
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 5 0 0))) 2)
        ;; The decoy holds a view where the owner holds a non-view.
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 6 0 0))) -1)
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 1 0 0))) -1)
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (Literal (Int 17 "17")))) -1)
        ;; The decoy's own context selects the decoy's keys for the same ids.
        (= (tc_core.tc-call-arg-fact-key ctx-b (& (MacroExpansion 2 0 0))) 0)
        (= (tc_core.tc-call-arg-fact-key ctx-b (& (MacroExpansion 5 0 0))) 0)
        (= (tc_core.tc-call-arg-fact-key ctx-b (& (MacroExpansion 6 0 0))) 0)))
    ;; A compatibility pool context does not redirect typechecker reads: the
    ;; owner-A context keeps its own keys for the same ids.
    (unsafe
      (ast.ast-node-pool-compat-context-use! pools-b))
    (set!
      compat-ok?
      (and
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 2 0 0))) 1)
        (= (tc_core.tc-call-arg-fact-key ctx-a (& (MacroExpansion 3 0 0))) 2)
        (=
          (tc_core.tc-call-arg-fact-key
            ctx-a
            (& (ast.ast-node-pool-context-expr-get pools-a 2)))
          1)))
    (ast.ast-node-pool-compat-context-clear!)
    ;; Seed three valid keys with distinct types that inference cannot
    ;; produce for these literals, so a hit is distinguishable from a re-walk
    ;; and the decoy-selected key 0 from the owning keys 1 and 2.
    (tc_core.tc-body-type-fact-storage-start! state 8)
    (tc_core.tc-body-type-facts-start-recording! state)
    (tc_core.tc-body-type-fact-record! state 0 (Bool))
    (tc_core.tc-body-type-fact-record! state 1 (I64))
    (tc_core.tc-body-type-fact-record! state 2 (F64))
    (set! recording-ok? (tc-call-arg-fact-test-owning-facts? ctx-a env))
    (tc_core.tc-body-type-facts-start-consuming! state)
    ;; Installing the owner, then the decoy again, must not move the facts an
    ;; unchanged context and argument select.
    (unsafe
      (ast.ast-node-pool-context-install! pools-a))
    (set! consuming-ok? (tc-call-arg-fact-test-owning-facts? ctx-a env))
    (unsafe
      (ast.ast-node-pool-context-install! pools-b))
    (set!
      consuming-ok?
      (and consuming-ok? (tc-call-arg-fact-test-owning-facts? ctx-a env)))
    ;; A cleared table misses: the argument is re-inferred from the owner's
    ;; Int 17 rather than answered by a stale seeded fact, and nothing is
    ;; recorded outside the recording phase.
    (tc_core.tc-body-type-facts-clear! state)
    (set!
      cleared-ok?
      (and
        (tc-call-arg-fact-test-type-is? ctx-a env (MacroExpansion 2 0 0) (I32))
        (< (tc_core.tc-body-type-fact-slot state 0) 0)
        (< (tc_core.tc-body-type-fact-slot state 1) 0)
        (< (tc_core.tc-body-type-fact-slot state 2) 0)))
    ;; A restarted recording stores the re-inferred type under the owning
    ;; key, never under the decoy-selected one, and then serves it as a hit.
    (tc_core.tc-body-type-facts-start-recording! state)
    (set!
      restart-ok?
      (and
        (tc-call-arg-fact-test-type-is? ctx-a env (MacroExpansion 2 0 0) (I32))
        (>= (tc_core.tc-body-type-fact-slot state 1) 0)
        (< (tc_core.tc-body-type-fact-slot state 0) 0)
        (match (tc_core.tc-call-arg-fact-lookup state 1)
          [(Hit ty) (tc_core.tc-type-eq ty (I32))]
          [(Miss) false])))
    (tc_core.tc-body-type-fact-storage-release! state)
    (unsafe
      (ast.ast-node-pool-context-install! saved))
    (unless
      keys-ok?
      (io.panic
        "typecheck: call-argument fact key followed an unrelated expression owner"))
    (unless
      compat-ok?
      (io.panic
        "typecheck: call-argument fact key ignored the explicit compatibility owner"))
    (unless
      (and recording-ok? consuming-ok?)
      (io.panic
        "typecheck: call-argument type came from another owner's body fact"))
    (unless
      (and cleared-ok? restart-ok?)
      (io.panic
        "typecheck: call-argument fact survived a clear or restarted under another key"))))

(cfg
  test
  (define (tc-arena-classifier-identity-ids-ok?) : bool
    (cbi.compiler-builtin-initialize-for-parse!)
    (let
      [generated-module : i64
        (ci.intern-generated-canonical-name "stdlib.arena")]
      [generated-type : i64
        (ci.intern-generated-canonical-name "stdlib.arena/Arena")]
      [generated-phase : i64 (ci.intern-generated-canonical-name "phase")]
      [canonical-phase : i64
        (tc_core.tc-qualified-name-key-id
          cbi.compiler-builtin-id-arena-module
          cbi.compiler-builtin-id-arena-phase-base)]
      [generated-module-phase : i64
        (tc_core.tc-qualified-name-key-id
          generated-module
          cbi.compiler-builtin-id-arena-phase-base)]
      [generated-base-phase : i64
        (tc_core.tc-qualified-name-key-id
          cbi.compiler-builtin-id-arena-module
          generated-phase)]
      (and
        (tc_core.tc-nominal-name-id-eq?
          cbi.compiler-builtin-id-arena-type
          cbi.compiler-builtin-id-arena-type)
        (not
          (tc_core.tc-nominal-name-id-eq?
            generated-type
            cbi.compiler-builtin-id-arena-type))
        (tc_core.tc-arena-canonical-call-base-id?
          (cis.InternStructuralSessionHandle 0)
          canonical-phase
          cbi.compiler-builtin-id-arena-phase-base)
        (not
          (tc_core.tc-arena-canonical-call-base-id?
            (cis.InternStructuralSessionHandle 0)
            generated-module-phase
            cbi.compiler-builtin-id-arena-phase-base))
        (not
          (tc_core.tc-arena-canonical-call-base-id?
            (cis.InternStructuralSessionHandle 0)
            generated-base-phase
            cbi.compiler-builtin-id-arena-phase-base))))))

(cfg
  test
  (test
    tc-arena-classifier-identity-ids
    (if (tc-arena-classifier-identity-ids-ok?)
      unit
      (io.panic "typecheck: arena classifier identity ID test failed"))))

(cfg
  test
  (define (tc-arena-generated-brand-ids-ok?) : bool
    (cbi.compiler-builtin-initialize-for-parse!)
    (let
      [ordinary-a : i64
        (tc_core.tc-arena-brand-id (tc_core.tc-arena-owner-kind-ordinary) 101)]
      [ordinary-a-again : i64
        (tc_core.tc-arena-brand-id (tc_core.tc-arena-owner-kind-ordinary) 101)]
      [ordinary-b : i64
        (tc_core.tc-arena-brand-id (tc_core.tc-arena-owner-kind-ordinary) 102)]
      [atomic-a : i64
        (tc_core.tc-arena-brand-id (tc_core.tc-arena-owner-kind-atomic) 101)]
      [ordinary-ty : ast.AstType
        (tc_core.tc-arena-branded-type
          (tc_core.tc-arena-owner-kind-ordinary)
          101)]
      [atomic-ty : ast.AstType
        (tc_core.tc-arena-branded-type (tc_core.tc-arena-owner-kind-atomic) 101)]
      [rendered : String (tc_core.tc-type-render-ref (& ordinary-ty))]
      [ordinary-prefix : String (tc_core.tc-arena-brand-ordinary-prefix)]
      [env : tc_core.TcTypeEnv (tc_core.tc-empty-env)]
      (and
        (= ordinary-a ordinary-a-again)
        (not (= ordinary-a ordinary-b))
        (not (= ordinary-a atomic-a))
        (tc_core.tc-generated-ordinary-arena-brand-id? ordinary-a)
        (tc_core.tc-generated-atomic-arena-brand-id? atomic-a)
        (tc_core.tc-lifetime-visible-id? env ordinary-a)
        (tc_core.tc-ordinary-arena-owner-active-id? env ordinary-a)
        (tc_core.tc-atomic-arena-owner-active-id? env atomic-a)
        (not (tc_core.tc-atomic-arena-owner-active-id? env ordinary-a))
        (not (tc_core.tc-type-regions-all-atomic-arena-owners? env ordinary-ty))
        (tc_core.tc-type-regions-all-atomic-arena-owners? env atomic-ty)
        (string.contains (& rendered) (& ordinary-prefix))))))

(cfg
  test
  (test
    tc-arena-generated-brand-ids
    (if (tc-arena-generated-brand-ids-ok?)
      unit
      (io.panic "typecheck: generated Arena brand ID test failed"))))

(cfg
  test
  (define (tc-thread-name-kind-job-owned-smoke?) : bool
    (let
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-a : tc_core.TcThreadNameKindState
        (tc_core.tc-job-state-thread-name-kind job-a)]
      [state-b : tc_core.TcThreadNameKindState
        (tc_core.tc-job-state-thread-name-kind job-b)]
      [name-id : ci.InternId
        (ci.intern-id-from-renderable (ci.intern "thread-kind-owned"))]
      [a-ordinary : i64
        (tc_core.tc-thread-name-kind-owned state-a 301 401 name-id "ordinary")]
      [b-spawn : i64
        (tc_core.tc-thread-name-kind-owned state-b 301 401 name-id "spawn")]
      [a-cached : i64
        (tc_core.tc-thread-name-kind-owned state-a 301 401 name-id "spawn")]
      ;; Reusing a numeric ID under a different owner must invalidate A's entry.
      [a-new-owner : i64
        (tc_core.tc-thread-name-kind-owned state-a 302 402 name-id "spawn")]
      (tc-job-state-set-thread-name-kind-enabled! job-a false)
      (let
        [uncached : i64
          (tc_core.tc-thread-name-kind-owned state-a 302 402 name-id "ordinary")]
        [data : tc_core.TcThreadNameKindStateData
          (tc_core.tc-thread-name-kind-state-data state-a)]
        (and
          (= a-ordinary 0)
          (= b-spawn 2)
          (= a-cached 0)
          (= a-new-owner 2)
          (= uncached 0)
          (= (tc_i64_i64_map.len (& data.kinds)) 1)
          (< (tc_i64_i64_map.capacity (& data.kinds)) (ci.intern-capacity)))))))

(cfg
  test
  (test
    tc-thread-name-kind-job-owned
    (if (tc-thread-name-kind-job-owned-smoke?)
      unit
      (io.panic "typecheck: job-owned thread-name kind smoke failed"))))

(define (tc-module-index-test-decls
  [module-id : i64]
  [target : i64]
  [alias : i64]
  [padding : i64]
  [wrapped? : bool]) : ast.AstDeclList
  (let
    [decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [import : ast.AstDecl
      (Import
        (ast.AstDeclMeta (box (Runtime 0)))
        (Spec
          (Module)
          "index-test"
          (Some target)
          (Some alias)
          (box (ast.ast-source-span 1 1 1 2))))]
    (ast.ast-decl-list-push (&mut decls) (Module module-id))
    (for [i (iterator.range 0 padding)]
      (ast.ast-decl-list-push (&mut decls) (IncludeStr i "row")))
    (ast.ast-decl-list-push
      (&mut decls)
      (if wrapped?
        (Unsafe (box import))
        import))
    decls))

(define (tc-module-index-test-data [state : tc_core.TcMacroState]) : tc_core.TcModuleDeclIndexStateData
  (tc_core.tc-state-cell-read
    (tc_core.tc-module-decl-index-state-address state)
    tc_core.TcModuleDeclIndexStateData))

(define (tc-module-index-test-alias?
  [state : tc_core.TcMacroState]
  [decls : (& decls ast.AstDeclList)]
  [module-id : i64]
  [alias : i64]
  [expected : i64]) : bool
  (match (tc_core.macro-import-alias-target-ids
    state
    decls
    module-id
    alias
    cbi.compiler-builtin-id-fix-empty)
    [(Some target) (= target expected)]
    [(No) (< expected 0)]))

(define (tc-module-index-state-isolation-self-test) : bool
  (let
    [owner-a : i64 (arena.tl_arena_make_small)]
    [owner-b : i64 (arena.tl_arena_make_small)]
    [job-a : tc_core.TcJobState
      (in-arena
        (unsafe
          (arena.from-raw-handle owner-a))
        (tc_core.tc-job-state-new))]
    [job-b : tc_core.TcJobState
      (in-arena
        (unsafe
          (arena.from-raw-handle owner-b))
        (tc_core.tc-job-state-new))]
    [state-a : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job-a)]
    [state-b : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job-b)]
    [intern-a : ci.InternCompatState (ci.intern-compat-state-new)]
    [intern-b : ci.InternCompatState (ci.intern-compat-state-new)]
    [module-a : i64 (ci.intern-compat-state-intern (&mut intern-a) "module-a")]
    [module-b : i64 (ci.intern-compat-state-intern (&mut intern-b) "module-b")]
    [target-a : i64 (ci.intern-compat-state-intern (&mut intern-a) "target-a")]
    [target-b : i64 (ci.intern-compat-state-intern (&mut intern-b) "target-b")]
    [alias-a : i64 (ci.intern-compat-state-intern (&mut intern-a) "alias-a")]
    [alias-b : i64 (ci.intern-compat-state-intern (&mut intern-b) "alias-b")]
    [other-a : i64 (ci.intern-compat-state-intern (&mut intern-a) "other-a")]
    [decls-a : ast.AstDeclList
      (tc-module-index-test-decls module-a target-a alias-a 2 false)]
    [decls-b : ast.AstDeclList
      (tc-module-index-test-decls module-b target-b alias-b 5 true)]
    [ambient-table : i64 (ci.intern-active-table-id)]
    [ambient-generation : i64 (ci.intern-generation)]
    [ambient-arena : i64 (arena.tl_arena_current)]
    [scratch : i64 (arena.tl_arena_make_small)]
    (tc_core.tc-macro-state-bind-source-names!
      state-a
      (ci.intern-source-name-session-handle-from-state intern-a))
    (tc_core.tc-macro-state-bind-source-names!
      state-b
      (ci.intern-source-name-session-handle-from-state intern-b))
    (tc_core.tc-module-decl-index-reset! state-a)
    (tc_core.tc-module-decl-index-release! state-a)
    (unless
      (and
        (= module-a module-b)
        (= target-a target-b)
        (= alias-a alias-b)
        (= (tc_core.tc-module-decl-index-arena-for-state state-a) 0)
        (=
          (tc_core.tc-macro-state-slot-address
            state-a
            tc_core.tc-macro-state-slot-module-decl-index)
          0))
      (io.panic
        "typecheck: module index idle job allocated or collision missing"))
    (in-arena
      (unsafe
        (arena.from-raw-handle scratch))
      (tc_core.tc-module-decl-index-ensure! state-a (& decls-a)))
    (unsafe
      (arena.tl_arena_destroy scratch))
    (unless
      (and
        (= (arena.tl_arena_current) ambient-arena)
        (tc-module-index-test-alias?
          state-a
          (& decls-a)
          module-a
          alias-a
          target-a)
        (tc-module-index-test-alias?
          state-b
          (& decls-b)
          module-b
          alias-b
          target-b)
        (tc-module-index-test-alias? state-a (& decls-a) module-a -99 -1))
      (io.panic "typecheck: module index alias or scratch lifetime mismatch"))
    (let
      [a : tc_core.TcModuleDeclIndexStateData
        (tc-module-index-test-data state-a)]
      [b : tc_core.TcModuleDeclIndexStateData
        (tc-module-index-test-data state-b)]
      [arena-a : i64 a.arena]
      [arena-b : i64 b.arena]
      [generation-a : i64 a.generation]
      (unless
        (and
          (!= arena-a arena-b)
          (= (array-ref a.ends 0) 3)
          (= (array-ref b.ends 0) 6)
          (= (array-ref a.import-positions 0) 3)
          (= (array-ref b.import-positions 0) 6)
          (= a.intern-table-id (ci.intern-compat-state-table-id intern-a))
          (= b.intern-table-id (ci.intern-compat-state-table-id intern-b)))
        (io.panic "typecheck: module index independent payload or owner stamp"))
      ;; A non-shape rewrite revalidates without rebuilding its payload.
      (set! (array-ref decls-a.slots 1) (IncludeStr 100 "replacement"))
      (tc_core.tc-module-decl-index-reset! state-a)
      (tc_core.tc-module-decl-index-ensure! state-a (& decls-a))
      (unless
        (= (tc_core.tc-module-decl-index-arena-for-state state-a) arena-a)
        (io.panic "typecheck: module index rebuilt an unchanged shape"))
      ;; The same list address/length with a changed import must rebuild.
      (set! (array-ref decls-a.slots 3) (IncludeStr 101 "no import"))
      (tc_core.tc-module-decl-index-reset! state-a)
      (tc_core.tc-module-decl-index-ensure! state-a (& decls-a))
      (unless
        (and
          (!= (tc_core.tc-module-decl-index-arena-for-state state-a) arena-a)
          (tc-module-index-test-alias? state-a (& decls-a) module-a alias-a -1)
          (= (array-ref b.positions 5) 6)
          (= (tc_core.tc-module-decl-index-arena-for-state state-b) arena-b))
        (io.panic "typecheck: module index stale import or peer rebuild"))
      (let
        [grown : ast.AstDeclList
          (tc-module-index-test-decls module-a target-a alias-a 4096 true)]
        [window : ast.AstDeclList
          (match (ast.ast-decl-list-step (& grown))
            [(Cons _ tail) tail]
            [(Nil) (ast.ast-decl-list-new)])]
        [empty : ast.AstDeclList (ast.ast-decl-list-new)]
        (tc_core.tc-module-decl-index-ensure! state-a (& grown))
        (unless
          (=
            (array-ref (tc-module-index-test-data state-a).positions 4096)
            4097)
          (io.panic "typecheck: module index lost grown payload pages"))
        (unless
          (and
            (tc-module-index-test-alias?
              state-a
              (& window)
              cbi.compiler-builtin-id-fix-empty
              alias-a
              target-a)
            (tc-module-index-test-alias? state-a (& window) module-a alias-a -1)
            (tc-module-index-test-alias? state-a (& empty) module-a alias-a -1))
          (io.panic "typecheck: module index offset or empty boundary"))
        (tc_core.tc-module-decl-index-ensure! state-a (& grown))
        (set! (array-ref grown.slots 0) (Module other-a))
        (tc_core.tc-module-decl-index-reset! state-a)
        (unless
          (and
            (tc-module-index-test-alias?
              state-a
              (& grown)
              other-a
              alias-a
              target-a)
            (tc-module-index-test-alias? state-a (& grown) module-a alias-a -1))
          (io.panic "typecheck: module index same-length module rewrite"))
        ;; The ambient interner stays installed while A's owner is reset.
        (ci.intern-compat-state-reset! (&mut intern-a))
        (tc_core.tc-macro-state-bind-source-names!
          state-a
          (ci.intern-source-name-session-handle-from-state intern-a))
        (tc_core.tc-module-decl-index-ensure! state-a (& grown))
        (let
          [reset : tc_core.TcModuleDeclIndexStateData
            (tc-module-index-test-data state-a)]
          (unless
            (and
              (!= reset.generation generation-a)
              (=
                reset.generation
                (tc_core.tc-macro-state-source-name-reset-generation state-a))
              (=
                reset.intern-table-id
                (ci.intern-compat-state-table-id intern-a))
              (= (ci.intern-active-table-id) ambient-table)
              (= (ci.intern-generation) ambient-generation))
            (io.panic
              "typecheck: module index used the installed interner stamp"))))
      (in-arena
        (unsafe
          (arena.from-raw-handle owner-b))
        (tc_core.tc-job-state-retire-owned-storage! job-a)
        (tc_core.tc-module-decl-index-release! state-a))
      (let
        [retired : tc_core.TcModuleDeclIndexStateData
          (tc-module-index-test-data state-a)]
        (unless
          (and
            (not retired.ready)
            (= retired.arena 0)
            (= (array-length retired.positions) 0)
            (= (array-length retired.import-positions) 0)
            (= (array-length retired.seq) 0))
          (io.panic "typecheck: module index retained retired payload views")))
      (unsafe
        (arena.tl_arena_destroy owner-a))
      (unless
        (and
          (= (arena.tl_arena_current) ambient-arena)
          (= (array-ref b.positions 5) 6)
          (= (tc_core.tc-module-decl-index-arena-for-state state-b) arena-b)
          (tc-module-index-test-alias?
            state-b
            (& decls-b)
            module-b
            alias-b
            target-b))
        (io.panic "typecheck: retiring module index A changed B"))
      (tc_core.tc-job-state-retire-owned-storage! job-b)
      (unsafe
        (arena.tl_arena_destroy owner-b))
      true)))

(cfg
  test
  (test
    tc-module-index-job-owned
    (unless
      (tc-module-index-state-isolation-self-test)
      (io.panic "typecheck: module index job ownership failed"))))

(define (tc-nominal-clone-state-isolation-self-test) : bool
  (let
    [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [nominal-a : tc_core.TcNominalCacheState
      (tc_core.tc-job-state-nominal-cache job-a)]
    [nominal-b : tc_core.TcNominalCacheState
      (tc_core.tc-job-state-nominal-cache job-b)]
    [owner-handle : i64 73]
    [owner-slot : i64 (tc_core.tc-nominal-owner-cache-slot owner-handle)]
    ;; The same numeric lookup key and symbol handle deliberately carry
    ;; different answers in the two jobs.
    (tc_core.tc-resolve-type-name-cache-store! nominal-a 41 true 101)
    (tc_core.tc-resolve-type-name-cache-store! nominal-b 41 false 0)
    (tc_core.tc-nominal-owner-cache-store-if-safe!
      nominal-a
      owner-handle
      "owner-a")
    (tc_core.tc-nominal-owner-cache-store-if-safe!
      nominal-b
      owner-handle
      "owner-b")
    (tc_core.tc-nominal-owner-cache-reset-for-job! job-a)
    (let
      [nominal-a-after : tc_core.TcNominalCacheStateData
        (tc_core.tc-nominal-cache-state-data nominal-a)]
      [nominal-b-after : tc_core.TcNominalCacheStateData
        (tc_core.tc-nominal-cache-state-data nominal-b)]
      (and
        (match (tc_core.tc-resolve-type-name-cache-lookup nominal-a 41)
          [(Miss) true]
          [_ false])
        (match (tc_core.tc-resolve-type-name-cache-lookup nominal-b 41)
          [(Missing) true]
          [_ false])
        (= (array-ref nominal-a-after.owner-handles owner-slot) -1)
        (string.eq (& (array-ref nominal-a-after.owner-names owner-slot)) "")
        (= (array-ref nominal-b-after.owner-handles owner-slot) owner-handle)
        (string.eq
          (& (array-ref nominal-b-after.owner-names owner-slot))
          "owner-b")))))

(cfg
  test
  (test
    tc-nominal-clone-job-owned-reset-isolation
    (if (tc-nominal-clone-state-isolation-self-test)
      unit
      (io.panic "typecheck: job-owned nominal/clone state isolation failed"))))

;; --------------------------------------------------------------------------
;; Inferred-type hint collection (used by the LSP for inlay hints).
;;
;; Disabled by default so normal and bootstrap compiles are byte-for-byte
;; unaffected. When enabled, the typechecker records the rendered inferred type
;; and 1-based source position of each un-annotated `let` binding value. A ring
;; buffer keeps the most recent records, so the entry document (whose decls are
;; checked last) is always retained even when imported modules are re-checked.
;; Records are not file-attributed; the LSP filters them against the open
;; document's text before turning them into hints.
;; Each TcJobState owns one collector: fixed arrays are lazy and live in the
;; state creation arena, while copied rendered strings live in a disposable
;; per-generation arena. The stdio LSP is serialized, but independent jobs can
;; interleave without resetting one another's records.
;; --------------------------------------------------------------------------
(define (tc-inlay-hint-state-enabled? [state : tc_core.TcInlayHintState]) : bool
  (__tl-project-field (tc_core.tc-inlay-hint-state-data state) enabled))

;; Serial/test adapters retain the historical no-state surface.
(define (tc-inlay-hints-enable!) : unit
  (tc_core.tc-inlay-hints-enable-for-state!
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))))

(define (tc-inlay-hints-disable!) : unit
  (tc_core.tc-inlay-hints-disable-for-state!
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))))

(define (tc-inlay-hints-size) : i64
  (tc_core.tc-inlay-hints-size-for-state
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))))

(define (tc-inlay-hint-line-at [i : i64]) : i64
  (tc_core.tc-inlay-hint-line-at-for-state
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))
    i))

(define (tc-inlay-hint-col-at [i : i64]) : i64
  (tc_core.tc-inlay-hint-col-at-for-state
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))
    i))

(define (tc-inlay-hint-type-at [i : i64]) : String
  (tc_core.tc-inlay-hint-type-at-for-state
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))
    i))

(define (tc-inlay-hint-record! [line : i64] [col : i64] [ty : String]) : unit
  (tc_core.tc-inlay-hint-record-for-state!
    (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))
    line
    col
    ty))

(define (tc-spmd-traversal-state-isolation-self-test) : bool
  (let
    [caller : arena.Arena (arena.current)]
    [owner-a : arena.Arena (arena.make)]
    [owner-b : arena.Arena (arena.make)]
    [job-a-address : i64
      (in-arena owner-a (__tl-project-field (tc_core.tc-job-state-new) address))]
    [job-b-address : i64
      (in-arena owner-b (__tl-project-field (tc_core.tc-job-state-new) address))]
    [job-a : tc_core.TcJobState (tc_core.TcJobState job-a-address)]
    [job-b : tc_core.TcJobState (tc_core.TcJobState job-b-address)]
    [state-a : tc_core.TcSpmdTraversalState
      (tc_core.tc-job-state-spmd-traversal job-a)]
    [state-b : tc_core.TcSpmdTraversalState
      (tc_core.tc-job-state-spmd-traversal job-b)]
    [scratch : arena.Arena (arena.make)]
    [saved-a : tc_core.TcNameIdList Nil]
    [owned-dense? : bool false]
    [interleaved? : bool false]
    [reset-isolated? : bool false]
    [reuse-isolated? : bool false]
    [survives-other-owner-destroy? : bool false]
    (unsafe
      (arena.set! scratch))
    (tc_core.tc-spmd-inline-helper-stack-push-for-state! state-a 101)
    (tc_core.tc-spmd-inline-helper-stack-push-for-state! state-a 102)
    (set! saved-a (tc_core.tc-spmd-inline-helper-stack-for-state state-a))
    (tc_core.tc-spmd-inline-helper-stack-push-for-state! state-a 103)
    (tc_core.tc-spmd-inline-helper-stack-push-for-state! state-b 201)
    (tc_core.tc-spmd-inline-helper-stack-push-for-state! state-b 202)
    (set!
      owned-dense?
      (match (tc_core.tc-spmd-inline-helper-stack-for-state state-a)
        [(Dense address _ 3)
          (=
            (__tl-project-field
              (tc_core.tc-name-id-list-store-read address)
              owner-arena)
            (arena.raw-handle owner-a))]
        [_ false]))
    (unsafe
      (arena.set! caller))
    (unsafe
      (arena.destroy scratch))
    (set!
      interleaved?
      (and
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-a 101)
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-a 103)
        (not
          (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-a 201))
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 201)
        (not
          (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 101))))
    (tc_core.tc-spmd-inline-helper-stack-restore-for-state! state-a saved-a)
    (tc_core.tc-job-state-reset-file-state! job-a)
    (set!
      reset-isolated?
      (and
        (tc_core.tc-name-id-list-empty?
          (tc_core.tc-spmd-inline-helper-stack-for-state state-a))
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 201)
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 202)))
    (tc_core.tc-spmd-inline-helper-stack-push-for-state! state-a 104)
    (set!
      reuse-isolated?
      (and
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-a 104)
        (not
          (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-a 101))
        (not
          (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 104))))
    (unsafe
      (arena.destroy owner-a))
    (set!
      survives-other-owner-destroy?
      (and
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 201)
        (tc_core.tc-spmd-inline-helper-stack-contains-for-state? state-b 202)))
    (tc_core.tc-spmd-inline-helper-stack-reset-for-job! job-b)
    (let
      [b-reset? : bool
        (tc_core.tc-name-id-list-empty?
          (tc_core.tc-spmd-inline-helper-stack-for-state state-b))]
      (unsafe
        (arena.destroy owner-b))
      (and
        owned-dense?
        interleaved?
        reset-isolated?
        reuse-isolated?
        survives-other-owner-destroy?
        b-reset?))))

(test
  spmd-helper-stack-parent-snapshots
  (let
    [state : tc_core.TcSpmdTraversalState (tc_core.tc-spmd-traversal-state-new)]
    [parents : (__tl_dyn-array tc_core.TcNameIdList)
      (__tl_make-array tc_core.TcNameIdList 17)]
    [depth : i64 17]
    (for [index (iterator.range 0 depth)]
      (set!
        (array-ref parents index)
        (tc_core.tc-spmd-inline-helper-stack-push-for-state!
          state
          (+ 100 index)))
      (test.assert-i64-eq
        (tc_core.tc-name-id-list-len (array-ref parents index))
        index
        "push returns the unmodified parent at every representation boundary"))
    (while (> depth 0)
      (-= depth 1)
      (tc_core.tc-spmd-inline-helper-stack-restore-for-state!
        state
        (array-ref parents depth))
      (test.assert-i64-eq
        (tc_core.tc-name-id-list-len
          (tc_core.tc-spmd-inline-helper-stack-for-state state))
        depth
        "later growth leaves every saved parent intact")
      (test.assert-true
        (not
          (tc_core.tc-spmd-inline-helper-stack-contains-for-state?
            state
            (+ 100 depth)))
        "a completed sibling is no longer active")
      (when
        (> depth 0)
        (test.assert-true
          (tc_core.tc-spmd-inline-helper-stack-contains-for-state?
            state
            (+ 99 depth))
          "the caller remains active while its child returns")))))

(cfg
  test
  (test
    spmd-traversal-state-isolation
    (if (tc-spmd-traversal-state-isolation-self-test)
      unit
      (io.panic "typecheck: job-owned SPMD traversal isolation failed"))))

(test
  tc-cleanup-owner-result-walk-pool-isolation
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [owner-id : i64 (ci.intern "cleanup-owner/pool-a")]
    [decoy-id : i64 (ci.intern "cleanup-owner/pool-b-decoy")]
    [leaf-a : i64 (ast.ast-node-pool-context-expr-push pools-a (Var owner-id))]
    [leaf-b : i64 (ast.ast-node-pool-context-expr-push pools-b (Var decoy-id))]
    [root-id : i64
      (ast.ast-expr-source-view-with-pools
        pools-a
        leaf-a
        (ast.ast-source-span 1 1 1 2))]
    [root : ast.AstExpr (ast.ast-node-pool-context-expr-get pools-a root-id)]
    [ctx-a : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-a)]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc-bind-cleanup-owner (tc_core.tc-empty-env) owner-id)
        owner-id
        (String))]
    [owners : tc_core.TcNameIdList
      (tc_core.tc-name-id-list-add tc_core.TcNameIdList.Nil owner-id)]
    [_install-decoy : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [owner-found? : bool
      (tc_core.tc-expr-result-uses-active-cleanup-owner?
        ctx-a
        env
        (ast.ast-expr-clone-node (& root)))]
    [decoy-differs? : bool
      (not
        (tc_core.tc-expr-result-uses-cleanup-owner?
          (ast.ast-node-pool-context-expr-segment-bases (& pools-b))
          root
          owners
          Nil))]
    [decoy-still-installed? : bool
      (ast.ast-node-pool-context-expr-installed? pools-b)]
    [ok? : bool
      (and
        (= leaf-a leaf-b)
        owner-found?
        decoy-differs?
        decoy-still-installed?
        ;; The leaf and its source view; the walks push nothing.
        (= (ast.ast-node-pool-context-expr-len pools-a) 2)
        (= (ast.ast-node-pool-context-expr-len pools-b) 1))]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if ok?
      unit
      (io.panic "typecheck: cleanup-owner result walk pool isolation failed"))))

(define (tc-inline-layout-field-offset
  [layout : (& tc_core.TcInlineAggregateLayout)]
  [name : String]) : i64
  ;; Structs share one field layout under the inline default and `(:repr c)`;
  ;; an enum has no named fields.
  (match layout
    [(Struct _ _ fields) (tc-inline-field-list-offset fields name)]
    [(Enum _ _ _) -1]))

;; The offset of the field named `name`, or -1.
(define (tc-inline-field-list-offset
  [fields : (& tc_core.TcInlineFieldLayoutList)]
  [name : String]) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (< index (tc_core.tc-inline-field-layout-list-count fields))
      (match (tc_core.tc-inline-field-layout-list-ref fields index)
        [(Field field-name _ offset)
          (when
            (string.eq (tc_core.tc-env-key-name-text field-name) name)
            (set! found offset)
            (set! index (tc_core.tc-inline-field-layout-list-count fields)))])
      (+= index 1))
    found))

(define (tc-inline-variant-layout-size
  [variant : (& tc_core.TcInlineVariantLayout)]) : i64
  (match variant
    [(Variant _ size _ _) size]))

(define (tc-inline-variant-layout-list-size-exact-id
  [variants : (& tc_core.TcInlineVariantLayoutList)]
  [name-id : i64]) : i64
  (tc-inline-variant-layout-list-size-exact-id-at variants name-id))

(define (tc-inline-variant-layout-list-size-exact-id-at
  [variants : (& tc_core.TcInlineVariantLayoutList)]
  [name-id : i64]) : i64
  (for [index
    (iterator.range 0 (tc_core.tc-inline-variant-layout-list-count variants))]
    (let
      [variant : tc_core.TcInlineVariantLayout
        (tc_core.tc-inline-variant-layout-list-ref variants index)]
      [size : i64 (tc-inline-variant-layout-size (& variant))]
      (when
        (= (tc_core.tc-inline-variant-layout-name-id variant) name-id)
        (return size))))
  -1)

(define (tc-inline-variant-layout-list-size-fallback-id
  [variants : (& tc_core.TcInlineVariantLayoutList)]
  [name-id : i64]) : i64
  (tc-inline-variant-layout-list-size-fallback-id-at variants name-id))

(define (tc-inline-variant-layout-list-size-fallback-id-at
  [variants : (& tc_core.TcInlineVariantLayoutList)]
  [name-id : i64]) : i64
  (for [index
    (iterator.range 0 (tc_core.tc-inline-variant-layout-list-count variants))]
    (let
      [variant : tc_core.TcInlineVariantLayout
        (tc_core.tc-inline-variant-layout-list-ref variants index)]
      [size : i64 (tc-inline-variant-layout-size (& variant))]
      (when
        (tc_core.tc-inline-variant-layout-name-matches-id?
          (tc_core.tc-inline-variant-layout-name-id variant)
          name-id)
        (return size))))
  -1)

(define (tc-inline-aggregate-layout-variant-size-id
  [layout : (& layout tc_core.TcInlineAggregateLayout)]
  [name-id : i64]) : i64
  (match layout
    [(Struct _ _ _) -1]
    [(Enum _ _ variants)
      (let
        [exact : i64
          (tc-inline-variant-layout-list-size-exact-id variants name-id)]
        (if (>= exact 0)
          exact
          (tc-inline-variant-layout-list-size-fallback-id variants name-id)))]))

;; Serial/test compatibility adapter. Production batch prewarming supplies the
;; CompilerDriverState-owned job explicitly.
(define (tc-agg-size-cache-storage-ensure!) : unit
  (tc_core.tc-agg-size-cache-storage-ensure-for-job!
    (tc_core.tc-serial-job-state)))

(define (tc-agg-align-cache-storage-ensure!) : unit
  (tc_core.tc-agg-align-cache-storage-ensure-for-job!
    (tc_core.tc-serial-job-state)))

(define (tc-agg-regwords-cache-storage-ensure!) : unit
  (tc_core.tc-agg-regwords-cache-storage-ensure-for-job!
    (tc_core.tc-serial-job-state)))

;; The demand-driven CTFE base env: when metadata is demanded, the first
;; request builds once into the pool context's base arena, caches the env in
;; the macro-walk state, and every later request reuses it instead of walking
;; the program again. When no metadata is demanded the gate hands back an empty
;; env and leaves the cache untouched.
(define (tc-ctfe-env-demand-cache-smoke?) : bool
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [ctx : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools)]
    [state : tc_core.TcMacroState (tc_core.tc-context-macro-state ctx)]
    [base-arena : i64 (ast.ast-node-pool-context-base-arena pools)]
    ;; Metadata demanded: exactly one build into the base arena, then reuse.
    (tc_core.compiler-typecheck-ctfe-env-cache-clear! state)
    (tc-macro-walk-set! state ctfe-needs-metadata true)
    (let
      [first-env : ctfe_support.CtfeEnv (tc_core.tc-ctfe-env ctx)]
      [built-ready? : bool
        (tc-macro-walk-field state macro-expand-ctfe-env-ready)]
      [built-has-metadata? : bool
        (tc-macro-walk-field state macro-expand-ctfe-env-has-metadata)]
      [built-owner : i64
        (tc-macro-walk-field state macro-expand-ctfe-env-owner-arena)]
      [second-env : ctfe_support.CtfeEnv (tc_core.tc-ctfe-env ctx)]
      [first-layouts : ctfe_support.CtfeLayoutInfoList
        (ctfe_support.ctfe-env-layouts (& first-env))]
      [second-layouts : ctfe_support.CtfeLayoutInfoList
        (ctfe_support.ctfe-env-layouts (& second-env))]
      [first-reflections : ctfe_support.CtfeReflectInfoList
        (ctfe_support.ctfe-env-reflections (& first-env))]
      [second-reflections : ctfe_support.CtfeReflectInfoList
        (ctfe_support.ctfe-env-reflections (& second-env))]
      ;; No metadata demanded: empty env, cache stays unset.
      [_cleared : unit (tc_core.compiler-typecheck-ctfe-env-cache-clear! state)]
      [_gate-off : unit (tc-macro-walk-set! state ctfe-needs-metadata false)]
      [empty-env : ctfe_support.CtfeEnv (tc_core.tc-ctfe-env ctx)]
      [empty-reflections : ctfe_support.CtfeReflectInfoList
        (ctfe_support.ctfe-env-reflections (& empty-env))]
      [empty-layouts : ctfe_support.CtfeLayoutInfoList
        (ctfe_support.ctfe-env-layouts (& empty-env))]
      [empty-ready? : bool
        (tc-macro-walk-field state macro-expand-ctfe-env-ready)]
      [empty-has-metadata? : bool
        (tc-macro-walk-field state macro-expand-ctfe-env-has-metadata)]
      ;; Restore the fresh-state defaults for later tests sharing this walk
      ;; state: cache cleared and the conservative metadata demand back on.
      [_restore : unit
        (begin
          (tc_core.compiler-typecheck-ctfe-env-cache-clear! state)
          (tc-macro-walk-set! state ctfe-needs-metadata true))]
      (and
        built-ready?
        built-has-metadata?
        (= built-owner base-arena)
        (= first-layouts.len second-layouts.len)
        (= first-reflections.len second-reflections.len)
        (= second-layouts.len empty-layouts.len)
        (= second-reflections.len empty-reflections.len)
        (not empty-ready?)
        (not empty-has-metadata?)))))

(test
  tc-ctfe-env-demand-cache
  (if (tc-ctfe-env-demand-cache-smoke?)
    unit
    (io.panic "typecheck: CTFE env demand cache smoke failed")))

(cfg
  test
  (define (tc-comptime-sequence-field-pair-ok?
    [owner : String]
    [elem-ty : ast.AstType]) : bool
    (and
      (match (tc_core.tc-comptime-sequence-field-type
        (string.copy (& owner))
        (deref (& elem-ty))
        cbi.compiler-builtin-id-fix-items)
        [(Ok (DynArray _)) true]
        [_ false])
      (match (tc_core.tc-comptime-sequence-field-type
        owner
        elem-ty
        cbi.compiler-builtin-id-fix-len)
        [(Ok (I64)) true]
        [_ false]))))

(cfg
  test
  (define (tc-comptime-structural-field-ids-ok?) : bool
    (cbi.compiler-builtin-initialize-for-parse!)
    (let
      [generated-items : i64 (ci.intern-generated-canonical-name "items")]
      (and
        (tc-comptime-sequence-field-pair-ok? "ExprList" (Expr))
        (tc-comptime-sequence-field-pair-ok?
          "ExprClauseList"
          (tc_core.tc-macro-expr-clause-type))
        (tc-comptime-sequence-field-pair-ok?
          "ExprBindingClauseList"
          (tc_core.tc-macro-expr-binding-clause-type))
        (tc-comptime-sequence-field-pair-ok?
          "PatternList"
          (tc_core.tc-macro-pattern-type))
        (tc-comptime-sequence-field-pair-ok?
          "MatchArmList"
          (tc_core.tc-macro-match-arm-type))
        (match (tc_core.tc-comptime-expr-clause-field-type
          cbi.compiler-builtin-id-fix-first)
          [(Ok (Expr)) true]
          [_ false])
        (match (tc_core.tc-comptime-expr-clause-field-type
          cbi.compiler-builtin-id-fix-second)
          [(Ok (Expr)) true]
          [_ false])
        (match (tc_core.tc-comptime-expr-binding-clause-field-type
          cbi.compiler-builtin-id-fix-name)
          [(Ok (String)) true]
          [_ false])
        (match (tc_core.tc-comptime-expr-binding-clause-field-type
          cbi.compiler-builtin-id-fix-has_type)
          [(Ok (Bool)) true]
          [_ false])
        (match (tc_core.tc-comptime-expr-binding-clause-field-type
          cbi.compiler-builtin-id-fix-ty)
          [(Ok (Expr)) true]
          [_ false])
        (match (tc_core.tc-comptime-expr-binding-clause-field-type
          cbi.compiler-builtin-id-fix-init)
          [(Ok (Expr)) true]
          [_ false])
        (match (tc_core.tc-comptime-match-arm-field-type
          cbi.compiler-builtin-id-fix-pattern)
          [(Ok _) true]
          [_ false])
        (match (tc_core.tc-comptime-match-arm-field-type
          cbi.compiler-builtin-id-fix-body)
          [(Ok (Expr)) true]
          [_ false])
        (match (tc_core.tc-comptime-sequence-field-type
          "ExprList"
          (Expr)
          generated-items)
          [(Err message)
            (string.eq
              message
              (cdiag.compiler-diagnostic-typecheck-tagged
                (UnknownStructField)
                "typecheck: unknown struct field ExprList.items"))]
          [_ false])))))

(cfg
  test
  (test
    tc-comptime-structural-field-ids
    (if (tc-comptime-structural-field-ids-ok?)
      unit
      (io.panic "typecheck: comptime structural field ID test failed"))))

(test
  tc-quasiquote-template-explicit-pool-isolation
  (let
    [prev : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [quoted-value-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Var 101))]
    [quote-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Quote quoted-value-a))]
    [unquote-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Unquote quote-a))]
    [return-value-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Var 202))]
    [return-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Return return-value-a))]
    [template-items : ast.AstExprList (ast.ast-expr-list-new)]
    [_item-unquote : unit
      (ast.ast-expr-list-push (&mut template-items) unquote-a)]
    [_item-return : unit
      (ast.ast-expr-list-push (&mut template-items) return-a)]
    [quoted-value-b : i64
      (ast.ast-node-pool-context-expr-push pools-b (Var 901))]
    [quote-b : i64 (ast.ast-node-pool-context-expr-push pools-b (Var 902))]
    [unquote-b : i64
      (ast.ast-node-pool-context-expr-push pools-b (Unquote quote-b))]
    [return-value-b : i64
      (ast.ast-node-pool-context-expr-push pools-b (Var 903))]
    [return-b : i64
      (ast.ast-node-pool-context-expr-push pools-b (Return return-value-b))]
    [job-state : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [ctx : tc_core.TcContext
      (tc_core.tc-context-new-with-source-names-and-job-state
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-a
        (ci.intern-source-name-session-capture-active-handle)
        job-state)]
    [env : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job-state)]
    [_install-decoy : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [result : tc_core.ResultTcUnit
      (tc_core.tc-quasiquote-template-ok ctx env (Begin template-items))]
    [decoy-still-installed? : bool
      (and
        (=
          (ast.ast-node-pool-active-expr-segment-bases)
          (ast.ast-node-pool-context-expr-segment-bases pools-b))
        (match (ast.ast-node-pool-context-expr-get pools-b quote-b)
          [(Var name-id) (= name-id 902)]
          [_ false]))]
    [ok? : bool
      (and
        (= quoted-value-a quoted-value-b)
        (= quote-a quote-b)
        (= unquote-a unquote-b)
        (= return-value-a return-value-b)
        (= return-a return-b)
        (match result
          [(Ok) true]
          [(Err _) false])
        decoy-still-installed?
        (= (ast.ast-node-pool-context-expr-len pools-a) 5)
        (= (ast.ast-node-pool-context-expr-len pools-b) 5))]
    (unsafe
      (ast.ast-node-pool-context-install! prev))
    (if ok?
      unit
      (io.panic "typecheck: quasiquote template pool isolation failed"))))

(define (tc-dependency-tlci-route-counter-value-for-job
  [state : tc_core.TcJobState]
  [counter : i64]) : i64
  (tc_core.tc-dependency-tlci-route-counter-value
    (tc_core.tc-job-state-macro-state state)
    counter))

(cfg
  test
  (test
    compiler-typecheck-dependency-tlci-route-job-isolation
    (let
      [left : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [right : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [left-macro : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state left)]
      [right-macro : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state right)]
      (tc_core.macro-dependency-catalog-slot-cache-store! left-macro 5 11)
      (tc_core.macro-dependency-catalog-slot-cache-store! right-macro 5 22)
      (tc_core.tc-dependency-tlci-route-counter-add!
        left-macro
        tc_core.tc-dependency-tlci-native-dispatches
        2)
      (tc_core.tc-dependency-tlci-route-counter-add!
        right-macro
        tc_core.tc-dependency-tlci-native-dispatches
        7)
      (tc_core.tc-dependency-tlci-route-counter-add!
        left-macro
        tc_core.tc-dependency-tlci-parameter-name-lookups
        3)
      (tc_core.macro-dependency-catalog-slot-cache-reset! right-macro)
      (tc_core.tc-dependency-tlci-route-counters-reset! right-macro)
      (test.assert-i64-eq
        (tc_core.macro-dependency-catalog-slot-cache-value-or left-macro 5 -2)
        11
        "right reset preserves left provenance catalog slot")
      (test.assert-i64-eq
        (tc_core.macro-dependency-catalog-slot-cache-value-or right-macro 5 -2)
        -2
        "provenance catalog slot reset is job-local")
      (test.assert-i64-eq
        (tc-dependency-tlci-route-counter-value-for-job
          left
          tc_core.tc-dependency-tlci-native-dispatches)
        2
        "right reset preserves left dependency dispatches")
      (test.assert-i64-eq
        (tc-dependency-tlci-route-counter-value-for-job
          left
          tc_core.tc-dependency-tlci-parameter-name-lookups)
        3
        "interleaved dependency route fields share no storage")
      (test.assert-i64-eq
        (tc-dependency-tlci-route-counter-value-for-job
          right
          tc_core.tc-dependency-tlci-native-dispatches)
        0
        "right dependency route reset is job-local"))))

(cfg
  test
  (test
    macro-decl-generation-global-batch-two
    (let
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job)]
      [first : i64 (tc_core.macro-decl-generation-enter! state)]
      [empty-mark : i64 (tc-macro-walk-field state macro-decl-generation-mark)]
      [enclosing : i64 (arena.tl_arena_current)]
      [_batch-one-garbage : unit
        (begin
          (unsafe
            (arena.tl_arena_set first))
          (__tl_make-array i64 512)
          (unsafe
            (arena.tl_arena_set enclosing)))]
      [batch-one-mark : i64 (tc_core.macro-generation-base-mark first)]
      [second : i64 (tc_core.macro-decl-generation-enter! state)]
      [third : i64 (tc_core.macro-decl-generation-enter! state)]
      [third-batch-used : i64
        (tc-macro-walk-field state macro-decl-generation-batch-used)]
      [rewound-mark : i64 (tc_core.macro-generation-base-mark third)]
      (tc_core.macro-decl-generations-release! state)
      (test.assert-i64-eq
        (tc-macro-walk-field state macro-decl-generation-batch-size)
        2
        "declaration generations use the global batch-two cadence")
      (test.assert-i64-eq second first "second declaration stays in batch")
      (test.assert-i64-eq
        third-batch-used
        1
        "third declaration starts a new batch without a source-specific first batch")
      ;; The new batch rewinds the same arena instead of mapping another one,
      ;; reclaiming everything the first batch allocated (#7934).
      (test.assert-i64-eq third first "a new batch reuses the arena")
      (test.assert-true
        (> batch-one-mark empty-mark)
        "the first batch allocated in its generation")
      (test.assert-i64-eq
        rewound-mark
        empty-mark
        "the new batch starts from the empty arena"))))

(cfg
  test
  (define (macro-decl-list-slots-address [items : ast.AstDeclList]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data items.slots) : (Ptr u8)))
        : i64))))

(cfg
  test
  (define (macro-decl-path-list-slots-address [items : ast.AstDeclPathList]) : i64
    (unsafe
      (cast
        (ptr->int (ptr-cast (__tl_array-data items.slots) : (Ptr u8)))
        : i64))))

(cfg
  test
  (define (macro-decl-module-eq? [decl : ast.AstDecl] [wanted : i64]) : bool
    (match decl
      [(Module name) (= name wanted)]
      [_ false])))

(cfg
  test
  (define (macro-decl-list-append-headroom-smoke?) : bool
    (let
      [left-id : i64 (ci.intern-generated-name "left")]
      [right-a-id : i64 (ci.intern-generated-name "right-a")]
      [right-b-id : i64 (ci.intern-generated-name "right-b")]
      [alias-id : i64 (ci.intern-generated-name "alias")]
      [prefix-a-id : i64 (ci.intern-generated-name "prefix-a")]
      [prefix-b-id : i64 (ci.intern-generated-name "prefix-b")]
      [left : ast.AstDeclList (ast.ast-decl-list-with-capacity 1)]
      [_left : unit (ast.ast-decl-list-push (&mut left) (Module left-id))]
      [right-base : ast.AstDeclList (ast.ast-decl-list-new)]
      [right-tail : ast.AstDeclList
        (ast.ast-decl-list-prepend-builder (Module right-b-id) right-base)]
      [right : ast.AstDeclList
        (ast.ast-decl-list-prepend-builder (Module right-a-id) right-tail)]
      [right-address : i64
        (macro-decl-list-slots-address (tc_core.tc-global-shared-view right))]
      [reused : ast.AstDeclList
        (tc_core.macro-decl-list-append
          left
          (tc_core.tc-global-shared-view right))]
      [alias-left : ast.AstDeclList
        (begin
          (set! (array-ref right.slots 0) (ast.AstDecl.Module alias-id))
          (ast.AstDeclList
            (tc_core.tc-global-shared-view right.slots)
            0
            1
            false))]
      [copied : ast.AstDeclList
        (tc_core.macro-decl-list-append
          alias-left
          (tc_core.tc-global-shared-view right))]
      [reserved : ast.AstDeclList
        (tc_core.macro-decl-list-with-prefix-reserve right 8)]
      [reserved-address : i64
        (macro-decl-list-slots-address (tc_core.tc-global-shared-view reserved))]
      [prefix-base : ast.AstDeclList (ast.ast-decl-list-new)]
      [prefix-tail : ast.AstDeclList
        (ast.ast-decl-list-prepend-builder (Module prefix-a-id) prefix-base)]
      [prefix-rev : ast.AstDeclList
        (ast.ast-decl-list-prepend-builder (Module prefix-b-id) prefix-tail)]
      [prefixed : ast.AstDeclList
        (macro-decl-list-prefix-rev-current-suffix
          prefix-rev
          (tc_core.tc-global-shared-view reserved))]
      (and
        (=
          (macro-decl-list-slots-address (tc_core.tc-global-shared-view reused))
          right-address)
        (= reused.offset 1)
        (= (ast.ast-decl-list-len (& reused)) 3)
        (macro-decl-module-eq? (ast.ast-decl-list-ref reused 0) left-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref reused 1) right-a-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref reused 2) right-b-id)
        (not
          (=
            (macro-decl-list-slots-address
              (tc_core.tc-global-shared-view copied))
            right-address))
        (macro-decl-module-eq? (ast.ast-decl-list-ref copied 0) alias-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref copied 1) right-a-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref copied 2) right-b-id)
        (= reserved.offset 8)
        (=
          (macro-decl-list-slots-address
            (tc_core.tc-global-shared-view prefixed))
          reserved-address)
        (= prefixed.offset 6)
        (macro-decl-module-eq? (ast.ast-decl-list-ref prefixed 0) prefix-a-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref prefixed 1) prefix-b-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref prefixed 2) right-a-id)
        (macro-decl-module-eq? (ast.ast-decl-list-ref prefixed 3) right-b-id)))))

(cfg
  test
  (define (macro-decl-path-list-append-headroom-smoke?) : bool
    (let
      [left-id : i64 (ci.intern-generated-name "left-path")]
      [right-a-id : i64 (ci.intern-generated-name "right-a-path")]
      [right-b-id : i64 (ci.intern-generated-name "right-b-path")]
      [alias-id : i64 (ci.intern-generated-name "alias-path")]
      [prefix-a-id : i64 (ci.intern-generated-name "prefix-a-path")]
      [prefix-b-id : i64 (ci.intern-generated-name "prefix-b-path")]
      [left : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity 1)]
      [_left : unit
        (ast.ast-decl-path-list-push-with-owner-id (&mut left) "left" left-id)]
      [right-base : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
      [right-tail : ast.AstDeclPathList
        (ast.ast-decl-path-list-prepend-builder-with-owner-id
          "right-b"
          right-b-id
          right-base)]
      [right : ast.AstDeclPathList
        (ast.ast-decl-path-list-prepend-builder-with-owner-id
          "right-a"
          right-a-id
          right-tail)]
      [right-address : i64
        (macro-decl-path-list-slots-address
          (tc_core.tc-global-shared-view right))]
      [reused : ast.AstDeclPathList
        (tc_core.macro-decl-path-list-append
          left
          (tc_core.tc-global-shared-view right))]
      [alias-left : ast.AstDeclPathList
        (begin
          (set! (array-ref right.slots 0) "alias")
          (set! (array-ref right.owner-ids 0) alias-id)
          (ast.AstDeclPathList
            (tc_core.tc-global-shared-view right.slots)
            (tc_core.tc-global-shared-view right.owner-ids)
            0
            1
            false))]
      [copied : ast.AstDeclPathList
        (tc_core.macro-decl-path-list-append
          alias-left
          (tc_core.tc-global-shared-view right))]
      [reserved : ast.AstDeclPathList
        (tc_core.macro-decl-path-list-with-prefix-reserve right 8)]
      [reserved-address : i64
        (macro-decl-path-list-slots-address
          (tc_core.tc-global-shared-view reserved))]
      [prefix-base : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
      [prefix-tail : ast.AstDeclPathList
        (ast.ast-decl-path-list-prepend-builder-with-owner-id
          "prefix-a"
          prefix-a-id
          prefix-base)]
      [prefix-rev : ast.AstDeclPathList
        (ast.ast-decl-path-list-prepend-builder-with-owner-id
          "prefix-b"
          prefix-b-id
          prefix-tail)]
      [prefixed : ast.AstDeclPathList
        (macro-decl-path-list-prefix-rev-current-suffix
          prefix-rev
          (tc_core.tc-global-shared-view reserved))]
      (and
        (=
          (macro-decl-path-list-slots-address
            (tc_core.tc-global-shared-view reused))
          right-address)
        (= reused.offset 1)
        (= (ast.ast-decl-path-list-len (& reused)) 3)
        (string.eq (ast.ast-decl-path-list-get (& reused) 0 "") "left")
        (string.eq (ast.ast-decl-path-list-get (& reused) 1 "") "right-a")
        (string.eq (ast.ast-decl-path-list-get (& reused) 2 "") "right-b")
        (= (ast.ast-decl-path-list-owner-id (& reused) 0 -1) left-id)
        (= (ast.ast-decl-path-list-owner-id (& reused) 1 -1) right-a-id)
        (= (ast.ast-decl-path-list-owner-id (& reused) 2 -1) right-b-id)
        (not
          (=
            (macro-decl-path-list-slots-address
              (tc_core.tc-global-shared-view copied))
            right-address))
        (string.eq (ast.ast-decl-path-list-get (& copied) 0 "") "alias")
        (string.eq (ast.ast-decl-path-list-get (& copied) 1 "") "right-a")
        (string.eq (ast.ast-decl-path-list-get (& copied) 2 "") "right-b")
        (= (ast.ast-decl-path-list-owner-id (& copied) 0 -1) alias-id)
        (= (ast.ast-decl-path-list-owner-id (& copied) 1 -1) right-a-id)
        (= (ast.ast-decl-path-list-owner-id (& copied) 2 -1) right-b-id)
        (= reserved.offset 8)
        (=
          (macro-decl-path-list-slots-address
            (tc_core.tc-global-shared-view prefixed))
          reserved-address)
        (= prefixed.offset 6)
        (string.eq (ast.ast-decl-path-list-get (& prefixed) 0 "") "prefix-a")
        (string.eq (ast.ast-decl-path-list-get (& prefixed) 1 "") "prefix-b")
        (string.eq (ast.ast-decl-path-list-get (& prefixed) 2 "") "right-a")
        (string.eq (ast.ast-decl-path-list-get (& prefixed) 3 "") "right-b")
        (= (ast.ast-decl-path-list-owner-id (& prefixed) 0 -1) prefix-a-id)
        (= (ast.ast-decl-path-list-owner-id (& prefixed) 1 -1) prefix-b-id)
        (= (ast.ast-decl-path-list-owner-id (& prefixed) 2 -1) right-a-id)
        (= (ast.ast-decl-path-list-owner-id (& prefixed) 3 -1) right-b-id)))))

(cfg
  test
  (test
    macro-decl-list-append-headroom
    (if (macro-decl-list-append-headroom-smoke?)
      (if (macro-decl-path-list-append-headroom-smoke?)
        unit
        (io.panic
          "typecheck: macro decl-path-list append headroom smoke failed"))
      (io.panic "typecheck: macro decl-list append headroom smoke failed"))))

(define (macro-decl-list-prefix-rev-current-suffix
  [prefix-rev : ast.AstDeclList]
  [suffix : ast.AstDeclList]) : ast.AstDeclList
  (let
    [prefix-count : i64 (ast.ast-decl-list-len (& prefix-rev))]
    [suffix-offset : i64 suffix.offset]
    (if (<= prefix-count suffix-offset)
      (let
        [cursor : ast.AstDeclList prefix-rev]
        [write-index : i64 (- suffix-offset 1)]
        [done : bool false]
        (while (not done)
          (match (ast.ast-decl-list-step cursor)
            [(Nil) (set! done true)]
            [(Cons decl rest)
              (set! (array-ref suffix.slots write-index) decl)
              (-= write-index 1)
              (set! cursor rest)]))
        (ast.AstDeclList
          suffix.slots
          (- suffix-offset prefix-count)
          (+ prefix-count suffix.len)
          false))
      (tc_core.macro-decl-list-append
        (& (tc_core.macro-decl-list-reverse prefix-rev))
        suffix))))

(define (macro-decl-path-list-prefix-rev-current-suffix
  [prefix-rev : ast.AstDeclPathList]
  [suffix : ast.AstDeclPathList]) : ast.AstDeclPathList
  (let
    [prefix-count : i64 (ast.ast-decl-path-list-len (& prefix-rev))]
    [suffix-offset : i64 suffix.offset]
    (if (<= prefix-count suffix-offset)
      (let
        [cursor : ast.AstDeclPathList prefix-rev]
        [write-index : i64 (- suffix-offset 1)]
        [done : bool false]
        (while (not done)
          (let
            [owner-id : i64
              (ast.ast-decl-path-list-owner-id
                (& cursor)
                0
                cbi.compiler-builtin-id-fix-empty)]
            [provenance-id : i64
              (ast.ast-decl-path-list-provenance-id
                (& cursor)
                0
                cbi.compiler-builtin-id-fix-empty)]
            (match (ast.ast-decl-path-list-step cursor)
              [(Nil) (set! done true)]
              [(Cons path rest)
                (set! (array-ref suffix.slots write-index) path)
                (ast.ast-decl-path-list-set-owner-and-provenance-id-at-physical-index!
                  (owned_view.compiler-owned-shared-view suffix.owner-ids)
                  (array-length suffix.slots)
                  write-index
                  owner-id
                  provenance-id)
                (-= write-index 1)
                (set! cursor rest)])))
        (ast.AstDeclPathList
          suffix.slots
          suffix.owner-ids
          (- suffix-offset prefix-count)
          (+ prefix-count suffix.len)
          false))
      (tc_core.macro-decl-path-list-append
        (tc_core.macro-decl-path-list-reverse prefix-rev)
        suffix))))

(define (macro-segmented-program-decl-at
  [state : tc_core.TcJobState]
  [logical-index : i64]
  [fallback : ast.AstDecl]) : ast.AstDecl
  (let
    [data : tc_core.MacroSegmentedProgramViewData
      (tc_core.macro-segmented-program-view-data
        (tc_core.tc-job-state-macro-program-view-address state))]
    [prefix : ast.AstDeclList data.prefix-rev]
    [prefix-count : i64 (ast.ast-decl-list-len (& prefix))]
    (if (or
      (< logical-index 0)
      (>= logical-index (+ prefix-count data.queue-len)))
      fallback
      (if (< logical-index prefix-count)
        (ast.ast-decl-list-ref prefix (- (- prefix-count 1) logical-index))
        (let
          [remaining : i64 (- logical-index prefix-count)]
          [node-address : i64 data.head]
          [node-index : i64 data.cursor]
          [found : bool false]
          [out : ast.AstDecl fallback]
          (while (and (not found) (> node-address 0))
            (let
              [node : tc_core.MacroProgramSegmentNodeData
                (tc_core.macro-program-segment-node-data node-address)]
              [decls : ast.AstDeclList node.decls]
              [available : i64 (- (ast.ast-decl-list-len (& decls)) node-index)]
              (if (< remaining available)
                (begin
                  (set!
                    out
                    (ast.ast-decl-list-ref decls (+ node-index remaining)))
                  (set! found true))
                (begin
                  (-= remaining available)
                  (set! node-address node.next)
                  (set! node-index 0)))))
          out)))))

(define (macro-segmented-program-path-at
  [state : tc_core.TcJobState]
  [logical-index : i64]
  [fallback : String]) : String
  (let
    [data : tc_core.MacroSegmentedProgramViewData
      (tc_core.macro-segmented-program-view-data
        (tc_core.tc-job-state-macro-program-view-address state))]
    [prefix : ast.AstDeclPathList data.prefix-paths-rev]
    [prefix-count : i64 (ast.ast-decl-list-len (& data.prefix-rev))]
    (if (or
      (< logical-index 0)
      (>= logical-index (+ prefix-count data.queue-len)))
      fallback
      (if (< logical-index prefix-count)
        (ast.ast-decl-path-list-get
          (& prefix)
          (- (- prefix-count 1) logical-index)
          fallback)
        (let
          [remaining : i64 (- logical-index prefix-count)]
          [node-address : i64 data.head]
          [node-index : i64 data.cursor]
          [found : bool false]
          [out : String ""]
          (while (and (not found) (> node-address 0))
            (let
              [node : tc_core.MacroProgramSegmentNodeData
                (tc_core.macro-program-segment-node-data node-address)]
              [decls : ast.AstDeclList node.decls]
              [available : i64 (- (ast.ast-decl-list-len (& decls)) node-index)]
              (if (< remaining available)
                (begin
                  (set!
                    out
                    (ast.ast-decl-path-list-get
                      (& node.paths)
                      (+ node-index remaining)
                      (string.copy (& fallback))))
                  (set! found true))
                (begin
                  (-= remaining available)
                  (set! node-address node.next)
                  (set! node-index 0)))))
          (if found
            out
            fallback))))))

(define (macro-segmented-program-owner-id-at
  [state : tc_core.TcJobState]
  [logical-index : i64]
  [fallback : i64]) : i64
  (let
    [data : tc_core.MacroSegmentedProgramViewData
      (tc_core.macro-segmented-program-view-data
        (tc_core.tc-job-state-macro-program-view-address state))]
    [prefix : ast.AstDeclPathList data.prefix-paths-rev]
    [prefix-count : i64 (ast.ast-decl-list-len (& data.prefix-rev))]
    (if (or
      (< logical-index 0)
      (>= logical-index (+ prefix-count data.queue-len)))
      fallback
      (if (< logical-index prefix-count)
        (ast.ast-decl-path-list-owner-id
          (& prefix)
          (- (- prefix-count 1) logical-index)
          fallback)
        (let
          [remaining : i64 (- logical-index prefix-count)]
          [node-address : i64 data.head]
          [node-index : i64 data.cursor]
          [found : bool false]
          [out : i64 fallback]
          (while (and (not found) (> node-address 0))
            (let
              [node : tc_core.MacroProgramSegmentNodeData
                (tc_core.macro-program-segment-node-data node-address)]
              [decls : ast.AstDeclList node.decls]
              [available : i64 (- (ast.ast-decl-list-len (& decls)) node-index)]
              (if (< remaining available)
                (begin
                  (set!
                    out
                    (ast.ast-decl-path-list-owner-id
                      (& node.paths)
                      (+ node-index remaining)
                      fallback))
                  (set! found true))
                (begin
                  (-= remaining available)
                  (set! node-address node.next)
                  (set! node-index 0)))))
          out)))))

(define (macro-segmented-program-iter-current-path
  [iter : (& iter tc_core.MacroSegmentedProgramIter)]) : String
  (ast.ast-decl-path-list-get (& iter.paths) iter.index ""))

(define (macro-segmented-program-iter-current-owner-id
  [iter : (& iter tc_core.MacroSegmentedProgramIter)]) : i64
  (ast.ast-decl-path-list-owner-id
    (& iter.paths)
    iter.index
    cbi.compiler-builtin-id-fix-empty))

(define (macro-segmented-program-iter-current-provenance-id
  [iter : (& iter tc_core.MacroSegmentedProgramIter)]) : i64
  (ast.ast-decl-path-list-provenance-id
    (& iter.paths)
    iter.index
    cbi.compiler-builtin-id-fix-empty))

(define (macro-segmented-program-module-id-at-or
  [state : tc_core.TcJobState]
  [index : i64]
  [fallback : i64]) : i64
  (match (macro-segmented-program-decl-at state index (Module fallback))
    [(Module name) name]
    [_ fallback]))

(define (macro-segmented-program-empty-head-inject!
  [state : tc_core.TcJobState]) : unit
  (let
    [address : i64 (tc_core.tc-job-state-macro-program-view-address state)]
    [data : tc_core.MacroSegmentedProgramViewData
      (tc_core.macro-segmented-program-view-data address)]
    [empty-head : i64
      (in-arena
        (unsafe
          (arena.from-raw-handle
            (tc_core.macro-expand-scratch-arena-get
              (tc_core.tc-job-state-macro-state state))))
        (tc_core.macro-program-segment-node-new-current
          (ast.ast-decl-list-new)
          (ast.ast-decl-path-list-new)
          (__tl_make-array i64 0)
          0
          0
          0
          data.head))]
    (set! data.head empty-head)
    (tc_core.macro-segmented-program-view-data-set! address data)))

(define (macro-segmented-program-empty-boundary-smoke?
  [state : tc_core.TcJobState]
  [expected : i64]) : bool
  (let
    [iter : tc_core.MacroSegmentedProgramIter
      (tc_core.macro-segmented-program-iter state)]
    ;; Consume the two reversed-prefix rows. The next advance must skip the
    ;; injected empty head and install the first non-empty segment once.
    (tc_core.macro-segmented-program-iter-advance! (&mut iter))
    (tc_core.macro-segmented-program-iter-advance! (&mut iter))
    (and
      iter.has-current
      (match (tc_core.macro-segmented-program-iter-current-decl (& iter))
        [(Module name) (= name expected)]
        [_ false])
      (string.eq (macro-segmented-program-iter-current-path (& iter)) "a")
      (= (macro-segmented-program-iter-current-owner-id (& iter)) 20)
      (= (macro-segmented-program-iter-current-provenance-id (& iter)) 20))))

(define (macro-segmented-program-boundary-smoke?) : bool
  (let
    [p0 : i64 (ci.intern "seg-prefix-0")]
    [p1 : i64 (ci.intern "seg-prefix-1")]
    [a : i64 (ci.intern "seg-a")]
    [b : i64 (ci.intern "seg-b")]
    [c : i64 (ci.intern "seg-c")]
    [x : i64 (ci.intern "seg-x")]
    [y : i64 (ci.intern "seg-y")]
    [z : i64 (ci.intern "seg-z")]
    [prefix-rev : ast.AstDeclList
      (ast.ast-decl-cons
        (& (Module p1))
        (& (ast.ast-decl-cons (& (Module p0)) (& (ast.ast-decl-list-new)))))]
    [prefix-paths-rev : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-id
        "p1"
        11
        (ast.ast-decl-path-cons-with-owner-id
          "p0"
          10
          (ast.ast-decl-path-list-new)))]
    [source : ast.AstDeclList
      (ast.ast-decl-cons
        (& (Module a))
        (&
          (ast.ast-decl-cons
            (& (Module b))
            (& (ast.ast-decl-cons (& (Module c)) (& (ast.ast-decl-list-new)))))))]
    [source-paths : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-id
        "a"
        20
        (ast.ast-decl-path-cons-with-owner-id
          "b"
          21
          (ast.ast-decl-path-cons-with-owner-id
            "c"
            22
            (ast.ast-decl-path-list-new))))]
    [xy : ast.AstDeclList
      (ast.ast-decl-cons
        (& (Module x))
        (& (ast.ast-decl-cons (& (Module y)) (& (ast.ast-decl-list-new)))))]
    [xy-paths : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-id
        "x"
        30
        (ast.ast-decl-path-cons-with-owner-id
          "y"
          31
          (ast.ast-decl-path-list-new)))]
    [zs : ast.AstDeclList
      (ast.ast-decl-cons (& (Module z)) (& (ast.ast-decl-list-new)))]
    [z-paths : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-id "z" 40 (ast.ast-decl-path-list-new))]
    [state : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [out-rev : ast.AstDeclList prefix-rev]
    [out-paths-rev : ast.AstDeclPathList prefix-paths-rev]
    (tc_core.macro-expand-scratch-begin!
      (tc_core.tc-job-state-macro-state state))
    (tc_core.macro-segmented-program-begin!
      state
      (tc_core.tc-global-shared-view out-rev)
      (tc_core.tc-global-shared-view out-paths-rev)
      source
      source-paths)
    (macro-segmented-program-empty-head-inject! state)
    (let
      [empty-boundary-ok : bool
        (macro-segmented-program-empty-boundary-smoke? state a)]
      [initial-ok : bool
        (and
          (= (tc_core.macro-segmented-program-decl-count state) 5)
          (= (macro-segmented-program-module-id-at-or state 0 -1) p0)
          (= (macro-segmented-program-module-id-at-or state 1 -1) p1)
          (= (macro-segmented-program-module-id-at-or state 2 -1) a)
          (= (macro-segmented-program-module-id-at-or state 3 -1) b)
          (= (macro-segmented-program-module-id-at-or state 4 -1) c)
          (string.eq (macro-segmented-program-path-at state 0 "") "p0")
          (= (macro-segmented-program-owner-id-at state 4 -1) 22))]
      (tc_core.macro-segmented-program-splice-current! state xy xy-paths false)
      ;; Nested compiler work resets derived file state while a splice is
      ;; active; that boundary must not cancel the walk-owned cursor.
      (tc_core.tc-job-state-reset-file-state! state)
      (let
        [first-splice-ok : bool
          (and
            (tc_core.macro-segmented-program-active? state)
            (= (tc_core.macro-segmented-program-decl-count state) 6)
            (= (tc_core.macro-segmented-program-current-owner-id state) 30)
            (string.eq (tc_core.macro-segmented-program-current-path state) "x"))]
        (set!
          out-rev
          (ast.ast-decl-list-prepend-builder
            (tc_core.macro-segmented-program-current-decl state)
            out-rev))
        (set!
          out-paths-rev
          (ast.ast-decl-path-list-prepend-builder-with-owner-id
            (tc_core.macro-segmented-program-current-path state)
            (tc_core.macro-segmented-program-current-owner-id state)
            out-paths-rev))
        (tc_core.macro-segmented-program-advance! state)
        (tc_core.macro-segmented-program-prefix-set!
          state
          out-rev
          out-paths-rev)
        (tc_core.macro-segmented-program-splice-current! state zs z-paths false)
        (let
          [flat : tc_core.MacroSegmentedProgramFlatView
            (tc_core.macro-segmented-program-flatten-raw state)]
          [flat-decls : ast.AstDeclList flat.decls]
          [flat-paths : ast.AstDeclPathList flat.paths]
          [iter : tc_core.MacroSegmentedProgramIter
            (tc_core.macro-segmented-program-iter state)]
          [iter-index : i64 0]
          [iter-ok : bool true]
          [nested-ok : bool
            (and
              (= (ast.ast-decl-list-len (& flat-decls)) 6)
              (= (macro-segmented-program-module-id-at-or state 0 -1) p0)
              (= (macro-segmented-program-module-id-at-or state 1 -1) p1)
              (= (macro-segmented-program-module-id-at-or state 2 -1) x)
              (= (macro-segmented-program-module-id-at-or state 3 -1) z)
              (= (macro-segmented-program-module-id-at-or state 4 -1) b)
              (= (macro-segmented-program-module-id-at-or state 5 -1) c)
              (string.eq (ast.ast-decl-path-list-get (& flat-paths) 3 "") "z")
              (= (ast.ast-decl-path-list-owner-id (& flat-paths) 3 -1) 40)
              (string.eq (ast.ast-decl-path-list-get (& flat-paths) 4 "") "b")
              (= (ast.ast-decl-path-list-owner-id (& flat-paths) 5 -1) 22))]
          ;; The derived-index iterator must preserve declaration,
          ;; path, and owner alignment across prefix, split, and
          ;; inserted-segment boundaries.
          (while (and iter-ok iter.has-current)
            (if (>= iter-index 6)
              (set! iter-ok false)
              (let
                [expected-id : i64
                  (match (ast.ast-decl-list-ref flat-decls iter-index)
                    [(Module name) name]
                    [_ -1])]
                [actual-id : i64
                  (match (tc_core.macro-segmented-program-iter-current-decl
                    (& iter))
                    [(Module name) name]
                    [_ -1])]
                (if (and
                  (= actual-id expected-id)
                  (string.eq
                    (macro-segmented-program-iter-current-path (& iter))
                    (ast.ast-decl-path-list-get (& flat-paths) iter-index ""))
                  (=
                    (macro-segmented-program-iter-current-owner-id (& iter))
                    (ast.ast-decl-path-list-owner-id
                      (& flat-paths)
                      iter-index
                      -1)))
                  unit
                  (set! iter-ok false))))
            (tc_core.macro-segmented-program-iter-advance! (&mut iter))
            (+= iter-index 1))
          (tc_core.macro-segmented-program-end! state)
          (tc_core.macro-expand-scratch-release!
            (tc_core.tc-job-state-macro-state state))
          (and
            empty-boundary-ok
            initial-ok
            first-splice-ok
            nested-ok
            iter-ok
            (= iter-index 6)
            (not (tc_core.macro-segmented-program-active? state))))))))

(cfg
  test
  (test
    macro-segmented-program-boundaries
    (if (macro-segmented-program-boundary-smoke?)
      unit
      (io.panic "typecheck: segmented macro program boundary smoke failed"))))

;; Rows for the event-index smoke: 0 a module marker, 1 an aliased import of
;; `id` as alias `id + 1`, 2 the same import under `unsafe`, 3 a plain row.
(define (macro-segmented-event-row [kind : i64] [id : i64]) : ast.AstDecl
  (let
    [marker : ast.AstDeclList
      (tc_core.macro-module-import-marker-decls
        "target"
        id
        (Some (+ id 1))
        (ast.ast-source-span 1 1 1 2))]
    [import : ast.AstDecl (ast.ast-decl-list-ref marker 0)]
    (cond
      [(= kind 0) (Module id)]
      [(= kind 1) import]
      [(= kind 2) (Unsafe (box import))]
      [else (IncludeStr id "row")])))

;; `specs` holds (kind, id) pairs.
(define (macro-segmented-event-rows [specs : (& specs (__tl_dyn-array i64))]) : ast.AstDeclList
  (let
    [out : ast.AstDeclList
      (ast.ast-decl-list-with-capacity (/ (array-length specs) 2))]
    [index : i64 0]
    (while (< index (array-length specs))
      (ast.ast-decl-list-push
        (&mut out)
        (macro-segmented-event-row
          (array-ref specs index)
          (array-ref specs (+ index 1))))
      (+= index 2))
    out))

;; The event index lists exactly the module/import rows of the program, in
;; program order, as (position, marker module id) pairs: the prefix's pairs,
;; then each unprocessed node's slot pairs from the cursor on. A bare module
;; marker pairs with its module, every other event with
;; tc_core.macro-event-no-module.
(define (macro-segmented-events-match-flat? [state : tc_core.TcJobState]) : bool
  (let
    [data : tc_core.MacroSegmentedProgramViewData
      (tc_core.macro-segmented-prefix-events-sync! state)]
    [flat : tc_core.MacroSegmentedProgramFlatView
      (tc_core.macro-segmented-program-flatten-raw state)]
    [flat-decls : ast.AstDeclList flat.decls]
    [count : i64 (ast.ast-decl-list-len (& flat-decls))]
    [expected : (__tl_dyn-array i64) (__tl_make-array i64 (* (+ count 1) 2))]
    [expected-count : i64 0]
    [actual : (__tl_dyn-array i64) (__tl_make-array i64 (* (+ count 1) 2))]
    [actual-count : i64 0]
    [base : i64 (ast.ast-decl-list-len (& data.prefix-rev))]
    [node-address : i64 data.head]
    [start : i64 data.cursor]
    [index : i64 0]
    [ok : bool (= data.prefix-scanned base)]
    (while (< index count)
      (when
        (tc_core.macro-decl-list-event-at? (& flat-decls) index)
        (set! (array-ref expected (* expected-count 2)) index)
        (set!
          (array-ref expected (+ (* expected-count 2) 1))
          (ast.ast-decl-list-module-id-at
            (& flat-decls)
            index
            tc_core.macro-event-no-module))
        (+= expected-count 1))
      (+= index 1))
    (set! index 0)
    (while (< index (* data.prefix-event-count 2))
      (set!
        (array-ref actual (* actual-count 2))
        (array-ref data.prefix-events index))
      (set!
        (array-ref actual (+ (* actual-count 2) 1))
        (array-ref data.prefix-events (+ index 1)))
      (+= actual-count 1)
      (+= index 2))
    (while (and ok (> node-address 0))
      (let
        [node : tc_core.MacroProgramSegmentNodeData
          (tc_core.macro-program-segment-node-data node-address)]
        [first : i64 (+ node.decls.offset start)]
        [end : i64 (+ node.decls.offset (ast.ast-decl-list-len (& node.decls)))]
        (for [event (iterator.range 0 (/ (array-length node.events) 2))]
          (let
            [slot : i64 (array-ref node.events (* event 2))]
            (if (and (>= slot first) (< slot end))
              (if (< actual-count count)
                (begin
                  (set!
                    (array-ref actual (* actual-count 2))
                    (+ base (- slot first)))
                  (set!
                    (array-ref actual (+ (* actual-count 2) 1))
                    (array-ref node.events (+ (* event 2) 1)))
                  (+= actual-count 1))
                (set! ok false))
              unit)))
        (+= base (- end first))
        (set! node-address node.next)
        (set! start 0)))
    (set! ok (and ok (= actual-count expected-count) (= base count)))
    (set! index 0)
    (while (and ok (< index (* expected-count 2)))
      (set! ok (= (array-ref actual index) (array-ref expected index)))
      (+= index 1))
    ok))

;; The alias index built from the events answers every (module, alias) pair of
;; `pairs` exactly as the full flat build does.
(define (macro-segmented-alias-index-matches-flat?
  [state : tc_core.TcJobState]
  [pairs : (& pairs (__tl_dyn-array i64))]) : bool
  (let
    [macro-state : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state state)]
    [flat : tc_core.MacroSegmentedProgramFlatView
      (tc_core.macro-segmented-program-flatten-raw state)]
    [flat-decls : ast.AstDeclList flat.decls]
    [count : i64 (array-length pairs)]
    [segmented : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [index : i64 0]
    [retained? : bool (tc_core.macro-alias-cache-segmented-current? state 0)]
    [ok : bool true]
    (unless
      retained?
      (tc_core.tc-macro-import-index-control-set! macro-state 3 0))
    (tc_core.macro-alias-cache-ensure! macro-state)
    ;; Import replay neither publishes an unbuilt alias index nor
    ;; changes a retained table's completeness and view metadata.
    (let
      [built : i64 (tc_core.tc-macro-import-index-control macro-state 4)]
      [complete : i64 (tc_core.tc-macro-import-index-control macro-state 6)]
      (tc_core.macro-alias-cache-build-segmented!
        state
        tc_core.BindImportedMacros)
      (set!
        ok
        (and
          (= (tc_core.tc-macro-import-index-control macro-state 4) built)
          (= (tc_core.tc-macro-import-index-control macro-state 6) complete))))
    (unless
      retained?
      (tc_core.macro-alias-cache-build-segmented!
        state
        tc_core.IndexModuleAliases))
    (while (< index count)
      (set!
        (array-ref segmented index)
        (match (tc_core.macro-import-alias-target-cached-id
          macro-state
          (tc-test-copy-decl-list (& flat-decls))
          (array-ref pairs index)
          (array-ref pairs (+ index 1)))
          [(Some target) target]
          [(No) -1]))
      (+= index 2))
    (tc_core.tc-macro-import-index-control-set! macro-state 3 0)
    (tc_core.macro-alias-cache-ensure! macro-state)
    (tc_core.macro-alias-cache-build! macro-state (& flat-decls))
    (set! index 0)
    (while (< index count)
      (if (=
        (array-ref segmented index)
        (match (tc_core.macro-import-alias-target-cached-id
          macro-state
          (tc-test-copy-decl-list (& flat-decls))
          (array-ref pairs index)
          (array-ref pairs (+ index 1)))
          [(Some target) target]
          [(No) -1]))
        unit
        (set! ok false))
      (+= index 2))
    ;; Leave the oracle's caller in its original segmented mode.
    (tc_core.tc-macro-import-index-control-set! macro-state 3 0)
    (tc_core.macro-alias-cache-ensure! macro-state)
    (tc_core.macro-alias-cache-build-segmented!
      state
      tc_core.IndexModuleAliases)
    ok))

;; Moves `count` rows from the cursor into the emitted prefix, as the walk does.
(define (macro-segmented-events-emit!
  [state : tc_core.TcJobState]
  [count : i64]) : unit
  (let
    [data : tc_core.MacroSegmentedProgramViewData
      (tc_core.macro-segmented-program-view-data
        (tc_core.tc-job-state-macro-program-view-address state))]
    [out-rev : ast.AstDeclList data.prefix-rev]
    [out-paths-rev : ast.AstDeclPathList data.prefix-paths-rev]
    (for [index (iterator.range 0 count)]
      (set!
        out-rev
        (ast.ast-decl-list-prepend-builder
          (tc_core.macro-segmented-program-current-decl state)
          out-rev))
      (set!
        out-paths-rev
        (ast.ast-decl-path-list-prepend-builder-with-owner-id
          (tc_core.macro-segmented-program-current-path state)
          (tc_core.macro-segmented-program-current-owner-id state)
          out-paths-rev))
      (tc_core.macro-segmented-program-advance! state))
    (tc_core.macro-segmented-program-prefix-set! state out-rev out-paths-rev)))

(define (macro-segmented-events-smoke?) : bool
  (let
    [state : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [macro-state : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state state)]
    [m1 : i64 (ci.intern "seg-event-m1")]
    [m2 : i64 (ci.intern "seg-event-m2")]
    [t1 : i64 (ci.intern "seg-event-t1")]
    [t2 : i64 (ci.intern "seg-event-t2")]
    [t3 : i64 (ci.intern "seg-event-t3")]
    [t4 : i64 (ci.intern "seg-event-t4")]
    [item : i64 (ci.intern "seg-event-item")]
    [item-alias : i64 (ci.intern "seg-event-selected")]
    [macro-handle : i64
      (csym.compiler-symbol-make-handle (csym.compiler-symbol-kind-defmacro) 0)]
    [_macro : unit
      (let
        [empty : csym.CompilerSymbols (csym.compiler-symbols-empty)]
        (match (csym.compiler-symbols-add-macro-in-module-id
          (& empty)
          t3
          item
          macro-handle)
          [(Ok symbols)
            (tc_core.tc-macro-walk-set!
              macro-state
              macro-live-symbols-value
              symbols)]
          [_ (io.panic "selected-item fixture failed")]))]
    ;; Twenty prefix events outgrow the index's first allocation.
    [prefix-specs : (__tl_dyn-array i64) (__tl_make-array i64 44)]
    [_prefix-specs : unit
      (for [index (iterator.range 0 22)]
        (set!
          (array-ref prefix-specs (* index 2))
          (if (= (% index 7) 3)
            3
            1))
        (set! (array-ref prefix-specs (+ (* index 2) 1)) (+ t1 index)))]
    [prefix : ast.AstDeclList (macro-segmented-event-rows (& prefix-specs))]
    [source-specs : (__tl_dyn-array i64) (__tl_make-array i64 18)]
    [_source-specs : unit
      (begin
        (set! (array-ref source-specs 0) 0)
        (set! (array-ref source-specs 1) m1)
        (set! (array-ref source-specs 2) 3)
        (set! (array-ref source-specs 3) 1)
        (set! (array-ref source-specs 4) 1)
        (set! (array-ref source-specs 5) t2)
        (set! (array-ref source-specs 6) 3)
        (set! (array-ref source-specs 7) 2)
        (set! (array-ref source-specs 8) 3)
        (set! (array-ref source-specs 9) 3)
        (set! (array-ref source-specs 10) 2)
        (set! (array-ref source-specs 11) t3)
        (set! (array-ref source-specs 12) 0)
        (set! (array-ref source-specs 13) m2)
        (set! (array-ref source-specs 14) 3)
        (set! (array-ref source-specs 15) 4)
        (set! (array-ref source-specs 16) 1)
        (set! (array-ref source-specs 17) t2))]
    [source : ast.AstDeclList (macro-segmented-event-rows (& source-specs))]
    [_extra-imports : unit
      (let
        [duplicate : ast.AstDeclList
          (tc_core.macro-module-import-marker-decls
            "duplicate"
            t4
            (Some (+ t2 1))
            (ast.ast-source-span 1 1 1 2))]
        ;; A different target for the same alias must lose to the earlier
        ;; import. The selected item publishes a macro, never a module alias.
        (set!
          (array-ref source.slots (+ source.offset 3))
          (ast.ast-decl-list-ref duplicate 0))
        (set!
          (array-ref source.slots (+ source.offset 4))
          (Import
            (ast.AstDeclMeta (box (Runtime 0)))
            (Spec
              (ModuleItem item)
              "selected"
              (Some t3)
              (Some item-alias)
              (box (ast.ast-source-span 1 1 1 2))))))]
    [delta-specs : (__tl_dyn-array i64) (__tl_make-array i64 6)]
    [_delta-specs : unit
      (begin
        (set! (array-ref delta-specs 0) 3)
        (set! (array-ref delta-specs 1) 5)
        (set! (array-ref delta-specs 2) 1)
        (set! (array-ref delta-specs 3) t4)
        (set! (array-ref delta-specs 4) 3)
        (set! (array-ref delta-specs 5) 6))]
    [delta : ast.AstDeclList (macro-segmented-event-rows (& delta-specs))]
    [plain-specs : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [_plain-specs : unit
      (begin
        (set! (array-ref plain-specs 0) 3)
        (set! (array-ref plain-specs 1) 7))]
    [plain : ast.AstDeclList (macro-segmented-event-rows (& plain-specs))]
    ;; (module, alias) pairs: every alias in every module, the two duplicate
    ;; imports of t2, and a missing pair.
    [pairs : (__tl_dyn-array i64) (__tl_make-array i64 12)]
    [_pairs : unit
      (begin
        (set! (array-ref pairs 0) cbi.compiler-builtin-id-fix-empty)
        (set! (array-ref pairs 1) (+ t1 1))
        (set! (array-ref pairs 2) m1)
        (set! (array-ref pairs 3) (+ t2 1))
        (set! (array-ref pairs 4) m1)
        (set! (array-ref pairs 5) (+ t3 1))
        (set! (array-ref pairs 6) m1)
        (set! (array-ref pairs 7) (+ t4 1))
        (set! (array-ref pairs 8) m2)
        (set! (array-ref pairs 9) (+ t2 1))
        (set! (array-ref pairs 10) m2)
        (set! (array-ref pairs 11) (+ t3 1)))]
    (tc_core.macro-expand-scratch-begin! macro-state)
    (tc_core.macro-segmented-program-begin!
      state
      (tc_core.macro-decl-list-reverse-into prefix (ast.ast-decl-list-new))
      (tc_core.macro-decl-path-list-reverse-into
        (tc_core.macro-paths-for-decls macro-state prefix "prefix")
        (ast.ast-decl-path-list-new))
      (ast.clone-ast-decl-list (& source))
      (tc_core.macro-paths-for-decls macro-state source "source"))
    (let
      [initial-ok : bool (macro-segmented-events-match-flat? state)]
      [initial-alias-ok : bool
        (macro-segmented-alias-index-matches-flat? state (& pairs))]
      [first-import-ok : bool
        (= (tc_core.macro-alias-cache-get macro-state m1 (+ t2 1)) t2)]
      [selected-ok : bool
        (=
          (csym.compiler-symbols-lookup-macro-in-module-id-or
            (&
              (tc_core.tc-macro-walk-field macro-state macro-live-symbols-value))
            m1
            item-alias
            -1)
          macro-handle)]
      ;; Emit the module marker and the plain row, then replace the import at
      ;; the cursor by a delta with its own import (a mid-node split).
      [_emit : unit (macro-segmented-events-emit! state 2)]
      [_split : unit
        (tc_core.macro-segmented-program-splice-current!
          state
          (ast.clone-ast-decl-list (& delta))
          (tc_core.macro-paths-for-decls macro-state delta "delta")
          false)]
      [split-ok : bool (macro-segmented-events-match-flat? state)]
      [split-alias-ok : bool
        (macro-segmented-alias-index-matches-flat? state (& pairs))]
      ;; Emit through the delta and replace the first row of the suffix
      ;; slice with an event-free delta (a node-boundary splice).
      [_emit-delta : unit (macro-segmented-events-emit! state 3)]
      [_boundary : unit
        (tc_core.macro-segmented-program-splice-current!
          state
          (ast.clone-ast-decl-list (& plain))
          (tc_core.macro-paths-for-decls macro-state plain "plain")
          false)]
      [boundary-ok : bool (macro-segmented-events-match-flat? state)]
      [boundary-alias-ok : bool
        (macro-segmented-alias-index-matches-flat? state (& pairs))]
      ;; Everything emitted: the prefix alone holds every event.
      [_drain : unit
        (macro-segmented-events-emit!
          state
          (__tl-project-field
            (tc_core.macro-segmented-program-view-data
              (tc_core.tc-job-state-macro-program-view-address state))
            queue-len))]
      [drained-ok : bool
        (and
          (tc_core.macro-segmented-program-empty? state)
          (macro-segmented-events-match-flat? state))]
      [drained-alias-ok : bool
        (macro-segmented-alias-index-matches-flat? state (& pairs))]
      (tc_core.macro-segmented-program-end! state)
      (tc_core.macro-expand-scratch-release! macro-state)
      (and
        initial-ok
        initial-alias-ok
        first-import-ok
        selected-ok
        split-ok
        split-alias-ok
        boundary-ok
        boundary-alias-ok
        drained-ok
        drained-alias-ok))))

(cfg
  test
  (test
    macro-segmented-program-events
    (if (macro-segmented-events-smoke?)
      unit
      (io.panic "typecheck: segmented macro program event index smoke failed"))))

(test
  macro-segmented-alias-index-retains-function-splice
  (for [_job-index (iterator.range 0 2)]
    (let
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job)]
      [module-id : i64 (ci.intern "alias-retain")]
      [source : String
        "(define (shadowed) : i64 1)\n(module alias-retain)\n(import dep as d)"]
      [_placeholders : unit
        (for [index (iterator.range 0 32)]
          (set! source (str_cat.str-cat source "\n(generate)")))]
      [decls : ast.AstDeclList (tc-module-carry-test-decls pools (& source))]
      [paths : ast.AstDeclPathList
        (tc_core.macro-paths-for-decls state (& decls) "alias-retain")]
      [program : ast.AstProgram
        (ast.ast-program (tc-test-copy-decl-list (& decls)))]
      [symbols : csym.CompilerSymbols
        (match (tc_core.macro-live-symbols-build-or-reuse!
          state
          (& program)
          (& paths))
          [(Ok value) value]
          [_ (io.panic "alias retention symbols failed")])]
      [registries : csym.CompilerRegistries
        (match (csym.build-compiler-registries-with-symbols
          (& program)
          (& symbols))
          [(Ok value) value]
          [_ (io.panic "alias retention registries failed")])]
      [ctx : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          program
          symbols
          registries
          "alias-retain"
          module-id
          pools
          (ci.intern-source-name-session-capture-active-handle)
          job)]
      [delta : ast.AstDeclList
        (tc-module-carry-test-decls pools "(define (fresh) : i64 42)")]
      [delta-paths : ast.AstDeclPathList
        (tc_core.macro-paths-for-decls state (& delta) "alias-retain")]
      [base : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job)]
      [missing : i64 (ci.intern "alias-retain-missing")]
      [pairs : (__tl_dyn-array i64) (__tl_make-array i64 4)]
      [_pairs : unit
        (begin
          (set! (array-ref pairs 0) module-id)
          (set! (array-ref pairs 1) (ci.intern "d"))
          (set! (array-ref pairs 2) module-id)
          (set! (array-ref pairs 3) missing))]
      (tc_core.macro-expand-scratch-begin! state)
      (tc_core.macro-segmented-program-begin!
        job
        (ast.ast-decl-list-new)
        (ast.ast-decl-path-list-new)
        (tc-test-copy-decl-list (& decls))
        paths)
      (macro-segmented-events-emit! job 3)
      (for [index (iterator.range 0 32)]
        (set!
          delta
          (tc-module-carry-test-decls
            pools
            (&
              (str_cat.str-cat
                "(define (alias-fresh-"
                (string.int->string index)
                ") : i64 42)\n"
                "(unsafe (define (alias-unsafe-"
                (string.int->string index)
                ") : bool true))"))))
        (set!
          delta-paths
          (tc_core.macro-paths-for-decls state (& delta) "alias-retain"))
        (match (tc_core.macro-import-alias-target-cached-id-in-context
          ctx
          (ast.ast-decl-list-new)
          module-id
          missing)
          [_ unit])
        (test.assert-true
          (= (tc_core.macro-alias-cache-get state module-id missing) -1)
          "negative answer warmed")
        (when
          (= index 16)
          ;; Reach the real insertion cap, then let an indexed event mark this
          ;; table incomplete. Retention must preserve that fallback obligation.
          (for [slot (iterator.range 0 8192)]
            (tc_core.macro-alias-cache-put!
              state
              (+ module-id 100000)
              (+ slot 200000)
              1))
          (let
            [_event-module : i64
              (tc_core.macro-alias-cache-index-at! state (& decls) 2 module-id)]
            unit)
          (test.assert-true
            (= (tc_core.tc-macro-import-index-control state 6) 0)
            "half-load index is incomplete"))
        (let
          [inert? : bool
            (tc_core.macro-alias-cache-splice-inert? ctx (& delta) module-id)]
          [complete : i64 (tc_core.tc-macro-import-index-control state 6)]
          (test.assert-true inert? "fresh function delta is eligible")
          (test.assert-true
            (not (tc_core.macro-alias-cache-splice-inert? ctx (& delta) -1))
            "root additions rebuild")
          (for [rejected (iterator.range 0 4)]
            (let
              [bad-source : String
                (match rejected
                  [0 "(define (shadowed) : i64 2)"]
                  [1 "(define (other.dotted) : i64 2)"]
                  [2 "(import another as a)"]
                  [_ "(module changed)"])]
              [bad : ast.AstDeclList
                (tc-module-carry-test-decls pools (& bad-source))]
              (test.assert-true
                (not
                  (tc_core.macro-alias-cache-splice-inert?
                    ctx
                    (& bad)
                    module-id))
                "shadows, dotted names, imports and markers rebuild")))
          (tc_core.macro-segmented-program-splice-current!
            job
            (tc-test-copy-decl-list (& delta))
            (ast.clone-ast-decl-path-list (& delta-paths))
            true)
          (test.assert-true
            (tc_core.macro-live-symbols-insert-decls!
              state
              (& delta)
              (& delta-paths)
              module-id)
            "fresh symbols committed")
          (test.assert-true
            (tc_core.macro-live-registries-append-decls!
              state
              (tc-test-copy-decl-list (& delta))
              (ast.clone-ast-decl-path-list (& delta-paths))
              module-id)
            "fresh registries committed")
          (match (tc_core.macro-expand-rebuild-context-for-splice
            ctx
            (tc-test-copy-decl-list (& delta))
            delta-paths
            "alias-retain"
            module-id
            (Extend base (tc-test-copy-decl-list (& delta)))
            inert?)
            [(Ok next-ctx next-top)
              (test.assert-true
                (and
                  (= (tc_core.tc-macro-import-index-control state 3) 1)
                  (= (tc_core.tc-macro-import-index-control state 5) 1)
                  (= (tc_core.tc-macro-import-index-control state 6) complete)
                  (=
                    (tc_core.tc-macro-import-index-control state 7)
                    (tc_core.macro-segmented-program-decl-count job))
                  (= (tc_core.macro-alias-cache-get state module-id missing) -1))
                "function splice retains the index, completeness and negative answer")
              (set! ctx next-ctx)
              (set! base next-top)]
            [_ (io.panic "alias retention rebuild failed")]))
        (test.assert-true
          (macro-segmented-alias-index-matches-flat? job (& pairs))
          "retained positive and negative lookups match the flat oracle")
        (macro-segmented-events-emit! job 2))
      (tc_core.tc-lazy-import-stub-record-for-job!
        job
        module-id
        missing
        (ci.intern "lazy-target")
        false)
      (test.assert-true
        (not (tc_core.macro-alias-cache-segmented-current? job 0))
        "a new lazy target invalidates negative answers")
      (test.assert-true
        (match (tc_core.macro-import-alias-target-cached-id-in-context
          ctx
          (tc-test-copy-decl-list (& decls))
          module-id
          missing)
          [(Some target) (= target (ci.intern "lazy-target"))]
          [_ false])
        "new lazy target replaces the retained negative")
      (tc_core.tc-lazy-import-stubs-reset-for-job! job)
      (test.assert-true
        (not (tc_core.macro-alias-cache-segmented-current? job 0))
        "stub reset invalidates lazy-derived answers")
      (test.assert-true
        (match (tc_core.macro-import-alias-target-cached-id-in-context
          ctx
          (tc-test-copy-decl-list (& decls))
          module-id
          missing)
          [(No) true]
          [_ false])
        "a retired lazy target is absent")
      (tc_core.macro-segmented-program-end! job)
      (match (tc_core.macro-import-alias-target-cached-id-in-context
        ctx
        (tc-test-copy-decl-list (& decls))
        module-id
        missing)
        [_ unit])
      (test.assert-true
        (= (tc_core.tc-macro-import-index-control state 5) 0)
        "segmented to flat transition rebuilds")
      (let
        [saved : ci.InternSourceNameSessionHandle
          (tc_core.tc-macro-state-source-names state)]
        [other : ci.InternCompatState (ci.intern-compat-state-new)]
        (tc_core.tc-macro-state-bind-source-names!
          state
          (ci.intern-source-name-session-handle-from-state other))
        (tc_core.macro-alias-cache-ensure! state)
        (test.assert-true
          (= (tc_core.macro-alias-cache-get state module-id missing) -2)
          "source owner change discards earlier answers")
        (ci.intern-compat-state-reset! (&mut other))
        (tc_core.tc-macro-state-bind-source-names!
          state
          (ci.intern-source-name-session-handle-from-state other))
        (tc_core.macro-alias-cache-ensure! state)
        (test.assert-true
          (=
            (tc_core.tc-macro-import-index-control state 2)
            (tc_core.tc-macro-state-source-name-reset-generation state))
          "source reset generation is current")
        (tc_core.tc-macro-state-bind-source-names! state saved))
      (tc_core.macro-live-symbols-clear! state)
      (tc_core.macro-expand-scratch-release! state))))

(define (macro-segmented-program-job-reset-smoke?) : bool
  (let
    [left-id : i64 (ci.intern "seg-job-left")]
    [right-id : i64 (ci.intern "seg-job-right")]
    [left-decls : ast.AstDeclList
      (ast.ast-decl-cons (& (Module left-id)) (& (ast.ast-decl-list-new)))]
    [right-decls : ast.AstDeclList
      (ast.ast-decl-cons (& (Module right-id)) (& (ast.ast-decl-list-new)))]
    [left-paths : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-id
        "left"
        51
        (ast.ast-decl-path-list-new))]
    [right-paths : ast.AstDeclPathList
      (ast.ast-decl-path-cons-with-owner-id
        "right"
        61
        (ast.ast-decl-path-list-new))]
    [left-state : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [right-state : tc_core.TcJobState (tc_core.tc-job-state-new)]
    (tc_core.macro-expand-scratch-begin!
      (tc_core.tc-job-state-macro-state left-state))
    (tc_core.macro-expand-scratch-begin!
      (tc_core.tc-job-state-macro-state right-state))
    (tc_core.macro-segmented-program-begin!
      left-state
      (ast.ast-decl-list-new)
      (ast.ast-decl-path-list-new)
      left-decls
      left-paths)
    (tc_core.macro-segmented-program-begin!
      right-state
      (ast.ast-decl-list-new)
      (ast.ast-decl-path-list-new)
      right-decls
      right-paths)
    (let
      [left-iter : tc_core.MacroSegmentedProgramIter
        (tc_core.macro-segmented-program-iter left-state)]
      [right-iter : tc_core.MacroSegmentedProgramIter
        (tc_core.macro-segmented-program-iter right-state)]
      [initial-ok : bool
        (and
          left-iter.has-current
          right-iter.has-current
          (string.eq
            (macro-segmented-program-iter-current-path (& left-iter))
            "left")
          (string.eq
            (macro-segmented-program-iter-current-path (& right-iter))
            "right"))]
      ;; File-state reset is job-local and does not own either segmented
      ;; cursor. Acquire row views only after the reset and consume them
      ;; before mutating the corresponding iterator.
      (tc_core.tc-job-state-reset-file-state! left-state)
      (tc_core.tc-job-state-reset-file-state! right-state)
      (let
        [reset-ok : bool
          (and
            (tc_core.macro-segmented-program-active? left-state)
            (tc_core.macro-segmented-program-active? right-state)
            (match (tc_core.macro-segmented-program-iter-current-decl
              (& left-iter))
              [(Module name) (= name left-id)]
              [_ false])
            (match (tc_core.macro-segmented-program-iter-current-decl
              (& right-iter))
              [(Module name) (= name right-id)]
              [_ false])
            (= (macro-segmented-program-iter-current-owner-id (& left-iter)) 51)
            (=
              (macro-segmented-program-iter-current-provenance-id
                (& right-iter))
              61))]
        (tc_core.macro-segmented-program-iter-advance! (&mut left-iter))
        (tc_core.macro-segmented-program-iter-advance! (&mut right-iter))
        (tc_core.macro-segmented-program-end! left-state)
        (tc_core.macro-segmented-program-end! right-state)
        (tc_core.macro-expand-scratch-release!
          (tc_core.tc-job-state-macro-state left-state))
        (tc_core.macro-expand-scratch-release!
          (tc_core.tc-job-state-macro-state right-state))
        (and
          initial-ok
          reset-ok
          (not left-iter.has-current)
          (not right-iter.has-current)
          (not (tc_core.macro-segmented-program-active? left-state))
          (not (tc_core.macro-segmented-program-active? right-state)))))))

(cfg
  test
  (test
    macro-segmented-program-job-reset
    (if (macro-segmented-program-job-reset-smoke?)
      unit
      (io.panic "typecheck: segmented macro program job/reset smoke failed"))))

(define (macro-identity-key-internal-symbol-smoke?) : bool
  (let
    [span : token.SourceSpan (token.source-span-new 1 1 1 2)]
    [marker-id : i64
      (ctfe_support.ctfe-internal-resolved-struct-type-marker-id)]
    [owner-id : i64 (ci.intern "identity-owner")]
    [name-id : i64 (ci.intern "identity-name")]
    [composite-id : i64 (csym.compiler-composite-pair-key-id owner-id name-id)]
    (and
      (string.eq
        (tc_core.macro-identity-key-sexpr
          (cis.InternStructuralSessionHandle 0)
          (tc_core.macro-spanned-symbol-id marker-id span))
        (str_cat.str-cat
          "sym:"
          (spec.spec-string-key
            (& (tc_core.macro-internal-resolved-struct-type-marker)))))
      (string.eq
        (tc_core.macro-identity-key-sexpr
          (cis.InternStructuralSessionHandle 0)
          (tc_core.macro-spanned-symbol-id composite-id span))
        (str_cat.str-cat
          "sym:"
          (spec.spec-string-key
            (& (ast.ast-nominal-name-id-display composite-id))))))))

(test
  macro-identity-key-preserves-internal-symbols
  (if (macro-identity-key-internal-symbol-smoke?)
    unit
    (io.panic "typecheck: internal macro identity key self-test failed")))

(test
  macro-import-kind-module-alias-classification
  (test.assert-true
    (tc_core.macro-import-kind-module-alias? Module)
    "file module imports bind module aliases")
  (test.assert-true
    (tc_core.macro-import-kind-module-alias? (Macro 0 No))
    "expression module macros bind module aliases")
  (test.assert-true
    (tc_core.macro-import-kind-module-alias? (MacroDecls 0 No))
    "declaration module macros bind module aliases")
  (test.assert-false
    (tc_core.macro-import-kind-module-alias? ModuleAll)
    "wildcard imports do not bind module aliases")
  (test.assert-false
    (tc_core.macro-import-kind-module-alias? (ModuleItem 0))
    "selected imports do not bind module aliases"))

(define (tc-unused-unsafe-storage-lifetime-fill!
  [state : tc_core.TcUnusedUnsafeState]) : unit
  (for [index (iterator.range 0 129)]
    (let
      [line : i64 (+ 100 index)]
      [col : i64 (+ 200 index)]
      [span : ast.AstSourceSpan (ast.ast-source-span line col line (+ col 1))]
      [previous : i64 (tc_core.tc-unused-unsafe-enter-block state (Some span))]
      (if (= index 128)
        (tc_core.tc-unused-unsafe-mark-current-used! state)
        unit)
      (tc_core.tc-unused-unsafe-restore-block! state previous)
      unit)))

(define (tc-unused-unsafe-storage-lifetime-ok?) : bool
  (let
    [caller : arena.Arena (arena.current)]
    [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [state : tc_core.TcUnusedUnsafeState
      (tc_core.tc-job-state-unused-unsafe job)]
    [scratch : arena.Arena (arena.make)]
    [path : String "tc-unused-unsafe-lifetime"]
    ;; The state keeps the target path, so copy it before the scratch arena
    ;; becomes current.
    [target-path : String (string.copy (& path))]
    ;; First allocation runs while an unrelated disposable arena is current.
    ;; The buffers must still be retained by the state owner's arena.
    (unsafe
      (arena.set! scratch))
    (tc_core.tc-unused-unsafe-tracking-reset! state target-path)
    (unsafe
      (arena.set! caller))
    (unsafe
      (arena.destroy scratch))
    (tc_core.tc-unused-unsafe-set-current-path! state (string.copy (& path)))
    (tc-unused-unsafe-storage-lifetime-fill! state)
    (let
      [first-span : ast.AstSourceSpan
        (tc_core.tc-unused-unsafe-block-span state 0)]
      [last-span : ast.AstSourceSpan
        (tc_core.tc-unused-unsafe-block-span state 128)]
      [data : tc_core.TcUnusedUnsafeStateData
        (tc_core.tc-unused-unsafe-state-data state)]
      [survived? : bool
        (and
          (= (tc_core.tc-unused-unsafe-block-count state) 129)
          (string.eq (tc_core.tc-unused-unsafe-block-path state 0) path)
          (string.eq (tc_core.tc-unused-unsafe-block-path state 128) path)
          (= (ast.ast-source-span-start-line first-span) 100)
          (= (ast.ast-source-span-start-col first-span) 200)
          (= (ast.ast-source-span-end-line first-span) 100)
          (= (ast.ast-source-span-end-col first-span) 201)
          (= (ast.ast-source-span-start-line last-span) 228)
          (= (ast.ast-source-span-start-col last-span) 328)
          (= (ast.ast-source-span-end-line last-span) 228)
          (= (ast.ast-source-span-end-col last-span) 329)
          (not (tc_core.tc-unused-unsafe-block-used? state 0))
          (tc_core.tc-unused-unsafe-block-used? state 128)
          (= data.current-block -1))]
      (tc_core.tc-unused-unsafe-tracking-clear! state)
      (let
        [cleared : tc_core.TcUnusedUnsafeStateData
          (tc_core.tc-unused-unsafe-state-data state)]
        (and
          survived?
          (= (tc_core.tc-unused-unsafe-block-count state) 0)
          (not cleared.enabled)
          (= cleared.current-block -1)
          (string.eq cleared.current-path "")
          (= (array-length cleared.target-paths) 0))))))

(define (tc-unused-unsafe-state-isolation-ok?) : bool
  (let
    [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [state-a : tc_core.TcUnusedUnsafeState
      (tc_core.tc-job-state-unused-unsafe job-a)]
    [state-b : tc_core.TcUnusedUnsafeState
      (tc_core.tc-job-state-unused-unsafe job-b)]
    [path-a : String "tc-unused-unsafe-a"]
    [path-b : String "tc-unused-unsafe-b"]
    [span-b : ast.AstSourceSpan (ast.ast-source-span 7 8 9 10)]
    (tc_core.tc-unused-unsafe-tracking-reset! state-a (string.copy (& path-a)))
    (tc_core.tc-unused-unsafe-set-current-path! state-a path-a)
    (tc-unused-unsafe-storage-lifetime-fill! state-a)
    (tc_core.tc-unused-unsafe-tracking-reset! state-b (string.copy (& path-b)))
    (tc_core.tc-unused-unsafe-set-current-path!
      state-b
      (string.copy (& path-b)))
    (let
      [previous-b : i64
        (tc_core.tc-unused-unsafe-enter-block state-b (Some span-b))]
      (tc_core.tc-unused-unsafe-mark-current-used! state-b)
      (tc_core.tc-unused-unsafe-restore-block! state-b previous-b)
      ;; A reset must not alter B's selectors, records, or result bits.
      (tc_core.tc-job-state-reset-file-state! job-a)
      (let
        [data-b : tc_core.TcUnusedUnsafeStateData
          (tc_core.tc-unused-unsafe-state-data state-b)]
        (and
          (= (tc_core.tc-unused-unsafe-block-count state-a) 0)
          (= (tc_core.tc-unused-unsafe-block-count state-b) 1)
          (string.eq (tc_core.tc-unused-unsafe-block-path state-b 0) path-b)
          (tc_core.tc-unused-unsafe-span-eq?
            (tc_core.tc-unused-unsafe-block-span state-b 0)
            span-b)
          (tc_core.tc-unused-unsafe-block-used? state-b 0)
          data-b.enabled
          (= data-b.current-block -1)
          (string.eq data-b.current-path path-b)
          (= (array-length data-b.target-paths) 1)
          (string.eq (& (array-ref data-b.target-paths 0)) (& path-b)))))))

(define (tc-unused-unsafe-state-isolation-self-test) : bool
  (and
    (tc-unused-unsafe-storage-lifetime-ok?)
    (tc-unused-unsafe-state-isolation-ok?)))

(define (tc-inlay-hint-string-lifetime-record-in-arena!
  [state : tc_core.TcInlayHintState]
  [producer : arena.Arena]) : unit
  (unsafe
    (arena.set! producer))
  (let
    [ty : String (str_cat.str-cat "lifetime-hint-" (string.int->string 42))]
    (tc_core.tc-inlay-hint-record-for-state! state 7 11 ty)))

;; Exercise every retained no-state adapter against the one serial state. The
;; fixed arrays are retained after reset, so this adds no second capacity-sized
;; allocation while still covering read-after-disable and generation cleanup.
(define (tc-inlay-hint-serial-adapters-ok?) : bool
  (let
    [state : tc_core.TcInlayHintState
      (tc_core.tc-job-state-inlay-hints (tc_core.tc-serial-job-state))]
    [readable? : bool false]
    [clean? : bool false]
    (tc_core.tc-inlay-hints-reset-for-state! state)
    (tc-inlay-hints-enable!)
    (tc-inlay-hint-record! 17 23 "serial-adapter")
    (tc-inlay-hints-disable!)
    (set!
      readable?
      (and
        (= (tc-inlay-hints-size) 1)
        (= (tc-inlay-hint-line-at 0) 17)
        (= (tc-inlay-hint-col-at 0) 23)
        (string.eq (tc-inlay-hint-type-at 0) "serial-adapter")))
    (tc_core.tc-inlay-hints-reset-for-state! state)
    (set!
      clean?
      (and
        (not (tc-inlay-hint-state-enabled? state))
        (= (tc-inlay-hints-size) 0)
        (=
          (__tl-project-field (tc_core.tc-inlay-hint-state-data state) count)
          0)
        (=
          (__tl-project-field
            (tc_core.tc-inlay-hint-state-data state)
            string-arena)
          0)))
    (and readable? clean?)))

(define (tc-inlay-hint-state-isolation-ok?) : bool
  (let
    [caller : arena.Arena (arena.current)]
    [producer : arena.Arena (arena.make)]
    [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [state-a : tc_core.TcInlayHintState
      (tc_core.tc-job-state-inlay-hints job-a)]
    [state-b : tc_core.TcInlayHintState
      (tc_core.tc-job-state-inlay-hints job-b)]
    [initially-lazy? : bool
      (and
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-a)
              lines))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-b)
              lines))
          0)
        (=
          (array-length
            (__tl-project-field (tc_core.tc-inlay-hint-state-data state-a) cols))
          0)
        (=
          (array-length
            (__tl-project-field (tc_core.tc-inlay-hint-state-data state-b) cols))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-a)
              types))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-b)
              types))
          0))]
    [restored-after-enable? : bool false]
    [a-survived? : bool false]
    [b-survived? : bool false]
    [a-reset? : bool false]
    [b-after-a-reset? : bool false]
    [reuse-isolated? : bool false]
    [fixed-capacities? : bool false]
    ;; Fixed storage is owned by the state creation arena even when first
    ;; use occurs under a disposable producer arena.
    (unsafe
      (arena.set! producer))
    (tc_core.tc-inlay-hints-enable-for-state! state-a)
    (set! restored-after-enable? (arena.eq? (arena.current) producer))
    (tc-inlay-hint-string-lifetime-record-in-arena! state-a producer)
    (unsafe
      (arena.set! caller))
    (unsafe
      (arena.destroy producer))
    (tc_core.tc-inlay-hints-disable-for-state! state-a)
    (tc_core.tc-inlay-hints-enable-for-state! state-b)
    (tc_core.tc-inlay-hint-record-for-state! state-b 21 31 "state-b")
    (set!
      fixed-capacities?
      (and
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-a)
              lines))
          tc_core.tc-inlay-hint-capacity)
        (=
          (array-length
            (__tl-project-field (tc_core.tc-inlay-hint-state-data state-a) cols))
          tc_core.tc-inlay-hint-capacity)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-a)
              types))
          tc_core.tc-inlay-hint-capacity)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-b)
              lines))
          tc_core.tc-inlay-hint-capacity)
        (=
          (array-length
            (__tl-project-field (tc_core.tc-inlay-hint-state-data state-b) cols))
          tc_core.tc-inlay-hint-capacity)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-inlay-hint-state-data state-b)
              types))
          tc_core.tc-inlay-hint-capacity)))
    (set!
      a-survived?
      (and
        (= (tc_core.tc-inlay-hints-size-for-state state-a) 1)
        (= (tc_core.tc-inlay-hint-line-at-for-state state-a 0) 7)
        (= (tc_core.tc-inlay-hint-col-at-for-state state-a 0) 11)
        (string.eq
          (tc_core.tc-inlay-hint-type-at-for-state state-a 0)
          "lifetime-hint-42")))
    (set!
      b-survived?
      (and
        (= (tc_core.tc-inlay-hints-size-for-state state-b) 1)
        (= (tc_core.tc-inlay-hint-line-at-for-state state-b 0) 21)
        (= (tc_core.tc-inlay-hint-col-at-for-state state-b 0) 31)
        (string.eq
          (tc_core.tc-inlay-hint-type-at-for-state state-b 0)
          "state-b")))
    (tc_core.tc-job-state-reset-file-state! job-a)
    (set!
      a-reset?
      (and
        (not (tc-inlay-hint-state-enabled? state-a))
        (= (tc_core.tc-inlay-hints-size-for-state state-a) 0)
        (=
          (__tl-project-field
            (tc_core.tc-inlay-hint-state-data state-a)
            string-arena)
          0)))
    (set!
      b-after-a-reset?
      (and
        (tc-inlay-hint-state-enabled? state-b)
        (= (tc_core.tc-inlay-hints-size-for-state state-b) 1)
        (= (tc_core.tc-inlay-hint-line-at-for-state state-b 0) 21)
        (= (tc_core.tc-inlay-hint-col-at-for-state state-b 0) 31)
        (string.eq
          (tc_core.tc-inlay-hint-type-at-for-state state-b 0)
          "state-b")))
    (tc_core.tc-inlay-hints-enable-for-state! state-a)
    (tc_core.tc-inlay-hint-record-for-state! state-a 41 51 "state-a-reused")
    (tc_core.tc-inlay-hints-disable-for-state! state-a)
    (set!
      reuse-isolated?
      (and
        (= (tc_core.tc-inlay-hints-size-for-state state-a) 1)
        (= (tc_core.tc-inlay-hint-line-at-for-state state-a 0) 41)
        (= (tc_core.tc-inlay-hint-col-at-for-state state-a 0) 51)
        (string.eq
          (tc_core.tc-inlay-hint-type-at-for-state state-a 0)
          "state-a-reused")
        (= (tc_core.tc-inlay-hints-size-for-state state-b) 1)
        (string.eq
          (tc_core.tc-inlay-hint-type-at-for-state state-b 0)
          "state-b")))
    (tc_core.tc-inlay-hints-reset-for-state! state-a)
    (tc_core.tc-inlay-hints-reset-for-state! state-b)
    (and
      initially-lazy?
      restored-after-enable?
      a-survived?
      b-survived?
      fixed-capacities?
      a-reset?
      b-after-a-reset?
      reuse-isolated?
      (=
        (__tl-project-field
          (tc_core.tc-inlay-hint-state-data state-a)
          string-arena)
        0)
      (=
        (__tl-project-field
          (tc_core.tc-inlay-hint-state-data state-b)
          string-arena)
        0))))

(define (tc-lazy-table-storage-ok?) : bool
  (let
    [caller : arena.Arena (arena.current)]
    [scratch : arena.Arena (arena.make)]
    [job-state : tc_core.TcJobState (tc_core.tc-serial-job-state)]
    [resolution-state : tc_core.TcTypeResolutionCacheState
      (tc_core.tc-job-state-type-resolution-cache job-state)]
    [scalar-state : tc_core.TcAggScalarCacheState
      (tc_core.tc-job-state-agg-scalar-caches job-state)]
    [layout-state : tc_core.TcAggLayoutCacheState
      (tc_core.tc-job-state-agg-layout-cache job-state)]
    [initially-lazy? : bool
      (and
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-type-resolution-cache-state-data resolution-state)
              slots))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-agg-scalar-cache-state-data scalar-state)
              size-cache))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-agg-scalar-cache-state-data scalar-state)
              align-cache))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-agg-scalar-cache-state-data scalar-state)
              regwords-cache))
          0)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-agg-layout-cache-state-data layout-state)
              agg-layout-cache))
          0)
        (=
          (tc_core.tc-agg-layout-cache-storage-arena-handle-value-for-state
            layout-state)
          0))]
    [_set-scratch : unit
      (unsafe
        (arena.set! scratch))]
    [_resolution : unit
      (tc_core.tc-type-needs-resolution-storage-ensure-for-job! job-state)]
    [_size : unit (tc-agg-size-cache-storage-ensure!)]
    [_align : unit (tc-agg-align-cache-storage-ensure!)]
    [_regwords : unit (tc-agg-regwords-cache-storage-ensure!)]
    [scalar-data : tc_core.TcAggScalarCacheStateData
      (tc_core.tc-agg-scalar-cache-state-data scalar-state)]
    [resolution-data : tc_core.TcTypeResolutionCacheStateData
      (tc_core.tc-type-resolution-cache-state-data resolution-state)]
    [_layout : unit
      (tc_core.tc-agg-layout-cache-table-storage-ensure-for-state! layout-state)]
    [restored-caller? : bool (arena.eq? (arena.current) scratch)]
    [exact-capacities? : bool
      (and
        (=
          (array-length resolution-data.slots)
          tc_core.tc-type-resolution-cache-capacity)
        (=
          (array-length scalar-data.size-cache)
          tc_core.tc-agg-scalar-cache-length)
        (=
          (array-length scalar-data.align-cache)
          tc_core.tc-agg-scalar-cache-length)
        (=
          (array-length scalar-data.regwords-cache)
          tc_core.tc-agg-scalar-cache-length)
        (=
          (array-length
            (__tl-project-field
              (tc_core.tc-agg-layout-cache-state-data layout-state)
              agg-layout-cache))
          tc_core.tc-agg-layout-cache-capacity))]
    (unsafe
      (arena.set! caller))
    (unsafe
      (arena.destroy scratch))
    (set! (array-ref resolution-data.slots 0) 17)
    (set! (array-ref scalar-data.size-cache 0) 29)
    (set! (array-ref scalar-data.align-cache 0) 31)
    (set! (array-ref scalar-data.regwords-cache 0) 37)
    (set!
      (array-ref
        (__tl-project-field
          (tc_core.tc-agg-layout-cache-state-data layout-state)
          agg-layout-cache)
        0)
      (tc_core.TcAggLayoutCacheSlot.Empty))
    (let
      [layout-data : tc_core.TcAggLayoutCacheStateData
        (tc_core.tc-agg-layout-cache-state-data layout-state)]
      [survived? : bool
        (and
          (= (array-ref resolution-data.slots 0) 17)
          (= (array-ref scalar-data.size-cache 0) 29)
          (= (array-ref scalar-data.align-cache 0) 31)
          (= (array-ref scalar-data.regwords-cache 0) 37)
          (match (& (array-ref layout-data.agg-layout-cache 0))
            [(Empty) true]
            [_ false]))]
      (set! (array-ref resolution-data.slots 0) 0)
      (set! (array-ref scalar-data.size-cache 0) 0)
      (set! (array-ref scalar-data.align-cache 0) 0)
      (set! (array-ref scalar-data.regwords-cache 0) 0)
      (let
        [unused-unsafe-lifetime? : bool (tc-unused-unsafe-storage-lifetime-ok?)]
        [unused-unsafe-isolation? : bool (tc-unused-unsafe-state-isolation-ok?)]
        (and
          initially-lazy?
          restored-caller?
          exact-capacities?
          survived?
          unused-unsafe-lifetime?
          unused-unsafe-isolation?)))))

(cfg
  test
  (test
    type-resolution-cache-state-isolation
    (let
      [caller : arena.Arena (arena.current)]
      [owner-a : arena.Arena (arena.make)]
      [owner-b : arena.Arena (arena.make)]
      [job-a-address : i64
        (in-arena
          owner-a
          (__tl-project-field (tc_core.tc-job-state-new) address))]
      [job-b-address : i64
        (in-arena
          owner-b
          (__tl-project-field (tc_core.tc-job-state-new) address))]
      [job-a : tc_core.TcJobState (tc_core.TcJobState job-a-address)]
      [job-b : tc_core.TcJobState (tc_core.TcJobState job-b-address)]
      [state-a : tc_core.TcTypeResolutionCacheState
        (tc_core.tc-job-state-type-resolution-cache job-a)]
      [state-b : tc_core.TcTypeResolutionCacheState
        (tc_core.tc-job-state-type-resolution-cache job-b)]
      [pools-a : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 4)]
      [pools-b : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 4)]
      [child-a : i64 (ast.ast-node-pool-context-type-push pools-a (I64))]
      [parent-a : i64
        (ast.ast-node-pool-context-type-push pools-a (Array child-a 3))]
      [child-b : i64
        (ast.ast-node-pool-context-type-push
          pools-b
          (Var (ci.intern "resolution-owner-b")))]
      [parent-b : i64
        (ast.ast-node-pool-context-type-push pools-b (Array child-b 3))]
      [initially-lazy? : bool
        (and
          (=
            (array-length
              (tc_core.tc-type-resolution-cache-state-data state-a).slots)
            0)
          (=
            (array-length
              (tc_core.tc-type-resolution-cache-state-data state-b).slots)
            0))]
      [scratch : arena.Arena (arena.make)]
      (unsafe
        (arena.set! scratch))
      (let
        [answer-a : bool
          (tc_core.tc-type-needs-resolution-for-job-and-pools?
            job-a
            pools-a
            (ast.ast-node-pool-context-type-segment-bases pools-a)
            (ast.ast-node-pool-context-type-get pools-a parent-a))]
        [answer-b : bool
          (tc_core.tc-type-needs-resolution-for-job-and-pools?
            job-b
            pools-b
            (ast.ast-node-pool-context-type-segment-bases pools-b)
            (ast.ast-node-pool-context-type-get pools-b parent-b))]
        [hit-a : bool
          (tc_core.tc-type-needs-resolution-id-for-state? state-a parent-a)]
        [hit-b : bool
          (tc_core.tc-type-needs-resolution-id-for-state? state-b parent-b)]
        [data-a : tc_core.TcTypeResolutionCacheStateData
          (tc_core.tc-type-resolution-cache-state-data state-a)]
        [data-b : tc_core.TcTypeResolutionCacheStateData
          (tc_core.tc-type-resolution-cache-state-data state-b)]
        [slot-a : i64 (array-ref data-a.slots parent-a)]
        [slot-b : i64 (array-ref data-b.slots parent-b)]
        [restored-scratch? : bool (arena.eq? (arena.current) scratch)]
        (unsafe
          (arena.set! caller))
        (unsafe
          (arena.destroy scratch))
        (tc_core.tc-job-state-reset-derived-caches! job-a)
        (let
          [reset-a : tc_core.TcTypeResolutionCacheStateData
            (tc_core.tc-type-resolution-cache-state-data state-a)]
          [intact-b : tc_core.TcTypeResolutionCacheStateData
            (tc_core.tc-type-resolution-cache-state-data state-b)]
          [b-after-a-reset? : bool
            (tc_core.tc-type-needs-resolution-id-for-state? state-b parent-b)]
          [isolated? : bool
            (and
              initially-lazy?
              (not (= state-a.address state-b.address))
              (= child-a child-b)
              (= parent-a parent-b)
              (not answer-a)
              answer-b
              (not hit-a)
              hit-b
              restored-scratch?
              (=
                (array-length data-a.slots)
                tc_core.tc-type-resolution-cache-capacity)
              (=
                (array-length data-b.slots)
                tc_core.tc-type-resolution-cache-capacity)
              (= (shr slot-a 1) data-a.epoch)
              (= (bit-and slot-a 1) 0)
              (= (shr slot-b 1) data-b.epoch)
              (= (bit-and slot-b 1) 1)
              (= reset-a.type-pool-revision 0)
              (= reset-a.type-segment-bases 0)
              (> reset-a.epoch data-a.epoch)
              (= intact-b.type-pool-revision data-b.type-pool-revision)
              (= intact-b.type-segment-bases data-b.type-segment-bases)
              (= intact-b.epoch data-b.epoch)
              (= (array-ref intact-b.slots parent-b) slot-b)
              b-after-a-reset?)]
          (unsafe
            (arena.destroy owner-a))
          (let
            [b-after-a-destroy? : bool
              (tc_core.tc-type-needs-resolution-id-for-state? state-b parent-b)]
            (unsafe
              (arena.destroy owner-b))
            (if (and isolated? b-after-a-destroy?)
              unit
              (io.panic
                "typecheck: type-resolution cache state isolation failed"))))))))

(cfg
  test
  (test
    comptime-surface-restores-installed-pool-cells
    (let
      [saved : ast.AstPoolSelection (ast.ast-pool-selection-save)]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 4)]
      [alias : ast.AstNodePoolContext
        (ast.ast-node-pool-context-snapshot pools)]
      [ctx : tc_core.TcContext (tc-selected-test-context alias)]
      [_select : unit
        (unsafe
          (ast.ast-node-pool-context-install! pools))]
      [checked : tc_core.ResultTcUnit
        (tc_core.tc-stdlib-comptime-surface-ok ctx)]
      [same-cells : bool
        (and
          (ast.ast-node-pool-context-expr-installed? pools)
          (ast.ast-node-pool-context-type-installed? (& pools)))]
      (unsafe
        (ast.ast-pool-selection-restore! saved))
      (ast.ast-node-pool-context-destroy-storage! pools)
      (test.assert-true
        same-cells
        "surface check restored the installed pool cells")
      (match checked
        [(Ok) unit]
        [(Err _) (io.panic "empty comptime surface")]))))

(cfg
  test
  (test
    type-resolution-cache-live-pool-revision
    (let
      [saved : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 4)]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [cache : tc_core.TcTypeResolutionCacheState
        (tc_core.tc-job-state-type-resolution-cache job)]
      [child : i64 (ast.ast-node-pool-context-type-push pools (I64))]
      [alias : ast.AstNodePoolContext (ast.ast-node-pool-context-clone pools)]
      [_install : unit
        (unsafe
          (ast.ast-node-pool-context-install! pools))]
      [_bind-alias : unit
        (tc_core.tc-type-resolution-cache-bind-pools-for-job! job alias)]
      [before? : bool
        (tc_core.tc-type-needs-resolution-id-for-state? cache child)]
      [epoch : i64 (tc_core.tc-type-resolution-cache-state-data cache).epoch]
      [_append : i64 (ast.ty-node-push (& (Bool)))]
      [_bind-installed : unit
        (tc_core.tc-type-resolution-cache-bind-active-for-state! cache)]
      [installed-epoch : i64
        (tc_core.tc-type-resolution-cache-state-data cache).epoch]
      [_truncate : unit (ast.ty-node-pool-truncate! child)]
      [reissued : i64 (ast.ty-node-push (& (Var (ci.intern "ReissuedType"))))]
      ;; The alias predates the rollback. Its live cursor still changed.
      [_rebind-alias : unit
        (tc_core.tc-type-resolution-cache-ensure-bound-for-state! cache)]
      [after? : bool
        (tc_core.tc-type-needs-resolution-id-for-state? cache reissued)]
      [new-epoch : i64
        (tc_core.tc-type-resolution-cache-state-data cache).epoch]
      [_rebind-installed : unit
        (tc_core.tc-type-resolution-cache-bind-active-for-state! cache)]
      [rebound-epoch : i64
        (tc_core.tc-type-resolution-cache-state-data cache).epoch]
      (unsafe
        (ast.ast-node-pool-context-install! saved))
      (test.assert-i64-eq child reissued "truncation reissues the same type ID")
      (test.assert-i64-eq
        installed-epoch
        epoch
        "installed aliases and appends preserve the cache epoch")
      (test.assert-true
        (and (not before?) after? (> new-epoch epoch))
        "the reissued type is classified in a new epoch")
      (test.assert-i64-eq
        rebound-epoch
        new-epoch
        "both readers share the new epoch"))))

(cfg
  test
  (test
    splice-resolution-partial-layer-fallback
    (let
      [saved : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 16 16)]
      [_install : unit
        (unsafe
          (ast.ast-node-pool-context-install! pools))]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [ctx : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          pools
          (ci.intern-source-name-session-capture-active-handle)
          job)]
      [a : ast.AstType (Var (ci.intern "WaitingA"))]
      [b : ast.AstType (Var (ci.intern "WaitingB"))]
      [lifetimes : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
      [_add-lifetime : unit
        (ast.ast-lifetime-list-push (&mut lifetimes) (ci.intern "r"))]
      [explicit : ast.AstType
        (ast.ast-ty-var-args (ci.intern "WithLifetime") lifetimes)]
      [triple : ast.AstType (tc_core.tc-fn2 a b a)]
      [wide : ast.AstType (tc_core.tc-fn2 triple triple triple)]
      [oversize : ast.AstType (tc_core.tc-fn2 wide wide wide)]
      [waiting-id : i64 (ci.intern "waiting-function")]
      [wide-id : i64 (ci.intern "overflow-function")]
      [explicit-id : i64 (ci.intern "lifetime-function")]
      [concrete-id : i64 (ci.intern "concrete-function")]
      [base : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job)
            waiting-id
            triple))]
      [top : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit
          (tc_core.tc-bind-id
            (tc_core.tc-bind-id
              (tc_core.tc-bind-id base wide-id oversize)
              explicit-id
              (tc_core.tc-fn2 a explicit b))
            concrete-id
            (tc_core.tc-fn2 a (Var (ci.intern "Expr")) b)))]
      (for [_round (iterator.range 0 4)]
        (tc_core.tc-top-env-resolution-inputs-changed!)
        (tc_core.tc-top-env-reresolve-caches! ctx top)
        (tc_core.tc-top-env-reresolve-caches! ctx top)
        (test.assert-true
          (match (tc_core.tc-lookup-unsafe-key-id top waiting-id)
            [(Ok ty _) (tc_core.tc-type-eq ty triple)]
            [_ false])
          "unchanged base layer")
        (test.assert-true
          (match (tc_core.tc-lookup-unsafe-key-id top wide-id)
            [(Ok ty _) (tc_core.tc-type-eq ty oversize)]
            [_ false])
          "overflow fallback")
        (test.assert-true
          (match (tc_core.tc-lookup-unsafe-key-id top explicit-id)
            [(Ok ty _) (tc_core.tc-type-eq ty (tc_core.tc-fn2 a explicit b))]
            [_ false])
          "explicit lifetime fallback")
        (test.assert-true
          (match (tc_core.tc-lookup-unsafe-key-id top concrete-id)
            [(Ok ty _) (tc_core.tc-type-eq ty (tc_core.tc-fn2 a (Expr) b))]
            [_ false])
          "middle leaf resolved in partial layer"))
      (unsafe
        (ast.ast-node-pool-context-install! saved)))))

(cfg
  test
  (test
    splice-resolution-rebinds-before-new-layer
    (let
      [saved : ast.AstPoolSelection (ast.ast-pool-selection-save)]
      [a : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 16 16)]
      [b : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 16 16)]
      [_install : unit
        (unsafe
          (ast.ast-node-pool-context-install! a))]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [ctx : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          a
          (ci.intern-source-name-session-capture-active-handle)
          job)]
      [child : i64 (ast.ty-node-push (& (Var (ci.intern "Later"))))]
      [peer : i64 (ast.ast-node-pool-context-type-push b (I64))]
      [splice : ast.AstDeclList
        (tc-module-carry-test-decls
          a
          "(define (next-binding) : Later (Later 1))")]
      [name : i64 (ci.intern "next-binding")]
      [env : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job)
            (ci.intern "prior-binding")
            (tc_core.tc-fn0 (Var (ci.intern "Waiting")))))]
      (test.assert-i64-eq child peer "overlap numeric ids")
      (tc_core.tc-top-env-resolution-inputs-changed!)
      (tc_core.tc-top-env-reresolve-caches! ctx env)
      (unsafe
        (ast.ast-node-pool-context-install! b))
      (test.assert-true
        (match (tc_core.tc-resolve-type ctx (Array peer 3))
          [(Array id _) (= id peer)]
          [_ false])
        "concrete in temporary pool")
      (unsafe
        (ast.ast-node-pool-context-install! a))
      (tc_core.tc-top-env-resolution-inputs-changed!)
      (let
        [next : tc_core.TcTypeEnv
          (match (tc_core.tc-extend-top-env-for-splice
            ctx
            env
            (& splice)
            ""
            cbi.compiler-builtin-id-fix-empty)
            [(Ok value) value]
            [(Err message) (io.panic message)])]
        [_check : unit
          (test.assert-true
            (match (tc_core.tc-lookup-unsafe-key-id next name)
              [(Ok (Func _ id) _) (= id child)]
              [_ false])
            "new function initially uses the shared numeric id")]
        [known : tc_core.TcContext
          (tc-checked-nominal-test-context a job "(defstruct Later (x i64))")]
        (tc_core.tc-nominal-owner-cache-reset-for-job! job)
        (tc_core.tc-top-env-resolution-inputs-changed!)
        (tc_core.tc-top-env-reresolve-caches! known next)
        (test.assert-true
          (match (tc_core.tc-lookup-unsafe-key-id next name)
            [(Ok (Func _ id) _)
              (match (ast.ty-node-get id)
                [(Struct _) true]
                [_ false])]
            [_ false])
          "new function must resolve Later after restoring A"))
      (unsafe
        (ast.ast-pool-selection-restore! saved)))))

(cfg
  test
  (test
    splice-resolution-reissued-leaf
    (let
      [saved : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 16 16)]
      [_install : unit
        (unsafe
          (ast.ast-node-pool-context-install! pools))]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [ctx : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          pools
          (ci.intern-source-name-session-capture-active-handle)
          job)]
      [name : i64 (ci.intern "waiting")]
      [child : i64 (ast.ty-node-push (& (Var (ci.intern "Later"))))]
      [env : tc_core.TcTypeEnv
        (tc_core.tc-env-with-cache-layer-over-explicit
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job)
            name
            (tc_core.tc-fn0 (ast.ty-node-get child))))]
      (tc_core.tc-top-env-resolution-inputs-changed!)
      (tc_core.tc-top-env-reresolve-caches! ctx env)
      (tc_core.tc-top-env-resolution-inputs-changed!)
      (tc_core.tc-top-env-reresolve-caches! ctx env)
      (ast.ty-node-pool-truncate! child)
      (test.assert-i64-eq
        child
        (ast.ty-node-push (& (Var (ci.intern "Expr"))))
        "reuse the result type ID in a new revision")
      (tc_core.tc-top-env-resolution-inputs-changed!)
      (tc_core.tc-top-env-reresolve-caches! ctx env)
      (test.assert-true
        (match (tc_core.tc-lookup-unsafe-key-id env name)
          [(Ok (Func _ ret) _)
            (match (ast.ty-node-get ret)
              [(Expr) true]
              [_ false])]
          [_ false])
        "resolve the new leaf at the same slot")
      (unsafe
        (ast.ast-node-pool-context-install! saved)))))

(cfg
  test
  (test
    type-resolution-list-order-and-allocation
    (let
      [installed : ast.AstNodePoolContext
        (if (ast.ast-node-pool-has-active-context?)
          (ast.ast-node-pool-context-active-live)
          (ast.ast-node-pool-context-capture-active))]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 16)]
      [_install : unit
        (unsafe
          (ast.ast-node-pool-context-install! pools))]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [ctx : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          pools
          (ci.intern-source-name-session-capture-active-handle)
          job)]
      [unknown : i64 (ci.intern "UnresolvedListElement")]
      [syntax-name : i64 (ci.intern "Expr")]
      [ids : (Array i64 3)
        (array
          (ast.ast-node-pool-context-type-push pools (I64))
          (ast.ast-node-pool-context-type-push pools (Var syntax-name))
          (ast.ast-node-pool-context-type-push pools (Var unknown)))]
      [widths : (Array i64 6) (array 0 1 2 3 17 256)]
      (for [case-index (iterator.range 0 6)]
        (let
          [count : i64 (array-ref widths case-index)]
          [source : ast.AstTypeList (ast.ast-type-list-with-capacity count)]
          (for [index (iterator.range 0 count)]
            (ast.ast-type-list-push (&mut source) (array-ref ids (% index 3))))
          ;; Prime name/predicate caches so this measures list construction.
          (tc_core.tc-resolve-type-list
            ctx
            (ast.ast-type-list-slice (& source) 0))
          (let
            [input : ast.AstTypeList (ast.ast-type-list-slice (& source) 0)]
            [before : i64 (profile.alloc-total)]
            [resolved : ast.AstTypeList
              (tc_core.tc-resolve-type-list ctx input)]
            [allocated : i64 (- (profile.alloc-total) before)]
            (test.assert-i64-eq
              (ast.ast-type-list-len (& resolved))
              count
              "list width")
            (cfg
              compile-profile
              (begin
                (test.assert-true
                  (<= allocated (+ 32 (* 16 count)))
                  "resolution list storage grows linearly")
                (test.assert-true
                  (if (> count 1)
                    (> allocated 0)
                    (= allocated 0))
                  "allocation counter is live; concrete lists are reused")))
            (for [index (iterator.range 0 count)]
              (test.assert-i64-eq
                (ast.ast-type-list-get (& source) index -1)
                (array-ref ids (% index 3))
                "source list is unchanged")
              (test.assert-true
                (match (ast.ast-node-pool-context-type-get
                  pools
                  (array-ref ids (% index 3)))
                  [(I64) (= (% index 3) 0)]
                  [(Var name)
                    (if (= (% index 3) 1)
                      (= name syntax-name)
                      (and (= (% index 3) 2) (= name unknown)))]
                  [_ false])
                "source child types are unchanged")
              (let
                [ty : ast.AstType
                  (ast.ast-node-pool-context-type-get
                    pools
                    (ast.ast-type-list-get (& resolved) index -1))]
                (test.assert-true
                  (match ty
                    [(I64) (= (% index 3) 0)]
                    [(Expr) (= (% index 3) 1)]
                    [(Var name) (and (= (% index 3) 2) (= name unknown))]
                    [_ false])
                  "concrete, resolved and generic elements keep their order")))
            (let
              [nested : ast.AstType
                (ast.ast-ty-func
                  (ast.ast-type-list-slice (& source) 0)
                  (& (ast.ast-ty-tuple (ast.ast-type-list-slice (& source) 0))))]
              [actual : ast.AstType (tc_core.tc-resolve-type ctx nested)]
              [expected : ast.AstType
                (ast.ast-ty-func
                  (ast.ast-type-list-slice (& resolved) 0)
                  (& (ast.ast-ty-tuple resolved)))]
              (test.assert-true
                (ast.ast-type-eq? actual expected)
                "function arguments and nested tuples use the same resolution")))))
      (unsafe
        (ast.ast-node-pool-context-install! installed)))))

(cfg
  test
  (test
    type-resolution-concrete-fast-path-pool-isolation
    (let
      [installed : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [concrete-pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 4)]
      [compatibility-pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 4 4)]
      [job-state : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [concrete-child : i64
        (ast.ast-node-pool-context-type-push concrete-pools (I64))]
      [concrete-root : ast.AstType (Array concrete-child 3)]
      [unresolved-name : i64 (ci.intern "Expr")]
      ;; Distinct pool layouts keep a wrong-owner id from accidentally naming
      ;; the expected resolved type in the installed compatibility pool.
      [_compatibility-sentinel : i64
        (ast.ast-node-pool-context-type-push compatibility-pools (Struct 701))]
      [unresolved-child : i64
        (ast.ast-node-pool-context-type-push
          compatibility-pools
          (Var unresolved-name))]
      [unresolved-root : ast.AstType (Array unresolved-child 5)]
      [ctx : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          concrete-pools
          (ci.intern-source-name-session-capture-active-handle)
          job-state)]
      [_install-concrete : unit
        (unsafe
          (ast.ast-node-pool-context-install! concrete-pools))]
      [concrete-len-before : i64
        (ast.ast-node-pool-context-type-len concrete-pools)]
      [resolved-primitive : ast.AstType (tc_core.tc-resolve-type ctx (I64))]
      [resolved-nominal : ast.AstType
        (tc_core.tc-resolve-type ctx (Struct 700))]
      [resolved-concrete : ast.AstType
        (tc_core.tc-resolve-type ctx concrete-root)]
      [concrete-unchanged? : bool
        (and
          (match resolved-primitive
            [(I64) true]
            [_ false])
          (match resolved-nominal
            [(Struct name) (= name 700)]
            [_ false])
          (match resolved-concrete
            [(Array child len) (and (= child concrete-child) (= len 3))]
            [_ false])
          (=
            (ast.ast-node-pool-context-type-len concrete-pools)
            concrete-len-before))]
      [_install-compatibility : unit
        (unsafe
          (ast.ast-node-pool-context-install! compatibility-pools))]
      [compatibility-len-before : i64
        (ast.ast-node-pool-context-type-len compatibility-pools)]
      [resolved-unresolved : ast.AstType
        (tc_core.tc-resolve-type ctx unresolved-root)]
      [compatibility-result-ok? : bool
        (match resolved-unresolved
          [(Array child len)
            (and
              (= len 5)
              (match (ast.ast-node-pool-context-type-get
                compatibility-pools
                child)
                [(Expr) true]
                [_ false]))]
          [_ false])]
      [compatibility-list : ast.AstTypeList
        (ast.ast-type-list-cons-id unresolved-child (& (ast.ast-type-list-new)))]
      [resolved-list : ast.AstTypeList
        (tc_core.tc-resolve-type-list ctx compatibility-list)]
      [compatibility-list-ok? : bool
        (and
          (= (ast.ast-type-list-len (& resolved-list)) 1)
          (match (ast.ast-node-pool-context-type-get
            compatibility-pools
            (ast.ast-type-list-get (& resolved-list) 0 -1))
            [(Expr) true]
            [_ false]))]
      [compatibility-len-grew? : bool
        (=
          (ast.ast-node-pool-context-type-len compatibility-pools)
          (+ compatibility-len-before 1))]
      [compatibility-still-installed? : bool
        (ast.ast-node-pool-context-type-installed? (& compatibility-pools))]
      (unsafe
        (ast.ast-node-pool-context-install! installed))
      (cond
        [(not concrete-unchanged?)
          (io.panic
            "typecheck: concrete resolution fast path rebuilt a concrete type")]
        [(not compatibility-result-ok?)
          (io.panic
            "typecheck: concrete resolution fast path changed unresolved output")]
        [(not compatibility-list-ok?)
          (io.panic "typecheck: list resolution read or wrote the wrong pool")]
        [(not compatibility-len-grew?)
          (io.panic
            "typecheck: concrete resolution fast path skipped unresolved rebuild")]
        [(not compatibility-still-installed?)
          (io.panic
            "typecheck: concrete resolution fast path changed the installed pool")]
        [else unit]))))

(cfg
  test
  (test
    agg-scalar-cache-state-isolation
    (let
      [caller : arena.Arena (arena.current)]
      [owner-a : arena.Arena (arena.make)]
      [owner-b : arena.Arena (arena.make)]
      [job-a-address : i64
        (in-arena
          owner-a
          (__tl-project-field (tc_core.tc-job-state-new) address))]
      [job-b-address : i64
        (in-arena
          owner-b
          (__tl-project-field (tc_core.tc-job-state-new) address))]
      [job-a : tc_core.TcJobState (tc_core.TcJobState job-a-address)]
      [job-b : tc_core.TcJobState (tc_core.TcJobState job-b-address)]
      [state-a : tc_core.TcAggScalarCacheState
        (tc_core.tc-job-state-agg-scalar-caches job-a)]
      [state-b : tc_core.TcAggScalarCacheState
        (tc_core.tc-job-state-agg-scalar-caches job-b)]
      [intern-a : ci.InternCompatState (ci.intern-compat-state-new)]
      [intern-b : ci.InternCompatState (ci.intern-compat-state-new)]
      [decoy : ci.InternCompatState (ci.intern-compat-state-new)]
      [installed : ci.InternCompatState (ci.intern-compat-state-capture-active)]
      [table-a : i64 (ci.intern-compat-state-table-id intern-a)]
      [table-b : i64 (ci.intern-compat-state-table-id intern-b)]
      [generation-a : i64 (ci.intern-compat-state-generation intern-a)]
      [generation-b : i64 (ci.intern-compat-state-generation intern-b)]
      [names-a : ci.InternSourceNameSessionHandle
        (ci.intern-source-name-session-handle-from-state (& intern-a))]
      [names-b : ci.InternSourceNameSessionHandle
        (ci.intern-source-name-session-handle-from-state (& intern-b))]
      [initially-lazy? : bool
        (and
          (=
            (array-length
              (tc_core.tc-agg-scalar-cache-state-data state-a).size-cache)
            0)
          (=
            (array-length
              (tc_core.tc-agg-scalar-cache-state-data state-a).align-cache)
            0)
          (=
            (array-length
              (tc_core.tc-agg-scalar-cache-state-data state-a).regwords-cache)
            0)
          (=
            (array-length
              (tc_core.tc-agg-scalar-cache-state-data state-b).size-cache)
            0)
          (=
            (array-length
              (tc_core.tc-agg-scalar-cache-state-data state-b).align-cache)
            0)
          (=
            (array-length
              (tc_core.tc-agg-scalar-cache-state-data state-b).regwords-cache)
            0))]
      [scratch : arena.Arena (arena.make)]
      (unsafe
        (arena.set! scratch))
      (tc_core.tc-agg-size-cache-storage-ensure-for-job! job-a)
      (tc_core.tc-agg-align-cache-storage-ensure-for-job! job-a)
      (tc_core.tc-agg-regwords-cache-storage-ensure-for-job! job-a)
      (tc_core.tc-agg-size-cache-storage-ensure-for-job! job-b)
      (tc_core.tc-agg-align-cache-storage-ensure-for-job! job-b)
      (tc_core.tc-agg-regwords-cache-storage-ensure-for-job! job-b)
      (let
        [restored-scratch? : bool (arena.eq? (arena.current) scratch)]
        (unsafe
          (arena.set! caller))
        (unsafe
          (arena.destroy scratch))
        (tc_core.tc-agg-size-cache-ensure-for-state! state-a names-a)
        (tc_core.tc-agg-align-cache-ensure-for-state! state-a names-a)
        (tc_core.tc-agg-regwords-cache-ensure-for-state! state-a names-a)
        (tc_core.tc-agg-size-cache-ensure-for-state! state-b names-b)
        (tc_core.tc-agg-align-cache-ensure-for-state! state-b names-b)
        (tc_core.tc-agg-regwords-cache-ensure-for-state! state-b names-b)
        (let
          [data-a : tc_core.TcAggScalarCacheStateData
            (tc_core.tc-agg-scalar-cache-state-data state-a)]
          [data-b : tc_core.TcAggScalarCacheStateData
            (tc_core.tc-agg-scalar-cache-state-data state-b)]
          ;; Fill as the cached queries do: write the slot, then log it.
          (set! (array-ref data-a.size-cache 17) 9)
          (tc_core.tc-agg-scalar-cache-note-filled! (&mut data-a.size-cache) 17)
          (set! (array-ref data-a.align-cache 17) 5)
          (tc_core.tc-agg-scalar-cache-note-filled!
            (&mut data-a.align-cache)
            17)
          (set! (array-ref data-a.regwords-cache 17) 3)
          (tc_core.tc-agg-scalar-cache-note-filled!
            (&mut data-a.regwords-cache)
            17)
          (set! (array-ref data-b.size-cache 17) 33)
          (tc_core.tc-agg-scalar-cache-note-filled! (&mut data-b.size-cache) 17)
          (set! (array-ref data-b.align-cache 17) 17)
          (tc_core.tc-agg-scalar-cache-note-filled!
            (&mut data-b.align-cache)
            17)
          (set! (array-ref data-b.regwords-cache 17) 2)
          (tc_core.tc-agg-scalar-cache-note-filled!
            (&mut data-b.regwords-cache)
            17)
          (ci.intern-compat-state-install! decoy)
          (tc_core.tc-agg-caches-reset-for-job! job-a)
          (tc_core.tc-agg-size-cache-ensure-for-state! state-a names-a)
          (tc_core.tc-agg-align-cache-ensure-for-state! state-a names-a)
          (tc_core.tc-agg-regwords-cache-ensure-for-state! state-a names-a)
          (let
            [reset-a : tc_core.TcAggScalarCacheStateData
              (tc_core.tc-agg-scalar-cache-state-data state-a)]
            [intact-b : tc_core.TcAggScalarCacheStateData
              (tc_core.tc-agg-scalar-cache-state-data state-b)]
            [isolated? : bool
              (and
                (= (array-ref reset-a.size-cache 17) 0)
                (= (array-ref reset-a.align-cache 17) 0)
                (= (array-ref reset-a.regwords-cache 17) 0)
                (= (array-ref intact-b.size-cache 17) 33)
                (= (array-ref intact-b.align-cache 17) 17)
                (= (array-ref intact-b.regwords-cache 17) 2)
                (= intact-b.size-intern-table-id table-b)
                (= intact-b.size-intern-generation generation-b)
                (= intact-b.align-intern-table-id table-b)
                (= intact-b.align-intern-generation generation-b)
                (= intact-b.regwords-intern-table-id table-b)
                (= intact-b.regwords-intern-generation generation-b))]
            (unsafe
              (arena.destroy owner-a))
            (let
              [after-a-destroy : tc_core.TcAggScalarCacheStateData
                (tc_core.tc-agg-scalar-cache-state-data state-b)]
              [b-survived? : bool
                (and
                  (= (array-ref after-a-destroy.size-cache 17) 33)
                  (= (array-ref after-a-destroy.align-cache 17) 17)
                  (= (array-ref after-a-destroy.regwords-cache 17) 2))]
              (ci.intern-compat-state-install! installed)
              (unsafe
                (arena.destroy owner-b))
              (if (and
                initially-lazy?
                restored-scratch?
                isolated?
                b-survived?
                (not (= table-a table-b)))
                unit
                (io.panic
                  "typecheck: aggregate scalar cache state isolation failed")))))))))

;; Same numeric importer/alias IDs belong to different intern owners here.
;; Allocate both tables while an unrelated scratch arena is active, then prove
;; that A-only reset and generation invalidation leave B's lookup and counters
;; intact after that scratch arena has been destroyed.
(cfg
  test
  (test
    lazy-import-state-isolation
    (let
      [caller : arena.Arena (arena.current)]
      [installed-table-id : i64 (ci.intern-active-table-id)]
      [installed-generation : i64 (ci.intern-generation)]
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-a : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job-a)]
      [state-b : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job-b)]
      [intern-a : ci.InternCompatState (ci.intern-compat-state-new)]
      [intern-b : ci.InternCompatState (ci.intern-compat-state-new)]
      [importer-a : i64
        (ci.intern-compat-state-intern (&mut intern-a) "importer")]
      [alias-a : i64 (ci.intern-compat-state-intern (&mut intern-a) "alias")]
      [target-a : i64
        (ci.intern-compat-state-intern (&mut intern-a) "target-a")]
      [importer-b : i64
        (ci.intern-compat-state-intern (&mut intern-b) "importer")]
      [alias-b : i64 (ci.intern-compat-state-intern (&mut intern-b) "alias")]
      [_filler-b : i64 (ci.intern-compat-state-intern (&mut intern-b) "filler")]
      [target-b : i64
        (ci.intern-compat-state-intern (&mut intern-b) "target-b")]
      [_bind-a : unit
        (tc_core.tc-macro-state-bind-source-names!
          state-a
          (ci.intern-source-name-session-handle-from-state intern-a))]
      [_bind-b : unit
        (tc_core.tc-macro-state-bind-source-names!
          state-b
          (ci.intern-source-name-session-handle-from-state intern-b))]
      [initially-lazy? : bool
        (and
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-lazy-import)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-lazy-import)
            0))]
      [scratch : arena.Arena (arena.make)]
      (unsafe
        (arena.set! scratch))
      (tc_core.tc-lazy-import-stub-record-for-job!
        job-a
        importer-a
        alias-a
        target-a
        true)
      (tc_core.tc-lazy-import-summary-macro-force-record-for-state! state-a)
      (tc_core.tc-lazy-import-summary-macro-force-record-for-state! state-a)
      (tc_core.tc-lazy-import-stub-record-for-job!
        job-b
        importer-b
        alias-b
        target-b
        false)
      (tc_core.tc-lazy-import-summary-macro-force-record-for-state! state-b)
      (unsafe
        (arena.set! caller))
      (unsafe
        (arena.destroy scratch))
      (let
        [lazy-a : tc_core.TcLazyImportState
          (tc_core.tc-job-state-lazy-import job-a)]
        [lazy-b : tc_core.TcLazyImportState
          (tc_core.tc-job-state-lazy-import job-b)]
        [data-a : tc_core.TcLazyImportStateData
          (tc_core.tc-lazy-import-state-data lazy-a)]
        [data-b : tc_core.TcLazyImportStateData
          (tc_core.tc-lazy-import-state-data lazy-b)]
        [before-reset? : bool
          (and
            initially-lazy?
            (not (= lazy-a.address lazy-b.address))
            (=
              (array-length data-a.index-slots)
              tc_core.tc-lazy-import-stub-capacity)
            (=
              (array-length data-b.index-slots)
              tc_core.tc-lazy-import-stub-capacity)
            (= importer-a importer-b)
            (= alias-a alias-b)
            (not (= target-a target-b))
            (= (tc_core.tc-lazy-import-stub-count-for-state state-a) 1)
            (= (tc_core.tc-lazy-import-stub-count-for-state state-b) 1)
            (= (tc-lazy-import-summary-backed-stub-count-for-state state-a) 1)
            (= (tc-lazy-import-summary-backed-stub-count-for-state state-b) 0)
            (=
              (tc_core.tc-lazy-import-summary-macro-force-count-for-state
                state-a)
              2)
            (=
              (tc_core.tc-lazy-import-summary-macro-force-count-for-state
                state-b)
              1)
            (match (tc_core.tc-lazy-import-stub-target-id-for-state
              state-a
              importer-a
              alias-a)
              [(Some target) (= target target-a)]
              [(No) false])
            (match (tc_core.tc-lazy-import-stub-target-id-for-state
              state-b
              importer-b
              alias-b)
              [(Some target) (= target target-b)]
              [(No) false]))]
        (tc_core.tc-lazy-import-stubs-reset-for-job! job-a)
        (let
          [a-reset-b-intact? : bool
            (and
              (= (tc_core.tc-lazy-import-stub-count-for-state state-a) 0)
              (= (tc-lazy-import-summary-backed-stub-count-for-state state-a) 0)
              (=
                (tc_core.tc-lazy-import-summary-macro-force-count-for-state
                  state-a)
                0)
              (match (tc_core.tc-lazy-import-stub-target-id-for-state
                state-a
                importer-a
                alias-a)
                [(Some _) false]
                [(No) true])
              (= (tc_core.tc-lazy-import-stub-count-for-state state-b) 1)
              (=
                (tc_core.tc-lazy-import-summary-macro-force-count-for-state
                  state-b)
                1)
              (match (tc_core.tc-lazy-import-stub-target-id-for-state
                state-b
                importer-b
                alias-b)
                [(Some target) (= target target-b)]
                [(No) false]))]
          (tc_core.tc-lazy-import-stub-record-for-job!
            job-a
            importer-a
            alias-a
            target-a
            false)
          (ci.intern-compat-state-reset! (&mut intern-a))
          (tc_core.tc-macro-state-bind-source-names!
            state-a
            (ci.intern-source-name-session-handle-from-state intern-a))
          (if (and
            before-reset?
            a-reset-b-intact?
            (= (tc_core.tc-lazy-import-stub-count-for-state state-a) 0)
            (= (tc_core.tc-lazy-import-stub-count-for-state state-b) 1)
            (= (ci.intern-active-table-id) installed-table-id)
            (= (ci.intern-generation) installed-generation))
            unit
            (io.panic "typecheck: lazy import state isolation failed")))))))

;; Deterministic A/B interleaving probe for the job-owned macro and CTFE state.
;; It exercises independent writes, A-only resets, and lazy table allocation
;; without relying on an active-state selector.
(cfg
  test
  (define (tc-macro-state-isolation-ok?) : bool
    (let
      [_installed-ready : unit
        (if (= (ci.intern-generation) 0)
          (ci.intern-reset!)
          unit)]
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-a : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job-a)]
      [state-b : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job-b)]
      [installed-table-id : i64 (ci.intern-active-table-id)]
      [installed-generation : i64 (ci.intern-generation)]
      [intern-a : ci.InternCompatState (ci.intern-compat-state-new)]
      [intern-b : ci.InternCompatState (ci.intern-compat-state-new)]
      [module-id-a : i64
        (ci.intern-compat-state-intern (&mut intern-a) "same-module")]
      [name-id-a : i64
        (ci.intern-compat-state-intern (&mut intern-a) "same-name")]
      [module-id-b : i64
        (ci.intern-compat-state-intern (&mut intern-b) "same-module")]
      [name-id-b : i64
        (ci.intern-compat-state-intern (&mut intern-b) "same-name")]
      [source-names-a : ci.InternSourceNameSessionHandle
        (ci.intern-source-name-session-handle-from-state intern-a)]
      [source-names-b : ci.InternSourceNameSessionHandle
        (ci.intern-source-name-session-handle-from-state intern-b)]
      [installed-generated-identity-before : i64
        (match (ci.intern-generated-canonical-lookup
          "tc-macro-state-isolation-owner-only")
          [(InternLookupFound id) (+ id 1)]
          [(InternLookupMissing) 0])]
      [initially-lazy? : bool
        (and
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-walk)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-abstract)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-identity)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-generated-decls)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-surface-call)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-a
              tc_core.tc-macro-state-slot-import-index)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-walk)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-abstract)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-identity)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-generated-decls)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-surface-call)
            0)
          (=
            (tc_core.tc-macro-state-slot-address
              state-b
              tc_core.tc-macro-state-slot-import-index)
            0))]
      [ok : bool initially-lazy?]
      (tc_core.tc-macro-state-bind-source-names! state-a source-names-a)
      (tc_core.tc-macro-state-bind-source-names! state-b source-names-b)
      (let
        [journal-mark-a : i64 (tc_core.tc-dotted-macro-journal-start! state-a)]
        [journal-mark-b : i64 (tc_core.tc-dotted-macro-journal-start! state-b)]
        (tc_core.tc-dotted-macro-journal-restore-to! state-a journal-mark-a)
        (set!
          ok
          (and
            ok
            (= journal-mark-a 0)
            (= journal-mark-b 0)
            (= (tc-macro-walk-field state-a dotted-macro-journal-depth) 0)
            (= (tc-macro-walk-field state-b dotted-macro-journal-depth) 1)))
        (tc_core.tc-dotted-macro-journal-restore-to! state-b journal-mark-b))
      (set!
        ok
        (and
          ok
          (= module-id-a module-id-b)
          (= name-id-a name-id-b)
          (not
            (=
              (ci.intern-compat-state-table-id intern-a)
              (ci.intern-compat-state-table-id intern-b)))))
      ;; Interleave live-walk state and dense hygiene environments.
      (tc-macro-walk-set! state-a macro-expand-active-module "isolation-a")
      (tc-macro-walk-set! state-b macro-expand-active-module "isolation-b")
      (tc_core.macro-hygiene-env-root-begin! state-a)
      (tc_core.macro-hygiene-env-root-begin! state-b)
      (let
        [env-a : tc_core.MacroHygieneEnv
          (tc_core.macro-hygiene-env-bind-raw
            (tc_core.macro-hygiene-env-empty
              state-a
              (ast.ast-node-pool-compat-context-current))
            71
            81)]
        [env-b : tc_core.MacroHygieneEnv
          (tc_core.macro-hygiene-env-bind-raw
            (tc_core.macro-hygiene-env-empty
              state-b
              (ast.ast-node-pool-compat-context-current))
            71
            91)]
        (set!
          ok
          (and
            ok
            (match (tc_core.macro-hygiene-env-lookup env-a 71)
              [(Some value) (= value 81)]
              [_ false])
            (match (tc_core.macro-hygiene-env-lookup env-b 71)
              [(Some value) (= value 91)]
              [_ false])))
        (tc_core.macro-hygiene-env-root-finish! state-a)
        (tc_core.macro-hygiene-env-root-finish! state-b))
      ;; Interleave the large lazy import and surface memo tables.
      (tc_core.macro-unqualified-import-cache-ensure! state-a)
      (tc_core.macro-unqualified-import-cache-put!
        state-a
        module-id-a
        name-id-a
        301)
      (tc_core.macro-unqualified-import-cache-ensure! state-b)
      (tc_core.macro-unqualified-import-cache-put!
        state-b
        module-id-b
        name-id-b
        401)
      (tc_core.macro-alias-cache-ensure! state-a)
      (tc_core.macro-alias-cache-put! state-a module-id-a name-id-a 302)
      (tc_core.macro-alias-cache-ensure! state-b)
      (tc_core.macro-alias-cache-put! state-b module-id-b name-id-b 402)
      (tc_core.macro-flat-import-target-cache-ensure! state-a)
      (tc_core.macro-flat-import-target-cache-put!
        state-a
        module-id-a
        (tc_core.macro-flat-import-target-list-add
          (tc_core.macro-flat-import-target-list-empty)
          303))
      (tc_core.macro-flat-import-target-cache-ensure! state-b)
      (tc_core.macro-flat-import-target-cache-put!
        state-b
        module-id-b
        (tc_core.macro-flat-import-target-list-add
          (tc_core.macro-flat-import-target-list-empty)
          403))
      (tc_core.macro-surface-call-decl-cache-ensure! state-a)
      (tc_core.macro-surface-call-decl-cache-put! state-a 501 601 (No))
      (tc_core.macro-surface-call-decl-cache-ensure! state-b)
      (tc_core.macro-surface-call-decl-cache-put! state-b 501 601 (No))
      (set!
        ok
        (and
          ok
          (=
            (tc_core.macro-unqualified-import-cache-get
              state-a
              module-id-a
              name-id-a)
            301)
          (=
            (tc_core.macro-unqualified-import-cache-get
              state-b
              module-id-b
              name-id-b)
            401)
          (= (tc_core.macro-alias-cache-get state-a module-id-a name-id-a) 302)
          (= (tc_core.macro-alias-cache-get state-b module-id-b name-id-b) 402)
          (match (tc_core.macro-flat-import-target-cache-get
            state-a
            module-id-a)
            [(Hit targets)
              (and (= targets.len 1) (= (array-ref targets.slots 0) 303))]
            [_ false])
          (match (tc_core.macro-flat-import-target-cache-get
            state-b
            module-id-b)
            [(Hit targets)
              (and (= targets.len 1) (= (array-ref targets.slots 0) 403))]
            [_ false])
          (match (tc_core.macro-surface-call-decl-cache-get state-a 501 601)
            [(Hit (No)) true]
            [_ false])
          (match (tc_core.macro-surface-call-decl-cache-get state-b 501 601)
            [(Hit (No)) true]
            [_ false])))
      ;; Interleave generated-declaration and generated-module memos.
      (tc_core.macro-generated-decls-memo-put!
        state-a
        0
        "tc-macro-state-isolation"
        (ast.ast-decl-list-new)
        0)
      (tc_core.macro-generated-decls-memo-put!
        state-b
        0
        "tc-macro-state-isolation"
        (ast.ast-decl-list-new)
        0)
      (tc_core.macro-generated-module-memo-put!
        state-a
        "tc-macro-state-isolation-module"
        901
        (ast.ast-decl-list-new)
        (ast.ast-decl-list-new)
        "isolation-generator-a"
        "isolation-a.tl")
      (tc_core.macro-generated-module-memo-put!
        state-b
        "tc-macro-state-isolation-module"
        902
        (ast.ast-decl-list-new)
        (ast.ast-decl-list-new)
        "isolation-generator-b"
        "isolation-b.tl")
      (tc_core.tc-macro-identity-intern-for-state
        state-a
        "tc-macro-state-isolation-owner-only")
      (set!
        ok
        (and
          ok
          (>=
            (tc_core.tc-macro-identity-lookup-for-state
              state-a
              "tc-macro-state-isolation-owner-only")
            0)
          (<
            (tc_core.tc-macro-identity-lookup-for-state
              state-b
              "tc-macro-state-isolation-owner-only")
            0)
          (=
            (tc_core.tc-macro-identity-lookup-for-state
              state-a
              "tc-macro-state-isolation")
            (tc_core.tc-macro-identity-lookup-for-state
              state-b
              "tc-macro-state-isolation"))))
      (set!
        ok
        (and
          ok
          (match (tc_core.macro-generated-decls-memo-get
            state-a
            0
            "tc-macro-state-isolation")
            [(Some decls _) (= (ast.ast-decl-list-len (& decls)) 0)]
            [_ false])
          (match (tc_core.macro-generated-decls-memo-get
            state-b
            0
            "tc-macro-state-isolation")
            [(Some decls _) (= (ast.ast-decl-list-len (& decls)) 0)]
            [_ false])
          (match (tc_core.macro-generated-module-memo-get-catalog
            state-a
            "tc-macro-state-isolation-module")
            [(Catalog target _ _ _ _ _) (= target 901)]
            [_ false])
          (match (tc_core.macro-generated-module-memo-get-catalog
            state-b
            "tc-macro-state-isolation-module")
            [(Catalog target _ _ _ _ _) (= target 902)]
            [_ false])))
      ;; Independent live-symbol generations and declaration/splice rings must
      ;; survive another job's reset and destroy cadence.
      (let
        [empty-program : ast.AstProgram
          (ast.ast-program (ast.ast-decl-list-new))]
        [empty-paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
        [symbols-a : csym.ResultCompilerSymbols
          (tc_core.macro-live-symbols-build-fresh
            state-a
            empty-program
            empty-paths)]
        [symbols-a-rebuild : csym.ResultCompilerSymbols
          (tc_core.macro-live-symbols-build-fresh
            state-a
            empty-program
            empty-paths)]
        [_reclaim-a-symbols : unit
          (tc_core.macro-live-symbols-reclaim-retired! state-a)]
        [a-rebuild-reclaimed? : bool
          (and
            (tc-macro-walk-field state-a macro-live-symbols-ready)
            (= (tc-macro-walk-field state-a macro-live-symbols-retired-arena) 0))]
        [symbols-b : csym.ResultCompilerSymbols
          (tc_core.macro-live-symbols-build-fresh
            state-b
            empty-program
            empty-paths)]
        [symbols-b-arena : i64
          (tc-macro-walk-field state-b macro-live-symbols-arena)]
        [symbols-b-reused : csym.ResultCompilerSymbols
          (tc_core.macro-live-symbols-build-or-reuse!
            state-b
            empty-program
            empty-paths)]
        [decl-arena-a : i64 (tc_core.macro-decl-generation-enter! state-a)]
        [decl-arena-a-same : i64 (tc_core.macro-decl-generation-enter! state-a)]
        [decl-arena-a-next : i64 (tc_core.macro-decl-generation-enter! state-a)]
        ;; A rotation rewinds the job's one declaration arena; it maps no
        ;; new one.
        [a-decl-rotation-reclaimed? : bool
          (and
            (= decl-arena-a decl-arena-a-same)
            (= decl-arena-a decl-arena-a-next)
            (=
              (tc-macro-walk-field state-a macro-decl-generation-arena)
              decl-arena-a-next)
            (=
              (tc-macro-walk-field state-a macro-decl-generation-retired-arena)
              0))]
        [decl-arena-b : i64 (tc_core.macro-decl-generation-enter! state-b)]
        [splice-arena-a : i64 (tc_core.macro-splice-generation-enter! state-a)]
        [splice-arena-a-next : i64
          (tc_core.macro-splice-generation-enter! state-a)]
        [splice-arena-a-third : i64
          (tc_core.macro-splice-generation-enter! state-a)]
        ;; The third splice rewinds the generation two behind it.
        [a-splice-ring-ok? : bool
          (and
            (not (= splice-arena-a splice-arena-a-next))
            (not (= splice-arena-a-next splice-arena-a-third))
            (= splice-arena-a splice-arena-a-third)
            (=
              (tc-macro-walk-field state-a macro-splice-generation-arena)
              splice-arena-a-third)
            (=
              (tc-macro-walk-field
                state-a
                macro-splice-generation-retired-arena)
              splice-arena-a-next))]
        [splice-arena-b : i64 (tc_core.macro-splice-generation-enter! state-b)]
        [enclosing : i64 (arena.tl_arena_current)]
        [_switch-b : unit
          (unsafe
            (arena.tl_arena_set decl-arena-b))]
        [job-b-generation-text : String "job-b-generation"]
        [owned-by-b : String (string.copy (& job-b-generation-text))]
        [_restore : unit
          (unsafe
            (arena.tl_arena_set enclosing))]
        (tc_core.macro-live-symbols-clear! state-a)
        (tc_core.macro-decl-generations-release! state-a)
        (set!
          ok
          (and
            ok
            (match symbols-a
              [(Ok _) true]
              [_ false])
            (match symbols-a-rebuild
              [(Ok _) true]
              [_ false])
            (match symbols-b
              [(Ok _) true]
              [_ false])
            (match symbols-b-reused
              [(Ok _) true]
              [_ false])
            a-rebuild-reclaimed?
            a-decl-rotation-reclaimed?
            a-splice-ring-ok?
            (=
              (tc-macro-walk-field state-b macro-live-symbols-arena)
              symbols-b-arena)
            (not (= decl-arena-a-next decl-arena-b))
            (not (= splice-arena-a-next splice-arena-b))
            (not (= splice-arena-a-third splice-arena-b))
            (=
              (tc-macro-walk-field state-b macro-decl-generation-arena)
              decl-arena-b)
            (=
              (tc-macro-walk-field state-b macro-splice-generation-arena)
              splice-arena-b)
            (tc-macro-walk-field state-b macro-live-symbols-ready)
            (string.eq owned-by-b "job-b-generation"))))
      ;; CTFE result markers and export maps share the same job capability.
      (ctfe_support.ctfe-module-macro-export-reset-for-state!
        (tc_core.tc-macro-ctfe-state state-a))
      (ctfe_support.ctfe-module-macro-export-reset-for-state!
        (tc_core.tc-macro-ctfe-state state-b))
      (ctfe_support.ctfe-module-macro-export-add-id-for-state!
        (tc_core.tc-macro-ctfe-state state-a)
        701
        801)
      (ctfe_support.ctfe-module-macro-export-add-id-for-state!
        (tc_core.tc-macro-ctfe-state state-b)
        702
        802)
      (ctfe_support.ctfe-result-hygiene-free-note-for-state!
        (tc_core.tc-macro-ctfe-state state-a)
        17)
      (ctfe_support.ctfe-result-hygiene-free-reset-for-state!
        (tc_core.tc-macro-ctfe-state state-b))
      (let
        [failed-env : ctfe_support.CtfeEnv
          (ctfe_support.ctfe-env-empty-with-pools-and-source-names-and-macro-state
            (ast.ast-node-pool-context-capture-active)
            source-names-a
            (tc_core.tc-macro-ctfe-state state-a))]
        [failed : ctfe_support.ResultCtfe
          (ctfe_support.compiler-ctfe-eval
            (& (Literal (Float "not-a-float")))
            failed-env
            8)]
        (set!
          ok
          (and
            ok
            (match failed
              [(Err _) true]
              [_ false]))))
      (set!
        ok
        (and
          ok
          (ctfe_support.ctfe-module-macro-export-id-for-state?
            (tc_core.tc-macro-ctfe-state state-a)
            701
            801)
          (not
            (ctfe_support.ctfe-module-macro-export-id-for-state?
              (tc_core.tc-macro-ctfe-state state-b)
              701
              801))
          (=
            (ctfe_support.ctfe-result-hygiene-free-node-id-for-state
              (tc_core.tc-macro-ctfe-state state-a))
            17)
          (=
            (ctfe_support.ctfe-result-hygiene-free-node-id-for-state
              (tc_core.tc-macro-ctfe-state state-b))
            -1)))
      ;; Reset only A. B's import, surface, generated memo, live walk, and
      ;; CTFE export must all remain intact.
      (tc_core.macro-alias-derived-cache-reset-for-state! state-a)
      (tc_core.macro-generated-module-memo-reset! state-a)
      (tc_core.macro-generated-decls-memo-reset! state-a)
      (tc_core.tc-macro-identity-reset-for-state! state-a)
      (ctfe_support.ctfe-module-macro-export-reset-for-state!
        (tc_core.tc-macro-ctfe-state state-a))
      (tc_core.macro-unqualified-import-cache-ensure! state-a)
      (tc_core.macro-alias-cache-ensure! state-a)
      (tc_core.macro-flat-import-target-cache-ensure! state-a)
      (tc_core.macro-surface-call-decl-cache-ensure! state-a)
      (set!
        ok
        (and
          ok
          (=
            (tc_core.macro-unqualified-import-cache-get
              state-a
              module-id-a
              name-id-a)
            -2)
          (=
            (tc_core.macro-unqualified-import-cache-get
              state-b
              module-id-b
              name-id-b)
            401)
          (= (tc_core.macro-alias-cache-get state-a module-id-a name-id-a) -2)
          (= (tc_core.macro-alias-cache-get state-b module-id-b name-id-b) 402)
          (match (tc_core.macro-flat-import-target-cache-get
            state-a
            module-id-a)
            [(Missing) true]
            [_ false])
          (match (tc_core.macro-flat-import-target-cache-get
            state-b
            module-id-b)
            [(Hit targets)
              (and (= targets.len 1) (= (array-ref targets.slots 0) 403))]
            [_ false])
          (match (tc_core.macro-surface-call-decl-cache-get state-a 501 601)
            [(Miss) true]
            [_ false])
          (match (tc_core.macro-surface-call-decl-cache-get state-b 501 601)
            [(Hit (No)) true]
            [_ false])
          (match (tc_core.macro-generated-decls-memo-get
            state-b
            0
            "tc-macro-state-isolation")
            [(Some decls _) (= (ast.ast-decl-list-len (& decls)) 0)]
            [_ false])
          (match (tc_core.macro-generated-module-memo-get-catalog
            state-a
            "tc-macro-state-isolation-module")
            [(Empty) true]
            [_ false])
          (match (tc_core.macro-generated-module-memo-get-catalog
            state-b
            "tc-macro-state-isolation-module")
            [(Catalog target _ _ _ _ _) (= target 902)]
            [_ false])
          (string.eq
            (tc-macro-walk-field state-a macro-expand-active-module)
            "isolation-a")
          (string.eq
            (tc-macro-walk-field state-b macro-expand-active-module)
            "isolation-b")
          (ctfe_support.ctfe-module-macro-export-id-for-state?
            (tc_core.tc-macro-ctfe-state state-b)
            702
            802)
          (not
            (ctfe_support.ctfe-module-macro-export-id-for-state?
              (tc_core.tc-macro-ctfe-state state-a)
              701
              801))
          (<
            (tc_core.tc-macro-identity-lookup-for-state
              state-a
              "tc-macro-state-isolation-owner-only")
            0)
          (>=
            (tc_core.tc-macro-identity-lookup-for-state
              state-b
              "tc-macro-state-isolation")
            0)
          (=
            (match (ci.intern-generated-canonical-lookup
              "tc-macro-state-isolation-owner-only")
              [(InternLookupFound id) (+ id 1)]
              [(InternLookupMissing) 0])
            installed-generated-identity-before)
          (= (ci.intern-active-table-id) installed-table-id)
          (= (ci.intern-generation) installed-generation)))
      (tc_core.macro-live-symbols-clear! state-b)
      (tc_core.macro-decl-generations-release! state-b)
      ok)))

(test
  tc-expr-discarding-errors-balances-its-scope
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [missing : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (Var (ci.intern "tc-discarding-scope-missing-name")))]
    [literal : i64
      (ast.ast-node-pool-context-expr-push pools (Literal (Bool true)))]
    [ctx : tc_core.TcContext (tc-literal-pool-test-context pools)]
    [env : tc_core.TcTypeEnv (tc_core.tc-type-env-new)]
    [saved : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [failed? : bool
      (match (tc_core.tc-expr-discarding-errors
        ctx
        env
        (tc_core.tc-context-expr-get ctx missing))
        [(Err _) true]
        [(Ok _) false])]
    [after-error : i64 (tc_core.tc-unbound-suggestion-suppress-depth env)]
    [succeeded? : bool
      (match (tc_core.tc-expr-discarding-errors
        ctx
        env
        (tc_core.tc-context-expr-get ctx literal))
        [(Ok ty) (tc_core.tc-type-eq ty (Bool))]
        [(Err _) false])]
    [after-success : i64 (tc_core.tc-unbound-suggestion-suppress-depth env)]
    (unsafe
      (ast.ast-node-pool-context-install! saved))
    (unless
      (and failed? succeeded? (= after-error 0) (= after-success 0))
      (io.panic
        "typecheck: discarded-error probe left its suggestion scope open"))))

(cfg
  test
  (test
    compiler-typecheck-embedded-provenance-job-isolation
    (let
      [left : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new))]
      [right : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new))]
      [left-module : String "stdlib.state_a"]
      [right-module : String "stdlib.state_b"]
      [left-ids : sym_i64_env.SymI64Env
        (sym_i64_env.sym-i64-bind-id
          (sym_i64_env.sym-i64-empty)
          (ci.intern (string.copy left-module))
          1)]
      [right-ids : sym_i64_env.SymI64Env
        (sym_i64_env.sym-i64-bind-id
          (sym_i64_env.sym-i64-empty)
          (ci.intern (string.copy right-module))
          1)]
      (tc-macro-walk-set! left macro-expand-stdlib-tlci-module-ids left-ids)
      (tc-macro-walk-set! right macro-expand-stdlib-tlci-module-ids right-ids)
      (tc-macro-walk-set!
        right
        macro-expand-stdlib-tlci-module-ids
        (sym_i64_env.sym-i64-empty))
      (test.assert-true
        (tc_core.macro-expand-stdlib-tlci-module-id?
          left
          (string.copy left-module))
        "right provenance reset preserves left snapshot")
      (test.assert-false
        (tc_core.macro-expand-stdlib-tlci-module-id?
          left
          (string.copy right-module))
        "left snapshot does not trust right module")
      (test.assert-false
        (tc_core.macro-expand-stdlib-tlci-module-id?
          right
          (string.copy right-module))
        "right provenance reset is job-local"))))

(test
  tc-noninstalling-expression-walk-pool-isolation
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [literal-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Literal (Int 7 "7")))]
    [macro-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (Literal (Int 8 "8")))]
    [literal-b : i64
      (ast.ast-node-pool-context-expr-push
        pools-b
        (Unsafe (ast.ast-expr-list-new)))]
    [macro-b : i64 (ast.ast-node-pool-context-expr-push pools-b (Quasiquote 0))]
    [ctx-a : tc_core.TcContext
      (tc_core.tc-context-new
        (ast.ast-program (ast.ast-decl-list-new))
        (csym.compiler-symbols-empty)
        (csym.compiler-registries-empty)
        ""
        cbi.compiler-builtin-id-fix-empty
        pools-a)]
    [_install-decoy : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools-b))]
    [expr-bases-a : i64 (tc_core.tc-context-expr-bases ctx-a)]
    [expr-bases-b : i64
      (ast.ast-node-pool-context-expr-segment-bases (& pools-b))]
    [env : tc_core.TcTypeEnv (tc_core.tc-type-env-new)]
    [decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [spanned-literal-a : i64
      (ast.ast-expr-source-view-with-pools
        pools-a
        literal-a
        (ast.ast-source-span 1 1 1 2))]
    [spanned-literal-b : i64
      (ast.ast-expr-source-view-with-pools
        pools-b
        literal-b
        (ast.ast-source-span 1 1 1 2))]
    [literal-a-ok? : bool
      (match (tc_core.tc-integer-literal-expr-id-with-expected-with-pools
        ctx-a
        (& pools-a)
        spanned-literal-a
        (I64))
        [(Ok (I64)) true]
        [_ false])]
    [literal-b-differs? : bool
      (match (tc_core.tc-integer-literal-expr-id-with-expected-with-pools
        ctx-a
        (& pools-b)
        spanned-literal-b
        (I64))
        [(Ok (I32)) true]
        [_ false])]
    [purity-a-ok? : bool
      (match (tc_core.tc-comptime-purity-node-mode
        ctx-a
        expr-bases-a
        env
        Nil
        Nil
        Nil
        false
        literal-a)
        [(Ok) true]
        [_ false])]
    [purity-b-differs? : bool
      (match (tc_core.tc-comptime-purity-node-mode
        ctx-a
        expr-bases-b
        env
        Nil
        Nil
        Nil
        false
        literal-b)
        [(Err _) true]
        [_ false])]
    [macro-a-ok? : bool
      (not
        (tc_core.macro-node-uses-macro?
          ctx-a
          expr-bases-a
          (ast.clone-ast-decl-list (& decls))
          macro-a))]
    [macro-b-differs? : bool
      (tc_core.macro-node-uses-macro? ctx-a expr-bases-b decls macro-b)]
    [decoy-still-installed? : bool
      (ast.ast-node-pool-context-expr-installed? pools-b)]
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if (and
      (= literal-a literal-b)
      (= macro-a macro-b)
      literal-a-ok?
      literal-b-differs?
      purity-a-ok?
      purity-b-differs?
      macro-a-ok?
      macro-b-differs?
      decoy-still-installed?)
      unit
      (io.panic
        "typecheck: noninstalling expression walk pool isolation failed"))))

;; Compatibility entry point for focused callers that construct generated
;; declarations without a distinct physical provenance lane.
(define (macro-materialize-generated-import
  [load-state : (& load-state cload.CompilerLoadSessionState)]
  [decl : (& ast.AstDecl)]
  [decl-path : (& str)]
  [decl-owner-id : i64]
  [module : String]
  [module-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : tc_core.ResultMacroMaterializeImport
  (let
    [load-state : cload.CompilerLoadSessionState
      (owned_view.compiler-owned-reference-shared-view load-state)]
    (tc_core.macro-materialize-generated-import-with-provenance
      load-state
      (ast.clone-ast-decl decl)
      (string.copy decl-path)
      decl-owner-id
      decl-owner-id
      module
      module-id
      seen
      (svec.clone-vec stdlib-roots)
      ""
      cfgs
      pools)))

(define (tc-scratch-arena-state-isolation-self-test) : bool
  (let
    [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [state-a : tc_core.TcScratchArenaState
      (tc_core.tc-job-state-scratch-arenas job-a)]
    [state-b : tc_core.TcScratchArenaState
      (tc_core.tc-job-state-scratch-arenas job-b)]
    [fn-a : i64 (tc_core.tc-fn-scratch-arena-get state-a)]
    [decl-a : i64 (tc_core.tc-decl-scratch-arena-get state-a)]
    [fn-b : i64 (tc_core.tc-fn-scratch-arena-get state-b)]
    [decl-b : i64 (tc_core.tc-decl-scratch-arena-get state-b)]
    (tc_core.tc-decl-scratch-depth-set! state-a 2)
    (tc_core.tc-decl-scratch-depth-set! state-b 1)
    ;; Exercise both active-arena teardown paths: a direct function release
    ;; and a full reset while A's declaration scratch is current.
    (unsafe
      (arena.tl_arena_set fn-a))
    (tc_core.tc-fn-scratch-arena-release! state-a)
    (unsafe
      (arena.tl_arena_set decl-a))
    (tc_core.tc-job-state-release-scratch-arenas! job-a)
    (tc_core.tc-job-state-reset-file-state! job-a)
    (let
      [after-a-reset : tc_core.TcScratchArenaStateData
        (tc_core.tc-scratch-arena-state-data state-a)]
      [b-live : tc_core.TcScratchArenaStateData
        (tc_core.tc-scratch-arena-state-data state-b)]
      [isolated : bool
        (and
          (not (= fn-a 0))
          (not (= decl-a 0))
          (not (= fn-b 0))
          (not (= decl-b 0))
          (not (= fn-a fn-b))
          (not (= decl-a decl-b))
          (= after-a-reset.fn-arena 0)
          (= after-a-reset.decl-arena 0)
          (= after-a-reset.decl-depth 0)
          (= b-live.fn-arena fn-b)
          (= b-live.decl-arena decl-b)
          (= b-live.decl-depth 1))]
      [fn-a-reused : i64 (tc_core.tc-fn-scratch-arena-get state-a)]
      [decl-a-reused : i64 (tc_core.tc-decl-scratch-arena-get state-a)]
      (tc_core.tc-decl-scratch-depth-set! state-a 3)
      (let
        [b-after-a-reuse : tc_core.TcScratchArenaStateData
          (tc_core.tc-scratch-arena-state-data state-b)]
        [reused : bool
          (and
            (not (= fn-a-reused 0))
            (not (= decl-a-reused 0))
            (= (tc_core.tc-decl-scratch-depth state-a) 3)
            (= b-after-a-reuse.fn-arena fn-b)
            (= b-after-a-reuse.decl-arena decl-b)
            (= b-after-a-reuse.decl-depth 1))]
        (tc_core.tc-job-state-release-scratch-arenas! job-a)
        (tc_core.tc-job-state-reset-file-state! job-a)
        (tc_core.tc-job-state-release-scratch-arenas! job-b)
        (tc_core.tc-job-state-reset-file-state! job-b)
        (let
          [after-a-reuse-reset : tc_core.TcScratchArenaStateData
            (tc_core.tc-scratch-arena-state-data state-a)]
          [after-b-reset : tc_core.TcScratchArenaStateData
            (tc_core.tc-scratch-arena-state-data state-b)]
          (and
            isolated
            reused
            (= after-a-reuse-reset.fn-arena 0)
            (= after-a-reuse-reset.decl-arena 0)
            (= after-a-reuse-reset.decl-depth 0)
            (= after-b-reset.fn-arena 0)
            (= after-b-reset.decl-arena 0)
            (= after-b-reset.decl-depth 0)))))))

(cfg
  test
  (test
    tc-scratch-arena-job-owned-reset-reuse
    (if (tc-scratch-arena-state-isolation-self-test)
      unit
      (io.panic "typecheck: job-owned scratch arena isolation failed"))))

(cfg
  test
  (test
    lazy-import-preserving-reset-handoff
    (let
      [job-state : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [macro-state : tc_core.TcMacroState
        (tc_core.tc-job-state-macro-state job-state)]
      [importer-id : i64 (ci.intern "handoff.importer")]
      [alias-id : i64 (ci.intern "handoff-alias")]
      [target-id : i64 (ci.intern "handoff.target")]
      (tc_core.tc-lazy-import-stub-record-for-job!
        job-state
        importer-id
        alias-id
        target-id
        true)
      (tc_core.compiler-typecheck-reset-file-state-preserving-lazy-imports-for-job!
        job-state)
      (let
        [preserved? : bool
          (match (tc_core.tc-lazy-import-stub-target-id-for-state
            macro-state
            importer-id
            alias-id)
            [(Some target) (= target target-id)]
            [(No) false])]
        (tc_core.compiler-typecheck-reset-file-state-for-job! job-state)
        (if (and
          preserved?
          (match (tc_core.tc-lazy-import-stub-target-id-for-state
            macro-state
            importer-id
            alias-id)
            [(Some _) false]
            [(No) true]))
          unit
          (io.panic "typecheck: preserving lazy-import handoff reset failed"))))))

(cfg
  test
  (test
    tc-job-state-reset-clears-opaque-program-flags
    (let
      [job-state : tc_core.TcJobState (tc_core.tc-job-state-new)]
      (tc_core.tc-job-state-set-opaque-program! job-state 3)
      (tc_core.tc-job-state-set-policy-type-name! job-state 7)
      (unless
        (and
          (tc_core.tc-job-state-opaque-program? job-state)
          (tc_core.tc-job-state-opaque-fields? job-state))
        (io.panic "typecheck: expected opaque flags before file reset"))
      (tc_core.tc-job-state-reset-file-state! job-state)
      (when
        (or
          (tc_core.tc-job-state-opaque-program? job-state)
          (tc_core.tc-job-state-opaque-fields? job-state))
        (io.panic
          "typecheck: tc-job-state-reset-file-state! leaked opaque flags"))
      (tc_core.tc-job-state-set-opaque-program! job-state 3)
      (tc_core.compiler-typecheck-reset-file-state-for-job! job-state)
      (when
        (or
          (tc_core.tc-job-state-opaque-program? job-state)
          (tc_core.tc-job-state-opaque-fields? job-state))
        (io.panic
          "typecheck: compiler-typecheck-reset-file-state-for-job! leaked opaque flags")))))

;; --- generated-declarations memo re-arm (#8158) ---------------------------------
(cfg
  test
  (define (memo-test-decls [count : i64]) : ast.AstDeclList
    (let
      [out : ast.AstDeclList (ast.ast-decl-list-new)]
      (for [index (iterator.range 0 count)]
        (set!
          out
          (ast.ast-decl-cons
            (&
              (ast.ast-decl-def-fn-id
                (ci.intern-generated-name "memo-test-decl")
                (ast.ast-param-list-new)
                (Unit)
                (ast.ast-node-push (Literal (Unit)))))
            (& out))))
      out)))

(cfg
  test
  (define (memo-test-identity [index : i64]) : String
    (str_cat.str-cat "memo-test-identity-" (string.int->string index))))

;; The number of decls memoized for `identity`, or -1 when it misses.
(cfg
  test
  (define (memo-test-lookup
    [state : tc_core.TcMacroState]
    [module-id : i64]
    [index : i64]) : i64
    (match (tc_core.macro-generated-decls-memo-get
      state
      module-id
      (memo-test-identity index))
      [(Some decls _) (ast.ast-decl-list-len (& decls))]
      [(No) -1])))

;; An identity index past 0 whose bucket is identity 0's, so it probes past it.
(cfg
  test
  (define (memo-test-colliding-index
    [state : tc_core.TcMacroState]
    [module-id : i64]) : i64
    (let
      [home : i64
        (tc_core.macro-generated-decls-memo-bucket
          state
          (tc_core.macro-generated-decls-identity-id
            state
            module-id
            (memo-test-identity 0)))]
      [index : i64 1]
      (while (!=
        (tc_core.macro-generated-decls-memo-bucket
          state
          (tc_core.macro-generated-decls-identity-id
            state
            module-id
            (memo-test-identity index)))
        home)
        (+= index 1))
      index)))

(cfg
  test
  (test
    macro-generated-decls-memo-rearm-clears-only-keys
    (let
      [module-id : i64 (ci.intern "decls.memo.rearm")]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job)]
      [other : i64 (memo-test-colliding-index state module-id)]
      (tc_core.macro-generated-decls-memo-put!
        state
        module-id
        (memo-test-identity 0)
        (memo-test-decls 1)
        0)
      (tc_core.macro-generated-decls-memo-put!
        state
        module-id
        (memo-test-identity other)
        (memo-test-decls 2)
        0)
      (test.assert-i64-eq
        (memo-test-lookup state module-id 0)
        1
        "home slot entry")
      (test.assert-i64-eq
        (memo-test-lookup state module-id other)
        2
        "an entry that probes past the home slot")
      (tc_core.macro-generated-decls-memo-reset! state)
      (let
        [before : i64 (profile.alloc-total)]
        (tc_core.macro-generated-decls-memo-ensure! state)
        (test.assert-i64-eq
          (- (profile.alloc-total) before)
          0
          "re-arming the memo allocates nothing"))
      (test.assert-i64-eq
        (memo-test-lookup state module-id 0)
        -1
        "no stale home entry")
      (test.assert-i64-eq
        (memo-test-lookup state module-id other)
        -1
        "no stale probed entry")
      ;; After the re-arm `other` takes the empty home slot. Identity 0 then
      ;; probes past it into the zeroed slot that still holds the old list,
      ;; and must miss rather than return that list.
      (tc_core.macro-generated-decls-memo-put!
        state
        module-id
        (memo-test-identity other)
        (memo-test-decls 3)
        0)
      (test.assert-i64-eq
        (memo-test-lookup state module-id other)
        3
        "put/get round-trips after a re-arm")
      (test.assert-i64-eq
        (memo-test-lookup state module-id 0)
        -1
        "a key probing past a zeroed slot misses")
      (tc_core.macro-generated-decls-memo-put!
        state
        module-id
        (memo-test-identity 0)
        (memo-test-decls 4)
        0)
      (test.assert-i64-eq
        (memo-test-lookup state module-id 0)
        4
        "the zeroed slot is reused"))))

(cfg
  test
  (test
    lifetime-outlives-memo-spine-semantics
    (let
      [ids : (__tl_dyn-array i64) (__tl_make-array i64 33)]
      [env : tc_core.TcTypeEnv (tc_core.tc-empty-env)]
      [ok : bool true]
      (for [index (iterator.range 0 33)]
        (let
          [name : String
            (str_cat.str-cat "memo-lifetime-" (string.int->string index))]
          [id : i64 (ci.intern name)]
          (set! (array-ref ids index) id)
          (set! env (tc_core.tc-bind-id env id (I64)))))
      ;; More distinct non-reflexive pairs than slots force collisions. Repeat
      ;; in the opposite order, against both the spine and a local cache layer.
      (let
        [cached : tc_core.TcTypeEnv (tc_core.tc-env-with-local-cache env)]
        [outer : i64 (array-ref ids 0)]
        [inner : i64 (array-ref ids 32)]
        [missing : i64 (ci.intern "memo-unbound-lifetime")]
        [shadow : tc_core.TcTypeEnv (tc_core.tc-bind-id env outer (Bool))]
        (for [round (iterator.range 0 2)]
          (for [i (iterator.range 0 33)]
            (for [j (iterator.range 0 33)]
              (let
                [value : i64
                  (array-ref
                    ids
                    (if (= round 0)
                      i
                      (- 32 i)))]
                [target : i64
                  (array-ref
                    ids
                    (if (= round 0)
                      j
                      (- 32 j)))]
                [expected : bool
                  (if (= round 0)
                    (<= i j)
                    (>= i j))]
                (unless
                  (and
                    (=
                      (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                        env
                        value
                        target)
                      expected)
                    (=
                      (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                        cached
                        value
                        target)
                      (tc_core.tc-lifetime-outlives-lifetime-persistent-scan-id?
                        cached
                        value
                        target)))
                  (set! ok false))))))
        (unless
          (and
            (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
              env
              outer
              inner)
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                shadow
                outer
                inner))
            (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
              env
              outer
              inner)
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                env
                missing
                inner))
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                env
                outer
                missing))
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id? env -1 -1))
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                env
                -1
                inner))
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                env
                outer
                -1)))
          (set! ok false)))
      (unless
        ok
        (io.panic
          "typecheck: lifetime memo changed lexical ordering, shadowing or collision results")))))

(cfg
  test
  (test
    lifetime-outlives-memo-job-and-scratch-isolation
    (let
      [caller : arena.Arena (arena.current)]
      [owner-a : arena.Arena (arena.make)]
      [owner-b : arena.Arena (arena.make)]
      [outer : i64 (ci.intern "memo-job-outer")]
      [inner : i64 (ci.intern "memo-job-inner")]
      [_owner-a : unit
        (unsafe
          (arena.set! owner-a))]
      [job-a : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-a : tc_core.TcTypeResolutionCacheState
        (tc_core.tc-job-state-type-resolution-cache job-a)]
      [env-a : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job-a)
            outer
            (I64))
          inner
          (I64))]
      [_owner-b : unit
        (unsafe
          (arena.set! owner-b))]
      [job-b : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state-b : tc_core.TcTypeResolutionCacheState
        (tc_core.tc-job-state-type-resolution-cache job-b)]
      [env-b : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job-b)
            inner
            (I64))
          outer
          (I64))]
      [_restore : unit
        (unsafe
          (arena.set! caller))]
      [ok : bool
        (and
          (=
            (array-length
              (tc_core.tc-type-resolution-cache-state-data state-a).outlives-slots)
            0)
          (=
            (array-length
              (tc_core.tc-type-resolution-cache-state-data state-b).outlives-slots)
            0))]
      [scratch : arena.Arena (arena.make)]
      ;; First allocation happens under a decoy, but belongs to each job.
      (in-arena
        scratch
        (unless
          (and
            (unsafe
              ;; unsafe: interned names live in the persistent intern arena, not this one
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                env-a
                outer
                inner))
            (not
              (unsafe
                ;; unsafe: interned names live in the persistent intern arena, not this one
                (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                  env-b
                  outer
                  inner))))
          (set! ok false)))
      (unsafe
        (arena.destroy scratch))
      (let
        [epoch-a : i64
          (tc_core.tc-type-resolution-cache-state-data state-a).epoch]
        [epoch-b : i64
          (tc_core.tc-type-resolution-cache-state-data state-b).epoch]
        (tc_core.tc-job-state-reset-derived-caches! job-b)
        (unless
          (and
            (=
              (tc_core.tc-type-resolution-cache-state-data state-a).epoch
              epoch-a)
            (>
              (tc_core.tc-type-resolution-cache-state-data state-b).epoch
              epoch-b)
            (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
              env-a
              outer
              inner)
            (not
              (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                env-b
                outer
                inner)))
          (set! ok false)))
      ;; Rewind and reuse one function-store arena with alternating order.
      ;; Its raw addresses may repeat; the persistent-store epoch must reject
      ;; every previous answer while the memo remains in job A's owner.
      (let
        [fork-arena : arena.Arena (arena.make)]
        (unsafe
          (arena.set! fork-arena))
        (let
          [mark : i64
            (unsafe
              (arena.tl_region_mark))]
          (for [round (iterator.range 0 8)]
            (let
              [forward : bool (= (bit-and round 1) 0)]
              [fork : tc_core.TcTypeEnv
                (tc_core.tc-bind-id
                  (tc_core.tc-bind-id
                    (tc_core.tc-type-env-fork-function-store env-a)
                    (if forward
                      outer
                      inner)
                    (I64))
                  (if forward
                    inner
                    outer)
                  (I64))]
              (unless
                (=
                  (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
                    fork
                    outer
                    inner)
                  forward)
                (set! ok false)))
            (unsafe
              (arena.tl_region_reset mark))))
        (unsafe
          (arena.set! caller))
        (unsafe
          (arena.destroy fork-arena)))
      (unless
        (and
          (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
            env-a
            outer
            inner)
          (=
            (array-length
              (tc_core.tc-type-resolution-cache-state-data state-a).outlives-slots)
            tc_core.tc-outlives-memo-capacity)
          (=
            (array-length
              (tc_core.tc-type-resolution-cache-state-data state-b).outlives-slots)
            tc_core.tc-outlives-memo-capacity))
        (set! ok false))
      (unsafe
        (arena.destroy owner-a))
      (unless
        (not
          (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
            env-b
            outer
            inner))
        (set! ok false))
      (unsafe
        (arena.destroy owner-b))
      (unless
        ok
        (io.panic
          "typecheck: lifetime memo crossed job ownership or scratch retirement")))))

(cfg
  test
  (test
    lifetime-outlives-memo-structural-generation
    (let
      [_builtins : unit (cbi.compiler-builtin-initialize-for-parse!)]
      [intern-state : ci.InternCompatState (ci.intern-compat-state-new)]
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [owner : i64
        (ci.intern-compat-state-intern (&mut intern-state) "memo-arena-owner")]
      [target : i64
        (ci.intern-compat-state-intern (&mut intern-state) "memo-arena-target")]
      [token : i64
        (ci.intern-compat-state-intern (&mut intern-state) "memo-arena-token")]
      [_bind : unit
        (tc_core.tc-macro-state-bind-source-names!
          (tc_core.tc-job-state-macro-state job)
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [base : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job)]
      [env : tc_core.TcTypeEnv
        (tc_core.tc-bind-id
          (tc_core.tc-bind-ordinary-arena-owner base owner)
          target
          (I64))]
      [region : i64 (tc_core.tc-arena-phase-region-id env owner token)]
      [before : bool
        (and
          (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
            env
            region
            target)
          (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
            env
            region
            target))]
      [active-generation : i64 (ci.intern-generation)]
      ;; Reset this explicit session without moving the installed interner or
      ;; rebuilding the environment: its arena-phase identity becomes stale.
      (ci.intern-compat-state-reset! (&mut intern-state))
      (unless
        (and
          before
          (= active-generation (ci.intern-generation))
          (not
            (tc_core.tc-lifetime-outlives-lifetime-persistent-scan-id?
              env
              region
              target))
          (not
            (tc_core.tc-lifetime-outlives-lifetime-persistent-id?
              env
              region
              target)))
        (io.panic
          "typecheck: lifetime memo reused an arena identity after its session reset")))))

(cfg
  test
  (test
    global-call-effects-job-and-scratch-isolation
    (let
      [_builtins : unit (cbi.compiler-builtin-initialize-for-parse!)]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 8 8)]
      [a : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          pools
          (ci.intern-source-name-session-capture-active-handle)
          (tc_core.tc-job-state-new))]
      [b : tc_core.TcContext
        (tc_core.tc-context-new-with-source-names-and-job-state
          (ast.ast-program (ast.ast-decl-list-new))
          (csym.compiler-symbols-empty)
          (csym.compiler-registries-empty)
          ""
          cbi.compiler-builtin-id-fix-empty
          pools
          (ci.intern-source-name-session-capture-active-handle)
          (tc_core.tc-job-state-new))]
      [scratch : arena.Arena (arena.make)]
      [state-a : (MutPtr tc_core.TcGlobalCallEffects)
        (in-arena scratch (tc_core.tc-global-call-effects-ensure! a))]
      [state-b : (MutPtr tc_core.TcGlobalCallEffects)
        (in-arena scratch (tc_core.tc-global-call-effects-ensure! b))]
      (for [rank (iterator.range 1 3)]
        (let
          [source : String
            (if (= rank 1)
              "(foreach ([i : i64 (let [outer : bool true] 0) 1]) unit)"
              "(foreach ([i : i64 (let [outer : bool true] 0) 1] [j : i64 0 1]) unit)")]
          [id : i64
            (match (parser.parse-ast-expr-with-pools
              (parser.compiler-parse-dispatch-env)
              pools
              (macro-output-source-sexpr source))
              [(Ok value) value]
              [_ (io.panic "effect scope fixture must parse")])]
          [expr : ast.AstExpr
            (ast.ast-expr-unspan-with-pools
              (& pools)
              (& (tc_core.tc-context-expr-get a id)))]
          [children : ast.AstExprList
            (ast.ast-expr-child-ids (ast.ast-expr-clone-node (& expr)))]
          [body : i64 (ast.ast-expr-list-get (& children) (- children.len 1) 0)]
          [collector : tc_core.TcGlobalEffectCollector
            (tc_core.TcGlobalEffectCollector
              (global_effects.new 0)
              (tc_i64_i64_map.with-capacity 0)
              (tc_i64_i64_map.with-capacity 0)
              (__tl_make-array i64 1)
              (effect_words.new)
              true
              false
              (ast.ast-let-binding-list-new)
              -1
              0
              0
              0
              false
              (tc_i64_i64_map.with-capacity 0)
              -1
              false
              false
              false
              false
              (effect_words.new)
              (effect_words.new)
              0
              (__tl_make-array i64 256)
              (effect_words.new)
              (tc_i64_i64_map.with-capacity 0)
              (tc_i64_i64_map.with-capacity 0)
              -1
              -1
              false
              (effect_words.new)
              0
              -1
              (tc_i64_i64_map.with-capacity 0)
              0
              -1)]
          (tc_core.tc-global-effect-bind-push!
            (&mut collector)
            (ci.intern "outer")
            (ast.AstMaybeType.Some (ast.AstType.Bool))
            -1)
          (for [index (iterator.range 0 rank)]
            (tc_core.tc-global-effect-bind-push!
              (&mut collector)
              (ci.intern
                (if (= index 0)
                  "i"
                  "j"))
              (ast.AstMaybeType.Some (ast.AstType.I64))
              -1))
          (tc_core.tc-global-effect-sync-cache! a (&mut collector))
          (tc_core.tc-global-effect-scan-scoped-children!
            (& a)
            (&mut collector)
            0
            (& expr)
            body
            rank)
          (for [index (iterator.range 0 rank)]
            (match (ast.ast-let-binding-list-get
              (& collector.bindings)
              (+ index 1)
              (ast.ast-let-binding-fallback))
              [(Binding name annotation _)
                (test.assert-i64-eq
                  name
                  (ci.intern
                    (if (= index 0)
                      "i"
                      "j"))
                  "bound expressions cannot overwrite the body's binding names")
                (test.assert-true
                  (match annotation
                    [(Some (ast.AstType.I64)) true]
                    [_ false])
                  "bound expressions cannot overwrite the body's binding types")]))))
      (in-arena
        (unsafe
          (arena.from-raw-handle (deref state-a).arena))
        (let
          [graph : global_effects.Graph
            (unsafe
              (deref state-a).graph)]
          (global_effects.add-write! (&mut graph) 0 7)
          (unsafe
            (set! (deref state-a).graph graph))))
      (in-arena
        scratch
        (unsafe
          ;; unsafe: the effect graph lives in its state's own arena, not this one
          (tc_core.tc-global-effect-witness! state-a 0 7)))
      (unsafe
        (arena.destroy scratch))
      (test.assert-i64-eq
        (effect_words.len (& (tc_core.tc-global-effect-witness! state-a 0 7)))
        1
        "query allocation survives the caller scratch")
      (test.assert-i64-eq
        (effect_words.len (& (tc_core.tc-global-effect-witness! state-b 0 7)))
        0
        "another job cannot inherit the writer")
      (tc_core.tc-job-state-reset-derived-caches!
        (tc_core.tc-context-job-state b))
      (test.assert-i64-eq
        (effect_words.len (& (tc_core.tc-global-effect-witness! state-a 0 7)))
        1
        "another job reset preserves the retained summary")
      (let
        [changed : tc_core.TcContext
          (tc_core.tc-context-with-program
            a
            (ast.ast-program (ast.ast-decl-list-new)))]
        [fresh : (MutPtr tc_core.TcGlobalCallEffects)
          (tc_core.tc-global-call-effects-ensure! changed)]
        (test.assert-i64-eq
          (effect_words.len (& (tc_core.tc-global-effect-witness! fresh 0 7)))
          0
          "new program identity rejects the old positive summary"))
      (tc_core.tc-job-state-retire-owned-storage!
        (tc_core.tc-context-job-state a))
      (tc_core.tc-job-state-retire-owned-storage!
        (tc_core.tc-context-job-state b)))))

(cfg
  test
  (test
    global-effects-append-retires-collector-scratch
    (let
      [home : i64 (arena.tl_arena_current)]
      [scratch : i64 (arena.tl_arena_make_small)]
      [_enter : unit
        (unsafe
          (arena.tl_arena_set scratch))]
      [source : global_effects.Graph (global_effects.new 66)]
      (global_effects.add-call! (&mut source) 0 65)
      (global_effects.add-call! (&mut source) 65 64)
      (global_effects.add-write! (&mut source) 64 7)
      (global_effects.add-write! (&mut source) 63 8)
      ;; Both positive and negative cached results belong to scratch.
      (test.assert-i64-eq
        (effect_words.len (& (global_effects.witness! (&mut source) 0 7)))
        3
        "source positive cache")
      (test.assert-i64-eq
        (effect_words.len (& (global_effects.witness! (&mut source) 0 8)))
        0
        "source negative cache")
      (unsafe
        (arena.tl_arena_set home))
      (let
        [kept : global_effects.Graph (global_effects.new 66)]
        (global_effects.add-call! (&mut kept) 1 0)
        (global_effects.append! (&mut kept) (& source))
        (unsafe
          (arena.tl_arena_destroy scratch))
        (test.assert-i64-eq
          (effect_words.len (& (global_effects.witness! (&mut kept) 0 7)))
          3
          "appended edges and writers survive retired scratch")
        (test.assert-i64-eq
          (effect_words.len (& (global_effects.witness! (&mut kept) 1 7)))
          4
          "appending preserves edges collected by an earlier query")
        (let
          [cloned : global_effects.Graph (global_effects.new 66)]
          (global_effects.append! (&mut cloned) (& kept))
          (test.assert-i64-eq
            (effect_words.len (& (global_effects.witness! (&mut cloned) 1 7)))
            4
            "subsequent appends retain earlier and collected edges after scratch retirement"))
        (global_effects.add-write! (&mut kept) 65 8)
        (test.assert-i64-eq
          (effect_words.len (& (global_effects.witness! (&mut kept) 0 8)))
          2
          "appended graph rebuilds query caches in its destination arena")))))

;; The plain graph holds global writes, reads past `indirect`, and the
;; `with-escape` rewind key together. No source program can read declaration
;; 1 (the implicit prelude's `stdlib.comptime/ExprList`), so check here that
;; neither a read of it nor of any other global answers as a rewind (#11304).
(cfg
  test
  (test
    escape-rewind-key-is-disjoint-from-global-reads
    (let
      [indirect : i64 8]
      [graph : global_effects.Graph (global_effects.new indirect)]
      (for [global (iterator.range 0 indirect)]
        (global_effects.add-write!
          (&mut graph)
          0
          (tc_core.tc-global-effect-read-key indirect global)))
      (global_effects.add-write! (&mut graph) 1 (tc_core.tc-escape-rewind-key))
      (test.assert-i64-eq
        (effect_words.len
          (&
            (global_effects.witness!
              (&mut graph)
              0
              (tc_core.tc-escape-rewind-key))))
        0
        "a global read is no with-escape rewind")
      (test.assert-i64-eq
        (effect_words.len
          (&
            (global_effects.witness!
              (&mut graph)
              1
              (tc_core.tc-escape-rewind-key))))
        1
        "a with-escape body reaches the rewind key")
      (for [global (iterator.range 0 indirect)]
        (test.assert-i64-eq
          (effect_words.len
            (&
              (global_effects.witness!
                (&mut graph)
                1
                (tc_core.tc-global-effect-read-key indirect global))))
          0
          "a with-escape body reads no global")))))

;; Selected results are produced by the same contextual inference used by source
;; checking. No second expression walk or expression-ID type cache supplies them.
(define (tc-selected-test-context [pools : ast.AstNodePoolContext]) : tc_core.TcContext
  (tc_core.tc-context-new
    (ast.ast-program (ast.ast-decl-list-new))
    (csym.compiler-symbols-empty)
    (csym.compiler-registries-empty)
    ""
    cbi.compiler-builtin-id-fix-empty
    pools))

(define (tc-selected-test-lease
  [ctx : tc_core.TcContext]
  [intern-state : (& intern-state ci.InternCompatState)]) : (typed.TypedBodyLease
    intern-state)
  (let
    [state : tc_core.TcBodyState (tc_core.tc-context-body-state ctx)]
    [data : tc_core.TcBodyStateData (tc_core.tc-body-state-data-value state)]
    [body : ownership.OwnershipBodyId
      (ownership.OwnershipBodyId
        data.selected-owner
        (cast (ci.intern-compat-state-generation intern-state) : u64)
        (cast 1 : u64))]
    (set! data.selected-revision (cast 1 : u64))
    (tc_core.tc-body-state-data-set! state data)
    (typed.typed-body-lease
      body
      (tc_core.tc-context-pools ctx)
      intern-state
      body
      0
      (typed.typed-resolution-unavailable intern-state))))

(define (tc-selected-test-store
  [lease : (& lease (typed.TypedBodyLease intern))]) : typed.TypedStore
  (match (typed.typed-store-new-growing
    lease
    (typed.TypedLimits 128 256 128 1000000))
    [(typed.TypedStoreResult.Ok store) store]
    [(typed.TypedStoreResult.Err error)
      (io.panic (tc_core.tc-selected-error error))]))

(define (tc-selected-test-infer!
  [ctx : tc_core.TcContext]
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : i64]
  [want : ast.AstType]) : typed.TypedOccurrenceId
  (let
    [bindings : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new lease)]
    (match (tc_core.tc-infer-selected-id
      ctx
      (tc_core.tc-empty-env)
      id
      (ast.AstMaybeType.Some want)
      (ownership.OwnershipSource
        (ownership.ownership-body-path "selected.tl")
        7
        3
        (ownership.ownership-expansion-none))
      (tc_core.tc-selected-capture store lease (&mut bindings)))
      [(tc_core.TcSelectedResult.Ok _ occurrence _)
        (match occurrence
          [(tc_core.TcSelectedOccurrence.Selected root) root]
          [_ (io.panic "selected inference: missing root")])]
      [(tc_core.TcSelectedResult.Err message _) (io.panic message)])))

(define (tc-selected-test-type?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [want : ast.AstType]) : bool
  (let
    [type-id : typed.TypedTypeId
      (match (typed.typed-occurrence-get! store lease id)
        [(typed.TypedNodeResult.Ok node) node.type]
        [_ (io.panic "selected inference: stale test root")])]
    (match (typed.typed-type-get! store lease type-id)
      [(typed.TypedTypeResult.Ok actual)
        (match actual
          [(ast.AstType.I8)
            (match want
              [(ast.AstType.I8) true]
              [_ false])]
          [(ast.AstType.I64)
            (match want
              [(ast.AstType.I64) true]
              [_ false])]
          [(ast.AstType.I32)
            (match want
              [(ast.AstType.I32) true]
              [_ false])]
          [(ast.AstType.U16)
            (match want
              [(ast.AstType.U16) true]
              [_ false])]
          [(ast.AstType.Bool)
            (match want
              [(ast.AstType.Bool) true]
              [_ false])]
          [(ast.AstType.F32)
            (match want
              [(ast.AstType.F32) true]
              [_ false])]
          [(ast.AstType.F64)
            (match want
              [(ast.AstType.F64) true]
              [_ false])]
          [_ false])]
      [_ false])))

(define (tc-selected-test-child!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [root : typed.TypedOccurrenceId]
  [index : i64]) : typed.TypedOccurrenceId
  (match (typed.typed-child-get! store lease root index)
    [(typed.TypedChildResult.Ok child) child]
    [_ (io.panic "selected inference: missing selected child")]))

(define (tc-selected-contextual-results-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [condition : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [sum : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add literal literal))]
    [branch : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.If condition sum literal))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-1 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [narrow : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        literal
        ast.AstType.I8)]
    [wide : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        literal
        ast.AstType.I64)]
    [root : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        branch
        ast.AstType.I64)]
    [cond-child : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 0)]
    [then-child : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [else-child : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 2)]
    [left-child : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) then-child 0)]
    [right-child : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) then-child 1)]
    [different : bool
      (and
        (!= narrow.handle.serial wide.handle.serial)
        (< cond-child.handle.serial left-child.handle.serial)
        (< left-child.handle.serial right-child.handle.serial)
        (< right-child.handle.serial else-child.handle.serial)
        (tc-selected-test-type?
          (&mut store)
          (& lease)
          cond-child
          ast.AstType.Bool)
        (tc-selected-test-type?
          (&mut store)
          (& lease)
          left-child
          ast.AstType.I64)
        (tc-selected-test-type?
          (&mut store)
          (& lease)
          right-child
          ast.AstType.I64)
        (tc-selected-test-type? (&mut store) (& lease) narrow ast.AstType.I8)
        (tc-selected-test-type? (&mut store) (& lease) wide ast.AstType.I64)
        (tc-selected-test-type? (&mut store) (& lease) root ast.AstType.I64))]
    [generated : bool
      (match (tc_core.tc-infer-selected
        ctx
        (tc_core.tc-empty-env)
        (ast.AstExpr.Literal (ast.ast-lit-int 9))
        typed.TypedSyntax.Generated
        (ast.AstMaybeType.Some ast.AstType.U16)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "generated.tl")
          3
          4
          (ownership.ownership-expansion-frame 0 1 2 3 4 5 6 7))
        false
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-1)))
        [(tc_core.TcSelectedResult.Ok
            _
            (tc_core.TcSelectedOccurrence.Selected id)
            sink)
          (match sink
            [(tc_core.TcSelectedSink.Capture output owner _)
              (tc-selected-test-type? output owner id ast.AstType.U16)]
            [_ false])]
        [_ false])]
    [query-count : i64 store.occurrence-count]
    [query : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        branch
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "query.tl")
          1
          1
          (ownership.ownership-expansion-none))
        tc_core.TcSelectedSink.Query)
        [(tc_core.TcSelectedResult.Ok _ occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Unrepresented) true]
            [_ false])]
        [_ false])]
    (typed.typed-store-retire! (&mut store))
    (and different generated query (= query-count store.occurrence-count))))

(cfg
  test
  (define (tc-selected-query-staging-case
    [ctx : tc_core.TcContext]
    [env : tc_core.TcTypeEnv]
    [form : String]
    [_max-query-bytes : i64]) : unit
    (let
      [id : i64
        (match (parser.parse-ast-expr-with-pools
          (parser.compiler-parse-dispatch-env)
          (tc_core.tc-context-pools ctx)
          (macro-output-source-sexpr (string.copy (& form))))
          [(Ok value) value]
          [_ (io.panic "query staging fixture must parse")])]
      [source : ownership.OwnershipSource
        (ownership.OwnershipSource
          (ownership.ownership-path-none)
          0
          0
          (ownership.ownership-expansion-none))]
      ;; Check the legacy result and warm both paths before measuring Query.
      [want : ast.AstType
        (match (tc_core.tc-expr-id ctx env id)
          [(tc_core.ResultTcType.Ok ty) ty]
          [(tc_core.ResultTcType.Err message) (io.panic message)])]
      [_warm : unit
        (cfg
          compile-profile
          (begin
            (tc_core.tc-selected-project
              (tc_core.tc-infer-selected-id
                ctx
                env
                id
                ast.AstMaybeType.No
                (ownership.ownership-source-copy (& source))
                tc_core.TcSelectedSink.Query))
            unit))]
      [before : i64 (profile.alloc-total)]
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        id
        ast.AstMaybeType.No
        source
        tc_core.TcSelectedSink.Query)
        [(tc_core.TcSelectedResult.Ok
            ty
            (tc_core.TcSelectedOccurrence.Unrepresented)
            (tc_core.TcSelectedSink.Query))
          (let
            [_allocated : i64 (- (profile.alloc-total) before)]
            (test.assert-true
              (tc_core.tc-type-eq ty want)
              (string.copy (& form)))
            (cfg
              compile-profile
              (test.assert-true
                (<= _allocated _max-query-bytes)
                (str_cat.str-cat
                  form
                  " allocated "
                  (string.int->string _allocated)
                  " bytes, expected at most "
                  (string.int->string _max-query-bytes)))))]
        [(tc_core.TcSelectedResult.Err message _) (io.panic message)]
        [_ (io.panic "selected query published an occurrence")]))))

(cfg
  test
  (define (tc-selected-query-staging-env
    [pools : ast.AstNodePoolContext]
    [job : tc_core.TcJobState]) : tc_core.TcTypeEnv
    (let
      [params : ast.AstTypeList (ast.ast-type-list-with-capacity 8)]
      [cleanup-params : ast.AstTypeList (ast.ast-type-list-with-capacity 1)]
      [i64-id : i64 (ast.ast-node-pool-context-type-push pools (I64))]
      (for [index (iterator.range 0 8)]
        (ast.ast-type-list-push (&mut params) i64-id))
      (ast.ast-type-list-push (&mut cleanup-params) i64-id)
      (tc_core.tc-bind-id
        (tc_core.tc-bind-id
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job)
            (ci.intern "query-view")
            (ast.ast-ty-ref-with-pools pools 0 (& (I64))))
          (ci.intern "query-callee")
          (ast.ast-ty-func-with-pools pools params (& (I64))))
        (ci.intern "query-cleanup")
        (ast.ast-ty-func-with-pools pools cleanup-params (& (Unit)))))))

(cfg
  test
  (test
    selected-query-skips-staging
    (let
      [_builtins : unit (cbi.compiler-builtin-initialize-for-parse!)]
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [ctx : tc_core.TcContext (tc-selected-test-context pools)]
      [env : tc_core.TcTypeEnv
        (tc-selected-query-staging-env pools (tc_core.tc-context-job-state ctx))]
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [lease : (typed.TypedBodyLease intern-state)
        (tc-selected-test-lease ctx (& intern-state))]
      [store : typed.TypedStore (tc-selected-test-store (& lease))]
      [serial : u64 store.next-serial]
      [work : i64 store.work]
      ;; Allow one 16-byte allocation beyond each fixture's typechecking cost.
      ;; Each removed staging path allocates more than that.
      (tc-selected-query-staging-case ctx env "(tuple 0 0 0 0 0 0 0 0)" 216)
      (tc-selected-query-staging-case
        ctx
        env
        "(query-callee 0 0 0 0 0 0 0 0)"
        472)
      (tc-selected-query-staging-case
        ctx
        env
        "(with ([a 0 query-cleanup] [b 0 query-cleanup] [c 0 query-cleanup]) 0)"
        848)
      (tc-selected-query-staging-case
        ctx
        env
        "(array-ref (array query-view query-view query-view query-view) 0)"
        128)
      (test.assert-true
        (= store.next-serial serial)
        "Query mints no TypedStore handles")
      (test.assert-i64-eq store.work work "Query charges no TypedStore work")
      (typed.typed-store-retire! (&mut store)))))

(define (tc-selected-unary-and-plain-if-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [number : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [large : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 300)))]
    [condition : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [negate : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.Neg number))]
    [invert : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.BitNot number))]
    [logical : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.Not condition))]
    [bad : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.Not number))]
    [overflow : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.Neg large))]
    [branch : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.If logical negate negate))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-4 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-3 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-2 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [root : typed.TypedOccurrenceId
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        branch
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "unary.tl")
          3
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-2)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I32) occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected id) id]
            [_ (io.panic "selected plain if: missing selected root")])]
        [_ (io.panic "selected plain if: canonical result")])]
    [left : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [right : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 2)]
    [operand : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) left 0)]
    [narrow : typed.TypedOccurrenceId
      (tc-selected-test-infer! ctx (&mut store) (& lease) negate ast.AstType.I8)]
    [bits : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        invert
        ast.AstType.I64)]
    [fallback : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        negate
        ast.AstType.Bool)]
    [shape : bool
      (match (typed.typed-occurrence-get! (&mut store) (& lease) left)
        [(typed.TypedNodeResult.Ok node)
          (and
            (= node.child-count 1)
            (match node.operation
              [(typed.TypedOperation.Unary op)
                (match op
                  [(ast.AstUnOp.Neg) true]
                  [_ false])]
              ;; ArenaScope (as Sequence) takes this arm.
              [_ false]))]
        [_ false])]
    [types : bool
      (and
        (!= left.handle.serial right.handle.serial)
        (tc-selected-test-type? (&mut store) (& lease) operand ast.AstType.I32)
        (tc-selected-test-type? (&mut store) (& lease) narrow ast.AstType.I8)
        (tc-selected-test-type? (&mut store) (& lease) bits ast.AstType.I64)
        (tc-selected-test-type? (&mut store) (& lease) fallback ast.AstType.I32))]
    [return-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.I32)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected plain if: return type")])]
    [normalized : bool
      (match (ownership_normalize.ownership-normalize!
        (&mut store)
        (& lease)
        root
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0)
        (ownership_normalize.ownership-normalize-default-limits))
        [(ownership_normalize.OwnershipNormalizeResult.Ok _) true]
        [_ false])]
    [count : i64 store.occurrence-count]
    [rejected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        bad
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "unary.tl")
          8
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-3)))
        [(tc_core.TcSelectedResult.Err _ _) true]
        [_ false])]
    [overflow-rejected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        overflow
        (ast.AstMaybeType.Some ast.AstType.I8)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "unary.tl")
          9
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-4)))
        [(tc_core.TcSelectedResult.Err _ _) true]
        [_ false])]
    [query : bool
      (match (tc_core.tc-expr-id ctx (tc_core.tc-empty-env) branch)
        [(tc_core.ResultTcType.Ok (ast.AstType.I32)) true]
        [_ false])]
    (typed.typed-store-retire! (&mut store))
    (and
      shape
      types
      normalized
      rejected
      overflow-rejected
      query
      (= count store.occurrence-count))))

(define (tc-selected-plain-binary-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [number : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [truth : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [negative : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.Neg number))]
    [less : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Lt negative number))]
    [sum : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add negative number))]
    [literal-sum : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add number number))]
    [probe-name : i64 (ci.intern-generated-name "selected-binary-probe")]
    [probe : i64
      (tc-selected-test-let-id pools probe-name ast.AstType.I64 number truth)]
    [bad : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add number probe))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-7 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-6 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-5 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [root : typed.TypedOccurrenceId
      (tc-selected-test-infer! ctx (&mut store) (& lease) less ast.AstType.Bool)]
    [left : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 0)]
    [right : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [shape : bool
      (match (typed.typed-occurrence-get! (&mut store) (& lease) root)
        [(typed.TypedNodeResult.Ok node)
          (match node.operation
            [(typed.TypedOperation.Binary op)
              (match op
                [(ast.AstBinOp.Lt) true]
                [_ false])]
            ;; ArenaScope (as Sequence) takes this arm.
            [_ false])]
        [_ false])]
    [types : bool
      (and
        (< left.handle.serial right.handle.serial)
        (tc-selected-test-type? (&mut store) (& lease) left ast.AstType.I32)
        (tc-selected-test-type? (&mut store) (& lease) right ast.AstType.I32)
        (tc-selected-test-type? (&mut store) (& lease) root ast.AstType.Bool))]
    [plain : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        sum
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "binary.tl")
          3
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-5)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I32) occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected _) true]
            [_ false])]
        [_ false])]
    [return-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.Bool)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected binary: return type")])]
    [normalized : bool
      (match (ownership_normalize.ownership-normalize!
        (&mut store)
        (& lease)
        root
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0)
        (ownership_normalize.ownership-normalize-default-limits))
        [(ownership_normalize.OwnershipNormalizeResult.Ok _) true]
        [_ false])]
    [count : i64 store.occurrence-count]
    [literal-selected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        literal-sum
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "binary.tl")
          5
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-6)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I32) occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected _) true]
            [_ false])]
        [_ false])]
    [_checks-before : i64
      (cfg test (tc_core.tc-let-binding-init-type-call-count-for-test) 0)]
    [rejected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        bad
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "binary.tl")
          7
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-7)))
        [(tc_core.TcSelectedResult.Err _ _) true]
        [_ false])]
    [twice : bool
      (cfg
        test
        (=
          (-
            (tc_core.tc-let-binding-init-type-call-count-for-test)
            _checks-before)
          2)
        true)]
    [query : bool
      (match (tc_core.tc-binop-expr-types
        ctx
        (tc_core.tc-empty-env)
        ast.AstBinOp.Lt
        (ast.AstExpr.Unary ast.AstUnOp.Neg number)
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))
        [(tc_core.ResultTcBinOpTypes.Ok types)
          (match types
            [(tc_core.TcBinOpTypes left-ty right-ty result-ty)
              (and
                (tc_core.tc-type-eq left-ty ast.AstType.I32)
                (tc_core.tc-type-eq right-ty ast.AstType.I32)
                (tc_core.tc-type-eq result-ty ast.AstType.Bool))])]
        [_ false])]
    (typed.typed-store-retire! (&mut store))
    (and
      shape
      types
      plain
      normalized
      literal-selected
      rejected
      twice
      query
      (= (+ count 3) store.occurrence-count))))

;; 0 integer narrowing, 1 float narrowing, 2 float fallback/retry, 3 rejected
;; fallback, 4 hard resource exhaustion. Successful paths retain six nodes and
;; one binder regardless of whether the original RHS probe was discarded.
(define (tc-selected-literal-probe-case? [mode : i64]) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern-generated-name "selected-literal-probe")]
    [want : ast.AstType
      (cond
        [(= mode 0) ast.AstType.I8]
        [(= mode 1) ast.AstType.F32]
        [(= mode 3) ast.AstType.Bool]
        [else ast.AstType.F64])]
    [left-value : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal
          (if (or (= mode 0) (= mode 3))
            (ast.ast-lit-int 1)
            (ast.AstLiteral.Float "1.25"))))]
    [left-id : i64
      (ast.ast-expr-source-view-with-pools
        pools
        left-value
        (ast.ast-source-span 8 5 8 9))]
    [right-value : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal
          (cond
            [(= mode 0) (ast.ast-lit-int 2)]
            [(= mode 3) (ast.AstLiteral.Bool true)]
            [else (ast.AstLiteral.Float "2.5")])))]
    [read : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [right-id : i64
      (tc-selected-test-let-id pools name (deref (& want)) right-value read)]
    [sum : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add left-id right-id))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-8 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [saved : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter!
        (tc_core.tc-type-env-scoped-carrier-from-env env))]
    [_checks : i64
      (cfg test (tc_core.tc-let-binding-init-type-call-count-for-test) 0)]
    [work : i64 store.work]
    [_budget : unit (when (= mode 4) (set! store.limits.work (+ work 10)))]
    [result : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        sum
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "literal-probe.tl")
          7
          2
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-8)))
        [(tc_core.TcSelectedResult.Err message _)
          (if (= mode 4)
            (string.eq
              message
              (tc_core.tc-selected-error typed.TypedError.Budget))
            (= mode 3))]
        [(tc_core.TcSelectedResult.Ok actual occurrence sink)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Unrepresented) false]
            [(tc_core.TcSelectedOccurrence.Selected root)
              (match sink
                [(tc_core.TcSelectedSink.Query) false]
                [(tc_core.TcSelectedSink.Capture output owner _)
                  (let
                    [left : typed.TypedOccurrenceId
                      (tc-selected-test-child! output owner root 0)]
                    [right : typed.TypedOccurrenceId
                      (tc-selected-test-child! output owner root 1)]
                    [origin : ownership.OwnershipSource
                      (match (tc_core.tc-selected-occurrence-origin-copy!
                        output
                        owner
                        left)
                        [(tc_core.TcSelectedOriginResult.Ok source) source]
                        [_ (io.panic "literal probe: origin")])]
                    [types : bool
                      (and
                        (tc_core.tc-type-eq actual (deref (& want)))
                        (tc-selected-test-type?
                          output
                          owner
                          left
                          (deref (& want)))
                        (tc-selected-test-type?
                          output
                          owner
                          right
                          (deref (& want))))]
                    [return-type : typed.TypedTypeId
                      (match (typed.typed-type-add! output owner want)
                        [(typed.TypedTypeIdResult.Ok id) id]
                        [_ (io.panic "literal probe: return type")])]
                    [normalized : bool
                      (match (ownership_normalize.ownership-normalize!
                        output
                        owner
                        root
                        return-type
                        (__tl_make-array
                          ownership_normalize.OwnershipNormalizeTypeClass
                          0)
                        (ownership_normalize.ownership-normalize-default-limits))
                        [(ownership_normalize.OwnershipNormalizeResult.Ok _)
                          true]
                        [_ false])]
                    (and
                      (< mode 3)
                      types
                      normalized
                      (= origin.line 8)
                      (= origin.column 5)
                      (if (= mode 2)
                        (< left.handle.serial right.handle.serial)
                        (> left.handle.serial right.handle.serial))
                      (= output.occurrence-count 6)
                      (= output.binder-count 1)
                      (= output.attempt-count 0)))])])])]
    [checks-ok : bool
      (cfg
        test
        (if (= mode 4)
          true
          (=
            (- (tc_core.tc-let-binding-init-type-call-count-for-test) _checks)
            (if (or (= mode 2) (= mode 3))
              2
              1)))
        true)]
    [rollback : bool
      (if (= mode 3)
        (and
          (= store.occurrence-count 0)
          (= store.binder-count 0)
          (= store.attempt-count 0)
          (> store.work work)
          (> store.next-serial (cast 1 : u64)))
        true)]
    (tc_core.tc-type-env-scoped-runtime-restore! saved)
    (typed.typed-store-retire! (&mut store))
    (and result checks-ok rollback)))

(define (tc-selected-abandoned-parent-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [condition : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [bad : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add literal condition))]
    ;; A runtime `quote` is a fresh syntax value (#8449 M5): the sequence, and
    ;; so the branch, is represented. (No well-typed form is left that the
    ;; producer leaves unrepresented; an abandoned subtree's rollback is the
    ;; same transaction as the failed one above.)
    [quoted : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Quote literal))]
    [unsupported : i64
      (let
        [items : ast.AstExprList (ast.ast-expr-list-with-capacity 2)]
        (ast.ast-expr-list-push (&mut items) quoted)
        (ast.ast-expr-list-push (&mut items) literal)
        (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items)))]
    [branch : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.If condition literal unsupported))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-11 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-10 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-9 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [root : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        literal
        ast.AstType.I64)]
    [serial : u64 store.next-serial]
    [before : i64 store.work]
    [failed : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        bad
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "bad.tl")
          2
          1
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-9)))
        [(tc_core.TcSelectedResult.Err _ _) true]
        [_ false])]
    [rolled-back : bool
      (and
        failed
        (= store.occurrence-count 1)
        (= store.attempt-count 0)
        (> store.next-serial serial)
        (> store.work before))]
    [unrepresented : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        branch
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "unsupported.tl")
          2
          1
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-10)))
        [(tc_core.TcSelectedResult.Ok _ occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected _) true]
            [_ false])]
        [_ false])]
    [retained : bool
      (and
        (> store.occurrence-count 1)
        (= store.attempt-count 0)
        (tc-selected-test-type? (&mut store) (& lease) root ast.AstType.I64))]
    [_budget : unit (set! store.limits.work store.work)]
    [hard-failure : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        literal
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "budget.tl")
          2
          1
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-11)))
        [(tc_core.TcSelectedResult.Err message _)
          (string.eq
            message
            (tc_core.tc-selected-error typed.TypedError.Budget))]
        [_ false])]
    (typed.typed-store-retire! (&mut store))
    (and rolled-back unrepresented retained hard-failure)))

(define (tc-selected-query-reader-owner-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-13 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-12 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [expanded : ast.AstNodePoolContext
      (ast.ast-node-pool-context-snapshot pools)]
    [condition : i64
      (ast.ast-node-pool-context-expr-push
        expanded
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [value : i64
      (ast.ast-node-pool-context-expr-push
        expanded
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    ;; A snapshot shares its storage's single cursor: both contexts see the
    ;; appended nodes, and the first id past the live end exists in neither.
    [past-end : i64 (ast.ast-node-pool-context-expr-len pools)]
    [shared-cursor : bool
      (and
        (= past-end (+ value 1))
        (= (ast.ast-node-pool-context-expr-len expanded) past-end))]
    [_install : unit
      (unsafe
        (ast.ast-node-pool-compat-context-use! expanded))]
    [query : bool
      (match (tc_core.tc-expr-with-expected-or-actual
        ctx
        (tc_core.tc-empty-env)
        (ast.AstExpr.If condition value value)
        ast.AstType.I64)
        [(tc_core.ResultTcType.Ok ty) (tc_core.tc-type-eq ty ast.AstType.I64)]
        [_ false])]
    [unknown : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        9223372036854775807
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "query-pools.tl")
          1
          1
          (ownership.ownership-expansion-none))
        tc_core.TcSelectedSink.Query)
        [(tc_core.TcSelectedResult.Err message _)
          (string.eq
            message
            (tc_core.tc-selected-error typed.TypedError.Unknown))]
        [_ false])]
    ;; The same compatibility override cannot redirect a captured body's read.
    ;; An invalid index also proves the lease is rejected before any AST access.
    [capture : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        9223372036854775807
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "query-pools.tl")
          1
          1
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-12)))
        [(tc_core.TcSelectedResult.Err message _)
          (string.eq message (tc_core.tc-selected-error typed.TypedError.Lease))]
        [_ false])]
    [_clear : unit (ast.ast-node-pool-compat-context-clear!)]
    [ordinary : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        past-end
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "query-pools.tl")
          1
          1
          (ownership.ownership-expansion-none))
        tc_core.TcSelectedSink.Query)
        [(tc_core.TcSelectedResult.Err message _)
          (string.eq
            message
            (tc_core.tc-selected-error typed.TypedError.Unknown))]
        [_ false])]
    [_live : unit
      (unsafe
        (ast.ast-node-pool-context-install! expanded))]
    [mirrored-query : bool
      (match (tc_core.tc-expr-with-expected-or-actual
        ctx
        (tc_core.tc-empty-env)
        (ast.AstExpr.If condition value value)
        ast.AstType.I64)
        [(tc_core.ResultTcType.Ok ty) (tc_core.tc-type-eq ty ast.AstType.I64)]
        [_ false])]
    [capture-bound : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        (tc_core.tc-empty-env)
        past-end
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "query-pools.tl")
          1
          1
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-13)))
        [(tc_core.TcSelectedResult.Err message _)
          (string.eq
            message
            (tc_core.tc-selected-error typed.TypedError.Unknown))]
        [_ false])]
    [decoy : ci.InternCompatState (ci.intern-compat-state-new)]
    [_decoy : unit (ci.intern-compat-state-install! (& decoy))]
    [wrong-owner : bool
      (match (tc_core.tc-context-expr-query-id-ok ctx past-end)
        [(typed.TypedResult.Err error)
          (match error
            [(typed.TypedError.Lease) true]
            [_ false])]
        [_ false])]
    [decoy-ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [_reset-decoy : unit (ci.intern-compat-state-reset! (&mut decoy))]
    [_new-generation : unit (ci.intern-compat-state-install! (& decoy))]
    [wrong-generation : bool
      (match (tc_core.tc-context-expr-query-id-ok decoy-ctx past-end)
        [(typed.TypedResult.Err error)
          (match error
            [(typed.TypedError.Lease) true]
            [_ false])]
        [_ false])]
    [_restore-intern : unit (ci.intern-compat-state-install! (& intern-state))]
    [unchanged-cursor : bool
      (= (ast.ast-node-pool-context-expr-len pools) past-end)]
    [_restore-pools : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [unpublished : bool
      (and (= store.occurrence-count 0) (= store.type-count 0))]
    (typed.typed-store-retire! (&mut store))
    (and
      shared-cursor
      query
      unknown
      capture
      ordinary
      mirrored-query
      capture-bound
      wrong-owner
      wrong-generation
      unchanged-cursor
      unpublished)))

(define (tc-selected-normalizer-hook-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [root : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        literal
        ast.AstType.I64)]
    [return-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.I64)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected normalization: result type")])]
    [wrong-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.Bool)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected normalization: wrong result type")])]
    [normal : bool
      (match (tc_core.tc-selected-consume-body
        (&mut store)
        (& lease)
        (tc_core.TcSelectedOccurrence.Selected
          (typed.TypedOccurrenceId (typed.typed-handle-copy (& root.handle))))
        (typed.TypedTypeId (typed.typed-handle-copy (& return-type.handle)))
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0))
        [(tc_core.ResultTcUnit.Ok) true]
        [_ false])]
    [mismatch : bool
      (match (tc_core.tc-selected-consume-body
        (&mut store)
        (& lease)
        (tc_core.TcSelectedOccurrence.Selected root)
        wrong-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0))
        [(tc_core.ResultTcUnit.Err message)
          (string.eq
            message
            "typecheck: ownership normalization: selected operation/type mismatch")]
        [_ false])]
    [origin : typed.TypedOriginId
      (match (typed.typed-origin-add!
        (&mut store)
        (& lease)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected.tl")
          7
          3
          (ownership.ownership-expansion-none)))
        [(typed.TypedOriginResult.Ok id) id]
        [_ (io.panic "selected normalization: origin")])]
    [binder : typed.TypedBinderId
      (match (typed.typed-binder-add!
        (&mut store)
        (& lease)
        (typed.TypedTypeId (typed.typed-handle-copy (& return-type.handle)))
        typed.TypedBinderKind.Local
        (typed.TypedOriginId (typed.typed-handle-copy (& origin.handle)))
        -1)
        [(typed.TypedBinderResult.Ok id) id]
        [_ (io.panic "selected normalization: local")])]
    [children : (__tl_dyn-array typed.TypedOccurrenceId)
      (__tl_make-array typed.TypedOccurrenceId 0)]
    [read : typed.TypedOccurrenceId
      (match (typed.typed-occurrence-add!
        (&mut store)
        (& lease)
        (typed.TypedTypeId (typed.typed-handle-copy (& return-type.handle)))
        typed.TypedSyntax.Generated
        origin
        (typed.TypedOperation.Read binder)
        (& children))
        [(typed.TypedOccurrenceResult.Ok id) id]
        [_ (io.panic "selected normalization: read")])]
    [core-failure : bool
      (match (tc_core.tc-selected-consume-body
        (&mut store)
        (& lease)
        (tc_core.TcSelectedOccurrence.Selected read)
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0))
        [(tc_core.ResultTcUnit.Err message)
          (let
            [diagnostic : cdiag.CompilerDiagnostic
              (tc_core.tc-diag-at-start (string.copy message))]
            (and
              (string.eq
                message
                (tc_core.tc-located-error
                  (ast.ast-source-span 7 3 7 3)
                  "typecheck: ownership check failed: value may be moved or uninitialized"))
              (= diagnostic.primary.start-line 7)
              (= diagnostic.primary.start-col 3)
              (= diagnostic.primary.end-line 7)
              (= diagnostic.primary.end-col 3)
              (string.eq
                diagnostic.message
                "typecheck: ownership check failed: value may be moved or uninitialized")))]
        [_ false])]
    ;; The certifier's own record/work bounds are not a verdict on the
    ;; program: a body too large to certify is uncertified exactly like an
    ;; unsupported form (the caller rejects a named body with the reason,
    ;; E0211), never an ownership error.
    [resource : bool
      (match (tc_core.tc-selected-normalization-failure
        (&mut store)
        (& lease)
        ownership_normalize.OwnershipNormalizeFailure.Resource)
        [(tc_core.ResultTcUnit.Ok) true]
        [_ false])]
    [unsupported : bool
      (match (tc_core.tc-selected-normalization-failure
        (&mut store)
        (& lease)
        (ownership_normalize.OwnershipNormalizeFailure.Unsupported
          "migration gap"))
        [(tc_core.ResultTcUnit.Ok) true]
        [_ false])]
    (typed.typed-store-retire! (&mut store))
    (and normal mismatch core-failure resource unsupported)))

(define (tc-selected-test-binding
  [env : tc_core.TcTypeEnv]
  [name : i64]
  [unsafe? : bool]) : tc_core.ResultTcBinding
  (tc_core.tc-lookup-binding-selected-id
    env
    name
    (tc_core.tc-env-name-key-id
      (tc_core.tc-type-env-structural-session env)
      name)
    name
    unsafe?))

(define (tc-selected-test-coordinate [env : tc_core.TcTypeEnv] [name : i64]) : tc_core.TcScopedBindingCoordinate
  (match (tc-selected-test-binding env name true)
    [(tc_core.ResultTcBinding.Ok _ _ origin)
      (match origin
        [(tc_core.TcBindingOrigin.Scoped coordinate) coordinate]
        [_ (io.panic "selected winner: expected scoped provenance")])]
    [_ (io.panic "selected winner: expected canonical binding")]))

(define (tc-selected-binding-winner-ok?) : bool
  (let
    [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
    [name : i64 (ci.intern "selected-winner-local")]
    [global : i64 (ci.intern "selected-winner-global")]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-empty-env-with-job-state job)
        global
        ast.AstType.I32)]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-bind-return-type
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-from-env base)
          name
          ast.AstType.I64)
        ast.AstType.I64)]
    [env : tc_core.TcTypeEnv (tc_core.tc-type-env-scoped-carrier-env carrier)]
    [save : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
    [outer : tc_core.TcScopedBindingCoordinate
      (tc-selected-test-coordinate env name)]
    [scope : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-save env)]
    [inner-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-unsafe-id env name ast.AstType.Bool)]
    [inner : tc_core.TcScopedBindingCoordinate
      (tc-selected-test-coordinate inner-env name)]
    [shadow : bool
      (and
        (= outer.env-store inner.env-store)
        (= outer.scoped-state inner.scoped-state)
        (= outer.lookup-epoch inner.lookup-epoch)
        (!= outer.slot-index inner.slot-index)
        (match (tc-selected-test-binding inner-env name true)
          [(tc_core.ResultTcBinding.Ok (ast.AstType.Bool) unsafe? _) unsafe?]
          [_ false])
        (match (tc_core.tc-lookup-id inner-env name)
          [(tc_core.ResultTcType.Ok (ast.AstType.Bool)) true]
          [_ false])
        (match (tc_core.tc-lookup-unsafe-id inner-env name)
          [(tc_core.ResultTcTypeUnsafe.Ok (ast.AstType.Bool) unsafe?) unsafe?]
          [_ false]))]
    [persistent : bool
      (match (tc-selected-test-binding inner-env global true)
        [(tc_core.ResultTcBinding.Ok (ast.AstType.I32) unsafe? origin)
          (and
            (not unsafe?)
            (match origin
              [(tc_core.TcBindingOrigin.Unrepresented) true]
              [_ false]))]
        [_ false])]
    [_restored : unit (tc_core.tc-type-env-scoped-runtime-restore! scope)]
    [again : tc_core.TcScopedBindingCoordinate
      (tc-selected-test-coordinate env name)]
    [replacement-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-unsafe-id env name ast.AstType.I16)]
    [replacement : tc_core.TcScopedBindingCoordinate
      (tc-selected-test-coordinate replacement-env name)]
    [restored : bool
      (and
        (= outer.env-store again.env-store)
        (= outer.scoped-state again.scoped-state)
        (= outer.lookup-epoch again.lookup-epoch)
        (= outer.slot-index again.slot-index)
        (= outer.slot-generation again.slot-generation)
        (= inner.slot-index replacement.slot-index)
        (!= inner.slot-generation replacement.slot-generation))]
    [_outer-restored : unit (tc_core.tc-type-env-scoped-runtime-restore! save)]
    [next-carrier : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-bind-id
        (tc_core.tc-type-env-scoped-carrier-from-env base)
        name
        ast.AstType.I64)]
    [next-env : tc_core.TcTypeEnv
      (tc_core.tc-type-env-scoped-carrier-env next-carrier)]
    [next-save : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter! next-carrier)]
    [next : tc_core.TcScopedBindingCoordinate
      (tc-selected-test-coordinate next-env name)]
    [distinct : bool
      (and
        (= outer.env-store next.env-store)
        (= outer.scoped-state next.scoped-state)
        (= outer.slot-index next.slot-index)
        (= outer.slot-generation next.slot-generation)
        (!= outer.lookup-epoch next.lookup-epoch))]
    (tc_core.tc-type-env-scoped-runtime-restore! next-save)
    (unless shadow (io.panic "selected winner: shadow type and unsafe flag"))
    (unless
      persistent
      (io.panic "selected winner: persistent entries have no binder identity"))
    (unless
      restored
      (io.panic "selected winner: restored and reused slot generations"))
    (unless distinct (io.panic "selected winner: distinct carrier epochs"))
    true))

(define (tc-selected-binding-exhaustion-ok?) : bool
  (let
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-job-state-new))]
    [state : tc_core.TcTypeEnvScopedState
      (tc_core.tc-type-env-scoped-state env)]
    [name : i64 (ci.intern "selected-exhaustion")]
    [ctx : tc_core.TcContext
      (tc-selected-test-context (ast.ast-node-pool-context-capture-active))]
    (unsafe
      (set!
        (deref (tc_core.tc-type-env-scoped-state-ptr state)).next-lookup-epoch
        9223372036854775807))
    (let
      [last : i64 (tc_core.tc-type-env-scoped-state-next-lookup-epoch! state)]
      [exhausted : i64
        (tc_core.tc-type-env-scoped-state-next-lookup-epoch! state)]
      [sticky : i64 (tc_core.tc-type-env-scoped-state-next-lookup-epoch! state)]
      [carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-from-env env)
          name
          ast.AstType.I64)]
      [save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
      [winner : bool
        (match (tc-selected-test-binding env name true)
          [(tc_core.ResultTcBinding.Fault error)
            (match error
              [(typed.TypedError.Exhausted) true]
              [_ false])]
          [_ false])]
      ;; Invalid syntax must never be dereferenced once the carrier identity
      ;; is exhausted, even when the client requests only a type.
      [query : bool
        (match (tc_core.tc-expr-id ctx env -1)
          [(tc_core.ResultTcType.Err message)
            (string.eq
              message
              (tc_core.tc-selected-error typed.TypedError.Exhausted))]
          [_ false])]
      [_restored : unit (tc_core.tc-type-env-scoped-runtime-restore! save)]
      [generation-env : tc_core.TcTypeEnv
        (tc_core.tc-empty-env-with-job-state (tc_core.tc-job-state-new))]
      [generation-carrier : tc_core.TcTypeEnvScopedCarrier
        (tc_core.tc-type-env-scoped-carrier-bind-id
          (tc_core.tc-type-env-scoped-carrier-from-env generation-env)
          name
          ast.AstType.I64)]
      (set!
        generation-carrier.sidecar.stack.cache-generation
        9223372036854775807)
      (let
        [generation-save : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-enter! generation-carrier)]
        [mark : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-save generation-env)]
        [_rollback : unit (tc_core.tc-type-env-scoped-runtime-restore! mark)]
        [generation : bool
          (match (tc-selected-test-binding generation-env name false)
            [(tc_core.ResultTcBinding.Fault error)
              (match error
                [(typed.TypedError.Exhausted) true]
                [_ false])]
            [_ false])]
        [second-mark : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-save generation-env)]
        [_second : unit
          (tc_core.tc-type-env-scoped-runtime-restore! second-mark)]
        [still-exhausted : bool
          (tc_core.tc-type-env-scoped-identity-exhausted? generation-env)]
        (tc_core.tc-type-env-scoped-runtime-restore! generation-save)
        (and
          (= last 9223372036854775807)
          (= exhausted 0)
          (= sticky 0)
          winner
          query
          generation
          still-exhausted)))))

(define (tc-selected-restore-exhaustion-case? [contextual? : bool]) : bool
  (let
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-job-state-new))]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-from-env env)]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [expr : ast.AstExpr
      (ast.AstExpr.Let
        (box
          (ast.AstLet.Let (ast.ast-let-binding-list-with-capacity 0) literal)))]
    (set! carrier.sidecar.stack.cache-generation 9223372036854775806)
    (let
      [save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
      [last-valid : bool
        (match (tc_core.tc-expr ctx env (ast.ast-expr-clone-node (& expr)))
          [(tc_core.ResultTcType.Ok (ast.AstType.I32)) true]
          [_ false])]
      [terminal : bool
        (match (if contextual?
          (tc_core.tc-expr-with-expected-or-actual ctx env expr ast.AstType.I64)
          (tc_core.tc-expr ctx env expr))
          [(tc_core.ResultTcType.Err message)
            (string.eq
              message
              (tc_core.tc-selected-error typed.TypedError.Exhausted))]
          [_ false])]
      (tc_core.tc-type-env-scoped-runtime-restore! save)
      (and last-valid terminal))))

(define (tc-selected-negative-slot-exhaustion-ok?) : bool
  (let
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-job-state-new))]
    [name : i64 (ci.intern "selected-negative-slot")]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-bind-id
        (tc_core.tc-type-env-scoped-carrier-from-env env)
        name
        ast.AstType.I64)]
    (set! (array-ref carrier.sidecar.stack.slots 0).generation -1)
    (let
      [save : tc_core.TcTypeEnvScopedRuntimeSave
        (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
      [rejected : bool
        (match (tc_core.tc-lookup-id env name)
          [(tc_core.ResultTcType.Err message)
            (string.eq
              message
              (tc_core.tc-selected-error typed.TypedError.Exhausted))]
          [_ false])]
      (tc_core.tc-type-env-scoped-runtime-restore! save)
      rejected)))

(define (tc-selected-begin-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [returns : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Return literal))]
    [items : ast.AstExprList (ast.ast-expr-list-new)]
    [early-items : ast.AstExprList (ast.ast-expr-list-new)]
    [_fill : unit
      (begin
        (ast.ast-expr-list-push (&mut items) literal)
        (ast.ast-expr-list-push (&mut items) literal)
        (ast.ast-expr-list-push (&mut early-items) returns)
        (ast.ast-expr-list-push (&mut early-items) literal))]
    [begin-id : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items))]
    [early-id : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Begin early-items))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-15 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-14 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [root : typed.TypedOccurrenceId
      (tc-selected-test-infer!
        ctx
        (&mut store)
        (& lease)
        begin-id
        ast.AstType.I8)]
    [first : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 0)]
    [last : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [selected : bool
      (and
        (< first.handle.serial last.handle.serial)
        (< last.handle.serial root.handle.serial)
        (tc-selected-test-type? (&mut store) (& lease) first ast.AstType.I32)
        (tc-selected-test-type? (&mut store) (& lease) last ast.AstType.I8)
        (match (typed.typed-occurrence-get! (&mut store) (& lease) root)
          [(typed.TypedNodeResult.Ok node)
            (match node.operation
              [(typed.TypedOperation.Sequence) true]
              ;; ArenaScope wraps only a scoped arena body, never a plain `begin`.
              [_ false])]
          [_ false]))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-return-type (tc_core.tc-empty-env) ast.AstType.I64)]
    ;; A sequence ends at its diverging child: the unreachable tail is typed
    ;; but not represented.
    [early-occurrence : tc_core.TcSelectedOccurrence
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        early-id
        (ast.AstMaybeType.Some ast.AstType.I8)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected.tl")
          7
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-14)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I8) occurrence _) occurrence]
        [_ tc_core.TcSelectedOccurrence.Unrepresented])]
    [early : bool
      (match early-occurrence
        [(tc_core.TcSelectedOccurrence.Selected id)
          (match (typed.typed-occurrence-get! (&mut store) (& lease) id)
            [(typed.TypedNodeResult.Ok node) (= node.child-count 1)]
            [_ false])]
        [_ false])]
    [unreachable-checked : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        early-id
        (ast.AstMaybeType.Some ast.AstType.Bool)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected.tl")
          7
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-15)))
        ;; Canonical expected-or-actual returns the actual integer type for
        ;; this mismatch. The tail must still be checked after the return.
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I32) _ _) true]
        [_ false])]
    (typed.typed-store-retire! (&mut store))
    (unless selected (io.panic "selected begin: ordered contextual children"))
    (unless early (io.panic "selected begin: early return ends the sequence"))
    (unless
      unreachable-checked
      (io.panic "selected begin: unreachable tail checked"))
    true))

(define (tc-selected-test-binder-index!
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [id : typed.TypedOccurrenceId]
  [initialize? : bool]) : i64
  (match (typed.typed-occurrence-get! store lease id)
    [(typed.TypedNodeResult.Ok node)
      (match node.operation
        [(typed.TypedOperation.Initialize binder)
          (if initialize?
            binder.handle.index
            -1)]
        [(typed.TypedOperation.Read binder)
          (if initialize?
            -1
            binder.handle.index)]
        ;; ArenaScope (as Sequence) takes this arm.
        [_ -1])]
    [_ -1]))

(define (tc-selected-let-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern "selected-let-shadow")]
    [literal-value : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [literal : i64
      (ast.ast-expr-source-view-with-pools
        pools
        literal-value
        (ast.ast-source-span 11 5 11 7))]
    [read : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [inner-bindings : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity 1)]
    [outer-bindings : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity 1)]
    [abandoned-bindings : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity 1)]
    [rejected-bindings : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity 2)]
    [_bindings : unit
      (begin
        (ast.ast-let-binding-list-push
          (&mut inner-bindings)
          (ast.AstLetBinding.Binding
            name
            (ast.AstMaybeType.Some ast.AstType.I64)
            literal))
        (ast.ast-let-binding-list-push
          (&mut outer-bindings)
          (ast.AstLetBinding.Binding
            name
            (ast.AstMaybeType.Some ast.AstType.I8)
            literal))
        (ast.ast-let-binding-list-push
          (&mut abandoned-bindings)
          (ast.AstLetBinding.Binding
            name
            (ast.AstMaybeType.Some ast.AstType.I8)
            literal))
        (ast.ast-let-binding-list-push
          (&mut rejected-bindings)
          (ast.AstLetBinding.Binding
            name
            (ast.AstMaybeType.Some ast.AstType.I8)
            literal))
        (ast.ast-let-binding-list-push
          (&mut rejected-bindings)
          (ast.AstLetBinding.Binding
            name
            (ast.AstMaybeType.Some ast.AstType.Bool)
            literal)))]
    [inner : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Let (box (ast.AstLet.Let inner-bindings read))))]
    [items : ast.AstExprList (ast.ast-expr-list-new)]
    [_items : unit
      (begin
        (ast.ast-expr-list-push (&mut items) inner)
        (ast.ast-expr-list-push (&mut items) inner)
        (ast.ast-expr-list-push (&mut items) read))]
    [body : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items))]
    [outer : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Let (box (ast.AstLet.Let outer-bindings body))))]
    ;; A runtime `quote` in the body: a fresh syntax value (#8449 M5).
    [quoted : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Quote literal))]
    [unsupported : i64
      (let
        [items : ast.AstExprList (ast.ast-expr-list-with-capacity 2)]
        (ast.ast-expr-list-push (&mut items) quoted)
        (ast.ast-expr-list-push (&mut items) literal)
        (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items)))]
    [abandoned : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Let (box (ast.AstLet.Let abandoned-bindings unsupported))))]
    [rejected : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Let (box (ast.AstLet.Let rejected-bindings read))))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-18 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-17 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-16 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [saved : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter!
        (tc_core.tc-type-env-scoped-carrier-from-env env))]
    [checks-before : i64
      (cfg test (tc_core.tc-let-binding-init-type-call-count-for-test) 0)]
    [root : typed.TypedOccurrenceId
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        outer
        (ast.AstMaybeType.Some ast.AstType.I8)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-let.tl")
          7
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-16)))
        [(tc_core.TcSelectedResult.Ok _ occurrence sink)
          (match sink
            [(tc_core.TcSelectedSink.Capture _ _ associations)
              (unless
                (= associations.len 0)
                (io.panic "selected let: visible scope restored"))]
            [_ (io.panic "selected let: lost capture")])
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected root) root]
            [_ (io.panic "selected let: missing root")])]
        [(tc_core.TcSelectedResult.Err message _) (io.panic message)])]
    [once? : bool
      (cfg
        test
        (=
          (-
            (tc_core.tc-let-binding-init-type-call-count-for-test)
            checks-before)
          3)
        (= checks-before 0))]
    [outer-init : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 0)]
    [sequence : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [first : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) sequence 0)]
    [second : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) sequence 1)]
    [outer-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) sequence 2)]
    [first-init : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) first 0)]
    [second-init : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) second 0)]
    [first-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) first 1)]
    [second-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) second 1)]
    [narrow : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) outer-init 0)]
    [wide : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) first-init 0)]
    [identities : bool
      (and
        (= store.binder-count 3)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            outer-init
            true)
          0)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            outer-read
            false)
          0)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            first-init
            true)
          1)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            first-read
            false)
          1)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            second-init
            true)
          2)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            second-read
            false)
          2)
        (tc-selected-test-type? (&mut store) (& lease) narrow ast.AstType.I8)
        (tc-selected-test-type? (&mut store) (& lease) wide ast.AstType.I64)
        (< narrow.handle.serial wide.handle.serial)
        (< first.handle.serial second.handle.serial))]
    [return-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.I8)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected let: return type")])]
    [normalized : bool
      (match (ownership_normalize.ownership-normalize!
        (&mut store)
        (& lease)
        root
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0)
        (ownership_normalize.ownership-normalize-default-limits))
        [(ownership_normalize.OwnershipNormalizeResult.Ok _) true]
        [_ false])]
    [located : bool
      (match (tc_core.tc-selected-occurrence-origin-copy!
        (&mut store)
        (& lease)
        outer-init)
        [(tc_core.TcSelectedOriginResult.Ok origin)
          (and
            (= origin.line 11)
            (= origin.column 5)
            (string.eq
              (ownership.ownership-path-text (& origin.path) "selected-let.tl")
              "selected-let.tl"))]
        [_ false])]
    [abandoned? : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        abandoned
        (ast.AstMaybeType.Some ast.AstType.I8)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-let.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-17)))
        [(tc_core.TcSelectedResult.Ok _ occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected _) true]
            [_ false])]
        [_ false])]
    [count : i64 store.occurrence-count]
    [binders : i64 store.binder-count]
    [query : bool
      (match (tc_core.tc-expr-id ctx env outer)
        [(tc_core.ResultTcType.Ok (ast.AstType.I8)) true]
        [_ false])]
    [rejected? : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        rejected
        (ast.AstMaybeType.Some ast.AstType.I8)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-let.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-18)))
        [(tc_core.TcSelectedResult.Err message _)
          (let
            [diagnostic : cdiag.CompilerDiagnostic
              (tc_core.tc-diag-at-start message)]
            (and
              (= diagnostic.primary.start-line 11)
              (= diagnostic.primary.start-col 5)
              (= diagnostic.primary.end-line 11)
              (= diagnostic.primary.end-col 7)
              (string.eq
                diagnostic.message
                "typecheck: let binding `selected-let-shadow` type mismatch: expected bool, found i32")))]
        [_ false])]
    [restored : bool
      (match (tc_core.tc-lookup-id env name)
        [(tc_core.ResultTcType.Err _) true]
        [_ false])]
    [rolled-back : bool
      (and (= count store.occurrence-count) (= binders store.binder-count))]
    (tc_core.tc-type-env-scoped-runtime-restore! saved)
    (typed.typed-store-retire! (&mut store))
    (unless identities (io.panic "selected let: contextual shadow identities"))
    (unless normalized (io.panic "selected let: normalization"))
    (unless located (io.panic "selected let: selected initializer origin"))
    (unless once? (io.panic "selected let: each initializer inferred once"))
    (unless abandoned? (io.panic "selected let: quoted body"))
    (unless query (io.panic "selected let: canonical query"))
    (unless
      rejected?
      (io.panic "selected let: canonical located initializer failure"))
    (unless restored (io.panic "selected let: canonical scope restored"))
    (unless rolled-back (io.panic "selected let: abandoned initialization"))
    true))

(define (tc-selected-test-let-id
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [type : ast.AstType]
  [init : i64]
  [body : i64]) : i64
  (let
    [bindings : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity 1)]
    (ast.ast-let-binding-list-push
      (&mut bindings)
      (ast.AstLetBinding.Binding name (ast.AstMaybeType.Some type) init))
    (ast.ast-node-pool-context-expr-push
      pools
      (ast.AstExpr.Let (box (ast.AstLet.Let bindings body))))))

(define (tc-selected-set-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern "selected-set-target")]
    [global : i64 (ci.intern "selected-set-persistent")]
    [zero : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 0)))]
    [forty-two : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [read : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [inner : i64
      (tc-selected-test-let-id pools name ast.AstType.I64 forty-two read)]
    [assign : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Set name inner))]
    [persistent-assign : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Set global forty-two))]
    [items : ast.AstExprList (ast.ast-expr-list-new)]
    [_items : unit
      (begin
        (ast.ast-expr-list-push (&mut items) assign)
        (ast.ast-expr-list-push (&mut items) read))]
    [body : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items))]
    [outer : i64 (tc-selected-test-let-id pools name ast.AstType.I64 zero body)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-20 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-19 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id
        (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))
        global
        ast.AstType.I64)]
    [saved : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter!
        (tc_core.tc-type-env-scoped-carrier-from-env env))]
    [before : i64
      (cfg test (tc_core.tc-let-binding-init-type-call-count-for-test) 0)]
    [root : typed.TypedOccurrenceId
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        outer
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-set.tl")
          7
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-19)))
        [(tc_core.TcSelectedResult.Ok _ occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected root) root]
            [_ (io.panic "selected set: missing root")])]
        [(tc_core.TcSelectedResult.Err message _) (io.panic message)])]
    [once? : bool
      (cfg
        test
        (= (- (tc_core.tc-let-binding-init-type-call-count-for-test) before) 2)
        (= before 0))]
    [sequence : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [assignment : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) sequence 0)]
    [outer-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) sequence 1)]
    [rhs : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) assignment 0)]
    [inner-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) rhs 1)]
    [winner : bool
      (and
        (= store.binder-count 2)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            outer-read
            false)
          0)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            inner-read
            false)
          1)
        (match (typed.typed-occurrence-get! (&mut store) (& lease) assignment)
          [(typed.TypedNodeResult.Ok node)
            (match node.operation
              [(typed.TypedOperation.Assign binder) (= binder.handle.index 0)]
              ;; ArenaScope (as Sequence) takes this arm.
              [_ false])]
          [_ false]))]
    [return-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.I64)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected set: return type")])]
    [normalized : bool
      (match (ownership_normalize.ownership-normalize!
        (&mut store)
        (& lease)
        root
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0)
        (ownership_normalize.ownership-normalize-default-limits))
        [(ownership_normalize.OwnershipNormalizeResult.Ok _) true]
        [_ false])]
    [count : i64 store.occurrence-count]
    [persistent : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        persistent-assign
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-set.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-20)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.Unit) occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Unrepresented) true]
            [_ false])]
        [_ false])]
    [query : bool
      (match (tc_core.tc-expr-id ctx env outer)
        [(tc_core.ResultTcType.Ok (ast.AstType.I64)) true]
        [_ false])]
    [unchanged : bool (= count store.occurrence-count)]
    (tc_core.tc-type-env-scoped-runtime-restore! saved)
    (typed.typed-store-retire! (&mut store))
    (unless
      winner
      (io.panic "selected set: original winner survives RHS shadow"))
    (unless once? (io.panic "selected set: RHS inferred once"))
    (unless normalized (io.panic "selected set: normalized assignment"))
    (unless
      persistent
      (io.panic "selected set: persistent winner stays unrepresented"))
    (unless query (io.panic "selected set: canonical query"))
    (unless unchanged (io.panic "selected set: persistent child rolled back"))
    true))

(define (tc-selected-return-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern "selected-return-local")]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [condition : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [read : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [returns : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Return read))]
    [bad-return : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Return condition))]
    [direct-return : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Return literal))]
    [divergent-binary : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Binary ast.AstBinOp.Add direct-return literal))]
    [divergent-unary : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Unary ast.AstUnOp.Neg direct-return))]
    [divergent-init : i64
      (tc-selected-test-let-id pools name ast.AstType.I64 direct-return read)]
    [branch : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.If condition returns returns))]
    [items : ast.AstExprList (ast.ast-expr-list-new)]
    [_items : unit
      (begin
        (ast.ast-expr-list-push (&mut items) literal)
        (ast.ast-expr-list-push (&mut items) branch))]
    [body : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items))]
    [outer : i64
      (tc-selected-test-let-id pools name ast.AstType.I64 literal body)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-25 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-27 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-24 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-23 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-22 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [selected-bindings-21 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [base : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [env : tc_core.TcTypeEnv (tc_core.tc-bind-return-type base ast.AstType.I64)]
    [saved : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter!
        (tc_core.tc-type-env-scoped-carrier-from-env env))]
    [root : typed.TypedOccurrenceId
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        outer
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-return.tl")
          7
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-21)))
        [(tc_core.TcSelectedResult.Ok ty occurrence _)
          (unless
            (tc_core.tc-type-eq ty ast.AstType.I64)
            (io.panic "selected return: canonical contextual result"))
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected root) root]
            [_ (io.panic "selected return: missing root")])]
        [(tc_core.TcSelectedResult.Err message _) (io.panic message)])]
    [sequence : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) root 1)]
    [branch-node : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) sequence 1)]
    [left : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) branch-node 1)]
    [right : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) branch-node 2)]
    [left-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) left 0)]
    [right-read : typed.TypedOccurrenceId
      (tc-selected-test-child! (&mut store) (& lease) right 0)]
    [return-shape : bool
      (match (typed.typed-occurrence-get! (&mut store) (& lease) left)
        [(typed.TypedNodeResult.Ok node)
          (match node.operation
            [(typed.TypedOperation.Return) true]
            ;; ArenaScope (as Sequence) takes this arm.
            [_ false])]
        [_ false])]
    [intrinsic : bool
      (and
        (match (tc_core.tc-selected-occurrence-never!
          (&mut store)
          (& lease)
          root)
          [(tc_core.TcSelectedBoolResult.Ok never?) never?]
          [_ false])
        (match (tc_core.tc-selected-occurrence-never!
          (&mut store)
          (& lease)
          sequence)
          [(tc_core.TcSelectedBoolResult.Ok never?) never?]
          [_ false])
        (match (tc_core.tc-selected-occurrence-never!
          (&mut store)
          (& lease)
          branch-node)
          [(tc_core.TcSelectedBoolResult.Ok never?) never?]
          [_ false])
        return-shape
        (!= left.handle.serial right.handle.serial)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            left-read
            false)
          0)
        (=
          (tc-selected-test-binder-index!
            (&mut store)
            (& lease)
            right-read
            false)
          0))]
    [return-type : typed.TypedTypeId
      (match (typed.typed-type-add! (&mut store) (& lease) ast.AstType.I64)
        [(typed.TypedTypeIdResult.Ok id) id]
        [_ (io.panic "selected return: return type")])]
    [normalized : bool
      (match (ownership_normalize.ownership-normalize!
        (&mut store)
        (& lease)
        root
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0)
        (ownership_normalize.ownership-normalize-default-limits))
        [(ownership_normalize.OwnershipNormalizeResult.Ok _) true]
        [_ false])]
    ;; A divergent binary operand is represented: the return is the operand's
    ;; Never occurrence and the unreachable remainder is never evaluated.
    [binary-selected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        divergent-binary
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-return.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-22)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I64) occurrence _)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected _) true]
            [_ false])]
        [_ false])]
    ;; A divergent operand is an exit: the unary operation is represented, its
    ;; own result Never while its checked type stays the contextual one.
    [unary-occurrence : tc_core.TcSelectedOccurrence
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        divergent-unary
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-return.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-27)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I64) occurrence _)
          occurrence]
        [_ tc_core.TcSelectedOccurrence.Unrepresented])]
    [unary-exit : bool
      (match unary-occurrence
        [(tc_core.TcSelectedOccurrence.Selected id)
          (match (tc_core.tc-selected-occurrence-never!
            (&mut store)
            (& lease)
            id)
            [(tc_core.TcSelectedBoolResult.Ok never?) never?]
            [_ false])]
        [_ false])]
    ;; A divergent initializer is an exit: the `let` is its prefix through
    ;; the initializer (the return, typed Never), and the never-initialized
    ;; local has no binder.
    [initializer-binders : i64 store.binder-count]
    [initializer-occurrence : tc_core.TcSelectedOccurrence
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        divergent-init
        (ast.AstMaybeType.Some ast.AstType.I64)
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-return.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-24)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I64) occurrence _)
          occurrence]
        [_ tc_core.TcSelectedOccurrence.Unrepresented])]
    [initializer-exit : bool
      (match initializer-occurrence
        [(tc_core.TcSelectedOccurrence.Selected id)
          (let
            [exit : typed.TypedOccurrenceId
              (tc-selected-test-child!
                (&mut store)
                (& lease)
                (typed.TypedOccurrenceId
                  (typed.typed-handle-copy (& id.handle)))
                0)]
            (and
              (= store.binder-count initializer-binders)
              (match (tc_core.tc-selected-occurrence-never!
                (&mut store)
                (& lease)
                (typed.TypedOccurrenceId
                  (typed.typed-handle-copy (& id.handle))))
                [(tc_core.TcSelectedBoolResult.Ok never?) never?]
                [_ false])
              (match (typed.typed-occurrence-get! (&mut store) (& lease) id)
                [(typed.TypedNodeResult.Ok node) (= node.child-count 1)]
                [_ false])
              (match (typed.typed-occurrence-get! (&mut store) (& lease) exit)
                [(typed.TypedNodeResult.Ok node)
                  (match node.operation
                    [(typed.TypedOperation.Return) true]
                    ;; ArenaScope (as Sequence) takes this arm.
                    [_ false])]
                [_ false])))]
        [_ false])]
    [count : i64 store.occurrence-count]
    [query : bool
      (and
        (match (tc_core.tc-expr-id ctx env outer)
          [(tc_core.ResultTcType.Ok (ast.AstType.Never)) true]
          [_ false])
        (match (tc_core.tc-expr-with-expected-or-actual-id
          ctx
          env
          outer
          ast.AstType.I64)
          [(tc_core.ResultTcType.Ok (ast.AstType.I64)) true]
          [_ false]))]
    [mismatch : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        bad-return
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-return.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-23)))
        [(tc_core.TcSelectedResult.Err message _)
          (let
            [diagnostic : cdiag.CompilerDiagnostic
              (tc_core.tc-diag-at-start message)]
            (string.eq
              diagnostic.message
              "typecheck: return type mismatch: expected i64, found bool"))]
        [_ false])]
    [_restored : unit (tc_core.tc-type-env-scoped-runtime-restore! saved)]
    [missing : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        base
        bad-return
        ast.AstMaybeType.No
        (ownership.OwnershipSource
          (ownership.ownership-body-path "selected-return.tl")
          9
          3
          (ownership.ownership-expansion-none))
        (tc_core.tc-selected-capture
          (&mut store)
          (& lease)
          (&mut selected-bindings-25)))
        [(tc_core.TcSelectedResult.Err message _)
          (string.eq message "typecheck: return requires enclosing function")]
        [_ false])]
    [unchanged : bool (= count store.occurrence-count)]
    (typed.typed-store-retire! (&mut store))
    (unless
      intrinsic
      (io.panic "selected return: intrinsic Never and explicit operands"))
    (unless normalized (io.panic "selected return: owned control flow"))
    (unless query (io.panic "selected return: canonical Query type"))
    (unless mismatch (io.panic "selected return: return mismatch preserved"))
    (unless
      binary-selected
      (io.panic "selected return: divergent binary operand selected"))
    (unless
      unary-exit
      (io.panic "selected return: divergent unary operand is an exit"))
    (unless
      initializer-exit
      (io.panic "selected return: divergent initializer ends its let"))
    (unless missing (io.panic "selected return: enclosing function required"))
    (unless unchanged (io.panic "selected return: failed operand retired"))
    true))

(define (tc-selected-test-origin [env : tc_core.TcTypeEnv] [name : i64]) : tc_core.TcBindingOrigin
  (match (tc-selected-test-binding env name true)
    [(tc_core.ResultTcBinding.Ok _ _ origin) origin]
    [_ (io.panic "selected binding test: canonical lookup")]))

(define (tc-selected-parameter-association-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [bindings : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [source : ownership.OwnershipSource
      (ownership.OwnershipSource
        (ownership.ownership-body-path "selected.tl")
        7
        3
        (ownership.ownership-expansion-none))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [name : i64 (ci.intern "selected-parameter")]
    [local-name : i64 (ci.intern "selected-parameter-inner")]
    [params : ast.AstParamList (ast.ast-param-list-new)]
    [_param : unit
      (ast.ast-param-list-push
        (&mut params)
        (ast.AstParam.Param name ast.AstType.I64 false))]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (match (tc_core.tc-type-env-scoped-carrier-bind-params
        ctx
        (tc_core.tc-type-env-scoped-carrier-from-env env)
        (& params)
        (&mut store)
        (& lease)
        (&mut bindings)
        (ownership.ownership-source-copy (& source)))
        [(tc_core.ResultTcScopedCarrier.Ok carrier) carrier]
        [(tc_core.ResultTcScopedCarrier.Err message) (io.panic message)])]
    [save : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
    [other : tc_core.TcTypeEnvScopedCarrier
      (tc_core.tc-type-env-scoped-carrier-bind-id
        (tc_core.tc-type-env-scoped-carrier-from-env env)
        name
        ast.AstType.I64)]
    [foreign-pin : bool
      (match (tc_core.tc-selected-bindings-pin!
        (&mut bindings)
        (& lease)
        (& other))
        [(typed.TypedResult.Err error)
          (match error
            [(typed.TypedError.Stale) true]
            [_ false])]
        [_ false])]
    [other-save : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter! other)]
    [foreign-read : bool
      (match (tc_core.tc-selected-binding-find!
        (&mut store)
        (& lease)
        (& bindings)
        env
        (tc-selected-test-origin env name))
        [(tc_core.TcSelectedBinderLookup.Ok found)
          (match found
            [(tc_core.TcSelectedBinder.Unrepresented) true]
            [_ false])]
        [_ false])]
    [_other-restored : unit
      (tc_core.tc-type-env-scoped-runtime-restore! other-save)]
    [scope : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-save env)]
    [local-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id env local-name ast.AstType.I64)]
    [_noted : unit
      (match (tc_core.tc-selected-current-binding-note!
        (&mut store)
        (& lease)
        (&mut bindings)
        local-env
        ast.AstType.I64
        typed.TypedBinderKind.Local
        (& source))
        [(typed.TypedResult.Ok _) unit]
        [_ (io.panic "selected binding test: local association")])]
    [old-origin : tc_core.TcBindingOrigin
      (tc-selected-test-origin local-env local-name)]
    [_scope-restored : unit (tc_core.tc-type-env-scoped-runtime-restore! scope)]
    [_visible-restored : unit (set! bindings.len 1)]
    [replacement-env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id env local-name ast.AstType.I64)]
    [stale-winner : bool
      (match (tc_core.tc-selected-binding-find!
        (&mut store)
        (& lease)
        (& bindings)
        replacement-env
        old-origin)
        [(tc_core.TcSelectedBinderLookup.Err error)
          (match error
            [(typed.TypedError.Stale) true]
            [_ false])]
        [_ false])]
    [replacement-unmapped : bool
      (match (tc_core.tc-selected-binding-find!
        (&mut store)
        (& lease)
        (& bindings)
        replacement-env
        (tc-selected-test-origin replacement-env local-name))
        [(tc_core.TcSelectedBinderLookup.Ok found)
          (match found
            [(tc_core.TcSelectedBinder.Unrepresented) true]
            [_ false])]
        [_ false])]
    [owner : u64 bindings.body-owner]
    [_wrong-owner : unit (set! bindings.body-owner (+ owner (cast 1 : u64)))]
    [owner-rejected : bool
      (match (tc_core.tc-selected-binding-find!
        (&mut store)
        (& lease)
        (& bindings)
        env
        (tc-selected-test-origin env name))
        [(tc_core.TcSelectedBinderLookup.Err error)
          (match error
            [(typed.TypedError.Lease) true]
            [_ false])]
        [_ false])]
    [_owner-restored : unit (set! bindings.body-owner owner)]
    [read-id : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [selected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        read-id
        (ast.AstMaybeType.Some ast.AstType.I64)
        source
        (tc_core.TcSelectedSink.Capture (&mut store) (& lease) (&mut bindings)))
        [(tc_core.TcSelectedResult.Ok (ast.AstType.I64) occurrence sink)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected root)
              (match sink
                [(tc_core.TcSelectedSink.Capture output owner _)
                  (match (typed.typed-occurrence-get! output owner root)
                    [(typed.TypedNodeResult.Ok node)
                      (match node.operation
                        [(typed.TypedOperation.Read binder)
                          (and
                            (= binder.handle.index 0)
                            (match (typed.typed-binder-get!
                              output
                              owner
                              (typed.TypedBinderId
                                (typed.typed-handle-copy (& binder.handle))))
                              [(typed.TypedBinderView.Ok record)
                                (match (& record.kind)
                                  [(typed.TypedBinderKind.Parameter) true]
                                  [_ false])]
                              [_ false]))]
                        ;; ArenaScope (as Sequence) takes this arm.
                        [_ false])]
                    [_ false])]
                [_ false])]
            [_ false])]
        [(tc_core.TcSelectedResult.Err message _) (io.panic message)]
        [_ false])]
    (tc_core.tc-type-env-scoped-runtime-restore! save)
    (typed.typed-store-retire! (&mut store))
    (and
      foreign-pin
      foreign-read
      stale-winner
      replacement-unmapped
      owner-rejected
      selected)))

;; A tuple field is acquired from its retained place. No executable Read of
;; the enclosing MoveOnly parameter may appear before that acquisition.
(define (tc-selected-tuple-path-ok?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [root : typed.TypedOccurrenceId]
  [moving : bool]) : bool
  (let
    [place : typed.TypedPlaceId
      (match (typed.typed-occurrence-get! store lease root)
        [(typed.TypedNodeResult.Ok node)
          (match node.operation
            [(typed.TypedOperation.CopyPlace id)
              (if moving
                (return false)
                id)]
            [(typed.TypedOperation.MovePlace id)
              (if moving
                id
                (return false))]
            ;; ArenaScope (as Sequence) takes this arm.
            [_ (return false)])]
        [_ (return false)])]
    [formation : typed.TypedOccurrenceId
      (match (typed.typed-child-get! store lease root 0)
        [(typed.TypedChildResult.Ok id) id]
        [_ (return false)])]
    [formed : bool
      (match (typed.typed-occurrence-get! store lease formation)
        [(typed.TypedNodeResult.Ok node)
          (and
            (= node.child-count 0)
            (match (& node.category)
              [(typed.TypedOccurrenceCategory.Place id)
                (typed.typed-handle-equal? (& id.handle) (& place.handle))]
              [_ false])
            (match (& node.operation)
              [(typed.TypedOperation.FormPlace id)
                (typed.typed-handle-equal? (& id.handle) (& place.handle))]
              ;; ArenaScope (as Sequence) takes this arm.
              [_ false]))]
        [_ false])]
    [depth : i64 2]
    [cursor : typed.TypedPlaceId place]
    [path : bool true]
    [_walked : unit
      (while (> depth 0)
        (let
          [projection : typed.TypedProjectionId
            (match (typed.typed-place-get! store lease cursor)
              [(typed.TypedPlaceView.Ok row)
                (match row.kind
                  [(typed.TypedPlaceKind.Projection parent projection)
                    (set!
                      cursor
                      (typed.TypedPlaceId
                        (typed.typed-handle-copy (& parent.handle))))
                    (typed.TypedProjectionId
                      (typed.typed-handle-copy (& projection.handle)))]
                  [_ (return false)])]
              [_ (return false)])]
          [ordinal : i64
            (if (and (= depth 2) moving)
              1
              0)]
          (set!
            path
            (and
              path
              (match (typed.typed-projection-get! store lease projection)
                [(typed.TypedProjectionView.Ok row)
                  (match (& row.kind)
                    [(typed.TypedProjectionKind.TupleElement index)
                      (= index ordinal)]
                    [_ false])]
                [_ false])))
          (set! depth (- depth 1))))]
    [parameter : bool
      (match (typed.typed-place-get! store lease cursor)
        [(typed.TypedPlaceView.Ok row)
          (match (& row.kind)
            [(typed.TypedPlaceKind.Root binder) (= binder.handle.index 0)]
            [_ false])]
        [_ false])]
    [return-type : typed.TypedTypeId
      (match (typed.typed-occurrence-get! store lease root)
        [(typed.TypedNodeResult.Ok node) node.type]
        [_ (return false)])]
    [unsupported : bool
      (match (ownership_normalize.ownership-normalize!
        store
        lease
        root
        return-type
        (__tl_make-array ownership_normalize.OwnershipNormalizeTypeClass 0)
        (ownership_normalize.ownership-normalize-default-limits))
        [(ownership_normalize.OwnershipNormalizeResult.Err error)
          (match error
            [(ownership_normalize.OwnershipNormalizeFailure.Unsupported _) true]
            [_ false])]
        [_ false])]
    (and
      formed
      path
      parameter
      unsupported
      (= store.occurrence-count 2)
      (= store.place-count 3))))

(define (tc-selected-tuple-place-case? [mode : i64]) : bool
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [reader-explicit : bool ast.ast-node-pool-reader-explicit?]
    [reader : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 32 32)]
    ;; The canonical resolver and its type-list adapters use the current
    ;; reader. Pin it to the same owner as the authored composite type.
    [_installed : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [_reader : unit (ast.ast-node-pool-reader-use! pools)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern "selected-tuple-parameter")]
    [type : ast.AstType
      (ast.ast-ty-tuple-with-pools
        pools
        (ast.ast-type-cons-with-pools
          pools
          (&
            (ast.ast-ty-tuple-with-pools
              pools
              (ast.ast-type-cons-with-pools
                pools
                (& (ast.AstType.I64))
                (&
                  (ast.ast-type-cons-with-pools
                    pools
                    (& (ast.ast-ty-box-with-pools pools (& (ast.AstType.I64))))
                    (& (ast.ast-type-list-new)))))))
          (&
            (ast.ast-type-cons-with-pools
              pools
              (& (ast.AstType.Bool))
              (& (ast.ast-type-list-new))))))]
    [var : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [outer : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.TupleRef var 0))]
    [field : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.TupleRef
          outer
          (if (= mode 2)
            9
            (if (= mode 1)
              1
              0))))]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Int 1 "1")))]
    ;; A sequence holding a runtime `quote` (a fresh syntax value since #8449
    ;; M5): the binary is represented whole, its place operand included.
    [unrepresented : i64
      (let
        [items : ast.AstExprList (ast.ast-expr-list-with-capacity 2)]
        (ast.ast-expr-list-push
          (&mut items)
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Quote literal)))
        (ast.ast-expr-list-push (&mut items) literal)
        (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Begin items)))]
    [input : i64
      (if (= mode 3)
        (ast.ast-node-pool-context-expr-push
          pools
          (ast.AstExpr.Binary ast.AstBinOp.Add field unrepresented))
        field)]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [bindings : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [source : ownership.OwnershipSource
      (ownership.OwnershipSource
        (ownership.ownership-body-path "selected-tuple.tl")
        4
        9
        (ownership.ownership-expansion-none))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [params : ast.AstParamList (ast.ast-param-list-new)]
    [_param : unit
      (ast.ast-param-list-push
        (&mut params)
        (ast.AstParam.Param name type false))]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (match (tc_core.tc-type-env-scoped-carrier-bind-params
        ctx
        (tc_core.tc-type-env-scoped-carrier-from-env env)
        (& params)
        (&mut store)
        (& lease)
        (&mut bindings)
        (ownership.ownership-source-copy (& source)))
        [(tc_core.ResultTcScopedCarrier.Ok value) value]
        [(tc_core.ResultTcScopedCarrier.Err message) (io.panic message)])]
    [save : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
    [query : bool
      (match (tc_core.tc-expr-id ctx env input)
        [(tc_core.ResultTcType.Ok result)
          (if (= mode 2)
            false
            (match result
              [(ast.AstType.I64) (not (= mode 1))]
              [(ast.AstType.Box _) (= mode 1)]
              [_ false]))]
        [(tc_core.ResultTcType.Err message)
          (and
            (= mode 2)
            (string.eq message "typecheck: tuple index out of bounds"))])]
    [selected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        input
        ast.AstMaybeType.No
        source
        (tc_core.TcSelectedSink.Capture (&mut store) (& lease) (&mut bindings)))
        [(tc_core.TcSelectedResult.Ok _ occurrence sink)
          (match occurrence
            [(tc_core.TcSelectedOccurrence.Selected root)
              (match sink
                [(tc_core.TcSelectedSink.Capture output owner _)
                  (or
                    (= mode 3)
                    (and
                      (< mode 2)
                      (tc-selected-tuple-path-ok? output owner root (= mode 1))))]
                [_ false])]
            [(tc_core.TcSelectedOccurrence.Unrepresented) false])]
        [(tc_core.TcSelectedResult.Err message _)
          (and
            (= mode 2)
            (string.eq message "typecheck: tuple index out of bounds"))])]
    [rollback : bool
      (or
        (< mode 2)
        (= mode 3)
        (and
          (= store.occurrence-count 0)
          (= store.place-count 0)
          (= store.projection-count 0)
          (= store.binder-count 1)))]
    (tc_core.tc-type-env-scoped-runtime-restore! save)
    (typed.typed-store-retire! (&mut store))
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if reader-explicit
      (ast.ast-node-pool-reader-use! reader)
      (ast.ast-node-pool-reader-clear!))
    (and query selected rollback)))

(define (tc-selected-array-path-ok?
  [store : (&mut store typed.TypedStore)]
  [lease : (& lease (typed.TypedBodyLease intern))]
  [root : typed.TypedOccurrenceId]
  [deref? : bool]) : bool
  (let
    [place : typed.TypedPlaceId
      (match (typed.typed-occurrence-get! store lease root)
        [(typed.TypedNodeResult.Ok node)
          (match node.operation
            [(typed.TypedOperation.CopyPlace id) id]
            ;; ArenaScope (as Sequence) takes this arm.
            [_ (return false)])]
        [_ (return false)])]
    [formation : typed.TypedOccurrenceId
      (match (typed.typed-child-get! store lease root 0)
        [(typed.TypedChildResult.Ok id) id]
        [_ (return false)])]
    [formed : bool
      (match (typed.typed-occurrence-get! store lease formation)
        [(typed.TypedNodeResult.Ok node)
          (and
            (= node.child-count 2)
            (match (& node.operation)
              [(typed.TypedOperation.FormPlace id)
                (typed.typed-handle-equal? (& id.handle) (& place.handle))]
              ;; ArenaScope (as Sequence) takes this arm.
              [_ false]))]
        [_ false])]
    [at : i64 0]
    [order : bool true]
    [previous-serial : u64 (cast 0 : u64)]
    [_indices : unit
      (while (< at 2)
        (let
          [child : typed.TypedOccurrenceId
            (match (typed.typed-child-get! store lease formation at)
              [(typed.TypedChildResult.Ok id) id]
              [_ (return false)])]
          [origin : typed.TypedOriginId
            (match (typed.typed-occurrence-get! store lease child)
              [(typed.TypedNodeResult.Ok node)
                (typed.TypedOriginId
                  (typed.typed-handle-copy (& node.origin.handle)))]
              [_ (return false)])]
          [located : bool
            (match (typed.typed-origin-get! store lease origin)
              [(typed.TypedOriginView.Ok source) (= source.line (+ 8 at))]
              [_ false])]
          (set!
            order
            (and order located (> child.handle.serial previous-serial)))
          (set! previous-serial child.handle.serial)
          (set! at (+ at 1))))]
    [index-count : bool
      (match (typed.typed-place-get! store lease place)
        [(typed.TypedPlaceView.Ok row) (= row.index-count 2)]
        [_ false])]
    [cursor : typed.TypedPlaceId place]
    [depth : i64 2]
    [projection-origins : bool true]
    [_origins : unit
      (while (> depth 0)
        (let
          [projection : typed.TypedProjectionId
            (match (typed.typed-place-get! store lease cursor)
              [(typed.TypedPlaceView.Ok row)
                (match (& row.kind)
                  [(typed.TypedPlaceKind.Projection parent step)
                    (set!
                      cursor
                      (typed.TypedPlaceId
                        (typed.typed-handle-copy (& parent.handle))))
                    (typed.TypedProjectionId
                      (typed.typed-handle-copy (& step.handle)))]
                  [_ (return false)])]
              [_ (return false)])]
          [origin : typed.TypedOriginId
            (match (typed.typed-projection-get! store lease projection)
              [(typed.TypedProjectionView.Ok row)
                (typed.TypedOriginId
                  (typed.typed-handle-copy (& row.origin.handle)))]
              [_ (return false)])]
          [located : bool
            (match (typed.typed-origin-get! store lease origin)
              [(typed.TypedOriginView.Ok source)
                (=
                  source.line
                  (if (= depth 2)
                    4
                    6))]
              [_ false])]
          (set! projection-origins (and projection-origins located))
          (set! depth (- depth 1))))]
    ;; Through a reference receiver the elements project from its referent.
    [dereferenced : bool
      (if deref?
        (match (typed.typed-place-get! store lease cursor)
          [(typed.TypedPlaceView.Ok row)
            (match (& row.kind)
              [(typed.TypedPlaceKind.Projection _ step)
                (match (typed.typed-projection-get!
                  store
                  lease
                  (typed.TypedProjectionId
                    (typed.typed-handle-copy (& step.handle))))
                  [(typed.TypedProjectionView.Ok view)
                    (match (& view.kind)
                      [(typed.TypedProjectionKind.Deref) true]
                      [_ false])]
                  [_ false])]
              [_ false])]
          [_ false])
        true)]
    (and
      formed
      order
      index-count
      projection-origins
      dereferenced
      (=
        store.place-count
        (if deref?
          4
          3))
      (= store.binder-count 3)
      (= store.occurrence-count 10))))

;; The same index syntax is selected twice, with two source origins and fresh
;; lexical binder generations. Outside a body check no type facts are recorded,
;; so every visit types the index's let initializer anew. The capture counted
;; below captures both occurrences with no query of its own (a slice element is
;; a place like an array element, so no receiver is classified first); the
;; exact count keeps that linear.
(define (tc-selected-array-place-case? [mode : i64]) : bool
  (let
    [installed : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [reader-explicit : bool ast.ast-node-pool-reader-explicit?]
    [reader : ast.AstNodePoolContext (ast.ast-node-pool-reader-context-current)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 32 32)]
    [_install : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [_reader : unit (ast.ast-node-pool-reader-use! pools)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern "selected-array-parameter")]
    [local : i64 (ci.intern "selected-array-index")]
    [row : ast.AstType
      (ast.ast-ty-array-with-pools pools (& (ast.AstType.I64)) 2)]
    [matrix : ast.AstType
      (if (= mode 1)
        (ast.ast-ty-dyn-array-with-pools pools row)
        (ast.ast-ty-array-with-pools pools row 2))]
    [type : ast.AstType
      (cond
        [(= mode 2) ast.AstType.Bool]
        [(= mode 5) (ast.ast-ty-ref-with-pools pools 0 matrix)]
        [else matrix])]
    [var : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var name))]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 0)))]
    [local-read : i64
      (ast.ast-node-pool-context-expr-push pools (ast.AstExpr.Var local))]
    [locals : ast.AstLetBindingList (ast.ast-let-binding-list-new)]
    [_local : unit
      (ast.ast-let-binding-list-push
        (&mut locals)
        (ast.AstLetBinding.Binding
          local
          (ast.AstMaybeType.Some ast.AstType.I64)
          literal))]
    [index : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Let (box (ast.AstLet.Let locals local-read))))]
    [chosen : i64
      (cond
        [(= mode 3)
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
        [(= mode 4)
          ;; A runtime `quote` in the index sequence (represented since M5).
          (let
            [items : ast.AstExprList (ast.ast-expr-list-with-capacity 2)]
            (ast.ast-expr-list-push
              (&mut items)
              (ast.ast-node-pool-context-expr-push
                pools
                (ast.AstExpr.Quote literal)))
            (ast.ast-expr-list-push (&mut items) index)
            (ast.ast-node-pool-context-expr-push
              pools
              (ast.AstExpr.Begin items)))]
        [else index])]
    [first : i64
      (ast.ast-expr-source-view-with-pools
        pools
        chosen
        (ast.ast-source-span 8 3 8 12))]
    [second : i64
      (ast.ast-expr-source-view-with-pools
        pools
        index
        (ast.ast-source-span 9 3 9 12))]
    [inner-array : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.ArrayRef var first))]
    [outer : i64
      (ast.ast-expr-source-view-with-pools
        pools
        inner-array
        (ast.ast-source-span 6 3 8 12))]
    [input : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.ArrayRef outer second))]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [bindings : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [source : ownership.OwnershipSource
      (ownership.OwnershipSource
        (ownership.ownership-body-path "selected-array.tl")
        4
        9
        (ownership.ownership-expansion-none))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [params : ast.AstParamList (ast.ast-param-list-new)]
    [_param : unit
      (ast.ast-param-list-push
        (&mut params)
        (ast.AstParam.Param name type false))]
    [carrier : tc_core.TcTypeEnvScopedCarrier
      (match (tc_core.tc-type-env-scoped-carrier-bind-params
        ctx
        (tc_core.tc-type-env-scoped-carrier-from-env env)
        (& params)
        (&mut store)
        (& lease)
        (&mut bindings)
        (ownership.ownership-source-copy (& source)))
        [(tc_core.ResultTcScopedCarrier.Ok value) value]
        [(tc_core.ResultTcScopedCarrier.Err message) (io.panic message)])]
    [save : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter! carrier)]
    [query-result : tc_core.ResultTcType (tc_core.tc-expr-id ctx env input)]
    [_before : i64
      (cfg test (tc_core.tc-let-binding-init-type-call-count-for-test) 0)]
    [selected : bool
      (match (tc_core.tc-infer-selected-id
        ctx
        env
        input
        ast.AstMaybeType.No
        source
        (tc_core.TcSelectedSink.Capture (&mut store) (& lease) (&mut bindings)))
        [(tc_core.TcSelectedResult.Ok _ occurrence sink)
          (and
            (match query-result
              [(tc_core.ResultTcType.Ok (ast.AstType.I64)) true]
              [_ false])
            (match occurrence
              [(tc_core.TcSelectedOccurrence.Selected root)
                (match sink
                  [(tc_core.TcSelectedSink.Capture output owner _)
                    (or
                      (= mode 4)
                      (and
                        (or (< mode 2) (= mode 5))
                        (tc-selected-array-path-ok?
                          output
                          owner
                          root
                          (= mode 5))))]
                  [_ false])]
              [(tc_core.TcSelectedOccurrence.Unrepresented) false]))]
        [(tc_core.TcSelectedResult.Err message _)
          (and
            (or (= mode 2) (= mode 3))
            (match query-result
              [(tc_core.ResultTcType.Err expected) (string.eq message expected)]
              [_ false]))])]
    [once : bool
      (cfg
        test
        ;; A Bool receiver fails at the first captured occurrence; a Bool
        ;; literal index (mode 3) never reaches the let.
        (=
          (- (tc_core.tc-let-binding-init-type-call-count-for-test) _before)
          (cond [(= mode 2) 1] [(= mode 3) 0] [else 2]))
        true)]
    [rollback : bool
      (or
        (< mode 2)
        (= mode 4)
        (= mode 5)
        (and
          (= store.occurrence-count 0)
          (= store.place-count 0)
          (= store.projection-count 0)
          (= store.binder-count 1)))]
    (tc_core.tc-type-env-scoped-runtime-restore! save)
    (typed.typed-store-retire! (&mut store))
    (unsafe
      (ast.ast-node-pool-context-install! installed))
    (if reader-explicit
      (ast.ast-node-pool-reader-use! reader)
      (ast.ast-node-pool-reader-clear!))
    (and selected once rollback)))

(define (tc-selected-field-winner-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [left : i64 (ci.intern "SelectedFieldLeft")]
    [right : i64 (ci.intern "SelectedFieldRight")]
    [member : i64 (ci.intern "shared-field")]
    [first : i64 (ci.intern "first-field")]
    [fields-a : ast.AstFieldDefList (ast.ast-field-def-list-new)]
    [fields-b : ast.AstFieldDefList (ast.ast-field-def-list-new)]
    [_fields : unit
      (begin
        (ast.ast-field-def-list-push
          (&mut fields-a)
          (ast.ast-field-def-id
            (ci.intern-syntax-id-from-raw first)
            ast.AstType.Bool
            ast.AstFieldCleanup.No))
        (ast.ast-field-def-list-push
          (&mut fields-a)
          (ast.ast-field-def-id
            (ci.intern-syntax-id-from-raw member)
            ast.AstType.I64
            ast.AstFieldCleanup.No))
        (ast.ast-field-def-list-push
          (&mut fields-b)
          (ast.ast-field-def-id
            (ci.intern-syntax-id-from-raw member)
            ast.AstType.Bool
            ast.AstFieldCleanup.No)))]
    [decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [_decls : unit
      (begin
        (ast.ast-decl-list-push
          (&mut decls)
          (ast.ast-decl-def-struct-id
            left
            ast.AstStructRepr.Default
            ast.AstStructCleanup.No
            fields-a))
        (ast.ast-decl-list-push
          (&mut decls)
          (ast.ast-decl-def-struct-id
            right
            ast.AstStructRepr.Default
            ast.AstStructCleanup.No
            fields-b)))]
    [program : ast.AstProgram (ast.ast-program decls)]
    [symbols : csym.CompilerSymbols
      (match (csym.build-compiler-symbols (& program))
        [(csym.ResultCompilerSymbols.Ok value) value]
        [(csym.ResultCompilerSymbols.Err message) (io.panic message)])]
    [registries : csym.CompilerRegistries
      (match (csym.build-compiler-registries-with-symbols
        (& program)
        (& symbols))
        [(csym.ResultCompilerRegistries.Ok value) value]
        [(csym.ResultCompilerRegistries.Err message) (io.panic message)])]
    [ctx : tc_core.TcContext
      (tc_core.tc-context-new
        program
        symbols
        registries
        ""
        cbi.compiler-builtin-id-fix-empty
        pools)]
    [left-ok : bool
      (match (tc_core.tc-struct-get-selected-id
        ctx
        tc_core.TcMaybeTypeEnv.No
        (ast.AstType.Struct left)
        member)
        [(tc_core.ResultTcField.Ok field)
          (and
            (match field.type
              [(ast.AstType.I64) true]
              [_ false])
            (match field.identity
              [(tc_core.TcFieldIdentity.Nominal declaration ordinal)
                (and (= declaration 0) (= ordinal 1))]
              [_ false]))]
        [_ false])]
    [right-ok : bool
      (match (tc_core.tc-struct-get-selected-id
        ctx
        tc_core.TcMaybeTypeEnv.No
        (ast.AstType.Struct right)
        member)
        [(tc_core.ResultTcField.Ok field)
          (and
            (match field.type
              [(ast.AstType.Bool) true]
              [_ false])
            (match field.identity
              [(tc_core.TcFieldIdentity.Nominal declaration ordinal)
                (and (= declaration 1) (= ordinal 0))]
              [_ false]))]
        [_ false])]
    [intrinsic : bool
      (match (tc_core.tc-struct-get-selected-id
        ctx
        tc_core.TcMaybeTypeEnv.No
        ast.AstType.ExprList
        cbi.compiler-builtin-id-fix-len)
        [(tc_core.ResultTcField.Ok field)
          (and
            (match field.type
              [(ast.AstType.I64) true]
              [_ false])
            (match field.identity
              [(tc_core.TcFieldIdentity.Intrinsic) true]
              [_ false]))]
        [_ false])]
    [legacy : bool
      (match (tc_core.tc-struct-get-result-type-id
        ctx
        tc_core.TcMaybeTypeEnv.No
        (ast.AstType.Struct left)
        member)
        [(tc_core.ResultTcType.Ok ty)
          (match ty
            [(ast.AstType.I64) true]
            [_ false])]
        [_ false])]
    [invalid : bool
      (match (tc_core.tc-struct-get-selected-id
        ctx
        tc_core.TcMaybeTypeEnv.No
        ast.AstType.Bool
        member)
        [(tc_core.ResultTcField.Err message)
          (match (tc_core.tc-struct-get-result-type-id
            ctx
            tc_core.TcMaybeTypeEnv.No
            ast.AstType.Bool
            member)
            [(tc_core.ResultTcType.Err legacy-message)
              (string.eq message legacy-message)]
            [_ false])]
        [_ false])]
    (and left-ok right-ok intrinsic legacy invalid)))

(define (compiler-typecheck-selected-inference-ok?) : bool
  ;; The isolated inline runner starts without the native smoke's parser
  ;; initialization. A live source lease requires its initialized generation.
  (cbi.compiler-builtin-initialize-for-parse!)
  ;; Earlier inline tests reset the intern table; like a production entry,
  ;; bind the serial job's source names to the active session before use
  ;; (its lazy binding would otherwise keep the pre-reset session, which the
  ;; structural interner rejects as stale).
  (tc_core.tc-macro-state-bind-source-names!
    (tc_core.tc-job-state-macro-state (tc_core.tc-serial-job-state))
    (ci.intern-source-name-session-capture-active-handle))
  (and
    (tc-selected-contextual-results-ok?)
    (tc-selected-unary-and-plain-if-ok?)
    (tc-selected-plain-binary-ok?)
    (tc-selected-literal-probe-case? 0)
    (tc-selected-literal-probe-case? 1)
    (tc-selected-literal-probe-case? 2)
    (tc-selected-literal-probe-case? 3)
    (tc-selected-literal-probe-case? 4)
    (tc-selected-abandoned-parent-ok?)
    (tc-selected-query-reader-owner-ok?)
    (tc-selected-normalizer-hook-ok?)
    (tc-selected-binding-winner-ok?)
    (tc-selected-binding-exhaustion-ok?)
    (tc-selected-restore-exhaustion-case? false)
    (tc-selected-restore-exhaustion-case? true)
    (tc-selected-negative-slot-exhaustion-ok?)
    (tc-selected-begin-ok?)
    (tc-selected-let-ok?)
    (tc-selected-set-ok?)
    (tc-selected-return-ok?)
    (tc-selected-while-ok?)
    (tc-selected-parameter-association-ok?)
    (tc-selected-tuple-place-case? 0)
    (tc-selected-tuple-place-case? 1)
    (tc-selected-tuple-place-case? 2)
    (tc-selected-tuple-place-case? 3)
    (tc-selected-array-place-case? 0)
    (tc-selected-array-place-case? 1)
    (tc-selected-array-place-case? 2)
    (tc-selected-array-place-case? 3)
    (tc-selected-array-place-case? 4)
    (tc-selected-array-place-case? 5)
    (tc-selected-field-winner-ok?)))

;; A macro-hygienic let binder is a structural key, not an intern id. The
;; free-name analyses render binders through the key's session; they used to
;; read the raw intern pool with such a key, an out-of-bounds read that
;; crashed the compiler on `io.print-format` inside borrow-checked bodies.
(define (tc-free-names-hygienic-binder-ok?) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [init : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 1)))]
    [bindings : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity 1)]
    (ast.ast-let-binding-list-push
      (&mut bindings)
      (ast.ast-let-binding-id
        (+ (ci.intern-structural-key-base) 7)
        (ast.AstMaybeType.No)
        init))
    (not
      (tc_core.tc-let-binding-list-uses-free-names?
        (ast.ast-node-pool-context-expr-segment-bases (& pools))
        bindings
        (tc_core.TcStringList.One "free-name-probe")
        (tc_core.TcStringList.Nil)
        false))))

(test
  free-names-hygienic-binder
  (test.assert-true
    (tc-free-names-hygienic-binder-ok?)
    "free-name analysis renders a hygienic binder through its session"))

;; A signature's arena brand (#8449): the lifetime an arena owner parameter
;; binds, by value or behind `&`, brands its `(in r T)` parameters. The call
;; slice takes such a parameter as an owned value of that arena, and an
;; argument only with exactly that brand.
(define (tc-selected-arena-branded-signature-ok?) : bool
  (let
    [_init : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [_installed : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [_reader : unit (ast.ast-node-pool-reader-use! pools)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [brand : i64 (ci.intern "selected-signature-brand")]
    [other : i64 (ci.intern "selected-signature-other")]
    [borrow : i64 (ci.intern "selected-signature-borrow")]
    [brands : ast.AstLifetimeList (ast.ast-lifetime-list-new)]
    [_brands : unit (ast.ast-lifetime-list-push (&mut brands) brand)]
    [owner : ast.AstType
      (ast.ast-ty-struct-args cbi.compiler-builtin-id-arena-type brands)]
    [branded : ast.AstType
      (ast.ast-ty-region-with-pools pools brand (& (ast.AstType.String)))]
    [foreign : ast.AstType
      (ast.ast-ty-region-with-pools pools other (& (ast.AstType.String)))]
    [by-value : ast.AstTypeList
      (ast.ast-type-cons-with-pools
        pools
        (& owner)
        (&
          (ast.ast-type-cons-with-pools
            pools
            (& branded)
            (& (ast.ast-type-list-new)))))]
    [by-reference : ast.AstTypeList
      (ast.ast-type-cons-with-pools
        pools
        (& (ast.ast-ty-ref-with-pools pools borrow (& owner)))
        (&
          (ast.ast-type-cons-with-pools
            pools
            (& branded)
            (& (ast.ast-type-list-new)))))]
    [regions : (__tl_dyn-array i64)
      (tc_core.tc-selected-signature-arena-regions ctx (& by-value))]
    [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [value-marks : (__tl_dyn-array bool)
      (tc_core.tc-selected-arena-branded-params ctx (& by-value))]
    [reference-marks : (__tl_dyn-array bool)
      (tc_core.tc-selected-arena-branded-params ctx (& by-reference))]
    (and
      (= (array-length regions) 1)
      (= (array-ref regions 0) brand)
      (not (array-ref value-marks 0))
      (array-ref value-marks 1)
      (not (array-ref reference-marks 0))
      (array-ref reference-marks 1)
      ;; Without the signature's brand the branded parameter has no graph type.
      (not
        (tc_core.tc-selected-call-param-type-ok?
          ctx
          (tc_core.tc-selected-signature-arena-erase
            ctx
            (& none)
            (deref (& branded)))))
      (tc_core.tc-selected-call-param-type-ok?
        ctx
        (tc_core.tc-selected-signature-arena-erase
          ctx
          (& regions)
          (deref (& branded))))
      (tc_core.tc-selected-arena-brand-exact?
        (deref (& branded))
        (deref (& branded)))
      (tc_core.tc-selected-arena-brand-exact?
        ast.AstType.String
        (deref (& branded)))
      (not (tc_core.tc-selected-arena-brand-exact? foreign branded)))))

(test
  selected-arena-branded-signature
  (test.assert-true
    (tc-selected-arena-branded-signature-ok?)
    "an arena parameter's brand makes the call's (in r T) parameters owned, with exactly that brand"))

(test
  selected-inference-transactions
  (test.assert-true
    (compiler-typecheck-selected-inference-ok?)
    "selected inference keeps contextual occurrences, abandons probes, and validates body leases"))

;; Source inference and the selected graph share the original while checks.
;; Reusing syntax twice must still select two executions and fresh binders.
(define (tc-selected-while-case? [mode : i64]) : bool
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [ctx : tc_core.TcContext (tc-selected-test-context pools)]
    [name : i64 (ci.intern "selected-while-local")]
    [boolean : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.AstLiteral.Bool true)))]
    [number : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal (ast.ast-lit-int 42)))]
    [unit-id : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.Literal ast.AstLiteral.Unit))]
    [break-id : i64
      (ast.ast-node-pool-context-expr-push pools ast.AstExpr.Break)]
    [continue-id : i64
      (ast.ast-node-pool-context-expr-push pools ast.AstExpr.Continue)]
    [condition : i64
      (cond [(= mode 4) break-id] [(= mode 7) number] [else boolean])]
    [body : i64
      (cond
        [(= mode 0) continue-id]
        [(= mode 1) break-id]
        [(= mode 2)
          (let
            [inner : i64
              (ast.ast-node-pool-context-expr-push
                pools
                (ast.AstExpr.While
                  boolean
                  (ast.ast-expr-cons break-id (& (ast.ast-expr-list-new)))))]
            [items : ast.AstExprList (ast.ast-expr-list-new)]
            (ast.ast-expr-list-push (&mut items) inner)
            (ast.ast-expr-list-push (&mut items) continue-id)
            (ast.ast-node-pool-context-expr-push
              pools
              (ast.AstExpr.Begin items)))]
        [(or (= mode 3) (= mode 11))
          (tc-selected-test-let-id pools name ast.AstType.I64 number unit-id)]
        [(= mode 5) number]
        [(= mode 6)
          (let
            [unsupported : i64
              (ast.ast-node-pool-context-expr-push
                pools
                (ast.AstExpr.Ann
                  number
                  (ast.ast-node-pool-context-type-push pools ast.AstType.I64)))]
            [items : ast.AstExprList (ast.ast-expr-list-new)]
            (ast.ast-expr-list-push (&mut items) unsupported)
            (ast.ast-expr-list-push (&mut items) unit-id)
            (ast.ast-node-pool-context-expr-push
              pools
              (ast.AstExpr.Begin items)))]
        [(or (= mode 7) (= mode 10))
          (tc-selected-test-let-id pools name ast.AstType.Bool number unit-id)]
        [else unit-id])]
    [while-id : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (ast.AstExpr.While
          condition
          (ast.ast-expr-cons body (& (ast.ast-expr-list-new)))))]
    [expression : i64
      (cond
        [(= mode 8) break-id]
        [(= mode 9) continue-id]
        [(= mode 11)
          (let
            [items : ast.AstExprList (ast.ast-expr-list-new)]
            (ast.ast-expr-list-push (&mut items) while-id)
            (ast.ast-expr-list-push (&mut items) while-id)
            (ast.ast-node-pool-context-expr-push
              pools
              (ast.AstExpr.Begin items)))]
        [else while-id])]
    [intern-state : ci.InternCompatState
      (ci.intern-compat-state-capture-active)]
    [lease : (typed.TypedBodyLease intern-state)
      (tc-selected-test-lease ctx (& intern-state))]
    [selected-bindings-26 : tc_core.TcSelectedBindings
      (tc_core.tc-selected-bindings-new (& lease))]
    [store : typed.TypedStore (tc-selected-test-store (& lease))]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-empty-env-with-job-state (tc_core.tc-context-job-state ctx))]
    [saved : tc_core.TcTypeEnvScopedRuntimeSave
      (tc_core.tc-type-env-scoped-runtime-enter!
        (tc_core.tc-type-env-scoped-carrier-from-env env))]
    [initializers : i64
      (cfg test (tc_core.tc-let-binding-init-type-call-count-for-test) 0)]
    [accepted : bool
      (tc-selected-while-result?
        ctx
        env
        expression
        mode
        initializers
        (tc_core.tc-infer-selected-id
          ctx
          env
          expression
          ast.AstMaybeType.No
          (ownership.OwnershipSource
            (ownership.ownership-body-path "selected-while.tl")
            19
            3
            (ownership.ownership-expansion-none))
          (tc_core.tc-selected-capture
            (&mut store)
            (& lease)
            (&mut selected-bindings-26))))]
    [restored : bool (not (tc_core.tc-in-loop-target? env))]
    [query : bool
      (if (or
        (= mode 4)
        (= mode 5)
        (= mode 7)
        (= mode 8)
        (= mode 9)
        (= mode 10))
        true
        (match (tc_core.tc-expr-id ctx env expression)
          [(tc_core.ResultTcType.Ok (ast.AstType.Unit)) true]
          [_ false]))]
    (tc_core.tc-type-env-scoped-runtime-restore! saved)
    (typed.typed-store-retire! (&mut store))
    (and accepted restored query)))

(define (tc-selected-while-result?
  [ctx : tc_core.TcContext]
  [env : tc_core.TcTypeEnv]
  [expression : i64]
  [mode : i64]
  [_initializers : i64]
  [result : (tc_core.TcSelectedResult store lease intern bind)]) : bool
  (match result
    [(tc_core.TcSelectedResult.Err message sink)
      (match sink
        [(tc_core.TcSelectedSink.Query) false]
        [(tc_core.TcSelectedSink.Capture store _ associations)
          (and
            (or
              (= mode 4)
              (= mode 5)
              (= mode 7)
              (= mode 8)
              (= mode 9)
              (= mode 10))
            (= store.occurrence-count 0)
            (= store.binder-count 0)
            (= associations.len 0)
            ;; Both condition and body are invalid in mode 7. Condition failure
            ;; must win without inferring the later binding initializer.
            (or
              (!= mode 7)
              (and
                (string.contains message "while condition must be bool")
                (cfg
                  test
                  (=
                    (tc_core.tc-let-binding-init-type-call-count-for-test)
                    _initializers)
                  true)))
            (or (!= mode 5) (string.contains message "while body must be unit"))
            (or
              (and (!= mode 4) (!= mode 8) (!= mode 9))
              (string.contains message "requires enclosing scalar while"))
            (match (tc_core.tc-expr-id ctx env expression)
              [(tc_core.ResultTcType.Err query-message)
                (string.eq message query-message)]
              [_ false]))])]
    [(tc_core.TcSelectedResult.Ok (ast.AstType.Unit) occurrence sink)
      (match sink
        [(tc_core.TcSelectedSink.Query) false]
        [(tc_core.TcSelectedSink.Capture store lease associations)
          (and
            (= associations.len 0)
            (match occurrence
              [(tc_core.TcSelectedOccurrence.Unrepresented)
                (and
                  (= mode 6)
                  (= store.occurrence-count 0)
                  (= store.binder-count 0))]
              [(tc_core.TcSelectedOccurrence.Selected root)
                (let
                  [once? : bool
                    (cfg
                      test
                      (=
                        (-
                          (tc_core.tc-let-binding-init-type-call-count-for-test)
                          _initializers)
                        (cond [(= mode 3) 1] [(= mode 11) 2] [else 0]))
                      true)]
                  [type : typed.TypedTypeId
                    (match (typed.typed-type-add! store lease ast.AstType.Unit)
                      [(typed.TypedTypeIdResult.Ok type) type]
                      [_ (io.panic "selected while: return type")])]
                  [normalized : bool
                    (match (ownership_normalize.ownership-normalize!
                      store
                      lease
                      root
                      type
                      (__tl_make-array
                        ownership_normalize.OwnershipNormalizeTypeClass
                        0)
                      (ownership_normalize.ownership-normalize-default-limits))
                      [(ownership_normalize.OwnershipNormalizeResult.Ok output)
                        (and
                          (=
                            (array-length output.body.blocks)
                            (if (or (= mode 2) (= mode 11))
                              7
                              4))
                          (or (!= mode 11) (= store.binder-count 2)))]
                      [_ false])]
                  (and once? normalized))]))])]
    [_ false]))

(define (tc-selected-while-ok?) : bool
  (let
    [mode : i64 0]
    (while (< mode 12)
      (unless
        (tc-selected-while-case? mode)
        (io.panic
          (str_cat.str-cat "selected while: mode " (string.int->string mode))))
      (set! mode (+ mode 1)))
    true))

;; The failed-operand channel (#8871): a noted node is only re-checked for the
;; generic `expr-type` failure and only inside the context's pool, and every
;; call takes the note, used or not.
(test
  macro-failed-operand-diagnostic-guards-the-noted-node
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 8 8)]
    [ctx : tc_core.TcContext (tc-literal-pool-test-context pools)]
    [env : tc_core.TcTypeEnv (tc_core.tc-type-env-new)]
    [state : ctfe_support.CompilerCtfeMacroState
      (tc_core.tc-context-ctfe-macro-state ctx)]
    [generic : String (ctfe_support.ctfe-expr-type-untyped-message)]
    (ctfe_support.ctfe-failed-operand-note-for-state! state 1000000 pools)
    (let
      [out : cdiag.CompilerDiagnostic
        (tc_core.macro-failed-operand-diagnostic
          ctx
          env
          (cdiag.compiler-diagnostic-at-start
            ""
            (ctfe_support.ctfe-expr-type-untyped-message)))]
      (test.assert-true
        (string.eq (cdiag.compiler-diagnostic-message (& out)) generic)
        "a node outside the pool is never read")
      (test.assert-i64-eq
        (ctfe_support.ctfe-failed-operand-take-for-state! state)
        -1
        "the out-of-pool note was taken"))
    (ctfe_support.ctfe-failed-operand-note-for-state! state 0 pools)
    (let
      [out : cdiag.CompilerDiagnostic
        (tc_core.macro-failed-operand-diagnostic
          ctx
          env
          (cdiag.compiler-diagnostic-at-start "" "a macro's own error"))]
      (test.assert-true
        (string.eq
          (cdiag.compiler-diagnostic-message (& out))
          "a macro's own error")
        "another failure keeps its diagnostic")
      (test.assert-i64-eq
        (ctfe_support.ctfe-failed-operand-take-for-state! state)
        -1
        "an unused note is still taken"))))

;; An implicit borrow of a call argument borrows the argument's own node and
;; adds no row to the pool (#8411).
(test
  tc-call-effective-arg-expr-borrows-the-argument-node
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 64 8)]
    [name : i64 (ci.intern "auto-borrow-operand")]
    [var : i64 (ast.ast-node-pool-context-expr-push pools (Var name))]
    [arg : i64
      (ast.ast-expr-source-view-with-pools
        pools
        var
        (ast.ast-source-span 2 3 2 22))]
    [want : ast.AstType
      (ast.ast-ty-ref-with-pools
        pools
        (ci.intern "auto-borrow-region")
        (& (String)))]
    [ctx : tc_core.TcContext (tc-literal-pool-test-context pools)]
    [env : tc_core.TcTypeEnv
      (tc_core.tc-bind-id (tc_core.tc-empty-env) name (String))]
    [saved : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    (let
      [rows : i64 (ast.ast-node-pool-context-expr-len pools)]
      [operand : i64
        (match (tc_core.tc-call-effective-arg-expr
          ctx
          env
          arg
          (tc_core.tc-context-expr-get ctx arg)
          want)
          [(Ok (Borrow mutable _ operand))
            (if mutable
              -1
              operand)]
          [_ -1])]
      [rows-after : i64 (ast.ast-node-pool-context-expr-len pools)]
      (unsafe
        (ast.ast-node-pool-context-install! saved))
      (test.assert-i64-eq
        operand
        arg
        "the implicit borrow borrows the argument's own node")
      (test.assert-i64-eq rows-after rows "the implicit borrow adds no row"))))

(cfg
  test
  ;; The capture of ARG (#8884), with a caller-origin marker when RECORD?.
  (define (tc-caller-marker-test-capture
    [ctx : tc_core.TcContext]
    [arg : i64]
    [record? : bool]) : i64
    (tc_core.macro-captured-expr-node
      ctx
      (tc_core.tc-context-expr-cell-address-live ctx)
      (tc_core.tc-context-type-cell-address-live ctx)
      arg
      (tc_core.tc-context-expr-get ctx arg)
      record?)))

(cfg
  test
  ;; The node a caller-origin marker capture wraps: OUT is a source-span view
  ;; over MacroExpansion(node, caller, NAME) with SPAN, or -1 for any other
  ;; shape or marker name.
  (define (tc-caller-marker-test-wrapped
    [ctx : tc_core.TcContext]
    [out : i64]
    [name : i64]
    [span : ast.AstSourceSpan]) : i64
    (let
      [marker : i64 (tc_core.tc-context-span-wrapper-inner (& ctx) out)]
      (if (< marker 0)
        -1
        (match (tc_core.tc-context-expr-view-span ctx out)
          [(Some view-span)
            (match (tc_core.tc-context-expr-get ctx marker)
              [(MacroExpansion node _ marker-name)
                (if (and
                  (= marker-name name)
                  (ast.ast-source-span-eq? view-span span))
                  node
                  -1)]
              [_ -1])]
          [(No) -1])))))

(test
  macro-captured-expr-node-caller-marker-shapes
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 64 8)]
    [span : ast.AstSourceSpan (ast.ast-source-span 3 5 3 9)]
    [inner-span : ast.AstSourceSpan (ast.ast-source-span 3 6 3 8)]
    [var : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (Var (ci.intern "caller-marker-operand")))]
    [var-arg : i64 (ast.ast-expr-source-view-with-pools pools var span)]
    [call : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (Call var (ast.ast-expr-list-new)))]
    [call-arg : i64 (ast.ast-expr-source-view-with-pools pools call span)]
    [nested-arg : i64
      (ast.ast-expr-source-view-with-pools
        pools
        (ast.ast-expr-source-view-with-pools pools var inner-span)
        span)]
    [text : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (Literal (String (ci.intern "caller-marker-text"))))]
    [text-arg : i64 (ast.ast-expr-source-view-with-pools pools text span)]
    ;; An operand that is itself an expansion frame (a macro call's output)
    ;; and one that is already a compact caller-origin marker.
    [frame-arg : i64
      (ast.ast-expr-source-view-with-pools
        pools
        (ast.ast-node-pool-context-expr-push
          pools
          (MacroExpansion
            var
            (tc_core.macro-expansion-provenance-id -1 -1)
            (ci.intern "caller-marker-macro")))
        span)]
    [marked-arg : i64
      (ast.ast-expr-source-view-with-pools
        pools
        (ast.ast-node-pool-context-expr-push
          pools
          (MacroExpansion
            var
            (tc_core.macro-expansion-provenance-id -1 -1)
            (ctfe_support.ctfe-compact-caller-origin-name)))
        span)]
    [ctx : tc_core.TcContext (tc-literal-pool-test-context pools)]
    [saved : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    ;; Unobserved: the compact marker takes the operand's span-wrapper place.
    (test.assert-i64-eq
      (tc-caller-marker-test-wrapped
        ctx
        (tc-caller-marker-test-capture ctx var-arg true)
        (ctfe_support.ctfe-compact-caller-origin-name)
        span)
      var
      "a plain operand's compact marker wraps its semantic node")
    ;; A call keeps its row: the expansion walk frames a macro call with the
    ;; span-wrapper row directly above it. A nested view keeps its distinct span.
    (test.assert-i64-eq
      (tc-caller-marker-test-wrapped
        ctx
        (tc-caller-marker-test-capture ctx call-arg true)
        -1
        span)
      call-arg
      "a call operand keeps its span-wrapper row under a -1 marker")
    (test.assert-i64-eq
      (tc-caller-marker-test-wrapped
        ctx
        (tc-caller-marker-test-capture ctx nested-arg true)
        -1
        span)
      nested-arg
      "a nested source view keeps its row under a -1 marker")
    ;; A marker over a marker: an expansion frame and a compact marker are
    ;; both recognized by the span-wrapper row directly above them, so the new
    ;; marker goes over that row.
    (test.assert-i64-eq
      (tc-caller-marker-test-wrapped
        ctx
        (tc-caller-marker-test-capture ctx frame-arg true)
        -1
        span)
      frame-arg
      "an expansion-frame operand keeps its span-wrapper row under a -1 marker")
    (test.assert-i64-eq
      (tc-caller-marker-test-wrapped
        ctx
        (tc-caller-marker-test-capture ctx marked-arg true)
        -1
        span)
      marked-arg
      "a marked operand keeps its span-wrapper row under a -1 marker")
    ;; A string literal is copied, never aliased.
    (let
      [copy : i64
        (tc-caller-marker-test-wrapped
          ctx
          (tc-caller-marker-test-capture ctx text-arg true)
          (ctfe_support.ctfe-compact-caller-origin-name)
          span)]
      (test.assert-true
        (and (>= copy 0) (!= copy text))
        "a string operand's compact marker wraps a fresh literal")
      (test.assert-true
        (match (tc_core.tc-context-expr-get ctx copy)
          [(Literal (String id)) (= id (ci.intern "caller-marker-text"))]
          [_ false])
        "the copied literal keeps its text"))
    ;; Without a marker, the operand stays as it was; a string is still
    ;; copied, under its own span.
    (test.assert-i64-eq
      (tc-caller-marker-test-capture ctx var-arg false)
      var-arg
      "an unmarked operand is the argument itself")
    (test.assert-true
      (let
        [unmarked-text : i64 (tc-caller-marker-test-capture ctx text-arg false)]
        [copy : i64
          (tc_core.tc-context-span-wrapper-inner (& ctx) unmarked-text)]
        (and
          (>= copy 0)
          (!= copy text)
          (match (tc_core.tc-context-expr-view-span ctx unmarked-text)
            [(Some view-span) (ast.ast-source-span-eq? view-span span)]
            [(No) false])))
      "an unmarked string operand is a spanned copy")
    ;; A job with a semantic observer keeps the operand's own row under a -1
    ;; marker: its semantic facts are keyed by the span-wrapper rows the check
    ;; visits.
    (tc_core.tc-job-state-set-semantic-observer!
      (tc_core.tc-context-job-state ctx)
      (tc_core.TcSemanticObserver 1))
    (let
      [observed : i64
        (tc-caller-marker-test-wrapped
          ctx
          (tc-caller-marker-test-capture ctx var-arg true)
          -1
          span)]
      [observed-text : i64
        (tc-caller-marker-test-wrapped
          ctx
          (tc-caller-marker-test-capture ctx text-arg true)
          -1
          span)]
      (tc_core.tc-job-state-set-semantic-observer!
        (tc_core.tc-context-job-state ctx)
        (tc_core.TcSemanticObserver 0))
      (unsafe
        (ast.ast-node-pool-context-install! saved))
      (test.assert-i64-eq
        observed
        var-arg
        "an observed operand's marker wraps its span-wrapper row")
      (test.assert-true
        (let
          [copy : i64
            (tc_core.tc-context-span-wrapper-inner (& ctx) observed-text)]
          (and
            (>= copy 0)
            (!= copy text)
            (match (tc_core.tc-context-expr-view-span ctx observed-text)
              [(Some view-span) (ast.ast-source-span-eq? view-span span)]
              [(No) false])))
        "an observed string operand's marker wraps a spanned copy"))))

(cfg
  test
  ;; The node under OUT's caller-origin marker when OUT is a source-span view
  ;; over MacroExpansion(node, caller, -1), or -1.
  (define (tc-initializer-marker-test-inner
    [pools : ast.AstNodePoolContext]
    [out : i64]) : i64
    (let
      [marker : i64 (tc_core.tc-expr-span-wrapper-inner (& pools) out)]
      (if (< marker 0)
        -1
        (match (ast.ast-node-pool-context-expr-get pools marker)
          [(MacroExpansion node _ name)
            (if (= name -1)
              node
              -1)]
          [_ -1])))))

;; The CTFE route marks a binding clause's initializer with a -1 caller-origin
;; marker over the inner node of the initializer's span-wrapper row. Over a
;; compact marker (#8884) it keeps that span-wrapper row, the compact operand's
;; view.
(test
  ctfe-caller-origin-expr-node-keeps-a-compact-marker-view
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 64 8)]
    [span : ast.AstSourceSpan (ast.ast-source-span 2 3 2 9)]
    [var : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (Var (ci.intern "initializer-operand")))]
    [plain : i64 (ast.ast-expr-source-view-with-pools pools var span)]
    [compact : i64
      (ast.ast-expr-source-view-with-pools
        pools
        (ast.ast-node-pool-context-expr-push
          pools
          (MacroExpansion
            var
            (tc_core.macro-expansion-provenance-id -1 -1)
            (ctfe_support.ctfe-compact-caller-origin-name)))
        span)]
    [ty : ast.AstType
      (Region
        (ctfe_support.ctfe-caller-origin-expr-type-id)
        (ci.intern-composite-pair-id
          (ci.intern "initializer-path")
          (ast.ast-node-pool-context-type-push pools (I64))))]
    (test.assert-i64-eq
      (tc-initializer-marker-test-inner
        pools
        (ctfe_support.ctfe-caller-origin-expr-node-with-pools
          pools
          plain
          (& ty)))
      var
      "an initializer's marker goes over its span-wrapper row's inner node")
    (test.assert-i64-eq
      (tc-initializer-marker-test-inner
        pools
        (ctfe_support.ctfe-caller-origin-expr-node-with-pools
          pools
          compact
          (& ty)))
      compact
      "over a compact marker, it keeps the marker's source-span view")))

(cfg
  test
  (test
    macro-generated-decls-memo-module-scope
    (let
      [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
      [state : tc_core.TcMacroState (tc_core.tc-job-state-macro-state job)]
      [module-a : i64 (ci.intern "decls.memo.scope.a")]
      [module-b : i64 (ci.intern "decls.memo.scope.b")]
      [key-a : i64
        (tc_core.macro-generated-decls-identity-id
          state
          module-a
          "same-expansion")]
      [key-b : i64
        (tc_core.macro-generated-decls-identity-id
          state
          module-b
          "same-expansion")]
      (test.assert-true
        (!= key-a key-b)
        "consumer module participates in memo identity")
      (test.assert-i64-eq
        key-a
        (tc_core.macro-generated-decls-identity-id
          state
          module-a
          "same-expansion")
        "same module identity is stable")
      (tc_core.macro-generated-decls-memo-put!
        state
        module-a
        "same-expansion"
        (memo-test-decls 1)
        0)
      (test.assert-true
        (match (tc_core.macro-generated-decls-memo-get
          state
          module-b
          "same-expansion")
          [(No) true]
          [_ false])
        "other module has no admitted expansion")
      (tc_core.macro-generated-decls-memo-put!
        state
        module-b
        "same-expansion"
        (memo-test-decls 2)
        0)
      (test.assert-i64-eq
        (match (tc_core.macro-generated-decls-memo-get
          state
          module-a
          "same-expansion")
          [(Some decls _) (ast.ast-decl-list-len (& decls))]
          [_ -1])
        1
        "first scope retains its own output")
      (test.assert-i64-eq
        (match (tc_core.macro-generated-decls-memo-get
          state
          module-b
          "same-expansion")
          [(Some decls _) (ast.ast-decl-list-len (& decls))]
          [_ -1])
        2
        "second scope retains its own output")
      (test.assert-true
        (!=
          (tc_core.macro-decls-segment-scope state module-a 0)
          (tc_core.macro-decls-segment-scope state module-a 1))
        "output segment participates in memo scope")
      (test.assert-i64-eq
        (tc_core.macro-decls-segment-scope state module-a 1)
        (tc_core.macro-decls-segment-scope state module-a 1)
        "same segment scope is stable")
      (tc_core.macro-generated-decls-memo-put!
        state
        (tc_core.macro-decls-segment-scope state module-a 0)
        "segment-expansion"
        (memo-test-decls 1)
        0)
      (test.assert-true
        (match (tc_core.macro-generated-decls-memo-get
          state
          (tc_core.macro-decls-segment-scope state module-a 1)
          "segment-expansion")
          [(No) true]
          [_ false])
        "another segment of the same owner has no admitted output")
      (tc_core.macro-generated-decls-memo-reset! state)
      (test.assert-true
        (match (tc_core.macro-generated-decls-memo-get
          state
          module-a
          "same-expansion")
          [(No) true]
          [_ false])
        "reset invalidates all module admissions")
      (tc_core.tc-job-state-retire-owned-storage! job))))

(test
  macro-unqualified-import-cache-clears-live-key-storage
  (let
    [owner : i64 (arena.tl_arena_make_small)]
    [state-a : tc_core.TcMacroState
      (in-arena
        (unsafe
          (arena.from-raw-handle owner))
        (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new)))]
    [state-b : tc_core.TcMacroState
      (tc_core.tc-job-state-macro-state (tc_core.tc-job-state-new))]
    [_ready-a : unit (tc_core.macro-unqualified-import-cache-ensure! state-a)]
    [_ready-b : unit (tc_core.macro-unqualified-import-cache-ensure! state-b)]
    [keys-a : (__tl_dyn-array i64)
      (tc_core.tc-macro-import-index-array state-a unqualified-module-keys)]
    [names-a : (__tl_dyn-array i64)
      (tc_core.tc-macro-import-index-array state-a unqualified-name-keys)]
    [values-a : (__tl_dyn-array i64)
      (tc_core.tc-macro-import-index-array state-a unqualified-values)]
    [keys-b : (__tl_dyn-array i64)
      (tc_core.tc-macro-import-index-array state-b unqualified-module-keys)]
    (test.assert-i64-eq
      (array-length keys-a)
      65536
      "the full cache remains allocated")
    (set! (array-ref keys-b 0) 42)
    (set! (array-ref keys-b 65535) 84)
    ;; A valid generation keeps live keys. Every invalidation cause must clear
    ;; all keys while retaining the unused name/value payload and the other job.
    (for [scenario (iterator.range 0 4)]
      (for [index (iterator.range 0 65536)]
        (set! (array-ref keys-a index) (+ index 1))
        (set! (array-ref names-a index) (- index 7))
        (set! (array-ref values-a index) (+ index 9)))
      (tc_core.tc-macro-import-index-control-set! state-a 11 123)
      (when
        (> scenario 0)
        (tc_core.tc-macro-import-index-control-set!
          state-a
          (cond [(= scenario 1) 14] [(= scenario 2) 12] [else 13])
          -1))
      ;; The current owner has never been rewound: array-zero's fresh-storage
      ;; shortcut would leave these deliberately overwritten live keys intact.
      (in-arena
        (unsafe
          (arena.from-raw-handle owner))
        (tc_core.macro-unqualified-import-cache-initialize! state-a))
      (let
        [exact : bool true]
        (for [index (iterator.range 0 65536)]
          (set!
            exact
            (and
              exact
              (=
                (array-ref keys-a index)
                (if (= scenario 0)
                  (+ index 1)
                  0))
              (= (array-ref names-a index) (- index 7))
              (= (array-ref values-a index) (+ index 9)))))
        (test.assert-true
          exact
          "invalidation clears every live key and only keys"))
      (test.assert-i64-eq
        (tc_core.tc-macro-import-index-control state-a 11)
        (if (= scenario 0)
          123
          0)
        "only invalidation resets the cache count")
      (test.assert-true
        (and (= (array-ref keys-b 0) 42) (= (array-ref keys-b 65535) 84))
        "another live job retains its boundary keys"))
    (unsafe
      (arena.tl_arena_destroy owner))))

(cfg
  test
  (test
    selected-let-keeps-hints-after-unrepresented-binding
    (ast_tests.with-test-interns
      (let
        [_builtins : unit (cbi.compiler-builtin-initialize-for-parse!)]
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [job : tc_core.TcJobState (tc_core.tc-serial-job-state)]
        [hints : tc_core.TcInlayHintState
          (tc_core.tc-job-state-inlay-hints job)]
        [_reset : unit (tc_core.tc-inlay-hints-reset-for-state! hints)]
        [_enable : unit (tc_core.tc-inlay-hints-enable-for-state! hints)]
        [ctx : tc_core.TcContext (tc-selected-test-context pools)]
        [expression : i64
          (match (parser.parse-ast-expr-with-pools
            (parser.compiler-parse-dispatch-env)
            pools
            (macro-output-source-sexpr
              "(let [p (tuple 1 2)]\n  (let [total 41]\n    total))"))
            [(Ok id) id]
            [_ (io.panic "selected let hint fixture must parse")])]
        [env : tc_core.TcTypeEnv (tc_core.tc-empty-env-with-job-state job)]
        [intern-state : ci.InternCompatState
          (ci.intern-compat-state-capture-active)]
        [lease : (typed.TypedBodyLease intern-state)
          (tc-selected-test-lease ctx (& intern-state))]
        [bindings : tc_core.TcSelectedBindings
          (tc_core.tc-selected-bindings-new (& lease))]
        [store : typed.TypedStore (tc-selected-test-store (& lease))]
        [saved : tc_core.TcTypeEnvScopedRuntimeSave
          (tc_core.tc-type-env-scoped-runtime-enter!
            (tc_core.tc-type-env-scoped-carrier-from-env env))]
        [accepted? : bool
          (match (tc_core.tc-infer-selected-id
            ctx
            env
            expression
            ast.AstMaybeType.No
            (tc_core.tc-infer-unlocated-source)
            (tc_core.tc-selected-capture (&mut store) (& lease) (&mut bindings)))
            [(tc_core.TcSelectedResult.Ok
                (ast.AstType.I32)
                (tc_core.TcSelectedOccurrence.Unrepresented)
                _)
              true]
            [_ false])]
        [initializer-hint? : bool false]
        [use-hint? : bool false]
        (tc_core.tc-type-env-scoped-runtime-restore! saved)
        (typed.typed-store-retire! (&mut store))
        (for [i
          (iterator.range 0 (tc_core.tc-inlay-hints-size-for-state hints))]
          (let
            [line : i64 (tc_core.tc-inlay-hint-line-at-for-state hints i)]
            [col : i64 (tc_core.tc-inlay-hint-col-at-for-state hints i)]
            (when
              (string.eq
                (tc_core.tc-inlay-hint-type-at-for-state hints i)
                "i32")
              (cond
                [(and (= line 2) (= col 15)) (set! initializer-hint? true)]
                [(and (= line 3) (= col 5)) (set! use-hint? true)]
                [else unit]))))
        (tc_core.tc-inlay-hints-reset-for-state! hints)
        (test.assert-true
          accepted?
          "the tuple forces the let to be unrepresented")
        (test.assert-true initializer-hint? "the later binding has an i32 hint")
        (test.assert-true use-hint? "the later variable use has a type")))))

(cfg
  test
  (define (tc-test-selected-scope-facts
    [snapshot : (& snapshot facts.CompilerSemanticFacts)]) : unit
    (let
      [parameter-count : i64 0]
      [lambda-owner : i64 -1]
      [lambda-use? : bool false]
      (for [i
        (iterator.range
          0
          (facts.compiler-semantic-facts-binding-count snapshot))]
        (match (facts.compiler-semantic-facts-binding-at snapshot i)
          [(facts.CompilerSemanticBindingLookup.Found binding)
            (when
              (string.eq (& binding.name) "lambda-arg")
              (match (facts.compiler-semantic-facts-function-at
                snapshot
                binding.function)
                [(facts.CompilerSemanticFunctionLookup.Found owner)
                  (test.assert-string-eq
                    (& owner.identity.name)
                    ""
                    "binding belongs to the lambda")]
                [_ (test.assert-true false "lambda owner must exist")])
              (match binding.kind
                [(facts.CompilerSemanticFactIdentityKind.Parameter)
                  (when
                    (> binding.span.start-line 0)
                    (+= parameter-count 1)
                    (set! lambda-owner binding.function))]
                [_ unit]))]
          [_ unit]))
      (test.assert-i64-eq
        parameter-count
        1
        "lambda argument has one source token")
      (for [i
        (iterator.range
          0
          (facts.compiler-semantic-facts-expression-count snapshot))]
        (match (facts.compiler-semantic-facts-expression-at snapshot i)
          [(facts.CompilerSemanticFactLookup.Found fact)
            (when
              (string.eq (& fact.resolved-value.name) "lambda-arg")
              (test.assert-i64-eq
                fact.function
                lambda-owner
                "lambda argument use belongs to the lambda")
              (set! lambda-use? true))]
          [_ unit]))
      (test.assert-true lambda-use? "lambda argument use is observed"))))

(cfg
  test
  (test
    selected-scope-semantic-facts
    (ast_tests.with-test-interns
      (let
        [path : String "selected_scope_facts.tl"]
        [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [parse-state : parser.CompilerParseState
          (parser.compiler-parse-state-new)]
        [_origins : unit
          (parser.compiler-parse-state-set-binding-origins!
            (&mut parse-state)
            true)]
        [cfgs : sym_i64_env.SymI64Env
          (parser.compiler-parse-state-cfgs
            (& parse-state)
            (check.compiler-check-language-cfgs))]
        [decls : ast.AstDeclList
          (match (parser.parse-ast-source-recovery-diagnostic-with-cfg
            (string.copy (& path))
            "(define (immediate) : i64
               ((lambda ([lambda-arg : i64]) : i64 (+ lambda-arg 1)) 41))"
            cfgs)
            [(Parsed (Program decls) _) (deref decls)]
            [_ (io.panic "immediate lambda fixture must parse")])]
        [recorder : facts.CompilerSemanticFactRecorder
          (facts.compiler-semantic-fact-recorder-new
            (&
              (__tl_make-array
                (facts.CompilerSemanticFactSource
                  (string.copy (& path))
                  (__tl_make-array i64 0)
                  (__tl_make-array i64 0)
                  (__tl_make-array i64 0)
                  false)))
            false)]
        (tc_core.tc-job-state-set-parser-control!
          job
          (parser.compiler-parse-state-control-addr (& parse-state)))
        (tc_core.tc-job-state-set-semantic-observer!
          job
          (facts.compiler-semantic-fact-recorder-observer recorder))
        (let
          [result : check.ResultCompilerCheck
            (check.compiler-check-program
              (string.copy (& path))
              decls
              (ast.ast-decl-root-path-cons path (ast.ast-decl-path-list-new))
              (svec.new)
              cfgs
              ""
              job)]
          (tc_core.tc-job-state-set-semantic-observer!
            job
            (tc_core.TcSemanticObserver 0))
          (match result
            [(check.ResultCompilerCheck.Ok _ _)
              (let
                [snapshot : facts.CompilerSemanticFacts
                  (facts.compiler-semantic-fact-recorder-finish! recorder)]
                (tc-test-selected-scope-facts (& snapshot)))]
            [(check.ResultCompilerCheck.Err diagnostics _)
              (let
                [first : cdiag.CompilerDiagnostic
                  (cdiag.compiler-diagnostic-list-first (deref diagnostics))]
                (io.panic (cdiag.compiler-diagnostic-message (& first))))])
          (parser.compiler-parse-origin-reset!
            (parser.compiler-parse-array-data-addr parse-state.semantic-origins))
          (tc_core.compiler-typecheck-reset-file-state-for-job! job))))))

(cfg
  test
  (define (tc-test-selected-scope-body-id [ctx : tc_core.TcContext] [id : i64]) : i64
    (match (ast.ast-expr-unspan-with-segment-bases
      (tc_core.tc-context-expr-bases ctx)
      (& (tc_core.tc-context-expr-get ctx id)))
      [(ast.AstExpr.Match payload)
        (match (__tl-box-place payload)
          [(ast.AstMatch.Match _ arms)
            (match (ast.ast-match-arm-list-get
              (& arms)
              0
              (ast.ast-match-arm-fallback))
              [(ast.AstMatchArm.Arm _ body-id) body-id])])]
      [(ast.AstExpr.WithResource payload)
        (match (__tl-box-place payload)
          [(ast.AstWithResource.WithResource _ body)
            (ast.ast-expr-list-get (& body) 0 -1)])]
      [_ -1])))

(cfg
  test
  (test
    selected-scope-checks-reachable-lambda-moves
    (ast_tests.with-test-interns
      (let
        [caller-pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-new-with-capacities 64 32)]
        [_install : unit
          (unsafe
            (ast.ast-node-pool-context-install! pools))]
        [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [ctx : tc_core.TcContext
          (tc_core.tc-context-new-with-source-names-and-job-state
            (ast.ast-program (ast.ast-decl-list-new))
            (csym.compiler-symbols-empty)
            (csym.compiler-registries-empty)
            ""
            cbi.compiler-builtin-id-fix-empty
            pools
            (ci.intern-source-name-session-capture-active-handle)
            job)]
        [env : tc_core.TcTypeEnv (tc-selected-query-staging-env pools job)]
        [intern-state : ci.InternCompatState
          (ci.intern-compat-state-capture-active)]
        [lease : (typed.TypedBodyLease intern-state)
          (match (tc_core.tc-selected-body-lease! (& ctx) (& intern-state))
            [(tc_core.TcSelectedBodyLeaseResult.Ok lease) lease]
            [_ (io.panic "could not lease scope fixture body")])]
        ;; The staging environment gives query-callee a type without a graph callee.
        [cases : (Array String 3)
          (array
            "(query-callee 0 0 0 0 0 0 0 0)"
            "(match (query-callee 0 0 0 0 0 0 0 0)
               [1 (lambda ([owned : String]) : String (let [_moved : String owned] owned))]
               [_ (lambda ([other : String]) : String other)])"
            "(with ([item (query-callee 0 0 0 0 0 0 0 0) query-cleanup])
               (lambda ([owned : String]) : String (let [_moved : String owned] owned)))")]
        (for [i (iterator.range 0 3)]
          (let
            [id : i64
              (match (parser.parse-ast-expr-with-pools
                (parser.compiler-parse-dispatch-env)
                pools
                (macro-output-source-sexpr
                  (string.copy (& (array-ref cases i)))))
                [(Ok value) value]
                [_ (io.panic "selected scope fixture must parse")])]
            [bindings : tc_core.TcSelectedBindings
              (tc_core.tc-selected-bindings-new (& lease))]
            [store : typed.TypedStore (tc-selected-test-store (& lease))]
            [saved : tc_core.TcTypeEnvScopedRuntimeSave
              (tc_core.tc-type-env-scoped-runtime-enter-env! env)]
            [carrier : tc_core.TcTypeEnvScopedCarrier
              (tc_core.tc-type-env-scoped-runtime-current env)]
            [state : TcTestExpressionObserver
              (TcTestExpressionObserver
                (tc-test-selected-scope-body-id ctx id)
                (__tl_make-array 0 0))]
            [observer : tc_core.TcSemanticObserver
              (tc_core.tc-semantic-observer-new
                (unsafe
                  (cast (ptr->int (ptr-addr-of state)) : i64))
                tc-test-observe-expression!)]
            (match (tc_core.tc-selected-bindings-pin!
              (&mut bindings)
              (& lease)
              (& carrier))
              [(typed.TypedResult.Ok _) unit]
              [_ (io.panic "could not pin scope fixture bindings")])
            (tc_core.tc-job-state-set-semantic-observer! job observer)
            (tc_core.tc-context-set-semantic-observer! ctx observer)
            (match (tc_core.tc-infer-selected-id
              ctx
              env
              id
              ast.AstMaybeType.No
              (ownership.OwnershipSource
                (ownership.ownership-body-path "selected_scope.tl")
                1
                1
                (ownership.ownership-expansion-none))
              (tc_core.tc-selected-capture
                (&mut store)
                (& lease)
                (&mut bindings)))
              [(tc_core.TcSelectedResult.Err message _)
                (test.assert-true
                  (and
                    (> i 0)
                    (string.contains message "use of moved value `owned`"))
                  message)]
              [(tc_core.TcSelectedResult.Ok _ occurrence _)
                (test.assert-true
                  (and
                    (= i 0)
                    (not (tc_core.tc-selected-represented? (& occurrence))))
                  "prefix is unrepresented and Capture rejects the move in each reachable lambda")])
            (tc_core.tc-context-set-semantic-observer!
              ctx
              (tc_core.TcSemanticObserver 0))
            (tc_core.tc-job-state-set-semantic-observer!
              job
              (tc_core.TcSemanticObserver 0))
            (tc_core.tc-type-env-scoped-runtime-restore! saved)
            (typed.typed-store-retire! (&mut store))
            (when
              (> i 0)
              (test.assert-i64-eq
                (array-ref state.events 0)
                1
                "reachable lambda is observed"))))
        (tc_core.compiler-typecheck-reset-file-state-for-job! job)
        (unsafe
          (ast.ast-node-pool-context-install! caller-pools))
        (ast.ast-node-pool-context-destroy-storage! pools)))))

(cfg
  test
  (defstruct TcTestExpressionObserver
    (watched i64)
    (events (__tl_dyn-array i64))))

(cfg
  test
  (define (tc-test-observe-expression!
    [address : i64]
    [_ctx : tc_core.TcContext]
    [_env : tc_core.TcTypeEnv]
    [event : tc_core.TcSemanticEvent]) : unit
    (let
      [state : TcTestExpressionObserver
        (unsafe
          (ptr-read (int->ptr address : (Ptr TcTestExpressionObserver))))]
      (match event
        [(tc_core.TcSemanticEvent.ExpressionEnter expression)
          (when (= expression state.watched) (+= (array-ref state.events 0) 1))]
        [(tc_core.TcSemanticEvent.Expression expression _ _)
          (when (= expression state.watched) (+= (array-ref state.events 1) 1))]
        [_ unit]))))

(cfg
  test
  (test
    selected-unary-mismatch-retries-without-capture
    (ast_tests.with-test-interns
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [ctx : tc_core.TcContext (tc-selected-test-context pools)]
        [name : i64 (ci.intern "x")]
        [variable : i64 (ast.ast-node-pool-context-expr-push pools (Var name))]
        [operand : ast.AstExpr
          (Begin (ast.ast-expr-cons variable (& (ast.ast-expr-list-new))))]
        [operand-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (Begin (ast.ast-expr-cons variable (& (ast.ast-expr-list-new)))))]
        [expression : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (Unary ast.AstUnOp.Not operand-id))]
        [job : tc_core.TcJobState (tc_core.tc-context-job-state ctx)]
        [env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env-with-job-state job)
            name
            ast.AstType.I64)]
        [state : TcTestExpressionObserver
          (TcTestExpressionObserver variable (__tl_make-array 0 0))]
        [observer : tc_core.TcSemanticObserver
          (tc_core.tc-semantic-observer-new
            (unsafe
              (cast (ptr->int (ptr-addr-of state)) : i64))
            tc-test-observe-expression!)]
        [intern-state : ci.InternCompatState
          (ci.intern-compat-state-capture-active)]
        [lease : (typed.TypedBodyLease intern-state)
          (tc-selected-test-lease ctx (& intern-state))]
        [bindings : tc_core.TcSelectedBindings
          (tc_core.tc-selected-bindings-new (& lease))]
        [store : typed.TypedStore (tc-selected-test-store (& lease))]
        [before : u64 store.next-serial]
        (match (tc_core.tc-infer-selected
          ctx
          env
          operand
          typed.TypedSyntax.Generated
          (ast.AstMaybeType.Some ast.AstType.Bool)
          (tc_core.tc-infer-unlocated-source)
          false
          (tc_core.tc-selected-capture (&mut store) (& lease) (&mut bindings)))
          [(tc_core.TcSelectedResult.Ok
              (ast.AstType.I64)
              (tc_core.TcSelectedOccurrence.Unrepresented)
              _)
            unit]
          [_ (io.panic "the contextual operand must retain its i64 type")])
        (let
          [start : u64 store.next-serial]
          [operand-handles : u64 (- start before)]
          (tc_core.tc-job-state-set-semantic-observer! job observer)
          (tc_core.tc-context-set-semantic-observer! ctx observer)
          (let
            [rejected? : bool
              (match (tc_core.tc-infer-selected-id
                ctx
                env
                expression
                (ast.AstMaybeType.Some ast.AstType.Bool)
                (tc_core.tc-infer-unlocated-source)
                (tc_core.tc-selected-capture
                  (&mut store)
                  (& lease)
                  (&mut bindings)))
                [(tc_core.TcSelectedResult.Err message _)
                  (string.contains message "not")]
                [_ false])]
            (tc_core.tc-context-set-semantic-observer!
              ctx
              (tc_core.TcSemanticObserver 0))
            (tc_core.tc-job-state-set-semantic-observer!
              job
              (tc_core.TcSemanticObserver 0))
            (test.assert-true rejected? "not rejects the i64 operand")
            (test.assert-i64-eq
              (array-ref state.events 0)
              1
              "operand enters once")
            (test.assert-i64-eq
              (array-ref state.events 1)
              1
              "operand exits once")
            (test.assert-true
              (= (- store.next-serial start) (+ operand-handles (cast 1 : u64)))
              "only the unary and contextual operand attempts mint handles")
            (test.assert-i64-eq
              store.occurrence-count
              0
              "no occurrence survives")
            (typed.typed-store-retire! (&mut store))))))))

(cfg
  test
  (test
    tc-borrow-source-view-balances-normalization-failure
    (ast_tests.with-test-interns
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-new-with-capacities 8 8)]
        [place : i64
          (ast.ast-node-pool-context-expr-push pools (Var (ci.intern "p.0")))]
        [borrow : i64
          (ast.ast-node-pool-context-expr-push pools (Borrow true -1 place))]
        [span : ast.AstSourceSpan (ast.ast-source-span 9 10 9 21)]
        [spanned : i64 (ast.ast-expr-source-view-with-pools pools borrow span)]
        [compact : i64
          (ast.ast-expr-source-view-with-pools
            pools
            (ast.ast-node-pool-context-expr-push
              pools
              (MacroExpansion
                borrow
                (tc_core.macro-expansion-provenance-id -1 -1)
                (ctfe_support.ctfe-compact-caller-origin-name)))
            span)]
        [ctx : tc_core.TcContext (tc-selected-test-context pools)]
        [env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id (tc_core.tc-empty-env) (ci.intern "p") (I64))]
        [state : TcTestExpressionObserver
          (TcTestExpressionObserver borrow (__tl_make-array 0 0))]
        [observer : tc_core.TcSemanticObserver
          (tc_core.tc-semantic-observer-new
            (unsafe
              (cast (ptr->int (ptr-addr-of state)) : i64))
            tc-test-observe-expression!)]
        (tc_core.tc-job-state-set-semantic-observer!
          (tc_core.tc-context-job-state ctx)
          observer)
        (tc_core.tc-context-set-semantic-observer! ctx observer)
        (for [view-mode (iterator.range 0 3)]
          (for [expected-mode (iterator.range 0 2)]
            (set! (array-ref state.events 0) 0)
            (set! (array-ref state.events 1) 0)
            (let
              [id : i64
                (match view-mode
                  [0 borrow]
                  [1 spanned]
                  [_ compact])]
              [result : tc_core.ResultTcType
                (if (= expected-mode 1)
                  (tc_core.tc-expr-with-expected-or-actual-id ctx env id (Unit))
                  (tc_core.tc-expr-id ctx env id))]
              (match result
                [(tc_core.ResultTcType.Err message)
                  (let
                    [diag : cdiag.CompilerDiagnostic
                      (tc_core.tc-diag-at-start message)]
                    (test.assert-true
                      (string.eq
                        (cdiag.compiler-diagnostic-code-or-empty (& diag))
                        "E0215")
                      "a malformed dotted borrow retains its place diagnostic"))]
                [_
                  (test.assert-true
                    false
                    "a malformed dotted borrow is rejected")]))
            (test.assert-i64-eq
              (array-ref state.events 0)
              1
              "the borrow enters once")
            (test.assert-i64-eq
              (array-ref state.events 1)
              1
              "a failed normalization closes the borrow's semantic frame")))
        (tc_core.tc-context-set-semantic-observer!
          ctx
          (tc_core.TcSemanticObserver 0))
        (tc_core.tc-job-state-set-semantic-observer!
          (tc_core.tc-context-job-state ctx)
          (tc_core.TcSemanticObserver 0))))))

(cfg
  test
  (test
    tc-call-length-fallback-preserves-region-and-temp-borrow
    (ast_tests.with-test-interns
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [ctx : tc_core.TcContext (tc-selected-test-context pools)]
        [source : ownership.OwnershipSource
          (ownership.OwnershipSource
            (ownership.ownership-path-none)
            0
            0
            (ownership.ownership-expansion-none))]
        [func-name : i64 (ci.intern "length")]
        [func-expr : ast.AstExpr (ast.AstExpr.Var func-name)]
        [func-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Var func-name))]
        [arg-var : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Var (ci.intern "s")))]
        [region-args : ast.AstExprList (ast.ast-expr-list-new)]
        [_ (ast.ast-expr-list-push (&mut region-args) arg-var)]
        [region-id : i64 (ci.intern "r")]
        [str-ty : ast.AstType ast.AstType.String]
        [i64-ty : ast.AstType ast.AstType.I64]
        [empty-types : ast.AstTypeList (ast.ast-type-list-new)]
        [tagged : ast.AstType
          (ast.ast-ty-region-with-pools pools region-id (& str-ty))]
        [region-env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id
            (tc_core.tc-empty-env)
            (ci.intern "s")
            (deref (& tagged)))]
        [str-fn : ast.AstType
          (ast.ast-ty-func-with-pools
            pools
            (ast.ast-type-cons-with-pools pools (& str-ty) (& empty-types))
            (& i64-ty))]
        (match (tc_core.tc-infer-selected-call-signature
          ctx
          region-env
          (ast.AstExpr.Var func-name)
          func-id
          -1
          str-fn
          false
          false
          (tc_core.tc-arena-owner-kind-none)
          (& region-args)
          typed.TypedSyntax.Generated
          ast.AstMaybeType.No
          (ast.AstMaybeType.Some tagged)
          (ownership.ownership-source-copy (& source))
          tc_core.TcSelectedSink.Query)
          [(tc_core.TcSelectedResult.Err message _)
            (let
              [diag : cdiag.CompilerDiagnostic
                (tc_core.tc-diag-at-start message)]
              (test.assert-true
                (string.eq
                  (cdiag.compiler-diagnostic-code-or-empty (& diag))
                  "E0205")
                "length fallback must reject region-tagged arg with RegionEscape"))]
          [_
            (test.assert-true
              false
              "length fallback must preserve arg 0 region tag and reject unannotated formal")])
        (let
          [lit-id : i64
            (ast.ast-node-pool-context-expr-push
              pools
              (ast.AstExpr.Literal (ast.ast-lit-int 7)))]
          [temp-borrow-id : i64
            (ast.ast-node-pool-context-expr-push
              pools
              (ast.AstExpr.Borrow false (ci.intern "x") lit-id))]
          [temp-args : ast.AstExprList (ast.ast-expr-list-new)]
          [_ (ast.ast-expr-list-push (&mut temp-args) temp-borrow-id)]
          [ref-a : ast.AstType
            (ast.ast-ty-ref-with-pools pools (ci.intern "a") (& i64-ty))]
          [ref-temp : ast.AstType
            (ast.ast-ty-ref-with-pools
              pools
              (tc_core.tc-call-temporary-lifetime-id)
              (& i64-ty))]
          [ref-fn : ast.AstType
            (ast.ast-ty-func-with-pools
              pools
              (ast.ast-type-cons-with-pools pools (& ref-a) (& empty-types))
              (& i64-ty))]
          (match (tc_core.tc-infer-selected-call-signature
            ctx
            (tc_core.tc-empty-env)
            func-expr
            func-id
            -1
            ref-fn
            false
            false
            (tc_core.tc-arena-owner-kind-none)
            (& temp-args)
            typed.TypedSyntax.Generated
            ast.AstMaybeType.No
            (ast.AstMaybeType.Some ref-temp)
            source
            tc_core.TcSelectedSink.Query)
            [(tc_core.TcSelectedResult.Err message _)
              (let
                [diag : cdiag.CompilerDiagnostic
                  (tc_core.tc-diag-at-start message)]
                (test.assert-true
                  (string.eq
                    (cdiag.compiler-diagnostic-code-or-empty (& diag))
                    "E0210")
                  "length fallback must reject named-lifetime temporary borrow with LifetimeMismatch"))]
            [_
              (test.assert-true
                false
                "length fallback must skip first shortcut for temporary borrow args")]))))))

(cfg
  test
  (test
    tc-call-query-constructor-rejects-unparameterized-ref-struct
    (ast_tests.with-test-interns
      (let
        [previous : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [reader-explicit : bool ast.ast-node-pool-reader-explicit?]
        [reader : ast.AstNodePoolContext
          (ast.ast-node-pool-reader-context-current)]
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-new-with-capacities 64 64)]
        [_install : unit
          (unsafe
            (ast.ast-node-pool-context-install! pools))]
        [_reader : unit (ast.ast-node-pool-reader-use! pools)]
        [job : tc_core.TcJobState (tc_core.tc-job-state-new)]
        [i64-ty : ast.AstType ast.AstType.I64]
        [ref-x-i64 : ast.AstType
          (ast.ast-ty-ref-with-pools pools (ci.intern "x") (& i64-ty))]
        [fields : ast.AstFieldDefList (ast.ast-field-def-list-new)]
        [_
          (ast.ast-field-def-list-push
            (&mut fields)
            (ast.ast-field-def-id
              (ci.InternSyntaxId (cast (ci.intern "value") : u64))
              ref-x-i64
              ast.AstFieldCleanup.No))]
        [decls : ast.AstDeclList (ast.ast-decl-list-new)]
        [_
          (ast.ast-decl-list-push
            (&mut decls)
            (ast.ast-decl-def-struct-id
              (ci.intern "QueryRefBox")
              ast.AstStructRepr.Default
              ast.AstStructCleanup.No
              fields))]
        [program : ast.AstProgram (ast.ast-program decls)]
        [symbols : csym.CompilerSymbols
          (match (csym.build-compiler-symbols (& program))
            [(Ok value) value]
            [(Err message) (io.panic message)])]
        [registries : csym.CompilerRegistries
          (match (csym.build-compiler-registries-with-symbols
            (& program)
            (& symbols))
            [(Ok value) value]
            [(Err message) (io.panic message)])]
        [ctx : tc_core.TcContext
          (tc_core.tc-context-new-with-source-names-and-job-state
            program
            symbols
            registries
            ""
            cbi.compiler-builtin-id-fix-empty
            pools
            (ci.intern-source-name-session-capture-active-handle)
            job)]
        [top-env : tc_core.TcTypeEnv
          (match (tc_core.tc-build-top-env ctx (tc_core.tc-context-program ctx))
            [(Ok env) env]
            [(Err message) (io.panic message)])]
        [env : tc_core.TcTypeEnv
          (tc_core.tc-bind-id top-env (ci.intern "x") ast.AstType.I64)]
        [func-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Var (ci.intern "QueryRefBox")))]
        [x-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Var (ci.intern "x")))]
        [borrow-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Borrow false -1 x-id))]
        [args : ast.AstExprList (ast.ast-expr-list-new)]
        [_ (ast.ast-expr-list-push (&mut args) borrow-id)]
        [call-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Call func-id args))]
        [source : ownership.OwnershipSource
          (ownership.OwnershipSource
            (ownership.ownership-path-none)
            0
            0
            (ownership.ownership-expansion-none))]
        [status : String
          (match (tc_core.tc-infer-selected-id
            ctx
            env
            call-id
            ast.AstMaybeType.No
            source
            tc_core.TcSelectedSink.Query)
            [(tc_core.TcSelectedResult.Err message _)
              (let
                [diag : cdiag.CompilerDiagnostic
                  (tc_core.tc-diag-at-start (string.copy (& message)))]
                (if (string.eq
                  (cdiag.compiler-diagnostic-code-or-empty (& diag))
                  "E0210")
                  ""
                  message))]
            [_ "UNEXPECTED_OK"])]
        (unsafe
          (ast.ast-node-pool-context-install! previous))
        (if reader-explicit
          (ast.ast-node-pool-reader-use! reader)
          (ast.ast-node-pool-reader-clear!))
        (ast.ast-node-pool-context-destroy-storage! pools)
        (test.assert-true (string.eq (& status) "") status)))))

(cfg
  test
  (test
    tc-call-arena-owner-undeclared-key-stays-unrepresented
    (ast_tests.with-test-interns
      (let
        [pools : ast.AstNodePoolContext
          (ast.ast-node-pool-context-capture-active)]
        [ctx : tc_core.TcContext (tc-selected-test-context pools)]
        [intern-state : ci.InternCompatState
          (ci.intern-compat-state-capture-active)]
        [lease : (typed.TypedBodyLease intern-state)
          (tc-selected-test-lease ctx (& intern-state))]
        [bindings : tc_core.TcSelectedBindings
          (tc_core.tc-selected-bindings-new (& lease))]
        [store : typed.TypedStore (tc-selected-test-store (& lease))]
        [func-name : i64 (ci.intern "arena.make")]
        [func-expr : ast.AstExpr (ast.AstExpr.Var func-name)]
        [func-id : i64
          (ast.ast-node-pool-context-expr-push
            pools
            (ast.AstExpr.Var func-name))]
        [args : ast.AstExprList (ast.ast-expr-list-new)]
        [i64-ty : ast.AstType ast.AstType.I64]
        [fn-ty : ast.AstType
          (ast.ast-ty-func-with-pools pools (ast.ast-type-list-new) (& i64-ty))]
        [source : ownership.OwnershipSource
          (ownership.OwnershipSource
            (ownership.ownership-body-path "selected.tl")
            1
            1
            (ownership.ownership-expansion-none))]
        (match (tc_core.tc-infer-selected-call-signature
          ctx
          (tc_core.tc-empty-env)
          func-expr
          func-id
          -1
          fn-ty
          false
          false
          (tc_core.tc-arena-owner-kind-ordinary)
          (& args)
          (typed.TypedSyntax.Source func-id)
          ast.AstMaybeType.No
          ast.AstMaybeType.No
          source
          (tc_core.tc-selected-capture (&mut store) (& lease) (&mut bindings)))
          [(tc_core.TcSelectedResult.Ok _ occurrence _)
            (match occurrence
              [(tc_core.TcSelectedOccurrence.Unrepresented) unit]
              [_
                (test.assert-true
                  false
                  "undeclared arena owner call must stay unrepresented")])]
          [(tc_core.TcSelectedResult.Err message _)
            (test.assert-true false message)])))))

(cfg
  test
  (test
    tc-arena-store-type-hash-intern-order-invariant
    (let
      [pools-a : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 16 16)]
      [_use-a : unit
        (unsafe
          (ast.ast-node-pool-compat-context-use! pools-a))]
      (ci.intern-reset!)
      (cbi.compiler-builtin-initialize-for-parse!)
      (let
        [mod-a : i64 (ci.intern "hash_mod")]
        [key-a : i64 (ci.intern "HashKey")]
        [qual-a : i64 (ci.intern "hash_mod/HashKey")]
        [pair-a : i64 (ci.intern-composite-pair-id mod-a key-a)]
        [bool-ty-a : ast.AstType ast.AstType.Bool]
        [empty-types-a : ast.AstTypeList (ast.ast-type-list-new)]
        [i64-id-a : i64
          (ast.ast-node-pool-context-type-push pools-a ast.AstType.I64)]
        [fn-sig-a : i64
          (ast.ast-node-pool-context-type-push
            pools-a
            (ast.ast-ty-func-with-pools
              pools-a
              (ast.ast-type-list-cons-id i64-id-a (& empty-types-a))
              (& bool-ty-a)))]
        [h-struct-a : i64
          (tc_core.tc-arena-store-type-hash (ast.AstType.Struct key-a))]
        [h-enum-a : i64
          (tc_core.tc-arena-store-type-hash (ast.AstType.Enum qual-a))]
        [h-pair-a : i64
          (tc_core.tc-arena-store-type-hash (ast.AstType.Enum pair-a))]
        [h-cfunc-a : i64
          (tc_core.tc-arena-store-type-hash
            (ast.AstType.CFunc fn-sig-a ast.AstCFunctionMode.NonNull))]
        (ast.ast-node-pool-compat-context-clear!)
        (ast.ast-node-pool-context-destroy-storage! pools-a)
        (test.assert-true
          (>= h-struct-a 0)
          "struct arena-store hash is non-negative")
        (test.assert-i64-eq
          h-enum-a
          h-pair-a
          "qualified string and composite pair nominal keys share arena-store hash")
        (let
          [pools-b : ast.AstNodePoolContext
            (ast.ast-node-pool-context-new-with-capacities 16 16)]
          [_use-b : unit
            (unsafe
              (ast.ast-node-pool-compat-context-use! pools-b))]
          [i : i64 0]
          (ci.intern-reset!)
          (cbi.compiler-builtin-initialize-for-parse!)
          (while (< i 37)
            (let
              [_shift : i64
                (ci.intern
                  (str_cat.str-cat "arena_hash_shift_" (string.int->string i)))]
              (+= i 1)))
          ;; Also shift type-node IDs before pushing `CFunc`'s signature.
          (let
            [_pad-ty : i64
              (ast.ast-node-pool-context-type-push pools-b ast.AstType.F32)]
            [mod-b : i64 (ci.intern "hash_mod")]
            [key-b : i64 (ci.intern "HashKey")]
            [qual-b : i64 (ci.intern "hash_mod/HashKey")]
            [pair-b : i64 (ci.intern-composite-pair-id mod-b key-b)]
            [bool-ty-b : ast.AstType ast.AstType.Bool]
            [empty-types-b : ast.AstTypeList (ast.ast-type-list-new)]
            [i64-id-b : i64
              (ast.ast-node-pool-context-type-push pools-b ast.AstType.I64)]
            [fn-sig-b : i64
              (ast.ast-node-pool-context-type-push
                pools-b
                (ast.ast-ty-func-with-pools
                  pools-b
                  (ast.ast-type-list-cons-id i64-id-b (& empty-types-b))
                  (& bool-ty-b)))]
            [h-struct-b : i64
              (tc_core.tc-arena-store-type-hash (ast.AstType.Struct key-b))]
            [h-enum-b : i64
              (tc_core.tc-arena-store-type-hash (ast.AstType.Enum qual-b))]
            [h-pair-b : i64
              (tc_core.tc-arena-store-type-hash (ast.AstType.Enum pair-b))]
            [h-cfunc-b : i64
              (tc_core.tc-arena-store-type-hash
                (ast.AstType.CFunc fn-sig-b ast.AstCFunctionMode.NonNull))]
            (ast.ast-node-pool-compat-context-clear!)
            (ast.ast-node-pool-context-destroy-storage! pools-b)
            (test.assert-true
              (!= key-a key-b)
              "shift actually moved sequential intern IDs")
            (test.assert-true
              (!= fn-sig-a fn-sig-b)
              "shift actually moved sequential type-node IDs")
            (test.assert-i64-eq
              h-struct-a
              h-struct-b
              "unqualified struct arena-store hash is invariant to intern order")
            (test.assert-i64-eq
              h-enum-a
              h-enum-b
              "qualified enum arena-store hash is invariant to intern order")
            (test.assert-i64-eq
              h-pair-a
              h-pair-b
              "composite-pair arena-store hash is invariant to intern order")
            (test.assert-i64-eq
              h-cfunc-a
              h-cfunc-b
              "CFunc arena-store hash is invariant to type-node IDs")))))))