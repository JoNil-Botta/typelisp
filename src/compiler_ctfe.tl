;; compiler_ctfe.tl - Selfhost compile-time function evaluation (CTFE) for
;; expression-position `(comptime expr)`.
;;
;; Supported compile-time value types are i64, f64/f32, bool, char, unit, type
;; values, and Expr / list aggregates.
;;
;; Evaluation threads persistent environment snapshots through recursion, and
;; the step budget ("fuel") through results, so the evaluator stays
;; deterministic without a mutable fuel counter.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as ctfe_key_map)
(import stdlib.arena)
(import stdlib.byte_buf)
(import compiler_ast_types as ast)
(import compiler_comptime_diagnostics_core as comptime_diagnostics)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_diagnostic as cdiag)
(import compiler_float as cfloat)
(import stdlib.string)
(import stdlib.result)
(import compiler_owned_view as owned_view)

(define (ctfe-builtin-reset!) : unit
  unit)

(defstruct CompilerCtfeMacroStateData
  (result-hygiene-free-node i64)
  ;; The operand node of the last `expr-type` that failed on an operand the
  ;; macro walk could not typecheck, or -1 (#8871), and the pools the
  ;; evaluation read it from. Only `ctfe-expr-type-value` sets them, and only
  ;; for a value the walk's own capture marked failed, so the node is a real
  ;; operand of the call being expanded. The native route evaluates in its
  ;; host session's pools, which the caller adopts only when the call succeeds.
  (failed-operand-node i64)
  (failed-operand-pools ast.AstNodePoolContext)
  (result-may-contain-macro bool)
  (visible-macro-name-set ctfe_key_map.Map)
  (module-macro-export-keys ctfe_key_map.Map)
  (module-value-type-ids ctfe_key_map.Map)
  (module-value-reflection-enabled bool)
  (source-names ci.InternSourceNameSessionHandle)
  ;; Hash-table backing arrays outlive per-file scratch arenas. Growth switches
  ;; to this owning compiler-job arena before publishing a replacement array.
  (map-storage-arena i64)
  (expansion-module-id i64)
  (shared-local-ordinal i64))

(defstruct CompilerCtfeMacroState
  (address i64))

(define (compiler-ctfe-macro-state-new) : CompilerCtfeMacroState
  (let
    [cell : (__tl_dyn-array CompilerCtfeMacroStateData)
      (__tl_make-array CompilerCtfeMacroStateData 1)]
    (set!
      (array-ref cell 0)
      (CompilerCtfeMacroStateData
        -1
        -1
        (ast.AstNodePoolContext 0 0 0)
        false
        (ctfe_key_map.with-capacity 1)
        (ctfe_key_map.with-capacity 1)
        (ctfe_key_map.with-capacity 1)
        false
        (ci.InternSourceNameSessionHandle 0)
        (arena.tl_arena_current)
        -1
        0))
    (CompilerCtfeMacroState
      (cast
        (unsafe
          (ptr->int
            (ptr-cast (__tl_array-data cell) : (Ptr CompilerCtfeMacroStateData))))
        : i64))))

(define (compiler-ctfe-macro-state-ptr [state : CompilerCtfeMacroState]) : (MutPtr
    CompilerCtfeMacroStateData)
  (unsafe
    (int->ptr (cast state.address : u64) : (MutPtr CompilerCtfeMacroStateData))))

(define (compiler-ctfe-macro-state-view [state : CompilerCtfeMacroState]) : (Ptr
    CompilerCtfeMacroStateData)
  (unsafe
    (int->ptr (cast state.address : u64) : (Ptr CompilerCtfeMacroStateData))))

(define (compiler-ctfe-macro-state-data [state : CompilerCtfeMacroState]) : CompilerCtfeMacroStateData
  (unsafe
    (ptr-read
      (int->ptr (cast state.address : u64) : (Ptr CompilerCtfeMacroStateData)))))

(define (compiler-ctfe-macro-state-data-set!
  [state : CompilerCtfeMacroState]
  [data : CompilerCtfeMacroStateData]) : unit
  (unsafe
    (ptr-write!
      (int->ptr
        (cast state.address : u64)
        : (MutPtr CompilerCtfeMacroStateData))
      data)))

(define (ctfe-fresh-shared-local-id
  [state : CompilerCtfeMacroState]
  [base-name : String]) : i64
  (let
    [session : cis.InternStructuralSessionHandle
      (compiler-ctfe-macro-state-structural-session state)]
    [active-session : cis.InternStructuralSessionHandle
      (if (cis.intern-structural-session-valid? session)
        session
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-capture-active-handle)))]
    [ordinal : i64
      (unsafe
        (deref (compiler-ctfe-macro-state-view state)).shared-local-ordinal)]
    (unsafe
      (set!
        (deref (compiler-ctfe-macro-state-ptr state)).shared-local-ordinal
        (+ ordinal 1)))
    (cis.intern-fresh-local-identity-raw
      (cis.intern-structural-session-fresh-local-identity
        active-session
        ordinal
        (ci.intern base-name)))))

(define (compiler-ctfe-macro-state-bind-source-names!
  [state : CompilerCtfeMacroState]
  [source-names : ci.InternSourceNameSessionHandle]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).source-names
      source-names)))

(define (compiler-ctfe-macro-state-structural-session
  [state : CompilerCtfeMacroState]) : cis.InternStructuralSessionHandle
  (cis.intern-structural-session-handle-from-source-names
    (unsafe
      (deref (compiler-ctfe-macro-state-view state)).source-names)))

(define (compiler-ctfe-key-map-grow-for-state-if-needed!
  [state : CompilerCtfeMacroState]
  [map : (&mut map ctfe_key_map.Map)]) : unit
  (if (ctfe_key_map.needs-grow? map)
    (in-arena
      (unsafe
        (arena.from-raw-handle
          (unsafe
            (deref (compiler-ctfe-macro-state-view state)).map-storage-arena)))
      (ctfe_key_map.grow! map))
    unit))

;; Standalone APIs and direct CTFE tests are serial compatibility surfaces.
;; Production compiler jobs pass their own explicit state through CtfeEnv.
(define compiler-ctfe-serial-macro-state-address : i64
  (__tl-project-field (compiler-ctfe-macro-state-new) address))

(define (compiler-ctfe-serial-macro-state) : CompilerCtfeMacroState
  (CompilerCtfeMacroState compiler-ctfe-serial-macro-state-address))

;; A generic syntax intrinsic can prove that its result contains only captured
;; caller expressions plus hygiene-inert syntax. Publish that exact root to the
;; expression-macro handoff so it can reuse the tree instead of cloning it.
(define (ctfe-result-hygiene-free-reset-for-state!
  [state : CompilerCtfeMacroState]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).result-hygiene-free-node
      -1)))

(define (ctfe-begin-macro-expansion!
  [state : CompilerCtfeMacroState]
  [module-id : i64]) : unit
  (let
    [data (compiler-ctfe-macro-state-ptr state)]
    (unsafe
      (set! (deref data).result-hygiene-free-node -1)
      (set! (deref data).expansion-module-id module-id))))

(define (ctfe-result-hygiene-free-note-for-state!
  [state : CompilerCtfeMacroState]
  [node : i64]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).result-hygiene-free-node
      node)))

(define (ctfe-result-hygiene-free-encoded-for-state
  [state : CompilerCtfeMacroState]) : i64
  (unsafe
    (deref (compiler-ctfe-macro-state-view state)).result-hygiene-free-node))

(define (ctfe-result-hygiene-free-node-id-for-state
  [state : CompilerCtfeMacroState]) : i64
  (let
    [encoded : i64 (ctfe-result-hygiene-free-encoded-for-state state)]
    (if (< encoded -1)
      (- -2 encoded)
      encoded)))

;; `expr-type`'s failed-operand channel (#8871). The noted operand belongs to the
;; failing transformer evaluation: the macro walk takes it on that call's error
;; path, which clears it.
(define (ctfe-failed-operand-note-for-state!
  [state : CompilerCtfeMacroState]
  [node : i64]
  [pools : ast.AstNodePoolContext]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).failed-operand-node
      node)
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).failed-operand-pools
      pools)))

;: The pools of the noted failed operand; read before taking it.
(define (ctfe-failed-operand-pools-for-state [state : CompilerCtfeMacroState]) : ast.AstNodePoolContext
  (unsafe
    (deref (compiler-ctfe-macro-state-view state)).failed-operand-pools))

;: The noted failed operand, or -1; the channel is cleared either way.
(define (ctfe-failed-operand-take-for-state! [state : CompilerCtfeMacroState]) : i64
  (let
    [node : i64
      (unsafe
        (deref (compiler-ctfe-macro-state-view state)).failed-operand-node)]
    (ctfe-failed-operand-note-for-state!
      state
      -1
      (ast.AstNodePoolContext 0 0 0))
    node))

(define (ctfe-result-hygiene-free-reset!) : unit
  (ctfe-result-hygiene-free-reset-for-state! (compiler-ctfe-serial-macro-state)))

(define (ctfe-result-hygiene-free-node-id) : i64
  (ctfe-result-hygiene-free-node-id-for-state
    (compiler-ctfe-serial-macro-state)))

;; Transformer construction records only the event that can make an otherwise
;; expanded syntax value need another macro walk: creating a call whose callee
;; base name is visible as a macro at this splice point. The flag is monotonic
;; for one transformer evaluation. Captured operands have already completed
;; their own fixpoint walk before binding; every newly created call flows
;; through the helpers below.
(define (ctfe-visible-macro-names-reset-for-state!
  [state : CompilerCtfeMacroState]) : unit
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (in-arena
      (unsafe
        (arena.from-raw-handle data.map-storage-arena))
      (if (< (ctfe_key_map.capacity (& data.visible-macro-name-set)) 128)
        (set! data.visible-macro-name-set (ctfe_key_map.with-capacity 128))
        (ctfe_key_map.clear-ref! (&mut data.visible-macro-name-set))))
    (compiler-ctfe-macro-state-data-set! state data)))

(define (ctfe-visible-macro-name-add-for-state!
  [state : CompilerCtfeMacroState]
  [name-id : i64]) : unit
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (compiler-ctfe-key-map-grow-for-state-if-needed!
      state
      (&mut data.visible-macro-name-set))
    (ctfe_key_map.insert-ref! (&mut data.visible-macro-name-set) name-id 1)
    (compiler-ctfe-macro-state-data-set! state data)))

(define (ctfe-result-macro-provenance-reset-for-state!
  [state : CompilerCtfeMacroState]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).result-may-contain-macro
      false)))

(define (ctfe-result-may-contain-macro-note-for-state!
  [state : CompilerCtfeMacroState]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).result-may-contain-macro
      true)))

(define (ctfe-result-may-contain-macro-for-state?
  [state : CompilerCtfeMacroState]) : bool
  (unsafe
    (deref (compiler-ctfe-macro-state-view state)).result-may-contain-macro))

(define (ctfe-visible-macro-names-reset!) : unit
  (ctfe-visible-macro-names-reset-for-state! (compiler-ctfe-serial-macro-state)))

(define (ctfe-visible-macro-name-add! [name-id : i64]) : unit
  (ctfe-visible-macro-name-add-for-state!
    (compiler-ctfe-serial-macro-state)
    name-id))

(define (ctfe-result-macro-provenance-reset!) : unit
  (ctfe-result-macro-provenance-reset-for-state!
    (compiler-ctfe-serial-macro-state)))

(define (ctfe-result-may-contain-macro?) : bool
  (ctfe-result-may-contain-macro-for-state? (compiler-ctfe-serial-macro-state)))

(define (ctfe-macro-provenance-callee-base-name-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : i64
  (cond
    [(ci.intern-composite-triple-id? name-id)
      (ci.intern-composite-right-id-unchecked name-id)]
    [(ci.intern-composite-pair-id? name-id)
      (ci.intern-composite-right-id-unchecked name-id)]
    [else
      (let
        [source-id : i64
          (cis.intern-structural-session-syntax-source-name-id-or
            session
            name-id
            name-id)]
        [base-id : i64
          (if (and
            (ci.intern-renderable-id? source-id)
            (ci.intern-qualified? source-id))
            (ci.intern-qualified-base-id source-id)
            source-id)]
        (if (and (ci.intern-renderable-id? base-id) (ci.intern-dotted? base-id))
          (ci.intern-dotted-final-id base-id)
          base-id))]))

(define (ctfe-result-macro-provenance-call-head-with-pools?
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [callee-node : i64]) : bool
  (match (ast.ast-expr-unspan-with-pools
    pools
    (& (ast.ast-node-pool-context-expr-get pools callee-node)))
    [(Var name-id)
      (let
        [base-id : i64
          (ctfe-macro-provenance-callee-base-name-id
            (compiler-ctfe-macro-state-structural-session state)
            name-id)]
        [data : CompilerCtfeMacroStateData
          (compiler-ctfe-macro-state-data state)]
        (or
          (ctfe_key_map.contains? (& data.visible-macro-name-set) base-id)
          (= base-id cbi.compiler-builtin-id-fix-when)
          (= base-id cbi.compiler-builtin-id-fix-unless)))]
    [_ false]))

(define (ctfe-result-macro-provenance-note-call-head-with-pools!
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [callee-node : i64]) : unit
  (if (ctfe-result-macro-provenance-call-head-with-pools?
    state
    pools
    callee-node)
    (ctfe-result-may-contain-macro-note-for-state! state)
    unit))

(define (ctfe-ast-expr-call-with-provenance
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [callee-node : i64]
  [args : (& ast.AstExprList)]) : i64
  (let
    [node : i64
      (ast.ast-expr-call-with-pools
        pools
        callee-node
        (ast.clone-ast-expr-list args))]
    (ctfe-result-macro-provenance-note-call-head-with-pools!
      state
      pools
      callee-node)
    node))

(define (ctfe-hygiene-inert-literal-node?
  [pools : ast.AstNodePoolContext]
  [node : i64]) : bool
  (match (ast.ast-expr-unspan-with-pools
    (& pools)
    (& (ast.ast-node-pool-context-expr-get (& pools) node)))
    [(Literal _) true]
    [_ false]))

;; Stable opaque key for String-only private metadata. It cannot change if a
;; genuinely generated identifier is materialized later in the compilation.
;; Qualified source and generated names can have different opaque ids while
;; carrying the same parser-assigned module/base identities. Metadata indexes
;; use that structural pair so both representations select the same entry.
(define (ctfe-qualified-name-key-id [module-id : i64] [base-id : i64]) : i64
  (ci.intern-composite-pair-id module-id base-id))

(define (ctfe-name-id-key [name-id : i64]) : i64
  (if (and (ci.intern-renderable-id? name-id) (ci.intern-qualified? name-id))
    (ctfe-qualified-name-key-id
      (ci.intern-qualified-module-id name-id)
      (ci.intern-qualified-base-id name-id))
    name-id))

;; Macro construction can deliberately create a spelling that did not occur in
;; the parsed source. Generated ids live outside the source-name hash table; the
;; structural key and spelling check make hash collisions explicit.
(define (ctfe-generated-name-first-dot [name : (& name str)]) : i64
  (let
    [index : i64 0]
    [len : i64 (string.string-length name)]
    [first-dot : i64 -1]
    (while (and (< index len) (< first-dot 0))
      (if (string.char-eq (string.string-ref name index) '.')
        (set! first-dot index)
        unit)
      (+= index 1))
    first-dot))

(define (ctfe-generated-name-last-dot [name : (& name str)]) : i64
  (let
    [len : i64 (string.string-length name)]
    [last-dot : i64 -1]
    (for [index (iterator.range 0 len)]
      (if (string.char-eq (string.string-ref name index) '.')
        (set! last-dot index)
        unit))
    last-dot))

(define (ctfe-generated-name-store [name : String]) : i64
  (let
    [first-dot : i64 (ctfe-generated-name-first-dot name)]
    (if (> first-dot 0)
      (let
        [name-len : i64 (string.string-length name)]
        [last-dot : i64 (ctfe-generated-name-last-dot name)]
        [tail-start : i64 (+ first-dot 1)]
        [leading-id : i64
          (ctfe-materialize-generated-name-id
            (string.substring name 0 first-dot))]
        [prefix-id : i64
          (if (= last-dot first-dot)
            leading-id
            (ctfe-materialize-generated-name-id
              (string.substring name 0 last-dot)))]
        [tail-id : i64
          (ctfe-materialize-generated-name-id
            (string.substring name tail-start (- name-len tail-start)))]
        (ci.intern-generated-canonical-dotted-name
          name
          leading-id
          prefix-id
          tail-id))
      (ci.intern-generated-canonical-name name))))

(define (ctfe-materialize-generated-name-id [name : String]) : i64
  (ctfe-generated-name-store name))

(define (ctfe-pat-binding-id [name-id : i64]) : ast.AstPattern
  (ast.ast-pat-binding-id name-id))

(define (ctfe-builtin-refresh!) : unit
  (cbi.compiler-builtin-refresh!))

(defmacro (ctfe-builtin [spelling : Expr]) : i64
  `(cbi.compiler-builtin-ctfe ,spelling))

;; Call dispatch and comptime-helper classification refresh the builtin table
;; once before consulting their ID predicates below. Those predicates stay
;; warm; predicates used from other contexts retain an explicit refresh.
(define (ctfe-builtin-id-any2? [name-id : i64] [a : i64] [b : i64]) : bool
  (or (= name-id a) (= name-id b)))

(define (ctfe-builtin-id-any3? [name-id : i64] [a : i64] [b : i64] [c : i64]) : bool
  (or (= name-id a) (ctfe-builtin-id-any2? name-id b c)))

(define (ctfe-builtin-id-any4?
  [name-id : i64]
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]) : bool
  (or (= name-id a) (ctfe-builtin-id-any3? name-id b c d)))

(define (ctfe-builtin-size-align-id? [name-id : i64]) : bool
  (ctfe-builtin-id-any2?
    name-id
    (ctfe-builtin "size-of")
    (ctfe-builtin "align-of")))

(define (ctfe-builtin-offset-of-id? [name-id : i64]) : bool
  (= name-id (ctfe-builtin "offset-of")))

(define (ctfe-builtin-string-length-id? [name-id : i64]) : bool
  (ctfe-builtin-id-any3?
    name-id
    (ctfe-builtin "__tl_string_length")
    (ctfe-builtin "string-length")
    (ctfe-builtin "length")))

(define (ctfe-builtin-string-ref-id? [name-id : i64]) : bool
  (ctfe-builtin-id-any3?
    name-id
    (ctfe-builtin "__tl_string_ref")
    (ctfe-builtin "string-ref")
    (ctfe-builtin "char-at")))

(define (ctfe-builtin-string-build-id? [name-id : i64]) : bool
  (ctfe-builtin-id-any2?
    name-id
    (ctfe-builtin "string-append")
    (ctfe-builtin "string-concat")))

(define (ctfe-builtin-int-to-string-id? [name-id : i64]) : bool
  (= name-id (ctfe-builtin "int->string")))

(define (ctfe-builtin-comptime-error-id? [name-id : i64]) : bool
  (= name-id (ctfe-builtin "comptime-error")))

(define (ctfe-builtin-reflection-primary-id? [name-id : i64]) : bool
  (or
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "type-info")
      (ctfe-builtin "type-kind")
      (ctfe-builtin "type-key")
      (ctfe-builtin "type-nominal-module"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "type-nominal-name")
      (ctfe-builtin "struct-field-count")
      (ctfe-builtin "enum-variant-count")
      (ctfe-builtin "array-element-type"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "array-length")
      (ctfe-builtin "array-dynamic?")
      (ctfe-builtin "tuple-element-count")
      (ctfe-builtin "function-param-count"))
    (= name-id (ctfe-builtin "function-return-type"))
    (= name-id (ctfe-builtin "box-element-type"))
    (= name-id (ctfe-builtin "reference-element-type"))
    (= name-id (ctfe-builtin "type-expr"))
    (ctfe-builtin-id-any3?
      name-id
      (ctfe-builtin "type-cleanup-owning?")
      (ctfe-builtin "type-cleanup-function")
      (ctfe-builtin "type-declared-align"))))

(define (ctfe-builtin-reflection-secondary-id? [name-id : i64]) : bool
  (or
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "struct-field-name")
      (ctfe-builtin "struct-field-type")
      (ctfe-builtin "enum-variant-name")
      (ctfe-builtin "enum-variant-payload-count"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "enum-variant-payload-type")
      (ctfe-builtin "tuple-element-type")
      (ctfe-builtin "function-param-type")
      (ctfe-builtin "struct-field-declared-align"))))

(define (ctfe-builtin-reflection-id? [name-id : i64]) : bool
  (or
    (ctfe-builtin-reflection-primary-id? name-id)
    (ctfe-builtin-reflection-secondary-id? name-id)))

(define (ctfe-builtin-module-value-id? [name-id : i64]) : bool
  (ctfe-builtin-refresh!)
  (or
    (= name-id (ctfe-builtin "borrowed-owner-hook"))
    (ctfe-builtin-id-any2?
      name-id
      (ctfe-builtin "module-value?")
      (ctfe-builtin "module-value-type"))))

(define (ctfe-builtin-direct-inspector-id? [name-id : i64]) : bool
  (or
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "expr-bool?")
      (ctfe-builtin "expr-bool-value")
      (ctfe-builtin "expr-if?")
      (ctfe-builtin "expr-if-cond"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "expr-if-then")
      (ctfe-builtin "expr-if-else")
      (ctfe-builtin "expr-clause-first")
      (ctfe-builtin "expr-clause-second"))
    (= name-id (ctfe-builtin "expr-call-args"))))

(define (ctfe-builtin-sequence-length-id? [name-id : i64]) : bool
  (ctfe-builtin-id-any3?
    name-id
    (ctfe-builtin "expr-list-length")
    (ctfe-builtin "expr-clause-list-length")
    (ctfe-builtin "expr-binding-clause-list-length")))

(define (ctfe-builtin-sequence-nth-id? [name-id : i64]) : bool
  (ctfe-builtin-id-any3?
    name-id
    (ctfe-builtin "expr-list-nth")
    (ctfe-builtin "expr-clause-list-nth")
    (ctfe-builtin "expr-binding-clause-list-nth")))

(define (ctfe-builtin-expr-clause-list-inspector-id? [name-id : i64]) : bool
  (= name-id (ctfe-builtin "expr-clause-list->expr-list")))

(define (ctfe-builtin-expr-binding-clause-list-inspector-id? [name-id : i64]) : bool
  (= name-id (ctfe-builtin "expr-binding-clause-list->expr-list")))

(define (ctfe-builtin-expr-binding-clause-inspector-id? [name-id : i64]) : bool
  (or
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "expr-binding-clause-name")
      (ctfe-builtin "expr-binding-clause-has-type?")
      (ctfe-builtin "expr-binding-clause-type")
      (ctfe-builtin "expr-binding-clause-init"))
    (= name-id (ctfe-builtin "expr-binding-clause-init-callee"))))

(define (ctfe-builtin-inspector-id? [name-id : i64]) : bool
  (or
    (ctfe-builtin-direct-inspector-id? name-id)
    (ctfe-builtin-sequence-length-id? name-id)
    (ctfe-builtin-sequence-nth-id? name-id)
    (ctfe-builtin-expr-binding-clause-inspector-id? name-id)))

(define (ctfe-comptime-syntax-helper-id? [name-id : i64]) : bool
  (ctfe-builtin-refresh!)
  (or
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "string-append")
      (ctfe-builtin "string-concat")
      (ctfe-builtin "int->string")
      (ctfe-builtin "comptime-error"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "expr-bool")
      (ctfe-builtin "expr-int")
      (ctfe-builtin "expr-string")
      (ctfe-builtin "expr-var"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "expr-struct-get")
      (ctfe-builtin "expr-tuple-ref")
      (ctfe-builtin "expr-struct-set")
      (ctfe-builtin "expr-splice"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "expr-if")
      (ctfe-builtin "pattern-wildcard")
      (ctfe-builtin "pattern-binding")
      (ctfe-builtin "pattern-variant"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "pattern-list-empty")
      (ctfe-builtin "pattern-list-cons")
      (ctfe-builtin "match-arm")
      (ctfe-builtin "match-arm-list-empty"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "match-arm-list-cons")
      (ctfe-builtin "expr-match")
      (ctfe-builtin "expr-type")
      (ctfe-builtin "type-info"))
    (ctfe-builtin-id-any4?
      name-id
      (ctfe-builtin "module-name")
      (ctfe-builtin "module-export-macro?")
      (ctfe-builtin "module-hook")
      (ctfe-builtin "pattern-list-bindings"))
    (ctfe-builtin-id-any2?
      name-id
      (ctfe-builtin "pattern-binding-typed")
      (ctfe-builtin "expr-resource-scope"))
    (ctfe-builtin-id-any2?
      name-id
      (ctfe-builtin "expr-let-scope")
      (ctfe-builtin "expr-set-var"))
    (ctfe-builtin-id-any3?
      name-id
      (ctfe-builtin "expr-begin-unit")
      (ctfe-builtin "expr-not")
      (ctfe-builtin "expr-while"))
    (= name-id (ctfe-builtin "syntax-name-fresh"))
    (= name-id (ctfe-builtin "type-expr"))
    (ctfe-builtin-id-any3?
      name-id
      (ctfe-builtin "expr-borrow")
      (ctfe-builtin "expr-array-ref")
      (ctfe-builtin "expr-replace"))
    (ctfe-builtin-inspector-id? name-id)
    (ctfe-builtin-expr-clause-list-inspector-id? name-id)
    (ctfe-builtin-expr-binding-clause-list-inspector-id? name-id)))

(defmacro (ctfe-private-string-length [text : Expr]) : i64
  `(string.string-length ,text))

(defmacro (ctfe-private-string-ref [text : Expr] [index : Expr]) : char
  `(string.string-ref ,text ,index))

;; A compile-time value. Scalars; Expr / ExprList aggregates
;; for macro transformers; TypeInfo pseudo-values back the
;; stdlib-owned reflection surface.
(defenum CompilerCtfeValue
  (I64 i64)
  (F64 f64)
  (F32 f64)
  (Bool bool)
  (Char char)
  ;; String values keep the identity assigned when their text entered CTFE.
  ;; Parsed literals retain their source ID; computed values receive a
  ;; generated-domain ID at the operation that creates them.
  (String String i64)
  ;; Identifier text produced by syntax inspection retains the parser or
  ;; generated identity of that syntax node. String operations intentionally
  ;; return String because their result is newly computed text.
  (Name String i64)
  (Unit)
  (Type ast.AstType)
  ;; A user-facing `Expr` code fragment plus its internally checked produced
  ;; type. The type is not part of the source-level Expr type.
  (Expr i64 ast.AstType)
  ;; Macro arguments can reside in a newer caller pool than the transformer's
  ;; definition body. Keep that ownership with syntax selected from a captured
  ;; variadic argument so CTFE builders never overwrite the caller's nodes.
  (CapturedExpr i64 ast.AstType ast.AstNodePoolContext)
  (ExprList ast.AstExprList)
  (CapturedExprList ast.AstExprList ast.AstNodePoolContext)
  (ExprClause ast.AstExprClause)
  (CapturedExprClause ast.AstExprClause ast.AstNodePoolContext)
  (ExprClauseList ast.AstExprClauseList)
  (CapturedExprClauseList ast.AstExprClauseList ast.AstNodePoolContext)
  (ExprBindingClause ast.AstExprBindingClause)
  (ExprBindingClauseList ast.AstExprBindingClauseList)
  (Pattern ast.AstPattern)
  (PatternList ast.AstPatternList)
  (MatchArm ast.AstMatchArm)
  (MatchArmList ast.AstMatchArmList)
  (LetBinding ast.AstLetBinding)
  (LetBindingList ast.AstLetBindingList)
  (TypeInfo ast.AstType)
  (TypeInfoBox ast.AstType)
  (TypeInfoList ast.AstTypeList)
  (TypeField String ast.AstType)
  (TypeFieldList CtfeReflectFieldList)
  (TypeVariantPayload ast.AstType)
  (TypeVariantPayloadList ast.AstTypeList)
  (TypeVariant String ast.AstTypeList)
  (TypeVariantList CtfeReflectVariantList))

;; CTFE environments own copied values, but captured syntax pool contexts are
;; identity-bearing shared state cells. The compiler-generated aggregate clone
;; recursively clones those cells into the current macro arena, leaving
;; captured syntax pointed at storage destroyed with the generation. Keep
;; ordinary payload cloning while sharing only the captured pool owners.
(define (ctfe-value-owned-copy [value : (& value CompilerCtfeValue)]) : CompilerCtfeValue
  (match value
    [(I64 n) (I64 n)]
    [(F64 n) (F64 n)]
    [(F32 n) (F32 n)]
    [(Bool enabled) (Bool enabled)]
    [(Char ch) (Char ch)]
    [(String text identity) (String (string.copy text) identity)]
    [(Name text identity) (Name (string.copy text) identity)]
    [(Unit) Unit]
    [(Type ty) (Type (ast.clone-ast-type ty))]
    [(Expr node ty) (Expr node (ast.clone-ast-type ty))]
    [(CapturedExpr node ty pools)
      (CapturedExpr node (ast.clone-ast-type ty) pools)]
    [(ExprList items) (ExprList (ast.clone-ast-expr-list items))]
    [(CapturedExprList items pools)
      (CapturedExprList (ast.clone-ast-expr-list items) pools)]
    [(ExprClause clause) (ExprClause clause)]
    [(CapturedExprClause clause pools) (CapturedExprClause clause pools)]
    [(ExprClauseList clauses)
      (ExprClauseList (ast.clone-ast-expr-clause-list clauses))]
    [(CapturedExprClauseList clauses pools)
      (CapturedExprClauseList (ast.clone-ast-expr-clause-list clauses) pools)]
    [(ExprBindingClause binding)
      (ExprBindingClause (ast.clone-ast-expr-binding-clause binding))]
    [(ExprBindingClauseList bindings)
      (ExprBindingClauseList (ast.clone-ast-expr-binding-clause-list bindings))]
    [(Pattern pattern) (Pattern (ast.clone-ast-pattern pattern))]
    [(PatternList patterns) (PatternList (ast.clone-ast-pattern-list patterns))]
    [(MatchArm arm) (MatchArm (ast.clone-ast-match-arm arm))]
    [(MatchArmList arms) (MatchArmList (ast.clone-ast-match-arm-list arms))]
    [(LetBinding binding) (LetBinding (ast.clone-ast-let-binding binding))]
    [(LetBindingList bindings)
      (LetBindingList (ast.clone-ast-let-binding-list bindings))]
    [(TypeInfo ty) (TypeInfo (ast.clone-ast-type ty))]
    [(TypeInfoBox ty) (TypeInfoBox (ast.clone-ast-type ty))]
    [(TypeInfoList types) (TypeInfoList (ast.ast-type-list-slice types 0))]
    [(TypeField name ty) (TypeField (string.copy name) (ast.clone-ast-type ty))]
    [(TypeFieldList fields)
      (TypeFieldList (clone-ctfe-reflect-field-list fields))]
    [(TypeVariantPayload ty) (TypeVariantPayload (ast.clone-ast-type ty))]
    [(TypeVariantPayloadList types)
      (TypeVariantPayloadList (ast.ast-type-list-slice types 0))]
    [(TypeVariant name payloads)
      (TypeVariant (string.copy name) (ast.ast-type-list-slice payloads 0))]
    [(TypeVariantList variants)
      (TypeVariantList (clone-ctfe-reflect-variant-list variants))]))

(define (ctfe-name-text-for-session
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : String
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        session
        name-id
        -1)]
    (if (ci.intern-renderable-id? source-id)
      (ci.intern-str source-id)
      "<structural-name>")))

(define (ctfe-name-value-for-session
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : CompilerCtfeValue
  (Name (ctfe-name-text-for-session session name-id) name-id))

(define (ctfe-name-value-for-source-names
  [source-names : ci.InternSourceNameSessionHandle]
  [name-id : i64]) : CompilerCtfeValue
  (ctfe-name-value-for-session
    (cis.intern-structural-session-handle-from-source-names source-names)
    name-id))

;; Standalone CTFE APIs and direct tests use the installed source-name owner.
;; Production evaluation passes its job-owned structural session explicitly.
(define (ctfe-name-value [name-id : i64]) : CompilerCtfeValue
  (ctfe-name-value-for-source-names
    (ci.intern-source-name-session-capture-active-handle)
    name-id))

(define (ctfe-generated-string-value [text : String]) : CompilerCtfeValue
  (String (string.copy text) (ctfe-materialize-generated-name-id text)))

(define (ctfe-source-string-value-for-session
  [session : cis.InternStructuralSessionHandle]
  [string-id : i64]) : CompilerCtfeValue
  ;; Keep an existing literal's intern id while reading its text through the
  ;; compile job's structural session.
  (String (ctfe-name-text-for-session session string-id) string-id))

(define (ctfe-source-string-value-for-source-names
  [source-names : ci.InternSourceNameSessionHandle]
  [string-id : i64]) : CompilerCtfeValue
  (ctfe-source-string-value-for-session
    (cis.intern-structural-session-handle-from-source-names source-names)
    string-id))

(define (ctfe-source-string-value [string-id : i64]) : CompilerCtfeValue
  (ctfe-source-string-value-for-source-names
    (ci.intern-source-name-session-capture-active-handle)
    string-id))

(cfg
  test
  (test
    ctfe-source-string-structural-identity
    (let
      [installed : ci.InternCompatState (ci.intern-compat-state-capture-active)]
      [intern-state : ci.InternCompatState (ci.intern-compat-state-new)]
      [source-name-id : i64
        (ci.intern-compat-state-intern
          (&mut intern-state)
          "ctfe-structural-string")]
      [_install : unit (ci.intern-compat-state-install! intern-state)]
      [source-names : ci.InternSourceNameSessionHandle
        (ci.intern-source-name-session-handle-from-state (& intern-state))]
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names source-names)]
      [string-id : i64
        (cis.intern-macro-global-identity-raw
          (cis.intern-structural-session-macro-global-identity
            session
            Context
            source-name-id
            source-name-id))]
      [value : CompilerCtfeValue
        (ctfe-source-string-value-for-session session string-id)]
      [ok : bool
        (match value
          [(String text identity)
            (and
              (string.eq text "ctfe-structural-string")
              (= identity string-id))]
          [_ false])]
      (ci.intern-compat-state-install! installed)
      (if ok
        unit
        (begin
          (/ 1 0)
          unit)))))

(define (ctfe-generated-leading-dot-suffix-id [suffix-id : i64]) : i64
  (let
    [suffix : String (ci.intern-str suffix-id)]
    ;; This helper also runs through the native comptime host table, whose
    ;; active intern table may differ from the compiler builtin cache (as in
    ;; the standalone ABI smoke). Resolve the empty anchor in that table.
    [empty-id : i64 (ci.intern "")]
    [prefix-id : i64
      (if (ci.intern-dotted? suffix-id)
        (ctfe-generated-leading-dot-suffix-id
          (ci.intern-dotted-prefix-id suffix-id))
        empty-id)]
    (ci.intern-generated-canonical-dotted-name
      (str_cat.str-cat "." suffix)
      empty-id
      prefix-id
      suffix-id)))

(define (ctfe-generated-dotted-append-member-id
  [prefix-id : i64]
  [member-id : i64]) : i64
  (let
    [prefix : String (ci.intern-str prefix-id)]
    [member : String (ci.intern-str member-id)]
    [tail-id : i64
      (if (ci.intern-dotted? prefix-id)
        (ctfe-generated-dotted-append-member-id
          (ci.intern-dotted-tail-id prefix-id)
          member-id)
        member-id)]
    (ci.intern-generated-canonical-dotted-name
      (str_cat.str-cat prefix "." member)
      (if (ci.intern-dotted? prefix-id)
        (ci.intern-leading-dot-id prefix-id)
        prefix-id)
      prefix-id
      tail-id)))

(define (ctfe-generated-dotted-append-suffix-id
  [prefix-id : i64]
  [suffix-id : i64]) : i64
  (if (ci.intern-dotted? suffix-id)
    (ctfe-generated-dotted-append-suffix-id
      (ctfe-generated-dotted-append-member-id
        prefix-id
        (ci.intern-leading-dot-id suffix-id))
      (ci.intern-dotted-tail-id suffix-id))
    (ctfe-generated-dotted-append-member-id prefix-id suffix-id)))

(define (ctfe-generated-string-append-value
  [left : (& str)]
  [left-id : i64]
  [right : (& str)]
  [right-id : i64]) : CompilerCtfeValue
  (let
    [text : String (str_cat.str-cat (string.copy left) (string.copy right))]
    [right-len : i64 (string.string-length right)]
    (cond
      [(and
          (= (string.string-length left) 1)
          (= (cast (string.string-ref left 0) : i64) 46)
          (> right-len 0)
          (ci.intern-renderable-id? right-id))
        (String text (ctfe-generated-leading-dot-suffix-id right-id))]
      [(and
          (> (string.string-length left) 0)
          (> right-len 1)
          (= (cast (string.string-ref right 0) : i64) 46)
          (ci.intern-renderable-id? left-id)
          (not (= (ci.intern-first-dot left-id) 0))
          (ci.intern-renderable-id? right-id)
          (= (ci.intern-first-dot right-id) 0))
        (let
          [suffix-id : i64 (ci.intern-dotted-tail-id right-id)]
          (if (>= suffix-id 0)
            (String
              text
              (ctfe-generated-dotted-append-suffix-id left-id suffix-id))
            (ctfe-generated-string-value text)))]
      [else (ctfe-generated-string-value text)])))

;; Public String-to-syntax constructors must resolve parsed names by spelling.
;; This is a read-only lookup at the language API boundary, not interning or an
;; internal generated-ID recovery path. Names absent from the parsed source keep
;; their generated identity.
(define (ctfe-string-syntax-name-id
  [source-names : ci.InternSourceNameSessionHandle]
  [text : (& str)]
  [string-id : i64]) : i64
  (let
    [session : ci.InternSourceNameSession
      (ci.intern-source-name-session-handle-session source-names)]
    (match (ci.intern-source-name-session-resolve
      session
      (ci.intern-source-name-session-identity session string-id)
      text)
      [(ParsedIdentity source-id) source-id]
      [(GeneratedIdentity generated-id lookup)
        (match lookup
          [(InternLookupFound source-id) source-id]
          [(InternLookupMissing) generated-id])]
      [(or (WrongOwner) (StaleGeneration) (InvalidIdentity)) string-id])))

(define (ctfe-untyped-expr-type-id) : i64
  -3)

(define (ctfe-untyped-expr-type) : ast.AstType
  (Var (ctfe-untyped-expr-type-id)))

;; An operand the macro walk tried to typecheck and could not. It is untyped
;; everywhere, except that `expr-type` on it notes the operand node in the job's
;; macro state, so the walk can report the operand's own error instead (#8871).
(define (ctfe-failed-expr-type-id) : i64
  -6)

(define (ctfe-failed-expr-type) : ast.AstType
  (Var (ctfe-failed-expr-type-id)))

(define (ctfe-failed-expr-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Var name) (= name (ctfe-failed-expr-type-id))]
    [_ false]))

(define (ctfe-untyped-expr-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Var name)
      (or
        (= name (ctfe-untyped-expr-type-id))
        (= name (ctfe-failed-expr-type-id)))]
    [_ false]))

(define (ctfe-expr-type-untyped-message) : String
  "expr-type requires a typechecked Expr")

(define (ctfe-captured-expr-type-id) : i64
  -4)

;; Binding-clause syntax has no pool-bearing value variant of its own. Carry a
;; caller source-path identity beside its produced type until the initializer is
;; projected as an Expr; the projection can then allocate the diagnostic-only
;; origin marker in the transformer's installed syntax pool instead of placing
;; a foreign wrapper directly in the captured clause.
(define (ctfe-caller-origin-expr-type-id) : i64
  -5)

(define (ctfe-caller-origin-expr-type-path-id [ty : (& ast.AstType)]) : i64
  (match ty
    [(Region name provenance-id)
      (if (= name (ctfe-caller-origin-expr-type-id))
        (ci.intern-composite-left-id-unchecked provenance-id)
        -1)]
    [_ -1]))

(define (ctfe-caller-origin-expr-type-inner-with-pools
  [pools : ast.AstNodePoolContext]
  [ty : ast.AstType]) : ast.AstType
  (match (& ty)
    [(Region name provenance-id)
      (if (= name (ctfe-caller-origin-expr-type-id))
        (ast.ast-node-pool-context-type-get
          pools
          (ci.intern-composite-right-id-unchecked provenance-id))
        ty)]
    [_ ty]))

(define (macro-expression-name-id?
  [session : cis.InternStructuralSessionHandle]
  [name : i64]) : bool
  (and
    cis.intern-expression-names-issued?
    (>= name (ci.intern-structural-key-base))
    (=
      (cis.intern-structural-session-record-kind-for-structural-or
        session
        name
        -1)
      (ci.intern-structural-kind-expression-name))))

(define (macro-expression-name-pending?
  [session : cis.InternStructuralSessionHandle]
  [name : i64]) : bool
  (and
    (>= name (ci.intern-structural-key-base))
    (or
      (macro-expression-name-id? session name)
      (and
        ctfe-reflected-root-names-issued
        (>= (cis.intern-macro-global-source-id-or-neg session name 1) 0)))))

;; Checked expansion boundaries summarize the enclosed syntax. Inspect the
;; actual Var and Set identities only below an unchecked boundary or on a
;; newly built subtree whose pending references have yet to be classified.
(define (macro-expression-pending-in-node?
  [expr-bases : i64]
  [session : cis.InternStructuralSessionHandle]
  [id : i64]) : bool
  (let
    [expr : ast.AstExpr (ast.ast-expr-segment-bases-get expr-bases id)]
    [spanned-inner : i64 (ast.ast-expr-ref-span-wrapper-inner (& expr))]
    (when
      (>= spanned-inner 0)
      (return
        (macro-expression-pending-in-node? expr-bases session spanned-inner)))
    (match (& expr)
      [(MacroExpansion inner origin _)
        (match (ast.ast-syntax-pending-proof origin)
          [0 (macro-expression-pending-in-node? expr-bases session inner)]
          [2 true]
          [_ false])]
      [(Literal _) false]
      [(Var name) (macro-expression-name-pending? session name)]
      [(Set name rhs)
        (or
          (macro-expression-name-pending? session name)
          (macro-expression-pending-in-node? expr-bases session rhs))]
      [(or (Quote _) (Quasiquote _) (Unquote _) (UnquoteSplicing _)
           (CloneOut _ _))
        false]
      [_
        (let
          [children : ast.AstExprList (ast.ast-expr-child-ids expr)]
          (for [i (iterator.range 0 children.len)]
            (when
              (macro-expression-pending-in-node?
                expr-bases
                session
                (ast.ast-expr-list-get (& children) i -1))
              (return true)))
          false)])))

;; The macro name of a compact caller-origin marker. A macro that captures a
;; spanned operand marks it with one that sits directly over the operand's
;; semantic node, under the source view that carries the operand's span
;; (`macro-captured-expr-node`); the typechecker checks that operand through the
;; view. Every other caller-origin marker has macro name -1.
(define (ctfe-compact-caller-origin-name) : i64
  -2)

;; A binding clause's initializer as caller syntax. Keep the original view
;; below the origin marker where it carries a macro frame or where an
;; initializer that did not produce a type needs name or operator diagnostics.
;; Other forms still locate errors through their children under the marker.
(define (ctfe-caller-origin-expr-node-with-pools
  [pools : ast.AstNodePoolContext]
  [node : i64]
  [ty : (& ast.AstType)]) : i64
  (let
    [path-id : i64 (ctfe-caller-origin-expr-type-path-id ty)]
    (if (< path-id 0)
      node
      (let
        [origin : i64
          (match ty
            [(Region _ context)
              (ast.ast-syntax-origin
                -1
                path-id
                (ast.ast-syntax-pending-proof context))]
            [_ (ci.intern-composite-pair-id -1 path-id)])]
        [inner : i64 (ctfe-expr-span-wrapper-inner (& pools) node)]
        (if (>= inner 0)
          (let
            [marker : i64
              (ast.ast-node-pool-context-expr-push
                pools
                (MacroExpansion
                  (if (>= (ctfe-expr-span-wrapper-inner (& pools) inner) 0)
                    node
                    (match (ast.ast-node-pool-context-expr-get pools inner)
                      [(or (Call _ _) (MacroExpansion _ _ _)) node]
                      [(or (Var _) (Binary _ _ _))
                        (if (ctfe-untyped-expr-type?
                          (&
                            (ctfe-caller-origin-expr-type-inner-with-pools
                              pools
                              (ast.clone-ast-type ty))))
                          node
                          inner)]
                      [_ inner]))
                  origin
                  -1))]
            (match (ast.ast-node-pool-context-expr-view-span (& pools) node)
              [(Some span)
                (ast.ast-expr-source-view-with-pools pools marker span)]
              [(No) marker]))
          (ast.ast-node-pool-context-expr-push
            pools
            (MacroExpansion node origin -1)))))))

(define (ctfe-expr-has-macro-expansion-wrapper-with-pools?
  [pools : ast.AstNodePoolContext]
  [node : i64]) : bool
  (let
    [inner : i64 (ctfe-expr-span-wrapper-inner (& pools) node)]
    (if (>= inner 0)
      (ctfe-expr-has-macro-expansion-wrapper-with-pools? pools inner)
      (match (ast.ast-node-pool-context-expr-get pools node)
        [(MacroExpansion _ _ _) true]
        [_ false]))))

(define (ctfe-expr-rewrap-macro-expansions-with-span
  [pools : ast.AstNodePoolContext]
  [wrapper-node : i64]
  [child : i64]
  [inherit-clean? : bool]
  [has-span? : bool]
  [span : ast.AstSourceSpan]) : i64
  (let
    [spanned-inner : i64 (ctfe-expr-span-wrapper-inner (& pools) wrapper-node)]
    (if (>= spanned-inner 0)
      (ctfe-expr-rewrap-macro-expansions-with-span
        pools
        spanned-inner
        child
        inherit-clean?
        has-span?
        span)
      (match (ast.ast-node-pool-context-expr-get pools wrapper-node)
        [(MacroExpansion inner provenance-id macro-name-id)
          (let
            [rewrapped : i64
              (ctfe-expr-rewrap-macro-expansions-with-span
                pools
                inner
                child
                inherit-clean?
                has-span?
                span)]
            [effective-name : i64
              (if (= macro-name-id (ctfe-compact-caller-origin-name))
                -1
                macro-name-id)]
            [marker : i64
              (ast.ast-node-pool-context-expr-push
                pools
                (MacroExpansion
                  rewrapped
                  (if (or
                    (not inherit-clean?)
                    (= (ast.ast-syntax-pending-proof provenance-id) 2))
                    (ast.ast-unchecked-syntax-origin provenance-id)
                    provenance-id)
                  effective-name))]
            (if has-span?
              (ast.ast-expr-source-view-with-pools pools marker span)
              marker))]
        [_ child]))))

(define (ctfe-expr-project-child-with-pools
  [pools : ast.AstNodePoolContext]
  [wrapper-node : i64]
  [child : i64]
  [inherit-clean? : bool]) : i64
  (if (>= (ctfe-expr-span-wrapper-inner (& pools) child) 0)
    (match (ast.ast-node-pool-context-expr-view-span (& pools) child)
      [(Some span)
        (ctfe-expr-rewrap-macro-expansions-with-span
          pools
          wrapper-node
          child
          inherit-clean?
          true
          span)]
      [(No)
        (ctfe-expr-rewrap-macro-expansions-with-span
          pools
          wrapper-node
          child
          inherit-clean?
          false
          (ast.ast-source-span 0 0 0 0))])
    (match (ast.ast-node-pool-context-expr-get pools child)
      [(Literal _) child]
      [_
        (ctfe-expr-rewrap-macro-expansions-with-span
          pools
          wrapper-node
          child
          inherit-clean?
          false
          (ast.ast-source-span 0 0 0 0))])))

(define (ctfe-expr-rewrap-macro-expansions-with-pools
  [pools : ast.AstNodePoolContext]
  [wrapper-node : i64]
  [child : i64]) : i64
  (ctfe-expr-project-child-with-pools pools wrapper-node child true))

(define (ctfe-expr-list-rewrap-macro-expansions-with-pools
  [pools : ast.AstNodePoolContext]
  [wrapper-node : i64]
  [items : ast.AstExprList]) : ast.AstExprList
  (if (not
    (ctfe-expr-has-macro-expansion-wrapper-with-pools? pools wrapper-node))
    items
    (let
      [count : i64 items.len]
      [out : ast.AstExprList (ast.ast-expr-list-with-capacity count)]
      [index : i64 0]
      (while (< index count)
        (ast.ast-expr-list-push
          (&mut out)
          (ctfe-expr-rewrap-macro-expansions-with-pools
            pools
            wrapper-node
            (ast.ast-expr-list-get (& items) index 0)))
        (set! index (+ index 1)))
      out)))

(define (ctfe-captured-expr-type-with-pools
  [pools : ast.AstNodePoolContext]
  [ty : (& ast.AstType)]) : ast.AstType
  (Region
    (ctfe-captured-expr-type-id)
    (ast.ast-type-pool-cell-push! pools.type-pool ty)))

(define (ctfe-captured-expr-type? [ty : (& ast.AstType)]) : bool
  (match ty
    [(Region name _) (= name (ctfe-captured-expr-type-id))]
    [_ false]))

(define (ctfe-captured-expr-type-inner-with-pools
  [pools : ast.AstNodePoolContext]
  [ty : (& ast.AstType)]) : ast.AstType
  (let
    [inner : ast.AstType
      (ctfe-caller-origin-expr-type-inner-with-pools
        pools
        (ast.clone-ast-type ty))]
    (match (ast.clone-ast-type (& inner))
      [(Region name captured)
        (if (= name (ctfe-captured-expr-type-id))
          (ast.ast-node-pool-context-type-get pools captured)
          inner)]
      [_ inner])))

(define (ctfe-stdlib-comptime-type-id [name-id : i64]) : ast.AstType
  (Var
    (ctfe-qualified-name-key-id
      cbi.compiler-builtin-id-fix-stdlib_dot_comptime
      name-id)))

(defstruct CtfeValueSeq
  (slots (__tl_dyn-array CompilerCtfeValue))
  (len i64))

(defenum CtfeMaybeSyntaxPools
  (None)
  (Some ast.AstNodePoolContext))

(define (ctfe-value-syntax-pools [value : (& CompilerCtfeValue)]) : CtfeMaybeSyntaxPools
  (match value
    [(or (CapturedExpr _ _ pools) (CapturedExprList _ pools)
         (CapturedExprClause _ pools) (CapturedExprClauseList _ pools))
      (Some pools)]
    [_ (None)]))

;; Native transformer callbacks build syntax in an explicitly selected host
;; pool, but most callback results use the plain syntax variants. Attach that
;; ownership at the host boundary so the typechecker installs the right pool
;; before hygiene and rewalk. Preserve an already captured value's owner.
(define (ctfe-capture-syntax-value-with-pools
  [value : CompilerCtfeValue]
  [pools : ast.AstNodePoolContext]) : CompilerCtfeValue
  (match (ctfe-value-owned-copy (& value))
    [(Expr node ty) (CapturedExpr node ty pools)]
    [(ExprList items) (CapturedExprList items pools)]
    [(ExprClause clause) (CapturedExprClause clause pools)]
    [(ExprClauseList clauses) (CapturedExprClauseList clauses pools)]
    [_ value]))

;; CTFE-owned type layout metadata. The typechecker/lowerer build this from
;; their `TcContext` without making CTFE import typecheck.
;;
;; Storage disposition:
;; - CtfeLayoutFieldList, CtfeLayoutInfoList, CtfeReflectFieldList,
;;   CtfeReflectVariantList, and CtfeReflectInfoList are vector-backed
;;   generated-collection families. The historical `List` names are retained so
;;   callers do not need a public naming churn while the representation changes.
;; - CtfeEnv bindings occupy an indexed append-only arena. Snapshot handles keep
;;   a head index, and every binding keeps its parent index, preserving lexical
;;   shadowing and cheap push/pop without one heap object per binding.
;; - AST-owned lists such as AstExprList, AstTypeList, and AstParamList remain
;;   frontend data structures and are tracked separately.
(defenum CtfeLayoutField
  (Field String i64))

(defstruct CtfeLayoutFieldList
  (slots (__tl_dyn-array CtfeLayoutField))
  (key-ids (__tl_dyn-array i64))
  (len i64))

(defenum CtfeLayoutInfo
  (Info String bool i64 i64 CtfeLayoutFieldList))

;; A nominal declaration whose layout was unknown when its entry was recorded:
;; `slot`, and `alias-slot` (the bare-name entry it added, or -1), hold the -1
;; unknown sentinel until the names its layout needs are published (#11055).
;; `alias-name` is the unpublished `alias.Name` it waits for (-1 once known,
;; -2 when not named), resolved in the context of nominal `alias-owner`.
(defstruct CtfeLayoutPending
  (key String)
  (key-id i64)
  (slot i64)
  (name String)
  (alias-slot i64)
  (alias-name i64)
  (alias-owner i64))

(defstruct CtfeLayoutInfoList
  (slots (__tl_dyn-array CtfeLayoutInfo))
  (index ctfe_key_map.Map)
  (len i64)
  (pending (__tl_dyn-array CtfeLayoutPending)))

(defenum CtfeMaybeLayoutInfo
  (None)
  (Some CtfeLayoutInfo))

(defenum CtfeMaybeFieldName
  (None)
  (Some i64))

;; CTFE-owned type reflection metadata. Typecheck and specialization build this
;; from `AstProgram` and pass it into CTFE without making CTFE import either pass.
(defenum CtfeReflectField
  (Field i64 ast.AstType bool))

(defstruct CtfeReflectFieldList
  (slots (__tl_dyn-array CtfeReflectField))
  (len i64)
  (foreign? bool))

(defenum CtfeReflectVariant
  (Variant i64 ast.AstTypeList))

(defstruct CtfeReflectVariantList
  (slots (__tl_dyn-array CtfeReflectVariant))
  (len i64))

(defenum CtfeReflectCleanup
  (No)
  (Fn String i64))

(defenum CtfeReflectInfo
  (Struct String String String i64 CtfeReflectCleanup CtfeReflectFieldList i64)
  (Enum String String String i64 CtfeReflectCleanup CtfeReflectVariantList i64))

;; Declared `(:align N)` values of the `(:repr c)` structs that have any, as
;; flat entries: canonical key, field count, the struct's own value, then one
;; value per field (0 when absent). Structs without declared alignment have no
;; entry, so a reflection table pays nothing for them.
(defstruct CtfeReflectAlignTable
  (words (__tl_dyn-array i64))
  (len i64))

(defstruct CtfeReflectInfoList
  (slots (__tl_dyn-array CtfeReflectInfo))
  (index ctfe_key_map.Map)
  (len i64)
  (aligns CtfeReflectAlignTable)
  ;; `(module, alias)`, as an interned composite pair, -> the module that an
  ;; aliased import names in that module.
  (aliases ctfe_key_map.Map)
  ;; The module whose import aliases a dotted nominal name resolves through, or
  ;; -1. A declaration's field and payload types are written in its own module,
  ;; so reflection scopes their resolution to it: `svec.Vec` means whatever
  ;; `svec` names there, wherever the reflecting macro expands (#8474).
  (alias-scope i64))

(define (clone-ctfe-reflect-field-list [items : (& CtfeReflectFieldList)]) : CtfeReflectFieldList
  (let
    [slots : (__tl_dyn-array CtfeReflectField)
      (__tl_make-array CtfeReflectField (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (match (& (array-ref items.slots index))
        [(Field name ty opaque?)
          (set!
            (array-ref slots index)
            (Field name (ast.clone-ast-type ty) opaque?))
          unit]))
    (CtfeReflectFieldList slots items.len items.foreign?)))

(define (clone-ctfe-reflect-variant-list [items : (& CtfeReflectVariantList)]) : CtfeReflectVariantList
  (let
    [slots : (__tl_dyn-array CtfeReflectVariant)
      (__tl_make-array CtfeReflectVariant (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (match (& (array-ref items.slots index))
        [(Variant name payload)
          (set!
            (array-ref slots index)
            (Variant name (ast.ast-type-list-slice payload 0)))
          unit]))
    (CtfeReflectVariantList slots items.len)))

(define (clone-ctfe-reflect-cleanup [cleanup : (& CtfeReflectCleanup)]) : CtfeReflectCleanup
  (match cleanup
    [(No) (No)]
    [(Fn name id) (Fn (string.copy name) id)]))

(define (clone-ctfe-reflect-info [info : (& CtfeReflectInfo)]) : CtfeReflectInfo
  (match info
    [(Struct key module name id cleanup fields markers)
      (Struct
        (string.copy key)
        (string.copy module)
        (string.copy name)
        id
        (clone-ctfe-reflect-cleanup cleanup)
        (clone-ctfe-reflect-field-list fields)
        markers)]
    [(Enum key module name id cleanup variants markers)
      (Enum
        (string.copy key)
        (string.copy module)
        (string.copy name)
        id
        (clone-ctfe-reflect-cleanup cleanup)
        (clone-ctfe-reflect-variant-list variants)
        markers)]))

(defenum CtfeMaybeReflectInfo
  (None)
  (Some CtfeReflectInfo))

;; Name -> value environment plus immutable type metadata tables. A snapshot is
;; an arena handle and the newest binding index. Branches may append to the same
;; arena in any order because each binding stores its snapshot's previous head,
;; rather than assuming adjacent indices form a chain. Mutable CTFE `let`
;; bindings rewrite their stable arena slot; immutable bindings never do.
;; Fixed-size binding segments make growth append-only even under bump allocation:
;; only the small segment directory may be copied.
;; `syntax-pools` remains snapshot-local so captured caller syntax selects its
;; owning pool in O(1).
(defstruct CtfeEnvBinding
  (key i64)
  (value CompilerCtfeValue)
  (ty ast.AstType)
  (parent i64)
  (mutable-local bool))

(defstruct CtfeEnvArena
  (segments (__tl_dyn-array (__tl_dyn-array CtfeEnvBinding)))
  (segment-count i64)
  (len i64)
  (owner-arena i64))

;; Type literals of one comptime evaluation resolved by the typechecker in
;; their module's scope: the literal with type id `written[i]` denotes the type
;; with id `resolved[i]` in the same pool, the declaration identity its written
;; type names (`other.Point` through an import alias, say). The evaluator
;; itself has no import scope.
(defstruct CtfeTypeLiteralResolutions
  (written ast.AstTypeList)
  (resolved ast.AstTypeList))

(define (ctfe-type-literal-resolutions-empty) : CtfeTypeLiteralResolutions
  (CtfeTypeLiteralResolutions (ast.ast-type-list-new) (ast.ast-type-list-new)))

;; The code one comptime evaluation runs as: its module, or
;; `ctfe-representation-unchecked`; its source's provider; and the provider of
;; each module's (:opaque) aggregates. Providers are the loader's
;; (`compiler-load-provider-id-for-path`); an unknown one, -1, matches none.
;; A source without a provider is keyed by its own source instead: see
;; `tc-opaque-provider-key` (#9293).
(defstruct CtfeRepresentation
  (module i64)
  (provider i64)
  (private-intrinsic-provider i64)
  (module-providers ctfe_key_map.Map))

(defstruct CtfeEnvMetadata
  (pools ast.AstNodePoolContext)
  (layouts CtfeLayoutInfoList)
  (reflections CtfeReflectInfoList)
  (source-names ci.InternSourceNameSessionHandle)
  ;; The boxed CtfeTypeLiteralResolutions of one comptime evaluation, or 0.
  (type-literals u64)
  ;; The code one comptime evaluation runs as, which decides the (:opaque)
  ;; aggregates whose representation it may reach (#8735, #8733).
  (representation CtfeRepresentation))

;; The binding arena and the metadata are boxed and shared by every snapshot of
;; an environment; the environment keeps the two box pointers as addresses, so
;; it is a Copy handle with the layout it had when it held the boxes.
(defstruct CtfeEnv
  (arena-store u64)
  (head i64)
  (syntax-pools CtfeMaybeSyntaxPools)
  (metadata u64)
  (macro-state CompilerCtfeMacroState))

(define (ctfe-env-arena-box-new [store : CtfeEnvArena]) : u64
  (let
    [boxed : (Box CtfeEnvArena) (box store)]
    (unsafe
      (ptr-read (ptr-cast (ptr-addr-of boxed) : (Ptr u64))))))

(define (ctfe-env-metadata-box-new [metadata : CtfeEnvMetadata]) : u64
  (let
    [boxed : (Box CtfeEnvMetadata) (box metadata)]
    (unsafe
      (ptr-read (ptr-cast (ptr-addr-of boxed) : (Ptr u64))))))

;; The shared arena box itself, for in-place updates through `__tl-box-place`.
(define (ctfe-env-arena-box [address : u64]) : (Box CtfeEnvArena)
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of address) : (Ptr (Box CtfeEnvArena))))))

(define (ctfe-env-arena-read [address : u64]) : CtfeEnvArena
  (unsafe
    (ptr-read (int->ptr address : (Ptr CtfeEnvArena)))))

(define (ctfe-env-metadata-read [address : u64]) : CtfeEnvMetadata
  (unsafe
    (ptr-read (int->ptr address : (Ptr CtfeEnvMetadata)))))

(defstruct CtfeEnvRef
  (:lifetimes env)
  (value (& env CtfeEnv)))

(define (ctfe-env-arena-segment-capacity) : i64
  8)

(define ctfe-empty-module-providers-cell : ctfe_key_map.Map
  (ctfe_key_map.with-capacity 1))

;; Process-lived empty module-provider map for unchecked CTFE environments;
;; avoids allocating a map on every `ctfe-env-new` call.
(define (ctfe-empty-module-providers) : ctfe_key_map.Map
  (unsafe
    (ptr-read (ptr-addr-of ctfe-empty-module-providers-cell))))

(define (ctfe-env-new-with-representation
  [pools : ast.AstNodePoolContext]
  [layouts : CtfeLayoutInfoList]
  [reflections : CtfeReflectInfoList]
  [source-names : ci.InternSourceNameSessionHandle]
  [macro-state : CompilerCtfeMacroState]
  [representation : CtfeRepresentation]) : CtfeEnv
  (compiler-ctfe-macro-state-bind-source-names! macro-state source-names)
  (CtfeEnv
    (ctfe-env-arena-box-new
      (CtfeEnvArena
        (__tl_make-array (__tl_dyn-array CtfeEnvBinding) 1)
        0
        0
        (arena.tl_arena_current)))
    -1
    (None)
    (ctfe-env-metadata-box-new
      (CtfeEnvMetadata pools layouts reflections source-names 0 representation))
    macro-state))

(define (ctfe-env-new
  [pools : ast.AstNodePoolContext]
  [layouts : CtfeLayoutInfoList]
  [reflections : CtfeReflectInfoList]
  [source-names : ci.InternSourceNameSessionHandle]
  [macro-state : CompilerCtfeMacroState]) : CtfeEnv
  (ctfe-env-new-with-representation
    pools
    layouts
    reflections
    source-names
    macro-state
    (CtfeRepresentation
      (ctfe-representation-unchecked)
      -1
      -1
      (ctfe-empty-module-providers))))

(define (ctfe-env-empty-with-representation-and-pools-and-source-names-and-macro-state
  [pools : ast.AstNodePoolContext]
  [source-names : ci.InternSourceNameSessionHandle]
  [macro-state : CompilerCtfeMacroState]
  [representation : CtfeRepresentation]) : CtfeEnv
  (ctfe-env-new-with-representation
    pools
    (ctfe-layout-info-list-empty)
    (ctfe-reflect-info-list-empty)
    source-names
    macro-state
    representation))

(define (ctfe-env-empty-with-pools-and-source-names-and-macro-state
  [pools : ast.AstNodePoolContext]
  [source-names : ci.InternSourceNameSessionHandle]
  [macro-state : CompilerCtfeMacroState]) : CtfeEnv
  (ctfe-env-new
    pools
    (ctfe-layout-info-list-empty)
    (ctfe-reflect-info-list-empty)
    source-names
    macro-state))

(define (ctfe-env-empty-with-pools-and-source-names
  [pools : ast.AstNodePoolContext]
  [source-names : ci.InternSourceNameSessionHandle]) : CtfeEnv
  (ctfe-env-empty-with-pools-and-source-names-and-macro-state
    pools
    source-names
    (compiler-ctfe-serial-macro-state)))

(define (ctfe-env-empty-with-pools [pools : ast.AstNodePoolContext]) : CtfeEnv
  (ctfe-env-empty-with-pools-and-source-names
    pools
    (ci.intern-source-name-session-capture-active-handle)))

(define (ctfe-env-empty) : CtfeEnv
  (ctfe-env-empty-with-pools (ast.ast-node-pool-context-capture-active)))

(define (ctfe-env-with-layouts-and-pools
  [layouts : (& CtfeLayoutInfoList)]
  [pools : ast.AstNodePoolContext]) : CtfeEnv
  (ctfe-env-new
    pools
    (owned_view.compiler-owned-reference-shared-view layouts)
    (ctfe-reflect-info-list-empty)
    (ci.intern-source-name-session-capture-active-handle)
    (compiler-ctfe-serial-macro-state)))

(define (ctfe-env-with-reflections-and-pools
  [reflections : (& CtfeReflectInfoList)]
  [pools : ast.AstNodePoolContext]) : CtfeEnv
  (ctfe-env-new
    pools
    (ctfe-layout-info-list-empty)
    (owned_view.compiler-owned-reference-shared-view reflections)
    (ci.intern-source-name-session-capture-active-handle)
    (compiler-ctfe-serial-macro-state)))

(define (ctfe-env-with-reflections-and-pools-and-source-names
  [reflections : (& CtfeReflectInfoList)]
  [pools : ast.AstNodePoolContext]
  [source-names : ci.InternSourceNameSessionHandle]) : CtfeEnv
  (ctfe-env-new
    pools
    (ctfe-layout-info-list-empty)
    (owned_view.compiler-owned-reference-shared-view reflections)
    source-names
    (compiler-ctfe-serial-macro-state)))

(define (ctfe-env-with-metadata-and-pools-and-source-names-and-macro-state
  [layouts : (& CtfeLayoutInfoList)]
  [reflections : (& CtfeReflectInfoList)]
  [pools : ast.AstNodePoolContext]
  [source-names : ci.InternSourceNameSessionHandle]
  [macro-state : CompilerCtfeMacroState]) : CtfeEnv
  (ctfe-env-new
    pools
    (owned_view.compiler-owned-reference-shared-view layouts)
    (owned_view.compiler-owned-reference-shared-view reflections)
    source-names
    macro-state))

(define (ctfe-env-arena-segments-copy-range!
  [dst : (&mut dst (__tl_dyn-array (__tl_dyn-array CtfeEnvBinding)))]
  [src : (& src (__tl_dyn-array (__tl_dyn-array CtfeEnvBinding)))]
  [count : i64]) : unit
  (for [index (iterator.range 0 count)]
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))))

(define (ctfe-env-arena-add-segment! [store : (&mut store CtfeEnvArena)]) : unit
  (let
    [count : i64 store.segment-count]
    [capacity : i64 (array-length store.segments)]
    [owner : i64 store.owner-arena]
    (in-arena
      (unsafe
        (arena.from-raw-handle owner))
      (if (< count capacity)
        unit
        (let
          [bigger : (__tl_dyn-array (__tl_dyn-array CtfeEnvBinding))
            (__tl_make-array
              (__tl_dyn-array CtfeEnvBinding)
              (if (< capacity 1)
                1
                (* capacity 2)))]
          (ctfe-env-arena-segments-copy-range!
            (&mut bigger)
            (& store.segments)
            count)
          (set! store.segments bigger)))
      (set!
        (array-ref store.segments count)
        (__tl_make-array CtfeEnvBinding (ctfe-env-arena-segment-capacity)))
      (set! store.segment-count (+ count 1)))))

(define (ctfe-env-arena-ensure-index!
  [store : (&mut store CtfeEnvArena)]
  [index : i64]) : unit
  (let
    [segment-index : i64 (/ index (ctfe-env-arena-segment-capacity))]
    (while (>= segment-index store.segment-count)
      (ctfe-env-arena-add-segment! store))))

(define (ctfe-env-arena-write-index!
  [store : (&mut store CtfeEnvArena)]
  [index : i64]
  [binding : CtfeEnvBinding]) : unit
  (let
    [segment-index : i64 (/ index (ctfe-env-arena-segment-capacity))]
    [offset : i64 (- index (* segment-index (ctfe-env-arena-segment-capacity)))]
    [segment (&mut (array-ref store.segments segment-index))]
    (set! (array-ref segment offset) binding)))

(define (ctfe-env-arena-binding-at
  [store : (& store CtfeEnvArena)]
  [index : i64]) : CtfeEnvBinding
  (let
    [segment-index : i64 (/ index (ctfe-env-arena-segment-capacity))]
    [offset : i64 (- index (* segment-index (ctfe-env-arena-segment-capacity)))]
    [segment (& (array-ref store.segments segment-index))]
    (unsafe
      (ptr-read (ptr-offset (__tl_array-data (deref segment)) offset)))))

(define (ctfe-env-arena-push!
  [store : (&mut store CtfeEnvArena)]
  [binding : CtfeEnvBinding]) : i64
  (let
    [index : i64 store.len]
    (ctfe-env-arena-ensure-index! store index)
    (ctfe-env-arena-write-index! store index binding)
    (set! store.len (+ index 1))
    index))

;: The number of bindings in ENV's shared binding store. Pass it to
;: `ctfe-env-release-bindings-to!` to forget every binding appended after it.
(define (ctfe-env-binding-mark [env : (& env CtfeEnv)]) : i64
  (__tl-project-field (ctfe-env-arena-read env.arena-store) len))

;; Bindings above `mark` become free slots: the next push overwrites them in the
;; segments the store already owns, so the store grows only to its high-water
;; mark. A larger `mark` (the store was replaced or already released) is a no-op.
(define (ctfe-env-arena-release-to!
  [store : (&mut store CtfeEnvArena)]
  [mark : i64]) : unit
  (when (and (>= mark 0) (< mark store.len)) (set! store.len mark)))

;: Forget the bindings appended to ENV's shared binding store after MARK (from
;: `ctfe-env-binding-mark`). Only for a finished evaluation: every environment
;: snapshot whose head lies above MARK is invalid afterwards. CTFE values hold
;: no environment references, so a value the evaluation returned stays valid.
(define (ctfe-env-release-bindings-to! [env : (& env CtfeEnv)] [mark : i64]) : unit
  (let
    [store : (Box CtfeEnvArena) (ctfe-env-arena-box env.arena-store)]
    (ctfe-env-arena-release-to! (&mut (__tl-box-place store)) mark)))

(define (ctfe-env-append-binding
  [env : CtfeEnv]
  [name-id : i64]
  [value : CompilerCtfeValue]
  [ty : ast.AstType]
  [mutable-local : bool]) : CtfeEnv
  (let
    [store : (Box CtfeEnvArena) (ctfe-env-arena-box env.arena-store)]
    [syntax-pools
      : CtfeMaybeSyntaxPools
      ;; Provenance inspection must not clone a syntax value: cloning its pool
      ;; context creates detached state cells, so later builder nodes advance a
      ;; succession of snapshots instead of the environment's retained cursor.
      (ctfe-syntax-pools-for-value
        (ctfe-env-syntax-pools-live (& env))
        (& value))]
    [index : i64
      (ctfe-env-arena-push!
        (&mut (__tl-box-place store))
        (CtfeEnvBinding name-id value ty env.head mutable-local))]
    (CtfeEnv env.arena-store index syntax-pools env.metadata env.macro-state)))

(define (ctfe-env-extend-id
  [env : CtfeEnv]
  [name-id : i64]
  [value : (& CompilerCtfeValue)]) : CtfeEnv
  (let
    [value-ty : ast.AstType
      (ctfe-value-default-cast-type (ctfe-env-pools env) value)]
    (ctfe-env-append-binding
      env
      name-id
      (ctfe-value-owned-copy value)
      value-ty
      false)))

(define (ctfe-env-extend-typed-id
  [env : CtfeEnv]
  [name-id : i64]
  [value : CompilerCtfeValue]
  [ty : ast.AstType]) : CtfeEnv
  (ctfe-env-append-binding env name-id value ty false))

;; Only CTFE lexical `let` bindings receive mutable slots. This keeps compiler
;; metadata, macro parameters, and all runtime-only forms outside the mutation
;; surface while still allowing iterative compile-time syntax construction.
(define (ctfe-env-extend-local-typed-id
  [env : CtfeEnv]
  [name-id : i64]
  [value : CompilerCtfeValue]
  [ty : ast.AstType]) : CtfeEnv
  (ctfe-env-append-binding env name-id value ty true))

(define (ctfe-layout-field-list-with-capacity [capacity : i64]) : CtfeLayoutFieldList
  (CtfeLayoutFieldList
    (__tl_make-array CtfeLayoutField capacity)
    (__tl_make-array i64 capacity)
    0))

(define (ctfe-layout-field-list-empty) : CtfeLayoutFieldList
  (ctfe-layout-field-list-with-capacity 0))

(define (ctfe-layout-field-list-push-id
  [items : CtfeLayoutFieldList]
  [value : CtfeLayoutField]
  [key-id : i64]) : CtfeLayoutFieldList
  (let
    [n : i64 items.len]
    [slots : (__tl_dyn-array CtfeLayoutField) items.slots]
    [key-ids : (__tl_dyn-array i64) items.key-ids]
    (set! (array-ref slots n) value)
    (set! (array-ref key-ids n) key-id)
    (CtfeLayoutFieldList slots key-ids (+ n 1))))

(define (ctfe-layout-info-list-with-capacity [capacity : i64]) : CtfeLayoutInfoList
  (CtfeLayoutInfoList
    (__tl_make-array CtfeLayoutInfo capacity)
    (ctfe_key_map.with-capacity (+ (* capacity 2) 1))
    0
    (__tl_make-array CtfeLayoutPending 0)))

(define (ctfe-layout-info-list-empty) : CtfeLayoutInfoList
  (ctfe-layout-info-list-with-capacity 0))

(define (ctfe-metadata-grown-capacity [current : i64] [required : i64]) : i64
  (let
    [capacity : i64
      (if (< current 4)
        4
        current)]
    (while (< capacity required)
      (set! capacity (* capacity 2)))
    capacity))

(define (ctfe-layout-info-list-ensure-capacity
  [items : CtfeLayoutInfoList]
  [required : i64]) : CtfeLayoutInfoList
  (let
    [capacity : i64 (array-length items.slots)]
    (if (<= required capacity)
      items
      (let
        [grown : (__tl_dyn-array CtfeLayoutInfo)
          (__tl_make-array
            CtfeLayoutInfo
            (ctfe-metadata-grown-capacity capacity required))]
        (for [index (iterator.range 0 items.len)]
          (set!
            (array-ref grown index)
            (owned_view.compiler-owned-element-view items.slots index)))
        (set! items.slots grown)
        items))))

(define (ctfe-layout-info-list-contains-key-id?
  [items : (& CtfeLayoutInfoList)]
  [key-id : i64]) : bool
  (ctfe_key_map.contains? (& items.index) key-id))

(define (ctfe-layout-info-list-ref
  [items : (& CtfeLayoutInfoList)]
  [index : i64]) : CtfeLayoutInfo
  (owned_view.compiler-owned-element-view items.slots index))

(define (ctfe-layout-info-list-push-id
  [items : CtfeLayoutInfoList]
  [value : CtfeLayoutInfo]
  [name-id : i64]) : CtfeLayoutInfoList
  (let
    [n : i64 items.len]
    [slots : (__tl_dyn-array CtfeLayoutInfo) items.slots]
    [index : ctfe_key_map.Map items.index]
    (set! (array-ref slots n) value)
    (ctfe_key_map.insert-ref! (&mut index) name-id n)
    (CtfeLayoutInfoList slots index (+ n 1) items.pending)))

;; A compile-root declaration took over `slot`, a bare-name entry a module
;; declaration added: retrying that declaration must not overwrite it.
(define (ctfe-layout-info-list-release-alias-slot
  [items : (&mut items CtfeLayoutInfoList)]
  [slot : i64]) : unit
  (for [index (iterator.range 0 (array-length items.pending))]
    (when
      (= (array-ref items.pending index).alias-slot slot)
      (set! (array-ref items.pending index).alias-slot -1))))

;; Record that the entry at `pending`'s slots is the unknown sentinel.
(define (ctfe-layout-info-list-add-pending
  [items : CtfeLayoutInfoList]
  [pending : CtfeLayoutPending]) : CtfeLayoutInfoList
  (let
    [all : (__tl_dyn-array CtfeLayoutPending) items.pending]
    (__tl_array-push! all pending)
    (set! items.pending all)
    items))

(define (ctfe-reflect-field-list-with-capacity [capacity : i64]) : CtfeReflectFieldList
  (CtfeReflectFieldList (__tl_make-array CtfeReflectField capacity) 0 false))

(define (ctfe-reflect-field-list-ref
  [items : (& CtfeReflectFieldList)]
  [index : i64]) : CtfeReflectField
  (owned_view.compiler-owned-element-view items.slots index))

(define (ctfe-reflect-field-list-push
  [items : CtfeReflectFieldList]
  [value : CtfeReflectField]) : CtfeReflectFieldList
  (let
    [n : i64 items.len]
    [slots : (__tl_dyn-array CtfeReflectField) items.slots]
    (set! (array-ref slots n) value)
    (CtfeReflectFieldList slots (+ n 1) items.foreign?)))

(define (ctfe-reflect-variant-list-with-capacity [capacity : i64]) : CtfeReflectVariantList
  (CtfeReflectVariantList (__tl_make-array CtfeReflectVariant capacity) 0))

(define (ctfe-reflect-variant-list-ref
  [items : (& CtfeReflectVariantList)]
  [index : i64]) : CtfeReflectVariant
  (owned_view.compiler-owned-element-view items.slots index))

(define (ctfe-reflect-variant-list-push
  [items : CtfeReflectVariantList]
  [value : CtfeReflectVariant]) : CtfeReflectVariantList
  (let
    [n : i64 items.len]
    [slots : (__tl_dyn-array CtfeReflectVariant) items.slots]
    (set! (array-ref slots n) value)
    (CtfeReflectVariantList slots (+ n 1))))

(define (ctfe-reflect-info-list-with-capacity [capacity : i64]) : CtfeReflectInfoList
  (CtfeReflectInfoList
    (__tl_make-array CtfeReflectInfo capacity)
    (ctfe_key_map.with-capacity (+ (* capacity 2) 1))
    0
    (CtfeReflectAlignTable (__tl_make-array i64 0) 0)
    (ctfe_key_map.with-capacity 1)
    -1))

;; Record a struct's declared alignments under its canonical key.
(define (ctfe-reflect-info-list-add-aligns
  [items : CtfeReflectInfoList]
  [key-id : i64]
  [repr : (& repr ast.AstStructRepr)]
  [field-count : i64]) : CtfeReflectInfoList
  (let
    [aligns : CtfeReflectAlignTable items.aligns]
    [start : i64 aligns.len]
    [needed : i64 (+ start (+ 3 field-count))]
    [words : (__tl_dyn-array i64)
      (if (<= needed (array-length aligns.words))
        aligns.words
        (let
          [grown : (__tl_dyn-array i64)
            (__tl_make-array
              i64
              (ctfe-metadata-grown-capacity (array-length aligns.words) needed))]
          (for [index (iterator.range 0 start)]
            (set! (array-ref grown index) (array-ref aligns.words index)))
          grown))]
    (set! (array-ref words start) key-id)
    (set! (array-ref words (+ start 1)) field-count)
    (set!
      (array-ref words (+ start 2))
      (ast.ast-struct-repr-declared-align repr))
    (for [field (iterator.range 0 field-count)]
      (set!
        (array-ref words (+ (+ start 3) field))
        (ast.ast-struct-repr-field-declared-align repr field)))
    (CtfeReflectInfoList
      items.slots
      items.index
      items.len
      (CtfeReflectAlignTable words needed)
      items.aliases
      items.alias-scope)))

;; The declared alignment of the struct with canonical key `key-id`: its own
;; value for `field` -1, otherwise that field's. 0 when it declares none.
;; Later entries for the same `key-id` override earlier ones.
(define (ctfe-reflect-declared-align
  [items : (& items CtfeReflectInfoList)]
  [key-id : i64]
  [field : i64]) : i64
  (let
    [words : (__tl_dyn-array i64) items.aligns.words]
    [len : i64 items.aligns.len]
    [cursor : i64 0]
    [found : i64 0]
    (while (< cursor len)
      (let
        [count : i64 (array-ref words (+ cursor 1))]
        (when
          (= (array-ref words cursor) key-id)
          (set!
            found
            (if (< field count)
              (array-ref words (+ (+ cursor 3) field))
              0)))
        (+= cursor (+ 3 count))))
    found))

(define (ctfe-reflect-info-list-empty) : CtfeReflectInfoList
  (ctfe-reflect-info-list-with-capacity 0))

(define (ctfe-reflect-info-list-ensure-capacity
  [items : CtfeReflectInfoList]
  [required : i64]) : CtfeReflectInfoList
  (let
    [capacity : i64 (array-length items.slots)]
    (if (<= required capacity)
      items
      (let
        [grown : (__tl_dyn-array CtfeReflectInfo)
          (__tl_make-array
            CtfeReflectInfo
            (ctfe-metadata-grown-capacity capacity required))]
        (for [index (iterator.range 0 items.len)]
          (set!
            (array-ref grown index)
            (owned_view.compiler-owned-element-view items.slots index)))
        (set! items.slots grown)
        items))))

(define (ctfe-reflect-info-list-contains-key-id?
  [items : (& CtfeReflectInfoList)]
  [key-id : i64]) : bool
  (ctfe_key_map.contains? (& items.index) key-id))

(define (ctfe-reflect-info-list-push-id
  [items : CtfeReflectInfoList]
  [value : CtfeReflectInfo]
  [key-id : i64]) : CtfeReflectInfoList
  (let
    [n : i64 items.len]
    [slots : (__tl_dyn-array CtfeReflectInfo) items.slots]
    [index : ctfe_key_map.Map items.index]
    [aligns : CtfeReflectAlignTable items.aligns]
    (set! (array-ref slots n) value)
    (ctfe_key_map.insert-ref! (&mut index) key-id n)
    (CtfeReflectInfoList
      slots
      index
      (+ n 1)
      aligns
      items.aliases
      items.alias-scope)))

;; Retained as a compatibility hook for callers that delimit metadata builds.
;; Each metadata list now owns its id index, so no shared String-derived set is
;; reset here.
(define (ctfe-build-seen-reset!) : unit
  unit)

(define (ctfe-layout-info-list-add-if-missing-id
  [layouts : CtfeLayoutInfoList]
  [info : (& CtfeLayoutInfo)]
  [name-id : i64]) : CtfeLayoutInfoList
  (if (ctfe_key_map.contains? (& layouts.index) name-id)
    layouts
    (ctfe-layout-info-list-push-id
      layouts
      (owned_view.compiler-owned-reference-shared-view info)
      name-id)))

(define (ctfe-layout-info-lookup-name-id
  [layouts : (& CtfeLayoutInfoList)]
  [name-id : i64]) : CtfeMaybeLayoutInfo
  (match (ctfe_key_map.get (& layouts.index) (ctfe-name-id-key name-id))
    [(LookupFound slot) (Some (ctfe-layout-info-list-ref layouts slot))]
    [(LookupMissing) (None)]))

(define (ctfe-layout-field-offset-id
  [fields : (& fields CtfeLayoutFieldList)]
  [name-id : i64]) : i64
  (for [index (iterator.range 0 fields.len)]
    (when
      (= (array-ref fields.key-ids index) name-id)
      (match (& (array-ref fields.slots index))
        [(Field _ offset) (return offset)])))
  -1)

(define (ctfe-env-shared-view [env : (& CtfeEnv)]) : CtfeEnv
  (deref env))

(define (ctfe-env-layouts [env : (& env CtfeEnv)]) : CtfeLayoutInfoList
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    metadata.layouts))

(define (ctfe-env-reflections [env : (& env CtfeEnv)]) : CtfeReflectInfoList
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    metadata.reflections))

;; Pool contexts are mutable state cells, not owned values. Keep this accessor
;; syntax-level so its explicit shallow read reaches the consumer directly;
;; returning an `AstNodePoolContext` through a function's owned-value boundary
;; would detach the cells under by-value ownership.
(define (ctfe-env-pools-address [env : (& env CtfeEnv)]) : u64
  (let
    [cell : (CtfeEnvRef env) (CtfeEnvRef env)]
    [env-address : u64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of cell) : (Ptr u64))))]
    ;; CtfeEnv word 6 is the metadata box pointer, and `pools` is the first
    ;; field of that boxed payload.
    (unsafe
      (ptr-read (ptr-offset (int->ptr env-address : (Ptr u64)) 6)))))

(defmacro (ctfe-env-pools [env : Expr]) : ast.AstNodePoolContext
  `(unsafe
    (ptr-read
      (int->ptr (ctfe-env-pools-address ,env) : (Ptr ast.AstNodePoolContext)))))

;; A caller pool can be a newer snapshot of the transformer's backing tables.
;; Advance the owning context before appending provenance wrappers, while the
;; pool primitive's storage check keeps unrelated syntax domains isolated.
(define (ctfe-env-adopt-active-pools! [env : (& env CtfeEnv)]) : unit
  (let
    [owner-address : u64 (ctfe-env-pools-address env)]
    [syntax-address : u64 (ctfe-env-syntax-pool-context-address-live env)]
    (ast.ast-node-pool-context-adopt-newer-cells!
      (ctfe-pool-context-cell-address-at owner-address 0)
      (ctfe-pool-context-cell-address-at owner-address 1)
      (ctfe-pool-context-cell-address-at syntax-address 0)
      (ctfe-pool-context-cell-address-at syntax-address 1))
    (if (ast.ast-node-pool-has-active-context?)
      (ast.ast-node-pool-context-adopt-newer-cells!
        (ctfe-pool-context-cell-address-at owner-address 0)
        (ctfe-pool-context-cell-address-at owner-address 1)
        (ast.ast-node-pool-active-context-expr-cell-address)
        (ast.ast-node-pool-active-context-type-cell-address))
      unit)))

(define (ctfe-env-publish-owning-pools! [env : (& env CtfeEnv)]) : unit
  (let
    [owner-address : u64 (ctfe-env-pools-address env)]
    [syntax-address : u64 (ctfe-env-syntax-pool-context-address-live env)]
    (ast.ast-node-pool-context-adopt-newer-cells!
      (ctfe-pool-context-cell-address-at syntax-address 0)
      (ctfe-pool-context-cell-address-at syntax-address 1)
      (ctfe-pool-context-cell-address-at owner-address 0)
      (ctfe-pool-context-cell-address-at owner-address 1))
    (if (ast.ast-node-pool-has-active-context?)
      (ast.ast-node-pool-context-adopt-newer-cells!
        (ast.ast-node-pool-active-context-expr-cell-address)
        (ast.ast-node-pool-active-context-type-cell-address)
        (ctfe-pool-context-cell-address-at owner-address 0)
        (ctfe-pool-context-cell-address-at owner-address 1))
      unit)))

(define (ctfe-env-source-names [env : (& env CtfeEnv)]) : ci.InternSourceNameSessionHandle
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    metadata.source-names))

(define (ctfe-env-structural-session [env : (& env CtfeEnv)]) : cis.InternStructuralSessionHandle
  (cis.intern-structural-session-handle-from-source-names
    (ctfe-env-source-names env)))

(define (ctfe-env-macro-state [env : (& env CtfeEnv)]) : CompilerCtfeMacroState
  (CompilerCtfeMacroState env.macro-state.address))

;; A transformer reads its definition body from `ctfe-env-pools`, but syntax
;; selected from a variadic caller argument may belong to a newer pool. Carry
;; that pool on every environment extension so generated nodes and captured
;; children always share ownership without rescanning lexical locals.
(define (ctfe-env-syntax-pools-address [env : (& env CtfeEnv)]) : u64
  (let
    [cell : (CtfeEnvRef env) (CtfeEnvRef env)]
    [env-address : u64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of cell) : (Ptr u64))))]
    ;; The inline CtfeMaybeSyntaxPools begins at word 2 of CtfeEnv.
    (+ env-address 16)))

(defmacro (ctfe-env-syntax-pools-live [env : Expr]) : CtfeMaybeSyntaxPools
  `(unsafe
    (ptr-read
      (int->ptr
        (ctfe-env-syntax-pools-address ,env)
        : (Ptr CtfeMaybeSyntaxPools)))))

;; Public read boundary. Internal builders use the macro above so mutations
;; reach the retained state cell before any owned-value return can detach it.
(define (ctfe-env-syntax-pools [env : (& env CtfeEnv)]) : CtfeMaybeSyntaxPools
  (ctfe-env-syntax-pools-live env))

(defmacro (ctfe-env-syntax-pool-context-live [env : Expr]) : ast.AstNodePoolContext
  `(unsafe
    (ptr-read
      (int->ptr
        (ctfe-env-syntax-pool-context-address-live ,env)
        : (Ptr ast.AstNodePoolContext)))))

;; Mutation cannot cross the aggregate match/binding above: under ordinary
;; by-value ownership, binding the `Some` payload detaches its dynamic-array
;; state cells. Builders that append to the retained syntax pool therefore
;; select the inline context by address and pass only its scalar cell pointers.
;; `None` is variant zero; `Some` stores AstNodePoolContext immediately after
;; the discriminant.
(define (ctfe-env-syntax-pool-context-address-live [env : (& env CtfeEnv)]) : u64
  (let
    [syntax-address : u64 (ctfe-env-syntax-pools-address env)]
    [tag : i64
      (unsafe
        (ptr-read (int->ptr syntax-address : (Ptr i64))))]
    (if (= tag 0)
      (ctfe-env-pools-address env)
      (+ syntax-address 8))))

(define (ctfe-pool-context-cell-address-at
  [pools-address : u64]
  [field-index : i64]) : u64
  (let
    [fields : (Ptr u64)
      (unsafe
        (int->ptr pools-address : (Ptr u64)))]
    (unsafe
      (ptr-read (ptr-offset fields field-index)))))

(define (ctfe-syntax-pools-for-value
  [current : CtfeMaybeSyntaxPools]
  [value : (& CompilerCtfeValue)]) : CtfeMaybeSyntaxPools
  (match (ctfe-value-syntax-pools value)
    [(Some pools) (Some pools)]
    [(None) current]))

(define (ctfe-env-syntax-pool-context [env : (& env CtfeEnv)]) : ast.AstNodePoolContext
  (ctfe-env-syntax-pool-context-live env))

(define (ctfe-syntax-ast-push [env : (& env CtfeEnv)] [node : (& ast.AstExpr)]) : i64
  (ctfe-env-adopt-active-pools! env)
  (ctfe-env-publish-owning-pools! env)
  (let
    [pushed : i64
      (ast.ast-node-pool-context-expr-push-cells
        (ctfe-pool-context-cell-address-at
          (ctfe-env-syntax-pool-context-address-live env)
          0)
        (ctfe-pool-context-cell-address-at
          (ctfe-env-syntax-pool-context-address-live env)
          1)
        node)]
    (ctfe-env-adopt-active-pools! env)
    (ctfe-env-publish-owning-pools! env)
    pushed))

(define (ctfe-syntax-expr-value
  [env : (& env CtfeEnv)]
  [node : i64]
  [ty : ast.AstType]) : CompilerCtfeValue
  ;; Direct builders append through retained syntax cells. Publish their new
  ;; cursor before another caller/captured branch can reuse the same row.
  (ctfe-env-adopt-active-pools! env)
  (ctfe-env-publish-owning-pools! env)
  (match (ctfe-env-syntax-pools-live env)
    [(Some pools) (CapturedExpr node ty pools)]
    [(None) (Expr node ty)]))

(define (ctfe-syntax-expr-push
  [env : (& env CtfeEnv)]
  [node : (& ast.AstExpr)]
  [ty : ast.AstType]) : CompilerCtfeValue
  (ctfe-syntax-expr-value env (ctfe-syntax-ast-push env node) ty))

;; `env` evaluating one comptime expression whose type literals the caller
;; resolved in `resolutions`.
(define (ctfe-env-with-type-literals
  [env : CtfeEnv]
  [resolutions : CtfeTypeLiteralResolutions]) : CtfeEnv
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    [boxed : (Box CtfeTypeLiteralResolutions) (box resolutions)]
    [address : u64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of boxed) : (Ptr u64))))]
    (set! metadata.type-literals address)
    (set! env.metadata (ctfe-env-metadata-box-new metadata))
    env))

;; `env` evaluating as code of REPRESENTATION: outside an (:opaque)
;; aggregate's module family or provider, its layout and reflection queries
;; fail (#8735, #8733).
(define (ctfe-env-with-representation
  [env : CtfeEnv]
  [representation : CtfeRepresentation]) : CtfeEnv
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    (set! metadata.representation representation)
    (set! env.metadata (ctfe-env-metadata-box-new metadata))
    env))

;; The provider of code typecheck already admitted, which lowering re-reads:
;; it keeps the module-family test, not the provider's (#8733).
(define (ctfe-provider-admitted) : i64
  -5)

;; The loader's stdlib provider (`compiler-load-provider-stdlib`, #11186).
(define (ctfe-provider-stdlib) : i64
  -2)

;; Update only the private-intrinsic definition-site provider on `env` while
;; preserving its caller-side (:opaque) representation authority (#11186).
(define (ctfe-env-with-private-intrinsic-provider
  [env : CtfeEnv]
  [provider : i64]) : CtfeEnv
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    (set! metadata.representation.private-intrinsic-provider provider)
    (set! env.metadata (ctfe-env-metadata-box-new metadata))
    env))

(define (ctfe-private-intrinsic-admitted?
  [env : (& env CtfeEnv)]
  [head-id : i64]) : bool
  (let
    [view : CtfeEnv (deref env)]
    [provider : i64
      (__tl-project-field
        (__tl-project-field
          (ctfe-env-metadata-read view.metadata)
          representation)
        private-intrinsic-provider)]
    (or
      (= provider (ctfe-provider-admitted))
      (= provider (ctfe-provider-stdlib))
      (and
        cis.intern-macro-global-runtime-private-intrinsic?
        (match (cis.intern-structural-session-macro-global-record-for-raw
          (ctfe-env-structural-session env)
          head-id)
          [(Some record)
            (match record.role
              [(RuntimePrivateIntrinsic) true]
              [_ false])]
          [(No) false])))))

;; The representation module of an evaluation no module's code runs, such as
;; a lowering-time refold of a comptime form typecheck already admitted.
(define (ctfe-representation-unchecked) : i64
  -2)

;; Whether USE-MODULE is DEF-MODULE or one of its dotted descendants, so in
;; the module family that owns DEF-MODULE's (:opaque) representations (#6999).
;; Files without a `(module ...)` declaration share the entry module, which
;; a negative id or the empty name denotes.
(define (ctfe-module-name-descendant?
  [use-name : (& use-name str)]
  [def-name : (& def-name str)]) : bool
  (let
    [def-length : i64 (string.string-length def-name)]
    (and
      (> def-length 0)
      (> (string.string-length use-name) def-length)
      (string.is-string-prefix-at use-name def-name 0)
      (= (string.string-ref use-name def-length) '.'))))

(define (ctfe-module-in-family? [use-module : i64] [def-module : i64]) : bool
  (let
    [use-root : bool (or (< use-module 0) (ctfe-root-module-id? use-module))]
    [def-root : bool (or (< def-module 0) (ctfe-root-module-id? def-module))]
    (cond
      [(or use-root def-root) (and use-root def-root)]
      [(= use-module def-module) true]
      [else
        (let
          [def-text : String (ci.intern-syntax-name-text-or def-module "")]
          [use-text : String (ci.intern-syntax-name-text-or use-module "")]
          (ctfe-module-name-descendant? (& use-text) (& def-text)))])))

;; The type a TypeLiteral with type id `id` denotes: the caller's resolution
;; when it recorded one, otherwise the written type.
(define (ctfe-type-literal-type [env : (& env CtfeEnv)] [id : i64]) : ast.AstType
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    [address : u64 metadata.type-literals]
    (if (= address (cast 0 : u64))
      (ctfe-ty-get env id)
      (let
        [resolutions : CtfeTypeLiteralResolutions
          (unsafe
            (ptr-read (int->ptr address : (Ptr CtfeTypeLiteralResolutions))))]
        [count : i64 (ast.ast-type-list-len (& resolutions.written))]
        [index : i64 0]
        [resolved : i64 id]
        (while (< index count)
          (if (= (ast.ast-type-list-get (& resolutions.written) index -1) id)
            (begin
              (set!
                resolved
                (ast.ast-type-list-get (& resolutions.resolved) index id))
              (set! index count))
            (+= index 1)))
        (ctfe-ty-get env resolved)))))

(define (ctfe-env-rebase-pools [env : CtfeEnv] [pools : ast.AstNodePoolContext]) : CtfeEnv
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    (set! metadata.pools pools)
    (set! env.metadata (ctfe-env-metadata-box-new metadata))
    env))

(define (ctfe-env-rebase-pools-and-representation
  [env : CtfeEnv]
  [pools : ast.AstNodePoolContext]
  [representation : CtfeRepresentation]) : CtfeEnv
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    (set! metadata.pools pools)
    (set! metadata.representation representation)
    (set! env.metadata (ctfe-env-metadata-box-new metadata))
    env))

;; `env` reading `reflections` as its reflection metadata.
(define (ctfe-env-with-reflections
  [env : CtfeEnv]
  [reflections : CtfeReflectInfoList]) : CtfeEnv
  (let
    [metadata : CtfeEnvMetadata (ctfe-env-metadata-read env.metadata)]
    (set! metadata.reflections reflections)
    (set! env.metadata (ctfe-env-metadata-box-new metadata))
    env))

;; Binding-clause syntax values predate the pool-bearing CapturedExpr variants.
;; For a binding-prefix transformer such as `for`, their child IDs come from a
;; newer snapshot of the definition/caller pool. Keep that pool both as the
;; evaluator's read view and as syntax-construction provenance so the produced
;; root carries it back through macro expansion. Callers must not pass an
;; unrelated pool.
(define (ctfe-env-rebase-syntax-pools
  [env : CtfeEnv]
  [pools : ast.AstNodePoolContext]) : CtfeEnv
  (let
    [rebased : CtfeEnv (ctfe-env-rebase-pools env pools)]
    (set! rebased.syntax-pools (Some pools))
    rebased))

(define (ctfe-ast-get [env : (& env CtfeEnv)] [id : i64]) : ast.AstExpr
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    (ast.ast-node-pool-context-expr-get pools id)))

(define (ctfe-ast-push [env : (& env CtfeEnv)] [node : ast.AstExpr]) : i64
  (ast.ast-node-pool-context-expr-push (ctfe-env-pools env) node))

(define (ctfe-expr-span-wrapper-inner
  [pools : (& pools ast.AstNodePoolContext)]
  [id : i64]) : i64
  (if (< id 0)
    -1
    (let
      [node : ast.AstExpr
        (ast.ast-expr-segment-bases-get
          (ast.ast-node-pool-context-expr-segment-bases pools)
          id)]
      (ast.ast-expr-ref-span-wrapper-inner (& node)))))

(define (ctfe-expr-unspan [env : (& env CtfeEnv)] [expr : ast.AstExpr]) : ast.AstExpr
  (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools env)) (& expr)))

(define (ctfe-ty-get [env : (& env CtfeEnv)] [id : i64]) : ast.AstType
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    (ast.ast-node-pool-context-type-get pools id)))

(define (ctfe-env-type-bases [env : (& env CtfeEnv)]) : i64
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    (ast.ast-node-pool-context-type-segment-bases (& pools))))

;: A builder copy of type list `list` of the env's own type pool.
(define (ctfe-env-type-list [env : (& env CtfeEnv)] [list : i64]) : ast.AstTypeList
  (ast.ast-type-list-from-store (ctfe-env-type-bases env) list))

;: The items of lifetime list `list` of the env's own type pool.
(define (ctfe-env-lifetimes [env : (& env CtfeEnv)] [list : i64]) : ast.AstLifetimeList
  (ast.ast-lifetime-list-from-store (ctfe-env-type-bases env) list))

;: Intern `lifetimes` into the env's own type pool, like `ctfe-ty-push`.
(define (ctfe-env-lifetime-list-intern
  [env : (& env CtfeEnv)]
  [lifetimes : (& lifetimes ast.AstLifetimeList)]) : i64
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    (ast.ast-id-list-intern-with-pools
      (& pools)
      (& lifetimes.slots)
      lifetimes.len)))

;: Intern `ty` in the env's own type pool and return its AstTypeId. Type ids
;; are only meaningful inside the pool that issued them, so an AstExpr built
;; for this env must carry ids pushed here rather than ids copied in from a
;; caller pool.
(define (ctfe-ty-push [env : (& env CtfeEnv)] [ty : (& ast.AstType)]) : i64
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    (ast.ast-type-pool-cell-push! pools.type-pool ty)))

;; Lookup result for an environment probe.
(defenum CtfeMaybeValue
  (None)
  (Some CompilerCtfeValue))

(define (ctfe-env-find-slot
  [store : (& CtfeEnvArena)]
  [head : i64]
  [name-id : i64]) : i64
  (let
    [index : i64 head]
    (while (>= index 0)
      (let
        [binding : CtfeEnvBinding (ctfe-env-arena-binding-at store index)]
        (when (= binding.key name-id) (return index))
        (set! index binding.parent)))
    -1))

(define (ctfe-env-lookup-id [env : (& env CtfeEnv)] [name-id : i64]) : CtfeMaybeValue
  (let
    [store : CtfeEnvArena (ctfe-env-arena-read env.arena-store)]
    [slot : i64 (ctfe-env-find-slot store env.head name-id)]
    (if (< slot 0)
      (None)
      (let
        [binding : CtfeEnvBinding (ctfe-env-arena-binding-at store slot)]
        (Some binding.value)))))

(define (ctfe-env-lookup-type-id [env : (& env CtfeEnv)] [name-id : i64]) : ast.AstMaybeType
  (let
    [store : CtfeEnvArena (ctfe-env-arena-read env.arena-store)]
    [slot : i64 (ctfe-env-find-slot store env.head name-id)]
    (if (< slot 0)
      (No)
      (let
        [binding : CtfeEnvBinding (ctfe-env-arena-binding-at store slot)]
        (Some binding.ty)))))

;; Set the nearest CTFE-local binding. Finding an immutable binding with the
;; same name stops the search, matching ordinary lexical shadowing rules.
(define (ctfe-env-set-local-id!
  [env : CtfeEnv]
  [name-id : i64]
  [value : CompilerCtfeValue]) : bool
  (let
    [store : (Box CtfeEnvArena) (ctfe-env-arena-box env.arena-store)]
    [slot : i64 (ctfe-env-find-slot (__tl-box-place store) env.head name-id)]
    (if (< slot 0)
      false
      (let
        [binding : CtfeEnvBinding
          (ctfe-env-arena-binding-at (__tl-box-place store) slot)]
        (if binding.mutable-local
          (begin
            (set! binding.value value)
            (ctfe-env-arena-write-index!
              (&mut (__tl-box-place store))
              slot
              binding)
            true)
          false)))))

(define (ctfe-string-prefix? [text : (& str)] [prefix : String]) : bool
  (let
    [text-len : i64 (ctfe-private-string-length text)]
    [prefix-len : i64 (ctfe-private-string-length prefix)]
    (if (< text-len prefix-len)
      false
      (let
        [i : i64 0]
        [same : bool true]
        (while (and same (< i prefix-len))
          (if (=
            (cast (ctfe-private-string-ref text i) : i64)
            (cast (ctfe-private-string-ref prefix i) : i64))
            (+= i 1)
            (set! same false)))
        same))))

(define (ctfe-string-slice-eq? [text : String] [start : i64] [needle : String]) : bool
  (let
    [text-len : i64 (ctfe-private-string-length text)]
    [needle-len : i64 (ctfe-private-string-length needle)]
    (if (or (< start 0) (> (+ start needle-len) text-len))
      false
      (let
        [i : i64 0]
        [same : bool true]
        (while (and same (< i needle-len))
          (if (=
            (cast (ctfe-private-string-ref text (+ start i)) : i64)
            (cast (ctfe-private-string-ref needle i) : i64))
            (+= i 1)
            (set! same false)))
        same))))

(define (ctfe-string-eq-after-prefix?
  [name : String]
  [prefix : String]
  [base : String]) : bool
  (let
    [name-len : i64 (ctfe-private-string-length name)]
    [prefix-len : i64 (ctfe-private-string-length prefix)]
    [base-len : i64 (ctfe-private-string-length base)]
    (and
      (= name-len (+ prefix-len base-len))
      (ctfe-string-prefix? (string.copy name) (string.copy prefix))
      (ctfe-string-slice-eq? name prefix-len base))))

(define (ctfe-string-suffix-with-prefix?
  [name : String]
  [prefix : String]
  [base : String]) : bool
  (let
    [name-len : i64 (ctfe-private-string-length name)]
    [prefix-len : i64 (ctfe-private-string-length prefix)]
    [base-len : i64 (ctfe-private-string-length base)]
    [start : i64 (- name-len (+ prefix-len base-len))]
    (and
      (>= start 0)
      (ctfe-string-slice-eq? (string.copy name) start prefix)
      (ctfe-string-slice-eq? name (+ start prefix-len) base))))

(define (ctfe-string-has-module-separator? [name : String]) : bool
  (let
    [i : i64 0]
    [n : i64 (ctfe-private-string-length name)]
    [found : bool false]
    (while (and (not found) (< i n))
      (let
        [c : i64 (cast (ctfe-private-string-ref name i) : i64)]
        (if (or (= c 46) (= c 47))
          (set! found true)
          (+= i 1))))
    found))

(define (ctfe-string-contains-string-token? [name : (& str)]) : bool
  (let
    [i : i64 0]
    [n : i64 (ctfe-private-string-length name)]
    [found : bool false]
    (while (and (not found) (<= (+ i 6) n))
      (if (and
        (= (cast (ctfe-private-string-ref name i) : i64) 115)
        (= (cast (ctfe-private-string-ref name (+ i 1)) : i64) 116)
        (= (cast (ctfe-private-string-ref name (+ i 2)) : i64) 114)
        (= (cast (ctfe-private-string-ref name (+ i 3)) : i64) 105)
        (= (cast (ctfe-private-string-ref name (+ i 4)) : i64) 110)
        (= (cast (ctfe-private-string-ref name (+ i 5)) : i64) 103))
        (set! found true)
        (+= i 1)))
    found))

(define (ctfe-string-helper-candidate-name-id? [name : (& str)] [name-id : i64]) : bool
  (or
    (ctfe-string-contains-string-token? name)
    (ctfe-builtin-string-ref-id? name-id)
    (ctfe-builtin-string-length-id? name-id)))

(define (ctfe-hygiene-enabled-id) : i64
  -2)

(define (ctfe-hygiene-global-prefix) : String
  "__tl_macro_global$")

(define (ctfe-hygiene-enabled? [env : (& env CtfeEnv)]) : bool
  (match (ctfe-env-lookup-id env (ctfe-hygiene-enabled-id))
    [(Some value)
      (match (ctfe-value-owned-copy (& value))
        [(Bool enabled) enabled]
        [_ false])]
    [(None) false]))

(define (ctfe-quote-name-id [env : (& env CtfeEnv)] [name : i64]) : i64
  (if (ctfe-hygiene-enabled? env)
    (if (cis.intern-structural-session-template-source-id?
      (ctfe-env-structural-session env)
      name)
      name
      (if (ci.intern-renderable-id? name)
        (cis.intern-template-source-identity-raw
          (cis.intern-structural-session-template-source-identity
            (ctfe-env-structural-session env)
            name))
        name))
    name))

;; A template lifetime carries the same quote-time origin mark as a template
;; name, so hygiene can tell it from a caller lifetime of the same spelling
;; (#9722). The elided lifetime is not a name and stays unmarked.
(define (ctfe-quote-lifetime-id [env : (& env CtfeEnv)] [lifetime : i64]) : i64
  (if (= lifetime (ast.ast-lifetime-fallback))
    lifetime
    (ctfe-quote-name-id env lifetime)))

(define (ctfe-quote-lifetime-list [env : (& env CtfeEnv)] [lifetimes : i64]) : i64
  (let
    [bases : i64 (ctfe-env-type-bases env)]
    [count : i64 (ast.ast-type-list-store-len bases lifetimes)]
    [out : ast.AstLifetimeList (ast.ast-lifetime-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (ast.ast-lifetime-list-push
        (&mut out)
        (ctfe-quote-lifetime-id
          env
          (ast.ast-type-list-store-get bases lifetimes index))))
    (ctfe-env-lifetime-list-intern env (& out))))

(define (ctfe-hygiene-global-base [name : (& str)]) : String
  (string.substring
    name
    (ctfe-private-string-length (ctfe-hygiene-global-prefix))
    (-
      (ctfe-private-string-length name)
      (ctfe-private-string-length (ctfe-hygiene-global-prefix)))))

(define (ctfe-hygiene-context-separator-index [payload : (& str)]) : i64
  (let
    [i : i64 0]
    [n : i64 (ctfe-private-string-length payload)]
    [found : i64 -1]
    (while (and (< i n) (< found 0))
      (if (= (cast (ctfe-private-string-ref payload i) : i64) 124)
        (set! found i)
        (+= i 1)))
    found))

(define (ctfe-hygiene-global-call-name [name : (& str)]) : String
  (if (ctfe-string-prefix? name (ctfe-hygiene-global-prefix))
    (let
      [payload : String (ctfe-hygiene-global-base name)]
      [sep : i64 (ctfe-hygiene-context-separator-index (& payload))]
      (if (< sep 0)
        payload
        (let
          [start : i64 (+ sep 1)]
          (string.substring
            payload
            start
            (- (ctfe-private-string-length payload) start)))))
    (string.copy name)))

(define (ctfe-symbol-module-key [module : String] [name : String]) : String
  (if (= (ctfe-private-string-length module) 0)
    name
    (str_cat.str-cat module "/" name)))

(define (ctfe-module-macro-export-reset-for-state!
  [state : CompilerCtfeMacroState]) : unit
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (in-arena
      (unsafe
        (arena.from-raw-handle data.map-storage-arena))
      (if (< (ctfe_key_map.capacity (& data.module-macro-export-keys)) 256)
        (set! data.module-macro-export-keys (ctfe_key_map.with-capacity 256))
        (ctfe_key_map.clear-ref! (&mut data.module-macro-export-keys))))
    (compiler-ctfe-macro-state-data-set! state data)))

(define (ctfe-module-macro-export-add-id-for-state!
  [state : CompilerCtfeMacroState]
  [module-id : i64]
  [name-id : i64]) : unit
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (compiler-ctfe-key-map-grow-for-state-if-needed!
      state
      (&mut data.module-macro-export-keys))
    (ctfe_key_map.insert-ref!
      (&mut data.module-macro-export-keys)
      (ctfe-qualified-name-key-id module-id name-id)
      1)
    (compiler-ctfe-macro-state-data-set! state data)))

(define (ctfe-module-macro-export-id-for-state?
  [state : CompilerCtfeMacroState]
  [module-id : i64]
  [name-id : i64]) : bool
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (ctfe_key_map.contains?
      (& data.module-macro-export-keys)
      (ctfe-qualified-name-key-id module-id name-id))))

(define (ctfe-module-macro-export-reset!) : unit
  (ctfe-module-macro-export-reset-for-state! (compiler-ctfe-serial-macro-state)))

(define (ctfe-module-macro-export-add-id! [module-id : i64] [name-id : i64]) : unit
  (ctfe-module-macro-export-add-id-for-state!
    (compiler-ctfe-serial-macro-state)
    module-id
    name-id))

;; Public value signatures are indexed separately from CtfeEnv. Keeping this
;; reset-scoped side table avoids widening every immutable CTFE environment
;; node. Values are type-pool handles, so the map retains only two i64s per
;; public signature and identical top-level types remain hash-consed.
(defenum CtfeMaybeModuleValueType
  (None)
  (Some ast.AstType bool))

(define (ctfe-module-value-reflection-enable-for-state!
  [state : CompilerCtfeMacroState]
  [enabled : bool]) : unit
  (unsafe
    (set!
      (deref (compiler-ctfe-macro-state-ptr state)).module-value-reflection-enabled
      enabled)))

(define (ctfe-module-value-reflection-enabled-for-state?
  [state : CompilerCtfeMacroState]) : bool
  (unsafe
    (deref (compiler-ctfe-macro-state-ptr state)).module-value-reflection-enabled))

(define (ctfe-module-value-reset-for-state! [state : CompilerCtfeMacroState]) : unit
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    [minimum-capacity : i64
      (if data.module-value-reflection-enabled
        1024
        1)]
    (in-arena
      (unsafe
        (arena.from-raw-handle data.map-storage-arena))
      (if (<
        (ctfe_key_map.capacity (& data.module-value-type-ids))
        minimum-capacity)
        (set!
          data.module-value-type-ids
          (ctfe_key_map.with-capacity minimum-capacity))
        (ctfe_key_map.clear-ref! (&mut data.module-value-type-ids))))
    (compiler-ctfe-macro-state-data-set! state data)))

(define (ctfe-module-value-add-id-for-state!
  [state : CompilerCtfeMacroState]
  [module-id : i64]
  [name-id : i64]
  [ty : (& ast.AstType)]
  [unsafe? : bool]) : unit
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (when
      data.module-value-reflection-enabled
      (compiler-ctfe-key-map-grow-for-state-if-needed!
        state
        (&mut data.module-value-type-ids))
      (ctfe_key_map.insert-ref!
        (&mut data.module-value-type-ids)
        (ctfe-qualified-name-key-id module-id name-id)
        (let
          [id : i64 (ast.ty-node-push ty)]
          (if unsafe?
            (bit-not id)
            id)))
      (compiler-ctfe-macro-state-data-set! state data))))

(define (ctfe-module-value-type-id-for-state
  [state : CompilerCtfeMacroState]
  [module-id : i64]
  [name-id : i64]) : CtfeMaybeModuleValueType
  (let
    [data : CompilerCtfeMacroStateData (compiler-ctfe-macro-state-data state)]
    (if data.module-value-reflection-enabled
      (match (ctfe_key_map.get
        (& data.module-value-type-ids)
        (ctfe-qualified-name-key-id module-id name-id))
        [(LookupFound type-id)
          ;; A complemented handle records an unsafe declaration in the same map.
          (if (< type-id 0)
            (Some (ast.ty-node-get (bit-not type-id)) true)
            (Some (ast.ty-node-get type-id) false))]
        [(LookupMissing) (None)])
      (None))))

(define (ctfe-reflect-info-list-add-if-missing-id
  [infos : CtfeReflectInfoList]
  [info : CtfeReflectInfo]
  [key-id : i64]) : CtfeReflectInfoList
  (if (ctfe_key_map.contains? (& infos.index) key-id)
    infos
    (ctfe-reflect-info-list-push-id infos info key-id)))

(define (ctfe-reflect-info-lookup-name-id
  [infos : (& infos CtfeReflectInfoList)]
  [name-id : i64]) : CtfeMaybeReflectInfo
  (match (ctfe_key_map.get (& infos.index) (ctfe-name-id-key name-id))
    [(LookupFound slot)
      (Some (clone-ctfe-reflect-info (& (array-ref infos.slots slot))))]
    [(LookupMissing) (None)]))

(define (ctfe-reflect-field-list-from-fields-into
  [fields : (& fields ast.AstFieldDefList)]
  [index : i64]
  [out : CtfeReflectFieldList]) : CtfeReflectFieldList
  (if (>= index fields.len)
    out
    (match (ast.ast-field-def-list-get
      fields
      index
      (ast.ast-field-def-fallback))
      [(Def name ty _ opaque?)
        (ctfe-reflect-field-list-from-fields-into
          fields
          (+ index 1)
          (ctfe-reflect-field-list-push
            out
            (Field (ci.intern-syntax-id-value name) ty opaque?)))])))

(define (ctfe-reflect-field-list-from-fields [fields : (& ast.AstFieldDefList)]) : CtfeReflectFieldList
  (ctfe-reflect-field-list-from-fields-into
    fields
    0
    (ctfe-reflect-field-list-with-capacity fields.len)))

(define (ctfe-reflect-variant-list-from-variants-into
  [variants : (& variants ast.AstVariantDefList)]
  [index : i64]
  [out : CtfeReflectVariantList]) : CtfeReflectVariantList
  (if (>= index variants.len)
    out
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def name payloads _)
        (ctfe-reflect-variant-list-from-variants-into
          variants
          (+ index 1)
          (ctfe-reflect-variant-list-push out (Variant name payloads)))])))

(define (ctfe-reflect-variant-list-from-variants
  [variants : (& ast.AstVariantDefList)]) : CtfeReflectVariantList
  (ctfe-reflect-variant-list-from-variants-into
    variants
    0
    (ctfe-reflect-variant-list-with-capacity variants.len)))

(define (ctfe-reflect-info-add-alias
  [infos : CtfeReflectInfoList]
  [info : CtfeReflectInfo]
  [alias : String]
  [alias-id : i64]) : CtfeReflectInfoList
  (match info
    [(Struct _ module name canonical-id cleanup fields markers)
      (ctfe-reflect-info-list-add-if-missing-id
        infos
        (Struct alias module name canonical-id cleanup fields markers)
        alias-id)]
    [(Enum _ module name canonical-id cleanup variants markers)
      (ctfe-reflect-info-list-add-if-missing-id
        infos
        (Enum alias module name canonical-id cleanup variants markers)
        alias-id)]))

(define (ctfe-reflect-cleanup-function [module : (& str)] [name-id : i64]) : CtfeReflectCleanup
  (Fn
    (ctfe-symbol-module-key
      (string.copy module)
      (ci.intern-syntax-name-text-or name-id "<structural-name>"))
    name-id))

(define (ctfe-reflect-struct-cleanup
  [module : (& str)]
  [cleanup : ast.AstStructCleanup]) : CtfeReflectCleanup
  (match cleanup
    [(No) No]
    [(Fn name)
      (ctfe-reflect-cleanup-function module (ci.intern-syntax-id-value name))]))

(define (ctfe-reflect-enum-cleanup
  [module : (& str)]
  [cleanup : ast.AstEnumCleanup]) : CtfeReflectCleanup
  (match cleanup
    [(No) No]
    [(Fn name)
      (ctfe-reflect-cleanup-function module (ci.intern-syntax-id-value name))]))

;; Whether a root declaration replaces a prior non-root bare alias at `slot`.
(define (ctfe-reflect-info-root-overwrites-slot?
  [infos : (& CtfeReflectInfoList)]
  [module : (& str)]
  [slot : i64]) : bool
  (and
    (= (string.string-length module) 0)
    (match (& (array-ref infos.slots slot))
      [(or (Struct _ existing-module _ _ _ _ _)
           (Enum _ existing-module _ _ _ _ _))
        (> (string.string-length existing-module) 0)])))

;; Whether `(module, key-id)` should be recorded: either `key-id` is absent or
;; a root declaration is replacing a prior non-root bare alias.
(define (ctfe-reflect-info-should-record-key?
  [infos : (& CtfeReflectInfoList)]
  [module : (& str)]
  [key-id : i64]) : bool
  (match (ctfe_key_map.get (& infos.index) key-id)
    [(LookupMissing) true]
    [(LookupFound slot)
      (ctfe-reflect-info-root-overwrites-slot? infos module slot)]))

(define (ctfe-reflect-info-add-names
  [infos : CtfeReflectInfoList]
  [info : (& CtfeReflectInfo)]
  [key-id : i64]
  [name : String]
  [name-id : i64]
  [module : (& str)]) : CtfeReflectInfoList
  (let
    [with-key : CtfeReflectInfoList
      (match (ctfe_key_map.get (& infos.index) key-id)
        [(LookupFound slot)
          (when
            (ctfe-reflect-info-root-overwrites-slot? (& infos) module slot)
            (set! (array-ref infos.slots slot) (clone-ctfe-reflect-info info)))
          infos]
        [(LookupMissing)
          (ctfe-reflect-info-list-push-id
            infos
            (clone-ctfe-reflect-info info)
            key-id)])]
    (if (= (string.string-length module) 0)
      with-key
      (ctfe-reflect-info-add-alias
        with-key
        (owned_view.compiler-owned-reference-shared-view info)
        name
        name-id))))

(define (ctfe-reflections-add-struct
  [infos : (& CtfeReflectInfoList)]
  [module : (& str)]
  [module-id : i64]
  [name : i64]
  [cleanup : ast.AstStructCleanup]
  [markers : i64]
  [repr : (& repr ast.AstStructRepr)]
  [fields : (& ast.AstFieldDefList)]) : CtfeReflectInfoList
  (let
    [name-str : String (ci.intern-syntax-name-text-or name "<structural-name>")]
    [key : String
      (if (= (string.string-length module) 0)
        (string.copy name-str)
        (str_cat.str-cat (string.copy module) "/" (string.copy name-str)))]
    [key-id : i64
      (if (= (string.string-length module) 0)
        name
        (ctfe-qualified-name-key-id module-id name))]
    [info : CtfeReflectInfo
      (Struct
        key
        (string.copy module)
        (string.copy name-str)
        key-id
        (ctfe-reflect-struct-cleanup (& (string.copy module)) cleanup)
        (ctfe-reflect-field-list-from-fields fields)
        markers)]
    [with-aligns : CtfeReflectInfoList
      (if (and
        (ast.ast-struct-repr-declares-align? repr)
        (ctfe-reflect-info-should-record-key? infos module key-id))
        (ctfe-reflect-info-list-add-aligns
          (owned_view.compiler-owned-reference-shared-view infos)
          key-id
          repr
          fields.len)
        (owned_view.compiler-owned-reference-shared-view infos))]
    (ctfe-reflect-info-add-names
      with-aligns
      (& info)
      key-id
      name-str
      name
      module)))

(define (ctfe-reflections-add-enum
  [infos : CtfeReflectInfoList]
  [module : (& str)]
  [module-id : i64]
  [name : i64]
  [cleanup : ast.AstEnumCleanup]
  [markers : i64]
  [variants : (& ast.AstVariantDefList)]) : CtfeReflectInfoList
  (let
    [name-str : String (ci.intern-syntax-name-text-or name "<structural-name>")]
    [key : String
      (if (= (string.string-length module) 0)
        (string.copy name-str)
        (str_cat.str-cat (string.copy module) "/" (string.copy name-str)))]
    [key-id : i64
      (if (= (string.string-length module) 0)
        name
        (ctfe-qualified-name-key-id module-id name))]
    [info : CtfeReflectInfo
      (Enum
        key
        (string.copy module)
        (string.copy name-str)
        key-id
        (ctfe-reflect-enum-cleanup (& (string.copy module)) cleanup)
        (ctfe-reflect-variant-list-from-variants variants)
        markers)]
    (ctfe-reflect-info-add-names infos (& info) key-id name-str name module)))

(define (ctfe-reflections-from-decls
  [decls : (& ast.AstDeclList)]
  [module : String]
  [module-id : i64]
  [infos : CtfeReflectInfoList]) : CtfeReflectInfoList
  (let
    [count : i64 (ast.ast-decl-list-len decls)]
    [current-module : String module]
    [current-module-id : i64 module-id]
    [current-infos : CtfeReflectInfoList infos]
    (for [index (iterator.range 0 count)]
      (match (ast.ast-decl-list-ref-borrowed decls index)
        [(Module next-module)
          (set!
            current-module
            (ci.intern-syntax-name-text-or next-module "<structural-module>"))
          (set! current-module-id next-module)]
        ;; A materialized import of a known module; an empty alias marks an
        ;; unqualified import, not a dotted alias.
        [(Import _ (Spec (Module) _ (Some target) (Some alias) _))
          (unless
            (= alias cbi.compiler-builtin-id-fix-empty)
            (set!
              current-infos
              (ctfe-reflect-info-list-add-alias
                current-infos
                current-module-id
                alias
                target)))]
        [(or (DefStruct decl-meta name repr cleanup fields)
             (DefStructLifetimes decl-meta name _ repr cleanup fields))
          (set!
            current-infos
            (ctfe-reflections-add-struct
              (& current-infos)
              (& (string.copy current-module))
              current-module-id
              name
              cleanup
              (ast.ast-decl-meta-aggregate-markers decl-meta)
              repr
              fields))]
        [(or (DefEnum decl-meta name cleanup variants)
             (DefEnumLifetimes decl-meta name _ cleanup variants))
          (set!
            current-infos
            (ctfe-reflections-add-enum
              current-infos
              (& (string.copy current-module))
              current-module-id
              name
              cleanup
              (ast.ast-decl-meta-aggregate-markers decl-meta)
              variants))]
        [_ unit]))
    current-infos))

(define (ctfe-metadata-decl-capacity [decls : (& ast.AstDeclList)]) : i64
  (let
    [count : i64 (ast.ast-decl-list-len decls)]
    [capacity : i64 1]
    (for [index (iterator.range 0 count)]
      (match (ast.ast-decl-list-ref-borrowed decls index)
        [(or (DefStruct _ _ _ _ _) (DefStructLifetimes _ _ _ _ _ _)
             (DefEnum _ _ _ _) (DefEnumLifetimes _ _ _ _ _))
          (+= capacity 2)]
        [_ unit]))
    capacity))

(define (ctfe-reflections-from-program [program : (& ast.AstProgram)]) : CtfeReflectInfoList
  (match program
    [(Program decls)
      (let
        [capacity : i64 (ctfe-metadata-decl-capacity decls)]
        (ctfe-build-seen-reset!)
        (ctfe-reflections-from-decls
          decls
          ""
          cbi.compiler-builtin-id-fix-empty
          (ctfe-reflect-info-list-with-capacity
            ;; Splice extension grows this owner-arena vector geometrically;
            ;; reserve only the known program surface here.
            capacity)))]))

;; Result of evaluating a sub-expression: either a value (carrying the remaining
;; fuel) or a diagnostic. Fuel is threaded so each evaluation step decrements a
;; shared budget across all sub-evaluations.
(defenum ResultCtfe
  (:must-use)
  (Ok CompilerCtfeValue i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeUnit
  (:must-use)
  (Ok)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum CtfePatternMatch
  (No)
  (Matched CtfeEnv))

(defenum ResultCtfeQuoteExpr
  (:must-use)
  (Ok i64 ast.AstType i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteExprList
  (:must-use)
  (Ok ast.AstExprList i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteType
  (:must-use)
  (Ok ast.AstType i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteTypeList
  (:must-use)
  (Ok ast.AstTypeList i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteLifetimeList
  (:must-use)
  (Ok ast.AstLifetimeList)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteMaybeType
  (:must-use)
  (Ok ast.AstMaybeType i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuotePattern
  (:must-use)
  (Ok ast.AstPattern i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuotePatternList
  (:must-use)
  (Ok ast.AstPatternList i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuotePatternBuild
  (:must-use)
  (Ok i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteParams
  (:must-use)
  (Ok ast.AstParamList i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteParamsBuild
  (:must-use)
  (Ok i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteLetBindings
  (:must-use)
  (Ok ast.AstLetBindingList i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteLetBindingsBuild
  (:must-use)
  (Ok i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteResourceBindings
  (:must-use)
  (Ok ast.AstResourceBindingList i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeQuoteResourceBindingsBuild
  (:must-use)
  (Ok i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (ctfe-fuel-limit) : i64
  100000)

;; Build a diagnostic anchored at the (possibly spanned) expression.
(define (ctfe-diagnostic-at-span
  [kind : cdiag.CompilerMacroKind]
  [span : (& ast.AstMaybeSourceSpan)]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (let
    ;; An author's String is data, even when it happens to start with a tag.
    ;; Other conversions preserve an already-classified nested failure.
    [text : String
      (if (match kind
        [(ComptimeAuthorError) true]
        [_ (not (cdiag.compiler-diagnostic-typecheck-tagged? (& message)))])
        (cdiag.compiler-diagnostic-macro-tagged kind message)
        message)]
    [diag : cdiag.CompilerDiagnostic
      (match span
        [(Some at) (cdiag.compiler-diagnostic-from-ast-span "" at text)]
        [(No) (cdiag.compiler-diagnostic-at-start "" text)])]
    (cdiag.compiler-diagnostic-with-category
      (& diag)
      (cdiag.compiler-diagnostic-code-category
        (& (cdiag.compiler-diagnostic-code-or-empty (& diag)))))))

(define (ctfe-diagnostic-at-expr-id
  [kind : cdiag.CompilerMacroKind]
  [pools : (& pools ast.AstNodePoolContext)]
  [expr-id : i64]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (let
    [span : ast.AstMaybeSourceSpan
      (if (< (ctfe-expr-span-wrapper-inner pools expr-id) 0)
        (No)
        (ast.ast-node-pool-context-expr-view-span pools expr-id))]
    (ctfe-diagnostic-at-span kind (& span) message)))

(define (ctfe-diagnostic-at-expr
  [kind : cdiag.CompilerMacroKind]
  [expr : (& ast.AstExpr)]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (let
    ;; A wrapper read by value keeps its own span until #6927.
    [span : ast.AstMaybeSourceSpan
      (match expr
        [(Spanned _ span) (Some span)]
        [_ (No)])]
    (ctfe-diagnostic-at-span kind (& span) message)))

(define (ctfe-eval-error-id
  [pools : (& pools ast.AstNodePoolContext)]
  [expr-id : i64]
  [message : String])
  (:cold) : ResultCtfe
  (Err
    (box
      (ctfe-diagnostic-at-expr-id (ComptimeEvaluation) pools expr-id message))))

;; A failure raised at a node without a span of its own (fuel exhausted in a
;; `while` body, a `comptime-error` call) is still at `1:1` with no path when
;; it leaves the innermost spanned node around it: locate it there. The native
;; TLCI route records the same innermost span at its failing host callback.
;; Refs #10871, #7946.
(define (ctfe-diagnostic-fill-span
  [diag : (Box cdiag.CompilerDiagnostic)]
  [span : ast.AstSourceSpan])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (let
    [primary : cdiag.CompilerDiagnosticSpan
      (cdiag.compiler-diagnostic-primary-span (& (__tl-box-place diag)))]
    (if (and
      (string.eq (& primary.path) "")
      (= primary.start-line 1)
      (= primary.start-col 1)
      (= primary.end-line 1)
      (= primary.end-col 1))
      (box
        (cdiag.compiler-diagnostic-with-primary-span
          (& (__tl-box-place diag))
          (cdiag.CompilerDiagnosticSpan
            ""
            (ast.ast-source-span-start-line span)
            (ast.ast-source-span-start-col span)
            (ast.ast-source-span-end-line span)
            (ast.ast-source-span-end-col span))))
      diag)))

(define (ctfe-diagnostic-fill-expr-id-span
  [diag : (Box cdiag.CompilerDiagnostic)]
  [pools : (& pools ast.AstNodePoolContext)]
  [expr-id : i64])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (if (< expr-id 0)
    diag
    (match (ast.ast-node-pool-context-expr-view-span pools expr-id)
      [(Some span) (ctfe-diagnostic-fill-span diag span)]
      [(No) diag])))

(define (ctfe-evaluation-error [expr : (& ast.AstExpr)] [message : String])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (box (ctfe-diagnostic-at-expr (ComptimeEvaluation) expr message)))

;; Human-readable tag for the unsupported-form diagnostic: the shared kind
;; name, with prose for the forms whose diagnostic has always read so.
(define (ctfe-describe-expr [expr : (& ast.AstExpr)]) : String
  (match expr
    [(MacroExpansion _ _ _) "macro expansion"]
    [(Var _) "variable reference"]
    [(Binary _ _ _) "binary operation"]
    [(Unary _ _) "unary operation"]
    [(Call _ _) "function call"]
    [(BracketClause _) "bracket clause"]
    [(TypeLiteral _) "type literal"]
    [(DynArray _) "__tl_make-array"]
    [(ArrayTake _ _ _) "__tl_array-take!"]
    [(Replace _ _) "replace!"]
    [(ForOwnedState _) "scalar for owned-array state"]
    [(ForOwnedStep _) "scalar for owned-array step"]
    [(or (StructSet _ _ _) (BoxSet _ _)) "set!"]
    [(Ann _ _) "type annotation"]
    [(Borrow mutable _ _)
      (if mutable
        "mutable borrow"
        "borrow")]
    [_
      (let
        [kind : String (ast.ast-expr-kind-name expr)]
        (if (string.eq (& kind) "spanned")
          "expression"
          kind))]))

;; Promote a char to its i64 code point so the i64 comparison primitives drive
;; char ordering/equality, matching Rust's code-point comparison.
(define (ctfe-fuel-exhausted [expr : (& ast.AstExpr)]) : ResultCtfe
  (Err
    (box
      (ctfe-diagnostic-at-expr
        (ComptimeFuel)
        expr
        (comptime_diagnostics.compiler-comptime-fuel-diagnostic-message)))))

(define (ctfe-fuel-exhausted-id
  [pools : (& pools ast.AstNodePoolContext)]
  [expr-id : i64]) : ResultCtfe
  (Err
    (box
      (ctfe-diagnostic-at-expr-id
        (ComptimeFuel)
        pools
        expr-id
        (comptime_diagnostics.compiler-comptime-fuel-diagnostic-message)))))

(define (ctfe-eval-error [expr : (& ast.AstExpr)] [message : String])
  (:cold) : ResultCtfe
  (Err (ctfe-evaluation-error expr message)))

(defstruct CtfeIfOperand
  (node i64)
  (ty ast.AstType)
  (pools ast.AstNodePoolContext)
  (fuel i64))

(defenum ResultCtfeIfOperand
  (:must-use)
  (Ok CtfeIfOperand)
  (Err (Box cdiag.CompilerDiagnostic)))

;; --- literals ---------------------------------------------------------------
(define (ctfe-eval-literal
  [lit : (& ast.AstLiteral)]
  [expr : (& ast.AstExpr)]
  [session : cis.InternStructuralSessionHandle]
  [fuel : i64]) : ResultCtfe
  (match lit
    [(Int n text)
      (set! ctfe-int-result-kind ctfe-int-kind-literal)
      (Ok (I64 (ast.ast-int-literal-value-or-payload n text)) fuel)]
    [(Float text)
      (match (cfloat.compiler-float-parse-f64 (string.copy text))
        [(CompilerFloatSomeF64 value)
          (when
            (cfloat.compiler-float-f64-finite? value)
            (return (Ok (F64 value) fuel)))]
        [(CompilerFloatNoF64)
          (unless
            (cfloat.compiler-float-decimal-syntax? (string.copy text))
            (return (ctfe-eval-error expr "comptime: invalid f64 literal")))])
      (ctfe-eval-error
        expr
        (cdiag.compiler-diagnostic-typecheck-tagged
          (TypeMismatch)
          "comptime: non-finite f64 literal is not supported"))]
    [(Bool b) (Ok (Bool b) fuel)]
    [(Char c) (Ok (Char c) fuel)]
    [(String string-id)
      (Ok (ctfe-source-string-value-for-session session string-id) fuel)]
    [(Unit) (Ok (Unit) fuel)]))

;; --- binary operators -------------------------------------------------------
;; Integer values are stored normalized to their static type: sign-extended for
;; signed widths, zero-extended for narrow unsigned widths and as raw bits for
;; u64. The static type travels beside the value: every node that can yield an
;; integer stores its kind in `ctfe-int-result-kind` (i64 for builtin calls and
;; field reads), so a caller reads its operand's kind right after evaluating
;; it. Kinds 1-8 are the integer types. A literal in a context typed other than
;; i32 takes that type (`ctfe-literal-context-type`). Otherwise an unannotated
;; literal is `ctfe-int-kind-literal` (exact; a cast reads it as written) and
;; takes its peer operand's or branch's type; wrapping arithmetic on untyped
;; operands stays untyped (`ctfe-int-kind-untyped`), because wrapping commutes
;; with the later narrowing; and anything left untyped at a binding, a cast or
;; another operator uses the i32 default (SPEC 2.4).
(define ctfe-int-kind-i32 : i64
  5)
(define ctfe-int-kind-i64 : i64
  7)
(define ctfe-int-kind-literal : i64
  9)
(define ctfe-int-kind-untyped : i64
  10)
(define ctfe-int-result-kind : i64
  7)

(define (ctfe-int-type-kind [ty : (& ast.AstType)]) : i64
  (match ty
    [(I8) 1]
    [(U8) 2]
    [(I16) 3]
    [(U16) 4]
    [(I32) 5]
    [(U32) 6]
    [(I64) 7]
    [(U64) 8]
    [_ 0]))

;; A kind's type as a cast source: an untyped result has the i32 default and a
;; bare literal keeps its written value.
(define (ctfe-int-kind-type [kind : i64]) : ast.AstType
  (cond
    [(= kind 1) (I8)]
    [(= kind 2) (U8)]
    [(= kind 3) (I16)]
    [(= kind 4) (U16)]
    [(or (= kind 5) (= kind ctfe-int-kind-untyped)) (I32)]
    [(= kind 6) (U32)]
    [(= kind 8) (U64)]
    [else (I64)]))

(define (ctfe-int-kind-untyped? [kind : i64]) : bool
  (>= kind ctfe-int-kind-literal))

;; The kind and type an unannotated binding gives an integer of KIND.
(define (ctfe-int-binding-kind-of [kind : i64]) : i64
  (if (ctfe-int-kind-untyped? kind)
    ctfe-int-kind-i32
    kind))

(define (ctfe-int-binding-type [kind : i64]) : ast.AstType
  (ctfe-int-kind-type (ctfe-int-binding-kind-of kind)))

;; Sign- or zero-extend N from KIND's width; 64-bit and untyped kinds keep N.
(define (ctfe-int-normalize [n : i64] [kind : i64]) : i64
  (cond
    [(= kind 1) (shr (shl n 56) 56)]
    [(= kind 2) (bit-and n 255)]
    [(= kind 3) (shr (shl n 48) 48)]
    [(= kind 4) (bit-and n 65535)]
    [(= kind 5) (shr (shl n 32) 32)]
    [(= kind 6) (bit-and n 4294967295)]
    [else n]))

;; An integer result of KIND, wrapped modulo 2^N as runtime integer ops do.
(define (ctfe-int-kind-result [n : i64] [kind : i64] [fuel : i64]) : ResultCtfe
  (set! ctfe-int-result-kind kind)
  (Ok (I64 (ctfe-int-normalize n kind)) fuel))

(define (ctfe-int-typed-kind? [kind : i64]) : bool
  (and (> kind 0) (< kind ctfe-int-kind-literal)))

;; The integer kind EXPR's syntax gives its value, read without evaluating it
;; along the positions a context type reaches, as the checker merges branch and
;; operand types (SPEC 2.4): a type (1-8), `ctfe-int-kind-untyped` when only
;; untyped literals type it, or 0 for none. Calls and field reads are i64, as
;; evaluating them records. Bindings inside EXPR extend ENV with their types
;; alone. An `if` or `match` without a context reads its untaken branches or
;; arms this way before evaluating the taken one; those subtrees are disjoint,
;; so the reads stay linear in the evaluated program.
(define (ctfe-int-static-kind [expr : (& ast.AstExpr)] [env : CtfeEnv]) : i64
  (let
    [unspanned : ast.AstExpr
      (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools (& env))) expr)]
    (match (& unspanned)
      [(Comptime inner-box)
        (ctfe-int-static-kind (& (ctfe-ast-get env inner-box)) env)]
      [(Literal lit)
        (match lit
          [(Int _ _) ctfe-int-kind-untyped]
          [_ 0])]
      [(or (Ann _ ty-id) (Cast _ ty-id))
        (ctfe-int-type-kind (& (ctfe-ty-get env ty-id)))]
      [(Var name)
        (match (ctfe-env-lookup-type-id
          (& env)
          (cis.intern-expression-name-fallback-id
            (ctfe-env-structural-session env)
            name))
          [(Some ty) (ctfe-int-type-kind (& ty))]
          [(No) 0])]
      [(Binary op left-box right-box)
        (match op
          [(or (Eq) (Ne) (Lt) (Le) (Gt) (Ge) (And) (Or)) 0]
          [_
            (let
              [kind : i64
                (ctfe-int-static-join
                  (ctfe-int-static-kind (& (ctfe-ast-get env left-box)) env)
                  right-box
                  env)]
              ;; Two untyped operands of these use the i32 default, as
              ;; `ctfe-eval-bin-int` types them.
              (if (and
                (= kind ctfe-int-kind-untyped)
                (match op
                  [(or (Div) (Mod) (Shl) (Shr)) true]
                  [_ false]))
                ctfe-int-kind-i32
                kind))])]
      [(Unary op inner-box)
        (match op
          [(Not) 0]
          [_ (ctfe-int-static-kind (& (ctfe-ast-get env inner-box)) env)])]
      [(If _ then-box else-box)
        (ctfe-int-static-join
          (ctfe-int-static-kind (& (ctfe-ast-get env then-box)) env)
          else-box
          env)]
      [(Let let-box)
        (match let-box
          [(Let bindings body-box)
            (ctfe-int-static-let-kind bindings 0 body-box env)])]
      [(or (Begin exprs) (Unsafe exprs))
        (if (= exprs.len 0)
          0
          (ctfe-int-static-kind
            (&
              (ctfe-ast-get env (ast.ast-expr-list-get exprs (- exprs.len 1) 0)))
            env))]
      [(Match match-box)
        (match match-box
          [(Match scrutinee-box arms)
            (ctfe-int-static-arms-kind
              arms
              -1
              (&
                (ctfe-int-static-binding-type
                  (ctfe-int-static-kind
                    (& (ctfe-ast-get env scrutinee-box))
                    env)))
              env)])]
      [(or (Call _ _) (ArrayRef _ _) (StructGet _ _) (BoxGet _) (BoxTake _))
        ctfe-int-kind-i64]
      [_ 0])))

;; The kind of an operator or `if` whose first operand has KIND: the first
;; type wins, and OTHER-BOX is read only when KIND states none.
(define (ctfe-int-static-join [kind : i64] [other-box : i64] [env : CtfeEnv]) : i64
  (if (ctfe-int-typed-kind? kind)
    kind
    (let
      [other : i64 (ctfe-int-static-kind (& (ctfe-ast-get env other-box)) env)]
      (cond
        [(ctfe-int-typed-kind? other) other]
        [(or (ctfe-int-kind-untyped? kind) (ctfe-int-kind-untyped? other))
          ctfe-int-kind-untyped]
        [else 0]))))

;; The type a binding of a value of static KIND has: the i32 default for an
;; untyped integer, none (unit) when KIND is not an integer.
(define (ctfe-int-static-binding-type [kind : i64]) : ast.AstType
  (if (= kind 0)
    (Unit)
    (ctfe-int-binding-type kind)))

(define (ctfe-int-static-let-kind
  [bindings : (& bindings ast.AstLetBindingList)]
  [index : i64]
  [body-box : i64]
  [env : CtfeEnv]) : i64
  (if (>= index (ast.ast-let-binding-list-len bindings))
    (ctfe-int-static-kind (& (ctfe-ast-get env body-box)) env)
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty value-box)
        (ctfe-int-static-let-kind
          bindings
          (+ index 1)
          body-box
          (ctfe-env-extend-typed-id
            env
            name
            (Unit)
            (match (& maybe-ty)
              [(Some _) (ctfe-binding-type (& maybe-ty) (Unit) (& env))]
              [(No)
                (ctfe-int-static-binding-type
                  (ctfe-int-static-kind (& (ctfe-ast-get env value-box)) env))])))])))

;; The first integer type an arm other than SKIP states, else whether one is an
;; untyped integer. Pattern binders have SCRUTINEE-TY or, nested, no type.
(define (ctfe-int-static-arms-kind
  [arms : (& arms ast.AstMatchArmList)]
  [skip : i64]
  [scrutinee-ty : (& ast.AstType)]
  [env : CtfeEnv]) : i64
  (let
    [kind : i64 0]
    (for [index (iterator.range 0 arms.len)]
      (unless
        (= index skip)
        (match (ast.ast-match-arm-list-get
          arms
          index
          (ast.ast-match-arm-fallback))
          [(Arm pattern body-box)
            (let
              [arm-kind : i64
                (ctfe-int-static-kind
                  (& (ctfe-ast-get env body-box))
                  (ctfe-int-static-pattern-env pattern scrutinee-ty env))]
              (cond
                [(ctfe-int-typed-kind? arm-kind) (return arm-kind)]
                [(ctfe-int-kind-untyped? arm-kind)
                  (set! kind ctfe-int-kind-untyped)]
                [else unit]))])))
    kind))

(define (ctfe-int-static-pattern-env
  [pattern : ast.AstPattern]
  [scrutinee-ty : (& ast.AstType)]
  [env : CtfeEnv]) : CtfeEnv
  (match pattern
    [(Binding name)
      (ctfe-env-extend-typed-id
        env
        name
        (Unit)
        (ast.clone-ast-type scrutinee-ty))]
    [(Var name maybe-ty)
      (ctfe-env-extend-typed-id
        env
        name
        (Unit)
        (ctfe-binding-type
          (& maybe-ty)
          (ast.clone-ast-type scrutinee-ty)
          (& env)))]
    [(Or alternatives-box)
      (ctfe-int-static-pattern-list-env
        (& (deref alternatives-box))
        scrutinee-ty
        env)]
    [(or (Tuple items-box) (Variant _ items-box) (Array items-box)
         (Slice items-box _) (Fields items-box) (Field _ items-box))
      (ctfe-int-static-pattern-list-env
        (& (deref items-box))
        (& (ast.AstType.Unit))
        env)]
    [_ env]))

(define (ctfe-int-static-pattern-list-env
  [patterns : (& patterns ast.AstPatternList)]
  [ty : (& ast.AstType)]
  [env : CtfeEnv]) : CtfeEnv
  (let
    [extended : CtfeEnv env]
    (for [index (iterator.range 0 patterns.len)]
      (set!
        extended
        (ctfe-int-static-pattern-env
          (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
          ty
          extended)))
    extended))

;; Whether a context type reaches into EXPR: only these forms can leave an
;; integer untyped. Others have their own type, so their siblings are not read.
(define (ctfe-int-context-reaches? [expr : (& ast.AstExpr)] [env : CtfeEnv]) : bool
  (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools (& env))) expr)
    [(Comptime inner-box)
      (ctfe-int-context-reaches? (& (ctfe-ast-get env inner-box)) env)]
    [(Literal lit)
      (match lit
        [(Int _ _) true]
        [_ false])]
    [(or (Binary _ _ _) (Unary _ _) (If _ _ _) (Let _) (Begin _) (Unsafe _)
         (Match _))
      true]
    [_ false]))

;; Evaluate EXPR, a branch or arm without a context, at the integer type its
;; siblings state (KIND-OF reads it, only when a context reaches EXPR): its
;; operators take the type and an untyped result adopts it, as the checker
;; types the branch.
(define (ctfe-eval-at-int-kind
  [expr-id : i64]
  [env : CtfeEnv]
  [fuel : i64]
  [kind : i64]) : ResultCtfe
  (if (ctfe-int-typed-kind? kind)
    (match (ctfe-eval-id-expected
      expr-id
      (& env)
      fuel
      (& (ast.AstMaybeType.Some (ctfe-int-kind-type kind))))
      [(Ok value next-fuel)
        (match (& value)
          [(I64 n)
            (if (ctfe-int-kind-untyped? ctfe-int-result-kind)
              (ctfe-int-kind-result n kind next-fuel)
              (Ok value next-fuel))]
          [_ (Ok value next-fuel)])]
      [(Err diag) (Err diag)])
    (ctfe-eval-id-expected expr-id (& env) fuel (& (ast.AstMaybeType.No)))))

(define (ctfe-int-binding-kind [ty : (& ast.AstType)]) : i64
  (let
    [kind : i64 (ctfe-int-type-kind ty)]
    (if (= kind 0)
      ctfe-int-kind-i64
      kind)))

(define (ctfe-int-var-kind [env : CtfeEnv] [name-id : i64]) : i64
  (match (ctfe-env-lookup-type-id (& env) name-id)
    [(Some ty) (ctfe-int-binding-kind (& ty))]
    [(No) ctfe-int-kind-i64]))

(define (ctfe-int-kind-reset [result : ResultCtfe]) : ResultCtfe
  (set! ctfe-int-result-kind ctfe-int-kind-i64)
  result)

(define (ctfe-int-kind-bits [kind : i64]) : i64
  (cond [(<= kind 2) 8] [(<= kind 4) 16] [(<= kind 6) 32] [else 64]))

(define (ctfe-int-kind-unsigned? [kind : i64]) : bool
  (and (<= kind 8) (= (% kind 2) 0)))

;; An integer value flowing into a declared integer type (`ann`, a typed
;; binding) takes that type's representation.
(define (ctfe-int-value-for-type
  [value : CompilerCtfeValue]
  [ty : (& ast.AstType)]) : CompilerCtfeValue
  (match value
    [(I64 n) (I64 (ctfe-int-normalize n (ctfe-int-type-kind ty)))]
    [_ value]))

;; Resolve an integer operator's kind: an untyped operand takes the context's
;; type (EXPECTED-KIND, 0 for none), else the other operand's type (a shifted
;; literal its count's); two untyped operands stay untyped through wrapping
;; arithmetic but use the i32 default for any other operator (SPEC 2.4).
(define (ctfe-eval-bin-int
  [op : ast.AstBinOp]
  [a : i64]
  [a-kind : i64]
  [b : i64]
  [b-kind : i64]
  [expected-kind : i64]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (let
    [kind : i64
      (cond
        [(not (ctfe-int-kind-untyped? a-kind)) a-kind]
        [(!= expected-kind 0) expected-kind]
        [(not (ctfe-int-kind-untyped? b-kind)) b-kind]
        [else
          (match op
            [(or (Add) (Sub) (Mul) (BitAnd) (BitOr) (BitXor))
              ctfe-int-kind-untyped]
            [_ ctfe-int-kind-i32])])]
    (set! ctfe-int-result-kind kind)
    (ctfe-eval-bin-int-typed
      op
      (ctfe-int-normalize a kind)
      (match op
        [(or (Shl) (Shr)) b]
        [_ (ctfe-int-normalize b kind)])
      kind
      expr
      fuel)))

;; Integer arithmetic, bitwise, shift and comparison operators with the runtime
;; semantics of KIND (SPEC 5.4): wrapping `+ - * shl`, unsigned u64 `/ % shr` and
;; ordering, and a located diagnostic wherever runtime traps.
(define (ctfe-eval-bin-int-typed
  [op : ast.AstBinOp]
  [a : i64]
  [b : i64]
  [kind : i64]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (let
    [u64? : bool (= kind 8)]
    [bits : i64 (ctfe-int-kind-bits kind)]
    [overflow? : bool
      (and
        (not (ctfe-int-kind-unsigned? kind))
        (= a (shl -1 (- bits 1)))
        (= b -1))]
    [shift-out-of-range? : bool (or (< b 0) (>= b bits))]
    ;; Flipping the sign bit orders u64 values as signed i64 values.
    [ordered-a : i64
      (if u64?
        (bit-xor a (shl -1 63))
        a)]
    [ordered-b : i64
      (if u64?
        (bit-xor b (shl -1 63))
        b)]
    (match op
      [(Add) (ctfe-int-kind-result (+ a b) kind fuel)]
      [(Sub) (ctfe-int-kind-result (- a b) kind fuel)]
      [(Mul) (ctfe-int-kind-result (* a b) kind fuel)]
      [(Div)
        (cond
          [(= b 0) (ctfe-eval-error expr "division by zero in comptime")]
          [overflow?
            (ctfe-eval-error
              expr
              "signed division overflow in comptime (minimum value divided by -1)")]
          [u64? (Ok (I64 (cast (/ (cast a : u64) (cast b : u64)) : i64)) fuel)]
          [else (Ok (I64 (/ a b)) fuel)])]
      [(Mod)
        (cond
          [(= b 0) (ctfe-eval-error expr "modulo by zero in comptime")]
          [overflow?
            (ctfe-eval-error
              expr
              "signed remainder overflow in comptime (minimum value modulo -1)")]
          [u64? (Ok (I64 (cast (% (cast a : u64) (cast b : u64)) : i64)) fuel)]
          [else (Ok (I64 (% a b)) fuel)])]
      [(Eq) (Ok (Bool (= a b)) fuel)]
      [(Ne) (Ok (Bool (!= a b)) fuel)]
      [(Lt) (Ok (Bool (< ordered-a ordered-b)) fuel)]
      [(Le) (Ok (Bool (<= ordered-a ordered-b)) fuel)]
      [(Gt) (Ok (Bool (> ordered-a ordered-b)) fuel)]
      [(Ge) (Ok (Bool (>= ordered-a ordered-b)) fuel)]
      [(BitAnd) (ctfe-int-kind-result (bit-and a b) kind fuel)]
      [(BitOr) (ctfe-int-kind-result (bit-or a b) kind fuel)]
      [(BitXor) (ctfe-int-kind-result (bit-xor a b) kind fuel)]
      [(Shl)
        (if shift-out-of-range?
          (ctfe-eval-error expr "shift count out of range in comptime")
          (ctfe-int-kind-result (shl a b) kind fuel))]
      [(Shr)
        (cond
          [shift-out-of-range?
            (ctfe-eval-error expr "shift count out of range in comptime")]
          [u64? (Ok (I64 (cast (shr (cast a : u64) b) : i64)) fuel)]
          [else (Ok (I64 (shr a b)) fuel)])]
      [(And) (ctfe-eval-error expr "'and' in comptime requires bool operands")]
      [(Or) (ctfe-eval-error expr "'or' in comptime requires bool operands")])))

;; Finite f64 arithmetic and comparisons. Non-finite results are rejected until
;; TypeLisp specifies NaN payload and infinity serialization across backends.
(define (ctfe-float-result
  [value : f64]
  [single? : bool]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (let
    [rounded : f64
      (if single?
        (cfloat.compiler-float-round-f32-as-f64 value)
        value)]
    (if (cfloat.compiler-float-f64-finite? rounded)
      (Ok
        (if single?
          (F32 rounded)
          (F64 rounded))
        fuel)
      (ctfe-eval-error
        expr
        (cdiag.compiler-diagnostic-typecheck-tagged
          (TypeMismatch)
          (if single?
            "comptime: non-finite f32 result is not supported"
            "comptime: non-finite f64 result is not supported"))))))

;; The type a context gives its literals when it differs from their default
;; type (i32, f64). Contexts of a default type carry no expected type, so
;; evaluating them pays nothing.
(define (ctfe-literal-context-type [ty : (& ast.AstType)]) : ast.AstMaybeType
  (match ty
    [(F32) (ast.AstMaybeType.Some (F32))]
    [(or (I8) (U8) (I16) (U16) (U32) (I64) (U64))
      (ast.AstMaybeType.Some (ast.clone-ast-type ty))]
    [(Region _ inner) (ctfe-literal-context-type (& (ast.ty-node-get inner)))]
    [_ (ast.AstMaybeType.No)]))

;; A float value entering an f32-typed position (annotation, typed binding,
;; assignment, contextually typed literal) is binary32-rounded there, as the
;; checker types it f32.
(define (ctfe-coerce-to-type
  [value : CompilerCtfeValue]
  [ty : (& ast.AstType)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match ty
    [(F32)
      (match (& value)
        [(or (F64 n) (F32 n)) (ctfe-float-result n true expr fuel)]
        [_ (Ok value fuel)])]
    [_
      (match (& value)
        [(I64 n)
          (let
            [kind : i64 (ctfe-int-type-kind ty)]
            (if (= kind 0)
              (Ok value fuel)
              (ctfe-int-kind-result n kind fuel)))]
        [_ (Ok value fuel)])]))

(define (ctfe-eval-bin-float
  [op : ast.AstBinOp]
  [single? : bool]
  [a : f64]
  [b : f64]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match op
    [(Add) (ctfe-float-result (+ a b) single? expr fuel)]
    [(Sub) (ctfe-float-result (- a b) single? expr fuel)]
    [(Mul) (ctfe-float-result (* a b) single? expr fuel)]
    [(Div)
      (if (= b 0.0)
        (ctfe-eval-error expr "float division by zero in comptime")
        (ctfe-float-result (/ a b) single? expr fuel))]
    [(Eq) (Ok (Bool (= a b)) fuel)]
    [(Ne) (Ok (Bool (!= a b)) fuel)]
    [(Lt) (Ok (Bool (< a b)) fuel)]
    [(Le) (Ok (Bool (<= a b)) fuel)]
    [(Gt) (Ok (Bool (> a b)) fuel)]
    [(Ge) (Ok (Bool (>= a b)) fuel)]
    [_
      (ctfe-eval-error
        expr
        (if single?
          "this operation is not supported on f32 in compile-time evaluation"
          "this operation is not supported on f64 in compile-time evaluation"))]))

;; bool comparisons and boolean connectives.
(define (ctfe-eval-bin-bool
  [op : ast.AstBinOp]
  [a : bool]
  [b : bool]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match op
    [(Eq) (Ok (Bool (or (and a b) (and (not a) (not b)))) fuel)]
    [(Ne) (Ok (Bool (not (or (and a b) (and (not a) (not b))))) fuel)]
    [(And) (Ok (Bool (and a b)) fuel)]
    [(Or) (Ok (Bool (or a b)) fuel)]
    [_
      (ctfe-eval-error
        expr
        "this operation is not supported on bool in compile-time evaluation")]))

;; char comparisons via code-point ordering.
(define (ctfe-eval-bin-char
  [op : ast.AstBinOp]
  [a : char]
  [b : char]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (let
    [ca : i64 (cast a : i64)]
    [cb : i64 (cast b : i64)]
    (match op
      [(Eq) (Ok (Bool (= ca cb)) fuel)]
      [(Ne) (Ok (Bool (!= ca cb)) fuel)]
      [(Lt) (Ok (Bool (< ca cb)) fuel)]
      [(Le) (Ok (Bool (<= ca cb)) fuel)]
      [(Gt) (Ok (Bool (> ca cb)) fuel)]
      [(Ge) (Ok (Bool (>= ca cb)) fuel)]
      [_
        (ctfe-eval-error
          expr
          "this operation is not supported on char in compile-time evaluation")])))

;; string comparisons (only `==`/`!=`).
(define (ctfe-eval-bin-string
  [op : ast.AstBinOp]
  [a : (& str)]
  [b : (& str)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match op
    [(Eq) (Ok (Bool (string.eq a b)) fuel)]
    [(Ne) (Ok (Bool (not (string.eq a b))) fuel)]
    [_
      (ctfe-eval-error
        expr
        "this operation is not supported on String in compile-time evaluation")]))

;; unit comparisons (only `==`/`!=`).
(define (ctfe-eval-bin-unit
  [op : ast.AstBinOp]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match op
    [(Eq) (Ok (Bool true) fuel)]
    [(Ne) (Ok (Bool false) fuel)]
    [_
      (ctfe-eval-error
        expr
        "this operation is not supported on unit in compile-time evaluation")]))

(define (ctfe-eval-bin-type-info
  [op : ast.AstBinOp]
  [a : (& ast.AstType)]
  [b : (& ast.AstType)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match op
    [(Eq) (Ok (Bool (ctfe-type-eq-in-env env a b)) fuel)]
    [(Ne) (Ok (Bool (not (ctfe-type-eq-in-env env a b))) fuel)]
    [_
      (ctfe-eval-error
        expr
        "this operation is not supported on TypeInfo in compile-time evaluation")]))

(define (ctfe-eval-bin-comptime-metadata
  [label : String]
  [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error
    expr
    (str_cat.str-cat
      "this operation is not supported on "
      label
      " in compile-time evaluation")))

;; Dispatch a binary op over two already-evaluated operands.
(define (ctfe-binop-type-mismatch [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error
    expr
    "binary operation in comptime requires matching operand types"))

(define (ctfe-binop-eq-result [op : ast.AstBinOp] [equal? : bool] [fuel : i64]) : ResultCtfe
  (Ok
    (Bool
      (match op
        [(Eq) equal?]
        [_ (not equal?)]))
    fuel))

(define (ctfe-apply-binop
  [op : ast.AstBinOp]
  [lv : CompilerCtfeValue]
  [rv : (& CompilerCtfeValue)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (ctfe-apply-binop-kinds
    op
    lv
    ctfe-int-kind-i64
    rv
    ctfe-int-kind-i64
    0
    expr
    env
    fuel))

(define (ctfe-apply-binop-kinds
  [op : ast.AstBinOp]
  [lv : CompilerCtfeValue]
  [left-kind : i64]
  [rv : (& CompilerCtfeValue)]
  [right-kind : i64]
  [expected-kind : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (& lv)
    [(I64 a)
      (match rv
        [(I64 b)
          (ctfe-eval-bin-int
            op
            a
            left-kind
            b
            right-kind
            expected-kind
            expr
            fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(F64 a)
      (match rv
        [(F64 b) (ctfe-eval-bin-float op false a b expr fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(F32 a)
      (match rv
        [(F32 b) (ctfe-eval-bin-float op true a b expr fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(Bool a)
      (match rv
        [(Bool b) (ctfe-eval-bin-bool op a b expr fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(Char a)
      (match rv
        [(Char b) (ctfe-eval-bin-char op a b expr fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(or (String a _) (Name a _))
      (match rv
        [(or (String b _) (Name b _)) (ctfe-eval-bin-string op a b expr fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(Unit)
      (match rv
        [(Unit) (ctfe-eval-bin-unit op expr fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(Type a)
      (match rv
        [(Type b)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result op (ctfe-type-eq-in-env env a b) fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on type in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(Expr a a-ty)
      (match rv
        [(Expr b b-ty)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result
                op
                (and
                  (ctfe-expr-eq-in-env
                    env
                    (& (ctfe-ast-get env a))
                    (& (ctfe-ast-get env b)))
                  (ctfe-type-eq-in-env env a-ty b-ty))
                fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on expr in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(CapturedExpr _ _ _) (ctfe-eval-bin-comptime-metadata "Expr" expr)]
    [(ExprList a)
      (match rv
        [(ExprList b)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result op (ctfe-expr-list-eq-in-env env a b) fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on expr-list in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(CapturedExprList _ _) (ctfe-eval-bin-comptime-metadata "ExprList" expr)]
    [(ExprClause a)
      (match rv
        [(ExprClause b)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result
                op
                (ctfe-expr-clause-eq-in-env env a b)
                fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on expr-clause in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(CapturedExprClause _ _)
      (ctfe-eval-bin-comptime-metadata "ExprClause" expr)]
    [(ExprClauseList a)
      (match rv
        [(ExprClauseList b)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result
                op
                (ctfe-expr-clause-list-eq-in-env env a b)
                fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on expr-clause-list in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(CapturedExprClauseList _ _)
      (ctfe-eval-bin-comptime-metadata "ExprClauseList" expr)]
    [(ExprBindingClause a)
      (match rv
        [(ExprBindingClause b)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result
                op
                (ctfe-expr-binding-clause-eq-in-env env a b)
                fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on expr-binding-clause in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(ExprBindingClauseList a)
      (match rv
        [(ExprBindingClauseList b)
          (match op
            [(or (Eq) (Ne))
              (ctfe-binop-eq-result
                op
                (ctfe-expr-binding-clause-list-eq-in-env env a b)
                fuel)]
            [_
              (ctfe-eval-error
                expr
                "this operation is not supported on expr-binding-clause-list in compile-time evaluation")])]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(Pattern _) (ctfe-eval-bin-comptime-metadata "Pattern" expr)]
    [(PatternList _) (ctfe-eval-bin-comptime-metadata "PatternList" expr)]
    [(MatchArm _) (ctfe-eval-bin-comptime-metadata "MatchArm" expr)]
    [(MatchArmList _) (ctfe-eval-bin-comptime-metadata "MatchArmList" expr)]
    [(LetBinding _) (ctfe-eval-bin-comptime-metadata "LetBinding" expr)]
    [(LetBindingList _) (ctfe-eval-bin-comptime-metadata "LetBindingList" expr)]
    [(TypeInfo a)
      (match rv
        [(TypeInfo b) (ctfe-eval-bin-type-info op a b expr env fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(TypeInfoBox a)
      (match rv
        [(TypeInfoBox b) (ctfe-eval-bin-type-info op a b expr env fuel)]
        [_ (ctfe-binop-type-mismatch expr)])]
    [(TypeInfoList _) (ctfe-eval-bin-comptime-metadata "TypeInfoList" expr)]
    [(TypeField _ _) (ctfe-eval-bin-comptime-metadata "TypeField" expr)]
    [(TypeFieldList _) (ctfe-eval-bin-comptime-metadata "TypeFieldList" expr)]
    [(TypeVariantPayload _)
      (ctfe-eval-bin-comptime-metadata "TypeVariantPayload" expr)]
    [(TypeVariantPayloadList _)
      (ctfe-eval-bin-comptime-metadata "TypeVariantPayloadList" expr)]
    [(TypeVariant _ _) (ctfe-eval-bin-comptime-metadata "TypeVariant" expr)]
    [(TypeVariantList _)
      (ctfe-eval-bin-comptime-metadata "TypeVariantList" expr)]))

;; --- unary operators --------------------------------------------------------
;; Negation and bitwise not wrap, so an untyped operand stays untyped.
(define (ctfe-int-unary-kind [kind : i64]) : i64
  (if (ctfe-int-kind-untyped? kind)
    ctfe-int-kind-untyped
    kind))

(define (ctfe-apply-unop
  [op : ast.AstUnOp]
  [v : (& CompilerCtfeValue)]
  [kind : i64]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match op
    [(Neg)
      (match v
        [(I64 n) (ctfe-int-kind-result (- 0 n) (ctfe-int-unary-kind kind) fuel)]
        [(F64 n)
          (ctfe-float-result
            (cfloat.compiler-float-f64-from-bits
              (bit-xor
                (cfloat.compiler-float-f64-bits n)
                (shl (cast 1 : u64) 63)))
            false
            expr
            fuel)]
        [(F32 n)
          (ctfe-float-result
            (cast
              (cfloat.compiler-float-f32-from-bits
                (bit-xor
                  (cfloat.compiler-float-f32-bits-from-f64 n)
                  (cast 0x80000000 : u32)))
              : f64)
            true
            expr
            fuel)]
        [_
          (ctfe-eval-error expr "negation in comptime requires a numeric type")])]
    [(Not)
      (match v
        [(Bool b) (Ok (Bool (not b)) fuel)]
        [_ (ctfe-eval-error expr "'not' in comptime requires bool")])]
    [(BitNot)
      (match v
        [(I64 n)
          (ctfe-int-kind-result (bit-not n) (ctfe-int-unary-kind kind) fuel)]
        [_ (ctfe-eval-error expr "bitwise not in comptime requires i64")])]))

(define (ctfe-value-default-cast-type
  [pools : ast.AstNodePoolContext]
  [value : (& value CompilerCtfeValue)]) : ast.AstType
  (match value
    [(I64 _) (I64)]
    [(F64 _) (F64)]
    [(F32 _) (F32)]
    [(Char _) (Char)]
    [(Pattern _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-Pattern)]
    [(PatternList _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-PatternList)]
    [(MatchArm _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-MatchArm)]
    [(MatchArmList _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-MatchArmList)]
    [(TypeInfo _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeInfo)]
    [(TypeInfoBox _)
      (ast.ast-ty-box-with-pools
        pools
        (& (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeInfo)))]
    [(TypeInfoList _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeInfoList)]
    [(TypeField _ _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeField)]
    [(TypeFieldList _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeFieldList)]
    [(TypeVariantPayload _)
      (ctfe-stdlib-comptime-type-id
        cbi.compiler-builtin-id-fix-TypeVariantPayload)]
    [(TypeVariantPayloadList _)
      (ctfe-stdlib-comptime-type-id
        cbi.compiler-builtin-id-fix-TypeVariantPayloadList)]
    [(TypeVariant _ _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeVariant)]
    [(TypeVariantList _)
      (ctfe-stdlib-comptime-type-id cbi.compiler-builtin-id-fix-TypeVariantList)]
    [_ (Unit)]))

(define (ctfe-cast-source-type
  [inner : (& ast.AstExpr)]
  [value : (& CompilerCtfeValue)]
  [env : CtfeEnv]) : ast.AstType
  (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools (& env))) inner)
    [(or (Ann _ ty-id) (Cast _ ty-id)) (ctfe-ty-get env ty-id)]
    [(Var name)
      (match (ctfe-env-lookup-type-id env name)
        [(Some ty) ty]
        [(No) (ctfe-value-default-cast-type (ctfe-env-pools env) value)])]
    [_ (ctfe-value-default-cast-type (ctfe-env-pools env) value)]))

(define (ctfe-binding-type
  [maybe-ty : (& ast.AstMaybeType)]
  [fallback : ast.AstType]
  [env : (& env CtfeEnv)]) : ast.AstType
  (let
    [reflections : CtfeReflectInfoList (ctfe-env-reflections env)]
    (match maybe-ty
      [(Some ty)
        (ctfe-reflect-resolve-type (ctfe-env-pools env) reflections ty)]
      [(No) fallback])))

;; The cast's static source type decides the float width; an f32 source is
;; binary32 before it is converted.
(define (ctfe-float-cast-source-single?
  [value : (& CompilerCtfeValue)]
  [from-ty : (& ast.AstType)]) : bool
  (match from-ty
    [(F32) true]
    [(F64) false]
    [_
      (match value
        [(F32 _) true]
        [_ false])]))

(define (ctfe-float-cast-source
  [n : f64]
  [value : (& CompilerCtfeValue)]
  [from-ty : (& ast.AstType)]) : f64
  (if (ctfe-float-cast-source-single? value from-ty)
    (cfloat.compiler-float-round-f32-as-f64 n)
    n))

;; Float -> integer conversion truncates toward zero before the target range
;; applies, so -2147483648.5 -> i32 is in range as it is at runtime. Values of
;; magnitude 2^52 and above are already integral.
(define (ctfe-float-trunc [value : f64]) : f64
  (if (and (< value 4503599627370496.0) (> value -4503599627370496.0))
    (cast (cast value : i64) : f64)
    value))

(define (ctfe-finite-cast-input
  [value : (& CompilerCtfeValue)]
  [from-ty : (& ast.AstType)]
  [to-ty : (& ast.AstType)]) : cfloat.CompilerFiniteCastInput
  (match value
    [(I64 n) (CompilerFiniteCastInputI64 n)]
    [(or (F64 n) (F32 n))
      (let
        [source : f64 (ctfe-float-cast-source n value from-ty)]
        [operand : f64
          (match to-ty
            [(or (F64) (F32)) source]
            [_ (ctfe-float-trunc source)])]
        (if (ctfe-float-cast-source-single? value from-ty)
          (CompilerFiniteCastInputF32 operand)
          (CompilerFiniteCastInputF64 operand)))]
    [(Char c) (CompilerFiniteCastInputChar c)]
    [_ (CompilerFiniteCastNoInput)]))

(define (ctfe-finite-cast-result
  [result : cfloat.CompilerFiniteCastResult]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match result
    [(CompilerFiniteCastResultI64 n) (Ok (I64 n) fuel)]
    [(CompilerFiniteCastResultChar c) (Ok (Char c) fuel)]
    [(CompilerFiniteCastResultF64 n) (ctfe-float-result n false expr fuel)]
    [(CompilerFiniteCastResultF32 n) (ctfe-float-result n true expr fuel)]
    [(CompilerFiniteCastNoResult)
      (ctfe-eval-error expr "comptime: unsupported cast")]))

(define (ctfe-apply-cast
  [value : (& CompilerCtfeValue)]
  [from-ty : (& ast.AstType)]
  [ty : (& ast.AstType)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match ty
    [(F64)
      (match value
        [(or (F64 n) (F32 n))
          (return
            (ctfe-float-result
              (ctfe-float-cast-source n value from-ty)
              false
              expr
              fuel))]
        [_ unit])]
    [(F32)
      (match value
        [(or (F64 n) (F32 n)) (return (ctfe-float-result n true expr fuel))]
        [_ unit])]
    [_ unit])
  (ctfe-finite-cast-result
    (cfloat.compiler-finite-cast-fold
      (ctfe-finite-cast-input value from-ty ty)
      (ast.clone-ast-type from-ty)
      (ast.clone-ast-type ty))
    expr
    fuel))

(define (ctfe-eval-cast
  [inner-id : i64]
  [ty : (& ast.AstType)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (compiler-ctfe-eval-id inner-id (& env) fuel)
    [(Ok value next-fuel)
      (let
        [from-ty : ast.AstType
          (match (& value)
            [(I64 _) (ctfe-int-kind-type ctfe-int-result-kind)]
            [_
              (ctfe-cast-source-type
                (& (ctfe-ast-get (& env) inner-id))
                (& (ctfe-value-owned-copy (& value)))
                env)])]
        [to-kind : i64 (ctfe-int-type-kind ty)]
        (set!
          ctfe-int-result-kind
          (if (= to-kind 0)
            ctfe-int-kind-i64
            to-kind))
        (ctfe-apply-cast (& value) (& from-ty) ty expr next-fuel))]
    [(Err diag) (Err diag)]))

(defenum ResultCtfeNameLookup
  (:must-use)
  (Ok i64)
  (Err String))

(defenum ResultCtfeTypeLookup
  (:must-use)
  (Ok ast.AstType)
  (Err String))

(defenum ResultCtfeTypeListLookup
  (:must-use)
  (Ok ast.AstTypeList)
  (Err String))

(defenum ResultCtfeTypeArg
  (:must-use)
  (Ok ast.AstType i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defstruct CtfeI64Arg
  (value i64)
  (fuel i64))

(import (result.result CtfeI64Arg (Box cdiag.CompilerDiagnostic)) as result_ctfe_i64_arg)

(defenum ResultCtfeStringArg
  (:must-use)
  (Ok String i64 i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCtfeNameArg
  (:must-use)
  (Ok i64 i64)
  (Err (Box cdiag.CompilerDiagnostic)))

;; --- comptime builders shared with the native host ---------------------------
;; Interpreted CTFE evaluates a builtin's arguments; a native transformer hands
;; the same values to its host callback (compiler_embedded_stdlib_tlci). Both
;; read and build through the functions below, so the two routes share one
;; implementation and differ only in how arguments arrive and results leave.
(defenum CtfeMaybeNamed
  (Some String i64)
  (None))

(defenum CtfeMaybeNameId
  (Some i64)
  (None))

;; A builder's result, or the authored diagnostic both routes report.
(defenum CtfeBuilt
  (:must-use)
  (Ok CompilerCtfeValue)
  (Err String))

(define (ctfe-built-result
  [built : CtfeBuilt]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match built
    [(Ok value) (Ok value fuel)]
    [(Err message) (ctfe-eval-error expr message)]))

;; Public String arguments also accept inspected Name values, which is how
;; reflected names flow through ordinary string helpers.
;; Reflected root names and computed references carry extra identity for
;; expression lookup. Their spelling operations use the original name id,
;; which preserves generated-name components during string concatenation.
(define (ctfe-public-name-id [name-id : i64]) : i64
  (if (>= name-id (ci.intern-structural-key-base))
    (let
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-capture-active-handle))]
      (match (cis.intern-expression-name-record session name-id)
        [(Some record)
          (if (= record.origin-id 0)
            record.source-name-id
            name-id)]
        [(No)
          (match (cis.intern-structural-session-macro-global-record-for-raw
            session
            name-id)
            [(Some record)
              (match record.role
                [(or (Reflected) (ReflectedDeclaration)) record.source-name-id]
                [_ name-id])]
            [(No) name-id])]))
    name-id))

(define (ctfe-value-named [value : CompilerCtfeValue]) : CtfeMaybeNamed
  (match value
    [(String text string-id) (Some text string-id)]
    [(Name text name-id) (Some text (ctfe-public-name-id name-id))]
    [_ (None)]))

;; Materializing a Name as text uses its spelling, even when the Name carries
;; a hygiene key. The text also covers identities with no source-name record.
(define (ctfe-name-text-id
  [session : cis.InternStructuralSessionHandle]
  [text : (& str)]
  [name-id : i64]) : i64
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        session
        name-id
        -1)]
    (if (ci.intern-renderable-id? source-id)
      source-id
      (ctfe-materialize-generated-name-id (string.copy text)))))

(define (ctfe-value-string-literal-id
  [session : cis.InternStructuralSessionHandle]
  [value : (& CompilerCtfeValue)]) : CtfeMaybeNameId
  (match value
    [(String _ string-id) (Some string-id)]
    [(Name text name-id) (Some (ctfe-name-text-id session (& text) name-id))]
    [_ (None)]))

;; Binding-oriented syntax constructors preserve an inspected or explicitly
;; fresh `Name` identity. Ordinary strings retain the public spelling lookup
;; used for references to caller and module names.
(define (ctfe-value-syntax-name-id
  [source-names : ci.InternSourceNameSessionHandle]
  [value : (& CompilerCtfeValue)]) : CtfeMaybeNameId
  (match value
    [(String text string-id)
      (Some (ctfe-string-syntax-name-id source-names (& text) string-id))]
    [(Name _ name-id) (Some (ctfe-public-name-id name-id))]
    [_ (None)]))

;; `expr-var` alone keeps a reflected root name, for hygiene to settle. It is a
;; reference by name, even when the name was read from a declaration reference.
(define (ctfe-value-reference-name-id
  [source-names : ci.InternSourceNameSessionHandle]
  [value : (& CompilerCtfeValue)]) : CtfeMaybeNameId
  (match value
    [(Name _ name-id) (Some (ctfe-reference-by-name-id name-id))]
    [(String text string-id)
      (Some
        (ctfe-computed-reference-id
          source-names
          (ctfe-string-syntax-name-id source-names (& text) string-id)))]
    [_ (None)]))

(define (ctfe-computed-reference-id
  [source-names : ci.InternSourceNameSessionHandle]
  [name : i64]) : i64
  (if (ci.intern-renderable-id? name)
    (cis.intern-expression-name-id
      (cis.intern-structural-session-handle-from-source-names source-names)
      0
      name
      name)
    name))

(define (ctfe-reference-by-name-id [name-id : i64]) : i64
  (if (>= name-id (ci.intern-structural-key-base))
    (let
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-capture-active-handle))]
      (match (cis.intern-structural-session-macro-global-record-for-raw
        session
        name-id)
        [(Some record)
          (match record.role
            [(ReflectedDeclaration)
              (ctfe-reflected-root-name-id session record.source-name-id)]
            [_ name-id])]
        [(No) name-id]))
    name-id))

;; A syntax operand read by its spelling -- a struct member, an `offset-of`
;; field, a `cond` `else` head -- names no binding. A macro template's `Var`
;; arrives with its hygiene identity (a macro global, template, fresh or
;; macro-local key), but the reader wants its source spelling (#8749, #9681).
;; An id with no source name stays as it is.
(define (ctfe-name-spelling-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : i64
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        session
        name-id
        -1)]
    (if (>= source-id 0)
      source-id
      name-id)))

;; Interpreted CTFE and the native TLCI host callbacks share this mapping for
;; `expr-struct-get`/`expr-struct-set` members.
(define (ctfe-value-field-name-id
  [source-names : ci.InternSourceNameSessionHandle]
  [value : (& CompilerCtfeValue)]) : CtfeMaybeNameId
  (match (ctfe-value-syntax-name-id source-names value)
    [(Some name-id)
      (Some
        (ctfe-name-spelling-id
          (cis.intern-structural-session-handle-from-source-names source-names)
          name-id))]
    [(None) (None)]))

;; Module indexes use the same source/generated Name identity that a String-to-
;; syntax constructor would assign. Re-interning only the evaluated text loses
;; the generated canonical identity for a declaration whose spelling never
;; occurred in parsed source, so a later computed lookup cannot find it.
(define (ctfe-value-module-index
  [source-names : ci.InternSourceNameSessionHandle]
  [value : CompilerCtfeValue]) : CtfeMaybeNamed
  (match value
    [(String text string-id)
      (let
        [text-id : i64
          (ctfe-string-syntax-name-id source-names (& text) string-id)]
        (Some text text-id))]
    [(Name text name-id) (Some text (ctfe-public-name-id name-id))]
    [_ (None)]))

(define (ctfe-reflect-info-canonical-id [info : (& CtfeReflectInfo)]) : i64
  (match info
    [(Struct _ _ _ canonical-id _ _ _) canonical-id]
    [(Enum _ _ _ canonical-id _ _ _) canonical-id]))

(define (ctfe-reflect-info-nominal-name-id [info : (& CtfeReflectInfo)]) : i64
  (let
    [canonical-id : i64 (ctfe-reflect-info-canonical-id info)]
    (if (ci.intern-composite-pair-id? canonical-id)
      (ci.intern-composite-right-id-unchecked canonical-id)
      canonical-id)))

(define (ctfe-reflect-info-nominal-module-id [info : (& CtfeReflectInfo)]) : i64
  (ctfe-reflect-canonical-module-id (ctfe-reflect-info-canonical-id info)))

;; The module of a nominal type's canonical key; a top-level declaration's key
;; is its bare name.
(define (ctfe-reflect-canonical-module-id [canonical-id : i64]) : i64
  (if (ci.intern-composite-pair-id? canonical-id)
    (ci.intern-composite-left-id-unchecked canonical-id)
    cbi.compiler-builtin-id-fix-empty))

;; `infos` with `alias` in `module-id` naming the module `target-id`.
(define (ctfe-reflect-info-list-add-alias
  [infos : CtfeReflectInfoList]
  [module-id : i64]
  [alias-id : i64]
  [target-id : i64]) : CtfeReflectInfoList
  (let
    [aliases : ctfe_key_map.Map infos.aliases]
    (ctfe_key_map.insert-ref!
      (&mut aliases)
      (ci.intern-composite-pair-id module-id alias-id)
      target-id)
    (CtfeReflectInfoList
      infos.slots
      infos.index
      infos.len
      infos.aligns
      aliases
      infos.alias-scope)))

;; `infos` resolving dotted names through `module-id`'s import aliases.
(define (ctfe-reflect-info-list-in-scope
  [infos : CtfeReflectInfoList]
  [module-id : i64]) : CtfeReflectInfoList
  (set! infos.alias-scope module-id)
  infos)

(define (ctfe-reflect-resolve-type-list-with-pools
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [types : (& ast.AstTypeList)]) : ast.AstTypeList
  (let
    [out : ast.AstTypeList
      (ast.ast-type-list-with-capacity (ast.ast-type-list-len types))]
    (ctfe-reflect-resolve-type-list-with-pools-into
      pools
      infos
      types
      (&mut out)
      0)
    out))

(define (ctfe-reflect-resolve-type-list-with-pools-into
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [types : (& types ast.AstTypeList)]
  [out : (&mut out ast.AstTypeList)]
  [index : i64]) : unit
  (unless
    (>= index (ast.ast-type-list-len types))
    (ast.ast-type-list-push
      out
      (ast.ast-node-pool-context-type-push
        pools
        (ctfe-reflect-resolve-type-with-pools
          pools
          infos
          (ast.ast-node-pool-context-type-get
            pools
            (ast.ast-type-list-get types index (ast.ast-type-id-fallback))))))
    (ctfe-reflect-resolve-type-list-with-pools-into
      pools
      infos
      types
      out
      (+ index 1))))

(define (ctfe-reflect-resolve-type-with-pools
  [pools : ast.AstNodePoolContext]
  [infos : (& CtfeReflectInfoList)]
  [ty : ast.AstType]) : ast.AstType
  (ctfe-reflect-resolve-type pools infos (& ty)))

(define (ctfe-type-lifetime [ty : (& ast.AstType)]) : i64
  (match ty
    [(or (Region lifetime _) (Ref lifetime _) (MutRef lifetime _)
         (Invalidate lifetime _))
      lifetime]
    [_ 0]))

(define (ctfe-type-with-child
  [ty : (& ast.AstType)]
  [child : i64]
  [lifetime : i64]) : ast.AstType
  (match ty
    [(Array _ count) (Array child count)]
    [(DynArray _) (DynArray child)]
    [(Box _) (Box child)]
    [(Region _ _) (Region lifetime child)]
    [(Ref _ _) (Ref lifetime child)]
    [(MutRef _ _) (MutRef lifetime child)]
    [(Ptr _) (Ptr child)]
    [(MutPtr _) (MutPtr child)]
    [(Slice _) (Slice child)]
    [(CFunc _ mode) (CFunc child mode)]
    [(Invalidate _ _) (ast.ast-ty-invalidate-id lifetime child)]
    [_ (ast.clone-ast-type ty)]))

(define (ctfe-reflect-resolve-type
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [ty : (& ast.AstType)]) : ast.AstType
  (match ty
    [(Func args ret)
      (ast.ast-ty-func-with-pools
        pools
        (ctfe-reflect-resolve-type-list-with-pools
          pools
          infos
          (& (ast.ast-node-pool-context-type-list pools args)))
        (&
          (ctfe-reflect-resolve-type-with-pools
            pools
            infos
            (ast.ast-node-pool-context-type-get pools ret))))]
    [(Tuple elems)
      (ast.ast-ty-tuple-with-pools
        pools
        (ctfe-reflect-resolve-type-list-with-pools
          pools
          infos
          (& (ast.ast-node-pool-context-type-list pools elems))))]
    [(or (Array elem _) (DynArray elem) (Box elem) (Region _ elem) (Ref _ elem)
         (MutRef _ elem) (Ptr elem) (MutPtr elem) (Slice elem) (CFunc elem _)
         (Invalidate _ elem))
      (let
        [resolved : ast.AstType
          (ctfe-reflect-resolve-type-with-pools
            pools
            infos
            (ast.ast-node-pool-context-type-get pools elem))]
        (ctfe-type-with-child
          ty
          (ast.ast-type-pool-cell-push! pools.type-pool (& resolved))
          (ctfe-type-lifetime ty)))]
    [(or (Struct name) (Enum name) (Var name))
      (match (ctfe-reflect-info-canonical-type-lookup infos name)
        [(Some canonical) canonical]
        [(No) (ast.clone-ast-type ty)])]
    [(or (StructArgs name lifetimes) (EnumArgs name lifetimes)
         (VarArgs name lifetimes))
      (match (ctfe-reflect-info-canonical-type-lookup infos name)
        [(Some (Struct canonical)) (StructArgs canonical lifetimes)]
        [(Some (Enum canonical)) (EnumArgs canonical lifetimes)]
        [_ (ast.clone-ast-type ty)])]
    [_ (ast.clone-ast-type ty)]))

;; Nominal resolution without a whole-list clone: the map lookup and the
;; canonical-id field read both work through shared views, so a nested type-key
;; walk does not deep-copy the reflection list per recursion level. Only the
;; small canonical `AstType` is returned.
(define (ctfe-reflect-info-canonical-type-lookup
  [infos : (& infos CtfeReflectInfoList)]
  [name-id : i64]) : ast.AstMaybeType
  (when
    (and (>= infos.alias-scope 0) (ci.intern-renderable-id? name-id))
    (let
      [scoped-key : i64
        (if (ci.intern-dotted? name-id)
          (ctfe-reflect-info-alias-key infos name-id)
          (ctfe-qualified-name-key-id infos.alias-scope name-id))]
      (when
        (>= scoped-key 0)
        (match (ctfe-reflect-info-canonical-type-for-key infos scoped-key)
          [(Some canonical) (return (Some canonical))]
          [(No) unit]))))
  (match (ctfe-reflect-info-canonical-type-for-key
    infos
    (ctfe-name-id-key name-id))
    [(Some canonical) (Some canonical)]
    [(No) (No)]))

;; The key of the type a dotted name `alias.Base` names when `alias` is an
;; import alias of `infos.alias-scope`, split the way typecheck splits a dotted
;; alias name; -1 otherwise.
(define (ctfe-reflect-info-alias-key
  [infos : (& infos CtfeReflectInfoList)]
  [name-id : i64]) : i64
  (if (and
    (>= infos.alias-scope 0)
    (ci.intern-renderable-id? name-id)
    (ci.intern-dotted? name-id))
    (let
      [base-id : i64 (ci.intern-dotted-tail-id name-id)]
      (if (< base-id 0)
        -1
        (match (ctfe_key_map.get
          (& infos.aliases)
          (ci.intern-composite-pair-id
            infos.alias-scope
            (ci.intern-leading-dot-id name-id)))
          [(LookupFound target) (ctfe-qualified-name-key-id target base-id)]
          [(LookupMissing) -1])))
    -1))

(define (ctfe-reflect-info-canonical-type-for-key
  [infos : (& infos CtfeReflectInfoList)]
  [key : i64]) : ast.AstMaybeType
  (match (ctfe_key_map.get infos.index key)
    [(LookupFound slot)
      (let
        [info : CtfeReflectInfo
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data infos.slots) slot)))]
        (match info
          [(Struct _ _ _ canonical-id _ _ _) (Some (Struct canonical-id))]
          [(Enum _ _ _ canonical-id _ _ _) (Some (Enum canonical-id))]))]
    [(LookupMissing) (No)]))

;; The type beneath its outer lifetime qualifiers. A value made in an arena
;; scope is typed `(in r T)` and an `(:invalidate r)` parameter is typed
;; `(Invalidate r T)`; both lower exactly as `T`, so reflection and layout
;; queries describe `T` itself. Qualifiers inside `T` are kept.
(define (ctfe-type-beneath-qualifiers
  [pools : ast.AstNodePoolContext]
  [ty : (& ast.AstType)]) : ast.AstType
  (match ty
    [(or (Region _ inner) (Invalidate _ inner))
      (ctfe-type-beneath-qualifiers
        pools
        (& (ast.ast-node-pool-context-type-get pools inner)))]
    [_ (ast.clone-ast-type ty)]))

(define (ctfe-reflect-info-for-type-with-pools
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [ty : (& ast.AstType)]) : CtfeMaybeReflectInfo
  (match (ctfe-type-beneath-qualifiers pools ty)
    [(or (Struct name) (StructArgs name _) (Enum name) (EnumArgs name _)
         (Var name) (VarArgs name _))
      (ctfe-reflect-info-lookup-name-id infos name)]
    [_ (None)]))

;; Decimal byte length followed by an underscore and exactly that many bytes.
;; The resulting keys can be joined with dots in generated module names.
(define (ctfe-type-key-component [text : String]) : String
  (str_cat.str-cat (string.int->string (string.string-length text)) "_" text))

;; Keep all key bytes in the identifier alphabet that survives symbol mangling
;; unchanged. Escape arbitrary name bytes as Z followed by two hex digits.
(define (ctfe-type-key-name-text [text : (& text str)]) : String
  (let
    [len : i64 (string.string-length text)]
    [encoded : byte_buf.ByteBuf (byte_buf.with-capacity len)]
    [hex : String "0123456789abcdef"]
    (for [index (iterator.range 0 len)]
      (let
        [c : char (string.string-ref text index)]
        [byte : u8 (cast c : u8)]
        (if (or
          (and (>= c 'a') (<= c 'z'))
          (and (>= c 'A') (< c 'Z'))
          (and (>= c '0') (<= c '9'))
          (= c '_'))
          (set! encoded (byte_buf.push encoded byte))
          (let
            [code : i64 (cast byte : i64)]
            (set! encoded (byte_buf.push encoded (cast 'Z' : u8)))
            (set!
              encoded
              (byte_buf.push
                encoded
                (cast (string.string-ref (& hex) (/ code 16)) : u8)))
            (set!
              encoded
              (byte_buf.push
                encoded
                (cast (string.string-ref (& hex) (% code 16)) : u8)))))))
    (ctfe-type-key-component (byte_buf.to-string encoded))))

(define (ctfe-type-key-name
  [session : cis.InternStructuralSessionHandle]
  [id : i64]) : String
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or session id -1)]
    (ctfe-type-key-name-text
      (&
        (cond
          [(cis.intern-structural-session-source-name-component-valid?
              session
              source-id)
            (ci.intern-source-name-session-handle-str
              (cis.intern-structural-session-handle-source-names session)
              source-id)]
          [(ci.intern-renderable-id? source-id) (ci.intern-str source-id)]
          [else "<structural-name>"])))))

;; Canonicalize source-qualified names to the same owner/base pair as their
;; structural forms. Triple identities retain their extra component.
(define (ctfe-type-key-nominal
  [session : cis.InternStructuralSessionHandle]
  [name : i64]) : String
  (let
    [key : i64 (ast.ast-nominal-name-id-key name)]
    (cond
      [(ci.intern-composite-pair-id? key)
        (str_cat.str-cat
          (ctfe-type-key-name
            session
            (ci.intern-composite-left-id-unchecked key))
          (ctfe-type-key-name
            session
            (ci.intern-composite-right-id-unchecked key)))]
      [(ci.intern-composite-triple-id? key)
        (str_cat.str-cat
          "triple_"
          (ctfe-type-key-name
            session
            (ci.intern-composite-left-id-unchecked key))
          (ctfe-type-key-name
            session
            (ci.intern-composite-middle-id-unchecked key))
          (ctfe-type-key-name
            session
            (ci.intern-composite-right-id-unchecked key)))]
      [else (str_cat.str-cat "0_" (ctfe-type-key-name session key))])))

(define (ctfe-type-key-child
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [id : i64]) : String
  (ctfe-type-key-component
    (ctfe-type-key-with-reflections-and-pools
      session
      pools
      infos
      (& (ast.ast-node-pool-context-type-get pools id)))))

(define (ctfe-type-list-key-with-pools
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [types : (& types ast.AstTypeList)]) : String
  (str_cat.str-cat
    (ctfe-type-key-component (string.int->string (ast.ast-type-list-len types)))
    (ctfe-type-list-key-with-pools-at session pools infos types 0)))

(define (ctfe-type-list-key-with-pools-at
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [types : (& types ast.AstTypeList)]
  [index : i64]) : String
  (if (>= index (ast.ast-type-list-len types))
    ""
    (str_cat.str-cat
      (ctfe-type-key-child
        session
        pools
        infos
        (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))
      (ctfe-type-list-key-with-pools-at session pools infos types (+ index 1)))))

(define (ctfe-lifetime-list-key-at
  [session : cis.InternStructuralSessionHandle]
  [bases : i64]
  [lifetimes : i64]
  [index : i64]) : String
  (if (>= index (ast.ast-type-list-store-len bases lifetimes))
    ""
    (str_cat.str-cat
      (ctfe-type-key-name
        session
        (ast.ast-type-list-store-get bases lifetimes index))
      (ctfe-lifetime-list-key-at session bases lifetimes (+ index 1)))))

(define (ctfe-lifetime-list-key
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [lifetimes : i64]) : String
  (let
    [bases : i64 (ast.ast-node-pool-context-type-segment-bases (& pools))]
    (str_cat.str-cat
      (ctfe-type-key-component
        (string.int->string (ast.ast-type-list-store-len bases lifetimes)))
      (ctfe-lifetime-list-key-at session bases lifetimes 0))))

(define (ctfe-lifetime-list-eq
  [a : (& ast.AstLifetimeList)]
  [b : (& ast.AstLifetimeList)]) : bool
  (let
    [len : i64 (ast.ast-lifetime-list-len a)]
    (and
      (= len (ast.ast-lifetime-list-len b))
      (ast.ast-lifetime-list-eq-at? a b len))))

(define (ctfe-type-key-with-reflections-and-pools
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [ty : (& ast.AstType)]) : String
  (match (ctfe-reflect-resolve-type pools infos ty)
    [(I64) "i64"]
    [(I32) "i32"]
    [(I16) "i16"]
    [(I8) "i8"]
    [(U64) "u64"]
    [(U32) "u32"]
    [(U16) "u16"]
    [(U8) "u8"]
    [(F64) "f64"]
    [(F32) "f32"]
    [(Bool) "bool"]
    [(Char) "char"]
    [(String) "String"]
    [(Str) "str"]
    [(Bytes) "bytes"]
    [(Expr) "Expr"]
    [(ExprList) "ExprList"]
    [(Unit) "unit"]
    [(Never) "never"]
    [(Func args ret)
      (str_cat.str-cat
        "fn_"
        (ctfe-type-list-key-with-pools
          session
          pools
          infos
          (& (ast.ast-node-pool-context-type-list pools args)))
        (ctfe-type-key-child session pools infos ret))]
    [(CFunc signature mode)
      (str_cat.str-cat
        "cfn_"
        (ctfe-type-key-name-text (& (ast.ast-c-function-mode-name mode)))
        (ctfe-type-key-child session pools infos signature))]
    [(Tuple elems)
      (str_cat.str-cat
        "tuple_"
        (ctfe-type-list-key-with-pools
          session
          pools
          infos
          (& (ast.ast-node-pool-context-type-list pools elems))))]
    [(Array elem count)
      (str_cat.str-cat
        "array_"
        (ctfe-type-key-name-text (& (string.int->string count)))
        (ctfe-type-key-child session pools infos elem))]
    [(DynArray elem)
      (str_cat.str-cat
        "dynarray_"
        (ctfe-type-key-child session pools infos elem))]
    [(Slice elem)
      (str_cat.str-cat "slice_" (ctfe-type-key-child session pools infos elem))]
    [(Box elem)
      (str_cat.str-cat "box_" (ctfe-type-key-child session pools infos elem))]
    [(Ptr elem)
      (str_cat.str-cat "ptr_" (ctfe-type-key-child session pools infos elem))]
    [(MutPtr elem)
      (str_cat.str-cat "mutptr_" (ctfe-type-key-child session pools infos elem))]
    [(Ref region inner)
      (str_cat.str-cat
        "ref_"
        (ctfe-type-key-name session region)
        (ctfe-type-key-child session pools infos inner))]
    [(MutRef region inner)
      (str_cat.str-cat
        "mutref_"
        (ctfe-type-key-name session region)
        (ctfe-type-key-child session pools infos inner))]
    [(Region region inner)
      (str_cat.str-cat
        "region_"
        (ctfe-type-key-name session region)
        (ctfe-type-key-child session pools infos inner))]
    [(Invalidate lifetime inner)
      (str_cat.str-cat
        "invalidate_"
        (ctfe-type-key-name session lifetime)
        (ctfe-type-key-child session pools infos inner))]
    [(Enum name) (str_cat.str-cat "enum_" (ctfe-type-key-nominal session name))]
    [(EnumArgs name lifetimes)
      (str_cat.str-cat
        "enumargs_"
        (ctfe-type-key-nominal session name)
        (ctfe-lifetime-list-key session pools lifetimes))]
    [(Struct name)
      (str_cat.str-cat "struct_" (ctfe-type-key-nominal session name))]
    [(StructArgs name lifetimes)
      (str_cat.str-cat
        "structargs_"
        (ctfe-type-key-nominal session name)
        (ctfe-lifetime-list-key session pools lifetimes))]
    [(Var name) (str_cat.str-cat "var_" (ctfe-type-key-name session name))]
    [(VarArgs name lifetimes)
      (str_cat.str-cat
        "varargs_"
        (ctfe-type-key-name session name)
        (ctfe-lifetime-list-key session pools lifetimes))]))

(define (ctfe-type-kind-with-reflections-and-pools
  [pools : ast.AstNodePoolContext]
  [infos : (& infos CtfeReflectInfoList)]
  [ty : (& ast.AstType)]) : String
  (match (ctfe-reflect-resolve-type pools infos ty)
    [(I64) "i64"]
    [(I32) "i32"]
    [(I16) "i16"]
    [(I8) "i8"]
    [(U64) "u64"]
    [(U32) "u32"]
    [(U16) "u16"]
    [(U8) "u8"]
    [(F64) "f64"]
    [(F32) "f32"]
    [(Bool) "bool"]
    [(Char) "char"]
    [(String) "string"]
    [(Str) "str"]
    [(Bytes) "bytes"]
    [(Expr) "expr"]
    [(ExprList) "expr-list"]
    [(Unit) "unit"]
    [(Never) "never"]
    [(CFunc _ _) "c-function"]
    [(Func _ _) "function"]
    [(Tuple _) "tuple"]
    [(Array _ _) "array"]
    [(DynArray _) "dyn-array"]
    [(Slice _) "slice"]
    [(Box _) "box"]
    [(Ptr _) "ptr"]
    [(MutPtr _) "mut-ptr"]
    [(Ref _ _) "ref"]
    [(MutRef _ _) "mut-ref"]
    [(Region _ _) "region"]
    [(Invalidate _ _) "invalidate"]
    [(or (Enum _) (EnumArgs _ _)) "enum"]
    [(or (Struct _) (StructArgs _ _)) "struct"]
    [(or (Var _) (VarArgs _ _)) "type-var"]))

(define (ctfe-eval-type-arg
  [arg : (& ast.AstExpr)]
  [expr : (& expr ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [name : String]) : ResultCtfeTypeArg
  (match (compiler-ctfe-eval arg env fuel)
    [(Err d) (Err d)]
    [(Ok value arg-fuel)
      (match value
        [(Type ty)
          (let
            [reflections : CtfeReflectInfoList (ctfe-env-reflections env)]
            (Ok
              (ctfe-reflect-resolve-type-with-pools
                (ctfe-env-pools env)
                reflections
                ty)
              arg-fuel))]
        [_
          (Err
            (ctfe-evaluation-error
              expr
              (str_cat.str-cat name " expects a type argument")))])]))

;; Evaluate an argument for a builtin's i64 parameter. The checker types the
;; argument by that parameter, so its literals have type i64; every integer
;; parameter of a comptime builtin is i64 (`compiler-ctfe-builtin-int-params-ok?`
;; checks the stdlib declarations).
(define (ctfe-eval-i64-param
  [arg : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]) : ResultCtfe
  (ctfe-eval-expected arg env fuel (& (ast.AstMaybeType.Some (I64)))))

(define (ctfe-eval-i64-arg
  [arg : (& ast.AstExpr)]
  [expr : (& expr ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [name : String]) : result_ctfe_i64_arg.Result
  (match (ctfe-eval-i64-param arg env fuel)
    [(Err d) (Err d)]
    [(Ok value arg-fuel)
      (match value
        [(I64 n) (Ok (CtfeI64Arg n arg-fuel))]
        [_
          (Err
            (ctfe-evaluation-error
              expr
              (str_cat.str-cat name " expects an i64 index")))])]))

(define (ctfe-string-arg-error [expr : (& expr ast.AstExpr)] [name : String])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (ctfe-evaluation-error
    expr
    (str_cat.str-cat name " expects a String argument")))

(define (ctfe-eval-string-arg
  [arg : (& ast.AstExpr)]
  [expr : (& expr ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [name : String]) : ResultCtfeStringArg
  (match (compiler-ctfe-eval arg env fuel)
    [(Err d) (Err d)]
    [(Ok value arg-fuel)
      (match (ctfe-value-named value)
        [(Some text id) (Ok text id arg-fuel)]
        [(None) (Err (ctfe-string-arg-error expr name))])]))

(define (ctfe-eval-module-index-arg
  [arg : (& ast.AstExpr)]
  [expr : (& expr ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [name : String]) : ResultCtfeStringArg
  (match (compiler-ctfe-eval arg env fuel)
    [(Err d) (Err d)]
    [(Ok value arg-fuel)
      (match (ctfe-value-module-index (ctfe-env-source-names env) value)
        [(Some text id) (Ok text id arg-fuel)]
        [(None) (Err (ctfe-string-arg-error expr name))])]))

(define (ctfe-eval-syntax-name-arg
  [arg : (& ast.AstExpr)]
  [expr : (& expr ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [name : String]) : ResultCtfeNameArg
  (match (compiler-ctfe-eval arg env fuel)
    [(Err d) (Err d)]
    [(Ok value arg-fuel)
      (match (ctfe-value-syntax-name-id (ctfe-env-source-names env) (& value))
        [(Some name-id) (Ok name-id arg-fuel)]
        [(None) (Err (ctfe-string-arg-error expr name))])]))

(define (ctfe-expr-arg
  [args : (& args ast.AstExprList)]
  [index : i64]
  [env : (& env CtfeEnv)]) : ast.AstExpr
  (ctfe-ast-get env (ast.ast-expr-list-get args index 0)))

(define (ctfe-reflect-field-name-at
  [fields : (& CtfeReflectFieldList)]
  [index : i64]) : ResultCtfeNameLookup
  (if (if (< index 0)
    true
    (>= index fields.len))
    (Err "index out of range")
    (match (ctfe-reflect-field-list-ref fields index)
      [(Field name _ _) (Ok name)])))

(define (ctfe-reflect-field-type-at
  [fields : (& CtfeReflectFieldList)]
  [pools : ast.AstNodePoolContext]
  [infos : (& CtfeReflectInfoList)]
  [index : i64]) : ResultCtfeTypeLookup
  (if (if (< index 0)
    true
    (>= index fields.len))
    (Err "index out of range")
    (match (ctfe-reflect-field-list-ref fields index)
      [(Field _ ty _)
        (Ok (ctfe-reflect-resolve-type-with-pools pools infos ty))])))

(define (ctfe-reflect-variant-name-at
  [variants : (& CtfeReflectVariantList)]
  [index : i64]) : ResultCtfeNameLookup
  (if (if (< index 0)
    true
    (>= index variants.len))
    (Err "index out of range")
    (match (ctfe-reflect-variant-list-ref variants index)
      [(Variant name _) (Ok name)])))

(define (ctfe-reflect-variant-payloads-at
  [variants : (& CtfeReflectVariantList)]
  [index : i64]) : ResultCtfeTypeListLookup
  (if (if (< index 0)
    true
    (>= index variants.len))
    (Err "index out of range")
    (match (ctfe-reflect-variant-list-ref variants index)
      [(Variant _ payloads) (Ok payloads)])))

(define (ctfe-type-list-ref-with-pools
  [types : (& ast.AstTypeList)]
  [pools : ast.AstNodePoolContext]
  [infos : (& CtfeReflectInfoList)]
  [index : i64]) : ResultCtfeTypeLookup
  (if (< index 0)
    (Err "index out of range")
    (if (>= index (ast.ast-type-list-len types))
      (Err "index out of range")
      (Ok
        (ctfe-reflect-resolve-type-with-pools
          pools
          infos
          (ast.ast-node-pool-context-type-get
            pools
            (ast.ast-type-list-get types index (ast.ast-type-id-fallback))))))))

(define (ctfe-type-info-builtin-kind? [kind : String]) : bool
  (cond
    [(string.eq kind "i64") true]
    [(string.eq kind "i32") true]
    [(string.eq kind "i16") true]
    [(string.eq kind "i8") true]
    [(string.eq kind "u64") true]
    [(string.eq kind "u32") true]
    [(string.eq kind "u16") true]
    [(string.eq kind "u8") true]
    [(string.eq kind "f64") true]
    [(string.eq kind "f32") true]
    [(string.eq kind "bool") true]
    [(string.eq kind "char") true]
    [(string.eq kind "string") true]
    [(string.eq kind "unit") true]
    [else (string.eq kind "never")]))

(define (ctfe-type-info-key-in-env
  [env : (& env CtfeEnv)]
  [ty : (& ast.AstType)]) : String
  (let
    [reflections : CtfeReflectInfoList (ctfe-env-reflections env)]
    (ctfe-type-key-with-reflections-and-pools
      (ctfe-env-structural-session env)
      (ctfe-env-pools env)
      reflections
      ty)))

(define (ctfe-match-type-info-opaque
  [variant : i64]
  [args : (& ast.AstPatternList)]
  [ty : (& ast.AstType)]
  [env : CtfeEnv]) : CtfePatternMatch
  (if (ctfe-pattern-variant-name? (& env) variant "Opaque")
    (ctfe-match-pattern-list-at
      args
      0
      (&
        (ctfe-value-list1
          (ctfe-generated-string-value (ctfe-type-info-key-in-env env ty))))
      env)
    (No)))

(define (ctfe-match-type-info-nominal
  [variant : i64]
  [args : (& ast.AstPatternList)]
  [ty : (& ast.AstType)]
  [env : CtfeEnv]
  [want-struct : bool]) : CtfePatternMatch
  (let
    [infos : CtfeReflectInfoList (ctfe-env-reflections env)]
    (match (ctfe-reflect-info-for-type-with-pools (ctfe-env-pools env) infos ty)
      ;; A foreign opaque aggregate has no reflected representation (#8735).
      [(Some info)
        (let
          [foreign? : bool (ctfe-foreign-info? (& env) (& info))]
          (if (ctfe-opaque-foreign-info? (& env) (& info))
            (ctfe-match-type-info-opaque variant args ty env)
            (match info
              [(Struct _ _ _ _ _ fields _)
                (if want-struct
                  (if (ctfe-pattern-variant-name? (& env) variant "Struct")
                    (ctfe-match-pattern-list-at
                      args
                      0
                      (&
                        (ctfe-value-list2
                          (ctfe-generated-string-value
                            (ctfe-type-info-key-in-env env ty))
                          (TypeFieldList
                            (CtfeReflectFieldList
                              fields.slots
                              fields.len
                              foreign?))))
                      env)
                    (No))
                  (No))]
              [(Enum _ _ _ _ _ variants _)
                (if want-struct
                  (No)
                  (if (ctfe-pattern-variant-name? (& env) variant "Enum")
                    (ctfe-match-pattern-list-at
                      args
                      0
                      (&
                        (ctfe-value-list2
                          (ctfe-generated-string-value
                            (ctfe-type-info-key-in-env env ty))
                          (TypeVariantList variants)))
                      env)
                    (No)))])))]
      [(None) (ctfe-match-type-info-opaque variant args ty env)])))

(define (ctfe-match-type-info-variant
  [variant : i64]
  [args : (& ast.AstPatternList)]
  [ty : (& ast.AstType)]
  [env : CtfeEnv]) : CtfePatternMatch
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    [infos : CtfeReflectInfoList (ctfe-env-reflections env)]
    [resolved : ast.AstType (ctfe-reflect-resolve-type pools infos ty)]
    [kind : String
      (ctfe-type-kind-with-reflections-and-pools pools infos (& resolved))]
    (match (ast.clone-ast-type (& resolved))
      [(Array elem count)
        (if (ctfe-pattern-variant-name? (& env) variant "Array")
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list2
                (TypeInfoBox (ast.ast-node-pool-context-type-get pools elem))
                (I64 count)))
            env)
          (No))]
      [(DynArray elem)
        (if (ctfe-pattern-variant-name? (& env) variant "DynArray")
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list1
                (TypeInfoBox (ast.ast-node-pool-context-type-get pools elem))))
            env)
          (No))]
      [(Slice elem)
        (if (ctfe-pattern-variant-name? (& env) variant "Slice")
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list1
                (TypeInfoBox (ast.ast-node-pool-context-type-get pools elem))))
            env)
          (No))]
      [(Func params ret)
        (if (ctfe-pattern-variant-name? (& env) variant "Function")
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list2
                (TypeInfoList
                  (ast.ast-node-pool-context-type-list pools params))
                (TypeInfoBox (ast.ast-node-pool-context-type-get pools ret))))
            env)
          (No))]
      [(Tuple elems)
        (if (ctfe-pattern-variant-name? (& env) variant "Tuple")
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list1
                (TypeInfoList (ast.ast-node-pool-context-type-list pools elems))))
            env)
          (No))]
      [(or (Struct _) (StructArgs _ _))
        (ctfe-match-type-info-nominal variant args (& resolved) env true)]
      [(or (Enum _) (EnumArgs _ _))
        (ctfe-match-type-info-nominal variant args (& resolved) env false)]
      [_
        (if (ctfe-type-info-builtin-kind? (string.copy kind))
          (if (ctfe-pattern-variant-name? (& env) variant "Builtin")
            (ctfe-match-pattern-list-at
              args
              0
              (& (ctfe-value-list1 (ctfe-generated-string-value kind)))
              env)
            (No))
          (ctfe-match-type-info-opaque variant args (& resolved) env))])))

;; --- core evaluator ---------------------------------------------------------
;; Evaluate `expr` under `env` with the given remaining `fuel`. Each call
;; charges one unit of fuel up front; when fuel is exhausted the evaluation
;; fails deterministically.
(define (compiler-ctfe-eval-id
  [expr-id : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]) : ResultCtfe
  (ctfe-eval-id-expected expr-id env fuel (& (ast.AstMaybeType.No))))

(define (ctfe-eval-id-expected
  [expr-id : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (if (<= fuel 0)
    (ctfe-fuel-exhausted-id (& (ctfe-env-pools env)) expr-id)
    (let
      [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
      [node : ast.AstExpr (ast.ast-node-pool-context-expr-get pools expr-id)]
      [spanned-inner : i64 (ast.ast-expr-ref-span-wrapper-inner (& node))]
      (if (>= spanned-inner 0)
        (match (ctfe-eval-id-expected spanned-inner env (- fuel 1) expected)
          [(Ok value next-fuel) (Ok value next-fuel)]
          [(Err diag)
            (Err (ctfe-diagnostic-fill-expr-id-span diag (& pools) expr-id))])
        (ctfe-eval-node-expected (& node) (deref env) (- fuel 1) expected)))))

(define (compiler-ctfe-eval-id-at-type
  [expr-id : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [context : (& ast.AstType)]) : ResultCtfe
  (let
    [expected : ast.AstMaybeType (ctfe-literal-context-type context)]
    (match (ctfe-eval-id-expected expr-id env fuel (& expected))
      [(Ok value next-fuel)
        (match (ctfe-coerce-to-type
          value
          context
          (& (ctfe-ast-get env expr-id))
          next-fuel)
          [(Ok coerced coerced-fuel) (Ok coerced coerced-fuel)]
          [(Err diag)
            (Err
              (ctfe-diagnostic-fill-expr-id-span
                diag
                (& (ctfe-env-pools env))
                expr-id))])]
      [(Err diag) (Err diag)])))

(define (compiler-ctfe-eval-id-in-context
  [expr-id : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [context : (& ast.AstMaybeType)]) : ResultCtfe
  (match context
    [(Some ty) (compiler-ctfe-eval-id-at-type expr-id env fuel ty)]
    [(No)
      (if (=
        (ctfe-int-static-kind (& (ctfe-ast-get env expr-id)) (deref env))
        0)
        (compiler-ctfe-eval-id expr-id env fuel)
        (compiler-ctfe-eval-id-at-type expr-id env fuel (& (I64))))]))

(define (compiler-ctfe-eval
  [expr : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]) : ResultCtfe
  (ctfe-eval-expected expr env fuel (& (ast.AstMaybeType.No))))

;; Evaluate `expr` where the checker types it by context as EXPECTED (an
;; annotation, a typed binding or assignment, or an operand of arithmetic at
;; that type). The type flows into the value-producing tails of the expression
;; so each literal there is evaluated at the type the checker gave it, and
;; every intermediate result rounds as it does at runtime.
(define (ctfe-eval-expected
  [expr : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (if (<= fuel 0)
    (ctfe-fuel-exhausted expr)
    (ctfe-eval-node-expected expr (deref env) (- fuel 1) expected)))

;; Evaluate a `(comptime ...)` body the checker types as CONTEXT, so its
;; literals and result have that type as they would at runtime.
(define (compiler-ctfe-eval-at-type
  [expr : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [context : (& ast.AstType)]) : ResultCtfe
  (let
    [expected : ast.AstMaybeType (ctfe-literal-context-type context)]
    (match (ctfe-eval-expected expr env fuel (& expected))
      [(Ok value next-fuel) (ctfe-coerce-to-type value context expr next-fuel)]
      [(Err diag) (Err diag)])))

(define (compiler-ctfe-eval-in-context
  [expr : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [context : (& ast.AstMaybeType)]) : ResultCtfe
  (match context
    [(Some ty) (compiler-ctfe-eval-at-type expr env fuel ty)]
    ;; The checker types a fold without a context by its value, an integer as
    ;; i64, and lowering evaluates the fold at the checked type. An integer
    ;; body is evaluated at that type here too, so both see one value and one
    ;; set of diagnostics. A body without an integer in a context position
    ;; evaluates the same either way.
    [(No)
      (if (= (ctfe-int-static-kind expr (deref env)) 0)
        (compiler-ctfe-eval expr env fuel)
        (compiler-ctfe-eval-at-type expr env fuel (& (I64))))]))

(define (ctfe-eval-node [expr : (& ast.AstExpr)] [env : CtfeEnv] [fuel : i64]) : ResultCtfe
  (ctfe-eval-node-expected expr env fuel (& (ast.AstMaybeType.No))))

(define (ctfe-eval-node-expected
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match expr
    ;; A wrapper read by value keeps its own span until #6927.
    [(Spanned inner-box span)
      (match (ctfe-eval-id-expected inner-box (& env) fuel expected)
        [(Ok value next-fuel) (Ok value next-fuel)]
        [(Err diag) (Err (ctfe-diagnostic-fill-span diag span))])]
    [(or (MacroExpansion inner-box _ _) (Comptime inner-box))
      (ctfe-eval-id-expected inner-box (& env) fuel expected)]
    [(Ann inner-box ty-id)
      (let
        [ty : ast.AstType (ctfe-ty-get env ty-id)]
        [ann-ty : ast.AstMaybeType (ctfe-literal-context-type (& ty))]
        (match (ctfe-eval-id-expected inner-box (& env) fuel (& ann-ty))
          [(Ok value next-fuel)
            (ctfe-coerce-to-type value (& ty) expr next-fuel)]
          [(Err diag) (Err diag)]))]
    [(Literal lit)
      (let
        [result : ResultCtfe
          (ctfe-eval-literal lit expr (ctfe-env-structural-session env) fuel)]
        (match expected
          [(No) result]
          [(Some ty)
            (match lit
              ;; An integer literal stays a literal: the operator or sink that
              ;; reads it applies the context type.
              [(Int _ _) result]
              [_
                (match result
                  [(Ok value next-fuel)
                    (ctfe-coerce-to-type value ty expr next-fuel)]
                  [(Err diag) (Err diag)])])]))]
    [(Var name)
      (ctfe-eval-var
        (cis.intern-expression-name-fallback-id
          (ctfe-env-structural-session env)
          name)
        expr
        env
        fuel)]
    [(Binary op left-box right-box)
      (ctfe-eval-binary op left-box right-box expr env fuel expected)]
    [(Unary op inner-box) (ctfe-eval-unary op inner-box expr env fuel expected)]
    [(Call func-box args)
      (ctfe-int-kind-reset
        (ctfe-eval-call (& (ctfe-ast-get env func-box)) args expr env fuel))]
    [(If cond-box then-branch-box else-branch-box)
      (ctfe-eval-if cond-box then-branch-box else-branch-box env fuel expected)]
    [(Let let-box)
      (match let-box
        [(Let bindings body-box)
          (ctfe-eval-let-at bindings 0 body-box env fuel expected)])]
    [(ArrayRef array-box index-box)
      (ctfe-int-kind-reset
        (ctfe-eval-array-ref array-box index-box expr env fuel))]
    [(While cond-box body-box)
      (ctfe-eval-while cond-box body-box expr env fuel)]
    [(or (Begin exprs) (Unsafe exprs))
      (ctfe-eval-begin-at exprs 0 env fuel expected)]
    [(Set name rhs-box) (ctfe-eval-set name rhs-box expr env fuel)]
    [(Replace place-box replacement-box)
      (ctfe-eval-replace place-box replacement-box expr env fuel)]
    [(Cast inner-box ty-id)
      (ctfe-eval-cast inner-box (& (ctfe-ty-get env ty-id)) expr env fuel)]
    [(Match match-box)
      (match match-box
        [(Match scrutinee-box arms)
          (ctfe-eval-match scrutinee-box arms expr env fuel expected)])]
    [(StructGet inner-box field)
      (ctfe-int-kind-reset (ctfe-eval-struct-get inner-box field expr env fuel))]
    [(or (BoxGet inner-box) (BoxTake inner-box))
      (ctfe-int-kind-reset (ctfe-eval-box-get inner-box expr env fuel))]
    [(TypeLiteral ty-id)
      (let
        [reflections : CtfeReflectInfoList (ctfe-env-reflections env)]
        (Ok
          (Type
            (ctfe-reflect-resolve-type-with-pools
              (ctfe-env-pools env)
              reflections
              (ctfe-type-literal-type env ty-id)))
          fuel))]
    [(Quote template-box) (ctfe-eval-quote template-box env fuel false)]
    [(Quasiquote template-box) (ctfe-eval-quote template-box env fuel true)]
    [(Unquote _)
      (ctfe-eval-error expr "unquote is only valid inside quasiquote")]
    [(UnquoteSplicing _)
      (ctfe-eval-error expr "unquote-splicing is only valid inside quasiquote")]
    [_ (ctfe-unsupported-form expr)]))

;; Type size / alignment in bytes for CTFE layout queries. Builtins mirror the
;; lowerer ABI; user-defined names come from the layout table carried in `env`.
;; Unresolved type variables without a table entry return -1 so callers can
;; produce a source-located diagnostic instead of inventing runtime metadata.
;; References carry a type-pool id for their referent. Peel only Region
;; wrappers around that immediate referent; owning containers remain ordinary
;; one-word references.
(define (ctfe-fat-reference? [pools : ast.AstNodePoolContext] [inner : i64]) : bool
  (match (ast.ast-node-pool-context-type-get pools inner)
    [(Region _ nested) (ctfe-fat-reference? pools nested)]
    [_
      (ast.ast-type-fat-referent?
        (& (ast.ast-node-pool-context-type-get pools inner)))]))

;; A named type's recorded layout size or alignment, or `missing` when no
;; layout is recorded for it.
(define (ctfe-layout-or
  [alignment? : bool]
  [layouts : (& CtfeLayoutInfoList)]
  [name : i64]
  [missing : i64]) : i64
  (match (ctfe-layout-info-lookup-name-id layouts name)
    [(Some info)
      (match info
        [(Info _ _ size align _)
          (if alignment?
            align
            size)])]
    [(None) missing]))

;; Distinguish an oversized array from an unknown or unsized element (-1).
(define ctfe-array-size-out-of-range : i64
  -2)

;; One type's size and alignment, computed together so each nested
;; aggregate is walked once. A negative size is unknown (-1) or out of range
;; (-2); a failed tuple carries the same code as its alignment.
(defstruct CtfeTypeLayout
  (size i64)
  (align i64))

(define (ctfe-layout-add [offset : i64] [size : i64]) : i64
  (if (> size (- ast.ast-inline-layout-max-size offset))
    ctfe-array-size-out-of-range
    (+ offset size)))

(define (ctfe-layout-failed [code : i64]) : CtfeTypeLayout
  (CtfeTypeLayout code code))

;; Anonymous tuples lay out like the fields of a C aggregate, exactly as the
;; typechecker's `tc-inline-aggregate-type-list-layout-at` that the backend
;; uses: each element at its offset aligned up to the element's alignment, the
;; total rounded up to the widest element alignment (an empty tuple is size 0,
;; align 1). An unknown (-1) or oversized (-2) element or total propagates.
(define (ctfe-tuple-layout
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [memo : (&mut memo ctfe_key_map.Map)]
  [elems : (& elems ast.AstTypeList)]
  [index : i64]
  [cursor : i64]
  [max-align : i64]) : CtfeTypeLayout
  (if (>= index (ast.ast-type-list-len elems))
    (let
      [size : i64
        (ctfe-layout-add cursor (bit-and (- 0 cursor) (- max-align 1)))]
      (if (< size 0)
        (ctfe-layout-failed size)
        (CtfeTypeLayout size max-align)))
    (let
      [elem : CtfeTypeLayout
        (ctfe-type-id-layout
          pools
          layouts
          memo
          (ast.ast-type-list-get elems index (ast.ast-type-id-fallback)))]
      (cond
        [(< elem.size 0) (ctfe-layout-failed elem.size)]
        [(< elem.align 0) (ctfe-layout-failed elem.align)]
        [else
          (let
            [offset : i64
              (ctfe-layout-add cursor (bit-and (- 0 cursor) (- elem.align 1)))]
            [next : i64
              (if (< offset 0)
                offset
                (ctfe-layout-add offset elem.size))]
            (if (< next 0)
              (ctfe-layout-failed next)
              (ctfe-tuple-layout
                pools
                layouts
                memo
                elems
                (+ index 1)
                next
                (if (> elem.align max-align)
                  elem.align
                  max-align))))]))))

;; A tuple type is a DAG of pool ids: `(Tuple t t)` reaches `t` twice. `memo`
;; maps a nested tuple's id to its size (key `id`) and alignment (key
;; `-1 - id`), as `tc-inline-aggregate-type-id-layout` does, so one query
;; visits each distinct nested tuple once.
(define (ctfe-type-id-layout
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [memo : (&mut memo ctfe_key_map.Map)]
  [id : i64]) : CtfeTypeLayout
  (let
    [ty : ast.AstType (ast.ast-node-pool-context-type-get pools id)]
    (match ty
      [(Tuple _)
        (match (ctfe_key_map.get (& memo) id)
          [(LookupFound size)
            (CtfeTypeLayout
              size
              (ctfe_key_map.get-value-or (& memo) (- -1 id) 1))]
          [(LookupMissing)
            (let
              [layout : CtfeTypeLayout
                (ctfe-type-layout-pair pools layouts memo (& ty))]
              (ctfe_key_map.insert-ref! memo id layout.size)
              (ctfe_key_map.insert-ref! memo (- -1 id) layout.align)
              layout)])]
      [_ (ctfe-type-layout-pair pools layouts memo (& ty))])))

(define (ctfe-type-layout-pair
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [memo : (&mut memo ctfe_key_map.Map)]
  [ty : (& ast.AstType)]) : CtfeTypeLayout
  (match ty
    [(or (I64) (U64) (F64) (Func _ _) (Box _) (Ptr _) (MutPtr _) (CFunc _ _))
      (CtfeTypeLayout 8 8)]
    [(Tuple elems)
      (ctfe-tuple-layout
        pools
        layouts
        memo
        (& (ast.ast-node-pool-context-type-list pools elems))
        0
        0
        1)]
    [(or (I32) (U32) (F32)) (CtfeTypeLayout 4 4)]
    [(or (I16) (U16)) (CtfeTypeLayout 2 2)]
    [(or (I8) (U8) (Bool) (Char)) (CtfeTypeLayout 1 1)]
    [(or (String) (DynArray _)) (CtfeTypeLayout 16 8)]
    [(or (Str) (Bytes) (Expr) (ExprList) (Slice _)) (ctfe-layout-failed -1)]
    [(or (Unit) (Never)) (CtfeTypeLayout 0 1)]
    [(Array elem count)
      (let
        [inner : CtfeTypeLayout (ctfe-type-id-layout pools layouts memo elem)]
        (CtfeTypeLayout
          (cond
            [(< inner.size 0) inner.size]
            [(ast.ast-array-layout-too-large? inner.size count)
              ctfe-array-size-out-of-range]
            [else (* inner.size count)])
          inner.align))]
    [(or (Region _ inner) (Invalidate _ inner))
      (ctfe-type-id-layout pools layouts memo inner)]
    [(or (Ref _ inner) (MutRef _ inner))
      (CtfeTypeLayout
        (if (ctfe-fat-reference? pools inner)
          16
          8)
        8)]
    ;; A nominal type without a recorded layout is unknown (-1), never a
    ;; guessed word: every query and enclosing aggregate rejects it (#11045).
    [(or (Enum name) (EnumArgs name _) (Struct name) (StructArgs name _)
         (Var name) (VarArgs name _))
      (CtfeTypeLayout
        (ctfe-layout-or false layouts name -1)
        (ctfe-layout-or true layouts name -1))]))

(define (ctfe-type-layout
  [alignment? : bool]
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [ty : (& ast.AstType)]) : i64
  (let
    [memo : ctfe_key_map.Map (ctfe_key_map.with-capacity 1)]
    [layout : CtfeTypeLayout
      (ctfe-type-layout-pair pools layouts (&mut memo) ty)]
    (if alignment?
      layout.align
      layout.size)))

(define (ctfe-type-size-with-pools
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [ty : (& ast.AstType)]) : i64
  (ctfe-type-layout false pools layouts ty))

(define (ctfe-type-align-with-pools
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [ty : (& ast.AstType)]) : i64
  (ctfe-type-layout true pools layouts ty))

(define (ctfe-layout-query-value-with-pools
  [pools : ast.AstNodePoolContext]
  [name : String]
  [layouts : (& CtfeLayoutInfoList)]
  [ty : (& ast.AstType)]) : i64
  (ctfe-type-layout (not (string.eq name "size-of")) pools layouts ty))

;; Representation authority over (:opaque) aggregates (#8735). Outside the
;; module family of an opaque struct or enum, comptime code may name the type
;; (`type-kind`, `type-nominal-name`, `type-nominal-module`, `type-key`), but
;; layout queries and field or variant reflection fail with E0221, whether the
;; query's operand is written or derived from an allowed type, such as the
;; `reference-element-type` of `(& a T)`.
(define (ctfe-opaque-foreign-info?
  [env : (& env CtfeEnv)]
  [info : (& CtfeReflectInfo)]) : bool
  (and
    (match info
      [(or (Struct _ _ _ _ _ _ markers) (Enum _ _ _ _ _ _ markers))
        (!= (bit-and markers 2) 0)])
    (ctfe-foreign-info? env info)))

(define (ctfe-foreign-info?
  [env : (& env CtfeEnv)]
  [info : (& CtfeReflectInfo)]) : bool
  (let
    [view : CtfeEnv (deref env)]
    [authority : CtfeRepresentation
      (__tl-project-field (ctfe-env-metadata-read view.metadata) representation)]
    [nominal-module : i64 (ctfe-reflect-info-nominal-module-id info)]
    [def-module : i64
      (if (< nominal-module 0)
        cbi.compiler-builtin-id-fix-empty
        nominal-module)]
    (and
      (not (= authority.module (ctfe-representation-unchecked)))
      (or
        (not (ctfe-module-in-family? authority.module def-module))
        (and
          (not (= authority.provider (ctfe-provider-admitted)))
          (or
            (= authority.provider -1)
            (not
              (=
                authority.provider
                (ctfe_key_map.get-value-or
                  (& authority.module-providers)
                  def-module
                  -1)))))))))

;; The display name of the foreign opaque aggregate TY is or holds by value as
;; a tuple or array element, else "".
(define (ctfe-opaque-foreign-by-value-name
  [env : (& env CtfeEnv)]
  [ty : (& ast.AstType)]) : String
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    (match ty
      [(or (Struct _) (StructArgs _ _) (Enum _) (EnumArgs _ _) (Var _)
           (VarArgs _ _))
        (match (ctfe-reflect-info-for-type-with-pools
          pools
          (& (ctfe-env-reflections env))
          ty)
          [(Some info)
            (if (ctfe-opaque-foreign-info? env (& info))
              (match info
                [(or (Struct _ module name _ _ _ _)
                     (Enum _ module name _ _ _ _))
                  (if (= (string.string-length module) 0)
                    name
                    (str_cat.str-cat module "/" name))])
              "")]
          [(None) ""])]
      [(Tuple elems)
        (let
          [found : String ""]
          [index : i64 0]
          (while (and
            (= (string.string-length found) 0)
            (<
              index
              (ast.ast-type-list-store-len
                (ast.ast-node-pool-context-type-segment-bases (& pools))
                elems)))
            (set!
              found
              (ctfe-opaque-foreign-by-value-name
                env
                (&
                  (ast.ast-node-pool-context-type-get
                    pools
                    (ast.ast-type-list-get
                      (& (ast.ast-node-pool-context-type-list pools elems))
                      index
                      (ast.ast-type-id-fallback))))))
            (+= index 1))
          found)]
      [(or (Array elem _) (Region _ elem) (Invalidate _ elem))
        (ctfe-opaque-foreign-by-value-name
          env
          (& (ast.ast-node-pool-context-type-get pools elem)))]
      [_ ""])))

;; Ok, or the E0221 failure of the representation query QUERY on TY at EXPR.
(define (ctfe-opaque-representation-ok
  [env : (& env CtfeEnv)]
  [query : String]
  [ty : (& ast.AstType)]
  [expr : (& ast.AstExpr)]) : ResultCtfeUnit
  (let
    [name : String (ctfe-opaque-foreign-by-value-name env ty)]
    (if (= (string.string-length name) 0)
      ResultCtfeUnit.Ok
      (ResultCtfeUnit.Err
        (ctfe-evaluation-error
          expr
          (cdiag.compiler-diagnostic-typecheck-tagged
            (OpaqueRepresentation)
            (str_cat.str-cat
              "typecheck: "
              query
              " cannot reach the representation of the opaque type "
              name
              " outside its module family")))))))

;; Whether the reflection query NAME reads a struct's or enum's representation.
(define (ctfe-representation-reflection? [name : (& name str)]) : bool
  (or
    (ctfe-struct-field-reflection? name)
    (string.eq name "type-declared-align")
    (string.eq name "enum-variant-count")
    (string.eq name "enum-variant-name")
    (string.eq name "enum-variant-payload-count")
    (string.eq name "enum-variant-payload-type")))

;; Evaluate `(size-of (type T))` / `(align-of (type T))` to an `i64` in comptime.
(define (ctfe-eval-size-align-query
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg-id : i64 (ast.ast-expr-list-get args 0 0)]
      [arg : ast.AstExpr (ctfe-ast-get (& env) arg-id)]
      (match (compiler-ctfe-eval-id arg-id (& env) fuel)
        [(Err d) (Err d)]
        [(Ok value arg-fuel)
          (match value
            [(Type ty)
              (let
                [_
                  (try
                    (ctfe-opaque-representation-ok
                      (& env)
                      (string.copy name)
                      (& ty)
                      (& arg)))]
                [answer : i64
                  (ctfe-layout-query-value-with-pools
                    (ctfe-env-pools env)
                    (string.copy name)
                    (& (ctfe-env-layouts env))
                    (& ty))]
                ;; Anchor an unknown type at the type operand: in a
                ;; transformer body the query node itself carries no span.
                (when
                  (= answer ctfe-array-size-out-of-range)
                  (return
                    (ctfe-eval-error-id
                      (& (ctfe-env-pools (& env)))
                      arg-id
                      "fixed array byte size exceeds the supported layout range")))
                (if (< answer 0)
                  (ctfe-eval-error-id
                    (& (ctfe-env-pools (& env)))
                    arg-id
                    (str_cat.str-cat name " expects a known type argument"))
                  (Ok (I64 answer) arg-fuel)))]
            [_
              (ctfe-eval-error
                expr
                (str_cat.str-cat name " expects a type argument"))])]))
    (ctfe-eval-error
      expr
      (str_cat.str-cat name " expects exactly one type argument"))))

(define (ctfe-offset-field-name
  [expr : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]) : CtfeMaybeFieldName
  (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools env)) expr)
    [(Var name)
      (Some (ctfe-name-spelling-id (ctfe-env-structural-session env) name))]
    [_ (None)]))

(define (ctfe-layout-info-for-type-with-pools
  [pools : ast.AstNodePoolContext]
  [layouts : (& CtfeLayoutInfoList)]
  [ty : (& ast.AstType)]) : CtfeMaybeLayoutInfo
  (match (ctfe-type-beneath-qualifiers pools ty)
    [(or (Struct name) (StructArgs name _) (Enum name) (EnumArgs name _)
         (Var name))
      (ctfe-layout-info-lookup-name-id layouts name)]
    [_ (None)]))

;; Evaluate `(offset-of (type Struct) field)` to the field byte offset.
;; The field name is intentionally syntactic: a bare variable names the field
;; and is not resolved as a runtime/comptime variable.
(define (ctfe-eval-offset-from-layout
  [field-name-id : i64]
  [info : (& CtfeLayoutInfo)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match info
    [(Info _ repr-c? size _ fields)
      (if repr-c?
        (let
          [offset : i64 (ctfe-layout-field-offset-id fields field-name-id)]
          (cond
            [(>= offset 0) (Ok (I64 offset) fuel)]
            ;; An unknown layout records only its leading known fields.
            [(< size 0)
              (ctfe-eval-error expr "offset-of expects a known type argument")]
            [else
              (ctfe-eval-error
                expr
                (str_cat.str-cat
                  "offset-of unknown field "
                  (ci.intern-str field-name-id)))]))
        (ctfe-eval-error expr "offset-of requires struct layout type"))]))

(define (ctfe-opaque-field-diagnostic [expr : (& ast.AstExpr)]) : cdiag.CompilerDiagnostic
  (ctfe-diagnostic-at-expr
    (ComptimeEvaluation)
    expr
    (cdiag.compiler-diagnostic-typecheck-tagged
      (OpaqueRepresentation)
      "typecheck: cannot reflect an opaque field outside its module family")))

;; An indexed query selects a declaration slot. offset-of selects it by name.
(define (ctfe-field-reflection-ok
  [env : (& CtfeEnv)]
  [ty : (& ast.AstType)]
  [index : i64]
  [name-id : i64]
  [expr : (& ast.AstExpr)]) : ResultCtfeUnit
  (match (ctfe-reflect-info-for-type-with-pools
    (ctfe-env-pools env)
    (& (ctfe-env-reflections env))
    ty)
    [(Some info)
      (match (& info)
        [(Struct _ _ _ _ _ fields _)
          (let
            [hidden? : bool
              (if (>= name-id 0)
                (any? [i (iterator.range 0 fields.len)]
                  (match (& (array-ref fields.slots i))
                    [(Field name _ opaque?) (and opaque? (= name name-id))]))
                (and
                  (>= index 0)
                  (< index fields.len)
                  (match (& (array-ref fields.slots index))
                    [(Field _ _ opaque?) opaque?])))]
            (if (and hidden? (ctfe-foreign-info? env (& info)))
              (Err (box (ctfe-opaque-field-diagnostic expr)))
              Ok))]
        [_ Ok])]
    [(None) Ok]))

(define (ctfe-eval-offset-from-type
  [ty : (& ast.AstType)]
  [field-name-id : i64]
  [type-arg : (& ast.AstExpr)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (let
    [_ (try (ctfe-opaque-representation-ok (& env) "offset-of" ty type-arg))]
    [_ (try (ctfe-field-reflection-ok (& env) ty -1 field-name-id type-arg))]
    (ctfe-eval-offset-from-layout-type ty field-name-id type-arg expr env fuel)))

(define (ctfe-eval-offset-from-layout-type
  [ty : (& ast.AstType)]
  [field-name-id : i64]
  [type-arg : (& ast.AstExpr)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (ctfe-layout-info-for-type-with-pools
    (ctfe-env-pools env)
    (& (ctfe-env-layouts env))
    ty)
    [(Some info)
      (ctfe-eval-offset-from-layout field-name-id (& info) expr fuel)]
    [(None) (ctfe-eval-error type-arg "offset-of requires struct layout type")]))

(define (ctfe-eval-offset-value
  [value : (& CompilerCtfeValue)]
  [type-arg : (& ast.AstExpr)]
  [field-arg : (& ast.AstExpr)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match value
    [(Type ty)
      (match (ctfe-offset-field-name field-arg env)
        [(Some field-name-id)
          (ctfe-eval-offset-from-type
            (& ty)
            field-name-id
            type-arg
            expr
            env
            fuel)]
        [(None) (ctfe-eval-error expr "offset-of expects a field name")])]
    [_
      (ctfe-eval-error
        expr
        (cdiag.compiler-diagnostic-typecheck-tagged
          (ArityMismatch)
          "offset-of expects a type argument"))]))

(define (ctfe-eval-offset-query
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [type-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [field-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& type-arg) env fuel)
        [(Err d) (Err d)]
        [(Ok value arg-fuel)
          (ctfe-eval-offset-value
            (& value)
            (& type-arg)
            (& field-arg)
            expr
            env
            arg-fuel)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "offset-of expects exactly one type argument and one field name"))))

(define (ctfe-reflection-requires [name : String] [kind : String]) : CtfeBuilt
  (Err (str_cat.str-cat name " requires " kind)))

(define (ctfe-reflection-type-result
  [name : String]
  [lookup : ResultCtfeTypeLookup]) : CtfeBuilt
  (match lookup
    [(Ok ty) (Ok (Type ty))]
    [(Err message) (Err (str_cat.str-cat name " " message))]))

(define (ctfe-reflect-info-cleanup [info : CtfeReflectInfo]) : CtfeReflectCleanup
  (match info
    [(Struct _ _ _ _ cleanup _ _) cleanup]
    [(Enum _ _ _ _ cleanup _ _) cleanup]))

(define (ctfe-struct-field-reflection? [name : (& name str)]) : bool
  (or
    (string.eq name "struct-field-count")
    (string.eq name "struct-field-name")
    (string.eq name "struct-field-type")
    (string.eq name "struct-field-declared-align")))

;; The reflection queries answered from a nominal type's declaration metadata.
(define (ctfe-nominal-reflection
  [name : String]
  [pools : ast.AstNodePoolContext]
  [infos : (& CtfeReflectInfoList)]
  [session : cis.InternStructuralSessionHandle]
  [found : (& CtfeMaybeReflectInfo)]
  [index : i64]
  [second-index : i64]) : CtfeBuilt
  (match found
    [(None)
      (cond
        [(string.eq name "type-cleanup-owning?") (Ok (Bool false))]
        ;; Only a `(:repr c)` struct can declare an alignment.
        [(string.eq name "type-declared-align") (Ok (I64 0))]
        [(string.eq name "type-cleanup-function")
          (ctfe-reflection-requires name "cleanup-owning type")]
        [(or
            (string.eq name "type-nominal-module")
            (string.eq name "type-nominal-name"))
          (ctfe-reflection-requires name "struct or enum type")]
        [(ctfe-struct-field-reflection? name)
          (ctfe-reflection-requires name "struct type")]
        [else (ctfe-reflection-requires name "enum type")])]
    [(Some info)
      (cond
        [(string.eq name "type-declared-align")
          (Ok
            (I64
              (match info
                [(Struct _ _ _ canonical-id _ _ _)
                  (ctfe-reflect-declared-align infos canonical-id -1)]
                [(Enum _ _ _ _ _ _ _) 0])))]
        [(string.eq name "type-cleanup-owning?")
          (Ok
            (Bool
              (match (ctfe-reflect-info-cleanup (clone-ctfe-reflect-info info))
                [(No) false]
                [(Fn _ _) true])))]
        [(string.eq name "type-cleanup-function")
          (match (ctfe-reflect-info-cleanup (clone-ctfe-reflect-info info))
            [(Fn cleanup-name cleanup-name-id)
              (Ok
                (if (ctfe-root-module-id?
                  (ctfe-reflect-info-nominal-module-id info))
                  (Name
                    cleanup-name
                    (ctfe-reflected-root-reference-id session cleanup-name-id))
                  (Name
                    cleanup-name
                    (cis.intern-macro-global-identity-raw
                      (cis.intern-structural-session-macro-global-identity
                        session
                        cis.InternMacroGlobalRole.Context
                        (ctfe-reflect-info-nominal-module-id info)
                        cleanup-name-id)))))]
            [(No) (ctfe-reflection-requires name "cleanup-owning type")])]
        [(string.eq name "type-nominal-module")
          (Ok
            (if (ctfe-root-module-id?
              (ctfe-reflect-info-nominal-module-id info))
              (Name "" (ctfe-root-owner-authority-id session))
              (ctfe-name-value-for-session
                session
                (ctfe-reflect-info-nominal-module-id info))))]
        [(string.eq name "type-nominal-name")
          (Ok
            (ctfe-name-value-for-session
              session
              (ctfe-reflect-info-nominal-name-id info)))]
        [(ctfe-struct-field-reflection? name)
          (match info
            [(Struct _ _ _ canonical-id _ fields _)
              (cond
                [(string.eq name "struct-field-declared-align")
                  (if (or (< index 0) (>= index fields.len))
                    (Err (str_cat.str-cat name " index out of range"))
                    (Ok
                      (I64
                        (ctfe-reflect-declared-align infos canonical-id index))))]
                [(string.eq name "struct-field-count") (Ok (I64 fields.len))]
                [(string.eq name "struct-field-name")
                  (match (ctfe-reflect-field-name-at fields index)
                    [(Ok field-name)
                      (Ok (ctfe-name-value-for-session session field-name))]
                    [(Err message) (Err (str_cat.str-cat name " " message))])]
                [else
                  (ctfe-reflection-type-result
                    name
                    (ctfe-reflect-field-type-at
                      fields
                      pools
                      (&
                        (ctfe-reflect-info-list-in-scope
                          (owned_view.compiler-owned-reference-shared-view
                            infos)
                          (ctfe-reflect-canonical-module-id canonical-id)))
                      index))])]
            [_ (ctfe-reflection-requires name "struct type")])]
        [else
          (match info
            [(Enum _ _ _ canonical-id _ variants _)
              (cond
                [(string.eq name "enum-variant-count") (Ok (I64 variants.len))]
                [(string.eq name "enum-variant-name")
                  (match (ctfe-reflect-variant-name-at variants index)
                    [(Ok variant-name)
                      (Ok (ctfe-name-value-for-session session variant-name))]
                    [(Err message) (Err (str_cat.str-cat name " " message))])]
                [else
                  (match (ctfe-reflect-variant-payloads-at variants index)
                    [(Ok payloads)
                      (if (string.eq name "enum-variant-payload-count")
                        (Ok (I64 (ast.ast-type-list-len (& payloads))))
                        (ctfe-reflection-type-result
                          name
                          (ctfe-type-list-ref-with-pools
                            (& payloads)
                            pools
                            (&
                              (ctfe-reflect-info-list-in-scope
                                (owned_view.compiler-owned-reference-shared-view
                                  infos)
                                (ctfe-reflect-canonical-module-id canonical-id)))
                            second-index)))]
                    [(Err message) (Err (str_cat.str-cat name " " message))])])]
            [_ (ctfe-reflection-requires name "enum type")])])]))

;; One type reflection query, named by its builtin, over an evaluated type and
;; the index operands of the indexed queries (`struct-field-name` and the
;; like; `enum-variant-payload-type` takes two).
(define (ctfe-type-reflection
  [name : String]
  [pools : ast.AstNodePoolContext]
  [infos : (& CtfeReflectInfoList)]
  [session : cis.InternStructuralSessionHandle]
  [ty : (& ast.AstType)]
  [index : i64]
  [second-index : i64]) : CtfeBuilt
  (cond
    [(string.eq name "type-info")
      (Ok (TypeInfo (ctfe-reflect-resolve-type pools infos ty)))]
    [(string.eq name "type-kind")
      (Ok
        (ctfe-generated-string-value
          (ctfe-type-kind-with-reflections-and-pools pools infos ty)))]
    [(string.eq name "type-key")
      (Ok
        (ctfe-generated-string-value
          (ctfe-type-key-with-reflections-and-pools session pools infos ty)))]
    [else
      (ctfe-type-reflection-beneath-qualifiers
        name
        pools
        infos
        session
        (& (ctfe-type-beneath-qualifiers pools ty))
        index
        second-index)]))

;; The structural and nominal queries describe the type beneath its outer
;; lifetime qualifiers, as struct field reflection always has.
(define (ctfe-type-reflection-beneath-qualifiers
  [name : String]
  [pools : ast.AstNodePoolContext]
  [infos : (& CtfeReflectInfoList)]
  [session : cis.InternStructuralSessionHandle]
  [ty : (& ast.AstType)]
  [index : i64]
  [second-index : i64]) : CtfeBuilt
  (cond
    [(or
        (string.eq name "tuple-element-count")
        (string.eq name "tuple-element-type"))
      (match (ctfe-reflect-resolve-type pools infos ty)
        [(Tuple elems)
          (if (string.eq name "tuple-element-count")
            (Ok
              (I64
                (ast.ast-type-list-store-len
                  (ast.ast-node-pool-context-type-segment-bases (& pools))
                  elems)))
            (ctfe-reflection-type-result
              name
              (ctfe-type-list-ref-with-pools
                (& (ast.ast-node-pool-context-type-list pools elems))
                pools
                infos
                index)))]
        [_ (ctfe-reflection-requires name "tuple type")])]
    [(string.eq name "array-element-type")
      (match ty
        [(Array elem _)
          (Ok (Type (ast.ast-node-pool-context-type-get pools elem)))]
        [(DynArray elem)
          (Ok (Type (ast.ast-node-pool-context-type-get pools elem)))]
        [(Slice elem)
          (Ok (Type (ast.ast-node-pool-context-type-get pools elem)))]
        [_ (ctfe-reflection-requires name "array type")])]
    [(string.eq name "box-element-type")
      (match ty
        [(Box elem) (Ok (Type (ast.ast-node-pool-context-type-get pools elem)))]
        [_ (ctfe-reflection-requires name "box type")])]
    [(string.eq name "reference-element-type")
      (match ty
        [(or (Ref _ elem) (MutRef _ elem))
          (Ok (Type (ast.ast-node-pool-context-type-get pools elem)))]
        [_ (ctfe-reflection-requires name "reference type")])]
    [(string.eq name "array-length")
      (match ty
        [(Array _ count) (Ok (I64 count))]
        [_ (ctfe-reflection-requires name "fixed array type")])]
    [(string.eq name "array-dynamic?")
      (match ty
        [(Array _ _) (Ok (Bool false))]
        [(DynArray _) (Ok (Bool true))]
        [_ (ctfe-reflection-requires name "array type")])]
    [(or
        (string.eq name "function-param-count")
        (string.eq name "function-return-type")
        (string.eq name "function-param-type"))
      (match ty
        [(Func params ret)
          (cond
            [(string.eq name "function-param-count")
              (Ok
                (I64
                  (ast.ast-type-list-store-len
                    (ast.ast-node-pool-context-type-segment-bases (& pools))
                    params)))]
            [(string.eq name "function-return-type")
              (Ok (Type (ast.ast-node-pool-context-type-get pools ret)))]
            [else
              (ctfe-reflection-type-result
                name
                (ctfe-type-list-ref-with-pools
                  (& (ast.ast-node-pool-context-type-list pools params))
                  pools
                  infos
                  index))])]
        [_ (ctfe-reflection-requires name "function type")])]
    [else
      (let
        [found : CtfeMaybeReflectInfo
          (ctfe-reflect-info-for-type-with-pools pools infos ty)]
        (ctfe-nominal-reflection
          name
          pools
          infos
          session
          (& found)
          index
          second-index))]))

(define (ctfe-type-reflection-representation-ok
  [name : (& name str)]
  [ty : (& ast.AstType)]
  [index : i64]
  [expr : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]) : ResultCtfeUnit
  (let
    [_
      (try
        (if (ctfe-representation-reflection? name)
          (ctfe-opaque-representation-ok env (string.copy name) ty expr)
          ResultCtfeUnit.Ok))]
    (if (and
      (ctfe-struct-field-reflection? name)
      (not (string.eq name "struct-field-count")))
      (ctfe-field-reflection-ok env ty index -1 expr)
      ResultCtfeUnit.Ok)))

(define (ctfe-eval-type-reflection-at
  [name : String]
  [ty : (& ast.AstType)]
  [index : i64]
  [second-index : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (let
    [_
      (try
        (ctfe-type-reflection-representation-ok (& name) ty index expr (& env)))]
    (ctfe-eval-type-reflection-built name ty index second-index expr env fuel)))

(define (ctfe-eval-type-reflection-built
  [name : String]
  [ty : (& ast.AstType)]
  [index : i64]
  [second-index : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (ctfe-built-result
    (ctfe-type-reflection
      name
      (ctfe-env-pools env)
      (& (ctfe-env-reflections env))
      (ctfe-env-structural-session env)
      ty
      index
      second-index)
    expr
    fuel))

(define (ctfe-eval-one-type-reflection
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (match (ctfe-eval-type-arg
      (& (ctfe-expr-arg args 0 env))
      expr
      env
      fuel
      (string.copy name))
      [(Err d) (Err d)]
      [(Ok ty arg-fuel)
        (ctfe-eval-type-reflection-at name (& ty) 0 0 expr env arg-fuel)])
    (ctfe-eval-error
      expr
      (str_cat.str-cat name " expects exactly one type argument"))))

;; The indexed queries take one i64 index after the type, and
;; enum-variant-payload-type a variant index and a payload index.
(define (ctfe-eval-indexed-type-reflection
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (let
    [payload? : bool (string.eq name "enum-variant-payload-type")]
    (if (=
      args.len
      (if payload?
        3
        2))
      (match (ctfe-eval-type-arg
        (& (ctfe-expr-arg args 0 env))
        expr
        env
        fuel
        (string.copy name))
        [(Err d) (Err d)]
        [(Ok ty type-fuel)
          (let
            [first
              (try
                (ctfe-eval-i64-arg
                  (& (ctfe-expr-arg args 1 env))
                  expr
                  env
                  type-fuel
                  (string.copy name)))]
            (if payload?
              (let
                [second
                  (try
                    (ctfe-eval-i64-arg
                      (& (ctfe-expr-arg args 2 env))
                      expr
                      env
                      first.fuel
                      (string.copy name)))]
                (ctfe-eval-type-reflection-at
                  name
                  (& ty)
                  first.value
                  second.value
                  expr
                  env
                  second.fuel))
              (ctfe-eval-type-reflection-at
                name
                (& ty)
                first.value
                0
                expr
                env
                first.fuel)))])
      (ctfe-eval-error
        expr
        (if payload?
          "enum-variant-payload-type expects exactly one type argument, one variant index, and one payload index"
          (str_cat.str-cat
            name
            " expects exactly one type argument and one index"))))))

(define (ctfe-eval-reflection-query
  [name : String]
  [name-id : i64]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (let
    [_ctfe-builtin-refresh : unit (ctfe-builtin-refresh!)]
    (cond
      [(ctfe-builtin-reflection-primary-id? name-id)
        (ctfe-eval-one-type-reflection name args expr env fuel)]
      [(ctfe-builtin-reflection-secondary-id? name-id)
        (ctfe-eval-indexed-type-reflection name args expr env fuel)]
      [else (ctfe-unsupported-form expr)])))

(define (ctfe-eval-string-eq-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [left : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [right : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-string-arg (& left) expr env fuel (string.copy name))
        [(Err d) (Err d)]
        [(Ok l _ left-fuel)
          (match (ctfe-eval-string-arg (& right) expr env left-fuel name)
            [(Err d) (Err d)]
            [(Ok r _ right-fuel) (Ok (Bool (string.eq l r)) right-fuel)])]))
    (ctfe-eval-error expr "string-eq expects two strings")))

(define (ctfe-eval-string-append-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [left : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [right : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-string-arg (& left) expr env fuel (string.copy name))
        [(Err d) (Err d)]
        [(Ok l left-id left-fuel)
          (match (ctfe-eval-string-arg (& right) expr env left-fuel name)
            [(Err d) (Err d)]
            [(Ok r right-id right-fuel)
              (Ok
                (ctfe-generated-string-append-value
                  (& l)
                  left-id
                  (& r)
                  right-id)
                right-fuel)])]))
    (ctfe-eval-error expr "string-append expects two strings")))

;; `comptime.string-slice` is the bounded byte-range operation needed by
;; literal-parsing macros. It operates only on comptime strings, never on a
;; runtime String value.
(define (ctfe-eval-comptime-string-slice-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 3)
    (let
      [text-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [start-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [len-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      (match (ctfe-eval-string-arg (& text-arg) expr env fuel "string-slice")
        [(Err d) (Err d)]
        [(Ok text _ text-fuel)
          (let
            [start-value
              (try
                (ctfe-eval-i64-arg
                  (& start-arg)
                  expr
                  env
                  text-fuel
                  "string-slice"))]
            [len-value
              (try
                (ctfe-eval-i64-arg
                  (& len-arg)
                  expr
                  env
                  start-value.fuel
                  "string-slice"))]
            [start : i64 start-value.value]
            [len : i64 len-value.value]
            [text-len : i64 (string.string-length text)]
            (if (or
              (< start 0)
              (< len 0)
              (> start text-len)
              (> len (- text-len start)))
              (ctfe-eval-error expr "string-slice range out of bounds")
              (Ok
                (ctfe-generated-string-value (string.substring text start len))
                len-value.fuel)))]))
    (ctfe-eval-error expr "string-slice expects a string, start, and length")))

(define (ctfe-eval-string-length-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (ctfe-eval-string-arg (& arg) expr env fuel name)
        [(Err d) (Err d)]
        [(Ok text _ arg-fuel) (Ok (I64 (string.string-length text)) arg-fuel)]))
    (ctfe-eval-error expr "string-length expects one string")))

(define (ctfe-eval-string-ref-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [text : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [index : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-string-arg (& text) expr env fuel (string.copy name))
        [(Err d) (Err d)]
        [(Ok s _ text-fuel)
          (ctfe-eval-string-ref-index (& s) (& index) expr env text-fuel name)]))
    (ctfe-eval-error expr "string-ref expects a string and index")))

(define (ctfe-eval-string-ref-index
  [text : (& str)]
  [index-expr : (& ast.AstExpr)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [name : String]) : ResultCtfe
  (let
    [index-arg-value (try (ctfe-eval-i64-arg index-expr origin env fuel name))]
    (if (or
      (< index-arg-value.value 0)
      (>= index-arg-value.value (string.string-length text)))
      (ctfe-eval-error origin "string-ref index out of bounds")
      (Ok
        (Char (string.string-ref text index-arg-value.value))
        index-arg-value.fuel))))

(define (ctfe-eval-string-to-int-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (ctfe-eval-string-arg (& arg) expr env fuel name)
        [(Err d) (Err d)]
        [(Ok text _ arg-fuel) (Ok (I64 (string.>int text)) arg-fuel)]))
    (ctfe-eval-error expr "string.>int expects one string")))

(define (ctfe-eval-int-to-string-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [arg-value
        (try (ctfe-eval-i64-arg (& arg) expr env fuel "string.int->string"))]
      (Ok
        (ctfe-generated-string-value (string.int->string arg-value.value))
        arg-value.fuel))
    (ctfe-eval-error expr "string.int->string expects one i64")))

;; User-facing stdlib.comptime helpers. Constructors, dense sequence helpers,
;; and provenance-sensitive reflection helpers remain CTFE bridge calls while
;; CTFE lacks general stdlib function calls and syntax values still carry
;; compiler-owned provenance/type metadata. Simple public inspectors are routed
;; through source-shaped match bodies below so their behavior follows the
;; ordinary stdlib.comptime definitions.
(define (ctfe-stdlib-string-helper-name? [name : (& name str)] [base : String]) : bool
  (and
    (ctfe-string-has-module-separator? (string.copy name))
    (or
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "string."
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "string/"
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "stdlib.string."
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "stdlib.string/"
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "stdlib/string."
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "stdlib/string/"
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "stdlib/string.tl."
        (string.copy base))
      (ctfe-string-eq-after-prefix?
        (string.copy name)
        "stdlib/string.tl/"
        (string.copy base))
      (ctfe-string-suffix-with-prefix?
        (string.copy name)
        "/stdlib/string.tl."
        (string.copy base))
      (ctfe-string-suffix-with-prefix?
        (string.copy name)
        "/stdlib/string.tl/"
        base))))

(define (ctfe-comptime-helper-base-after-prefix
  [name : String]
  [prefix : String]) : String
  (string.substring
    name
    (ctfe-private-string-length prefix)
    (- (ctfe-private-string-length name) (ctfe-private-string-length prefix))))

(define (ctfe-comptime-helper-lookup-name [name : String]) : String
  (cond
    [(ctfe-string-prefix? (string.copy name) "comptime.")
      (ctfe-comptime-helper-base-after-prefix name "comptime.")]
    [(ctfe-string-prefix? (string.copy name) "comptime/")
      (ctfe-comptime-helper-base-after-prefix name "comptime/")]
    [(ctfe-string-prefix? (string.copy name) "stdlib.comptime.")
      (ctfe-comptime-helper-base-after-prefix name "stdlib.comptime.")]
    [(ctfe-string-prefix? (string.copy name) "stdlib.comptime/")
      (ctfe-comptime-helper-base-after-prefix name "stdlib.comptime/")]
    [(ctfe-string-prefix? (string.copy name) "stdlib/comptime.")
      (ctfe-comptime-helper-base-after-prefix name "stdlib/comptime.")]
    [(ctfe-string-prefix? (string.copy name) "stdlib/comptime/")
      (ctfe-comptime-helper-base-after-prefix name "stdlib/comptime/")]
    [else name]))

(define (ctfe-comptime-error-helper-name? [name : String]) : bool
  (and
    (ctfe-string-has-module-separator? (string.copy name))
    (string.eq (ctfe-comptime-helper-lookup-name name) "error")))

(define (ctfe-string-eq-helper-name-id? [name : (& str)] [name-id : i64]) : bool
  (or
    (ctfe-builtin-id-any3?
      name-id
      (ctfe-builtin "__tl_string_eq")
      (ctfe-builtin "string-eq")
      (ctfe-builtin "string=?"))
    (ctfe-stdlib-string-helper-name? name "eq")
    (ctfe-stdlib-string-helper-name? name "string-eq")
    (ctfe-stdlib-string-helper-name? name "string=?")))

(define (ctfe-string-length-helper-name-id? [name : (& str)] [name-id : i64]) : bool
  (or
    (ctfe-builtin-string-length-id? name-id)
    (ctfe-stdlib-string-helper-name? name "string-length")))

(define (ctfe-string-ref-helper-name-id? [name : (& str)] [name-id : i64]) : bool
  (or
    (ctfe-builtin-string-ref-id? name-id)
    (ctfe-stdlib-string-helper-name? name "string-ref")
    (ctfe-stdlib-string-helper-name? name "char-at")))

(define (ctfe-string-to-int-helper-name-id? [name : (& str)] [name-id : i64]) : bool
  (or
    (ctfe-builtin-id-any2?
      name-id
      (ctfe-builtin "__tl_string_to_int")
      (ctfe-builtin ">int"))
    (ctfe-stdlib-string-helper-name? name ">int")))

;; Names recognized as comptime helper/accessor calls. `expr-list-length` and
;; `expr-list-nth` (and their clause/binding-clause variants) are handled by the
;; direct builtins in `ctfe-eval-call`. They stay listed here so the typechecker
;; recognizes them as comptime syntax operations. The list-like `empty?`/head/
;; tail operations were removed in favor of `length`/`nth` indexed access.
(define (ctfe-comptime-helper-leaf-id [name-id : i64]) : i64
  (if (not (ci.intern-renderable-id? name-id))
    name-id
    (let
      [base-id : i64
        (if (ci.intern-qualified? name-id)
          (ci.intern-qualified-base-id name-id)
          name-id)]
      [dotted-id : i64 (ci.intern-dotted-final-id base-id)]
      (if (>= dotted-id 0)
        dotted-id
        base-id))))

(define (ctfe-comptime-helper-call-name-id [name-id : i64]) : i64
  (ctfe-builtin-refresh!)
  (let
    [leaf-id : i64 (ctfe-comptime-helper-leaf-id name-id)]
    (cond
      [(= leaf-id (ctfe-builtin "append")) (ctfe-builtin "string-append")]
      [(= leaf-id (ctfe-builtin "concat")) (ctfe-builtin "string-concat")]
      [(= leaf-id (ctfe-builtin ">int")) (ctfe-builtin ">int")]
      ;; Only comptime-qualified `error` aliases comptime-error. Keep this
      ;; uncommon ambiguity on the spelling path instead of slowing every
      ;; helper lookup.
      [(= leaf-id (ctfe-builtin "error"))
        (if (ctfe-comptime-error-helper-name? (ci.intern-str name-id))
          (ctfe-builtin "comptime-error")
          leaf-id)]
      [else leaf-id])))

(define (ctfe-eval-comptime-error-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64])
  (:cold) : ResultCtfe
  (if (= args.len 1)
    (let
      [message-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (ctfe-eval-string-arg
        (& message-arg)
        expr
        env
        fuel
        "comptime-error")
        [(Ok message _ _next-fuel)
          (Err
            (box (ctfe-diagnostic-at-expr (ComptimeAuthorError) expr message)))]
        [(Err d) (Err d)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "comptime-error expects exactly one arg"))))

(defenum CtfeSyntaxLeaf
  (BoolLeaf)
  (SpliceLeaf)
  (IntLeaf)
  (StringLeaf)
  (BinaryDataLeaf))

(define (ctfe-eval-syntax-leaf
  [kind : CtfeSyntaxLeaf]
  [value : CompilerCtfeValue]
  [env : CtfeEnv]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (ctfe-eval-error
    expr
    (match kind
      [(BoolLeaf)
        (match value
          [(Bool b)
            (return
              (Ok
                (ctfe-syntax-expr-push env (& (Literal (Bool b))) (Bool))
                fuel))]
          [_ unit])
        "expr-bool expects bool"]
      [(SpliceLeaf)
        (match (& value)
          [(or (Expr _ _) (CapturedExpr _ _ _)) (return (Ok value fuel))]
          [_ unit])
        "expr-splice expects Expr"]
      [(IntLeaf)
        (match value
          [(I64 n)
            (return
              (Ok
                (ctfe-syntax-expr-push
                  env
                  (& (Literal (ast.ast-lit-int n)))
                  (I64))
                fuel))]
          [_ unit])
        "expr-int expects i64"]
      [(StringLeaf)
        (match (ctfe-value-string-literal-id
          (ctfe-env-structural-session env)
          (& value))
          [(Some id)
            (return
              (Ok
                (ctfe-syntax-expr-push env (& (Literal (String id))) (String))
                fuel))]
          [(None) unit])
        "expr-string expects String"]
      [(BinaryDataLeaf)
        (match value
          [(String bytes _)
            (return
              (Ok
                (ctfe-syntax-expr-push
                  env
                  (& (BinaryData bytes))
                  (ast.ast-ty-dyn-array-with-pools
                    (ctfe-env-pools env)
                    (& (U8))))
                fuel))]
          [_ unit])
        "expr-binary-data expects String"])))

(define (ctfe-eval-syntax-leaf-call
  [kind : CtfeSyntaxLeaf]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (match (match kind
      [(IntLeaf) (ctfe-eval-i64-param (& (ctfe-expr-arg args 0 env)) env fuel)]
      [_ (compiler-ctfe-eval (& (ctfe-expr-arg args 0 env)) env fuel)])
      [(Ok value next-fuel)
        (ctfe-eval-syntax-leaf kind value env expr next-fuel)]
      [(Err diag) (Err diag)])
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        (match kind
          [(BoolLeaf) "expr-bool expects exactly one arg"]
          [(SpliceLeaf) "expr-splice expects exactly one arg"]
          [(IntLeaf) "expr-int expects exactly one arg"]
          [(StringLeaf) "expr-string expects exactly one arg"]
          [(BinaryDataLeaf) "expr-binary-data expects exactly one arg"])))))

;; `(expr-int n)` builds an i64 literal Expr from a comptime integer, letting a
;; macro splice a computed count or index as a literal (unquote requires an Expr,
;; so a bare i64 cannot be spliced directly).
;; `(expr-string text)` builds a String literal Expr from a comptime string.
;; `(expr-binary-data bytes)` builds an opaque static private
;; `(__tl_dyn-array u8)` payload.
;; String-literal inspection intentionally uses helpers instead of growing the
;; verified public `Expr` enum. This keeps older stage0 compilers able to read
;; the declaration while exposing only the stable literal surface macros need.
(define (ctfe-expr-string-inspector-mismatch
  [extract? : bool]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (if extract?
    (ctfe-eval-error expr "expr-string-value expects a string literal Expr")
    (Ok (Bool false) fuel)))

(define (ctfe-eval-expr-string-inspector-call
  [extract? : bool]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match value
            [(String text string-id)
              (if extract?
                (Ok (String text string-id) arg-fuel)
                (Ok (Bool true) arg-fuel))]
            [(Name text name-id)
              (if extract?
                (Ok
                  (String
                    (string.copy text)
                    (ctfe-name-text-id
                      (ctfe-env-structural-session env)
                      (& text)
                      name-id))
                  arg-fuel)
                (Ok (Bool true) arg-fuel))]
            [(Expr node _)
              (match (ctfe-expr-unspan env (ctfe-ast-get env node))
                [(Literal (String string-id))
                  (if extract?
                    (Ok
                      (ctfe-source-string-value-for-session
                        (ctfe-env-structural-session env)
                        string-id)
                      arg-fuel)
                    (Ok (Bool true) arg-fuel))]
                [_ (ctfe-expr-string-inspector-mismatch extract? expr arg-fuel)])]
            [_ (ctfe-expr-string-inspector-mismatch extract? expr arg-fuel)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "expr-string inspector expects exactly one arg"))))

;; `(expr-var name)` builds a variable-reference Expr from a comptime string.
(define (ctfe-eval-expr-var-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match (ctfe-value-reference-name-id
            (ctfe-env-source-names env)
            (& value))
            [(Some name-id)
              (Ok
                (ctfe-syntax-expr-push
                  env
                  (& (Var name-id))
                  (ctfe-untyped-expr-type))
                arg-fuel)]
            [(None) (ctfe-eval-error expr "expr-var expects String")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "expr-var expects exactly one arg"))))

(define (ctfe-eval-module-name-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (ctfe-eval-string-arg (& arg) expr env fuel "module-name")
        [(Ok module module-id next-fuel)
          (Ok (String module module-id) next-fuel)]
        [(Err d) (Err d)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "module-name expects exactly one arg"))))

(define (ctfe-eval-module-export-macro-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [module-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [name-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-string-arg
        (& module-arg)
        expr
        env
        fuel
        "module-export-macro?")
        [(Ok module module-id module-fuel)
          (match (ctfe-eval-string-arg
            (& name-arg)
            expr
            env
            module-fuel
            "module-export-macro?")
            [(Ok name name-id name-fuel)
              (Ok
                (Bool
                  (or
                    (string.eq module "")
                    (ctfe-module-macro-export-id-for-state?
                      (ctfe-env-macro-state env)
                      module-id
                      name-id)))
                name-fuel)]
            [(Err d) (Err d)])]
        [(Err d) (Err d)]))
    (ctfe-eval-error expr "module-export-macro? expects exactly two args")))

;; A name reflection hands out for an entry-module definition. Its record role
;; tells it from every macro hygiene identity.
(define (ctfe-reflected-root-name-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : i64
  (cis.intern-macro-global-identity-raw
    (cis.intern-structural-session-macro-global-identity
      session
      cis.InternMacroGlobalRole.Reflected
      cbi.compiler-builtin-id-fix-empty
      name-id)))

;; A reference built from root authority denotes the declaration itself.
(define (ctfe-reflected-root-declaration-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : i64
  (set! ctfe-reflected-root-names-issued true)
  (cis.intern-macro-global-identity-raw
    (cis.intern-structural-session-macro-global-identity
      session
      cis.InternMacroGlobalRole.ReflectedDeclaration
      cbi.compiler-builtin-id-fix-empty
      name-id)))

;; Set once a program builds a reference from reflection, so hygiene tracks
;; plain binders only for programs that can need them.
(define ctfe-reflected-root-names-issued : bool
  false)

(define (ctfe-reflected-root-reference-id
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : i64
  (set! ctfe-reflected-root-names-issued true)
  (ctfe-reflected-root-name-id session name-id))

;; The reference a `""` module owner denotes. Only an authorized owner names
;; the entry module. A name with a structural syntax identity already says
;; what it refers to. Computed declaration names still need root authority.
(define (ctfe-root-reference-id
  [state : CompilerCtfeMacroState]
  [name-id : i64]
  [root-authority : bool]) : i64
  (if (and
    root-authority
    (< name-id (ci.intern-structural-key-base))
    (not (= name-id cbi.compiler-builtin-id-fix-empty)))
    (ctfe-reflected-root-declaration-id
      (compiler-ctfe-macro-state-structural-session state)
      name-id)
    name-id))

;; `type-nominal-module`'s owner value for an entry-module type. The private
;; identity is what grants root authority; syntax inspection and computed text
;; can produce an empty name, but not this one.
(define (ctfe-root-owner-authority-id
  [session : cis.InternStructuralSessionHandle]) : i64
  (ctfe-reflected-root-reference-id session cbi.compiler-builtin-id-fix-empty))

(define (ctfe-root-module-id? [module-id : i64]) : bool
  (= module-id cbi.compiler-builtin-id-fix-empty))

(define (ctfe-value-root-authority?
  [session : cis.InternStructuralSessionHandle]
  [value : (& value CompilerCtfeValue)]) : bool
  (match value
    ;; Building the token sets the flag, so only compare once one can exist.
    [(Name _ name-id)
      (and
        ctfe-reflected-root-names-issued
        (= name-id (ctfe-root-owner-authority-id session)))]
    [_ false]))

(defenum CtfeResolvedModuleValue
  (Missing)
  (Found ast.AstType bool i64 i64))

;; Resolve once for presence, signature, declaration identity and safety.
(define (ctfe-module-value-resolve
  [state : CompilerCtfeMacroState]
  [module : (& str)]
  [module-id : i64]
  [name : (& str)]
  [name-id : i64]) : CtfeResolvedModuleValue
  (let
    [resolved-module-id : i64 module-id]
    [resolved-name-id : i64 name-id]
    [found : CtfeMaybeModuleValueType
      (ctfe-module-value-type-id-for-state state module-id name-id)]
    (match (& found)
      [(Some _ _) unit]
      [(None)
        ;; Native TLCI templates hydrated from `.tli` interfaces can introduce
        ;; declaration names via `intern-source-slice` after the parse-time
        ;; `source-count` boundary. A read-only lookup bridges a computed
        ;; generated string (e.g. `"clone-" + "vec"`) to that exact slot.
        (let
          [alt-name-id : i64
            (match (ci.intern-lookup-content (string.copy name))
              [(InternLookupFound id) id]
              [(InternLookupMissing) name-id])]
          (when
            (!= alt-name-id name-id)
            (match (ctfe-module-value-type-id-for-state
              state
              module-id
              alt-name-id)
              [(Some ty unsafe?)
                (set! resolved-name-id alt-name-id)
                (set! found (Some ty unsafe?))]
              [(None) unit]))
          (match (& found)
            [(Some _ _) unit]
            [(None)
              (when
                (not (string.eq module ""))
                (let
                  [alt-module-id : i64
                    (match (ci.intern-lookup-content (string.copy module))
                      [(InternLookupFound id) id]
                      [(InternLookupMissing) module-id])]
                  (when
                    (!= alt-module-id module-id)
                    (match (ctfe-module-value-type-id-for-state
                      state
                      alt-module-id
                      alt-name-id)
                      [(Some ty unsafe?)
                        (set! resolved-module-id alt-module-id)
                        (set! resolved-name-id alt-name-id)
                        (set! found (Some ty unsafe?))]
                      [(None)
                        (when
                          (!= alt-name-id name-id)
                          (match (ctfe-module-value-type-id-for-state
                            state
                            alt-module-id
                            name-id)
                            [(Some ty unsafe?)
                              (set! resolved-module-id alt-module-id)
                              (set! found (Some ty unsafe?))]
                            [(None) unit]))]))))]))])
    (match found
      [(Some ty unsafe?) (Found ty unsafe? resolved-module-id resolved-name-id)]
      [(None) (Missing)])))

(define (ctfe-module-value-reference-node
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [module-id : i64]
  [name-id : i64]
  [root-authority : bool]) : i64
  (ast.ast-node-pool-context-expr-push
    pools
    (Var
      (if (ctfe-root-module-id? module-id)
        (ctfe-root-reference-id state name-id root-authority)
        (cis.intern-macro-global-identity-raw
          (cis.intern-structural-session-macro-global-identity
            (compiler-ctfe-macro-state-structural-session state)
            cis.InternMacroGlobalRole.Context
            module-id
            name-id))))))

;; 0 answers module-value?, 1 module-value-type, and 2 module-value-expr.
(define (ctfe-module-value
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [query-kind : i64]
  [module : String]
  [module-id : i64]
  [name : String]
  [name-id : i64]
  [root-authority : bool]) : CtfeBuilt
  (match (ctfe-module-value-resolve state (& module) module-id (& name) name-id)
    [(Found ty _ scope id)
      (Ok
        (match query-kind
          [0 (Bool true)]
          [1 (Type ty)]
          [_
            (Expr
              (ctfe-module-value-reference-node
                state
                pools
                scope
                id
                root-authority)
              (ctfe-untyped-expr-type))]))]
    [(Missing)
      (if (= query-kind 0)
        (Ok (Bool false))
        (Err
          (str_cat.str-cat
            (if (= query-kind 1)
              "module-value-type"
              "module-value-expr")
            ": module "
            module
            " does not define value "
            name)))]))

;; The leading argument must be an immutable borrow of the exact nominal
;; receiver. Binder lifetimes are checked against the actual call by typecheck.
(define (ctfe-owner-hook-matches?
  [env : CtfeEnv]
  [receiver : (& ast.AstType)]
  [signature : (& ast.AstType)]
  [tail : (& ast.AstType)]) : bool
  (match signature
    [(Func param-list result)
      (match tail
        [(Func expected-list expected-result)
          (let
            [params : ast.AstTypeList (ctfe-env-type-list env param-list)]
            [expected-params : ast.AstTypeList
              (ctfe-env-type-list env expected-list)]
            [n : i64 (ast.ast-type-list-len (& expected-params))]
            [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
            [bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
            [fallback : i64 (ast.ast-type-id-fallback)]
            (unless
              (= (ast.ast-type-list-len (& params)) (+ n 1))
              (return false))
            (match (ctfe-ty-get
              env
              (ast.ast-type-list-get (& params) 0 fallback))
              [(Ref _ target)
                (unless
                  (ast.ast-type-abi-eq-with-seg-bases?
                    bases
                    (ctfe-ty-get env target)
                    (ast.clone-ast-type receiver))
                  (return false))]
              [_ (return false)])
            (let
              [i : i64 0]
              (while (< i n)
                (let
                  [arg : ast.AstType
                    (ctfe-ty-get
                      env
                      (ast.ast-type-list-get (& params) (+ i 1) fallback))]
                  [want : ast.AstType
                    (ctfe-ty-get
                      env
                      (ast.ast-type-list-get (& expected-params) i fallback))]
                  (unless
                    (match (& arg)
                      [(MutRef _ a)
                        (match (& want)
                          [(MutRef _ b)
                            (ctfe-type-eq-in-env
                              env
                              (& (ctfe-ty-get env a))
                              (& (ctfe-ty-get env b)))]
                          [_ false])]
                      [_ (ctfe-type-eq-in-env env (& arg) (& want))])
                    (return false))
                  (+= i 1))))
            (ctfe-type-eq-in-env
              env
              (& (ctfe-ty-get env result))
              (& (ctfe-ty-get env expected-result))))]
        [_ false])]
    [_ false]))

;; The first expression is the classification. A valid hook also carries its
;; declaration reference as syntax, to be used only in direct call position.
(define (ctfe-owner-hook-result [env : CtfeEnv] [status : i64] [callee : i64]) : CtfeBuilt
  (let
    [items : ast.AstExprList (ast.ast-expr-list-new)]
    (ast.ast-expr-list-push
      (&mut items)
      (ctfe-ast-push env (Literal (ast.ast-lit-int status))))
    (when (>= callee 0) (ast.ast-expr-list-push (&mut items) callee))
    (Ok (ExprList items))))

;; A valid plain hook for a different nominal in the same owner module does
;; not compete with the selected nominal's qualified hook.
(define (ctfe-owner-hook-for-other-type?
  [env : CtfeEnv]
  [module-id : i64]
  [signature : (& ast.AstType)]
  [tail : (& ast.AstType)]) : bool
  (match signature
    [(Func params _)
      (if (= (ast.ast-type-list-store-len (ctfe-env-type-bases env) params) 0)
        false
        (match (ctfe-ty-get
          env
          (ast.ast-type-list-store-get (ctfe-env-type-bases env) params 0))
          [(Ref _ target-id)
            (let
              [target : ast.AstType (ctfe-ty-get env target-id)]
              (match (ctfe-reflect-info-for-type-with-pools
                (ctfe-env-pools env)
                (& (ctfe-env-reflections (& env)))
                (& target))
                [(Some info)
                  (and
                    (= (ctfe-reflect-info-nominal-module-id (& info)) module-id)
                    (ctfe-owner-hook-matches? env (& target) signature tail))]
                [(None) false]))]
          [_ false]))]
    [_ false]))

(define (ctfe-borrowed-owner-hook
  [env : CtfeEnv]
  [receiver : (& ast.AstType)]
  [base : String]
  [tail : (& ast.AstType)]) : CtfeBuilt
  (match (ctfe-reflect-info-for-type-with-pools
    (ctfe-env-pools env)
    (& (ctfe-env-reflections (& env)))
    receiver)
    [(None) (ctfe-owner-hook-result env 0 -1)]
    [(Some info)
      (let
        [state : CompilerCtfeMacroState (ctfe-env-macro-state env)]
        [module-id : i64 (ctfe-reflect-info-nominal-module-id (& info))]
        [module : String
          (if (ctfe-root-module-id? module-id)
            ""
            (ctfe-name-text-for-session
              (ctfe-env-structural-session (& env))
              module-id))]
        [nominal-name : String
          (ctfe-name-text-for-session
            (ctfe-env-structural-session (& env))
            (ctfe-reflect-info-nominal-name-id (& info)))]
        [qualified : String
          (str_cat.str-cat (string.copy (& base)) "-" nominal-name)]
        [plain-value : CtfeResolvedModuleValue
          (ctfe-owner-hook-lookup state (& module) module-id (& base))]
        [qualified-value : CtfeResolvedModuleValue
          (ctfe-owner-hook-lookup state (& module) module-id (& qualified))]
        (match qualified-value
          [(Found signature unsafe? scope id)
            (let
              [plain-status : i64
                (match plain-value
                  [(Found other _ _ _)
                    (cond
                      [(ctfe-owner-hook-matches? env receiver (& other) tail) 4]
                      [(ctfe-owner-hook-for-other-type?
                          env
                          module-id
                          (& other)
                          tail)
                        0]
                      [else 3])]
                  [(Missing) 0])]
              (if (= plain-status 0)
                (ctfe-classify-owner-hook
                  env
                  receiver
                  tail
                  (& signature)
                  unsafe?
                  scope
                  id)
                (if (ctfe-owner-hook-matches? env receiver (& signature) tail)
                  (ctfe-owner-hook-result env plain-status -1)
                  (ctfe-owner-hook-result env 3 -1))))]
          [(Missing)
            (match plain-value
              [(Found signature unsafe? scope id)
                (ctfe-classify-owner-hook
                  env
                  receiver
                  tail
                  (& signature)
                  unsafe?
                  scope
                  id)]
              [(Missing) (ctfe-owner-hook-result env 0 -1)])]))]))

(define (ctfe-owner-hook-lookup
  [state : CompilerCtfeMacroState]
  [module : (& str)]
  [module-id : i64]
  [name : (& str)]) : CtfeResolvedModuleValue
  (match (ci.intern-lookup-content (string.copy name))
    [(InternLookupMissing) (Missing)]
    [(InternLookupFound id)
      (ctfe-module-value-resolve state module module-id name id)]))

(define (ctfe-classify-owner-hook
  [env : CtfeEnv]
  [receiver : (& ast.AstType)]
  [tail : (& ast.AstType)]
  [signature : (& ast.AstType)]
  [unsafe? : bool]
  [module-id : i64]
  [name-id : i64]) : CtfeBuilt
  (if (ctfe-owner-hook-matches? env receiver signature tail)
    (ctfe-owner-hook-result
      env
      (if unsafe?
        2
        1)
      (ctfe-module-value-reference-node
        (ctfe-env-macro-state env)
        (ctfe-env-pools env)
        module-id
        name-id
        true))
    (ctfe-owner-hook-result env 3 -1)))

(define (ctfe-eval-borrowed-owner-hook-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 3)
    (let
      [receiver-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [name-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [tail-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      (match (ctfe-eval-type-arg
        (& receiver-arg)
        expr
        env
        fuel
        "borrowed-owner-hook")
        [(Err d) (Err d)]
        [(Ok receiver next-fuel)
          (match (ctfe-eval-string-arg
            (& name-arg)
            expr
            env
            next-fuel
            "borrowed-owner-hook")
            [(Err d) (Err d)]
            [(Ok name _ name-fuel)
              (match (ctfe-eval-type-arg
                (& tail-arg)
                expr
                env
                name-fuel
                "borrowed-owner-hook")
                [(Err d) (Err d)]
                [(Ok tail tail-fuel)
                  (ctfe-built-result
                    (ctfe-borrowed-owner-hook env (& receiver) name (& tail))
                    expr
                    tail-fuel)])])]))
    (ctfe-eval-error
      expr
      "borrowed-owner-hook expects receiver type, base name and signature tail")))

(define (ctfe-current-module
  [state : CompilerCtfeMacroState]
  [session : cis.InternStructuralSessionHandle]) : CompilerCtfeValue
  (let
    [module-id : i64
      (unsafe
        (deref (compiler-ctfe-macro-state-view state)).expansion-module-id)]
    (if (or (< module-id 0) (ctfe-root-module-id? module-id))
      (String "" cbi.compiler-builtin-id-fix-empty)
      (ctfe-name-value-for-session session module-id))))

(define (ctfe-eval-module-value-call
  [query-name : String]
  [query-kind : i64]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [module-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [name-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& module-arg) env fuel)
        [(Err d) (Err d)]
        [(Ok module-value module-fuel)
          (let
            [root-authority : bool
              (ctfe-value-root-authority?
                (compiler-ctfe-macro-state-structural-session
                  (ctfe-env-macro-state env))
                (& module-value))]
            (match (ctfe-value-module-index
              (ctfe-env-source-names env)
              module-value)
              [(None) (Err (ctfe-string-arg-error expr query-name))]
              [(Some module module-id)
                (match (ctfe-eval-module-index-arg
                  (& name-arg)
                  expr
                  env
                  module-fuel
                  query-name)
                  [(Ok name name-id name-fuel)
                    (ctfe-built-result
                      (ctfe-module-value
                        (ctfe-env-macro-state env)
                        (ctfe-env-pools env)
                        query-kind
                        module
                        module-id
                        name
                        name-id
                        root-authority)
                      expr
                      name-fuel)]
                  [(Err d) (Err d)])]))]))
    (ctfe-eval-error
      expr
      (str_cat.str-cat query-name " expects exactly two args"))))

;; Owner-module formatting accepts only an immutable shared borrow of the
;; nominal value and a String result. Borrowed field projections expose one
;; Region wrapper around the nominal type; compare that wrapper's element so
;; the protocol behaves identically for lvalues, projections, and rvalues.
(define (ctfe-function-shared-borrow-returns-string?
  [env : CtfeEnv]
  [signature : (& ast.AstType)]
  [value-type : (& ast.AstType)]) : bool
  (match signature
    [(Func params ret)
      (if (= (ast.ast-type-list-store-len (ctfe-env-type-bases env) params) 1)
        (let
          [parameter : ast.AstType
            (ctfe-ty-get
              env
              (ast.ast-type-list-store-get (ctfe-env-type-bases env) params 0))]
          (match parameter
            [(Ref _ inner)
              (and
                (match value-type
                  [(Region _ expected-type-id)
                    (ctfe-type-id-eq-in-env env inner expected-type-id)]
                  [_
                    (ctfe-type-eq-in-env
                      env
                      (& (ctfe-ty-get env inner))
                      value-type)])
                (ctfe-type-eq-in-env env (& (ctfe-ty-get env ret)) (& (String))))]
            [_ false]))
        false)]
    [_ false]))

(define (ctfe-eval-function-shared-borrow-returns-string-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [signature-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [value-type-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-type-arg
        (& signature-arg)
        expr
        env
        fuel
        "function-shared-borrow-returns-string?")
        [(Err d) (Err d)]
        [(Ok signature signature-fuel)
          (match (ctfe-eval-type-arg
            (& value-type-arg)
            expr
            env
            signature-fuel
            "function-shared-borrow-returns-string?")
            [(Err d) (Err d)]
            [(Ok value-type value-type-fuel)
              (Ok
                (Bool
                  (ctfe-function-shared-borrow-returns-string?
                    env
                    (& signature)
                    (& value-type)))
                value-type-fuel)])]))
    (ctfe-eval-error
      expr
      "function-shared-borrow-returns-string? expects exactly two type arguments")))

(define (ctfe-module-hook-missing-message [module : String] [name : String]) : String
  (str_cat.str-cat
    "typecheck: strategy module "
    module
    " does not export hook "
    name))

;; Resolve a named macro hook: a successful lookup is one canonical qualified
;; Var expression.
(define (ctfe-module-hook
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [module : String]
  [module-id : i64]
  [name : String]
  [name-id : i64]
  [root-authority : bool]) : CtfeBuilt
  (if (or
    (string.eq module "")
    (ctfe-module-macro-export-id-for-state? state module-id name-id))
    (Ok
      (Expr
        (ast.ast-node-pool-context-expr-push
          pools
          (Var
            (if (string.eq module "")
              (ctfe-root-reference-id state name-id root-authority)
              (ci.intern-composite-pair-id module-id name-id))))
        (ctfe-untyped-expr-type)))
    (Err (ctfe-module-hook-missing-message module name))))

(define (ctfe-eval-module-hook-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [module-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [name-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& module-arg) env fuel)
        [(Err d) (Err d)]
        [(Ok module-value module-fuel)
          (let
            [root-authority : bool
              (ctfe-value-root-authority?
                (compiler-ctfe-macro-state-structural-session
                  (ctfe-env-macro-state env))
                (& module-value))]
            (match (ctfe-value-named module-value)
              [(None) (Err (ctfe-string-arg-error expr "module-hook"))]
              [(Some module module-id)
                (match (ctfe-eval-string-arg
                  (& name-arg)
                  expr
                  env
                  module-fuel
                  "module-hook")
                  [(Ok name name-id name-fuel)
                    (ctfe-built-result
                      (ctfe-module-hook
                        (ctfe-env-macro-state env)
                        (ctfe-env-pools env)
                        module
                        module-id
                        name
                        name-id
                        root-authority)
                      expr
                      name-fuel)]
                  [(Err d) (Err d)])]))]))
    (ctfe-eval-error expr "module-hook expects exactly two args")))

;; `(expr-struct-get target field)` builds a struct-get Expr whose field name is
;; computed at macro CTFE. The expanded program typechecks the field access.
(define (ctfe-eval-expr-struct-get-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [target-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [field-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& target-arg) env fuel)
        [(Ok target-val target-fuel)
          (match target-val
            [(Expr target-node _)
              (match (compiler-ctfe-eval (& field-arg) env target-fuel)
                [(Ok field-val field-fuel)
                  (match (ctfe-value-field-name-id
                    (ctfe-env-source-names env)
                    (& field-val))
                    [(Some field-id)
                      (Ok
                        (Expr
                          (ast.ast-expr-struct-get-id-with-pools
                            (ctfe-env-pools env)
                            target-node
                            field-id)
                          (ctfe-untyped-expr-type))
                        field-fuel)]
                    [(None)
                      (ctfe-eval-error
                        expr
                        "expr-struct-get field expects String")])]
                [(Err diag) (Err diag)])]
            [_ (ctfe-eval-error expr "expr-struct-get target expects Expr")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-struct-get expects exactly two args")))

;; `(expr-tuple-ref target index)` builds a tuple-ref Expr whose index is
;; computed at macro CTFE. The expanded program typechecks the tuple access.
(define (ctfe-eval-expr-tuple-ref-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [target-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [index-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& target-arg) env fuel)
        [(Ok target-val target-fuel)
          (match target-val
            [(Expr target-node _)
              (match (ctfe-eval-i64-param (& index-arg) env target-fuel)
                [(Ok index-val index-fuel)
                  (match index-val
                    [(I64 index)
                      (Ok
                        (Expr
                          (ast.ast-expr-tuple-ref-with-pools
                            (ctfe-env-pools env)
                            target-node
                            index)
                          (ctfe-untyped-expr-type))
                        index-fuel)]
                    [_
                      (ctfe-eval-error expr "expr-tuple-ref index expects i64")])]
                [(Err diag) (Err diag)])]
            [_ (ctfe-eval-error expr "expr-tuple-ref target expects Expr")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-tuple-ref expects exactly two args")))

(define (ctfe-expr-lambda1-node
  [pools : ast.AstNodePoolContext]
  [name-id : i64]
  [parameter-type : ast.AstType]
  [body-node : i64]) : i64
  (let
    [params : ast.AstParamList (ast.ast-param-list-with-capacity 1)]
    (ast.ast-param-list-push
      (&mut params)
      (ast.AstParam.Param name-id parameter-type false))
    (ast.ast-expr-lambda-with-pools pools params (No) body-node)))

;; `(expr-lambda1 name parameter-type body)` builds a one-parameter lambda
;; around a body assembled from syntax builders. The binding name preserves a
;; `syntax-name-fresh` identity and the reflected type remains opaque.
(define (ctfe-eval-expr-lambda1-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 3)
    (let
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [type-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [body-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      (match (ctfe-eval-syntax-name-arg
        (& name-arg)
        expr
        env
        fuel
        "expr-lambda1")
        [(Ok name-id name-fuel)
          (match (ctfe-eval-type-arg
            (& type-arg)
            expr
            env
            name-fuel
            "expr-lambda1")
            [(Ok parameter-type type-fuel)
              (match (compiler-ctfe-eval (& body-arg) env type-fuel)
                [(Ok body-value body-fuel)
                  (let
                    [body-node : i64
                      (ctfe-syntax-expr-value-node (& body-value) (& env))]
                    (if (< body-node 0)
                      (ctfe-eval-error expr "expr-lambda1 body expects Expr")
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (ctfe-expr-lambda1-node
                            (ctfe-env-syntax-pool-context env)
                            name-id
                            parameter-type
                            body-node)
                          (ctfe-untyped-expr-type))
                        body-fuel)))]
                [(Err diag) (Err diag)])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-lambda1 expects exactly three args")))

;; `(expr-struct-set target field value)` builds a struct field assignment whose
;; field name is computed at macro CTFE. The expanded program typechecks the
;; assignment target and value.
(define (ctfe-eval-expr-struct-set-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 3)
    (let
      [target-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [field-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [value-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      (match (compiler-ctfe-eval (& target-arg) env fuel)
        [(Ok target-val target-fuel)
          (match target-val
            [(Expr target-node _)
              (match (compiler-ctfe-eval (& field-arg) env target-fuel)
                [(Ok field-val field-fuel)
                  (match (ctfe-value-field-name-id
                    (ctfe-env-source-names env)
                    (& field-val))
                    [(Some field-id)
                      (match (compiler-ctfe-eval (& value-arg) env field-fuel)
                        [(Ok value-val value-fuel)
                          (match value-val
                            [(Expr value-node _)
                              (Ok
                                (Expr
                                  (ast.ast-expr-struct-set-id-with-pools
                                    (ctfe-env-pools env)
                                    target-node
                                    field-id
                                    value-node)
                                  (Unit))
                                value-fuel)]
                            [_
                              (ctfe-eval-error
                                expr
                                "expr-struct-set value expects Expr")])]
                        [(Err diag) (Err diag)])]
                    [(None)
                      (ctfe-eval-error
                        expr
                        "expr-struct-set field expects String")])]
                [(Err diag) (Err diag)])]
            [_ (ctfe-eval-error expr "expr-struct-set target expects Expr")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-struct-set expects exactly three args")))

;; `expr-borrow` and `expr-mut-borrow` build explicit inferred-lifetime borrow
;; syntax nodes. The generated program owns the ordinary place and borrow checks.
(define (ctfe-eval-expr-borrow-call
  [mutable : bool]
  [builder-name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [place-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& place-arg) env fuel)
        [(Ok place-value place-fuel)
          (let
            [place-node : i64
              (ctfe-syntax-expr-value-node (& place-value) (& env))]
            (if (>= place-node 0)
              (match place-value
                [(CapturedExpr _ _ place-pools)
                  ;; A captured operand's own context owns the parent, as in
                  ;; `expr-call`; an unrelated retained binding must not.
                  (let
                    [owner : ast.AstNodePoolContext
                      (ctfe-list-builder-pools (& env) place-pools place-pools)]
                    [node : i64
                      (ast.ast-expr-borrow-with-pools
                        owner
                        mutable
                        Inferred
                        place-node)]
                    (ctfe-list-builder-publish-pools! (& env) owner place-pools)
                    (Ok
                      (CapturedExpr node (ctfe-untyped-expr-type) owner)
                      place-fuel))]
                [_
                  (Ok
                    (ctfe-syntax-expr-value
                      env
                      (ast.ast-expr-borrow-with-pools
                        (ctfe-env-syntax-pool-context-live env)
                        mutable
                        Inferred
                        place-node)
                      (ctfe-untyped-expr-type))
                    place-fuel)])
              (ctfe-eval-error
                expr
                (str_cat.str-cat builder-name " expects Expr"))))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (str_cat.str-cat builder-name " expects exactly one arg"))))

;; `(expr-array-ref target index)` builds an ordinary checked array-reference
;; syntax node without attaching the macro implementation's source location.
(define (ctfe-eval-expr-binary-place-call
  [replace? : bool]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [target-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [index-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& target-arg) env fuel)
        [(Ok target-value target-fuel)
          (let
            [target-node : i64
              (ctfe-syntax-expr-value-node (& target-value) (& env))]
            (if (>= target-node 0)
              (match (compiler-ctfe-eval (& index-arg) env target-fuel)
                [(Ok index-value index-fuel)
                  (let
                    [index-node : i64
                      (ctfe-syntax-expr-value-node (& index-value) (& env))]
                    (if (>= index-node 0)
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (if replace?
                            (ast.ast-expr-replace-with-pools
                              (ctfe-env-pools env)
                              target-node
                              index-node)
                            (ast.ast-expr-array-ref-with-pools
                              (ctfe-env-pools env)
                              target-node
                              index-node))
                          (ctfe-untyped-expr-type))
                        index-fuel)
                      (ctfe-eval-error
                        expr
                        (if replace?
                          "expr-replace replacement expects Expr"
                          "expr-array-ref index expects Expr"))))]
                [(Err diag) (Err diag)])
              (ctfe-eval-error
                expr
                (if replace?
                  "expr-replace place expects Expr"
                  "expr-array-ref target expects Expr"))))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (if replace?
        "expr-replace expects exactly two args"
        "expr-array-ref expects exactly two args"))))

;; `(expr-replace place replacement)` builds the dedicated replacement node;
;; ownership and place validity are checked after macro expansion.
;; Build the ordered, persistent syntax-list values used by expression calls.
(define (ctfe-eval-expr-list-empty-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 0)
    (Ok (ExprList (ast.ast-expr-list-new)) fuel)
    (ctfe-eval-error expr "expr-list-empty expects no args")))

;; Publish `pools`' cursor to `peer` and to the owning, retained and active
;; contexts that share its storage, so no later append through any of them can
;; reuse a slot that a builder's result refers to.
(define (ctfe-list-builder-publish-pools!
  [env : (& env CtfeEnv)]
  [pools : ast.AstNodePoolContext]
  [peer : ast.AstNodePoolContext]) : unit
  (ast.ast-node-pool-context-adopt-newer! peer pools)
  (ctfe-env-adopt-captured-pools! env pools)
  (when
    (ast.ast-node-pool-has-active-context?)
    (ast.ast-node-pool-context-adopt-newer!
      (ast.ast-node-pool-context-active-live)
      pools)))

;; Captured children determine the result's domain even when an unrelated
;; binding is the environment's most recently retained syntax value. Advance
;; the tail's context to the newest cursor among the head, owning, retained and
;; active contexts; only state cells that share its storage change.
(define (ctfe-list-builder-pools
  [env : (& env CtfeEnv)]
  [head : ast.AstNodePoolContext]
  [tail : ast.AstNodePoolContext]) : ast.AstNodePoolContext
  (ast.ast-node-pool-context-adopt-newer! tail head)
  (ast.ast-node-pool-context-adopt-newer! tail (ctfe-env-pools env))
  (ast.ast-node-pool-context-adopt-newer!
    tail
    (ctfe-env-syntax-pool-context-live env))
  (when
    (ast.ast-node-pool-has-active-context?)
    (ast.ast-node-pool-context-adopt-newer!
      tail
      (ast.ast-node-pool-context-active-live)))
  tail)

(define (ctfe-eval-expr-list-cons-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [head-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [tail-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& head-arg) env fuel)
        [(Ok head-value head-fuel)
          (let
            [head-pools : ast.AstNodePoolContext
              (match (ctfe-value-syntax-pools (& head-value))
                [(Some pools) pools]
                [(None) (ctfe-env-pools env)])]
            [head-node : i64
              (ctfe-syntax-expr-value-node (& head-value) (& env))]
            (if (>= head-node 0)
              (match (compiler-ctfe-eval (& tail-arg) env head-fuel)
                [(Ok tail-value tail-fuel)
                  (match tail-value
                    [(ExprList tail)
                      (Ok
                        (ExprList (ast.ast-expr-cons head-node (& tail)))
                        tail-fuel)]
                    [(CapturedExprList tail pools)
                      ;; Child ids index one pool's storage. Expansion keeps
                      ;; operands and generated syntax in one storage, so the
                      ;; rejection guards internal callers rather than a
                      ;; macro-visible rule.
                      (if (ctfe-node-pools-share-storage? head-pools pools)
                        (let
                          [owner : ast.AstNodePoolContext
                            (ctfe-list-builder-pools (& env) head-pools pools)]
                          ;; Nothing is appended, but the result keeps the
                          ;; tail's children live under the newest cursor.
                          (ctfe-list-builder-publish-pools!
                            (& env)
                            owner
                            head-pools)
                          (Ok
                            (CapturedExprList
                              (ast.ast-expr-cons head-node (& tail))
                              owner)
                            tail-fuel))
                        (ctfe-eval-error
                          expr
                          "expr-list-cons expects head and tail from the same syntax pool"))]
                    [_
                      (ctfe-eval-error
                        expr
                        "expr-list-cons tail expects ExprList")])]
                [(Err diag) (Err diag)])
              (ctfe-eval-error expr "expr-list-cons head expects Expr")))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-list-cons expects exactly two args")))

;; `(expr-call callee args)` preserves the supplied argument order and builds
;; ordinary call syntax. Typechecking of that call happens after macro expansion.
(define (ctfe-eval-expr-call-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [callee-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [args-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& callee-arg) env fuel)
        [(Ok callee-value callee-fuel)
          (let
            [callee-pools : ast.AstNodePoolContext
              (match (ctfe-value-syntax-pools (& callee-value))
                [(Some pools) pools]
                [(None) (ctfe-env-pools env)])]
            [callee-node : i64
              (ctfe-syntax-expr-value-node (& callee-value) (& env))]
            (if (>= callee-node 0)
              (match (compiler-ctfe-eval (& args-arg) env callee-fuel)
                [(Ok args-value args-fuel)
                  (match args-value
                    [(ExprList call-args)
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (ctfe-ast-expr-call-with-provenance
                            (ctfe-env-macro-state env)
                            (ctfe-env-syntax-pool-context-live env)
                            callee-node
                            (& call-args))
                          (ctfe-untyped-expr-type))
                        args-fuel)]
                    [(CapturedExprList call-args pools)
                      ;; The storage guard matches `expr-list-cons`. The call
                      ;; is appended through the tail's refreshed context, and
                      ;; its cursor then reaches the callee's context too.
                      (if (ctfe-node-pools-share-storage? callee-pools pools)
                        (let
                          [owner : ast.AstNodePoolContext
                            (ctfe-list-builder-pools (& env) callee-pools pools)]
                          [node : i64
                            (ctfe-ast-expr-call-with-provenance
                              (ctfe-env-macro-state env)
                              owner
                              callee-node
                              (& call-args))]
                          (ctfe-list-builder-publish-pools!
                            (& env)
                            owner
                            callee-pools)
                          (Ok
                            (CapturedExpr node (ctfe-untyped-expr-type) owner)
                            args-fuel))
                        (ctfe-eval-error
                          expr
                          "expr-call expects callee and arguments from the same syntax pool"))]
                    [_ (ctfe-eval-error expr "expr-call args expects ExprList")])]
                [(Err diag) (Err diag)])
              (ctfe-eval-error expr "expr-call callee expects Expr")))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-call expects exactly two args")))

;; Shared-borrow calls may lend an existing place directly. A temporary needs a
;; lexical owner for the duration of the call, so synthesize one inferred local
;; and call through that local. This preserves single evaluation without moving
;; caller-owned lvalues.
(define (ctfe-expr-borrowable-place-node-with-pools?
  [pools : (& pools ast.AstNodePoolContext)]
  [node : i64]) : bool
  (match (ast.ast-expr-unspan-with-pools
    pools
    (& (ast.ast-node-pool-context-expr-get pools node)))
    [(Var _) true]
    [(or (StructGet receiver _) (TupleRef receiver _) (ArrayRef receiver _)
         (BoxGet receiver) (BoxTake receiver))
      (ctfe-expr-borrowable-place-node-with-pools? pools receiver)]
    [_ false]))

(define (ctfe-expr-shared-call1-node-with-pools
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [callee-node : i64]
  [value-node : i64]) : i64
  (if (ctfe-expr-borrowable-place-node-with-pools? (& pools) value-node)
    (ctfe-ast-expr-call-with-provenance
      state
      pools
      callee-node
      (& (ast.ast-expr-cons value-node (& (ast.ast-expr-list-new)))))
    (let
      [value-name : i64
        (ctfe-fresh-shared-local-id state "__tl_ctfe_shared_call")]
      [bindings : ast.AstLetBindingList (ast.ast-let-binding-list-new)]
      [local-node : i64
        (ast.ast-node-pool-context-expr-push pools (Var value-name))]
      [call-node : i64
        (ctfe-ast-expr-call-with-provenance
          state
          pools
          callee-node
          (& (ast.ast-expr-cons local-node (& (ast.ast-expr-list-new)))))]
      (ast.ast-let-binding-list-push
        (&mut bindings)
        (ast.ast-let-binding-id value-name No value-node))
      (ast.ast-expr-let-with-pools pools bindings call-node))))

(define (ctfe-eval-expr-shared-call1-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [callee-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [value-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& callee-arg) env fuel)
        [(Ok callee-value callee-fuel)
          (let
            [callee-node : i64
              (ctfe-syntax-expr-value-node (& callee-value) (& env))]
            (if (< callee-node 0)
              (ctfe-eval-error expr "expr-shared-call1 callee expects Expr")
              (match (compiler-ctfe-eval (& value-arg) env callee-fuel)
                [(Ok value value-fuel)
                  (let
                    [value-node : i64
                      (ctfe-syntax-expr-value-node (& value) (& env))]
                    (if (< value-node 0)
                      (ctfe-eval-error
                        expr
                        "expr-shared-call1 value expects Expr")
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (ctfe-expr-shared-call1-node-with-pools
                            (ctfe-env-macro-state env)
                            (ctfe-env-syntax-pool-context env)
                            callee-node
                            value-node)
                          (ctfe-untyped-expr-type))
                        value-fuel)))]
                [(Err diag) (Err diag)])))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-shared-call1 expects exactly two args")))

;; Build a call whose receiver is an explicit inferred-lifetime mutable borrow.
(define (ctfe-expr-mut-call-result
  [callee : i64]
  [place : i64]
  [tail : (& ast.AstExprList)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (Ok
    (Expr
      (ctfe-ast-expr-call-with-provenance
        (ctfe-env-macro-state env)
        (ctfe-env-pools env)
        callee
        (&
          (ast.ast-expr-cons
            (ast.ast-expr-borrow-with-pools
              (ctfe-env-pools env)
              true
              Inferred
              place)
            tail)))
      (ctfe-untyped-expr-type))
    fuel))

;; Fixed public arities avoid temporary ExprList values in generated macro
;; bodies while evaluating every captured expression in source order.
(define (ctfe-eval-expr-mut-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [ordinary-count : i64]
  [arity-message : String]) : ResultCtfe
  (if (= args.len (+ ordinary-count 2))
    (let
      [callee-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [place-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& callee-arg) env fuel)
        [(Ok callee-value callee-fuel)
          (match callee-value
            [(Expr callee _)
              (match (compiler-ctfe-eval (& place-arg) env callee-fuel)
                [(Ok place-value place-fuel)
                  (match place-value
                    [(Expr place _)
                      (if (= ordinary-count 0)
                        (ctfe-expr-mut-call-result
                          callee
                          place
                          (& (ast.ast-expr-list-new))
                          env
                          place-fuel)
                        (match (compiler-ctfe-eval
                          (& (ctfe-expr-arg args 2 env))
                          env
                          place-fuel)
                          [(Ok first-value first-fuel)
                            (match first-value
                              [(Expr first _)
                                (if (= ordinary-count 1)
                                  (ctfe-expr-mut-call-result
                                    callee
                                    place
                                    (&
                                      (ast.ast-expr-cons
                                        first
                                        (& (ast.ast-expr-list-new))))
                                    env
                                    first-fuel)
                                  (match (compiler-ctfe-eval
                                    (& (ctfe-expr-arg args 3 env))
                                    env
                                    first-fuel)
                                    [(Ok second-value second-fuel)
                                      (match second-value
                                        [(Expr second _)
                                          (ctfe-expr-mut-call-result
                                            callee
                                            place
                                            (&
                                              (ast.ast-expr-cons
                                                first
                                                (&
                                                  (ast.ast-expr-cons
                                                    second
                                                    (& (ast.ast-expr-list-new))))))
                                            env
                                            second-fuel)]
                                        [_
                                          (ctfe-eval-error
                                            expr
                                            "expr-mut-call arguments expect Expr")])]
                                    [(Err diag) (Err diag)]))]
                              [_
                                (ctfe-eval-error
                                  expr
                                  "expr-mut-call arguments expect Expr")])]
                          [(Err diag) (Err diag)]))]
                    [_
                      (ctfe-eval-error expr "expr-mut-call place expects Expr")])]
                [(Err diag) (Err diag)])]
            [_ (ctfe-eval-error expr "expr-mut-call callee expects Expr")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr arity-message)))

;; `(expr-type e)`: the reflected type a typechecked Expr carries.
(define (ctfe-expr-type-value
  [pools : ast.AstNodePoolContext]
  [reflections : (& reflections CtfeReflectInfoList)]
  [state : CompilerCtfeMacroState]
  [node : i64]
  [ty : (& ast.AstType)]) : CtfeBuilt
  (let
    [actual-ty : ast.AstType
      (ctfe-captured-expr-type-inner-with-pools pools ty)]
    (if (ctfe-untyped-expr-type? actual-ty)
      (begin
        (when
          (and (ctfe-failed-expr-type? actual-ty) (>= node 0))
          (ctfe-failed-operand-note-for-state! state node pools))
        (Err (ctfe-expr-type-untyped-message)))
      (Ok
        (Type
          (ctfe-reflect-resolve-type-with-pools pools reflections actual-ty))))))

(define (ctfe-eval-expr-type-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (let
            [reflections : CtfeReflectInfoList (ctfe-env-reflections env)]
            (match value
              [(Expr node ty)
                (ctfe-built-result
                  (ctfe-expr-type-value
                    (ctfe-env-pools env)
                    reflections
                    (ctfe-env-macro-state env)
                    node
                    (& ty))
                  expr
                  arg-fuel)]
              ;; A captured list element's node names another pool, so its
              ;; diagnostic stays generic.
              [(CapturedExpr _ ty pools)
                (ctfe-built-result
                  (ctfe-expr-type-value
                    pools
                    reflections
                    (ctfe-env-macro-state env)
                    -1
                    (& ty))
                  expr
                  arg-fuel)]
              [_ (ctfe-eval-error expr "expr-type expects Expr")]))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "expr-type expects exactly one arg"))))

;; Convert one already-resolved reflected type value back into opaque type-
;; literal syntax. The new expression and its type node are allocated together
;; in the active syntax pool. This matters when the reflected value came from a
;; captured ExprList owned by a caller snapshot: its child type IDs still name
;; that snapshot, so the result retains the same explicit captured-syntax
;; provenance instead of copying IDs into an unrelated pool. The AstType itself
;; is preserved verbatim, so nominal identity and lifetime substitutions never
;; pass through display syntax, re-resolution, or type-key text.
(define (ctfe-eval-type-expr-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match value
            [(Type ty)
              (let
                [pools : ast.AstNodePoolContext
                  (ctfe-env-syntax-pool-context env)]
                (Ok
                  (ctfe-syntax-expr-value
                    env
                    (ast.ast-expr-type-literal-with-pools pools (& ty))
                    (Expr))
                  arg-fuel))]
            [_
              (ctfe-eval-error
                expr
                (cdiag.compiler-diagnostic-typecheck-tagged
                  (ArityMismatch)
                  "type-expr expects a type argument"))])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "type-expr expects exactly one type argument"))))

(define (ctfe-eval-expr-clause-list-inspector-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match value
            [(ExprClauseList clauses)
              (Ok
                (ExprList
                  (ctfe-expr-clause-list->expr-list-in-env env (& clauses)))
                arg-fuel)]
            [_
              (ctfe-eval-error
                expr
                (str_cat.str-cat name " expects ExprClauseList"))])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr (str_cat.str-cat name " expects exactly one arg"))))

(define (ctfe-eval-expr-binding-clause-list-inspector-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match value
            [(ExprBindingClauseList clauses)
              (Ok
                (ExprList
                  (ctfe-expr-binding-clause-list->expr-list-in-env
                    env
                    (& clauses)))
                arg-fuel)]
            [_
              (ctfe-eval-error
                expr
                (str_cat.str-cat name " expects ExprBindingClauseList"))])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr (str_cat.str-cat name " expects exactly one arg"))))

;; Binding-clause inspectors are direct CTFE operations. Reading the value
;; directly preserves the captured initializer node without allocating a
;; temporary expression in the macro definition pool.
(define (ctfe-eval-expr-binding-clause-inspector-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match value
            [(ExprBindingClause clause)
              (cond
                [(string.eq name "expr-binding-clause-name")
                  (Ok
                    (ctfe-name-value-for-session
                      (ctfe-env-structural-session env)
                      (ci.intern-syntax-id-value
                        (ctfe-expr-binding-clause-name-id clause)))
                    arg-fuel)]
                [(string.eq name "expr-binding-clause-has-type?")
                  (Ok
                    (Bool (ctfe-expr-binding-clause-has-type? (& clause)))
                    arg-fuel)]
                [(string.eq name "expr-binding-clause-type")
                  (Ok
                    (Expr
                      (ctfe-expr-binding-clause-type (& clause))
                      (ctfe-untyped-expr-type))
                    arg-fuel)]
                [(string.eq name "expr-binding-clause-init-callee")
                  (Ok
                    (ctfe-expr-binding-clause-init-callee-value (& clause))
                    arg-fuel)]
                [else
                  (ctfe-env-adopt-active-pools! (& env))
                  (let
                    [produced : ast.AstType
                      (ast.clone-ast-type (& clause.init-produced))]
                    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
                    [init-node : i64
                      (ctfe-caller-origin-expr-node-with-pools
                        pools
                        (ctfe-expr-binding-clause-init (& clause))
                        (& produced))]
                    [init-ty : ast.AstType
                      (ctfe-caller-origin-expr-type-inner-with-pools
                        pools
                        produced)]
                    (ctfe-env-publish-owning-pools! (& env))
                    (Ok (Expr init-node init-ty) arg-fuel))])]
            [_
              (ctfe-eval-error
                expr
                (str_cat.str-cat name " expects ExprBindingClause"))])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr (str_cat.str-cat name " expects exactly one arg"))))

;; `(expr-list-length seq)` and its clause/binding-clause variants return the
;; element count as a comptime i64, exactly matching `seq.len`.
;; Exposed as a direct builtin so macros get O(1) length. The checked-in stdlib
;; body is exercised by the source-parity smoke test.
(define (ctfe-eval-comptime-sequence-length-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& arg) env fuel)
        [(Ok value arg-fuel)
          (match value
            [(or (ExprList nodes) (CapturedExprList nodes _))
              (Ok (I64 (ctfe-expr-list-length nodes)) arg-fuel)]
            [(or (ExprClauseList clauses) (CapturedExprClauseList clauses _))
              (Ok (I64 (ctfe-expr-clause-list-length clauses)) arg-fuel)]
            [(ExprBindingClauseList clauses)
              (Ok (I64 (ctfe-expr-binding-clause-list-length clauses)) arg-fuel)]
            [_
              (ctfe-eval-error
                expr
                (str_cat.str-cat name " expects a comptime sequence"))])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr (str_cat.str-cat name " expects exactly one arg"))))

;; `(expr-list-nth seq index)` and its clause/binding-clause variants return the
;; indexed element, exactly matching `(array-ref seq.items index)`.
;; Delegates valid indexes to `ctfe-eval-array-ref-value`, which produces the
;; correct Expr / ExprClause / ExprBindingClause value. Bounds diagnostics are
;; named after the public helper, as in the checked-in stdlib body. Arguments
;; are evaluated sequence-then-index, matching the stdlib body evaluation order.
(define (ctfe-comptime-sequence-length-or-negative
  [value : (& value CompilerCtfeValue)]) : i64
  (match value
    [(or (ExprList items) (CapturedExprList items _))
      (ctfe-expr-list-length items)]
    [(or (ExprClauseList items) (CapturedExprClauseList items _))
      (ctfe-expr-clause-list-length items)]
    [(ExprBindingClauseList items) (ctfe-expr-binding-clause-list-length items)]
    [_ -1]))

(define (ctfe-comptime-sequence-index-error
  [name : String]
  [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error expr (str_cat.str-cat name " index out of range")))

(define (ctfe-eval-comptime-sequence-nth-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [seq-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [index-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& seq-arg) env fuel)
        [(Ok seq-value seq-fuel)
          (match (ctfe-eval-i64-param (& index-arg) env seq-fuel)
            [(Ok index-value index-fuel)
              (match index-value
                [(I64 index)
                  (let
                    [length : i64
                      (ctfe-comptime-sequence-length-or-negative seq-value)]
                    (if (or (< index 0) (and (>= length 0) (>= index length)))
                      (ctfe-comptime-sequence-index-error name expr)
                      (ctfe-eval-array-ref-value
                        (& seq-value)
                        index
                        expr
                        env
                        index-fuel)))]
                [_
                  (ctfe-eval-error
                    expr
                    (str_cat.str-cat name " index must be i64"))])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (str_cat.str-cat name " expects a sequence and an index"))))

;; The comptime Type of a captured type-literal node, seen through the
;; transparent source wrappers.
(define (ctfe-expr-type-literal-value
  [pools : ast.AstNodePoolContext]
  [node : i64]) : CtfeBuilt
  (match (ast.ast-expr-unspan-with-pools
    (& pools)
    (& (ast.ast-node-pool-context-expr-get pools node)))
    [(TypeLiteral ty-id)
      (Ok (Type (ast.ast-node-pool-context-type-get pools ty-id)))]
    [_ (Err "expr-list-type-nth expects a captured type literal")]))

(define (ctfe-expr-list-type-at
  [pools : ast.AstNodePoolContext]
  [nodes : (& nodes ast.AstExprList)]
  [index : i64]) : CtfeBuilt
  (if (or (< index 0) (>= index (ctfe-expr-list-length nodes)))
    (Err "array-ref index out of range")
    (ctfe-expr-type-literal-value pools (ctfe-expr-list-nth nodes index))))

;; `(expr-list-type-nth items index)`: a captured list's elements live in its
;; caller pools; any other list reads `pools`.
(define (ctfe-expr-list-type-nth
  [items : (& CompilerCtfeValue)]
  [index : i64]
  [pools : ast.AstNodePoolContext]) : CtfeBuilt
  (match items
    [(ExprList nodes) (ctfe-expr-list-type-at pools nodes index)]
    [(CapturedExprList nodes captured)
      (ctfe-expr-list-type-at captured nodes index)]
    [_ (Err "expr-list-type-nth expects an ExprList")]))

(define (ctfe-eval-expr-list-type-nth-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [items-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [index-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& items-arg) env fuel)
        [(Ok items items-fuel)
          (match (ctfe-eval-i64-param (& index-arg) env items-fuel)
            [(Ok index-value index-fuel)
              (match index-value
                [(I64 index)
                  (ctfe-built-result
                    (ctfe-expr-list-type-nth
                      (& items)
                      index
                      (ctfe-env-pools env))
                    expr
                    index-fuel)]
                [_
                  (ctfe-eval-error expr "expr-list-type-nth index must be i64")])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-list-type-nth expects an ExprList and index")))

(define (ctfe-expr-if-condition-type-ok?
  [env : (& env CtfeEnv)]
  [ty : (& ast.AstType)]) : bool
  (or (ctfe-type-eq-in-env env ty (& (Bool))) (ctfe-untyped-expr-type? ty)))

(define (ctfe-expr-if-branch-types-compatible?
  [env : (& env CtfeEnv)]
  [then-ty : (& ast.AstType)]
  [else-ty : (& ast.AstType)]) : bool
  (or
    (ctfe-type-eq-in-env env then-ty else-ty)
    (ctfe-untyped-expr-type? then-ty)
    (ctfe-untyped-expr-type? else-ty)))

(define (ctfe-expr-if-result-type
  [env : (& env CtfeEnv)]
  [then-ty : ast.AstType]
  [else-ty : (& ast.AstType)]) : ast.AstType
  (if (ctfe-type-eq-in-env env (& then-ty) else-ty)
    then-ty
    (ctfe-untyped-expr-type)))

;; A captured variadic macro argument retains its caller pool. The iterative
;; core builders construct every participating Expr in that same pool, so an
;; `expr-if` can link the nodes without touching the transformer's older body
;; pool. Ordinary CTFE stays on the established plain implementation above.
(define (ctfe-newest-syntax-pools
  [left : ast.AstNodePoolContext]
  [right : ast.AstNodePoolContext]) : ast.AstNodePoolContext
  (let
    [left-exprs : i64 (ast.ast-node-pool-context-expr-len left)]
    [right-exprs : i64 (ast.ast-node-pool-context-expr-len right)]
    (if (or
      (> right-exprs left-exprs)
      (and
        (= right-exprs left-exprs)
        (>
          (ast.ast-node-pool-context-type-len right)
          (ast.ast-node-pool-context-type-len left))))
      right
      left)))

(define (ctfe-eval-expr-if-operand
  [arg : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [captured? : bool]
  [origin : (& ast.AstExpr)]
  [message : (& str)]) : ResultCtfeIfOperand
  (match (compiler-ctfe-eval arg env fuel)
    [(Ok value next-fuel)
      (match value
        [(Expr node ty)
          (unless
            captured?
            (return (Ok (CtfeIfOperand node ty (ctfe-env-pools env) next-fuel))))]
        [(CapturedExpr node ty pools)
          (when captured? (return (Ok (CtfeIfOperand node ty pools next-fuel))))]
        [_ unit])
      (Err (ctfe-evaluation-error origin (string.copy message)))]
    [(Err diag) (Err diag)]))

(define (ctfe-eval-expr-if-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (unless
    (= args.len 3)
    (return (ctfe-eval-error expr "expr-if expects exactly three args")))
  (let
    [captured? : bool
      (match (ctfe-env-syntax-pools-live env)
        [(Some _) true]
        [(None) false])]
    [cond-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
    [then-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
    [else-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
    [condition
      (try
        (ctfe-eval-expr-if-operand
          (& cond-arg)
          env
          fuel
          captured?
          expr
          "expr-if condition expects Expr"))]
    (unless
      (ctfe-expr-if-condition-type-ok? env (& condition.ty))
      (return (ctfe-eval-error expr "expr-if condition must produce bool")))
    (let
      [when-true
        (try
          (ctfe-eval-expr-if-operand
            (& then-arg)
            env
            condition.fuel
            captured?
            expr
            "expr-if then branch expects Expr"))]
      [when-false
        (try
          (ctfe-eval-expr-if-operand
            (& else-arg)
            env
            when-true.fuel
            captured?
            expr
            "expr-if else branch expects Expr"))]
      (unless
        (ctfe-expr-if-branch-types-compatible?
          env
          (& when-true.ty)
          (& when-false.ty))
        (return (ctfe-eval-error expr "expr-if branch types must match")))
      (let
        [pools : ast.AstNodePoolContext
          (if captured?
            (ctfe-newest-syntax-pools
              (ctfe-newest-syntax-pools condition.pools when-true.pools)
              when-false.pools)
            (ctfe-env-pools env))]
        [node : i64
          (ast.ast-expr-if-with-pools
            pools
            condition.node
            when-true.node
            when-false.node)]
        [ty : ast.AstType
          (ctfe-expr-if-result-type env when-true.ty (& when-false.ty))]
        (Ok
          (if captured?
            (CapturedExpr node ty pools)
            (Expr node ty))
          when-false.fuel)))))

;; Fold a captured expression sequence directly into an `if` chain. This is a
;; sequence operation rather than a macro-name hook: any user transformer can
;; choose either branch orientation and arbitrary terminal syntax. Charge one
;; CTFE fuel unit per constructed `if`, matching an explicit iterative builder.
;; An `if` chain folded over a sequence, charging one CTFE fuel unit per
;; constructed `if`; `node` is -1 when the fuel ran out first.
(defstruct CtfeFold
  (node i64)
  (fuel i64))

(define (ctfe-fold-finish
  [state : CompilerCtfeMacroState]
  [node : i64]
  [fuel : i64]
  [hygiene-free? : bool]
  [pending? : bool]) : CtfeFold
  ;; The CTFE handoff uses -1 for no root and -2 - node for a pending root.
  (when
    (and hygiene-free? (>= node 0))
    (ctfe-result-hygiene-free-note-for-state!
      state
      (if pending?
        (- -2 node)
        node)))
  (CtfeFold node fuel))

(define (ctfe-fold-result
  [fold : CtfeFold]
  [expr : (& ast.AstExpr)]
  [value : CompilerCtfeValue]) : ResultCtfe
  (if (< fold.node 0)
    (ctfe-fuel-exhausted expr)
    (Ok value fold.fuel)))

;; `(expr-list-fold-if items when-true when-false continue-on-true?)` folds right
;; to left: each item becomes the condition of an `if` whose continuing branch
;; is the chain built so far.
(define (ctfe-expr-list-fold-if-node
  [state : CompilerCtfeMacroState]
  [captured? : bool]
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [items : (& items ast.AstExprList)]
  [when-true-node : i64]
  [when-false-node : i64]
  [continue-on-true : bool]
  [fuel : i64]) : CtfeFold
  (let
    [index : i64 (- (ctfe-expr-list-length items) 1)]
    [out-node : i64
      (if continue-on-true
        when-true-node
        when-false-node)]
    [bases : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools))]
    [hygiene-free? : bool
      (and
        captured?
        (ctfe-hygiene-inert-literal-node? pools when-true-node)
        (ctfe-hygiene-inert-literal-node? pools when-false-node))]
    [pending? : bool false]
    [remaining-fuel : i64 fuel]
    (while (and (>= index 0) (> remaining-fuel 0))
      (let
        [item : i64 (ctfe-expr-list-nth items index)]
        (when
          hygiene-free?
          (set!
            pending?
            (or pending? (macro-expression-pending-in-node? bases session item))))
        (set!
          out-node
          (ast.ast-expr-if-with-pools
            pools
            item
            (if continue-on-true
              out-node
              when-true-node)
            (if continue-on-true
              when-false-node
              out-node))))
      (-= index 1)
      (-= remaining-fuel 1))
    (ctfe-fold-finish
      state
      (if (>= index 0)
        -1
        out-node)
      remaining-fuel
      hygiene-free?
      pending?)))

(define (ctfe-expr-list-fold-if-terminal-type-error [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error expr "expr-list-fold-if terminal branch types must match"))

(define (ctfe-eval-expr-list-fold-if-values
  [items-value : (& CompilerCtfeValue)]
  [when-true-value : (& CompilerCtfeValue)]
  [when-false-value : (& CompilerCtfeValue)]
  [continue-on-true : bool]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match items-value
    [(ExprList items)
      (match when-true-value
        [(Expr when-true-node when-true-ty)
          (match when-false-value
            [(Expr when-false-node when-false-ty)
              (if (ctfe-expr-if-branch-types-compatible?
                env
                when-true-ty
                when-false-ty)
                (let
                  [fold : CtfeFold
                    (ctfe-expr-list-fold-if-node
                      (ctfe-env-macro-state env)
                      false
                      (ctfe-env-structural-session env)
                      (ctfe-env-pools env)
                      items
                      when-true-node
                      when-false-node
                      continue-on-true
                      fuel)]
                  (ctfe-fold-result
                    fold
                    expr
                    (Expr
                      fold.node
                      (ctfe-expr-if-result-type
                        env
                        (ast.clone-ast-type when-true-ty)
                        when-false-ty))))
                (ctfe-expr-list-fold-if-terminal-type-error expr))]
            [_
              (ctfe-eval-error
                expr
                "expr-list-fold-if terminal branches must be Expr")])]
        [_
          (ctfe-eval-error
            expr
            "expr-list-fold-if terminal branches must be Expr")])]
    [(CapturedExprList items pools)
      (match when-true-value
        [(CapturedExpr when-true-node when-true-ty when-true-pools)
          (match when-false-value
            [(CapturedExpr when-false-node when-false-ty when-false-pools)
              (if (ctfe-expr-if-branch-types-compatible?
                env
                when-true-ty
                when-false-ty)
                (let
                  [build-pools : ast.AstNodePoolContext
                    (ctfe-newest-syntax-pools
                      (ctfe-newest-syntax-pools pools when-true-pools)
                      when-false-pools)]
                  [fold : CtfeFold
                    (ctfe-expr-list-fold-if-node
                      (ctfe-env-macro-state env)
                      true
                      (ctfe-env-structural-session env)
                      build-pools
                      items
                      when-true-node
                      when-false-node
                      continue-on-true
                      fuel)]
                  (ctfe-fold-result
                    fold
                    expr
                    (CapturedExpr
                      fold.node
                      (ctfe-expr-if-result-type
                        env
                        (ast.clone-ast-type when-true-ty)
                        when-false-ty)
                      build-pools)))
                (ctfe-expr-list-fold-if-terminal-type-error expr))]
            [_
              (ctfe-eval-error
                expr
                "expr-list-fold-if terminal branches must be Expr")])]
        [_
          (ctfe-eval-error
            expr
            "expr-list-fold-if terminal branches must be Expr")])]
    [_ (ctfe-eval-error expr "expr-list-fold-if expects an ExprList")]))

(define (ctfe-eval-fold-if-call
  [clauses? : bool]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (=
    args.len
    (if clauses?
      3
      4))
    (let
      [items-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [when-true-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [when-false-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      [continue-arg : ast.AstExpr
        (if clauses?
          (Literal (Unit))
          (ctfe-expr-arg args 3 env))]
      (match (compiler-ctfe-eval (& items-arg) env fuel)
        [(Ok items-value items-fuel)
          (match (compiler-ctfe-eval (& when-true-arg) env items-fuel)
            [(Ok when-true-value when-true-fuel)
              (match (compiler-ctfe-eval (& when-false-arg) env when-true-fuel)
                [(Ok when-false-value when-false-fuel)
                  (when
                    clauses?
                    (return
                      (ctfe-eval-expr-clause-list-fold-if-values
                        (& items-value)
                        when-true-value
                        (& when-false-value)
                        expr
                        env
                        when-false-fuel)))
                  (match (compiler-ctfe-eval
                    (& continue-arg)
                    env
                    when-false-fuel)
                    [(Ok continue-value continue-fuel)
                      (match continue-value
                        [(Bool continue-on-true)
                          (ctfe-eval-expr-list-fold-if-values
                            (& items-value)
                            (& when-true-value)
                            (& when-false-value)
                            continue-on-true
                            expr
                            env
                            continue-fuel)]
                        [_
                          (ctfe-eval-error
                            expr
                            "expr-list-fold-if continuation must be bool")])]
                    [(Err diag) (Err diag)])]
                [(Err diag) (Err diag)])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (if clauses?
        "expr-clause-list-fold-if expects three args"
        "expr-list-fold-if expects four args"))))

(define (ctfe-expr-else-with-pools?
  [session : cis.InternStructuralSessionHandle]
  [pools : (& pools ast.AstNodePoolContext)]
  [node : i64]) : bool
  (match (ast.ast-expr-unspan-with-pools
    pools
    (& (ast.ast-node-pool-context-expr-get pools node)))
    [(Var name)
      (= (ctfe-name-spelling-id session name) cbi.compiler-builtin-id-fix-else)]
    [_ false]))

;; `(expr-clause-list-fold-if clauses missing else-not-final)`: the final clause
;; seeds the chain (its result when it is an `else` clause, `missing`
;; otherwise), then right to left each clause wraps an `if`, and a non-final
;; `else` collapses to `else-not-final`.
(define (ctfe-expr-clause-list-fold-if-node
  [state : CompilerCtfeMacroState]
  [captured? : bool]
  [session : cis.InternStructuralSessionHandle]
  [pools : ast.AstNodePoolContext]
  [items : (& items ast.AstExprClauseList)]
  [missing-node : i64]
  [else-not-final-node : i64]
  [fuel : i64]) : CtfeFold
  (let
    [final-index : i64 (- (ctfe-expr-clause-list-length items) 1)]
    [index : i64 final-index]
    [out-node : i64 missing-node]
    [bases : i64 (ast.ast-node-pool-context-expr-segment-bases (& pools))]
    [hygiene-free? : bool
      (and
        captured?
        (ctfe-hygiene-inert-literal-node? pools missing-node)
        (ctfe-hygiene-inert-literal-node? pools else-not-final-node))]
    [pending? : bool false]
    [remaining-fuel : i64 fuel]
    (while (and (>= index 0) (> remaining-fuel 0))
      (let
        [clause : ast.AstExprClause (ctfe-expr-clause-list-nth items index)]
        [test-node : i64 (ctfe-expr-clause-first clause)]
        [else? : bool (ctfe-expr-else-with-pools? session (& pools) test-node)]
        (let
          [value : i64 (ctfe-expr-clause-second clause)]
          (cond
            [(= index final-index)
              (when
                else?
                (set! out-node value)
                (when
                  hygiene-free?
                  (set!
                    pending?
                    (macro-expression-pending-in-node? bases session value))))]
            [else?
              (set! out-node else-not-final-node)
              (set! pending? false)]
            [else
              (when
                (and hygiene-free? (not pending?))
                (set!
                  pending?
                  (or
                    (macro-expression-pending-in-node? bases session test-node)
                    (macro-expression-pending-in-node? bases session value))))
              (set!
                out-node
                (ast.ast-expr-if-with-pools pools test-node value out-node))]))
        (-= index 1)
        (-= remaining-fuel 1)))
    (ctfe-fold-finish
      state
      (if (>= index 0)
        -1
        out-node)
      remaining-fuel
      hygiene-free?
      pending?)))

(define (ctfe-expr-clause-list-fold-if-terminal-error [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error expr "expr-clause-list-fold-if terminal values must be Expr"))

(define (ctfe-eval-expr-clause-list-fold-if-values
  [items-value : (& CompilerCtfeValue)]
  [missing-value : CompilerCtfeValue]
  [else-not-final-value : (& CompilerCtfeValue)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match items-value
    [(ExprClauseList items)
      (match missing-value
        [(Expr missing-node missing-ty)
          (match else-not-final-value
            [(Expr else-not-final-node _)
              (if (= (ctfe-expr-clause-list-length items) 0)
                (Ok (Expr missing-node missing-ty) fuel)
                (let
                  [fold : CtfeFold
                    (ctfe-expr-clause-list-fold-if-node
                      (ctfe-env-macro-state env)
                      false
                      (ctfe-env-structural-session env)
                      (ctfe-env-pools env)
                      items
                      missing-node
                      else-not-final-node
                      fuel)]
                  (ctfe-fold-result
                    fold
                    expr
                    (Expr fold.node (ctfe-untyped-expr-type)))))]
            [_ (ctfe-expr-clause-list-fold-if-terminal-error expr)])]
        [_ (ctfe-expr-clause-list-fold-if-terminal-error expr)])]
    [(CapturedExprClauseList items pools)
      (match missing-value
        [(CapturedExpr missing-node missing-ty _)
          (match else-not-final-value
            [(CapturedExpr else-not-final-node _ _)
              (if (= (ctfe-expr-clause-list-length items) 0)
                (Ok (CapturedExpr missing-node missing-ty pools) fuel)
                (let
                  [fold : CtfeFold
                    (ctfe-expr-clause-list-fold-if-node
                      (ctfe-env-macro-state env)
                      true
                      (ctfe-env-structural-session env)
                      pools
                      items
                      missing-node
                      else-not-final-node
                      fuel)]
                  (ctfe-fold-result
                    fold
                    expr
                    (CapturedExpr fold.node (ctfe-untyped-expr-type) pools))))]
            [_ (ctfe-expr-clause-list-fold-if-terminal-error expr)])]
        [_ (ctfe-expr-clause-list-fold-if-terminal-error expr)])]
    [_
      (ctfe-eval-error
        expr
        "expr-clause-list-fold-if expects an ExprClauseList")]))

(define (ctfe-eval-pattern-wildcard-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 0)
    (Ok (Pattern Wildcard) fuel)
    (ctfe-eval-error expr "pattern-wildcard expects exactly zero args")))

(define (ctfe-eval-pattern-binding-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (ctfe-eval-syntax-name-arg
        (& name-arg)
        expr
        env
        fuel
        "pattern-binding")
        [(Ok name-id next-fuel)
          (Ok (Pattern (ctfe-pat-binding-id name-id)) next-fuel)]
        [(Err d) (Err d)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "pattern-binding expects exactly one arg"))))

(define (ctfe-pattern-binding-type-value
  [value : CompilerCtfeValue]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteType
  (match value
    [(Type ty) (Ok ty fuel)]
    [(Expr node _)
      (ctfe-expr-to-type (& (ctfe-ast-get env node)) expr env fuel)]
    [(CapturedExpr node _ pools)
      (ctfe-expr-to-type
        (& (ast.ast-node-pool-context-expr-get pools node))
        expr
        (ctfe-env-rebase-pools env pools)
        fuel)]
    [_
      (Err
        (ctfe-evaluation-error
          expr
          "pattern-binding-typed type expects captured type syntax"))]))

(define (ctfe-eval-pattern-binding-typed-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [type-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-syntax-name-arg
        (& name-arg)
        expr
        env
        fuel
        "pattern-binding-typed")
        [(Ok name-id name-fuel)
          (match (compiler-ctfe-eval (& type-arg) env name-fuel)
            [(Ok type-value type-fuel)
              (match (ctfe-pattern-binding-type-value
                type-value
                expr
                env
                type-fuel)
                [(Ok ty next-fuel)
                  (Ok (Pattern (Var name-id (Some ty))) next-fuel)]
                [(Err diag) (Err diag)])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "pattern-binding-typed expects exactly two args")))

;; A computed variant pattern resolves its String or Name spelling the way a
;; variant reference in source does.
(define (ctfe-pattern-variant
  [source-names : ci.InternSourceNameSessionHandle]
  [name : (& str)]
  [name-id : i64]
  [payloads : (& ast.AstPatternList)]) : ast.AstPattern
  (ast.ast-pat-variant-id
    (ctfe-string-syntax-name-id source-names name name-id)
    (ast.clone-ast-pattern-list payloads)))

(define (ctfe-eval-pattern-variant-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [payloads-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-string-arg (& name-arg) expr env fuel "pattern-variant")
        [(Ok name name-id name-fuel)
          (match (compiler-ctfe-eval (& payloads-arg) env name-fuel)
            [(Ok payloads-val payloads-fuel)
              (match payloads-val
                [(PatternList payloads)
                  (Ok
                    (Pattern
                      (ctfe-pattern-variant
                        (ctfe-env-source-names env)
                        (& name)
                        name-id
                        (& payloads)))
                    payloads-fuel)]
                [_
                  (ctfe-eval-error
                    expr
                    "pattern-variant expects PatternList payloads")])]
            [(Err diag) (Err diag)])]
        [(Err d) (Err d)]))
    (ctfe-eval-error expr "pattern-variant expects exactly two args")))

(define (ctfe-eval-pattern-list-empty-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 0)
    (Ok (PatternList (ast.ast-pattern-list-new)) fuel)
    (ctfe-eval-error expr "pattern-list-empty expects exactly zero args")))

(define (ctfe-eval-pattern-list-cons-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [head-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [rest-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& head-arg) env fuel)
        [(Ok head-val head-fuel)
          (match head-val
            [(Pattern head-pattern)
              (match (compiler-ctfe-eval (& rest-arg) env head-fuel)
                [(Ok rest-val rest-fuel)
                  (match rest-val
                    [(PatternList rest-patterns)
                      (Ok
                        (PatternList
                          (ast.ast-pattern-cons
                            (& head-pattern)
                            (& rest-patterns)))
                        rest-fuel)]
                    [_
                      (ctfe-eval-error
                        expr
                        "pattern-list-cons tail expects PatternList")])]
                [(Err diag) (Err diag)])]
            [_ (ctfe-eval-error expr "pattern-list-cons head expects Pattern")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "pattern-list-cons expects exactly two args")))

(define (ctfe-pattern-list-bindings-build
  [env : CtfeEnv]
  [prefix : (& str)]
  [count : i64]) : ast.AstPatternList
  (let
    [patterns : ast.AstPatternList (ast.ast-pattern-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (ast.ast-pattern-list-push
        (&mut patterns)
        (let
          [name : String
            (str_cat.str-cat (string.copy prefix) (string.int->string index))]
          [name-id : i64
            (ctfe-materialize-generated-name-id (string.copy name))]
          (ctfe-pat-binding-id
            (ctfe-string-syntax-name-id
              (ctfe-env-source-names env)
              (& name)
              name-id)))))
    patterns))

(define (ctfe-eval-pattern-list-bindings-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [prefix-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [count-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-string-arg
        (& prefix-arg)
        expr
        env
        fuel
        "pattern-list-bindings")
        [(Ok prefix _ prefix-fuel)
          (let
            [count-value
              (try
                (ctfe-eval-i64-arg
                  (& count-arg)
                  expr
                  env
                  prefix-fuel
                  "pattern-list-bindings"))]
            [count : i64 count-value.value]
            [count-fuel : i64 count-value.fuel]
            (cond
              [(< count 0)
                (ctfe-eval-error
                  expr
                  "pattern-list-bindings count must be non-negative")]
              [(> count count-fuel) (ctfe-fuel-exhausted expr)]
              [else
                (Ok
                  (PatternList
                    (ctfe-pattern-list-bindings-build env (& prefix) count))
                  (- count-fuel count))]))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "pattern-list-bindings expects exactly two args")))

(define (ctfe-eval-match-arm-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [pattern-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [body-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& pattern-arg) env fuel)
        [(Ok pattern-val pattern-fuel)
          (match pattern-val
            [(Pattern pattern)
              (match (compiler-ctfe-eval (& body-arg) env pattern-fuel)
                [(Ok body-val body-fuel)
                  (let
                    [body-node : i64
                      (ctfe-syntax-expr-value-node (& body-val) (& env))]
                    (if (>= body-node 0)
                      (Ok
                        (MatchArm (ast.ast-match-arm pattern body-node))
                        body-fuel)
                      (ctfe-eval-error expr "match-arm body expects Expr")))]
                [(Err diag) (Err diag)])]
            [_ (ctfe-eval-error expr "match-arm pattern expects Pattern")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "match-arm expects exactly two args")))

(define (ctfe-eval-match-arm-list-empty-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 0)
    (Ok (MatchArmList (ast.ast-match-arm-list-new)) fuel)
    (ctfe-eval-error expr "match-arm-list-empty expects exactly zero args")))

(define (ctfe-eval-match-arm-list-cons-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [head-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [rest-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& head-arg) env fuel)
        [(Ok head-val head-fuel)
          (match head-val
            [(MatchArm head-arm)
              (match (compiler-ctfe-eval (& rest-arg) env head-fuel)
                [(Ok rest-val rest-fuel)
                  (match rest-val
                    [(MatchArmList rest-arms)
                      (Ok
                        (MatchArmList
                          (ast.ast-match-arm-cons (& head-arm) (& rest-arms)))
                        rest-fuel)]
                    [_
                      (ctfe-eval-error
                        expr
                        "match-arm-list-cons tail expects MatchArmList")])]
                [(Err diag) (Err diag)])]
            [_
              (ctfe-eval-error expr "match-arm-list-cons head expects MatchArm")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "match-arm-list-cons expects exactly two args")))

(define (ctfe-eval-expr-match-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [scrutinee-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [arms-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& scrutinee-arg) env fuel)
        [(Ok scrutinee-val scrutinee-fuel)
          (let
            [scrutinee-node : i64
              (ctfe-syntax-expr-value-node (& scrutinee-val) (& env))]
            (if (>= scrutinee-node 0)
              (match (compiler-ctfe-eval (& arms-arg) env scrutinee-fuel)
                [(Ok arms-val arms-fuel)
                  (match arms-val
                    [(MatchArmList arms)
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (ast.ast-expr-match-with-pools
                            (ctfe-env-syntax-pool-context-live env)
                            scrutinee-node
                            arms)
                          (ctfe-untyped-expr-type))
                        arms-fuel)]
                    [_
                      (ctfe-eval-error
                        expr
                        "expr-match arms expects MatchArmList")])]
                [(Err diag) (Err diag)])
              (ctfe-eval-error expr "expr-match scrutinee expects Expr")))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-match expects exactly two args")))

(define (ctfe-syntax-expr-value-node
  [value : (& CompilerCtfeValue)]
  [env : (& env CtfeEnv)]) : i64
  (match value
    [(Expr node _)
      ;; Plain evaluator expressions can be appended through the active
      ;; parser/transform context while the macro's owning and captured
      ;; syntax snapshots lag behind it. Pull that cursor into the owner,
      ;; then publish it before a syntax builder appends a parent node.
      (ctfe-env-adopt-active-pools! env)
      (ctfe-env-publish-owning-pools! env)
      node]
    [(CapturedExpr node _ pools)
      (ctfe-env-adopt-captured-pools! env pools)
      node]
    [_ -1]))

;; The single-binding scopes built by `for`: `(expr-resource-scope name init
;; cleanup body move-aware?)`, `(expr-let-scope name init body)` and
;; `(expr-shared-let-scope name init body)`.
(define (ctfe-with-resource-expr
  [name-id : i64]
  [init-node : i64]
  [cleanup-node : i64]
  [body-node : i64]
  [move-aware? : bool]) : ast.AstExpr
  (let
    [bindings : ast.AstResourceBindingList (ast.ast-resource-binding-list-new)]
    [body : ast.AstExprList (ast.ast-expr-list-with-capacity 1)]
    (ast.ast-resource-binding-list-push
      (&mut bindings)
      (ast.AstResourceBinding.Binding
        name-id
        init-node
        cleanup-node
        move-aware?))
    (ast.ast-expr-list-push (&mut body) body-node)
    (WithResource (box (ast.AstWithResource.WithResource bindings body)))))

(define (ctfe-expr-let-scope-node
  [pools : ast.AstNodePoolContext]
  [name-id : i64]
  [init-node : i64]
  [body-node : i64]) : i64
  (let
    [bindings : ast.AstLetBindingList (ast.ast-let-binding-list-new)]
    (ast.ast-let-binding-list-push
      (&mut bindings)
      (ast.ast-let-binding-id name-id No init-node))
    (ast.ast-expr-let-with-pools pools bindings body-node)))

;; A reusable shared-reference binding that does not move a caller-owned
;; place: an rvalue first gets a hidden lexical owner, mirroring
;; `expr-shared-call1` while allowing multiple uses in `body`.
(define (ctfe-expr-shared-let-scope-node
  [state : CompilerCtfeMacroState]
  [pools : ast.AstNodePoolContext]
  [name-id : i64]
  [init-node : i64]
  [body-node : i64]) : i64
  (let
    [direct? : bool
      (ctfe-expr-borrowable-place-node-with-pools? (& pools) init-node)]
    [owner-name : i64
      (if direct?
        -1
        (ctfe-fresh-shared-local-id state "__tl_ctfe_shared_scope"))]
    [owner-node : i64
      (if direct?
        -1
        (ast.ast-node-pool-context-expr-push pools (Var owner-name)))]
    [borrow-node : i64
      (ast.ast-expr-borrow-with-pools
        pools
        false
        Inferred
        (if direct?
          init-node
          owner-node))]
    [borrow-body : i64
      (ctfe-expr-let-scope-node pools name-id borrow-node body-node)]
    (if direct?
      borrow-body
      (ctfe-expr-let-scope-node pools owner-name init-node borrow-body))))

(define (ctfe-eval-expr-resource-scope-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 5)
    (let
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [init-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [cleanup-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      [body-arg : ast.AstExpr (ctfe-expr-arg args 3 env)]
      [move-aware-arg : ast.AstExpr (ctfe-expr-arg args 4 env)]
      (match (ctfe-eval-syntax-name-arg
        (& name-arg)
        expr
        env
        fuel
        "expr-resource-scope")
        [(Ok name-id name-fuel)
          (match (compiler-ctfe-eval (& init-arg) env name-fuel)
            [(Ok init-value init-fuel)
              (match (compiler-ctfe-eval (& cleanup-arg) env init-fuel)
                [(Ok cleanup-value cleanup-fuel)
                  (match (compiler-ctfe-eval (& body-arg) env cleanup-fuel)
                    [(Ok body-value body-fuel)
                      (match (compiler-ctfe-eval
                        (& move-aware-arg)
                        env
                        body-fuel)
                        [(Ok move-aware-value next-fuel)
                          (match move-aware-value
                            [(Bool move-aware?)
                              (let
                                [init-node : i64
                                  (ctfe-syntax-expr-value-node
                                    (& init-value)
                                    (& env))]
                                [cleanup-node : i64
                                  (ctfe-syntax-expr-value-node
                                    (& cleanup-value)
                                    (& env))]
                                [body-node : i64
                                  (ctfe-syntax-expr-value-node
                                    (& body-value)
                                    (& env))]
                                (if (or
                                  (< init-node 0)
                                  (< cleanup-node 0)
                                  (< body-node 0))
                                  (ctfe-eval-error
                                    expr
                                    (cdiag.compiler-diagnostic-typecheck-tagged
                                      (TypeMismatch)
                                      "expr-resource-scope init, cleanup, and body expect Expr"))
                                  (Ok
                                    (ctfe-syntax-expr-value
                                      env
                                      (ctfe-syntax-ast-push
                                        env
                                        (&
                                          (ctfe-with-resource-expr
                                            name-id
                                            init-node
                                            cleanup-node
                                            body-node
                                            move-aware?)))
                                      (ctfe-untyped-expr-type))
                                    next-fuel)))]
                            [_
                              (ctfe-eval-error
                                expr
                                "expr-resource-scope move-aware expects bool")])]
                        [(Err diag) (Err diag)])]
                    [(Err diag) (Err diag)])]
                [(Err diag) (Err diag)])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-resource-scope expects exactly five args")))

(define (ctfe-eval-syntax-expr-args
  [args : (& ast.AstExprList)]
  [index : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [builder-name : String]) : ResultCtfeQuoteExprList
  (if (>= index args.len)
    (Ok (ast.ast-expr-list-new) fuel)
    (match (compiler-ctfe-eval (& (ctfe-expr-arg args index env)) env fuel)
      [(Ok value value-fuel)
        (let
          [node : i64 (ctfe-syntax-expr-value-node (& value) (& env))]
          (if (< node 0)
            (Err
              (ctfe-evaluation-error
                expr
                (str_cat.str-cat builder-name " expects Expr arguments")))
            (match (ctfe-eval-syntax-expr-args
              args
              (+ index 1)
              expr
              env
              value-fuel
              builder-name)
              [(Ok rest next-fuel)
                (Ok (ast.ast-expr-cons node (& rest)) next-fuel)]
              [(Err diag) (Err diag)])))]
      [(Err diag) (Err diag)])))

;; The `for` loop-protocol nodes: mode 0 is expr-for-owned-state over four Expr
;; nodes, mode 1 expr-for-owned-step over five, and mode 2
;; expr-for-owned-step-typed over six.
(define (ctfe-expr-for-owned-arity [mode : i64]) : i64
  (match mode
    [0 4]
    [1 5]
    [2 6]
    [_ -1]))

(define (ctfe-expr-for-owned-node
  [pools : ast.AstNodePoolContext]
  [mode : i64]
  [nodes : (& nodes ast.AstExprList)]) : i64
  (if (= mode 0)
    (ast.ast-expr-for-owned-state-with-pools
      pools
      (ast.ast-expr-list-get nodes 0 0)
      (ast.ast-expr-list-get nodes 1 0)
      (ast.ast-expr-list-get nodes 2 0)
      (ast.ast-expr-list-get nodes 3 0))
    (ast.ast-expr-for-owned-step-with-pools
      pools
      (ast.ast-expr-list-get nodes 0 0)
      (ast.ast-expr-list-get nodes 1 0)
      (ast.ast-expr-list-get nodes 2 0)
      (if (= mode 2)
        (ast.ast-expr-list-get nodes 3 0)
        -1)
      (ast.ast-expr-list-get
        nodes
        (if (= mode 2)
          4
          3)
        0)
      (ast.ast-expr-list-get
        nodes
        (if (= mode 2)
          5
          4)
        0))))

(define (ctfe-eval-expr-for-owned-call
  [mode : i64]
  [builder-name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (let
    [expected-count : i64 (ctfe-expr-for-owned-arity mode)]
    (if (= args.len expected-count)
      (match (ctfe-eval-syntax-expr-args args 0 expr env fuel builder-name)
        [(Ok nodes next-fuel)
          (Ok
            (ctfe-syntax-expr-value
              env
              (ctfe-expr-for-owned-node
                (ctfe-env-syntax-pool-context-live env)
                mode
                (& nodes))
              (ctfe-untyped-expr-type))
            next-fuel)]
        [(Err diag) (Err diag)])
      (ctfe-eval-error
        expr
        (str_cat.str-cat
          builder-name
          " expects exactly "
          (string.int->string expected-count)
          " args")))))

(define (ctfe-eval-expr-let-scope-call
  [shared? : bool]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 3)
    (let
      [name : String
        (if shared?
          "expr-shared-let-scope"
          "expr-let-scope")]
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [init-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [body-arg : ast.AstExpr (ctfe-expr-arg args 2 env)]
      (match (ctfe-eval-syntax-name-arg (& name-arg) expr env fuel name)
        [(Ok name-id name-fuel)
          (match (compiler-ctfe-eval (& init-arg) env name-fuel)
            [(Ok init-value init-fuel)
              (match (compiler-ctfe-eval (& body-arg) env init-fuel)
                [(Ok body-value next-fuel)
                  (let
                    [init-node : i64
                      (ctfe-syntax-expr-value-node (& init-value) (& env))]
                    [body-node : i64
                      (ctfe-syntax-expr-value-node (& body-value) (& env))]
                    (if (or (< init-node 0) (< body-node 0))
                      (ctfe-eval-error
                        expr
                        (if shared?
                          "expr-shared-let-scope init and body expect Expr"
                          "expr-let-scope init and body expect Expr"))
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (if shared?
                            (ctfe-expr-shared-let-scope-node
                              (ctfe-env-macro-state env)
                              (ctfe-env-syntax-pool-context env)
                              name-id
                              init-node
                              body-node)
                            (ctfe-expr-let-scope-node
                              (ctfe-env-syntax-pool-context-live env)
                              name-id
                              init-node
                              body-node))
                          (ctfe-untyped-expr-type))
                        next-fuel)))]
                [(Err diag) (Err diag)])]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (if shared?
        "expr-shared-let-scope expects exactly three args"
        "expr-let-scope expects exactly three args"))))

(define (ctfe-eval-expr-set-var-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [name-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [value-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (ctfe-eval-syntax-name-arg
        (& name-arg)
        expr
        env
        fuel
        "expr-set-var")
        [(Ok name-id name-fuel)
          (match (compiler-ctfe-eval (& value-arg) env name-fuel)
            [(Ok value next-fuel)
              (let
                [value-node : i64
                  (ctfe-syntax-expr-value-node (& value) (& env))]
                (if (>= value-node 0)
                  (Ok
                    (ctfe-syntax-expr-value
                      env
                      (ast.ast-expr-set-id-with-pools
                        (ctfe-env-syntax-pool-context-live env)
                        name-id
                        value-node)
                      (Unit))
                    next-fuel)
                  (ctfe-eval-error expr "expr-set-var value expects Expr")))]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-set-var expects exactly two args")))

(define (ctfe-expr-begin-unit-node
  [items : (& ast.AstExprList)]
  [pools : ast.AstNodePoolContext]) : i64
  (let
    [out : ast.AstExprList (ast.ast-expr-list-with-capacity (+ items.len 1))]
    (ast.ast-expr-list-append-from (&mut out) items 0)
    (ast.ast-expr-list-push
      (&mut out)
      (ast.ast-node-pool-context-expr-push pools (Literal (Unit))))
    (ast.ast-node-pool-context-expr-push pools (Begin out))))

(define (ctfe-eval-expr-begin-unit-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [items-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& items-arg) env fuel)
        [(Ok items-value next-fuel)
          (match items-value
            [(CapturedExprList items pools)
              (Ok
                (CapturedExpr
                  (ctfe-expr-begin-unit-node (& items) pools)
                  ;; Preserve the captured pool owner in the returned value.
                  (Unit)
                  pools)
                next-fuel)]
            [(ExprList items)
              (let
                [pools : ast.AstNodePoolContext
                  (ctfe-env-syntax-pool-context-live env)]
                (Ok
                  (CapturedExpr
                    (ctfe-expr-begin-unit-node (& items) pools)
                    (Unit)
                    pools)
                  next-fuel))]
            [_ (ctfe-eval-error expr "expr-begin-unit expects ExprList")])]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "expr-begin-unit expects exactly one arg"))))

(define (ctfe-eval-expr-not-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [value-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (compiler-ctfe-eval (& value-arg) env fuel)
        [(Ok value next-fuel)
          (let
            [value-node : i64 (ctfe-syntax-expr-value-node (& value) (& env))]
            (if (>= value-node 0)
              (Ok
                (ctfe-syntax-expr-value
                  env
                  (ast.ast-expr-unary-with-pools
                    (ctfe-env-syntax-pool-context-live env)
                    (Not)
                    value-node)
                  (Bool))
                next-fuel)
              (ctfe-eval-error expr "expr-not expects Expr")))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "expr-not expects exactly one arg"))))

(define (ctfe-eval-expr-while-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 2)
    (let
      [condition-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [body-arg : ast.AstExpr (ctfe-expr-arg args 1 env)]
      (match (compiler-ctfe-eval (& condition-arg) env fuel)
        [(Ok condition-value condition-fuel)
          (let
            [condition-node : i64
              (ctfe-syntax-expr-value-node (& condition-value) (& env))]
            (if (>= condition-node 0)
              (match (compiler-ctfe-eval (& body-arg) env condition-fuel)
                [(Ok body-value next-fuel)
                  (let
                    [body-node : i64
                      (ctfe-syntax-expr-value-node (& body-value) (& env))]
                    (if (>= body-node 0)
                      (Ok
                        (ctfe-syntax-expr-value
                          env
                          (ast.ast-expr-while-with-pools
                            (ctfe-env-syntax-pool-context-live env)
                            condition-node
                            body-node)
                          (Unit))
                        next-fuel)
                      (ctfe-eval-error expr "expr-while body expects Expr")))]
                [(Err diag) (Err diag)])
              (ctfe-eval-error expr "expr-while condition expects Expr")))]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error expr "expr-while expects exactly two args")))

;; `(syntax-name-fresh text)`: the generated syntax identity for a spelling.
(define (ctfe-syntax-name-fresh [text : String]) : CompilerCtfeValue
  (Name (string.copy text) (ctfe-materialize-generated-name-id text)))

(define (ctfe-eval-syntax-name-fresh-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (let
      [text-arg : ast.AstExpr (ctfe-expr-arg args 0 env)]
      (match (ctfe-eval-string-arg
        (& text-arg)
        expr
        env
        fuel
        "syntax-name-fresh")
        [(Ok text _ next-fuel) (Ok (ctfe-syntax-name-fresh text) next-fuel)]
        [(Err diag) (Err diag)]))
    (ctfe-eval-error
      expr
      (cdiag.compiler-diagnostic-typecheck-tagged
        (ArityMismatch)
        "syntax-name-fresh expects exactly one arg"))))

(define (ctfe-direct-inspector-expr-result
  [node : i64]
  [ty : ast.AstType]
  [pools : ast.AstNodePoolContext]
  [captured? : bool]) : CompilerCtfeValue
  (if captured?
    (CapturedExpr node ty pools)
    (Expr node ty)))

(define (ctfe-direct-inspector-expr-call-with-pools
  [name : String]
  [node : i64]
  [ty : (& ast.AstType)]
  [pools : ast.AstNodePoolContext]
  [captured? : bool]
  [env : (& env CtfeEnv)]
  [fuel : i64]) : ResultCtfe
  (let
    [inspected : ast.AstExpr
      (ast.ast-expr-unspan-with-pools
        pools
        (& (ast.ast-node-pool-context-expr-get pools node)))]
    (cond
      [(string.eq name "expr-bool?")
        (Ok
          (Bool
            (match inspected
              [(Literal (Bool _)) true]
              [_ false]))
          fuel)]
      [(string.eq name "expr-bool-value")
        (Ok
          (Bool
            (match inspected
              [(Literal (Bool found)) found]
              [_ false]))
          fuel)]
      [(string.eq name "expr-if?")
        (Ok
          (Bool
            (match inspected
              [(If _ _ _) true]
              [_ false]))
          fuel)]
      ;; Project through the same marker chain as native CTFE. The spans on
      ;; a captured call's arguments still belong to the call's source file.
      [(string.eq name "expr-call-args")
        (Ok
          (match inspected
            [(Call _ call-args)
              (let
                [wrapped : ast.AstExprList
                  (ctfe-expr-list-rewrap-macro-expansions-with-pools
                    pools
                    node
                    call-args)]
                (ctfe-env-adopt-captured-pools! env pools)
                (if captured?
                  (CapturedExprList wrapped pools)
                  (ExprList wrapped)))]
            [_ (ExprList (ast.ast-expr-list-new))])
          fuel)]
      [else
        (match inspected
          [(If cond then-expr else-expr)
            (let
              [child : i64
                (ctfe-expr-rewrap-macro-expansions-with-pools
                  pools
                  node
                  (cond
                    [(string.eq name "expr-if-cond") cond]
                    [(string.eq name "expr-if-then") then-expr]
                    [else else-expr]))]
              (ctfe-env-adopt-captured-pools! env pools)
              (Ok
                (ctfe-direct-inspector-expr-result
                  child
                  (if (string.eq name "expr-if-cond")
                    (Bool)
                    (ast.clone-ast-type ty))
                  pools
                  captured?)
                fuel))]
          [_
            (Ok
              (ctfe-direct-inspector-expr-result
                node
                (ast.clone-ast-type ty)
                pools
                captured?)
              fuel)])])))

(define (ctfe-direct-inspector-clause-result
  [node : i64]
  [pools : ast.AstNodePoolContext]
  [captured? : bool]) : CompilerCtfeValue
  (if captured?
    (CapturedExpr node (ctfe-untyped-expr-type) pools)
    (Expr node (ctfe-untyped-expr-type))))

(define (ctfe-direct-inspector-clause-call
  [name : String]
  [clause : ast.AstExprClause]
  [pools : ast.AstNodePoolContext]
  [captured? : bool]
  [fuel : i64]) : ResultCtfe
  (Ok
    (ctfe-direct-inspector-clause-result
      (if (string.eq name "expr-clause-first")
        clause.first
        clause.second)
      pools
      captured?)
    fuel))

(define (ctfe-direct-inspector-clause-name? [name : (& name str)]) : bool
  (or
    (string.eq name "expr-clause-first")
    (string.eq name "expr-clause-second")))

(define (ctfe-direct-inspector-type-error
  [name : String]
  [expected : String]
  [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error expr (str_cat.str-cat name " expects " expected)))

(define (ctfe-eval-comptime-direct-inspector-value
  [name : String]
  [value : (& CompilerCtfeValue)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (ctfe-direct-inspector-clause-name? name)
    (match value
      [(ExprClause clause)
        (ctfe-direct-inspector-clause-call
          name
          clause
          (ctfe-env-pools env)
          false
          fuel)]
      [(CapturedExprClause clause pools)
        (ctfe-direct-inspector-clause-call name clause pools true fuel)]
      [_ (ctfe-direct-inspector-type-error name "ExprClause" expr)])
    (match value
      [(Expr node ty)
        (ctfe-env-adopt-active-pools! (& env))
        (ctfe-direct-inspector-expr-call-with-pools
          name
          node
          (& ty)
          (ctfe-env-pools env)
          false
          (& env)
          fuel)]
      [(CapturedExpr node ty pools)
        (ctfe-direct-inspector-expr-call-with-pools
          name
          node
          (& ty)
          pools
          true
          (& env)
          fuel)]
      [_ (ctfe-direct-inspector-type-error name "Expr" expr)])))

(define (ctfe-eval-comptime-direct-inspector-call
  [name : String]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 1)
    (match (compiler-ctfe-eval (& (ctfe-expr-arg args 0 env)) env fuel)
      [(Ok value next-fuel)
        (ctfe-eval-comptime-direct-inspector-value
          name
          (& value)
          expr
          env
          next-fuel)]
      [(Err diag) (Err diag)])
    (ctfe-eval-error expr (str_cat.str-cat name " expects exactly one arg"))))

;; Dispatch a comptime call. Layout and reflection queries are compile-time-only
;; compiler metadata; selected String and Expr helpers make that metadata usable
;; in generator decisions without lowering it as runtime values.
(define (ctfe-unsupported-call
  [expr : (& ast.AstExpr)]
  [raw-name : String]
  [raw-id : i64]
  [call-name : String]
  [call-id : i64])
  (:cold) : ResultCtfe
  (ctfe-eval-error
    expr
    (str_cat.str-cat
      "unsupported compile-time call "
      raw-name
      "#"
      (string.int->string raw-id)
      " resolved as "
      call-name
      "#"
      (string.int->string call-id))))

(define (ctfe-eval-call
  [func : (& ast.AstExpr)]
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools (& env))) func)
    [(Var candidate)
      (let
        [name : i64
          (cis.intern-expression-name-fallback-id
            (ctfe-env-structural-session env)
            candidate)]
        ;; A macro identity's spelling: a definition-site global, or a Decls
        ;; output's free name that its output scope has yet to settle.
        [raw-id : i64
          (match (cis.intern-structural-session-macro-global-record-for-raw
            (ctfe-env-structural-session env)
            name)
            [(Some record) record.source-name-id]
            [(No)
              (match (cis.intern-structural-session-macro-local-record-for-raw
                (ctfe-env-structural-session env)
                name)
                [(Some record) record.source-name-id]
                [(No) name])])]
        [call-id : i64 (ctfe-comptime-helper-call-name-id raw-id)]
        (cond
          [(= call-id (ctfe-builtin "expr-bool"))
            (ctfe-eval-syntax-leaf-call (BoolLeaf) args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-var"))
            (ctfe-eval-expr-var-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-list-fold-if"))
            (ctfe-eval-fold-if-call false args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-clause-list-fold-if"))
            (ctfe-eval-fold-if-call true args expr env fuel)]
          [(= call-id (ctfe-builtin "string-slice"))
            (ctfe-eval-comptime-string-slice-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-int"))
            (ctfe-eval-syntax-leaf-call (IntLeaf) args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-string"))
            (ctfe-eval-syntax-leaf-call (StringLeaf) args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-binary-data"))
            (ctfe-eval-syntax-leaf-call (BinaryDataLeaf) args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-string?"))
            (ctfe-eval-expr-string-inspector-call false args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-string-value"))
            (ctfe-eval-expr-string-inspector-call true args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-struct-get"))
            (ctfe-eval-expr-struct-get-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-tuple-ref"))
            (ctfe-eval-expr-tuple-ref-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-struct-set"))
            (ctfe-eval-expr-struct-set-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-mut-borrow"))
            (ctfe-eval-expr-borrow-call
              true
              "expr-mut-borrow"
              args
              expr
              env
              fuel)]
          [(= call-id (ctfe-builtin "expr-borrow"))
            (ctfe-eval-expr-borrow-call false "expr-borrow" args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-array-ref"))
            (ctfe-eval-expr-binary-place-call false args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-replace"))
            (ctfe-eval-expr-binary-place-call true args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-call"))
            (ctfe-eval-expr-call-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-list-empty"))
            (ctfe-eval-expr-list-empty-call args expr fuel)]
          [(= call-id (ctfe-builtin "expr-list-cons"))
            (ctfe-eval-expr-list-cons-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-mut-call0"))
            (ctfe-eval-expr-mut-call
              args
              expr
              env
              fuel
              0
              "expr-mut-call0 expects exactly two args")]
          [(= call-id (ctfe-builtin "expr-mut-call1"))
            (ctfe-eval-expr-mut-call
              args
              expr
              env
              fuel
              1
              "expr-mut-call1 expects exactly three args")]
          [(= call-id (ctfe-builtin "expr-mut-call2"))
            (ctfe-eval-expr-mut-call
              args
              expr
              env
              fuel
              2
              "expr-mut-call2 expects exactly four args")]
          [(= call-id (ctfe-builtin "expr-splice"))
            (ctfe-eval-syntax-leaf-call (SpliceLeaf) args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-if"))
            (ctfe-eval-expr-if-call args expr env fuel)]
          [(= call-id (ctfe-builtin "pattern-wildcard"))
            (ctfe-eval-pattern-wildcard-call args expr fuel)]
          [(= call-id (ctfe-builtin "pattern-binding"))
            (ctfe-eval-pattern-binding-call args expr env fuel)]
          [(= call-id (ctfe-builtin "pattern-binding-typed"))
            (ctfe-eval-pattern-binding-typed-call args expr env fuel)]
          [(= call-id (ctfe-builtin "pattern-variant"))
            (ctfe-eval-pattern-variant-call args expr env fuel)]
          [(= call-id (ctfe-builtin "pattern-list-empty"))
            (ctfe-eval-pattern-list-empty-call args expr fuel)]
          [(= call-id (ctfe-builtin "pattern-list-cons"))
            (ctfe-eval-pattern-list-cons-call args expr env fuel)]
          [(= call-id (ctfe-builtin "pattern-list-bindings"))
            (ctfe-eval-pattern-list-bindings-call args expr env fuel)]
          [(= call-id (ctfe-builtin "match-arm"))
            (ctfe-eval-match-arm-call args expr env fuel)]
          [(= call-id (ctfe-builtin "match-arm-list-empty"))
            (ctfe-eval-match-arm-list-empty-call args expr fuel)]
          [(= call-id (ctfe-builtin "match-arm-list-cons"))
            (ctfe-eval-match-arm-list-cons-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-match"))
            (ctfe-eval-expr-match-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-resource-scope"))
            (ctfe-eval-expr-resource-scope-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-let-scope"))
            (ctfe-eval-expr-let-scope-call false args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-set-var"))
            (ctfe-eval-expr-set-var-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-begin-unit"))
            (ctfe-eval-expr-begin-unit-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-not"))
            (ctfe-eval-expr-not-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-while"))
            (ctfe-eval-expr-while-call args expr env fuel)]
          [(= call-id (ctfe-builtin "syntax-name-fresh"))
            (ctfe-eval-syntax-name-fresh-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-type"))
            (ctfe-eval-expr-type-call args expr env fuel)]
          [(= call-id (ctfe-builtin "type-expr"))
            (ctfe-eval-type-expr-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-lambda1"))
            (ctfe-eval-expr-lambda1-call args expr env fuel)]
          [(= call-id (ctfe-builtin "module-name"))
            (ctfe-eval-module-name-call args expr env fuel)]
          [(= call-id (ctfe-builtin "module-export-macro?"))
            (ctfe-eval-module-export-macro-call args expr env fuel)]
          [(= call-id (ctfe-builtin "module-hook"))
            (ctfe-eval-module-hook-call args expr env fuel)]
          [(= call-id (ctfe-builtin "current-module"))
            (if (= args.len 0)
              (Ok
                (ctfe-current-module
                  (ctfe-env-macro-state (& env))
                  (ctfe-env-structural-session (& env)))
                fuel)
              (ctfe-eval-error expr "current-module expects no arguments"))]
          [(= call-id (ctfe-builtin "module-value?"))
            (ctfe-eval-module-value-call "module-value?" 0 args expr env fuel)]
          [(= call-id (ctfe-builtin "borrowed-owner-hook"))
            (ctfe-eval-borrowed-owner-hook-call args expr env fuel)]
          [(= call-id (ctfe-builtin "module-value-type"))
            (ctfe-eval-module-value-call
              "module-value-type"
              1
              args
              expr
              env
              fuel)]
          [(= call-id (ctfe-builtin "module-value-expr"))
            (ctfe-eval-module-value-call
              "module-value-expr"
              2
              args
              expr
              env
              fuel)]
          [(= call-id (ctfe-builtin "function-shared-borrow-returns-string?"))
            (ctfe-eval-function-shared-borrow-returns-string-call
              args
              expr
              env
              fuel)]
          [(= call-id (ctfe-builtin "expr-shared-call1"))
            (ctfe-eval-expr-shared-call1-call args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-shared-let-scope"))
            (ctfe-eval-expr-let-scope-call true args expr env fuel)]
          [(= call-id (ctfe-builtin "expr-list-type-nth"))
            (ctfe-eval-expr-list-type-nth-call args expr env fuel)]
          [else
            (let
              [raw-name : String (ci.intern-str raw-id)]
              [lookup-name : String
                (ctfe-hygiene-global-call-name (& raw-name))]
              [lookup-id : i64 raw-id]
              [call-name : String
                (if (= call-id lookup-id)
                  (string.copy lookup-name)
                  (ci.intern-str call-id))]
              [private-admitted? : bool
                (or
                  (not (cbi.compiler-builtin-private-intrinsic-id? lookup-id))
                  (ctfe-private-intrinsic-admitted? (& env) name))]
              [string-helper-candidate : bool
                (and
                  private-admitted?
                  (ctfe-string-helper-candidate-name-id?
                    (& lookup-name)
                    lookup-id))]
              (cond
                [(or
                    (string.eq call-name "expr-for-owned-state")
                    (string.eq lookup-name "expr-for-owned-state"))
                  (ctfe-eval-expr-for-owned-call
                    0
                    "expr-for-owned-state"
                    args
                    expr
                    env
                    fuel)]
                [(or
                    (string.eq call-name "expr-for-owned-step")
                    (string.eq lookup-name "expr-for-owned-step"))
                  (ctfe-eval-expr-for-owned-call
                    1
                    "expr-for-owned-step"
                    args
                    expr
                    env
                    fuel)]
                [(or
                    (string.eq call-name "expr-for-owned-step-typed")
                    (string.eq lookup-name "expr-for-owned-step-typed"))
                  (ctfe-eval-expr-for-owned-call
                    2
                    "expr-for-owned-step-typed"
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-size-align-id? lookup-id)
                  (ctfe-eval-size-align-query lookup-name args expr env fuel)]
                [(ctfe-builtin-offset-of-id? lookup-id)
                  (ctfe-eval-offset-query args expr env fuel)]
                [(ctfe-builtin-reflection-id? call-id)
                  (ctfe-eval-reflection-query
                    call-name
                    call-id
                    args
                    expr
                    env
                    fuel)]
                [(and
                    string-helper-candidate
                    (ctfe-string-eq-helper-name-id? (& lookup-name) lookup-id))
                  (ctfe-eval-string-eq-call lookup-name args expr env fuel)]
                [(ctfe-builtin-string-build-id? call-id)
                  (ctfe-eval-string-append-call call-name args expr env fuel)]
                [(and
                    string-helper-candidate
                    (ctfe-string-length-helper-name-id?
                      (& lookup-name)
                      lookup-id))
                  (ctfe-eval-string-length-call lookup-name args expr env fuel)]
                [(and
                    string-helper-candidate
                    (ctfe-string-ref-helper-name-id? (& lookup-name) lookup-id))
                  (ctfe-eval-string-ref-call lookup-name args expr env fuel)]
                [(and
                    string-helper-candidate
                    (ctfe-string-to-int-helper-name-id?
                      (& lookup-name)
                      lookup-id))
                  (ctfe-eval-string-to-int-call lookup-name args expr env fuel)]
                [(ctfe-builtin-int-to-string-id? call-id)
                  (ctfe-eval-int-to-string-call args expr env fuel)]
                [(ctfe-builtin-sequence-length-id? call-id)
                  (ctfe-eval-comptime-sequence-length-call
                    call-name
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-sequence-nth-id? call-id)
                  (ctfe-eval-comptime-sequence-nth-call
                    call-name
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-expr-binding-clause-inspector-id? call-id)
                  (ctfe-eval-expr-binding-clause-inspector-call
                    call-name
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-direct-inspector-id? call-id)
                  (ctfe-eval-comptime-direct-inspector-call
                    call-name
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-expr-clause-list-inspector-id? call-id)
                  (ctfe-eval-expr-clause-list-inspector-call
                    call-name
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-expr-binding-clause-list-inspector-id? call-id)
                  (ctfe-eval-expr-binding-clause-list-inspector-call
                    call-name
                    args
                    expr
                    env
                    fuel)]
                [(ctfe-builtin-comptime-error-id? call-id)
                  (ctfe-eval-comptime-error-call args expr env fuel)]
                [(and
                    private-admitted?
                    (cbi.compiler-builtin-typecheck-float-sqrt-id? lookup-id))
                  (ctfe-eval-error
                    expr
                    "compile-time square root is not supported; use __tl_float_sqrt at runtime")]
                [(and
                    private-admitted?
                    (cbi.compiler-builtin-typecheck-float-mul-add-id? lookup-id))
                  (ctfe-eval-float-mul-add-call args expr env fuel)]
                [else
                  (ctfe-unsupported-call expr raw-name raw-id call-name call-id)]))]))]
    [_ (ctfe-unsupported-form expr)]))

;; Evaluate `__tl_float_mul_add` through the exact integer-arithmetic reference
;; routine (`stdlib.math.math-fma-bits`), never via host `a * b + c`.
(define (ctfe-eval-float-mul-add-call
  [args : (& ast.AstExprList)]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (= args.len 3)
    (let
      [arg0 : ast.AstExpr (ctfe-expr-arg args 0 env)]
      [arg1 : ast.AstExpr (ctfe-expr-arg args 1 env)]
      [arg2 : ast.AstExpr (ctfe-expr-arg args 2 env)]
      (match (compiler-ctfe-eval (& arg0) (& env) fuel)
        [(Err d) (Err d)]
        [(Ok v0 f1)
          (match v0
            [(F64 a)
              (match (compiler-ctfe-eval (& arg1) (& env) f1)
                [(Err d) (Err d)]
                [(Ok v1 f2)
                  (match v1
                    [(F64 b)
                      (match (compiler-ctfe-eval (& arg2) (& env) f2)
                        [(Err d) (Err d)]
                        [(Ok v2 f3)
                          (match v2
                            [(F64 c)
                              (ctfe-float-result
                                (cfloat.compiler-float-f64-mul-add a b c)
                                false
                                expr
                                f3)]
                            [_
                              (ctfe-eval-error
                                expr
                                "typecheck: __tl_float_mul_add operands must have the same float type")])])]
                    [_
                      (ctfe-eval-error
                        expr
                        "typecheck: __tl_float_mul_add operands must have the same float type")])])]
            [(F32 a)
              (let
                [want-f32 : ast.AstMaybeType (ast.AstMaybeType.Some (F32))]
                (match (ctfe-eval-expected (& arg1) (& env) f1 (& want-f32))
                  [(Err d) (Err d)]
                  [(Ok v1 f2)
                    (match v1
                      [(F32 b)
                        (match (ctfe-eval-expected
                          (& arg2)
                          (& env)
                          f2
                          (& want-f32))
                          [(Err d) (Err d)]
                          [(Ok v2 f3)
                            (match v2
                              [(F32 c)
                                (ctfe-float-result
                                  (cfloat.compiler-float-f32-mul-add-as-f64
                                    a
                                    b
                                    c)
                                  true
                                  expr
                                  f3)]
                              [_
                                (ctfe-eval-error
                                  expr
                                  "typecheck: __tl_float_mul_add operands must have the same float type")])])]
                      [_
                        (ctfe-eval-error
                          expr
                          "typecheck: __tl_float_mul_add operands must have the same float type")])]))]
            [_
              (ctfe-eval-error
                expr
                "typecheck: __tl_float_mul_add expects f64 or f32")])]))
    (ctfe-eval-error
      expr
      "typecheck: __tl_float_mul_add expects exactly three arguments")))

;; Shared "unsupported compile-time form" diagnostic for ordinary calls.
(define (ctfe-unsupported-form [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error
    expr
    (str_cat.str-cat
      "'"
      (ctfe-describe-expr expr)
      "' is not supported in compile-time evaluation")))

(define (ctfe-eval-var
  [name-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        (ctfe-env-structural-session env)
        name-id
        name-id)]
    (if (and
      (ci.intern-renderable-id? source-id)
      (not (ci.intern-qualified? source-id))
      (ci.intern-dotted? source-id))
      (let
        [root-id : i64 (ci.intern-leading-dot-id source-id)]
        (match (ctfe-env-lookup-id env root-id)
          [(Some _)
            (ctfe-int-kind-reset
              (ctfe-eval-dotted-var-source source-id expr env fuel))]
          [(None) (ctfe-eval-var-direct name-id expr env fuel)]))
      (ctfe-eval-var-direct name-id expr env fuel))))

(define (ctfe-eval-var-direct
  [name-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  ;; One walk reads the value and, for an integer, its binding's kind.
  (let
    [store : CtfeEnvArena (ctfe-env-arena-read env.arena-store)]
    [slot : i64 (ctfe-env-find-slot store env.head name-id)]
    (if (< slot 0)
      (ctfe-eval-error
        expr
        (str_cat.str-cat
          "compile-time evaluation cannot reference runtime variable '"
          (ctfe-name-text-for-session
            (compiler-ctfe-macro-state-structural-session
              (ctfe-env-macro-state env))
            name-id)
          "'"))
      (let
        [binding : CtfeEnvBinding (ctfe-env-arena-binding-at store slot)]
        (match (& binding.value)
          [(I64 _)
            (set! ctfe-int-result-kind (ctfe-int-binding-kind (& binding.ty)))]
          [_ unit])
        (Ok binding.value fuel)))))

;; Dotted public places remain parser-owned Var nodes until semantic context can
;; distinguish a bound leading local from a module-qualified name. CTFE has the
;; same context in its value environment: once the leading name is bound,
;; reconstruct the projection chain from intern metadata and use the existing
;; well-known stdlib.comptime field evaluator at each step.
(define (ctfe-eval-dotted-var-source
  [source-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (if (ci.intern-dotted? source-id)
    (if (<= fuel 0)
      (ctfe-fuel-exhausted expr)
      (match (ctfe-eval-dotted-var-source
        (ci.intern-dotted-prefix-id source-id)
        expr
        env
        (- fuel 1))
        [(Ok value next-fuel)
          (ctfe-eval-struct-get-value
            (& value)
            (ci.intern-dotted-final-id source-id)
            expr
            next-fuel)]
        [(Err diag) (Err diag)]))
    (ctfe-eval-var-direct source-id expr env fuel)))

(define (ctfe-eval-box-get-value
  [value : CompilerCtfeValue]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (match value
    [(TypeInfoBox ty) (Ok (TypeInfo ty) fuel)]
    [_
      (ctfe-eval-error
        expr
        "box-get in compile-time evaluation requires a TypeInfo box")]))

(define (ctfe-eval-box-get
  [inner-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (compiler-ctfe-eval-id inner-id (& env) fuel)
    [(Ok value next-fuel) (ctfe-eval-box-get-value value expr next-fuel)]
    [(Err diag) (Err diag)]))

(define (ctfe-comptime-field-error [field : i64] [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error
    expr
    (str_cat.str-cat
      "unsupported stdlib.comptime field '"
      (ci.intern-str field)
      "'")))

(define (ctfe-pattern-list-length [lst : (& lst ast.AstPatternList)]) : i64
  lst.len)

(define (ctfe-match-arm-list-length [lst : (& lst ast.AstMatchArmList)]) : i64
  lst.len)

(define (ctfe-struct-get-sequence-length [value : (& CompilerCtfeValue)]) : i64
  (match value
    [(ExprList nodes) (ctfe-expr-list-length nodes)]
    [(CapturedExprList nodes pools) (ctfe-expr-list-length nodes)]
    [(ExprClauseList clauses) (ctfe-expr-clause-list-length clauses)]
    [(CapturedExprClauseList clauses pools)
      (ctfe-expr-clause-list-length clauses)]
    [(ExprBindingClauseList clauses)
      (ctfe-expr-binding-clause-list-length clauses)]
    [(PatternList patterns) (ctfe-pattern-list-length patterns)]
    [(MatchArmList arms) (ctfe-match-arm-list-length arms)]
    [(TypeInfoList items) (ast.ast-type-list-len items)]
    [(TypeFieldList fields) fields.len]
    [(TypeVariantPayloadList payloads) (ast.ast-type-list-len payloads)]
    [(TypeVariantList variants) variants.len]
    [_ -1]))

(define (ctfe-eval-struct-get-value-with-pools
  [value : (& CompilerCtfeValue)]
  [field : i64]
  [expr : (& ast.AstExpr)]
  [pools : ast.AstNodePoolContext]
  [session : cis.InternStructuralSessionHandle]
  [fuel : i64]) : ResultCtfe
  (let
    [len : i64 (ctfe-struct-get-sequence-length value)]
    (when
      (>= len 0)
      (return
        (cond
          [(= field cbi.compiler-builtin-id-fix-items)
            (Ok (ctfe-value-owned-copy value) fuel)]
          [(= field cbi.compiler-builtin-id-fix-len) (Ok (I64 len) fuel)]
          [else (ctfe-comptime-field-error field expr)])))
    (match value
      [(ExprClause clause)
        (cond
          [(= field cbi.compiler-builtin-id-fix-first)
            (Ok
              (Expr (ctfe-expr-clause-first clause) (ctfe-untyped-expr-type))
              fuel)]
          [(= field cbi.compiler-builtin-id-fix-second)
            (Ok
              (Expr (ctfe-expr-clause-second clause) (ctfe-untyped-expr-type))
              fuel)]
          [else (ctfe-comptime-field-error field expr)])]
      [(CapturedExprClause clause pools)
        (cond
          [(= field cbi.compiler-builtin-id-fix-first)
            (Ok
              (CapturedExpr
                (ctfe-expr-clause-first clause)
                (ctfe-untyped-expr-type)
                pools)
              fuel)]
          [(= field cbi.compiler-builtin-id-fix-second)
            (Ok
              (CapturedExpr
                (ctfe-expr-clause-second clause)
                (ctfe-untyped-expr-type)
                pools)
              fuel)]
          [else (ctfe-comptime-field-error field expr)])]
      [(ExprBindingClause clause)
        (cond
          [(= field cbi.compiler-builtin-id-fix-name)
            (Ok
              (ctfe-name-value-for-session
                session
                (cast clause.name.value : i64))
              fuel)]
          [(= field cbi.compiler-builtin-id-fix-has_type)
            (Ok (Bool (ctfe-expr-binding-clause-has-type? clause)) fuel)]
          [(= field cbi.compiler-builtin-id-fix-ty)
            (Ok
              (Expr
                (ctfe-expr-binding-clause-type clause)
                (ctfe-untyped-expr-type))
              fuel)]
          [(= field cbi.compiler-builtin-id-fix-init)
            (let
              [produced : ast.AstType
                (ast.clone-ast-type (& clause.init-produced))]
              (Ok
                (Expr
                  (ctfe-caller-origin-expr-node-with-pools
                    pools
                    (ctfe-expr-binding-clause-init clause)
                    (& produced))
                  (ctfe-caller-origin-expr-type-inner-with-pools pools produced))
                fuel))]
          [else (ctfe-comptime-field-error field expr)])]
      [(MatchArm arm)
        (match arm
          [(Arm pattern body)
            (cond
              [(= field cbi.compiler-builtin-id-fix-pattern)
                (Ok (Pattern (ast.clone-ast-pattern pattern)) fuel)]
              [(= field cbi.compiler-builtin-id-fix-body)
                (Ok (Expr body (ctfe-untyped-expr-type)) fuel)]
              [else (ctfe-comptime-field-error field expr)])])]
      [(TypeField name ty)
        (cond
          [(= field cbi.compiler-builtin-id-fix-name)
            (Ok (ctfe-generated-string-value (string.copy name)) fuel)]
          [(= field cbi.compiler-builtin-id-fix-ty)
            (Ok (TypeInfo (ast.clone-ast-type ty)) fuel)]
          [else (ctfe-comptime-field-error field expr)])]
      [(TypeVariantPayload ty)
        (if (= field cbi.compiler-builtin-id-fix-ty)
          (Ok (TypeInfo (ast.clone-ast-type ty)) fuel)
          (ctfe-comptime-field-error field expr))]
      [(TypeVariant name payloads)
        (cond
          [(= field cbi.compiler-builtin-id-fix-name)
            (Ok (ctfe-generated-string-value (string.copy name)) fuel)]
          [(= field cbi.compiler-builtin-id-fix-payloads)
            (Ok
              (TypeVariantPayloadList (ast.ast-type-list-slice payloads 0))
              fuel)]
          [else (ctfe-comptime-field-error field expr)])]
      [_
        (ctfe-eval-error
          expr
          "struct-get in compile-time evaluation requires a stdlib.comptime well-known value")])))

(define (ctfe-eval-struct-get-value
  [value : (& CompilerCtfeValue)]
  [field : i64]
  [expr : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfe
  (ctfe-eval-struct-get-value-with-pools
    value
    field
    expr
    (ast.ast-node-pool-context-capture-active)
    (cis.intern-structural-session-handle-from-source-names
      (ci.intern-source-name-session-capture-active-handle))
    fuel))

(define (ctfe-eval-struct-get
  [inner-id : i64]
  [field : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (compiler-ctfe-eval-id inner-id (& env) fuel)
    [(Ok value next-fuel)
      (ctfe-eval-struct-get-value-with-pools
        (& value)
        field
        expr
        (ctfe-env-pools env)
        (ctfe-env-structural-session env)
        next-fuel)]
    [(Err diag) (Err diag)]))

(define (ctfe-comptime-array-index-error [expr : (& ast.AstExpr)]) : ResultCtfe
  (ctfe-eval-error expr "array-ref index out of range"))

(define (ctfe-eval-array-ref-value
  [array : (& CompilerCtfeValue)]
  [index : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match array
    [(ExprList nodes)
      (if (or (< index 0) (>= index (ctfe-expr-list-length nodes)))
        (ctfe-comptime-array-index-error expr)
        (Ok
          (Expr (ctfe-expr-list-nth nodes index) (ctfe-untyped-expr-type))
          fuel))]
    [(CapturedExprList nodes pools)
      (if (or (< index 0) (>= index (ctfe-expr-list-length nodes)))
        (ctfe-comptime-array-index-error expr)
        (Ok
          (CapturedExpr
            (ctfe-expr-list-nth nodes index)
            (ctfe-untyped-expr-type)
            pools)
          fuel))]
    [(ExprClauseList clauses)
      (if (or (< index 0) (>= index (ctfe-expr-clause-list-length clauses)))
        (ctfe-comptime-array-index-error expr)
        (Ok (ExprClause (ctfe-expr-clause-list-nth clauses index)) fuel))]
    [(CapturedExprClauseList clauses pools)
      (if (or (< index 0) (>= index (ctfe-expr-clause-list-length clauses)))
        (ctfe-comptime-array-index-error expr)
        (Ok
          (CapturedExprClause (ctfe-expr-clause-list-nth clauses index) pools)
          fuel))]
    [(ExprBindingClauseList clauses)
      (if (or
        (< index 0)
        (>= index (ctfe-expr-binding-clause-list-length clauses)))
        (ctfe-comptime-array-index-error expr)
        (Ok
          (ExprBindingClause (ctfe-expr-binding-clause-list-nth clauses index))
          fuel))]
    [(PatternList patterns)
      (if (or (< index 0) (>= index (ctfe-pattern-list-length patterns)))
        (ctfe-comptime-array-index-error expr)
        (Ok
          (Pattern
            (ast.ast-pattern-list-get patterns index ast.AstPattern.Wildcard))
          fuel))]
    [(MatchArmList arms)
      (if (or (< index 0) (>= index (ctfe-match-arm-list-length arms)))
        (ctfe-comptime-array-index-error expr)
        (Ok
          (MatchArm
            (ast.ast-match-arm-list-get
              arms
              index
              (ast.ast-match-arm Wildcard (ctfe-ast-push env (Literal (Unit))))))
          fuel))]
    [(TypeInfoList items)
      (match (ctfe-type-list-ref-with-pools
        items
        (ctfe-env-pools env)
        (& (ctfe-env-reflections env))
        index)
        [(Ok ty) (Ok (TypeInfo ty) fuel)]
        [(Err _) (ctfe-comptime-array-index-error expr)])]
    [(TypeFieldList fields)
      (if (or (< index 0) (>= index fields.len))
        (ctfe-comptime-array-index-error expr)
        (let
          [foreign? : bool fields.foreign?]
          (match (ctfe-reflect-field-list-ref fields index)
            [(Field name ty opaque?)
              (when
                (and foreign? opaque?)
                (return (Err (box (ctfe-opaque-field-diagnostic expr)))))
              (let
                [reflections : CtfeReflectInfoList (ctfe-env-reflections env)]
                (Ok
                  (TypeField
                    (ci.intern-str name)
                    (ctfe-reflect-resolve-type-with-pools
                      (ctfe-env-pools env)
                      reflections
                      ty))
                  fuel))])))]
    [(TypeVariantPayloadList payloads)
      (match (ctfe-type-list-ref-with-pools
        payloads
        (ctfe-env-pools env)
        (& (ctfe-env-reflections env))
        index)
        [(Ok ty) (Ok (TypeVariantPayload ty) fuel)]
        [(Err _) (ctfe-comptime-array-index-error expr)])]
    [(TypeVariantList variants)
      (if (or (< index 0) (>= index variants.len))
        (ctfe-comptime-array-index-error expr)
        (match (ctfe-reflect-variant-list-ref variants index)
          [(Variant name payloads)
            (Ok (TypeVariant (ci.intern-str name) payloads) fuel)]))]
    [_
      (ctfe-eval-error
        expr
        "array-ref in compile-time evaluation requires stdlib.comptime sequence items")]))

(define (ctfe-eval-array-ref
  [array-id : i64]
  [index-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (compiler-ctfe-eval-id array-id (& env) fuel)
    [(Ok array-value array-fuel)
      (match (compiler-ctfe-eval-id index-id (& env) array-fuel)
        [(Ok index-value index-fuel)
          (match index-value
            [(I64 index)
              (ctfe-eval-array-ref-value
                (& array-value)
                index
                expr
                env
                index-fuel)]
            [_
              (ctfe-eval-error
                expr
                "array-ref index must be i64 in compile-time evaluation")])]
        [(Err diag) (Err diag)])]
    [(Err diag) (Err diag)]))

(define (ctfe-eval-binary
  [op : ast.AstBinOp]
  [left-id : i64]
  [right-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match op
    [(or (Add) (Sub) (Mul) (Div) (Mod) (BitAnd) (BitOr) (BitXor))
      (match expected
        ;; Arithmetic and bitwise operands have the contextual result type.
        [(Some _)
          (ctfe-eval-binary-at
            op
            left-id
            right-id
            expr
            env
            fuel
            expected
            expected)]
        [(No) (ctfe-eval-binary-peers op left-id right-id expr env fuel)])]
    [(or (Eq) (Ne) (Lt) (Le) (Gt) (Ge))
      (ctfe-eval-binary-peers op left-id right-id expr env fuel)]
    ;; A shift has its left operand's type; its count is typed on its own.
    [(or (Shl) (Shr))
      (ctfe-eval-binary-at
        op
        left-id
        right-id
        expr
        env
        fuel
        expected
        (& (ast.AstMaybeType.No)))]
    [_
      (ctfe-eval-binary-at
        op
        left-id
        right-id
        expr
        env
        fuel
        (& (ast.AstMaybeType.No))
        (& (ast.AstMaybeType.No)))]))

(define (ctfe-eval-binary-at
  [op : ast.AstBinOp]
  [left-id : i64]
  [right-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [left-expected : (& ast.AstMaybeType)]
  [right-expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match (ctfe-eval-id-expected left-id (& env) fuel left-expected)
    [(Ok lv left-fuel)
      (let
        [left-kind : i64 ctfe-int-result-kind]
        (match (ctfe-eval-id-expected right-id (& env) left-fuel right-expected)
          [(Ok rv right-fuel)
            (ctfe-apply-binop-kinds
              op
              lv
              left-kind
              (& rv)
              ctfe-int-result-kind
              (match left-expected
                [(Some ty) (ctfe-int-type-kind ty)]
                [(No) 0])
              expr
              env
              right-fuel)]
          [(Err diag) (Err diag)]))]
    [(Err diag) (Err diag)]))

;; Without a context the operands of arithmetic and comparisons type each
;; other as the checker does: the right operand is checked at the left
;; operand's type, and a bare literal on the left takes the right operand's
;; type. Evaluating a bare literal at a type is coercing its value, so the
;; operands are still evaluated once, left to right.
(define (ctfe-eval-binary-peers
  [op : ast.AstBinOp]
  [left-id : i64]
  [right-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (compiler-ctfe-eval-id left-id (& env) fuel)
    [(Ok lv left-fuel)
      (let
        [left-kind : i64 ctfe-int-result-kind]
        (match (match (& lv)
          [(F32 _)
            (ctfe-eval-id-expected
              right-id
              (& env)
              left-fuel
              (& (ast.AstMaybeType.Some (F32))))]
          [_ (compiler-ctfe-eval-id right-id (& env) left-fuel)])
          [(Ok rv right-fuel)
            (match (& rv)
              [(F32 _)
                (match (& lv)
                  [(F64 n)
                    (let
                      [left-expr : ast.AstExpr (ctfe-ast-get (& env) left-id)]
                      (if (ctfe-bare-literal? (& left-expr) env)
                        (match (ctfe-float-result
                          n
                          true
                          (& left-expr)
                          right-fuel)
                          [(Ok typed-lv typed-fuel)
                            (ctfe-apply-binop
                              op
                              typed-lv
                              (& rv)
                              expr
                              env
                              typed-fuel)]
                          [(Err diag)
                            (Err
                              (ctfe-diagnostic-fill-expr-id-span
                                diag
                                (& (ctfe-env-pools (& env)))
                                left-id))])
                        (ctfe-apply-binop op lv (& rv) expr env right-fuel)))]
                  [_ (ctfe-apply-binop op lv (& rv) expr env right-fuel)])]
              [_
                (ctfe-apply-binop-kinds
                  op
                  lv
                  left-kind
                  (& rv)
                  ctfe-int-result-kind
                  0
                  expr
                  env
                  right-fuel)])]
          [(Err diag) (Err diag)]))]
    [(Err diag) (Err diag)]))

(define (ctfe-bare-literal? [expr : (& ast.AstExpr)] [env : CtfeEnv]) : bool
  (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools (& env))) expr)
    [(Literal _) true]
    [_ false]))

(define (ctfe-eval-unary
  [op : ast.AstUnOp]
  [inner-id : i64]
  [expr : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match (match op
    [(or (Neg) (BitNot)) (ctfe-eval-id-expected inner-id (& env) fuel expected)]
    [_ (compiler-ctfe-eval-id inner-id (& env) fuel)])
    [(Ok v inner-fuel)
      (ctfe-apply-unop op (& v) ctfe-int-result-kind expr inner-fuel)]
    [(Err diag) (Err diag)]))

(define (ctfe-eval-if
  [cond-id : i64]
  [then-branch-id : i64]
  [else-branch-id : i64]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match (compiler-ctfe-eval-id cond-id (& env) fuel)
    [(Ok cond-value cond-fuel)
      (match cond-value
        [(Bool b)
          (if b
            (ctfe-eval-if-branch
              then-branch-id
              else-branch-id
              env
              cond-fuel
              expected)
            (ctfe-eval-if-branch
              else-branch-id
              then-branch-id
              env
              cond-fuel
              expected))]
        [_
          (Err
            (box
              (ctfe-diagnostic-at-expr-id
                (ComptimeEvaluation)
                (& (ctfe-env-pools (& env)))
                cond-id
                "comptime 'if' condition must be bool")))])]
    [(Err diag) (Err diag)]))

;; Without a context the taken branch has the integer type the other states.
(define (ctfe-eval-if-branch
  [taken-id : i64]
  [other-id : i64]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match expected
    [(Some _) (ctfe-eval-id-expected taken-id (& env) fuel expected)]
    [(No)
      (ctfe-eval-at-int-kind
        taken-id
        env
        fuel
        (if (ctfe-int-context-reaches? (& (ctfe-ast-get (& env) taken-id)) env)
          (ctfe-int-static-kind (& (ctfe-ast-get (& env) other-id)) env)
          0))]))

;; CTFE loops evaluate only compiler-owned values, share the normal evaluator
;; fuel counter, and return unit. A non-terminating loop therefore reaches the
;; existing deterministic fuel diagnostic instead of relying on host state.
(define (ctfe-eval-while
  [cond-id : i64]
  [body : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (compiler-ctfe-eval-id cond-id (& env) fuel)
    [(Ok cond-value cond-fuel)
      (match cond-value
        [(Bool keep-going)
          (if keep-going
            (match (ctfe-eval-begin-at
              body
              0
              env
              cond-fuel
              (& (ast.AstMaybeType.No)))
              [(Ok _ body-fuel)
                (ctfe-eval-while cond-id body origin env body-fuel)]
              [(Err diag) (Err diag)])
            (Ok (Unit) cond-fuel))]
        [_ (ctfe-eval-error origin "comptime 'while' condition must be bool")])]
    [(Err diag) (Err diag)]))

;; CTFE assignment is intentionally limited to the mutable cells created for
;; lexical `let` bindings above. The right-hand side has already been evaluated
;; to a CompilerCtfeValue, so this cannot materialize or mutate a runtime value.
;; `set!` and `replace!` store an integer in the binding's declared type.
(define (ctfe-env-binding-int-value
  [env : CtfeEnv]
  [name-id : i64]
  [value : CompilerCtfeValue]) : CompilerCtfeValue
  (match (ctfe-env-lookup-type-id (& env) name-id)
    [(Some ty) (ctfe-int-value-for-type value (& ty))]
    [(No) value]))

(define (ctfe-eval-set
  [name-id : i64]
  [rhs-id : i64]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  ;; One walk finds the binding; the rhs is evaluated at its type and the
  ;; binding is written back in place.
  (let
    [store : CtfeEnvArena (ctfe-env-arena-read env.arena-store)]
    [slot : i64 (ctfe-env-find-slot store env.head name-id)]
    (if (< slot 0)
      (match (compiler-ctfe-eval-id rhs-id (& env) fuel)
        [(Ok _ _)
          (ctfe-eval-error origin "comptime set! requires a local let binding")]
        [(Err diag) (Err diag)])
      (let
        [binding : CtfeEnvBinding (ctfe-env-arena-binding-at store slot)]
        [expected : ast.AstMaybeType (ctfe-literal-context-type (& binding.ty))]
        (match (ctfe-eval-id-expected rhs-id (& env) fuel (& expected))
          [(Ok rhs-value rhs-fuel)
            (let
              [value : CompilerCtfeValue
                (match (ctfe-coerce-to-type
                  rhs-value
                  (& binding.ty)
                  (& (ctfe-ast-get (& env) rhs-id))
                  rhs-fuel)
                  [(Ok coerced _) coerced]
                  [(Err diag)
                    (return
                      (Err
                        (ctfe-diagnostic-fill-expr-id-span
                          diag
                          (& (ctfe-env-pools (& env)))
                          rhs-id)))])]
              ;; Mutable macro locals can retain syntax assembled in a newer
              ;; captured snapshot. Publish that cursor before the next sibling
              ;; expression is evaluated, otherwise it can allocate the same
              ;; node id and overwrite the value just stored.
              (match (& value)
                [(or (CapturedExpr _ _ pools) (CapturedExprList _ pools)
                     (CapturedExprClause _ pools)
                     (CapturedExprClauseList _ pools))
                  (ctfe-env-adopt-captured-pools! (& env) pools)]
                [_ unit])
              (if binding.mutable-local
                (let
                  [arena : (Box CtfeEnvArena)
                    (ctfe-env-arena-box env.arena-store)]
                  (set! binding.value value)
                  (ctfe-env-arena-write-index!
                    (&mut (__tl-box-place arena))
                    slot
                    binding)
                  (Ok (Unit) rhs-fuel))
                (ctfe-eval-error
                  origin
                  "comptime set! requires a local let binding")))]
          [(Err diag) (Err diag)])))))

(define (ctfe-eval-replace
  [place-id : i64]
  [replacement-id : i64]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfe
  (match (ast.ast-expr-unspan-with-pools
    (& (ctfe-env-pools (& env)))
    (& (ctfe-ast-get (& env) place-id)))
    [(Var name-id)
      (match (compiler-ctfe-eval-id replacement-id (& env) fuel)
        [(Ok value replacement-fuel)
          (match (ctfe-env-lookup-id env name-id)
            [(Some old)
              (if (ctfe-env-set-local-id!
                env
                name-id
                (ctfe-env-binding-int-value env name-id value))
                (begin
                  (set! ctfe-int-result-kind (ctfe-int-var-kind env name-id))
                  (Ok old replacement-fuel))
                (ctfe-eval-error
                  origin
                  (cdiag.compiler-diagnostic-typecheck-tagged
                    (Place)
                    "comptime replace! requires a mutable local let binding")))]
            [(None)
              (ctfe-eval-error
                origin
                (cdiag.compiler-diagnostic-typecheck-tagged
                  (Place)
                  "comptime replace! requires a mutable local let binding"))])]
        [(Err diag) (Err diag)])]
    [_
      (ctfe-eval-error
        origin
        "comptime replace! currently supports local let bindings only")]))

;; Evaluate `let` bindings sequentially, threading both fuel and the extended
;; environment. The original `env` is preserved for siblings because each
;; binding extends a fresh copy threaded forward.
(define (ctfe-eval-let-at
  [bindings : (& bindings ast.AstLetBindingList)]
  [index : i64]
  [body-id : i64]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (if (>= index (ast.ast-let-binding-list-len bindings))
    (ctfe-eval-id-expected body-id (& env) fuel expected)
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty value-expr-box)
        (let
          [declared : ast.AstMaybeType
            (match (& maybe-ty)
              [(Some _)
                (ast.AstMaybeType.Some
                  (ctfe-binding-type (& maybe-ty) (Unit) (& env)))]
              [(No) (ast.AstMaybeType.No)])]
          [value-expected : ast.AstMaybeType
            (match (& declared)
              [(Some declared-ty) (ctfe-literal-context-type declared-ty)]
              [(No) (ast.AstMaybeType.No)])]
          (match (ctfe-eval-id-expected
            value-expr-box
            (& env)
            fuel
            (& value-expected))
            [(Ok value value-fuel)
              (let
                [value-expr : ast.AstExpr (ctfe-ast-get (& env) value-expr-box)]
                [ty : ast.AstType
                  (match declared
                    [(Some declared-ty) declared-ty]
                    [(No)
                      (match (& value)
                        [(I64 _) (ctfe-int-binding-type ctfe-int-result-kind)]
                        [_ (ctfe-cast-source-type (& value-expr) (& value) env)])])]
                (match (ctfe-coerce-to-type
                  (ctfe-value-owned-copy (& value))
                  (& ty)
                  (& value-expr)
                  value-fuel)
                  [(Ok coerced coerced-fuel)
                    (ctfe-eval-let-at
                      bindings
                      (+ index 1)
                      body-id
                      (ctfe-env-extend-local-typed-id env name coerced ty)
                      coerced-fuel
                      expected)]
                  [(Err diag)
                    (Err
                      (ctfe-diagnostic-fill-expr-id-span
                        diag
                        (& (ctfe-env-pools (& env)))
                        value-expr-box))]))]
            [(Err diag) (Err diag)]))])))

;; Evaluate a `begin` to the value of its last expression; an empty body is
;; unit.
(define (ctfe-eval-begin-at
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (if (>= index exprs.len)
    (Ok (Unit) fuel)
    (let
      [head-id : i64 (ast.ast-expr-list-get exprs index 0)]
      (if (= (+ index 1) exprs.len)
        (ctfe-eval-id-expected head-id (& env) fuel expected)
        (match (compiler-ctfe-eval-id head-id (& env) fuel)
          [(Ok _ head-fuel)
            (ctfe-eval-begin-at exprs (+ index 1) env head-fuel expected)]
          [(Err diag) (Err diag)])))))

;; Evaluate a small CTFE-owned `match` subset. Runtime enum/struct values still
;; have no CTFE representation; this covers scalar values and the public
;; stdlib.comptime syntax pseudo-values backed by CompilerCtfeValue.Expr/CompilerCtfeValue.ExprList.
(define (ctfe-value-list1 [a : CompilerCtfeValue]) : CtfeValueSeq
  (let
    [slots : (__tl_dyn-array CompilerCtfeValue)
      (__tl_make-array CompilerCtfeValue 1)]
    (set! (array-ref slots 0) a)
    (CtfeValueSeq slots 1)))

(define (ctfe-value-list2 [a : CompilerCtfeValue] [b : CompilerCtfeValue]) : CtfeValueSeq
  (let
    [slots : (__tl_dyn-array CompilerCtfeValue)
      (__tl_make-array CompilerCtfeValue 2)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (CtfeValueSeq slots 2)))

(define (ctfe-value-list3
  [a : CompilerCtfeValue]
  [b : CompilerCtfeValue]
  [c : CompilerCtfeValue]) : CtfeValueSeq
  (let
    [slots : (__tl_dyn-array CompilerCtfeValue)
      (__tl_make-array CompilerCtfeValue 3)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (set! (array-ref slots 2) c)
    (CtfeValueSeq slots 3)))

(define (ctfe-string-suffix? [text : (& str)] [suffix : String]) : bool
  (let
    [text-len : i64 (string.string-length text)]
    [suffix-len : i64 (string.string-length suffix)]
    (if (< text-len suffix-len)
      false
      (string.eq
        (string.substring text (- text-len suffix-len) suffix-len)
        suffix))))

(define (ctfe-pattern-variant-name?
  [env : (& CtfeEnv)]
  [name : i64]
  [expected : String]) : bool
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        (ctfe-env-structural-session env)
        name
        name)]
    [leaf-id : i64
      (cond
        [(ci.intern-composite-triple-id? source-id)
          (ci.intern-composite-right-id-unchecked source-id)]
        [(ci.intern-composite-pair-id? source-id)
          (ci.intern-composite-right-id-unchecked source-id)]
        [else source-id])]
    (if (not (ci.intern-renderable-id? leaf-id))
      false
      (let
        [actual : String (ci.intern-str leaf-id)]
        (or
          (string.eq (string.copy actual) (string.copy expected))
          (ctfe-string-suffix?
            (& (string.copy actual))
            (str_cat.str-cat "." (string.copy expected)))
          (ctfe-string-suffix? (& actual) (str_cat.str-cat "/" expected)))))))

(define (ctfe-literal-matches-value?
  [lit : (& ast.AstLiteral)]
  [session : cis.InternStructuralSessionHandle]
  [value : (& CompilerCtfeValue)]) : bool
  (match lit
    [(Int n text)
      (match value
        [(I64 actual) (= actual (ast.ast-int-literal-value-or-payload n text))]
        [_ false])]
    [(Float text)
      (match (cfloat.compiler-float-parse-f64 (string.copy text))
        [(CompilerFloatSomeF64 want)
          (match value
            [(F64 actual) (= actual want)]
            [(F32 actual) (= actual want)]
            [_ false])]
        [(CompilerFloatNoF64) false])]
    [(Bool b)
      (match value
        [(Bool actual) (= actual b)]
        [_ false])]
    [(Char c)
      (match value
        [(Char actual) (= actual c)]
        [_ false])]
    [(String string-id)
      (let
        [text : String (ctfe-name-text-for-session session string-id)]
        (match value
          [(String actual _) (string.eq actual text)]
          [(Name actual _) (string.eq actual text)]
          [_ false]))]
    [(Unit)
      (match value
        [(Unit) true]
        [_ false])]))

(define (ctfe-match-pattern-list-at
  [patterns : (& patterns ast.AstPatternList)]
  [index : i64]
  [values : (& CtfeValueSeq)]
  [env : CtfeEnv]) : CtfePatternMatch
  (if (>= index patterns.len)
    (if (= index values.len)
      (Matched env)
      (No))
    (if (>= index values.len)
      (No)
      (let
        [value : CompilerCtfeValue
          (ast.ast-array-shared-view values.slots index)]
        [value-ty : ast.AstType
          (ctfe-value-default-cast-type (ctfe-env-pools env) (& value))]
        (match (ctfe-match-pattern
          (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
          value
          (& value-ty)
          env)
          [(Matched next-env)
            (ctfe-match-pattern-list-at patterns (+ index 1) values next-env)]
          [(No) (No)])))))

(define (ctfe-match-quoted-child
  [args : (& ast.AstPatternList)]
  [node : i64]
  [inner : i64]
  [env : CtfeEnv]) : CtfePatternMatch
  (ctfe-match-pattern-list-at
    args
    0
    (&
      (ctfe-value-list1
        (Expr
          (ctfe-expr-project-child-with-pools
            (ctfe-env-pools env)
            node
            inner
            false)
          (ctfe-untyped-expr-type))))
    env))

(define (ctfe-match-expr-variant
  [variant : i64]
  [args : (& ast.AstPatternList)]
  [node : i64]
  [ty : ast.AstType]
  [env : CtfeEnv]) : CtfePatternMatch
  (match (ctfe-expr-unspan env (ctfe-ast-get env node))
    [(Literal lit)
      (match lit
        [(Bool b)
          (if (ctfe-pattern-variant-name? (& env) variant "Bool")
            (ctfe-match-pattern-list-at
              args
              0
              (& (ctfe-value-list1 (Bool b)))
              env)
            (No))]
        [(Int n text)
          (if (ctfe-pattern-variant-name? (& env) variant "Int")
            (ctfe-match-pattern-list-at
              args
              0
              (&
                (ctfe-value-list1
                  (I64 (ast.ast-int-literal-value-or-payload n text))))
              env)
            (No))]
        [_ (No)])]
    [(Var name)
      (if (ctfe-pattern-variant-name? (& env) variant "Var")
        (ctfe-match-pattern-list-at
          args
          0
          (&
            (ctfe-value-list1
              (ctfe-name-value-for-session
                (ctfe-env-structural-session env)
                name)))
          env)
        (No))]
    [(If cond then-branch else-branch)
      (if (ctfe-pattern-variant-name? (& env) variant "If")
        (let
          [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list3
                (Expr
                  (ctfe-expr-rewrap-macro-expansions-with-pools pools node cond)
                  (Bool))
                (Expr
                  (ctfe-expr-rewrap-macro-expansions-with-pools
                    pools
                    node
                    then-branch)
                  (ast.clone-ast-type (& ty)))
                (Expr
                  (ctfe-expr-rewrap-macro-expansions-with-pools
                    pools
                    node
                    else-branch)
                  ty)))
            env))
        (No))]
    [(Call callee args-list)
      (if (ctfe-pattern-variant-name? (& env) variant "Call")
        (let
          [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list2
                (Expr
                  (ctfe-expr-rewrap-macro-expansions-with-pools
                    pools
                    node
                    callee)
                  (ctfe-untyped-expr-type))
                (ExprList
                  (ctfe-expr-list-rewrap-macro-expansions-with-pools
                    pools
                    node
                    args-list))))
            env))
        (No))]
    [(Begin exprs)
      (if (ctfe-pattern-variant-name? (& env) variant "Begin")
        (let
          [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
          (ctfe-match-pattern-list-at
            args
            0
            (&
              (ctfe-value-list1
                (ExprList
                  (ctfe-expr-list-rewrap-macro-expansions-with-pools
                    pools
                    node
                    exprs))))
            env))
        (No))]
    [(Quote inner)
      (if (ctfe-pattern-variant-name? (& env) variant "Quote")
        (ctfe-match-quoted-child args node inner env)
        (No))]
    [(Quasiquote inner)
      (if (ctfe-pattern-variant-name? (& env) variant "Quasiquote")
        (ctfe-match-quoted-child args node inner env)
        (No))]
    [(Unquote inner)
      (if (ctfe-pattern-variant-name? (& env) variant "Unquote")
        (ctfe-match-quoted-child args node inner env)
        (No))]
    [(UnquoteSplicing inner)
      (if (ctfe-pattern-variant-name? (& env) variant "UnquoteSplicing")
        (ctfe-match-quoted-child args node inner env)
        (No))]
    [_ (No)]))

(define (ctfe-match-pattern
  [pattern : ast.AstPattern]
  [value : CompilerCtfeValue]
  [value-ty : (& ast.AstType)]
  [env : CtfeEnv]) : CtfePatternMatch
  (match (ast.clone-ast-pattern (& pattern))
    [(Wildcard) (Matched env)]
    [(Binding name)
      (Matched
        (ctfe-env-extend-typed-id env name value (ast.clone-ast-type value-ty)))]
    [(Var name maybe-ty)
      (let
        [ty : ast.AstType
          (ctfe-binding-type (& maybe-ty) (ast.clone-ast-type value-ty) env)]
        (Matched
          (ctfe-env-extend-typed-id
            env
            name
            (match value
              [(I64 n) (I64 (ctfe-int-normalize n (ctfe-int-type-kind (& ty))))]
              [_ value])
            ty)))]
    [(Literal lit)
      (if (ctfe-literal-matches-value?
        (& lit)
        (ctfe-env-structural-session env)
        (& value))
        (Matched env)
        (No))]
    [(Variant variant args-box)
      (let
        [args : ast.AstPatternList (deref args-box)]
        (match value
          [(Expr node ty)
            (ctfe-match-expr-variant variant (& args) node ty env)]
          [(CapturedExpr node ty pools)
            (ctfe-match-expr-variant
              variant
              (& args)
              node
              ty
              (ctfe-env-rebase-pools env pools))]
          [(TypeInfo ty)
            (ctfe-match-type-info-variant variant (& args) (& ty) env)]
          [(TypeInfoBox ty)
            (if (ctfe-pattern-variant-name? (& env) variant "box")
              (ctfe-match-pattern-list-at
                (& args)
                0
                (& (ctfe-value-list1 (TypeInfo ty)))
                env)
              (No))]
          [(ExprClause clause)
            (if (ctfe-pattern-variant-name? (& env) variant "ExprClause")
              (ctfe-match-pattern-list-at
                (& args)
                0
                (&
                  (ctfe-value-list2
                    (Expr
                      (ctfe-expr-clause-first clause)
                      (ctfe-untyped-expr-type))
                    (Expr
                      (ctfe-expr-clause-second clause)
                      (ctfe-untyped-expr-type))))
                env)
              (No))]
          [(CapturedExprClause clause pools)
            (if (ctfe-pattern-variant-name? (& env) variant "ExprClause")
              (ctfe-match-pattern-list-at
                (& args)
                0
                (&
                  (ctfe-value-list2
                    (CapturedExpr
                      (ctfe-expr-clause-first clause)
                      (ctfe-untyped-expr-type)
                      (ast.ast-node-pool-context-clone pools))
                    (CapturedExpr
                      (ctfe-expr-clause-second clause)
                      (ctfe-untyped-expr-type)
                      pools)))
                env)
              (No))]
          [_ (No)]))]
    [(Or alternatives-box)
      (ctfe-match-or-pattern
        (& (deref alternatives-box))
        (& value)
        value-ty
        env)]
    ;; Comptime values have no struct form, so struct patterns never match.
    ;; Comptime values have no Slice representation.
    [(or (Tuple _) (Array _) (Slice _ _) (Fields _) (Field _ _)) (No)]))

;; An or-pattern matches with the first alternative that does.
(define (ctfe-match-or-pattern
  [alternatives : (& ast.AstPatternList)]
  [value : (& CompilerCtfeValue)]
  [value-ty : (& ast.AstType)]
  [env : CtfeEnv]) : CtfePatternMatch
  (for [index (iterator.range 0 alternatives.len)]
    (match (ctfe-match-pattern
      (ast.ast-pattern-list-get alternatives index (ast.ast-pattern-fallback))
      (ctfe-value-owned-copy value)
      value-ty
      env)
      [(Matched matched-env) (return (Matched matched-env))]
      [(No) unit]))
  (No))

(define (ctfe-eval-match-arms
  [value : (& CompilerCtfeValue)]
  [value-ty : (& ast.AstType)]
  [arms : (& arms ast.AstMatchArmList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (for [index (iterator.range 0 arms.len)]
    (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
      [(Arm pattern body-box)
        (match (ctfe-match-pattern
          pattern
          (ctfe-value-owned-copy value)
          value-ty
          env)
          [(Matched arm-env)
            ;; Without a context the arm has the integer type another
            ;; arm states.
            (return
              (match expected
                [(Some _)
                  (ctfe-eval-id-expected body-box (& arm-env) fuel expected)]
                [(No)
                  (ctfe-eval-at-int-kind
                    body-box
                    arm-env
                    fuel
                    (if (ctfe-int-context-reaches?
                      (& (ctfe-ast-get (& env) body-box))
                      env)
                      (ctfe-int-static-arms-kind arms index value-ty env)
                      0))]))]
          [(No) unit])]))
  (ctfe-eval-error origin "comptime: no matching match arm"))

(define (ctfe-eval-match
  [scrutinee-id : i64]
  [arms : (& ast.AstMatchArmList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [expected : (& ast.AstMaybeType)]) : ResultCtfe
  (match (compiler-ctfe-eval-id scrutinee-id (& env) fuel)
    [(Ok value scrutinee-fuel)
      (match (& value)
        [(I64 n)
          (let
            [kind : i64 (ctfe-int-binding-kind-of ctfe-int-result-kind)]
            (ctfe-eval-match-arms
              (& (I64 (ctfe-int-normalize n kind)))
              (& (ctfe-int-kind-type kind))
              arms
              origin
              env
              scrutinee-fuel
              expected))]
        [_
          (ctfe-eval-match-arms
            (& (ctfe-value-owned-copy (& value)))
            (&
              (ctfe-cast-source-type
                (& (ctfe-ast-get (& env) scrutinee-id))
                (& value)
                env))
            arms
            origin
            env
            scrutinee-fuel
            expected)])]
    [(Err diag) (Err diag)]))

;; --- quote / quasiquote -----------------------------------------------------
(define (ctfe-quote-literal-type [lit : (& ast.AstLiteral)]) : ast.AstType
  (match lit
    [(Int _ _) (I64)]
    [(Float _) (F64)]
    [(Bool _) (Bool)]
    [(Char _) (Char)]
    [(String _) (String)]
    [(Unit) (Unit)]))

(define (ctfe-expr-list-append
  [left : (& ast.AstExprList)]
  [right : (& ast.AstExprList)]) : ast.AstExprList
  (let
    [out : ast.AstExprList
      (ast.ast-expr-list-with-capacity (+ left.len right.len))]
    (ast.ast-expr-list-append-from (&mut out) left 0)
    (ast.ast-expr-list-append-from (&mut out) right 0)
    out))

(define (ctfe-quote-if-type
  [cond-ty : (& ast.AstType)]
  [then-ty : ast.AstType]
  [else-ty : (& ast.AstType)]) : ast.AstType
  (if (and (ctfe-type-eq cond-ty (& (Bool))) (ctfe-type-eq (& then-ty) else-ty))
    then-ty
    (Expr)))

;; A captured syntax value can be used as an ordinary quote child only when its
;; node IDs address the same backing pools as the quote environment. Snapshot
;; contexts use distinct state cells, so compare the actual slot storage.
(define (ctfe-node-pools-share-storage?
  [left : ast.AstNodePoolContext]
  [right : ast.AstNodePoolContext]) : bool
  (and
    (=
      (ast.ast-node-pool-context-expr-segment-bases (& left))
      (ast.ast-node-pool-context-expr-segment-bases (& right)))
    (=
      (ast.ast-node-pool-context-type-segment-bases (& left))
      (ast.ast-node-pool-context-type-segment-bases (& right)))))

(define (ctfe-env-adopt-captured-pools!
  [env : (& env CtfeEnv)]
  [captured : ast.AstNodePoolContext]) : unit
  (let
    [owner-address : u64 (ctfe-env-pools-address env)]
    [syntax-address : u64 (ctfe-env-syntax-pool-context-address-live env)]
    [captured-expr-cell-address : u64
      (ast.ast-pool-cell-data captured.expr-pool)]
    [captured-type-cell-address : u64
      (ast.ast-pool-cell-data captured.type-pool)]
    (ast.ast-node-pool-context-adopt-newer-cells!
      (ctfe-pool-context-cell-address-at owner-address 0)
      (ctfe-pool-context-cell-address-at owner-address 1)
      captured-expr-cell-address
      captured-type-cell-address)
    (ast.ast-node-pool-context-adopt-newer-cells!
      (ctfe-pool-context-cell-address-at syntax-address 0)
      (ctfe-pool-context-cell-address-at syntax-address 1)
      captured-expr-cell-address
      captured-type-cell-address)
    (ctfe-env-publish-owning-pools! env)))

(define (ctfe-eval-unquote-expr
  [inner : (& ast.AstExpr)]
  [origin : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]) : ResultCtfeQuoteExpr
  (match (compiler-ctfe-eval inner env fuel)
    [(Ok value next-fuel)
      (match value
        [(Expr node ty)
          (if (ast.ast-node-pool-has-active-context?)
            (let
              [active-pools : ast.AstNodePoolContext
                (ast.ast-node-pool-context-active-live)]
              (if (ctfe-node-pools-share-storage?
                active-pools
                (ctfe-env-pools env))
                (ctfe-env-adopt-captured-pools! env active-pools)
                unit))
            unit)
          (Ok node ty next-fuel)]
        [(Type ty) (Ok (ctfe-type-to-expr (& ty) env) (Expr) next-fuel)]
        [(CapturedExpr node ty pools)
          (if (ctfe-node-pools-share-storage? pools (ctfe-env-pools env))
            (begin
              (ctfe-env-adopt-captured-pools! env pools)
              (Ok node ty next-fuel))
            (Err (ctfe-evaluation-error origin "unquote expects Expr")))]
        [_ (Err (ctfe-evaluation-error origin "unquote expects Expr"))])]
    [(Err diag) (Err diag)]))

(define (ctfe-eval-unquote-splice
  [inner : (& ast.AstExpr)]
  [origin : (& ast.AstExpr)]
  [env : (& env CtfeEnv)]
  [fuel : i64]) : ResultCtfeQuoteExprList
  (match (compiler-ctfe-eval inner env fuel)
    [(Ok value next-fuel)
      (match value
        [(ExprList exprs) (Ok exprs next-fuel)]
        [(CapturedExprList exprs pools)
          (if (ctfe-node-pools-share-storage? pools (ctfe-env-pools env))
            (begin
              (ctfe-env-adopt-captured-pools! env pools)
              (Ok exprs next-fuel))
            (Err
              (ctfe-evaluation-error origin "unquote-splicing expects ExprList")))]
        [_
          (Err
            (ctfe-evaluation-error origin "unquote-splicing expects ExprList"))])]
    [(Err diag) (Err diag)]))

(define (ctfe-type-name-id-to-type [name-id : i64]) : ast.AstType
  (cond
    [(= name-id (ctfe-builtin "i64")) (I64)]
    [(= name-id (ctfe-builtin "i32")) (I32)]
    [(= name-id (ctfe-builtin "i16")) (I16)]
    [(= name-id (ctfe-builtin "i8")) (I8)]
    [(= name-id (ctfe-builtin "u64")) (U64)]
    [(= name-id (ctfe-builtin "u32")) (U32)]
    [(= name-id (ctfe-builtin "u16")) (U16)]
    [(= name-id (ctfe-builtin "u8")) (U8)]
    [(= name-id (ctfe-builtin "f64")) (F64)]
    [(= name-id (ctfe-builtin "f32")) (F32)]
    [(= name-id (ctfe-builtin "bool")) (Bool)]
    [(= name-id (ctfe-builtin "char")) (Char)]
    [(= name-id (ctfe-builtin "String")) (String)]
    [(= name-id (ctfe-builtin "str")) (Str)]
    [(= name-id (ctfe-builtin "bytes")) (Bytes)]
    [(= name-id (ctfe-builtin "unit")) (Unit)]
    [(= name-id (ctfe-builtin "never")) (Never)]
    [(= name-id cbi.compiler-builtin-id-fix-Expr) (Expr)]
    [(= name-id cbi.compiler-builtin-id-fix-ExprList) (ExprList)]
    [else (Var name-id)]))

(define (ctfe-internal-resolved-struct-type-marker-id) : i64
  (ctfe-builtin "__typelisp internal resolved struct type"))

(define (ctfe-internal-resolved-enum-type-marker-id) : i64
  (ctfe-builtin "__typelisp internal resolved enum type"))

(define (ctfe-type-syntax-name-id [name : i64] [env : (& env CtfeEnv)]) : i64
  (ctfe-ast-push env (Var name)))

(define (ctfe-type-syntax-call-id
  [name-id : i64]
  [args : (& ast.AstExprList)]
  [env : (& env CtfeEnv)]) : i64
  (ctfe-ast-expr-call-with-provenance
    (ctfe-env-macro-state env)
    (ctfe-env-pools env)
    (ctfe-ast-push env (Var name-id))
    args))

(define (ctfe-resolved-nominal-type-to-expr
  [marker-id : i64]
  [name-id : i64]
  [lifetimes : (& ast.AstLifetimeList)]
  [env : (& env CtfeEnv)]) : i64
  (ctfe-type-syntax-call-id
    marker-id
    (&
      (ast.ast-expr-cons
        (ctfe-ast-push env (Var name-id))
        (& (ctfe-lifetime-list-to-expr-list-at lifetimes env 0))))
    env))

(define (ctfe-type-list-to-expr-list-at
  [types : (& types ast.AstTypeList)]
  [env : (& env CtfeEnv)]
  [index : i64]) : ast.AstExprList
  (if (>= index (ast.ast-type-list-len types))
    (ast.ast-expr-list-new)
    (ast.ast-expr-cons
      (ctfe-type-to-expr
        (&
          (ctfe-ty-get
            env
            (ast.ast-type-list-get types index (ast.ast-type-id-fallback))))
        env)
      (& (ctfe-type-list-to-expr-list-at types env (+ index 1))))))

(define (ctfe-lifetime-list-to-expr-list-at
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [env : (& env CtfeEnv)]
  [index : i64]) : ast.AstExprList
  (if (>= index (ast.ast-lifetime-list-len lifetimes))
    (ast.ast-expr-list-new)
    (ast.ast-expr-cons
      (ctfe-type-syntax-name-id
        (ast.ast-lifetime-list-get lifetimes index (ast.ast-lifetime-fallback))
        env)
      (& (ctfe-lifetime-list-to-expr-list-at lifetimes env (+ index 1))))))

(define (ctfe-func-type-to-expr-list-at
  [args : (& args ast.AstTypeList)]
  [ret : (& ast.AstType)]
  [env : (& env CtfeEnv)]
  [index : i64]) : ast.AstExprList
  (if (>= index (ast.ast-type-list-len args))
    (ast.ast-expr-cons (ctfe-type-to-expr ret env) (& (ast.ast-expr-list-new)))
    (ast.ast-expr-cons
      (ctfe-type-to-expr
        (&
          (ctfe-ty-get
            env
            (ast.ast-type-list-get args index (ast.ast-type-id-fallback))))
        env)
      (& (ctfe-func-type-to-expr-list-at args ret env (+ index 1))))))

(define (ctfe-type-unary-syntax [head : i64] [elem : i64] [env : (& CtfeEnv)]) : i64
  (ctfe-type-syntax-call-id
    head
    (&
      (ast.ast-expr-cons
        (ctfe-type-to-expr (& (ctfe-ty-get env elem)) env)
        (& (ast.ast-expr-list-new))))
    env))

(define (ctfe-type-lifetime-syntax
  [head : i64]
  [lifetime : i64]
  [elem : i64]
  [env : (& CtfeEnv)]) : i64
  (ctfe-type-syntax-call-id
    head
    (&
      (ast.ast-expr-cons
        (ctfe-type-syntax-name-id lifetime env)
        (&
          (ast.ast-expr-cons
            (ctfe-type-to-expr (& (ctfe-ty-get env elem)) env)
            (& (ast.ast-expr-list-new))))))
    env))

(define (ctfe-type-to-expr [ty : (& ast.AstType)] [env : (& env CtfeEnv)]) : i64
  (match ty
    [(I64) (ctfe-type-syntax-name-id (ctfe-builtin "i64") env)]
    [(I32) (ctfe-type-syntax-name-id (ctfe-builtin "i32") env)]
    [(I16) (ctfe-type-syntax-name-id (ctfe-builtin "i16") env)]
    [(I8) (ctfe-type-syntax-name-id (ctfe-builtin "i8") env)]
    [(U64) (ctfe-type-syntax-name-id (ctfe-builtin "u64") env)]
    [(U32) (ctfe-type-syntax-name-id (ctfe-builtin "u32") env)]
    [(U16) (ctfe-type-syntax-name-id (ctfe-builtin "u16") env)]
    [(U8) (ctfe-type-syntax-name-id (ctfe-builtin "u8") env)]
    [(F64) (ctfe-type-syntax-name-id (ctfe-builtin "f64") env)]
    [(F32) (ctfe-type-syntax-name-id (ctfe-builtin "f32") env)]
    [(Bool) (ctfe-type-syntax-name-id (ctfe-builtin "bool") env)]
    [(Char) (ctfe-type-syntax-name-id (ctfe-builtin "char") env)]
    [(String) (ctfe-type-syntax-name-id (ctfe-builtin "String") env)]
    [(Str) (ctfe-type-syntax-name-id (ctfe-builtin "str") env)]
    [(Bytes) (ctfe-type-syntax-name-id (ctfe-builtin "bytes") env)]
    [(Unit) (ctfe-type-syntax-name-id (ctfe-builtin "unit") env)]
    [(Never) (ctfe-type-syntax-name-id (ctfe-builtin "never") env)]
    [(Expr) (ctfe-type-syntax-name-id cbi.compiler-builtin-id-fix-Expr env)]
    [(ExprList)
      (ctfe-type-syntax-name-id cbi.compiler-builtin-id-fix-ExprList env)]
    [(Func args ret)
      (ctfe-type-syntax-call-id
        (ctfe-builtin "->")
        (&
          (ctfe-func-type-to-expr-list-at
            (& (ctfe-env-type-list env args))
            (& (ctfe-ty-get env ret))
            env
            0))
        env)]
    [(CFunc signature mode)
      (ctfe-type-syntax-call-id
        (ctfe-builtin "CFunc")
        (&
          (ast.ast-expr-cons
            (ctfe-type-syntax-name-id
              ;; The four mode spellings occupy consecutive slots in mode-key
              ;; order, starting at "nullable".
              (cbi.compiler-builtin-ctfe-ref
                (+
                  (cbi.compiler-builtin-ctfe-slot "nullable")
                  (ast.ast-c-function-mode-key mode)))
              env)
            (&
              (ast.ast-expr-cons
                (ctfe-type-to-expr (& (ctfe-ty-get env signature)) env)
                (& (ast.ast-expr-list-new))))))
        env)]
    [(Tuple elems)
      (ctfe-type-syntax-call-id
        (ctfe-builtin "Tuple")
        (&
          (ctfe-type-list-to-expr-list-at
            (& (ctfe-env-type-list env elems))
            env
            0))
        env)]
    [(Array elem count)
      (ctfe-type-syntax-call-id
        (ctfe-builtin "Array")
        (&
          (ast.ast-expr-cons
            (ctfe-type-to-expr (& (ctfe-ty-get env elem)) env)
            (&
              (ast.ast-expr-cons
                (ctfe-ast-push env (Literal (ast.ast-lit-int count)))
                (& (ast.ast-expr-list-new))))))
        env)]
    [(DynArray elem)
      (ctfe-type-unary-syntax (ctfe-builtin "__tl_dyn-array") elem env)]
    [(Slice elem)
      (ctfe-type-unary-syntax
        cbi.compiler-builtin-id-comptime-type-info-slice-variant
        elem
        env)]
    [(Box elem)
      (ctfe-type-unary-syntax cbi.compiler-builtin-id-fix-Box elem env)]
    [(Ptr elem) (ctfe-type-unary-syntax (ctfe-builtin "Ptr") elem env)]
    [(MutPtr elem) (ctfe-type-unary-syntax (ctfe-builtin "MutPtr") elem env)]
    [(Ref region elem)
      (ctfe-type-lifetime-syntax (ctfe-builtin "&") region elem env)]
    [(MutRef region elem)
      (ctfe-type-lifetime-syntax (ctfe-builtin "&mut") region elem env)]
    [(Region region elem)
      (ctfe-type-lifetime-syntax (ctfe-builtin "in") region elem env)]
    [(Invalidate lifetime elem)
      (ctfe-type-lifetime-syntax
        (cbi.compiler-builtin-ctfe ":invalidate")
        lifetime
        elem
        env)]
    [(Enum name)
      (ctfe-resolved-nominal-type-to-expr
        (ctfe-internal-resolved-enum-type-marker-id)
        name
        (& (ast.ast-lifetime-list-new))
        env)]
    [(EnumArgs name lifetimes)
      (ctfe-resolved-nominal-type-to-expr
        (ctfe-internal-resolved-enum-type-marker-id)
        name
        (& (ctfe-env-lifetimes env lifetimes))
        env)]
    [(Struct name)
      (ctfe-resolved-nominal-type-to-expr
        (ctfe-internal-resolved-struct-type-marker-id)
        name
        (& (ast.ast-lifetime-list-new))
        env)]
    [(StructArgs name lifetimes)
      (ctfe-resolved-nominal-type-to-expr
        (ctfe-internal-resolved-struct-type-marker-id)
        name
        (& (ctfe-env-lifetimes env lifetimes))
        env)]
    [(Var name) (ctfe-type-syntax-name-id name env)]
    [(VarArgs name lifetimes)
      (ctfe-type-syntax-call-id
        name
        (&
          (ctfe-lifetime-list-to-expr-list-at
            (& (ctfe-env-lifetimes env lifetimes))
            env
            0))
        env)]))

(define (ctfe-type-expr-error [origin : (& ast.AstExpr)]) : ResultCtfeQuoteType
  (Err (ctfe-evaluation-error origin "type unquote expects a type expression")))

(define (ctfe-expr-list-to-type-list-at
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteTypeList
  (if (>= index exprs.len)
    (Ok (ast.ast-type-list-new) fuel)
    (let
      [head-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get exprs index 0))]
      (match (ctfe-expr-to-type (& head-expr) origin env fuel)
        [(Ok head-ty head-fuel)
          (match (ctfe-expr-list-to-type-list-at
            exprs
            (+ index 1)
            origin
            env
            head-fuel)
            [(Ok tail tail-fuel)
              (Ok
                (ast.ast-type-cons-with-pools
                  (ctfe-env-pools env)
                  (& head-ty)
                  (& tail))
                tail-fuel)]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))))

(define (ctfe-expr-unary-type
  [name : i64]
  [args : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteType
  (if (= args.len 1)
    (let
      [elem-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get args 0 0))]
      (match (ctfe-expr-to-type (& elem-expr) origin env fuel)
        [(Ok elem-ty next-fuel)
          (Ok
            (cond
              [(or
                  (= name (ctfe-builtin "Array"))
                  (= name (ctfe-builtin "__tl_dyn-array")))
                (ast.ast-ty-dyn-array-with-pools
                  (ctfe-env-pools env)
                  (& elem-ty))]
              [(= name cbi.compiler-builtin-id-comptime-type-info-slice-variant)
                (ast.ast-ty-slice-with-pools (ctfe-env-pools env) (& elem-ty))]
              [(= name cbi.compiler-builtin-id-fix-Box)
                (ast.ast-ty-box-with-pools (ctfe-env-pools env) (& elem-ty))]
              [(= name (ctfe-builtin "Ptr"))
                (ast.ast-ty-ptr-with-pools (ctfe-env-pools env) (& elem-ty))]
              [(= name (ctfe-builtin "MutPtr"))
                (ast.ast-ty-mut-ptr-with-pools (ctfe-env-pools env) (& elem-ty))]
              [else elem-ty])
            next-fuel)]
        [(Err diag) (Err diag)]))
    (ctfe-type-expr-error origin)))

(define (ctfe-expr-array-type
  [args : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteType
  (if (or (= args.len 1) (= args.len 2))
    (let
      [elem-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get args 0 0))]
      (match (ctfe-expr-to-type (& elem-expr) origin env fuel)
        [(Ok elem-ty elem-fuel)
          (if (= args.len 1)
            (Ok
              (ast.ast-ty-dyn-array-with-pools (ctfe-env-pools env) (& elem-ty))
              elem-fuel)
            (let
              [len-expr : ast.AstExpr
                (ctfe-ast-get env (ast.ast-expr-list-get args 1 0))]
              (match (ctfe-expr-unspan env len-expr)
                [(Literal (Int count text))
                  (Ok
                    (ast.ast-ty-array-with-pools
                      (ctfe-env-pools env)
                      (& elem-ty)
                      (ast.ast-int-literal-value-or-payload count text))
                    elem-fuel)]
                [_ (ctfe-type-expr-error origin)])))]
        [(Err diag) (Err diag)]))
    (ctfe-type-expr-error origin)))

(define (ctfe-expr-func-type-at
  [args : (& args ast.AstExprList)]
  [index : i64]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteType
  (if (>= index args.len)
    (ctfe-type-expr-error origin)
    (let
      [head-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get args index 0))]
      (if (= (+ index 1) args.len)
        (match (ctfe-expr-to-type (& head-expr) origin env fuel)
          [(Ok ret-ty next-fuel)
            (Ok
              (ast.ast-ty-func-with-pools
                (ctfe-env-pools env)
                (ast.ast-type-list-new)
                (& ret-ty))
              next-fuel)]
          [(Err diag) (Err diag)])
        (match (ctfe-expr-to-type (& head-expr) origin env fuel)
          [(Ok arg-ty arg-fuel)
            (match (ctfe-expr-func-type-at args (+ index 1) origin env arg-fuel)
              [(Ok tail-fn next-fuel)
                (match tail-fn
                  [(Func tail-args ret)
                    (Ok
                      (ast.ast-ty-func-with-pools
                        (ctfe-env-pools env)
                        (ast.ast-type-cons-with-pools
                          (ctfe-env-pools env)
                          (& arg-ty)
                          (& (ctfe-env-type-list env tail-args)))
                        (& (ctfe-ty-get env ret)))
                      next-fuel)]
                  [_ (ctfe-type-expr-error origin)])]
              [(Err diag) (Err diag)])]
          [(Err diag) (Err diag)])))))

(defenum CtfeMaybeLifetimeSyntaxName
  (None)
  (Some i64))

(define (ctfe-lifetime-syntax-name [expr : (& ast.AstExpr)]) : CtfeMaybeLifetimeSyntaxName
  (match expr
    [(Var name) (Some name)]
    [(Literal (String name-id)) (Some name-id)]
    [_ (None)]))

(define (ctfe-expr-reference-type
  [args : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [mutable : bool]) : ResultCtfeQuoteType
  (cond
    [(= args.len 2)
      (let
        [region-expr : ast.AstExpr
          (ctfe-ast-get env (ast.ast-expr-list-get args 0 0))]
        (match (ctfe-lifetime-syntax-name
          (& (ctfe-expr-unspan env region-expr)))
          [(Some region)
            (ctfe-reference-type-of
              (& (ctfe-ast-get env (ast.ast-expr-list-get args 1 0)))
              region
              origin
              env
              fuel
              mutable)]
          [(None) (ctfe-type-expr-error origin)]))]
    ;; `(& T)` elides the lifetime, as the type parser does (#8581).
    [(= args.len 1)
      (ctfe-reference-type-of
        (& (ctfe-ast-get env (ast.ast-expr-list-get args 0 0)))
        cbi.compiler-builtin-id-fix-empty
        origin
        env
        fuel
        mutable)]
    [else (ctfe-type-expr-error origin)]))

;; A reference type to `inner-expr` with `region`, which is the empty lifetime
;; marker when the syntax elides it.
(define (ctfe-reference-type-of
  [inner-expr : (& ast.AstExpr)]
  [region : i64]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [mutable : bool]) : ResultCtfeQuoteType
  (match (ctfe-expr-to-type inner-expr origin env fuel)
    [(Ok inner-ty next-fuel)
      (Ok
        (if mutable
          (ast.ast-ty-mut-ref-with-pools
            (ctfe-env-pools env)
            region
            (& inner-ty))
          (ast.ast-ty-ref-with-pools (ctfe-env-pools env) region (& inner-ty)))
        next-fuel)]
    [(Err diag) (Err diag)]))

(define (ctfe-expr-region-type
  [args : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [invalidate? : bool]) : ResultCtfeQuoteType
  (if (= args.len 2)
    (let
      [region-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get args 0 0))]
      [inner-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get args 1 0))]
      (match (ctfe-lifetime-syntax-name (& (ctfe-expr-unspan env region-expr)))
        [(Some region)
          (match (ctfe-expr-to-type (& inner-expr) origin env fuel)
            [(Ok inner-ty next-fuel)
              (Ok
                (if invalidate?
                  (ast.ast-ty-invalidate-with-pools
                    (ctfe-env-pools env)
                    region
                    (& inner-ty))
                  (ast.ast-ty-region-with-pools
                    (ctfe-env-pools env)
                    region
                    (& inner-ty)))
                next-fuel)]
            [(Err diag) (Err diag)])]
        [(None) (ctfe-type-expr-error origin)]))
    (ctfe-type-expr-error origin)))

(define (ctfe-expr-list-to-lifetime-list-at
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [env : CtfeEnv]
  [origin : (& ast.AstExpr)]) : ResultCtfeQuoteLifetimeList
  (if (>= index exprs.len)
    (Ok (ast.ast-lifetime-list-new))
    (let
      [head-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get exprs index 0))]
      (match (ctfe-lifetime-syntax-name (& (ctfe-expr-unspan env head-expr)))
        [(Some name)
          (let
            [tail
              (try
                (ctfe-expr-list-to-lifetime-list-at
                  exprs
                  (+ index 1)
                  env
                  origin))]
            (Ok (ast.ast-lifetime-cons name (& tail))))]
        [(None)
          (Err
            (ctfe-evaluation-error
              origin
              "type unquote expects a type expression"))]))))

(define (ctfe-expr-resolved-nominal-type
  [args : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]
  [is-struct : bool]) : ResultCtfeQuoteType
  (if (> args.len 0)
    (let
      [name-expr : ast.AstExpr
        (ctfe-ast-get env (ast.ast-expr-list-get args 0 0))]
      [lifetime-exprs : ast.AstExprList
        (ast.ast-expr-list-tail-from-ref args 1)]
      (match (ctfe-expr-unspan env name-expr)
        [(Var name-id)
          (let
            [lifetimes
              (try
                (ctfe-expr-list-to-lifetime-list-at
                  (& lifetime-exprs)
                  0
                  env
                  origin))]
            (Ok
              (if is-struct
                (if (ast.ast-lifetime-list-empty? (& lifetimes))
                  (Struct name-id)
                  (StructArgs
                    name-id
                    (ctfe-env-lifetime-list-intern (& env) (& lifetimes))))
                (if (ast.ast-lifetime-list-empty? (& lifetimes))
                  (Enum name-id)
                  (EnumArgs
                    name-id
                    (ctfe-env-lifetime-list-intern (& env) (& lifetimes)))))
              fuel))]
        [_ (ctfe-type-expr-error origin)]))
    (ctfe-type-expr-error origin)))

(define (ctfe-expr-c-function-type
  [args : (& ast.AstExprList)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteType
  (if (= args.len 2)
    (let
      [mode-expr : ast.AstExpr
        (ctfe-expr-unspan
          env
          (ctfe-ast-get env (ast.ast-expr-list-get args 0 0)))]
      [mode : i64
        (match mode-expr
          [(Var name)
            (cond
              [(= name (ctfe-builtin "nullable")) 0]
              [(= name (ctfe-builtin "non-null")) 1]
              [(= name (ctfe-builtin "unsafe-nullable")) 2]
              [(= name (ctfe-builtin "unsafe-non-null")) 3]
              [else -1])]
          [_ -1])]
      (if (< mode 0)
        (ctfe-type-expr-error origin)
        (match (ctfe-expr-to-type
          (& (ctfe-ast-get env (ast.ast-expr-list-get args 1 0)))
          origin
          env
          fuel)
          [(Err diag) (Err diag)]
          [(Ok shape next-fuel)
            (match shape
              [(Func params result)
                (Ok
                  (CFunc
                    (ast.ast-node-pool-context-type-push
                      (ctfe-env-pools env)
                      (Func params result))
                    (cond
                      [(= mode 0) Nullable]
                      [(= mode 1) NonNull]
                      [(= mode 2) UnsafeNullable]
                      [else UnsafeNonNull]))
                  next-fuel)]
              [_ (ctfe-type-expr-error origin)])])))
    (ctfe-type-expr-error origin)))

(define (ctfe-expr-to-type
  [expr : (& ast.AstExpr)]
  [origin : (& ast.AstExpr)]
  [env : CtfeEnv]
  [fuel : i64]) : ResultCtfeQuoteType
  (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools env)) expr)
    ;; Bare unit is parsed as a value literal even in a macro invocation.
    ;; Here the operand has already been requested as type syntax.
    [(Literal (Unit)) (Ok (Unit) fuel)]
    [(TypeLiteral ty-id) (Ok (ctfe-ty-get env ty-id) fuel)]
    [(Var name)
      (Ok
        (ctfe-type-name-id-to-type
          (cis.intern-expression-name-fallback-id
            (ctfe-env-structural-session env)
            name))
        fuel)]
    [(Call func-box args)
      (let
        [func : ast.AstExpr (ctfe-ast-get env func-box)]
        (match (ctfe-expr-unspan env func)
          [(Var candidate)
            (let
              [name : i64
                (cis.intern-expression-name-fallback-id
                  (ctfe-env-structural-session env)
                  candidate)]
              (cond
                [(= name (ctfe-internal-resolved-struct-type-marker-id))
                  (ctfe-expr-resolved-nominal-type
                    (& args)
                    origin
                    env
                    fuel
                    true)]
                [(= name (ctfe-internal-resolved-enum-type-marker-id))
                  (ctfe-expr-resolved-nominal-type
                    (& args)
                    origin
                    env
                    fuel
                    false)]
                [(= name (ctfe-builtin "->"))
                  (ctfe-expr-func-type-at (& args) 0 origin env fuel)]
                [(= name (ctfe-builtin "CFunc"))
                  (ctfe-expr-c-function-type (& args) origin env fuel)]
                [(= name (ctfe-builtin "Array"))
                  (ctfe-expr-array-type (& args) origin env fuel)]
                [(or
                    (= name (ctfe-builtin "__tl_dyn-array"))
                    (=
                      name
                      cbi.compiler-builtin-id-comptime-type-info-slice-variant)
                    (= name cbi.compiler-builtin-id-fix-Box)
                    (= name (ctfe-builtin "Ptr"))
                    (= name (ctfe-builtin "MutPtr")))
                  (ctfe-expr-unary-type name (& args) origin env fuel)]
                [(= name (ctfe-builtin "&"))
                  (ctfe-expr-reference-type (& args) origin env fuel false)]
                [(= name (ctfe-builtin "&mut"))
                  (ctfe-expr-reference-type (& args) origin env fuel true)]
                [(= name (ctfe-builtin "in"))
                  (ctfe-expr-region-type (& args) origin env fuel false)]
                [(= name (cbi.compiler-builtin-ctfe ":invalidate"))
                  (ctfe-expr-region-type (& args) origin env fuel true)]
                [(= name (ctfe-builtin "Tuple"))
                  (match (ctfe-expr-list-to-type-list-at
                    (& args)
                    0
                    origin
                    env
                    fuel)
                    [(Ok elems next-fuel)
                      (Ok
                        (ast.ast-ty-tuple-with-pools (ctfe-env-pools env) elems)
                        next-fuel)]
                    [(Err diag) (Err diag)])]
                [else (ctfe-type-expr-error origin)]))]
          [_ (ctfe-type-expr-error origin)]))]
    ;; In an `Expr` operand, `(& a T)` and `(& T)` parse as borrows (#8581).
    [(Borrow mutable lifetime-id operand-box)
      (ctfe-reference-type-of
        (& (ctfe-ast-get env operand-box))
        (match (ast.ast-borrow-lifetime-from-id lifetime-id)
          [(Named region) region]
          [(Inferred) cbi.compiler-builtin-id-fix-empty])
        origin
        env
        fuel
        mutable)]
    [_ (ctfe-type-expr-error origin)]))

(define (ctfe-quote-type-unquote
  [lifetimes : i64]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfeQuoteType
  (if (= (ast.ast-type-list-store-len (ctfe-env-type-bases env) lifetimes) 1)
    (let
      [name : i64
        (ast.ast-type-list-store-get (ctfe-env-type-bases env) lifetimes 0)]
      (match (ctfe-env-lookup-id env name)
        [(Some value)
          (match value
            [(Type ty) (Ok ty fuel)]
            [(Expr node _)
              (let
                [node-expr : ast.AstExpr (ctfe-ast-get env node)]
                (ctfe-expr-to-type (& node-expr) origin (deref env) fuel))]
            [(CapturedExpr node _ pools)
              (ctfe-expr-to-type
                (& (ast.ast-node-pool-context-expr-get pools node))
                origin
                (ctfe-env-rebase-pools (deref env) pools)
                fuel)]
            [_
              (Err
                (ctfe-evaluation-error
                  origin
                  (cdiag.compiler-diagnostic-typecheck-tagged
                    (TypeMismatch)
                    "type unquote expects a type value")))])]
        [(None)
          (Err
            (ctfe-evaluation-error
              origin
              "type unquote references an unbound type parameter"))]))
    (if (= lifetimes 0)
      (ctfe-type-expr-error origin)
      (Err
        (ctfe-evaluation-error
          origin
          (cdiag.compiler-diagnostic-typecheck-tagged
            (ArityMismatch)
            "type unquote expects exactly one type parameter"))))))

(define (ctfe-quote-type-var [name : i64] [env : (& env CtfeEnv)] [fuel : i64]) : ResultCtfeQuoteType
  (match (ctfe-env-lookup-id env name)
    [(Some value)
      (match value
        [(Type ty) (Ok ty fuel)]
        [_ (Ok (Var (ctfe-quote-name-id env name)) fuel)])]
    [(None) (Ok (Var (ctfe-quote-name-id env name)) fuel)]))

(define (ctfe-quote-type-list-at
  [types : (& types ast.AstTypeList)]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]
  [index : i64]) : ResultCtfeQuoteTypeList
  (if (>= index (ast.ast-type-list-len types))
    (Ok (ast.ast-type-list-new) fuel)
    (let
      [head : ast.AstType
        (ctfe-ty-get
          env
          (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))]
      (match (ctfe-quote-type (& head) env origin fuel)
        [(Ok quoted-head head-fuel)
          (match (ctfe-quote-type-list-at
            types
            env
            origin
            head-fuel
            (+ index 1))
            [(Ok quoted-rest rest-fuel)
              (Ok
                (ast.ast-type-cons-with-pools
                  (ctfe-env-pools env)
                  (& quoted-head)
                  (& quoted-rest))
                rest-fuel)]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)]))))

(define (ctfe-quote-type
  [ty : (& ast.AstType)]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfeQuoteType
  (match ty
    [(Func args ret)
      (match (ctfe-quote-type-list-at
        (& (ctfe-env-type-list env args))
        env
        origin
        fuel
        0)
        [(Ok quoted-args args-fuel)
          (match (ctfe-quote-type
            (& (ctfe-ty-get env ret))
            env
            origin
            args-fuel)
            [(Ok quoted-ret ret-fuel)
              (Ok
                (ast.ast-ty-func-with-pools
                  (ctfe-env-pools env)
                  quoted-args
                  (& quoted-ret))
                ret-fuel)]
            [(Err diag) (Err diag)])]
        [(Err diag) (Err diag)])]
    [(Tuple elems)
      (match (ctfe-quote-type-list-at
        (& (ctfe-env-type-list env elems))
        env
        origin
        fuel
        0)
        [(Ok quoted next-fuel)
          (Ok
            (ast.ast-ty-tuple-with-pools (ctfe-env-pools env) quoted)
            next-fuel)]
        [(Err diag) (Err diag)])]
    [(or (Array elem _) (DynArray elem) (Box elem) (Region _ elem) (Ref _ elem)
         (MutRef _ elem) (Ptr elem) (MutPtr elem) (Slice elem) (CFunc elem _)
         (Invalidate _ elem))
      (match (ctfe-quote-type (& (ctfe-ty-get env elem)) env origin fuel)
        [(Ok quoted next-fuel)
          (let
            [lifetime : i64
              (match ty
                [(or (Region name _) (Ref name _) (MutRef name _)
                     (Invalidate name _))
                  (ctfe-quote-lifetime-id env name)]
                [_ 0])]
            (Ok
              (ctfe-type-with-child ty (ctfe-ty-push env (& quoted)) lifetime)
              next-fuel))]
        [(Err diag) (Err diag)])]
    [(VarArgs name lifetimes)
      (if (= name cbi.compiler-builtin-id-fix-unquote)
        (ctfe-quote-type-unquote lifetimes env origin fuel)
        (Ok
          (VarArgs
            (ctfe-quote-name-id env name)
            (ctfe-quote-lifetime-list env lifetimes))
          fuel))]
    [(StructArgs name lifetimes)
      (Ok
        (StructArgs
          (ctfe-quote-name-id env name)
          (ctfe-quote-lifetime-list env lifetimes))
        fuel)]
    [(EnumArgs name lifetimes)
      (Ok
        (EnumArgs
          (ctfe-quote-name-id env name)
          (ctfe-quote-lifetime-list env lifetimes))
        fuel)]
    [(Struct name) (Ok (Struct (ctfe-quote-name-id env name)) fuel)]
    [(Enum name) (Ok (Enum (ctfe-quote-name-id env name)) fuel)]
    [(Var name) (ctfe-quote-type-var name env fuel)]
    [_ (Ok (ast.clone-ast-type ty) fuel)]))

(define (ctfe-quote-maybe-type
  [maybe-ty : (& ast.AstMaybeType)]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfeQuoteMaybeType
  (match maybe-ty
    [(No) (Ok No fuel)]
    [(Some ty)
      (match (ctfe-quote-type ty env origin fuel)
        [(Ok quoted next-fuel) (Ok (Some quoted) next-fuel)]
        [(Err diag) (Err diag)])]))

(define (ctfe-quote-expr-list
  [exprs : (& ast.AstExprList)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteExprList
  (let
    [out : ast.AstExprList (ast.ast-expr-list-with-capacity exprs.len)]
    (for [index (iterator.range 0 exprs.len)]
      (let
        [head : i64 (ast.ast-expr-list-get exprs index 0)]
        [splice-box : i64
          (if quasiquote
            (match (ast.ast-expr-unspan-with-pools
              (& (ctfe-env-pools env))
              (& (ctfe-ast-get env head)))
              [(UnquoteSplicing inner) inner]
              [_ -1])
            -1)]
        (if (>= splice-box 0)
          (match (ctfe-eval-unquote-splice
            (& (ctfe-ast-get env splice-box))
            (& (ctfe-ast-get env head))
            env
            fuel)
            [(Ok splice next-fuel)
              (ast.ast-expr-list-append-from (&mut out) (& splice) 0)
              (set! fuel next-fuel)]
            [(Err diag) (return (Err diag))])
          (match (ctfe-quote-expr head env fuel quasiquote scratch)
            [(Ok quoted _ next-fuel)
              (ast.ast-expr-list-push (&mut out) quoted)
              (set! fuel next-fuel)]
            [(Err diag) (return (Err diag))]))))
    (Ok out fuel)))

(define (ctfe-quote-param-list
  [params : (& ast.AstParamList)]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfeQuoteParams
  (let
    [out : ast.AstParamList
      (ast.ast-param-list-with-capacity (ast.ast-param-list-len params))]
    [out-fuel
      (try (ctfe-quote-param-list-into params env origin fuel (&mut out)))]
    (Ok out out-fuel)))

(define (ctfe-quote-param-list-into
  [params : (& params ast.AstParamList)]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]
  [out : (&mut out ast.AstParamList)]) : ResultCtfeQuoteParamsBuild
  (for [index (iterator.range 0 (ast.ast-param-list-len params))]
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name ty comptime?)
        (match (ctfe-quote-type (& ty) env origin fuel)
          [(Ok quoted-ty next-fuel)
            (ast.ast-param-list-push
              out
              (ast.AstParam.Param
                (ctfe-quote-name-id env name)
                quoted-ty
                comptime?))
            (set! fuel next-fuel)]
          [(Err diag) (return (Err diag))])]))
  (Ok fuel))

(define (ctfe-quote-pattern-list
  [patterns : (& ast.AstPatternList)]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfeQuotePatternList
  (let
    [out : ast.AstPatternList (ast.ast-pattern-list-with-capacity patterns.len)]
    (for [index (iterator.range 0 patterns.len)]
      (match (ctfe-quote-pattern
        (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
        env
        origin
        fuel)
        [(Ok quoted next-fuel)
          (ast.ast-pattern-list-push (&mut out) quoted)
          (set! fuel next-fuel)]
        [(Err diag) (return (Err diag))]))
    (Ok out fuel)))

(define (ctfe-quote-pattern
  [pattern : ast.AstPattern]
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]) : ResultCtfeQuotePattern
  (match pattern
    [(Var name maybe-ty)
      (match (ctfe-quote-maybe-type (& maybe-ty) env origin fuel)
        [(Ok quoted next-fuel)
          (Ok (Var (ctfe-quote-name-id env name) quoted) next-fuel)]
        [(Err diag) (Err diag)])]
    [(Tuple patterns-box)
      (match (ctfe-quote-pattern-list (& (deref patterns-box)) env origin fuel)
        [(Ok quoted next-fuel) (Ok (ast.ast-pat-tuple quoted) next-fuel)]
        [(Err diag) (Err diag)])]
    [(Array patterns-box)
      (match (ctfe-quote-pattern-list (& (deref patterns-box)) env origin fuel)
        [(Ok quoted next-fuel) (Ok (ast.ast-pat-array quoted) next-fuel)]
        [(Err diag) (Err diag)])]
    [(Slice items-box has-rest)
      (match (ctfe-quote-pattern-list (& (deref items-box)) env origin fuel)
        [(Ok quoted next-fuel)
          (Ok (ast.ast-pat-slice quoted has-rest) next-fuel)]
        [(Err diag) (Err diag)])]
    [(Wildcard) (Ok Wildcard fuel)]
    [(Binding name) (Ok (Binding (ctfe-quote-name-id env name)) fuel)]
    [(Variant name args-box)
      (let
        [quoted-name : i64 (ctfe-quote-name-id env name)]
        (match (ctfe-quote-pattern-list (& (deref args-box)) env origin fuel)
          [(Ok quoted next-fuel)
            (Ok (ast.ast-pat-variant-id quoted-name quoted) next-fuel)]
          [(Err diag) (Err diag)]))]
    [(Literal lit) (Ok (Literal lit) fuel)]
    [(Or patterns-box)
      (match (ctfe-quote-pattern-list (& (deref patterns-box)) env origin fuel)
        [(Ok quoted next-fuel) (Ok (ast.ast-pat-or quoted) next-fuel)]
        [(Err diag) (Err diag)])]
    [(Fields patterns-box)
      (match (ctfe-quote-pattern-list (& (deref patterns-box)) env origin fuel)
        [(Ok quoted next-fuel) (Ok (ast.ast-pat-fields quoted) next-fuel)]
        [(Err diag) (Err diag)])]
    ;; The field name names a struct field, not a binder, so only the entry's
    ;; pattern is quoted.
    [(Field name patterns-box)
      (match (ctfe-quote-pattern-list (& (deref patterns-box)) env origin fuel)
        [(Ok quoted next-fuel) (Ok (Field name (box quoted)) next-fuel)]
        [(Err diag) (Err diag)])]))

(define (ctfe-quote-let-binding-list
  [bindings : (& ast.AstLetBindingList)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteLetBindings
  (let
    [out : ast.AstLetBindingList
      (ast.ast-let-binding-list-with-capacity
        (ast.ast-let-binding-list-len bindings))]
    [out-fuel
      (try
        (ctfe-quote-let-binding-list-into
          bindings
          env
          fuel
          quasiquote
          scratch
          (&mut out)))]
    (Ok out out-fuel)))

(define (ctfe-quote-let-binding-list-into
  [bindings : (& bindings ast.AstLetBindingList)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]
  [out : (&mut out ast.AstLetBindingList)]) : ResultCtfeQuoteLetBindingsBuild
  (for [index (iterator.range 0 (ast.ast-let-binding-list-len bindings))]
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty init)
        (match (ctfe-quote-maybe-type
          (& maybe-ty)
          env
          (& (ctfe-ast-get env init))
          fuel)
          [(Ok quoted-ty type-fuel)
            (match (ctfe-quote-expr init env type-fuel quasiquote scratch)
              [(Ok quoted-init _ init-fuel)
                (ast.ast-let-binding-list-push
                  out
                  (ast.ast-let-binding-id
                    (ctfe-quote-name-id env name)
                    quoted-ty
                    quoted-init))
                (set! fuel init-fuel)]
              [(Err diag) (return (Err diag))])]
          [(Err diag) (return (Err diag))])]))
  (Ok fuel))

(define (ctfe-quote-resource-binding-list
  [bindings : (& ast.AstResourceBindingList)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteResourceBindings
  (let
    [out : ast.AstResourceBindingList
      (ast.ast-resource-binding-list-with-capacity
        (ast.ast-resource-binding-list-len bindings))]
    [out-fuel
      (try
        (ctfe-quote-resource-binding-list-into
          bindings
          env
          fuel
          quasiquote
          scratch
          (&mut out)))]
    (Ok out out-fuel)))

(define (ctfe-quote-resource-binding-list-into
  [bindings : (& bindings ast.AstResourceBindingList)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]
  [out : (&mut out ast.AstResourceBindingList)]) : ResultCtfeQuoteResourceBindingsBuild
  (for [index (iterator.range 0 (ast.ast-resource-binding-list-len bindings))]
    (match (ast.ast-resource-binding-list-get
      bindings
      index
      (ast.ast-resource-binding-fallback))
      [(Binding name init cleanup move-aware?)
        (match (ctfe-quote-expr init env fuel quasiquote scratch)
          [(Ok quoted-init _ init-fuel)
            (match (ctfe-quote-expr cleanup env init-fuel quasiquote scratch)
              [(Ok quoted-cleanup _ cleanup-fuel)
                (ast.ast-resource-binding-list-push
                  out
                  (ast.AstResourceBinding.Binding
                    (ctfe-quote-name-id env name)
                    quoted-init
                    quoted-cleanup
                    move-aware?))
                (set! fuel cleanup-fuel)]
              [(Err diag) (return (Err diag))])]
          [(Err diag) (return (Err diag))])]))
  (Ok fuel))

(define (ctfe-quote-preserve-unquoted-source-span?
  [template : i64]
  [result-node : i64]
  [env : (& env CtfeEnv)]) : bool
  (match (ctfe-expr-unspan env (ctfe-ast-get env template))
    [(Unquote _)
      (>= (ctfe-expr-span-wrapper-inner (& (ctfe-env-pools env)) result-node) 0)]
    [_ false]))

;; Quote the pattern deferred at `index` of the scratch: a match arm's pattern
;; is quoted after its body.
(define (ctfe-quote-child-pattern!
  [env : (& env CtfeEnv)]
  [origin : (& ast.AstExpr)]
  [fuel : i64]
  [scratch : (&mut scratch ast.AstExprChildList)]
  [index : i64]) : ResultCtfeQuotePatternBuild
  (match (ast.ast-expr-child-list-get
    scratch
    index
    (ast.ast-expr-child-fallback))
    [(ast.AstExprChild.Pattern pattern)
      (match (ctfe-quote-pattern pattern env origin fuel)
        [(Ok quoted next-fuel)
          (ast.ast-expr-child-list-set!
            scratch
            index
            (ast.AstExprChild.Pattern quoted))
          (Ok next-fuel)]
        [(Err diag) (Err diag)])]
    [_ (Ok fuel)]))

;; The binder names a rebuilt node carries beside its children, quoted after
;; them; loop index types are kept as they are.
(define (ctfe-quote-binder-names [env : (& env CtfeEnv)] [expr : ast.AstExpr]) : ast.AstExpr
  (match expr
    [(Set name rhs) (Set (ctfe-quote-name-id env name) rhs)]
    [(Borrow mutable lifetime-id place)
      (Borrow
        mutable
        (if (< lifetime-id 0)
          lifetime-id
          (ctfe-quote-name-id env lifetime-id))
        place)]
    [(ForeachActive lane body)
      (ForeachActive (ctfe-quote-name-id env lane) body)]
    [(Foreach payload)
      (match (__tl-box-place payload)
        [(Foreach index t a b d)
          (Foreach
            (box
              (ast.AstForeach.Foreach (ctfe-quote-name-id env index) t a b d)))]
        [(Foreach2 outer t0 a0 b0 inner t1 a1 b1 d)
          (Foreach
            (box
              (ast.AstForeach.Foreach2
                (ctfe-quote-name-id env outer)
                t0
                a0
                b0
                (ctfe-quote-name-id env inner)
                t1
                a1
                b1
                d)))])]
    [(SpmdReduce payload)
      (match (__tl-box-place payload)
        [(Reduce op index t a b d f)
          (SpmdReduce
            (box
              (ast.AstSpmdReduce.Reduce
                op
                (ctfe-quote-name-id env index)
                t
                a
                b
                d
                f)))])]
    [(SpmdScan payload)
      (match (__tl-box-place payload)
        [(Scan op index t a b prefix u d f g)
          (SpmdScan
            (box
              (ast.AstSpmdScan.Scan
                op
                (ctfe-quote-name-id env index)
                t
                a
                b
                (ctfe-quote-name-id env prefix)
                u
                d
                f
                g)))])]
    [(SpmdCompact payload)
      (match (__tl-box-place payload)
        [(Compact index t a b slot u d f g)
          (SpmdCompact
            (box
              (ast.AstSpmdCompact.Compact
                (ctfe-quote-name-id env index)
                t
                a
                b
                (ctfe-quote-name-id env slot)
                u
                d
                f
                g)))])]
    [_ expr]))

;; Quote the children of a node without an expression list in payload order,
;; threading the fuel, and push the rebuilt node. The children pass through
;; `scratch` from its current length, which is truncated back on every path.
;; A type-id child is quoted when reached but interned after the last child,
;; and a match arm's pattern is quoted after its body, as the per-variant
;; builders did. The result type is the last child's when `child-ty?` (for a
;; type-id child, its quoted type), else `Expr`.
(define (ctfe-quote-children
  [expr-id : i64]
  [expr : ast.AstExpr]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [child-ty? : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteExpr
  (let
    [start : i64 scratch.len]
    [_ : unit (ast.ast-expr-children-into! (ctfe-ast-get env expr-id) scratch)]
    [end : i64 scratch.len]
    [ty : ast.AstType (Expr)]
    [type-ids? : bool false]
    [pattern : i64 -1]
    [i : i64 start]
    (while (< i end)
      (match (ast.ast-expr-child-list-get
        scratch
        i
        (ast.ast-expr-child-fallback))
        [(ast.AstExprChild.Expr child)
          (match (ctfe-quote-expr child env fuel quasiquote scratch)
            [(Ok quoted child-ty next-fuel)
              (ast.ast-expr-child-list-set!
                scratch
                i
                (ast.AstExprChild.Expr quoted))
              (set! ty child-ty)
              (set! fuel next-fuel)
              (when
                (>= pattern 0)
                (match (ctfe-quote-child-pattern!
                  env
                  (& (ctfe-ast-get env child))
                  fuel
                  scratch
                  pattern)
                  [(Ok pattern-fuel) (set! fuel pattern-fuel)]
                  [(Err diag)
                    (ast.ast-expr-child-list-truncate! scratch start)
                    (return (Err diag))])
                (set! pattern -1))]
            [(Err diag)
              (ast.ast-expr-child-list-truncate! scratch start)
              (return (Err diag))])]
        [(ast.AstExprChild.TypeId child)
          (match (ctfe-quote-type (& (ctfe-ty-get env child)) env (& expr) fuel)
            [(Ok quoted next-fuel)
              (ast.ast-expr-child-list-set!
                scratch
                i
                (ast.AstExprChild.Type quoted))
              (set! type-ids? true)
              (set! fuel next-fuel)]
            [(Err diag)
              (ast.ast-expr-child-list-truncate! scratch start)
              (return (Err diag))])]
        [(ast.AstExprChild.Type _) unit]
        [(ast.AstExprChild.Pattern _) (set! pattern i)])
      (set! i (+ i 1)))
    ;; No variant has both type-id and type children, so here every type slot
    ;; holds a quoted type id.
    (when
      type-ids?
      (set! i start)
      (while (< i end)
        (match (ast.ast-expr-child-list-get
          scratch
          i
          (ast.ast-expr-child-fallback))
          [(ast.AstExprChild.Type quoted)
            (ast.ast-expr-child-list-set!
              scratch
              i
              (ast.AstExprChild.TypeId (ctfe-ty-push env (& quoted))))
            (set! ty quoted)]
          [_ unit])
        (set! i (+ i 1))))
    (let
      [node : i64
        (ctfe-ast-push
          env
          (ctfe-quote-binder-names
            env
            (ast.ast-expr-with-children-from! expr scratch start)))]
      (ast.ast-expr-child-list-truncate! scratch start)
      (Ok
        node
        (if child-ty?
          ty
          (Expr))
        fuel))))

;; Push the list-bearing `expr` rebuilt over its quoted leading child and
;; items; a quoted call also records its head for macro provenance.
(define (ctfe-quote-list-push
  [env : (& env CtfeEnv)]
  [expr : (& ast.AstExpr)]
  [head : i64]
  [items : ast.AstExprList]) : i64
  (match expr
    [(Call _ _)
      (ctfe-ast-expr-call-with-provenance
        (ctfe-env-macro-state env)
        (ctfe-env-pools env)
        head
        (& items))]
    [(While _ _) (ctfe-ast-push env (While head items))]
    [(WithEscape _ _) (ctfe-ast-push env (WithEscape head items))]
    [(InArena _ _) (ctfe-ast-push env (InArena head items))]
    [(WithRegion name _)
      (ctfe-ast-push env (WithRegion (ctfe-quote-name-id env name) items))]
    [(WithScratch _) (ctfe-ast-push env (WithScratch items))]
    [(BracketClause _) (ctfe-ast-push env (BracketClause items))]
    [(Tuple _) (ctfe-ast-push env (Tuple items))]
    [(Array _) (ctfe-ast-push env (Array items))]
    [(DynArray _) (ctfe-ast-push env (DynArray items))]
    [(Begin _) (ctfe-ast-push env (Begin items))]
    [(Unsafe _) (ctfe-ast-push env (Unsafe items))]
    ;; The remaining list form, `Syscall`.
    [_ (ctfe-ast-push env (Syscall items))]))

;; A list-bearing node: quote its leading child, if any, then its trailing
;; expression list, which quasiquote splices into.
(define (ctfe-quote-list-node
  [expr : (& ast.AstExpr)]
  [items : (& ast.AstExprList)]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteExpr
  (match expr
    [(or (WithEscape _ _) (WithScratch _))
      ;; A produced scratch form is expanded again for its clone-out step.
      (ctfe-result-may-contain-macro-note-for-state! (ctfe-env-macro-state env))]
    [_ unit])
  (let
    [head : i64
      (match expr
        [(or (Call head _) (While head _) (WithEscape head _) (InArena head _))
          head]
        [_ -1])]
    [quoted-head : i64 -1]
    (when
      (>= head 0)
      (match (ctfe-quote-expr head env fuel quasiquote scratch)
        [(Ok quoted _ head-fuel)
          (set! quoted-head quoted)
          (set! fuel head-fuel)]
        [(Err diag) (return (Err diag))]))
    (match (ctfe-quote-expr-list items env fuel quasiquote scratch)
      [(Ok quoted-items items-fuel)
        (Ok
          (ctfe-quote-list-push env expr quoted-head quoted-items)
          (Expr)
          items-fuel)]
      [(Err diag) (Err diag)])))

;; A template `set!` whose target is unquoted: the target must evaluate to a
;; name, a struct field place or a box place.
(define (ctfe-quote-unquote-set
  [inner-box : i64]
  [value-box : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteExpr
  (let
    [inner : ast.AstExpr (ctfe-ast-get env inner-box)]
    (match (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools env)) (& inner))
      [(Unquote target-box)
        (if quasiquote
          (match (ctfe-eval-unquote-expr
            (& (ctfe-ast-get env target-box))
            (& inner)
            env
            fuel)
            [(Ok quoted-target _ target-fuel)
              (match (ctfe-quote-expr
                value-box
                env
                target-fuel
                quasiquote
                scratch)
                [(Ok quoted-value _ value-fuel)
                  (match (ctfe-expr-unspan env (ctfe-ast-get env quoted-target))
                    [(Var name)
                      (Ok
                        (ast.ast-expr-set-id-with-pools
                          (ctfe-env-pools env)
                          name
                          quoted-value)
                        (Expr)
                        value-fuel)]
                    [(StructGet receiver-box target-field)
                      (Ok
                        (ast.ast-expr-struct-set-id-with-pools
                          (ctfe-env-pools env)
                          (ctfe-expr-rewrap-macro-expansions-with-pools
                            (ctfe-env-pools env)
                            quoted-target
                            receiver-box)
                          target-field
                          quoted-value)
                        (Expr)
                        value-fuel)]
                    [(BoxGet receiver-box)
                      (Ok
                        (ast.ast-expr-box-set-with-pools
                          (ctfe-env-pools env)
                          (ctfe-expr-rewrap-macro-expansions-with-pools
                            (ctfe-env-pools env)
                            quoted-target
                            receiver-box)
                          quoted-value)
                        (Expr)
                        value-fuel)]
                    [_
                      (Err
                        (ctfe-evaluation-error
                          (& inner)
                          "quasiquote set! target must evaluate to a name, struct field place, or box place"))])]
                [(Err diag) (Err diag)])]
            [(Err diag) (Err diag)])
          (Err
            (ctfe-evaluation-error
              (& inner)
              "unquote set! target is only valid inside quasiquote")))]
      [_
        (Err
          (ctfe-evaluation-error
            (& inner)
            "internal unquote set! target must be an unquote form"))])))

;; Quote the node `expr-id`. Leaves, forms whose result type or binders need
;; their own order, and the unquote forms have arms; list-bearing nodes splice
;; through `ctfe-quote-list-node`, and every other node quotes its children
;; through `ctfe-quote-children`, using `scratch` above its current length.
(define (ctfe-quote-expr
  [expr-id : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]
  [scratch : (&mut scratch ast.AstExprChildList)]) : ResultCtfeQuoteExpr
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    [spanned-inner : i64 (ctfe-expr-span-wrapper-inner (& pools) expr-id)]
    (when
      (>= spanned-inner 0)
      (return
        (match (ctfe-quote-expr spanned-inner env fuel quasiquote scratch)
          [(Ok node ty next-fuel)
            ;; An unquoted macro argument is already source-spanned at its
            ;; call site. Preserve that origin rather than covering it with
            ;; the template's quasiquote span, while retaining the template
            ;; span for synthetic expressions with no caller origin.
            (if (and
              quasiquote
              (ctfe-quote-preserve-unquoted-source-span? spanned-inner node env))
              (Ok node ty next-fuel)
              (match (ast.ast-node-pool-context-expr-view-span
                (& pools)
                expr-id)
                [(Some span)
                  (Ok
                    ;; The pool records this as canonical when `node` has no source
                    ;; owner, or as a sparse ReSpan when a template view genuinely
                    ;; differs. The unquoted branch above never manufactures that
                    ;; alternate view: caller syntax keeps caller provenance.
                    (ast.ast-expr-source-view-with-pools pools node span)
                    ty
                    next-fuel)]
                [(No) (Ok node ty next-fuel)]))]
          [(Err diag) (Err diag)]))))
  (let
    [expr : ast.AstExpr (ctfe-ast-get env expr-id)]
    (match (& expr)
      [(Var name)
        (Ok (ctfe-ast-push env (Var (ctfe-quote-name-id env name))) (Expr) fuel)]
      [(Literal lit)
        (Ok
          (ctfe-ast-push env (Literal (ast.clone-ast-literal lit)))
          (ctfe-quote-literal-type lit)
          fuel)]
      [(BinaryData bytes)
        (Ok (ctfe-ast-push env (BinaryData (string.copy bytes))) (Expr) fuel)]
      [(If cond-box then-branch-box else-branch-box)
        (match (ctfe-quote-expr cond-box env fuel quasiquote scratch)
          [(Ok quoted-cond cond-ty cond-fuel)
            (match (ctfe-quote-expr
              then-branch-box
              env
              cond-fuel
              quasiquote
              scratch)
              [(Ok quoted-then then-ty then-fuel)
                (match (ctfe-quote-expr
                  else-branch-box
                  env
                  then-fuel
                  quasiquote
                  scratch)
                  [(Ok quoted-else else-ty else-fuel)
                    (Ok
                      (ast.ast-expr-if-with-pools
                        (ctfe-env-pools env)
                        quoted-cond
                        quoted-then
                        quoted-else)
                      (ctfe-quote-if-type (& cond-ty) then-ty (& else-ty))
                      else-fuel)]
                  [(Err diag) (Err diag)])]
              [(Err diag) (Err diag)])]
          [(Err diag) (Err diag)])]
      [(Let let-box)
        (match let-box
          [(Let bindings body-box)
            (match (ctfe-quote-let-binding-list
              (& bindings)
              env
              fuel
              quasiquote
              scratch)
              [(Ok quoted-bindings bindings-fuel)
                (match (ctfe-quote-expr
                  body-box
                  env
                  bindings-fuel
                  quasiquote
                  scratch)
                  [(Ok quoted-body body-ty body-fuel)
                    (Ok
                      (ast.ast-expr-let-with-pools
                        (ctfe-env-pools env)
                        quoted-bindings
                        quoted-body)
                      body-ty
                      body-fuel)]
                  [(Err diag) (Err diag)])]
              [(Err diag) (Err diag)])])]
      [(Lambda lambda-box)
        (match lambda-box
          [(Lambda params maybe-ret body-box)
            (match (ctfe-quote-param-list (& params) env (& expr) fuel)
              [(Ok quoted-params params-fuel)
                (match (ctfe-quote-maybe-type
                  (& maybe-ret)
                  env
                  (& expr)
                  params-fuel)
                  [(Ok quoted-ret ret-fuel)
                    (match (ctfe-quote-expr
                      body-box
                      env
                      ret-fuel
                      quasiquote
                      scratch)
                      [(Ok quoted-body _ next-fuel)
                        (Ok
                          (ast.ast-expr-lambda-with-pools
                            (ctfe-env-pools env)
                            quoted-params
                            quoted-ret
                            quoted-body)
                          (Expr)
                          next-fuel)]
                      [(Err diag) (Err diag)])]
                  [(Err diag) (Err diag)])]
              [(Err diag) (Err diag)])])]
      [(WithResource wr-box)
        (match wr-box
          [(WithResource bindings body)
            (match (ctfe-quote-resource-binding-list
              (& bindings)
              env
              fuel
              quasiquote
              scratch)
              [(Ok quoted-bindings bindings-fuel)
                (match (ctfe-quote-expr-list
                  body
                  env
                  bindings-fuel
                  quasiquote
                  scratch)
                  [(Ok quoted-body body-fuel)
                    (Ok
                      (ctfe-ast-push
                        env
                        (WithResource
                          (box
                            (ast.AstWithResource.WithResource
                              quoted-bindings
                              quoted-body))))
                      (Expr)
                      body-fuel)]
                  [(Err diag) (Err diag)])]
              [(Err diag) (Err diag)])])]
      [(StructSet inner-box field value-box)
        (if (= field (ast.ast-expr-unquote-set-target-field-id))
          (ctfe-quote-unquote-set
            inner-box
            value-box
            env
            fuel
            quasiquote
            scratch)
          (ctfe-quote-children expr-id expr env fuel quasiquote false scratch))]
      [(Unquote inner-box)
        (if quasiquote
          (ctfe-eval-unquote-expr
            (& (ctfe-ast-get env inner-box))
            (& expr)
            env
            fuel)
          (ctfe-quote-children expr-id expr env fuel quasiquote false scratch))]
      [(UnquoteSplicing _)
        (if quasiquote
          (Err
            (ctfe-evaluation-error
              (& expr)
              "unquote-splicing is only valid in a quasiquote list"))
          (ctfe-quote-children expr-id expr env fuel quasiquote false scratch))]
      [(or (Quote _) (Quasiquote _)) (Ok (ctfe-ast-push env expr) (Expr) fuel)]
      [(or (Ann _ _) (Cast _ _) (Comptime _) (MacroExpansion _ _ _))
        (ctfe-quote-children expr-id expr env fuel quasiquote true scratch)]
      [(or (Call _ items) (While _ items) (WithEscape _ items) (InArena _ items)
           (WithRegion _ items) (WithScratch items) (BracketClause items)
           (Tuple items) (Array items) (DynArray items) (Begin items)
           (Unsafe items) (Syscall items))
        (ctfe-quote-list-node (& expr) items env fuel quasiquote scratch)]
      [_ (ctfe-quote-children expr-id expr env fuel quasiquote false scratch)])))

(define (ctfe-eval-quote
  [template : i64]
  [env : (& env CtfeEnv)]
  [fuel : i64]
  [quasiquote : bool]) : ResultCtfe
  (let
    ;; A transformer body is read from its definition snapshot, while an
    ;; unquoted parameter may carry a newer snapshot of the same backing pool.
    ;; Quote construction must append through that newer live state cell or a
    ;; parent can overwrite its just-produced child. Rebase once here so every
    ;; recursive expression and type constructor uses the captured pool while
    ;; retaining access to the shared definition nodes.
    [quote-env : CtfeEnv
      (match (ctfe-env-syntax-pools-live env)
        [(Some pools) (ctfe-env-rebase-syntax-pools (deref env) pools)]
        [(None) (deref env)])]
    [scratch : ast.AstExprChildList (ast.ast-expr-child-list-with-capacity 0)]
    (match (ctfe-quote-expr
      template
      (& quote-env)
      fuel
      quasiquote
      (&mut scratch))
      [(Ok node ty next-fuel) (Ok (Expr node ty) next-fuel)]
      [(Err diag) (Err diag)])))

;; --- expr constructors and inspectors ----------------------------------------
;; Macro transformers need to build and pattern-match AST nodes at comptime.
;; These constructors / inspectors cover the forms needed by v1 macros
;; (and, or, when, unless, cond): literals, variables, if, and call.
;; EQ -------------------------------------------------------------------------
(define (ctfe-literal-eq
  [session : cis.InternStructuralSessionHandle]
  [a : (& ast.AstLiteral)]
  [b : (& ast.AstLiteral)]) : bool
  (match a
    [(Int a-n a-text)
      (match b
        [(Int b-n b-text)
          (=
            (ast.ast-int-literal-value-or-payload a-n a-text)
            (ast.ast-int-literal-value-or-payload b-n b-text))]
        [_ false])]
    [(Bool a-b)
      (match b
        [(Bool b-b) (= a-b b-b)]
        [_ false])]
    [(Char a-c)
      (match b
        [(Char b-c) (= a-c b-c)]
        [_ false])]
    [(Float a-text)
      (match b
        [(Float b-text) (string.eq a-text b-text)]
        [_ false])]
    [(String a-id)
      (match b
        [(String b-id)
          (string.eq
            (ctfe-name-text-for-session session a-id)
            (ctfe-name-text-for-session session b-id))]
        [_ false])]
    [(Unit)
      (match b
        [(Unit) true]
        [_ false])]
    [_ false]))

(define (ctfe-maybe-type-eq-in-env
  [env : (& env CtfeEnv)]
  [a : (& ast.AstMaybeType)]
  [b : (& ast.AstMaybeType)]) : bool
  (match a
    [(No)
      (match b
        [(No) true]
        [_ false])]
    [(Some a-ty)
      (match b
        [(Some b-ty) (ctfe-type-eq-in-env env a-ty b-ty)]
        [_ false])]))

(define (ctfe-pattern-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstPattern)]
  [b : (& ast.AstPattern)]) : bool
  (match a
    [(Var a-name a-ty)
      (match b
        [(Var b-name b-ty)
          (and (= a-name b-name) (ctfe-maybe-type-eq-in-env env a-ty b-ty))]
        [_ false])]
    [(Tuple a-items-box)
      (match b
        [(Tuple b-items-box)
          (ctfe-pattern-list-eq-in-env env a-items-box b-items-box)]
        [_ false])]
    [(Array a-items-box)
      (match b
        [(Array b-items-box)
          (ctfe-pattern-list-eq-in-env env a-items-box b-items-box)]
        [_ false])]
    [(Slice a-items-box a-rest)
      (match b
        [(Slice b-items-box b-rest)
          (and
            (= a-rest b-rest)
            (ctfe-pattern-list-eq-in-env env a-items-box b-items-box))]
        [_ false])]
    [(Wildcard)
      (match b
        [(Wildcard) true]
        [_ false])]
    [(Binding a-name)
      (match b
        [(Binding b-name) (= a-name b-name)]
        [_ false])]
    [(Variant a-name a-items-box)
      (match b
        [(Variant b-name b-items-box)
          (and
            (= a-name b-name)
            (ctfe-pattern-list-eq-in-env env a-items-box b-items-box))]
        [_ false])]
    [(Literal a-lit)
      (match b
        [(Literal b-lit)
          (ctfe-literal-eq (ctfe-env-structural-session (& env)) a-lit b-lit)]
        [_ false])]
    [(ast.AstPattern.Or a-items-box)
      (match b
        [(ast.AstPattern.Or b-items-box)
          (ctfe-pattern-list-eq-in-env env a-items-box b-items-box)]
        [_ false])]
    [(ast.AstPattern.Fields a-items-box)
      (match b
        [(ast.AstPattern.Fields b-items-box)
          (ctfe-pattern-list-eq-in-env env a-items-box b-items-box)]
        [_ false])]
    [(ast.AstPattern.Field a-name a-items-box)
      (match b
        [(ast.AstPattern.Field b-name b-items-box)
          (and
            (= a-name b-name)
            (ctfe-pattern-list-eq-in-env env a-items-box b-items-box))]
        [_ false])]))

(define (ctfe-pattern-list-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstPatternList)]
  [b : (& ast.AstPatternList)]) : bool
  (and (= a.len b.len) (ctfe-pattern-list-eq-in-env-at env a b)))

(define (ctfe-pattern-list-eq-in-env-at
  [env : CtfeEnv]
  [a : (& a ast.AstPatternList)]
  [b : (& b ast.AstPatternList)]) : bool
  (for [index (iterator.range 0 a.len)]
    (unless
      (ctfe-pattern-eq-in-env
        env
        (& (ast.ast-pattern-list-get a index (ast.ast-pattern-fallback)))
        (& (ast.ast-pattern-list-get b index (ast.ast-pattern-fallback))))
      (return false))
    unit)
  true)

(define (ctfe-expr-eq-inner-in-env
  [env : CtfeEnv]
  [a : (& ast.AstExpr)]
  [b : (& ast.AstExpr)]) : bool
  ;; Structural equality through the AstExpr child schema. The operands are
  ;; unspanned, so neither is a source view or MacroExpansion; for-owned planner
  ;; forms never compare equal.
  (if (ast.ast-expr-for-owned? a)
    false
    (ast.ast-expr-children-eq?
      (owned_view.compiler-owned-reference-shared-view a)
      (owned_view.compiler-owned-reference-shared-view b)
      ctfe-expr-id-eq-in-env
      ctfe-type-id-eq-in-env
      ctfe-type-eq-in-env
      ctfe-pattern-eq-in-env
      ctfe-literal-eq-in-env
      env)))

(define (ctfe-expr-id-eq-in-env [env : CtfeEnv] [a : i64] [b : i64]) : bool
  (ctfe-expr-eq-in-env env (& (ctfe-ast-get env a)) (& (ctfe-ast-get env b))))

(define (ctfe-type-id-eq-in-env [env : CtfeEnv] [a : i64] [b : i64]) : bool
  (ctfe-type-eq-in-env env (& (ctfe-ty-get env a)) (& (ctfe-ty-get env b))))

(define (ctfe-literal-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstLiteral)]
  [b : (& ast.AstLiteral)]) : bool
  (ctfe-literal-eq (ctfe-env-structural-session (& env)) a b))

(define (ctfe-expr-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstExpr)]
  [b : (& ast.AstExpr)]) : bool
  (ctfe-expr-eq-inner-in-env
    env
    (& (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools env)) a))
    (& (ast.ast-expr-unspan-with-pools (& (ctfe-env-pools env)) b))))

(define (ctfe-expr-list-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstExprList)]
  [b : (& ast.AstExprList)]) : bool
  (let
    [len : i64 (ast.ast-expr-list-len a)]
    (unless (= len (ast.ast-expr-list-len b)) (return false))
    (for [index (iterator.range 0 len)]
      (unless
        (ctfe-expr-id-eq-in-env
          env
          (ast.ast-expr-list-get a index 0)
          (ast.ast-expr-list-get b index 0))
        (return false)))
    true))

(define (ctfe-expr-clause-eq-in-env
  [env : CtfeEnv]
  [a : ast.AstExprClause]
  [b : ast.AstExprClause]) : bool
  (let
    [a-first : ast.AstExpr (ctfe-ast-get env (ctfe-expr-clause-first a))]
    [b-first : ast.AstExpr (ctfe-ast-get env (ctfe-expr-clause-first b))]
    [a-second : ast.AstExpr (ctfe-ast-get env (ctfe-expr-clause-second a))]
    [b-second : ast.AstExpr (ctfe-ast-get env (ctfe-expr-clause-second b))]
    (and
      (ctfe-expr-eq-in-env env (& a-first) (& b-first))
      (ctfe-expr-eq-in-env env (& a-second) (& b-second)))))

(define (ctfe-expr-clause-list-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstExprClauseList)]
  [b : (& ast.AstExprClauseList)]) : bool
  (if (= a.len b.len)
    (ctfe-expr-clause-list-eq-at-in-env env a b)
    false))

(define (ctfe-expr-clause-list-eq-at-in-env
  [env : CtfeEnv]
  [a : (& a ast.AstExprClauseList)]
  [b : (& b ast.AstExprClauseList)]) : bool
  (for [index (iterator.range 0 a.len)]
    (unless
      (ctfe-expr-clause-eq-in-env
        env
        (ast.ast-expr-clause-list-get a index (ast.ast-expr-clause-fallback))
        (ast.ast-expr-clause-list-get b index (ast.ast-expr-clause-fallback)))
      (return false))
    unit)
  true)

(define (ctfe-expr-binding-clause-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstExprBindingClause)]
  [b : (& ast.AstExprBindingClause)]) : bool
  (let
    [a-ty : ast.AstExpr (ctfe-ast-get env a.ty)]
    [b-ty : ast.AstExpr (ctfe-ast-get env b.ty)]
    [a-init : ast.AstExpr (ctfe-ast-get env a.init)]
    [b-init : ast.AstExpr (ctfe-ast-get env b.init)]
    (and
      (= a.name.value b.name.value)
      (= a.has-type b.has-type)
      (ctfe-expr-eq-in-env env (& a-ty) (& b-ty))
      (ctfe-expr-eq-in-env env (& a-init) (& b-init)))))

(define (ctfe-expr-binding-clause-list-eq-in-env
  [env : CtfeEnv]
  [a : (& ast.AstExprBindingClauseList)]
  [b : (& ast.AstExprBindingClauseList)]) : bool
  (if (= a.len b.len)
    (ctfe-expr-binding-clause-list-eq-at-in-env env a b)
    false))

(define (ctfe-expr-binding-clause-list-eq-at-in-env
  [env : CtfeEnv]
  [a : (& a ast.AstExprBindingClauseList)]
  [b : (& b ast.AstExprBindingClauseList)]) : bool
  (for [index (iterator.range 0 a.len)]
    (unless
      (ctfe-expr-binding-clause-eq-in-env
        env
        (& (array-ref a.slots index))
        (& (array-ref b.slots index)))
      (return false))
    unit)
  true)

(define (ctfe-expr-eq [a : (& ast.AstExpr)] [b : (& ast.AstExpr)]) : bool
  (ctfe-expr-eq-in-env (ctfe-env-empty) a b))

(define (ctfe-expr-list-length [lst : (& lst ast.AstExprList)]) : i64
  lst.len)

(define (ctfe-expr-clause-first [clause : (& clause ast.AstExprClause)]) : i64
  clause.first)

(define (ctfe-expr-clause-second [clause : (& clause ast.AstExprClause)]) : i64
  clause.second)

(define (ctfe-expr-clause-list-length [lst : (& lst ast.AstExprClauseList)]) : i64
  lst.len)

(define (ctfe-expr-clause-list-nth
  [lst : (& lst ast.AstExprClauseList)]
  [index : i64]) : ast.AstExprClause
  (if (or (< index 0) (>= index lst.len))
    (ast.ast-expr-clause
      (ast.ast-node-push (Literal (Unit)))
      (ast.ast-node-push (Literal (Unit))))
    (ast.ast-expr-clause-list-get lst index (ast.ast-expr-clause-fallback))))

(define (ctfe-expr-clause-as-bracket-expr-in-env
  [env : CtfeEnv]
  [clause : ast.AstExprClause]) : i64
  (ast.ast-expr-bracket-clause-with-pools
    (ctfe-env-pools env)
    (ast.ast-expr-cons
      (ctfe-expr-clause-first clause)
      (&
        (ast.ast-expr-cons
          (ctfe-expr-clause-second clause)
          (& (ast.ast-expr-list-new)))))))

(define (ctfe-expr-clause-list->expr-list-in-env
  [env : CtfeEnv]
  [lst : (& ast.AstExprClauseList)]) : ast.AstExprList
  (let
    [out : ast.AstExprList (ast.ast-expr-list-with-capacity lst.len)]
    (ctfe-expr-clause-list->expr-list-into env lst 0 (&mut out))
    out))

(define (ctfe-expr-clause-list->expr-list-into
  [env : CtfeEnv]
  [lst : (& lst ast.AstExprClauseList)]
  [index : i64]
  [out : (&mut out ast.AstExprList)]) : unit
  (unless
    (>= index lst.len)
    (ast.ast-expr-list-push
      out
      (ctfe-expr-clause-as-bracket-expr-in-env
        env
        (ast.ast-expr-clause-list-get lst index (ast.ast-expr-clause-fallback))))
    (ctfe-expr-clause-list->expr-list-into env lst (+ index 1) out)))

(define (ctfe-expr-binding-clause-name-id [clause : ast.AstExprBindingClause]) : ci.InternSyntaxId
  clause.name)

(define (ctfe-expr-binding-clause-has-type?
  [clause : (& ast.AstExprBindingClause)]) : bool
  clause.has-type)

(define (ctfe-expr-binding-clause-type [clause : (& ast.AstExprBindingClause)]) : i64
  clause.ty)

(define (ctfe-expr-binding-clause-init [clause : (& ast.AstExprBindingClause)]) : i64
  clause.init)

;; `expr-binding-clause-init-callee`: the `module/name` identity of the
;; function the initializer calls directly, recorded when the clause was
;; captured, or "".
(define (ctfe-expr-binding-clause-init-callee-value
  [clause : (& ast.AstExprBindingClause)]) : CompilerCtfeValue
  (if (and
    (ci.intern-renderable-id? clause.init-callee-module)
    (ci.intern-renderable-id? clause.init-callee-name))
    (ctfe-generated-string-value
      (str_cat.str-cat
        (ci.intern-str clause.init-callee-module)
        "/"
        (ci.intern-str clause.init-callee-name)))
    (String "" cbi.compiler-builtin-id-fix-empty)))

(define (ctfe-expr-binding-clause-list-length
  [lst : (& lst ast.AstExprBindingClauseList)]) : i64
  lst.len)

(define (ctfe-expr-binding-clause-empty-default) : ast.AstExprBindingClause
  (let
    [unit-expr : i64 (ast.ast-node-push (Literal (Unit)))]
    (ast.ast-expr-binding-clause-id
      (ci.intern-syntax-id-from-raw 0)
      false
      unit-expr
      unit-expr
      (ctfe-untyped-expr-type)
      (ast.ast-source-span 0 0 0 0))))

(define (ctfe-expr-binding-clause-list-nth
  [lst : (& ast.AstExprBindingClauseList)]
  [index : i64]) : ast.AstExprBindingClause
  (if (or (< index 0) (>= index lst.len))
    (ctfe-expr-binding-clause-empty-default)
    (ast.ast-expr-binding-clause-list-get
      lst
      index
      (ast.ast-expr-binding-clause-fallback))))

(define (ctfe-expr-binding-clause-as-bracket-expr-in-env
  [env : CtfeEnv]
  [clause : ast.AstExprBindingClause]) : i64
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    [init-node : i64
      (ctfe-caller-origin-expr-node-with-pools
        pools
        clause.init
        (& clause.init-produced))]
    [name-expr : i64
      (ctfe-ast-push env (Var (ci.intern-syntax-id-value clause.name)))]
    [bracket : i64
      (if clause.has-type
        (ast.ast-expr-bracket-clause-with-pools
          pools
          (ast.ast-expr-cons
            name-expr
            (&
              (ast.ast-expr-cons
                (ctfe-ast-push env (Var cbi.compiler-builtin-id-fix-colon))
                (&
                  (ast.ast-expr-cons
                    clause.ty
                    (&
                      (ast.ast-expr-cons init-node (& (ast.ast-expr-list-new))))))))))
        (ast.ast-expr-bracket-clause-with-pools
          pools
          (ast.ast-expr-cons
            name-expr
            (& (ast.ast-expr-cons init-node (& (ast.ast-expr-list-new)))))))]
    (ast.ast-expr-source-view-with-pools pools bracket clause.span)))

(define (ctfe-expr-binding-clause-list->expr-list-in-env
  [env : CtfeEnv]
  [lst : (& ast.AstExprBindingClauseList)]) : ast.AstExprList
  (let
    [out : ast.AstExprList (ast.ast-expr-list-with-capacity lst.len)]
    (ctfe-expr-binding-clause-list->expr-list-into env lst 0 (&mut out))
    out))

(define (ctfe-expr-binding-clause-list->expr-list-into
  [env : CtfeEnv]
  [lst : (& lst ast.AstExprBindingClauseList)]
  [index : i64]
  [out : (&mut out ast.AstExprList)]) : unit
  (unless
    (>= index lst.len)
    (ast.ast-expr-list-push
      out
      (ctfe-expr-binding-clause-as-bracket-expr-in-env
        env
        (ast.ast-expr-binding-clause-list-get
          lst
          index
          (ast.ast-expr-binding-clause-fallback))))
    (ctfe-expr-binding-clause-list->expr-list-into env lst (+ index 1) out)))

;; INSPECTORS (predicates) -----------------------------------------------------
(define (ctfe-expr-if-in-env? [env : CtfeEnv] [e : i64]) : bool
  (match (ctfe-ast-get env e)
    [(If _ _ _) true]
    [_ false]))

;; INSPECTORS (extractors) -----------------------------------------------------
(define (ctfe-expr-if-cond-in-env [env : CtfeEnv] [e : i64]) : i64
  (match (ctfe-ast-get env e)
    [(If c _ _) c]
    [_ (ctfe-ast-push env (Literal (Unit)))]))

(define (ctfe-expr-if-then-in-env [env : CtfeEnv] [e : i64]) : i64
  (match (ctfe-ast-get env e)
    [(If _ t _) t]
    [_ (ctfe-ast-push env (Literal (Unit)))]))

(define (ctfe-expr-if-else-in-env [env : CtfeEnv] [e : i64]) : i64
  (match (ctfe-ast-get env e)
    [(If _ _ el) el]
    [_ (ctfe-ast-push env (Literal (Unit)))]))

(define (ctfe-expr-list-nth [lst : (& lst ast.AstExprList)] [index : i64]) : i64
  (if (or (< index 0) (>= index lst.len))
    (ast.ast-node-push (Literal (Unit)))
    (ast.ast-expr-list-get lst index 0)))

;; --- folding ----------------------------------------------------------------
;; Convert a folded compile-time value into the AST literal that lowering then
;; materializes through the ordinary literal path. Expr / ExprList values are
;; compile-time only and have no runtime literal form; this is used for scalar
;; value lowering.
(define (ctfe-value-to-literal [value : (& CompilerCtfeValue)]) : ast.AstLiteral
  (match value
    [(I64 n) (ast.ast-lit-int n)]
    [(F64 n) (Float (cfloat.compiler-float-format-f64 n))]
    [(F32 n)
      (Float
        (cfloat.compiler-float-format-f64
          (cfloat.compiler-float-round-f32-as-f64 n)))]
    [(Bool b) (Bool b)]
    [(Char c) (Char c)]
    [(or (String _ string-id) (Name _ string-id)) (String string-id)]
    [(or (Unit) (Type _) (Expr _ _) (CapturedExpr _ _ _) (ExprList _)
         (CapturedExprList _ _) (ExprClause _) (CapturedExprClause _ _)
         (ExprClauseList _) (CapturedExprClauseList _ _) (ExprBindingClause _)
         (ExprBindingClauseList _) (Pattern _) (PatternList _) (MatchArm _)
         (MatchArmList _) (LetBinding _) (LetBindingList _) (TypeInfo _)
         (TypeInfoBox _) (TypeInfoList _) (TypeField _ _) (TypeFieldList _)
         (TypeVariantPayload _) (TypeVariantPayloadList _) (TypeVariant _ _)
         (TypeVariantList _))
      (Unit)]))

(define (ctfe-value-to-literal-for-type
  [value : (& CompilerCtfeValue)]
  [ty : (& ast.AstType)]) : ast.AstLiteral
  (match ty
    [(F32)
      (match (ctfe-value-owned-copy value)
        [(F64 n)
          (Float
            (cfloat.compiler-float-format-f64
              (cfloat.compiler-float-round-f32-as-f64 n)))]
        [_ (ctfe-value-to-literal value)])]
    [(Region _ inner)
      (ctfe-value-to-literal-for-type value (& (ast.ty-node-get inner)))]
    [_ (ctfe-value-to-literal value)]))

(define (ctfe-type-list-eq-in-env
  [env : (& env CtfeEnv)]
  [a : (& ast.AstTypeList)]
  [b : (& ast.AstTypeList)]) : bool
  (let
    [pools : ast.AstNodePoolContext (ctfe-env-pools env)]
    [seg-bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
    [len : i64 (ast.ast-type-list-len a)]
    (unless (= len (ast.ast-type-list-len b)) (return false))
    (for [index (iterator.range 0 len)]
      (unless
        (ast.ast-type-seg-ids-eq?
          seg-bases
          (ast.ast-type-list-get a index (ast.ast-type-id-fallback))
          (ast.ast-type-list-get b index (ast.ast-type-id-fallback)))
        (return false)))
    true))

(define (ctfe-type-eq-in-env
  [env : (& env CtfeEnv)]
  [a : (& ast.AstType)]
  [b : (& ast.AstType)]) : bool
  (ast.ast-type-eq-with-pools? (ctfe-env-pools env) a b))

(define (ctfe-type-eq [a : (& ast.AstType)] [b : (& ast.AstType)]) : bool
  (let
    [env : CtfeEnv (ctfe-env-empty)]
    (ctfe-type-eq-in-env env a b)))