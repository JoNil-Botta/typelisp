;; compiler_ffi_abi_return_provenance.tl - Post-return provenance of raw C ABI
;; pointer results (#7690).
;;
;; A C export may publish a raw-pointer result only when that pointer cannot
;; name storage that dies when the export returns: its stack frame, a scratch
;; or runtime allocation, or memory whose origin is unknown. This module proves
;; the origin of one lowered function root's result from the semantic evidence
;; lowering captures before optimization (`compiler_pointer_proof_input.tl`),
;; so the verdict does not depend on optimization level, inlining, symbol
;; names or declaration order.
;;
;; Origins form a closed lattice. Admitted: an unchanged, cast or offset caller
;; pointer parameter (with its ordinal), image-lifetime static storage, and
;; null when the ABI declares the result nullable (every C pointer is).
;; Everything else rejects with one deterministic witness: entry-local stack
;; storage, scratch/runtime allocation, runtime-handle-pinned storage (no
;; admitting capability exists yet), foreign or indirect call results,
;; integer-derived pointers, unchecked loads, mixed joins and unknown or
;; unclassified evidence. A form the evidence does not model (a pattern,
;; lambda, loop or resource binder) rejects only the function that contains it,
;; so it affects a root only through that root's direct-call closure. Values join through branches, bindings, assignments,
;; direct and tail calls and recursion to a bounded fixed point; exhausting the
;; bound rejects.
;;
;; Caller-derived means only that TypeLisp did not return entry-local or
;; scratch storage. The caller stays responsible for the pointee's validity,
;; bounds, lifetime and synchronization.
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.sort)
(import stdlib.vector)
(import stdlib.hashmap)
(import (vector.vector i64 core) as prov_ivec)
(import (hashmap.hashmap i64 i64) as prov_symbol_map)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_ir_types as ir)
(import compiler_pointer_proof_input as proof)
(import compiler_ffi_abi as abi)

(define ffi-prov-schema-version : i64
  1)

(define (ffi-prov-schema-tag) : String
  "typelisp-ffi-return-provenance")

;; --- origin lattice ----------------------------------------------------------
;; Ordinals are the canonical category order: witnesses with a lower ordinal
;; win, and every ordinal from `ffi-prov-stack` up rejects.
(define ffi-prov-never : i64
  0)
(define ffi-prov-scalar : i64
  1)
(define ffi-prov-null : i64
  2)
(define ffi-prov-caller : i64
  3)
(define ffi-prov-static : i64
  4)
(define ffi-prov-stack : i64
  5)
(define ffi-prov-scratch : i64
  6)
(define ffi-prov-handle : i64
  7)
(define ffi-prov-foreign : i64
  8)
(define ffi-prov-integer : i64
  9)
(define ffi-prov-load : i64
  10)
(define ffi-prov-mixed : i64
  11)
(define ffi-prov-unknown : i64
  12)

(define (ffi-prov-origin-name [origin : i64]) : String
  (cond
    [(= origin ffi-prov-never) "never"]
    [(= origin ffi-prov-scalar) "scalar"]
    [(= origin ffi-prov-null) "null"]
    [(= origin ffi-prov-caller) "caller"]
    [(= origin ffi-prov-static) "static"]
    [(= origin ffi-prov-stack) "stack"]
    [(= origin ffi-prov-scratch) "scratch"]
    [(= origin ffi-prov-handle) "handle-pinned"]
    [(= origin ffi-prov-foreign) "foreign"]
    [(= origin ffi-prov-integer) "integer-derived"]
    [(= origin ffi-prov-load) "unchecked-load"]
    [(= origin ffi-prov-mixed) "mixed"]
    [(= origin ffi-prov-unknown) "unknown"]
    [else ""]))

(define (ffi-prov-origin-text [origin : i64]) : String
  (cond
    [(= origin ffi-prov-stack) "the address of entry-local stack storage"]
    [(= origin ffi-prov-scratch)
      "scratch or runtime-allocated storage with no persistent owner"]
    [(= origin ffi-prov-handle) "runtime-handle-pinned storage"]
    [(= origin ffi-prov-foreign) "a foreign, indirect or host-provided pointer"]
    [(= origin ffi-prov-integer) "a pointer made from an integer"]
    [(= origin ffi-prov-load) "a pointer loaded from memory or an aggregate"]
    [(= origin ffi-prov-mixed) "alternatives with different origins"]
    [(= origin ffi-prov-null) "null, but the ABI result is not nullable"]
    [else "an unknown origin"]))

(define (ffi-prov-reject? [origin : i64]) : bool
  (>= origin ffi-prov-stack))

;; One abstract value. `param` is the caller ordinal of a caller origin and
;; -1 otherwise; `nullable` records a joined null alternative of a caller or
;; static origin; `witness` is the semantic use that introduced a rejection.
(defstruct FfiProvValue
  (origin i64)
  (param i64)
  (nullable bool)
  (witness i64))

(import (vector.vector FfiProvValue core) as prov_value_vec)

(define (ffi-prov-value [origin : i64]) : FfiProvValue
  (FfiProvValue origin -1 false -1))

