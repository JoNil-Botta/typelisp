;; A specialized match arm keeps the assignment target, enclosing forms
;; and the disjoint pattern. Its expansion marker only borrows that origin.
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import compiler_specialize as spec)
(import stdlib.arena)
(import stdlib.iterator)
(import stdlib.test)

(define (views-ok? [pools : (& pools ast.AstNodePoolContext)] [id : i64]) : bool
  (and
    (= (ast.ast-node-pool-context-expr-span-view-count pools id) 4)
    (ast.ast-source-span-eq?
      (ast.ast-node-pool-context-expr-span-view-at pools id 0)
      (ast.ast-source-span 6 22 6 23))
    (ast.ast-source-span-eq?
      (ast.ast-node-pool-context-expr-span-view-at pools id 1)
      (ast.ast-source-span 6 16 6 32))
    (ast.ast-source-span-eq?
      (ast.ast-node-pool-context-expr-span-view-at pools id 2)
      (ast.ast-source-span 5 9 6 70000))
    (ast.ast-source-span-eq?
      (ast.ast-node-pool-context-expr-span-view-at pools id 3)
      (ast.ast-source-span 5 3 5 8))
    (match (ast.ast-node-pool-context-expr-form-span pools id)
      [(Some span)
        (ast.ast-source-span-eq? span (ast.ast-source-span 5 9 6 70000))]
      [(No) false])))

(test
  source-views-specialize-and-rewind
  (let
    [_builtins : unit (cbi.compiler-builtin-initialize-for-parse!)]
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 4 1)]
    [intern-state (ci.intern-compat-state-capture-active)]
    [owner : spec.SpecOwnerContext
      (spec.spec-owner-context-new pools intern-state)]
    [x : i64 cbi.compiler-builtin-id-fix-x]
    [subs : spec.SpecSubst
      (spec.SpecSubst
        (spec.spec-type-subst-new)
        (spec.spec-value-subst-cons x (I64 5) (spec.spec-value-subst-new)))]
    [raw : i64 (spec.spec-owner-expr-push (& owner) (& (Var x)))]
    [target : i64
      (ast.ast-expr-source-view-with-pools
        (& pools)
        raw
        (ast.ast-source-span 6 22 6 23))]
    [form : i64
      (ast.ast-expr-source-view-with-pools
        (& pools)
        target
        (ast.ast-source-span 6 16 6 32))]
    [mark : i64 (ast.ast-node-pool-context-expr-len pools)]
    [scratch : arena.Arena (arena.make)]
    [arm : i64
      (in-arena
        scratch
        (let
          [cfg-form : i64
            (ast.ast-expr-source-view-with-pools
              (& pools)
              form
              (ast.ast-source-span 5 9 6 70000))]
          (ast.ast-expr-source-view-with-pools
            (& pools)
            cfg-form
            (ast.ast-source-span 5 3 5 8))))]
    (arena.destroy-safe! scratch)
    (test.assert-true (views-ok? (& pools) arm) "pool owns the middle views")
    (match (spec.spec-substitute-expr-with-owner (& owner) arm (& subs))
      [(Ok rewritten)
        (let
          [marker : i64
            (ast.ast-node-pool-context-expr-push
              pools
              (MacroExpansion rewritten 0 0))]
          (test.assert-true
            (and
              (!= rewritten arm)
              (views-ok? (& pools) rewritten)
              (match (ast.ast-node-pool-context-expr-form-span (& pools) marker)
                [(Some span)
                  (ast.ast-source-span-eq?
                    span
                    (ast.ast-source-span 5 9 6 70000))]
                [(No) false])
              (=
                (ast.ast-node-pool-context-expr-span-view-count
                  (& pools)
                  marker)
                0))
            "specialization copies all positions and charges them once"))]
      [(Err _) (test.assert-true false "specialization succeeds")])
    (ast.ast-node-pool-context-expr-truncate! pools mark)
    (let
      [reused : i64
        (ast.ast-expr-source-view-with-pools
          (& pools)
          target
          (ast.ast-source-span 7 1 7 70000))]
      (test.assert-true
        (and
          (= reused mark)
          (=
            (ast.ast-node-pool-context-expr-span-view-count (& pools) reused)
            2)
          (= (ast.ast-node-pool-context-expr-span-view-count (& pools) form) 2)
          (= (ast.ast-node-pool-context-expr-span-view-count (& pools) arm) 0))
        "rewound wide slots discard old counts and preserve the prefix"))))

(define (show-line
  [pools : (& pools ast.AstNodePoolContext)]
  [id : i64]
  [line : i64]) : i64
  (ast.ast-expr-source-view-with-pools
    pools
    id
    (ast.ast-source-span line 1 line 2)))

(define (view-line
  [pools : (& pools ast.AstNodePoolContext)]
  [id : i64]
  [at : i64]) : i64
  (ast.ast-source-span-start-line
    (ast.ast-node-pool-context-expr-span-view-at pools id at)))

(test
  source-view-prefix-branch-and-reuse
  (let
    [pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 4 1)]
    [other : i64 (ast.ast-node-pool-context-expr-push pools (Literal Unit))]
    [node : i64 (ast.ast-node-pool-context-expr-push pools (Literal Unit))]
    [prefix : i64 -1]
    (for [line (iterator.range 1000 1004)]
      (set! other (show-line (& pools) other line)))
    (for [line (iterator.range 1 301)]
      (set! node (show-line (& pools) node line))
      (when (= line 289) (set! prefix node)))
    (let
      [fork : i64 (show-line (& pools) (show-line (& pools) prefix 700) 701)]
      (test.assert-true
        (and
          (=
            (ast.ast-node-pool-context-expr-span-view-count (& pools) node)
            300)
          (= (view-line (& pools) node 289) 290)
          (= (view-line (& pools) fork 289) 700))
        "branching from an earlier view preserves the later suffix"))
    (ast.ast-node-pool-context-expr-truncate! pools (+ prefix 1))
    (let
      [reuse : i64 (show-line (& pools) other 1004)]
      (test.assert-true
        (and
          (= reuse (+ prefix 1))
          (= (view-line (& pools) reuse 1) 1001)
          (= (view-line (& pools) prefix 1) 2)
          (= (view-line (& pools) prefix 287) 288))
        "a recycled borrower cannot overwrite the retained prefix"))))