(define (ffi-prov-reject [origin : i64] [witness : i64]) : FfiProvValue
  (FfiProvValue origin -1 false witness))

(define (ffi-prov-value-eq? [a : FfiProvValue] [b : FfiProvValue]) : bool
  (and
    (= a.origin b.origin)
    (= a.param b.param)
    (= a.nullable b.nullable)
    (= a.witness b.witness)))

;; --- evidence ------------------------------------------------------------------
;; Each semantic use is flattened to one rule. The match is total over
;; `PointerProofOperation`: a new operation cannot compile without a rule.
(define ffi-prov-rule-param : i64
  0)
(define ffi-prov-rule-binding : i64
  1)
(define ffi-prov-rule-read : i64
  2)
(define ffi-prov-rule-assign : i64
  3)
(define ffi-prov-rule-call : i64
  4)
(define ffi-prov-rule-indirect : i64
  5)
(define ffi-prov-rule-return : i64
  6)
(define ffi-prov-rule-join : i64
  7)
(define ffi-prov-rule-sequence : i64
  8)
(define ffi-prov-rule-scalar-result : i64
  9)
(define ffi-prov-rule-preserve : i64
  10)
(define ffi-prov-rule-int-to-ptr : i64
  11)
(define ffi-prov-rule-null : i64
  12)
(define ffi-prov-rule-address-of : i64
  13)
(define ffi-prov-rule-load : i64
  14)
(define ffi-prov-rule-string-data : i64
  15)
(define ffi-prov-rule-array-data : i64
  16)
(define ffi-prov-rule-host : i64
  17)
(define ffi-prov-rule-global : i64
  18)
(define ffi-prov-rule-static : i64
  19)
(define ffi-prov-rule-scalar : i64
  20)
(define ffi-prov-rule-unknown : i64
  21)

;; A form the evidence does not model (pattern, lambda or loop binders, or an
;; assignment whose target binding is unresolved): reads inside it may resolve
;; wrongly, so it rejects its whole function.
(define ffi-prov-rule-unmodelled : i64
  22)

(define (ffi-prov-rule [operation : (& proof.PointerProofOperation)]) : i64
  (match operation
    [(Parameter _) ffi-prov-rule-param]
    [(Binding) ffi-prov-rule-binding]
    [(Read _) ffi-prov-rule-read]
    [(Assignment _) ffi-prov-rule-assign]
    [(DirectCall _) ffi-prov-rule-call]
    [(IndirectCall) ffi-prov-rule-indirect]
    [(Return) ffi-prov-rule-return]
    [(Join) ffi-prov-rule-join]
    [(Sequence) ffi-prov-rule-sequence]
    [(Loop) ffi-prov-rule-scalar-result]
    [(Identity) ffi-prov-rule-preserve]
    [(PointerCast) ffi-prov-rule-preserve]
    [(Offset) ffi-prov-rule-preserve]
    [(PointerToInteger) ffi-prov-rule-scalar-result]
    [(IntegerToPointer) ffi-prov-rule-int-to-ptr]
    [(Null) ffi-prov-rule-null]
    [(IntegerCast) ffi-prov-rule-scalar]
    [(AddressOf) ffi-prov-rule-address-of]
    [(MemoryRead) ffi-prov-rule-load]
    [(StringData) ffi-prov-rule-string-data]
    [(ArrayData) ffi-prov-rule-array-data]
    [(ProgramArgv) ffi-prov-rule-host]
    [(ProgramEnvp) ffi-prov-rule-host]
    [(TupleProjection _) ffi-prov-rule-load]
    [(StructProjection _) ffi-prov-rule-load]
    [(ArrayProjection) ffi-prov-rule-load]
    [(BoxProjection) ffi-prov-rule-load]
    [(Global _) ffi-prov-rule-global]
    [(StaticStorage) ffi-prov-rule-static]
    [(Scalar) ffi-prov-rule-scalar]
    [(Unsupported) ffi-prov-rule-unmodelled]))

(define (ffi-prov-rule-arg [operation : (& proof.PointerProofOperation)]) : i64
  (match operation
    [(Parameter ordinal) ordinal]
    [(Read binding) binding]
    [(Assignment binding) binding]
    [(DirectCall symbol) (ir.compiler-ir-symbol-id-value symbol)]
    [_ -1]))

(define (ffi-prov-operation-text [operation : (& proof.PointerProofOperation)]) : String
  (match operation
    [(DirectCall symbol)
      (str_cat.str-cat "call to `" (ir.compiler-ir-symbol-id-text symbol) "`")]
    [(IndirectCall) "indirect call"]
    [(Join) "branch join"]
    [(Binding) "binding join"]
    [(Parameter _) "reassigned parameter"]
    [(IntegerToPointer) "`int->ptr`"]
    [(AddressOf) "`ptr-addr-of`"]
    [(MemoryRead) "`ptr-read`"]
    [(StringData) "`string-data`"]
    [(ArrayData) "`array-data`"]
    [(or (ProgramArgv) (ProgramEnvp)) "program argument/environment pointer"]
    [(Global _) "global read"]
    [(Assignment _) "assignment to an unresolved binding"]
    [(Unsupported)
      "a form the pointer evidence does not model (match, lambda, loop or resource binder)"]
    [(or (TupleProjection _) (StructProjection _) (ArrayProjection)
         (BoxProjection))
      "aggregate projection"]
    [_ "expression"]))

;; The flattened evidence and the fixed point over it. Per use: its rule and
;; rule argument, whether its source type is a raw pointer, its function index,
;; and its operand range in `operands`.
(defstruct FfiProvState
  (input proof.PointerProofInput)
  (rules prov_ivec.Vec)
  (args prov_ivec.Vec)
  (pointers prov_ivec.Vec)
  (owners prov_ivec.Vec)
  (operand-starts prov_ivec.Vec)
  (operand-counts prov_ivec.Vec)
  (operands prov_ivec.Vec)
  (assign-heads prov_ivec.Vec)
  (assign-nexts prov_ivec.Vec)
  (function-symbols prov_ivec.Vec)
  (function-results prov_ivec.Vec)
  (function-indices prov_symbol_map.Map)
  (values prov_value_vec.Vec)
  (summaries prov_value_vec.Vec)
  (converged bool)
  (failure String))

(define ffi-prov-round-budget : i64
  256)

(define (ffi-prov-get [v : (& prov_ivec.Vec)] [index : i64]) : i64
  (prov_ivec.get v index -1))

(define (ffi-prov-value-at [v : (& prov_value_vec.Vec)] [index : i64]) : FfiProvValue
  (prov_value_vec.get v index (ffi-prov-value ffi-prov-unknown)))

(define (ffi-prov-state-empty
  [input : proof.PointerProofInput]
  [failure : String]) : FfiProvState
  (FfiProvState
    input
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_ivec.new)
    (prov_symbol_map.with-capacity 8)
    (prov_value_vec.new)
    (prov_value_vec.new)
    false
    failure))

;; Flatten INPUT. Any foreign reference, out-of-range binding or missing
;; function makes the affected use unknown rather than failing open.
(define (ffi-prov-flatten [input : proof.PointerProofInput]) : FfiProvState
  (let
    [count : i64 (proof.pointer-proof-input-use-count input)]
    [state : FfiProvState (ffi-prov-state-empty input "")]
    [f : i64 0]
    [more : bool true]
    (when
      (< count 0)
      (return (ffi-prov-state-empty input "pointer proof: missing input")))
    (while more
      (match (proof.pointer-proof-input-function input f)
        [(Ok function)
          (prov_symbol_map.insert-ref!
            (&mut state.function-indices)
            (ir.compiler-ir-symbol-id-value function.symbol)
            f)
          (prov_ivec.push-ref!
            (&mut state.function-symbols)
            (ir.compiler-ir-symbol-id-value function.symbol))
          (prov_ivec.push-ref!
            (&mut state.function-results)
            (if (= function.result.owner input.control)
              function.result.index
              -1))
          (+= f 1)]
        [(Err _) (set! more false)]))
    (for [u (iterator.range 0 count)]
      (prov_ivec.push-ref! (&mut state.assign-heads) -1)
      (prov_ivec.push-ref! (&mut state.assign-nexts) -1)
      (prov_value_vec.push-ref!
        (&mut state.values)
        (ffi-prov-value ffi-prov-never)))
    (for [u (iterator.range 0 count)]
      (match (proof.pointer-proof-input-use
        input
        (proof.PointerProofRef input.control u))
        [(Ok use)
          (let
            [rule : i64 (ffi-prov-rule (& use.operation))]
            [arg : i64 (ffi-prov-rule-arg (& use.operation))]
            [pointer : i64
              (match use.source-type
                [(or (Pointer) (MutablePointer)) 1]
                [(Missing) -1]
                [_ 0])]
            (prov_ivec.push-ref!
              (&mut state.rules)
              (if (or
                (< pointer 0)
                (and
                  (= rule ffi-prov-rule-assign)
                  (or (< arg 0) (>= arg count))))
                ffi-prov-rule-unmodelled
                rule))
            (prov_ivec.push-ref! (&mut state.args) arg)
            (prov_ivec.push-ref! (&mut state.pointers) pointer)
            (prov_ivec.push-ref!
              (&mut state.owners)
              (prov_symbol_map.get-value-or
                (& state.function-indices)
                (ir.compiler-ir-symbol-id-value use.function)
                -1))
            (prov_ivec.push-ref!
              (&mut state.operand-starts)
              (prov_ivec.len (& state.operands)))
            (prov_ivec.push-ref! (&mut state.operand-counts) use.operands.len)
            (for [k (iterator.range 0 use.operands.len)]
              (let
                [reference : proof.PointerProofRef
                  (array-ref use.operands.slots k)]
                (prov_ivec.push-ref!
                  (&mut state.operands)
                  (if (and
                    (= reference.owner input.control)
                    (>= reference.index 0)
                    (< reference.index count))
                    reference.index
                    -1))))
            (when
              (and (= rule ffi-prov-rule-assign) (>= arg 0) (< arg count))
              (prov_ivec.set-ref!
                (&mut state.assign-nexts)
                u
                (ffi-prov-get (& state.assign-heads) arg))
              (prov_ivec.set-ref! (&mut state.assign-heads) arg u)))]
        [(Err message) (return (ffi-prov-state-empty input message))]))
    (for [index (iterator.range 0 (prov_ivec.len (& state.function-symbols)))]
      (prov_value_vec.push-ref!
        (&mut state.summaries)
        (ffi-prov-value ffi-prov-never)))
    state))

;; --- joins -------------------------------------------------------------------
;; Rejections order by origin ordinal, then the witness's function identity,
;; then its capture position inside that function (source order).
(define (ffi-prov-function-text [state : (& FfiProvState)] [use : i64]) : String
  (let
    [owner : i64 (ffi-prov-get (& state.owners) use)]
    (if (< owner 0)
      ""
      (ir.compiler-ir-symbol-text
        (ffi-prov-get (& state.function-symbols) owner)))))

(define (ffi-prov-before?
  [state : (& FfiProvState)]
  [a : FfiProvValue]
  [b : FfiProvValue]) : bool
  (cond
    [(!= a.origin b.origin) (< a.origin b.origin)]
    [(= a.witness b.witness) false]
    [(< a.witness 0) true]
    [(< b.witness 0) false]
    [else
      (let
        [left : String (ffi-prov-function-text state a.witness)]
        [right : String (ffi-prov-function-text state b.witness)]
        (cond
          [(sort.string-less-borrowed? (& left) (& right)) true]
          [(sort.string-less-borrowed? (& right) (& left)) false]
          [else (< a.witness b.witness)]))]))

(define (ffi-prov-pointer-safe? [origin : i64]) : bool
  (or (= origin ffi-prov-caller) (= origin ffi-prov-static)))

(define (ffi-prov-join
  [state : (& FfiProvState)]
  [a : FfiProvValue]
  [b : FfiProvValue]
  [at : i64]) : FfiProvValue
  (cond
    [(= a.origin ffi-prov-never) b]
    [(= b.origin ffi-prov-never) a]
    [(and (ffi-prov-reject? a.origin) (ffi-prov-reject? b.origin))
      (if (ffi-prov-before? state b a)
        b
        a)]
    [(ffi-prov-reject? a.origin) a]
    [(ffi-prov-reject? b.origin) b]
    [(and (= a.origin ffi-prov-null) (= b.origin ffi-prov-null)) a]
    [(and (= a.origin ffi-prov-null) (ffi-prov-pointer-safe? b.origin))
      (FfiProvValue b.origin b.param true -1)]
    [(and (= b.origin ffi-prov-null) (ffi-prov-pointer-safe? a.origin))
      (FfiProvValue a.origin a.param true -1)]
    [(and (= a.origin b.origin) (= a.param b.param))
      (FfiProvValue a.origin a.param (or a.nullable b.nullable) -1)]
    [else (ffi-prov-reject ffi-prov-mixed at)]))

;; --- transfer ----------------------------------------------------------------
(define (ffi-prov-operand [state : (& FfiProvState)] [use : i64] [k : i64]) : i64
  (if (< k (ffi-prov-get (& state.operand-counts) use))
    (ffi-prov-get
      (& state.operands)
      (+ (ffi-prov-get (& state.operand-starts) use) k))
    -1))

(define (ffi-prov-operand-value
  [state : (& FfiProvState)]
  [use : i64]
  [k : i64]) : FfiProvValue
  (let
    [operand : i64 (ffi-prov-operand state use k)]
    (if (< operand 0)
      (ffi-prov-reject ffi-prov-unknown use)
      (ffi-prov-value-at (& state.values) operand))))

(define (ffi-prov-call [state : (& FfiProvState)] [use : i64] [pointer : bool]) : FfiProvValue
  (let
    [callee : i64
      (prov_symbol_map.get-value-or
        (& state.function-indices)
        (ffi-prov-get (& state.args) use)
        -1)]
    (if (< callee 0)
      (if pointer
        (ffi-prov-reject ffi-prov-foreign use)
        (ffi-prov-value ffi-prov-scalar))
      (let
        [summary : FfiProvValue (ffi-prov-value-at (& state.summaries) callee)]
        (cond
          [(ffi-prov-reject? summary.origin)
            (ffi-prov-reject summary.origin use)]
          [(= summary.origin ffi-prov-caller)
            (if (< summary.param (ffi-prov-get (& state.operand-counts) use))
              (let
                [argument : FfiProvValue
                  (ffi-prov-operand-value state use summary.param)]
                (if summary.nullable
                  (ffi-prov-join
                    state
                    argument
                    (ffi-prov-value ffi-prov-null)
                    use)
                  argument))
              (ffi-prov-reject ffi-prov-unknown use))]
          [else summary])))))

;; A binding or parameter USE holds its initial VALUE joined with every value
;; assigned to it.
(define (ffi-prov-join-assignments
  [state : (& FfiProvState)]
  [use : i64]
  [value : FfiProvValue]) : FfiProvValue
  (let
    [assign : i64 (ffi-prov-get (& state.assign-heads) use)]
    (while (>= assign 0)
      (set!
        value
        (ffi-prov-join state value (ffi-prov-operand-value state assign 0) use))
      (set! assign (ffi-prov-get (& state.assign-nexts) assign)))
    value))

(define (ffi-prov-transfer [state : (& FfiProvState)] [use : i64]) : FfiProvValue
  (let
    [rule : i64 (ffi-prov-get (& state.rules) use)]
    [arg : i64 (ffi-prov-get (& state.args) use)]
    [pointer : bool (= (ffi-prov-get (& state.pointers) use) 1)]
    [count : i64 (ffi-prov-get (& state.operand-counts) use)]
    (cond
      [(= rule ffi-prov-rule-param)
        (ffi-prov-join-assignments
          state
          use
          (if pointer
            (FfiProvValue ffi-prov-caller arg false -1)
            (ffi-prov-value ffi-prov-scalar)))]
      [(= rule ffi-prov-rule-binding)
        (ffi-prov-join-assignments
          state
          use
          (ffi-prov-operand-value state use 0))]
      [(= rule ffi-prov-rule-read)
        (let
          [target : i64 (ffi-prov-get (& state.rules) arg)]
          (if (and
            (>= arg 0)
            (< arg use)
            (or (= target ffi-prov-rule-binding) (= target ffi-prov-rule-param)))
            (ffi-prov-value-at (& state.values) arg)
            (ffi-prov-reject ffi-prov-unknown use)))]
      [(= rule ffi-prov-rule-call) (ffi-prov-call state use pointer)]
      [(= rule ffi-prov-rule-indirect)
        (if pointer
          (ffi-prov-reject ffi-prov-foreign use)
          (ffi-prov-value ffi-prov-scalar))]
      [(= rule ffi-prov-rule-return) (ffi-prov-value ffi-prov-never)]
      [(= rule ffi-prov-rule-join)
        (let
          [value : FfiProvValue (ffi-prov-value ffi-prov-never)]
          (for [k (iterator.range 1 count)]
            (set!
              value
              (ffi-prov-join
                state
                value
                (ffi-prov-operand-value state use k)
                use)))
          value)]
      [(= rule ffi-prov-rule-sequence)
        (if (> count 0)
          (ffi-prov-operand-value state use (- count 1))
          (ffi-prov-value ffi-prov-scalar))]
      [(or (= rule ffi-prov-rule-assign) (= rule ffi-prov-rule-scalar-result))
        (ffi-prov-value ffi-prov-scalar)]
      [(= rule ffi-prov-rule-preserve)
        (let
          [value : FfiProvValue (ffi-prov-operand-value state use 0)]
          (if (and pointer (= value.origin ffi-prov-scalar))
            (ffi-prov-reject ffi-prov-unknown use)
            value))]
      [(= rule ffi-prov-rule-int-to-ptr) (ffi-prov-reject ffi-prov-integer use)]
      [(= rule ffi-prov-rule-null) (ffi-prov-value ffi-prov-null)]
      [(= rule ffi-prov-rule-address-of)
        (if (=
          (ffi-prov-get (& state.rules) (ffi-prov-operand state use 0))
          ffi-prov-rule-global)
          (ffi-prov-value ffi-prov-static)
          (ffi-prov-reject ffi-prov-stack use))]
      [(or (= rule ffi-prov-rule-load) (= rule ffi-prov-rule-global))
        (if pointer
          (ffi-prov-reject ffi-prov-load use)
          (ffi-prov-value ffi-prov-scalar))]
      [(= rule ffi-prov-rule-string-data)
        (if (= (ffi-prov-operand-value state use 0).origin ffi-prov-static)
          (ffi-prov-value ffi-prov-static)
          (ffi-prov-reject ffi-prov-scratch use))]
      [(= rule ffi-prov-rule-array-data)
        (if (= (ffi-prov-operand-value state use 0).origin ffi-prov-static)
          (ffi-prov-value ffi-prov-static)
          (ffi-prov-reject ffi-prov-stack use))]
      [(= rule ffi-prov-rule-host) (ffi-prov-reject ffi-prov-foreign use)]
      [(= rule ffi-prov-rule-static) (ffi-prov-value ffi-prov-static)]
      [(= rule ffi-prov-rule-scalar)
        (if pointer
          (ffi-prov-reject ffi-prov-unknown use)
          (ffi-prov-value ffi-prov-scalar))]
      [else (ffi-prov-reject ffi-prov-unknown use)])))

;; A function's summary joins its body result with every `return` operand,
;; and rejects when the function contains an unmodelled form.
(define (ffi-prov-summarize [state : (& FfiProvState)]) : prov_value_vec.Vec
  (let
    [out : prov_value_vec.Vec (prov_value_vec.new)]
    (for [f (iterator.range 0 (prov_ivec.len (& state.function-symbols)))]
      (let
        [result : i64 (ffi-prov-get (& state.function-results) f)]
        (prov_value_vec.push-ref!
          (&mut out)
          (if (< result 0)
            (ffi-prov-reject ffi-prov-unknown -1)
            (ffi-prov-value-at (& state.values) result)))))
    (for [u (iterator.range 0 (prov_ivec.len (& state.rules)))]
      (let
        [owner : i64 (ffi-prov-get (& state.owners) u)]
        [rule : i64 (ffi-prov-get (& state.rules) u)]
        (when
          (and
            (or (= rule ffi-prov-rule-return) (= rule ffi-prov-rule-unmodelled))
            (>= owner 0))
          (prov_value_vec.set-ref!
            (&mut out)
            owner
            (ffi-prov-join
              state
              (ffi-prov-value-at (& out) owner)
              (if (= rule ffi-prov-rule-return)
                (ffi-prov-operand-value state u 0)
                (ffi-prov-reject ffi-prov-unknown u))
              u)))))
    out))

;; Solve every captured function to a fixed point within the round budget.
(define (ffi-prov-solve [input : proof.PointerProofInput]) : FfiProvState
  (let
    [state : FfiProvState (ffi-prov-flatten input)]
    [round : i64 0]
    [changed : bool true]
    (while (and changed (< round ffi-prov-round-budget))
      (set! changed false)
      (for [u (iterator.range 0 (prov_ivec.len (& state.rules)))]
        (let
          [next : FfiProvValue (ffi-prov-transfer (& state) u)]
          (unless
            (ffi-prov-value-eq? next (ffi-prov-value-at (& state.values) u))
            (prov_value_vec.set-ref! (&mut state.values) u next)
            (set! changed true))))
      (let
        [summaries : prov_value_vec.Vec (ffi-prov-summarize (& state))]
        (for [f (iterator.range 0 (prov_value_vec.len (& summaries)))]
          (unless
            (ffi-prov-value-eq?
              (ffi-prov-value-at (& summaries) f)
              (ffi-prov-value-at (& state.summaries) f))
            (set! changed true)))
        (set! state.summaries summaries))
      (+= round 1))
    (set! state.converged (not changed))
    state))

;; --- verdicts ------------------------------------------------------------------
;; The canonical summary: semantic origin, caller ordinal and nullability of
;; one root's result, named by its stable function identity.
(defstruct FfiAbiReturnProvenance
  (root String)
  (origin i64)
  (param i64)
  (nullable bool))

(defenum FfiAbiReturnProvenanceVerdict
  (Permit FfiAbiReturnProvenance)
  (Reject FfiAbiReturnProvenance String))

;; The captured use USE of STATE's input, by an owned copy of its handle.
(define (ffi-prov-use [state : (& FfiProvState)] [use : i64]) : proof.ResultPointerProofUse
  (let
    [control : u64 state.input.control]
    (proof.pointer-proof-input-use
      (proof.PointerProofInput control)
      (proof.PointerProofRef control use))))

(define (ffi-prov-use-location [state : (& FfiProvState)] [use : i64]) : String
  (match (ffi-prov-use state use)
    [(Ok found)
      (match found.span
        [(Some span)
          (str_cat.str-cat
            found.path
            ":"
            (string.int->string (ast.ast-source-span-start-line span))
            ":"
            (string.int->string (ast.ast-source-span-start-col span)))]
        [(No) found.path])]
    [(Err _) ""]))

(define (ffi-prov-use-operation [state : (& FfiProvState)] [use : i64]) : String
  (match (ffi-prov-use state use)
    [(Ok found) (ffi-prov-operation-text (& found.operation))]
    [(Err _) "expression"]))

;; Whether VALUES holds VALUE.
(define (ffi-prov-contains? [values : (& prov_ivec.Vec)] [value : i64]) : bool
  (any? [i (iterator.range 0 (prov_ivec.len values))]
    (= (ffi-prov-get values i) value)))

;; The witness: the leaf operation and source of the first rejection, reached
;; through direct calls from the root. Recursive chains stop at the first
;; repeated function, and the chain is bounded.
(define (ffi-prov-witness-text
  [state : (& FfiProvState)]
  [root : String]
  [value : FfiProvValue]) : String
  (let
    [chain : String (string.copy (& root))]
    [seen : prov_ivec.Vec (prov_ivec.new)]
    [use : i64 value.witness]
    [steps : i64 0]
    (while (and (>= use 0) (< steps 32))
      (let
        [callee : i64
          (if (= (ffi-prov-get (& state.rules) use) ffi-prov-rule-call)
            (prov_symbol_map.get-value-or
              (& state.function-indices)
              (ffi-prov-get (& state.args) use)
              -1)
            -1)]
        (if (< callee 0)
          (return
            (str_cat.str-cat
              (ffi-prov-use-operation state use)
              " at "
              (ffi-prov-use-location state use)
              " (call chain: "
              chain
              ")"))
          (let
            [summary : FfiProvValue
              (ffi-prov-value-at (& state.summaries) callee)]
            [name : String
              (ir.compiler-ir-symbol-text
                (ffi-prov-get (& state.function-symbols) callee))]
            (when
              (ffi-prov-contains? (& seen) callee)
              (return
                (str_cat.str-cat
                  "recursive call at "
                  (ffi-prov-use-location state use)
                  " (call chain: "
                  chain
                  " -> "
                  name
                  " ...)")))
            (prov_ivec.push-ref! (&mut seen) callee)
            (set! chain (str_cat.str-cat chain " -> " name))
            (set! use summary.witness))))
      (+= steps 1))
    (str_cat.str-cat "no source witness (call chain: " chain ")")))

(define (ffi-prov-verdict
  [state : (& FfiProvState)]
  [root : ir.CompilerIrSymbolId]
  [nullable-abi : bool]) : FfiAbiReturnProvenanceVerdict
  (let
    [name : String
      (if (< (ir.compiler-ir-symbol-id-value root) 0)
        ""
        (ir.compiler-ir-symbol-id-text root))]
    [index : i64
      (prov_symbol_map.get-value-or
        (& state.function-indices)
        (ir.compiler-ir-symbol-id-value root)
        -1)]
    [value : FfiProvValue
      (cond
        [(> (string.string-length (& state.failure)) 0)
          (ffi-prov-value ffi-prov-unknown)]
        [(not state.converged) (ffi-prov-value ffi-prov-unknown)]
        [(< index 0) (ffi-prov-value ffi-prov-unknown)]
        [else (ffi-prov-value-at (& state.summaries) index)])]
    [summary : FfiAbiReturnProvenance
      (FfiAbiReturnProvenance
        (string.copy (& name))
        value.origin
        value.param
        value.nullable)]
    (cond
      [(and
          (ffi-prov-pointer-safe? value.origin)
          (or nullable-abi (not value.nullable)))
        (Permit summary)]
      [(and (= value.origin ffi-prov-null) nullable-abi) (Permit summary)]
      [else
        (Reject
          summary
          (str_cat.str-cat
            "result may be "
            (ffi-prov-origin-text value.origin)
            (cond
              [(> (string.string-length (& state.failure)) 0)
                (str_cat.str-cat " (no semantic evidence: " state.failure ")")]
              [(not state.converged) " (analysis budget exhausted)"]
              [(< index 0) " (no semantic evidence for the function)"]
              [(< value.witness 0) ""]
              [else
                (str_cat.str-cat
                  "; witness: "
                  (ffi-prov-witness-text state name value))])))])))

;; --- codec ---------------------------------------------------------------------
;; Canonical text: the schema line, then `root`, `origin`, `param` and
;; `nullable` lines in that order, each newline-terminated, nothing after.
(define (ffi-abi-return-provenance-encode
  [summary : (& FfiAbiReturnProvenance)]) : String
  (str_cat.str-cat
    (ffi-prov-schema-tag)
    " "
    (string.int->string ffi-prov-schema-version)
    "\nroot "
    (string.copy (& summary.root))
    "\norigin "
    (ffi-prov-origin-name summary.origin)
    "\nparam "
    (string.int->string summary.param)
    "\nnullable "
    (if summary.nullable
      "1"
      "0")
    "\n"))

(defenum ResultFfiAbiReturnProvenance
  (Ok FfiAbiReturnProvenance)
  (Err String))

;; The value of the line at START that begins with KEY and a space, or "\n"
;; (never a valid value) when it is absent. NEXT receives the following line.
(define (ffi-prov-line
  [text : (& str)]
  [start : i64]
  [key : (& str)]
  [next : (&mut i64)]) : String
  (let
    [key-len : i64 (string.string-length key)]
    [end : i64 (string.index-of-byte text start 10)]
    (if (or
      (< end 0)
      (< (- end start) (+ key-len 1))
      (not (string.eq (& (string.substring text start key-len)) key))
      (!= (string.char-at text (+ start key-len)) ' '))
      "\n"
      (begin
        (set! (deref next) (+ end 1))
        (string.substring text (+ start key-len 1) (- end (+ start key-len 1)))))))

(define (ffi-prov-parse-int [text : (& str)]) : i64
  (if (or
    (= (string.string-length text) 0)
    (and (> (string.string-length text) 1) (= (string.char-at text 0) '0'))
    (string.eq text "-0"))
    -2
    (match (string.parse-i64 text)
      [(OkParseI64 value) value]
      [(ErrParseI64 _) -2])))

(define (ffi-prov-origin-from-name [name : (& str)]) : i64
  (let
    [origin : i64 0]
    (while (<= origin ffi-prov-unknown)
      (when (string.eq (& (ffi-prov-origin-name origin)) name) (return origin))
      (+= origin 1))
    -1))

(define (ffi-abi-return-provenance-decode [text : (& str)]) : ResultFfiAbiReturnProvenance
  (let
    [at : i64 0]
    [schema : String (ffi-prov-line text 0 (& (ffi-prov-schema-tag)) (&mut at))]
    [root : String (ffi-prov-line text at "root" (&mut at))]
    [origin-name : String (ffi-prov-line text at "origin" (&mut at))]
    [param-text : String (ffi-prov-line text at "param" (&mut at))]
    [nullable-text : String (ffi-prov-line text at "nullable" (&mut at))]
    [origin : i64 (ffi-prov-origin-from-name (& origin-name))]
    [param : i64 (ffi-prov-parse-int (& param-text))]
    (cond
      [(not
          (string.eq
            (& schema)
            (& (string.int->string ffi-prov-schema-version))))
        (Err "return provenance: unknown or missing schema")]
      [(or
          (= (string.string-length (& root)) 0)
          (>= (string.index-of-byte (& root) 0 32) 0)
          (>= (string.index-of-byte (& root) 0 10) 0))
        (Err "return provenance: missing or malformed root")]
      [(< origin 0) (Err "return provenance: unknown origin category")]
      [(or
          (< param -1)
          (and (= origin ffi-prov-caller) (< param 0))
          (and (!= origin ffi-prov-caller) (!= param -1)))
        (Err "return provenance: invalid parameter ordinal")]
      [(not
          (or
            (string.eq (& nullable-text) "0")
            (string.eq (& nullable-text) "1")))
        (Err "return provenance: malformed nullability")]
      [(and
          (string.eq (& nullable-text) "1")
          (not (ffi-prov-pointer-safe? origin)))
        (Err "return provenance: contradictory nullable join")]
      [(!= at (string.string-length text))
        (Err "return provenance: truncated, duplicated or trailing data")]
      [else
        (Ok
          (FfiAbiReturnProvenance
            root
            origin
            param
            (string.eq (& nullable-text) "1")))])))

;; --- C export tables ----------------------------------------------------------
(define (ffi-abi-table-has-pointer-result? [table : (& abi.FfiAbiTable)]) : bool
  (let
    [found : bool false]
    (for [e (iterator.range 0 table.exports.len)]
      (match (& (array-ref table.exports.slots e).ret)
        [(Ptr _ _) (set! found true)]
        [_ unit]))
    found))

;; The lowered function that implements the C export NAME: the defined C
;; extern whose ABI symbol is NAME. Missing or ambiguous yields -1.
(define (ffi-prov-export-function
  [program : (& ir.CompilerIrProgram)]
  [name : (& str)]) : i64
  (match program
    [(Program _ _ externs _)
      (let
        [found : i64 -1]
        [matches : i64 0]
        (for [i (iterator.range 0 (ir.compiler-ir-extern-seq-count externs))]
          (match (ir.compiler-ir-extern-seq-borrow externs i)
            [(Extern function _ _ _ _ symbol _ defined _ _ _ _)
              (when
                (and
                  defined
                  (string.eq (& (ir.compiler-ir-symbol-text symbol)) name))
                (set! found function)
                (+= matches 1))]))
        (if (= matches 1)
          found
          -1))]))

;; One declaration-spanned diagnostic per raw-pointer result of TABLE that
;; STATE does not permit. FUNCTIONS holds each export's lowered function, or
;; -1. A C pointer result is nullable.
(define (ffi-prov-table-diagnostics
  [table : (& table abi.FfiAbiTable)]
  [state : (& FfiProvState)]
  [functions : (& prov_ivec.Vec)]) : cdiag.CompilerDiagnosticList
  (let
    [diags : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-empty)]
    (for [e (iterator.range 0 table.exports.len)]
      (let
        [export : (& table abi.FfiAbiExport)
          (& (array-ref table.exports.slots e))]
        [function : i64 (ffi-prov-get functions e)]
        (match (& export.ret)
          [(Ptr _ _)
            (let
              [problem : String
                (if (and
                  (< function 0)
                  (= (string.string-length (& state.failure)) 0))
                  "no lowered function implements the export"
                  (match (ffi-prov-verdict
                    state
                    (ir.compiler-ir-symbol-typed-id function)
                    true)
                    [(Permit _) ""]
                    [(Reject _ message) message]))]
              (when
                (> (string.string-length (& problem)) 0)
                (cdiag.compiler-diagnostic-list-push!
                  (&mut diags)
                  (abi.ffi-abi-diagnostic
                    (& export.path)
                    (& export.span)
                    (str_cat.str-cat
                      "C export `"
                      export.name
                      "`: raw-pointer result is not post-return safe: "
                      problem)))))]
          [_ unit])))
    diags))

;; Check every raw-pointer result of TABLE against INPUT, the evidence of
;; PROGRAM's unoptimized lowering.
(define (ffi-abi-table-check-return-provenance
  [table : (& table abi.FfiAbiTable)]
  [program : (& ir.CompilerIrProgram)]
  [input : proof.PointerProofInput]) : cdiag.CompilerDiagnosticList
  (let
    [functions : prov_ivec.Vec (prov_ivec.new)]
    [state : FfiProvState (ffi-prov-solve input)]
    (for [e (iterator.range 0 table.exports.len)]
      (prov_ivec.push-ref!
        (&mut functions)
        (ffi-prov-export-function
          program
          (& (array-ref table.exports.slots e).name))))
    (ffi-prov-table-diagnostics table (& state) (& functions))))

;; Reject every raw-pointer result of TABLE because its evidence could not be
;; captured: MESSAGE says why.
(define (ffi-abi-table-unproven-return-provenance
  [table : (& table abi.FfiAbiTable)]
  [message : String]) : cdiag.CompilerDiagnosticList
  (let
    [state : FfiProvState
      (ffi-prov-state-empty (proof.PointerProofInput (cast 0 : u64)) message)]
    (ffi-prov-table-diagnostics table (& state) (& (prov_ivec.new)))))