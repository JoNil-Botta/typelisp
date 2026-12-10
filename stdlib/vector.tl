;# Generated concrete vector family (collections v1).
;#
;# A growable, owned sequence with private dynamic backing storage plus a
;# live-element count (`len`). Capacity is the backing buffer length; `push!`
;# doubles that buffer when it is full, copying the live prefix into the larger
;# buffer. Each generated module has a stable namespace keyed by its element
;# type.
;#
;# Public mutators take a caller place: `set!`, `push!`, `pop!`, and `reverse!`
;# expand to explicit `&mut` calls to their `*-ref!` helpers. This keeps
;# ordinary mutable-reference calls explicit while making the common
;# caller-owned-place form concise. `push!` grows the backing array when needed.
;# Code that already owns a mutable reference calls the helper directly, for
;# example `(ivec.push-ref! (&mut v) 10)` or `(ivec.push-ref! borrowed 10)`.
;# Reads are bounds-checked and return a caller-supplied fallback rather than
;# panicking, so the module typechecks on every stage0 regardless of the
;# never-type.
;#
;# `(vector T)` emits the full API. Append-oriented users can import
;# `(vector T core)` to emit only `Vec`, construction, length/capacity,
;# native Slice views, bounds-checked `get`/`set!`, `push!`, and their
;# storage/growth
;# helpers. Core mode does not construct iterator, clone/pop, map/fold,
;# reverse, or contains declarations, so non-cloneable aggregate elements
;# remain usable.
;# Full mode instantiates the `(eq.eq T)` adapter for the borrowed
;# `(contains? (& v) (& x))` and for `eq-vec`, the canonical owner equality hook
;# of the generated `Vec`, so a nominal element type needs its owner's
;# `eq-<kebab-name>` hook (from `(eq.gen T)` or written by hand). Element types
;# without equality can still use core mode when containment and the other full
;# helpers are not required.
;#
;# Generated family metadata is type-agnostic. Struct and enum element
;# instantiations use the same private dynamic storage and
;# `array-ref`/array-element place-write
;# move pattern as scalar and `String` families: `push!`/`set!` move the element
;# into a live slot, `pop!` moves the last live element out with the shrunk
;# vector, and growth helpers move the live prefix into fresh storage. The same
;# source API works whether aggregate elements occupy handle slots or are stored
;# inline in the backing buffer.
;#
;# Shared traversal uses the generated `iterator` / `next` pair. Its
;# `IterNext.Item` payload is a borrow of the original vector element, so
;# move-only aggregate elements are read or drawn without a copy or move. The
;# iterator and every yielded item retain a shared source borrow until their
;# final use; mutation, growth, moving, or mutable borrowing of the vector then
;# becomes available again.
;#
;# Consuming traversal uses `into-iterator` / `into-next`. Constructing the
;# iterator moves the vector exactly once, and each `IntoNext.Item` owns its
;# element. Cleanup-owning iterators keep the typed backing arrays and their
;# live-slot bitmap behind one raw state pointer, so public aggregate projection
;# cannot form a safe reference to a slot after extraction. Audited generated
;# helpers null-check that state and extract through private
;# `__tl_array-take!` without copying or cloning; repeated exhaustion is stable.
;# Cleanup-owning element types select an ownership-safe specialization whose
;# backing arrays contain only constructed elements. `set!` cleans replacements,
;# `push-owned` supports consuming expression-style construction, yielded items
;# own their cleanup, and abandoning an iterator drains unvisited live slots.
;# Clone-dependent helpers are omitted from that specialization.
;#
;# The optimizer compiles a zero-push loop into fresh capacity to `zeroed`:
;#
;# ```lisp test=run name=vector-zeroed exit=42 stdout=""
;# (import stdlib.vector)
;# (import (vector.vector i64 core) as zvec)
;# (define (main) : i64
;#   (let [v : zvec.Vec (zvec.zeroed 42 42)]
;#     (+ (zvec.len (& v)) (+ (zvec.get (& v) 41 9) (zvec.len (& (zvec.zeroed 1 -1)))))))
;# ```
;#
;# Compiler code should use generated vectors for append-heavy private sequences
;# that are not part of the user-facing AST shape, such as IR instructions,
;# tool discovery buffers, or temporary ordered worklists. Recursive enum lists
;# remain the better fit for parser/AST structures where the cons shape is the
;# language model, pattern matching is the main operation, or preserving a stable
;# checked-in recursive representation matters more than append throughput.
;#
;# Usage: import the module-emitting `(vector T)` macro for each concrete
;# element type so every instantiation receives its own module namespace:
;#
;# ```typelisp
;# (import stdlib.vector)
;#
;# (import (vector.vector i64) as ivec)
;# (import (vector.vector String) as svec)
;# (import (vector.vector i64 core) as compact_ivec)
;#
;# (define (main) : i64
;#   (let
;#     [v : ivec.Vec (ivec.new)]
;#     [words : svec.Vec (svec.new)]
;#     (begin
;#       (ivec.push! v 10)
;#       (ivec.push! v 32)
;#       (svec.push! words "x")
;#       (+ (ivec.len (& v)) (svec.len (& words))))))
;# ```
(import stdlib.comptime)
(import stdlib.eq)

;; lint-allow: unused-import
(import stdlib.clone)

;; lint-allow: unused-import
(import stdlib.checked_size)

;: Bounds trap for malformed public vector representations.
(extern (tl_oob_abort) : never)

;: Emit a generated growable vector module for element type `T`.
;:
;: `(vector T)` retains the full vector API. `(vector T core)` emits only
;: `Vec`, `new`, `with-capacity`, `len`, `capacity`, `view`, `view-mut`, `get`,
;: `set!`, and `push!` plus their shared storage/growth helpers. Core mode is
;: suitable for append-oriented compiler-private collections and does not
;: instantiate clone-dependent operations such as `from-slice`, `pop!`, or
;: the `(eq.eq T)` equality behind `contains?` and `eq-vec`.
;: Scalar element types also get `(zeroed capacity count)`: the vector
;: `(with-capacity capacity)` with its first `count` slots (clamped to
;: `[0, capacity]`) live as zero elements.
;: The kind constraint is the complete storable `type-kind` vocabulary.
;: Future kinds must be added here when vector backing storage supports them;
;: `never`, `region`, and unresolved `type-var` are intentionally excluded.
(defmacro (vector
  [T
    : type
    (:kind i64 i32 i16 i8 u64 u32 u16 u8 f64 f32 bool char string unit array dyn-array box function tuple struct enum str ptr mut-ptr ref mut-ref)]
  [capabilities : Expr ...]) : Module
  (let
    [capability-count : i64 (expr-list-length capabilities)]
    [core-only : bool
      (match capability-count
        [0 false]
        [1
          (match (expr-list-nth capabilities 0)
            [(Expr.Var capability)
              (match capability
                ["core" true]
                [_
                  (comptime-error
                    "vector: optional capability must be bare `core`")])]
            [_
              (comptime-error "vector: optional capability must be bare `core`")])]
        [_ (comptime-error "vector: expected at most one capability")])]
    [module-name-text : String
      (comptime.string-append
        (if core-only
          "stdlib.vector.generated.core."
          "stdlib.vector.generated.")
        (type-key T))]
    [module-name : Expr (expr-var module-name-text)]
    [set-helper-name : Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".set-ref!"))]
    [push-helper-name : Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".push-ref!"))]
    [pop-helper-name : Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".pop-ref!"))]
    [reverse-helper-name : Expr
      (comptime.expr-string
        (comptime.string-append module-name-text ".reverse-ref!"))]
    [cleanup-owning : bool (type-cleanup-owning? T)]
    [cleanup-function : String
      (if (type-cleanup-owning? T)
        (type-cleanup-function T)
        "")]
    [cleanup-function-expr : Expr (expr-var cleanup-function)]
    ;; Classify whether `T` is shallowly Copy so `get` can use a zero-overhead
    ;; safe read for Copy types and explicit deep cloning (or omission in core
    ;; mode when uncloneable) for move-only types, preventing `&Vec -> T`
    ;; aliasing.
    [copyable? : bool (not cleanup-owning)]
    [copy-types : comptime.ExprList
      (comptime.expr-list-cons
        (comptime.type-expr T)
        (comptime.expr-list-empty))]
    [copy-seen : comptime.ExprList (comptime.expr-list-empty)]
    [copy-type-count : i64 1]
    [copy-visited : i64 0]
    [clone-get? : bool
      (if core-only
        false
        true)]
    (if copyable?
      (while (< copy-visited copy-type-count)
        (let
          [index : i64 (- (- copy-type-count 1) copy-visited)]
          [ty : comptime.Expr (comptime.expr-list-type-nth copy-types index)]
          [kind : String (type-kind ty)]
          [inspect? : bool true]
          (if (if (string-eq kind "struct")
            true
            (string-eq kind "enum"))
            (let
              [key : String (type-key ty)]
              [seen-count : i64 (comptime.expr-list-length copy-seen)]
              [previous : i64 0]
              (while (< previous seen-count)
                (if (string-eq
                  key
                  (comptime.expr-string-value
                    (comptime.expr-list-nth copy-seen previous)))
                  (set! inspect? false)
                  unit)
                (set! previous (+ previous 1)))
              (if inspect?
                (set!
                  copy-seen
                  (comptime.expr-list-cons (comptime.expr-string key) copy-seen))
                unit))
            unit)
          (if inspect?
            (if (type-cleanup-owning? ty)
              (set! copyable? false)
              (if (if (string-eq kind "struct")
                (if (string-eq (type-nominal-module ty) "stdlib.arena")
                  (string-eq (type-nominal-name ty) "Arena")
                  false)
                false)
                (set! copyable? false)
                (match kind
                  ["unit" unit]
                  ["never" unit]
                  ["bool" unit]
                  ["char" unit]
                  ["i64" unit]
                  ["i32" unit]
                  ["i16" unit]
                  ["i8" unit]
                  ["u64" unit]
                  ["u32" unit]
                  ["u16" unit]
                  ["u8" unit]
                  ["f64" unit]
                  ["f32" unit]
                  ["ptr" unit]
                  ["mut-ptr" unit]
                  ["ref" unit]
                  ["function" unit]
                  ["array"
                    (if (array-dynamic? ty)
                      (set! copyable? false)
                      (let
                        [element : comptime.Expr (array-element-type ty)]
                        (set!
                          copy-types
                          (comptime.expr-list-cons
                            (comptime.type-expr element)
                            copy-types))
                        (set! copy-type-count (+ copy-type-count 1))))]
                  ["tuple"
                    (let
                      [count : i64 (tuple-element-count ty)]
                      [field : i64 0]
                      (while (< field count)
                        (set!
                          copy-types
                          (comptime.expr-list-cons
                            (comptime.type-expr (tuple-element-type ty field))
                            copy-types))
                        (set! copy-type-count (+ copy-type-count 1))
                        (set! field (+ field 1)))
                      unit)]
                  ["struct"
                    (let
                      [count : i64 (struct-field-count ty)]
                      [field : i64 0]
                      (while (< field count)
                        (set!
                          copy-types
                          (comptime.expr-list-cons
                            (comptime.type-expr (struct-field-type ty field))
                            copy-types))
                        (set! copy-type-count (+ copy-type-count 1))
                        (set! field (+ field 1)))
                      unit)]
                  ["enum"
                    (let
                      [count : i64 (enum-variant-count ty)]
                      [variant : i64 0]
                      (while (< variant count)
                        (let
                          [payload-count : i64
                            (enum-variant-payload-count ty variant)]
                          [payload : i64 0]
                          (while (< payload payload-count)
                            (set!
                              copy-types
                              (comptime.expr-list-cons
                                (comptime.type-expr
                                  (enum-variant-payload-type ty variant payload))
                                copy-types))
                            (set! copy-type-count (+ copy-type-count 1))
                            (set! payload (+ payload 1))))
                        (set! variant (+ variant 1)))
                      unit)]
                  [_ (set! copyable? false)])))
            unit)
          (if copyable?
            (set! copy-visited (+ copy-visited 1))
            (set! copy-visited copy-type-count))))
      unit)
    (if copyable?
      (set! clone-get? false)
      unit)
    (let
      ;; `get` uses a zero-overhead safe read for Copy types and
      ;; `stdlib.clone.deep` for full-mode non-Copy types; core mode omits it
      ;; for move-only types (which remain usable via `view`/`view-mut`).
      [copy-get-decls : ExprList
        (if copyable?
          (match `(begin
            (define (get [v : (& v Vec)] [index : i64] [fallback : ,T]) : ,T
              (if (if (>= index 0)
                (< index (len v))
                false)
                (array-ref v.slots index)
                fallback)))
            [(Expr.Begin decls) decls]
            [_ (expr-list-empty)])
          (expr-list-empty))]
      ;; Only scalars (zero bits = zero value) get `zeroed`; their `with-capacity`
      ;; goes through it, keeping it reachable for the zero-push loop rewrite.
      [zero-fill? : bool
        (match (type-kind T)
          ["i64" true]
          ["i32" true]
          ["i16" true]
          ["i8" true]
          ["u64" true]
          ["u32" true]
          ["u16" true]
          ["u8" true]
          ["f64" true]
          ["f32" true]
          ["bool" true]
          ["char" true]
          [_ false])]
      [capacity-decls : ExprList
        (match (if zero-fill?
          `(begin
            (define (zeroed [capacity : i64] [count : i64]) : Vec
              (let
                [slots : (__tl_dyn-array ,T)
                  (allocate-slots
                    (if (< capacity 1)
                      1
                      capacity))]
                [cap : i64 (array-length slots)]
                (Vec
                  slots
                  (if (< count 1)
                    0
                    (if (< count cap)
                      count
                      cap)))))
            (define (with-capacity [capacity : i64]) : Vec
              (zeroed capacity 0)))
          `(begin
            (define (with-capacity [capacity : i64]) : Vec
              (Vec
                (allocate-slots
                  (if (< capacity 1)
                    1
                    capacity))
                0))))
          [(Expr.Begin decls) decls]
          [_ (expr-list-empty)])]
      [clone-get-decls : ExprList
        (if clone-get?
          (match `(begin
            (define (get [v : (& v Vec)] [index : i64] [fallback : ,T]) : ,T
              (if (if (>= index 0)
                (< index (len v))
                false)
                ;; The vector keeps its element; the caller gets a deep copy.
                (stdlib.clone.deep (array-ref v.slots index))
                fallback)))
            [(Expr.Begin decls) decls]
            [_ (expr-list-empty)])
          (expr-list-empty))]
      [cleanup-extra-decls : ExprList
        (if core-only
          (expr-list-empty)
          (match `(begin
            (defstruct Iter
              (:lifetimes source)
              (slots (& source (__tl_dyn-array ,T)))
              (len i64)
              (index i64))
            (defenum IterNext
              (:lifetimes source)
              (Done)
              (Item (& source ,T)))
            ;; The fields are opaque: `next-mut` hands out each slot once,
            ;; so only this module may move the cursor or reach the slots.
            (defstruct IterMut
              (:lifetimes source)
              (slots (&mut source (__tl_dyn-array ,T)) (:opaque))
              (len i64 (:opaque))
              (index i64 (:opaque)))
            (defenum IterMutNext
              (:lifetimes source)
              (Done)
              (Item (&mut source ,T)))
            ;; Consuming cleanup storage is intentionally reachable only through
            ;; a raw state pointer. All declared fields are source-visible, so a
            ;; typed Vec/dynamic-array field here would let safe callers project a
            ;; slot whose liveness bit `into-next` has cleared. The state cell is
            ;; arena-backed; its cleanup field makes every wrapper alias converge
            ;; on the same idempotent liveness map.
            ;; Opaque, so IntoIter's raw state pointer seals it (#9783): outside
            ;; this module family only unsafe code can forge an IntoIter.
            (defstruct IntoIterState
              (:opaque)
              (slots (__tl_dyn-array ,T))
              (live (__tl_dyn-array bool))
              (len i64)
              (index i64))
            (unsafe
              (define (into-iter-state-null?
                [state-ptr : (MutPtr IntoIterState)]) : bool
                (=
                  (unsafe
                    (ptr->int state-ptr))
                  (cast 0 : u64))))
            (unsafe
              (define (cleanup-into-iter-state
                [state-ptr : (MutPtr IntoIterState)]) : unit
                (if (unsafe
                  (into-iter-state-null? state-ptr))
                  unit
                  (let
                    [state : IntoIterState
                      (unsafe
                        (ptr-read state-ptr))]
                    [len : i64 state.len]
                    (begin
                      (cleanup-slot-state (SlotState state.slots state.live))
                      ;; The storage moved into the cleanup: write back a drained
                      ;; state rather than the partially moved one.
                      (unsafe
                        (ptr-write!
                          state-ptr
                          (IntoIterState
                            (__tl_make-array)
                            (__tl_make-array bool 0)
                            len
                            len))))))))
            (defstruct IntoIter
              (:cleanup cleanup-into-iter)
              (state (MutPtr IntoIterState) (:cleanup cleanup-into-iter-state)))
            (defenum IntoNext
              (:cleanup cleanup-into-next)
              (Done)
              (Item ,T (:owned)))
            (define (is-empty? [v : (& v Vec)]) : bool
              (<= (len v) 0))
            (define (iterator [v : (& source Vec)]) : (Iter source)
              (Iter (& v.state.slots) v.len 0))
            (define (next [iter : (&mut state (Iter source))]) : (IterNext
                source)
              (let
                [index : i64 iter.index]
                (if (>= index iter.len)
                  (IterNext.Done)
                  (begin
                    (set! iter.index (+ index 1))
                    (IterNext.Item (& (array-ref iter.slots index)))))))
            (define (iterator-mut [v : (&mut source Vec)]) : (IterMut source)
              (IterMut (&mut v.state.slots) v.len 0))
            (define (next-mut [iter : (&mut state (IterMut source))]) : (IterMutNext
                source)
              (let
                [index : i64 iter.index]
                (if (>= index iter.len)
                  (IterMutNext.Done)
                  (begin
                    (set! iter.index (+ index 1))
                    (let
                      [item : (&mut state ,T)
                        (&mut (array-ref iter.slots index))]
                      (IterMutNext.Item
                        ;; SAFETY: as Rust's `IterMut`, the item gets the
                        ;; source's lifetime, not the iterator borrow's. The
                        ;; iterator holds the only exclusive borrow of the
                        ;; slots for `source`, `index` only grows, so each slot
                        ;; is handed out once, and the opaque fields keep
                        ;; other code from rewinding the cursor or reaching the
                        ;; slots. Items are therefore disjoint from each other
                        ;; and from everything the iterator still touches.
                        (unsafe
                          (ptr-read
                            (ptr-cast
                              (ptr-addr-of item)
                              : (MutPtr (&mut source ,T)))))))))))
            (define (into-iterator [v : Vec]) : IntoIter
              (let
                [state-cell : (__tl_dyn-array IntoIterState)
                  (__tl_make-array IntoIterState 1)]
                [state-ptr : (MutPtr IntoIterState)
                  (unsafe
                    (__tl_array-data state-cell))]
                (begin
                  (unsafe
                    (ptr-write!
                      state-ptr
                      (IntoIterState v.state.slots v.state.live v.len 0)))
                  ;; The raw state cell now owns the live elements. Empty the
                  ;; moved Vec's cleanup map before consuming its shell so it
                  ;; cannot drain the transferred storage.
                  (set! v.state.slots (__tl_make-array))
                  (set! v.state.live (__tl_make-array bool 0))
                  (cleanup-vec v)
                  (IntoIter state-ptr))))
            ;; Logical state for future generated observers such as Debug. The
            ;; count exposes no T storage; an observer that is generated inside
            ;; this module must still read the opaque state and check `live`
            ;; before touching a remaining slot.
            (define (into-remaining-len [iter : (& iter IntoIter)]) : i64
              (if (unsafe
                (into-iter-state-null? iter.state))
                0
                (let
                  [state : IntoIterState
                    (unsafe
                      (ptr-read iter.state))]
                  (- state.len state.index))))
            (define (into-next [iter : (&mut state IntoIter)]) : IntoNext
              (if (unsafe
                (into-iter-state-null? iter.state))
                (IntoNext.Done)
                (let
                  [owned-state : IntoIterState
                    (unsafe
                      (ptr-read iter.state))]
                  [index : i64 owned-state.index]
                  (if (>= index owned-state.len)
                    (IntoNext.Done)
                    (let
                      [taken : (Tuple bool ,T)
                        (__tl_array-take!
                          owned-state.slots
                          owned-state.live
                          index)]
                      (begin
                        (set! owned-state.index (+ index 1))
                        (unsafe
                          (ptr-write! iter.state owned-state))
                        (if (tuple-ref taken 0)
                          (IntoNext.Item (tuple-ref taken 1))
                          (IntoNext.Done)))))))))
            [(Expr.Begin decls) decls]
            [_ (expr-list-empty)]))]
      [cleanup-module-decls : Expr
        `(begin
          (module ,module-name)
          ;; Only constructed elements enter storage. The liveness bitmap is the
          ;; single source of truth for cleanup after consuming extraction.
          (defstruct SlotState
            (slots (__tl_dyn-array ,T))
            (live (__tl_dyn-array bool)))
          (define (cleanup-slot-state [state : SlotState]) : unit
            (let
              [index : i64 0]
              [count : i64 (array-length state.live)]
              (begin
                (while (< index count)
                  (let
                    [taken : (Tuple bool ,T)
                      (__tl_array-take! state.slots state.live index)]
                    (begin
                      (if (tuple-ref taken 0)
                        (,cleanup-function-expr (tuple-ref taken 1))
                        unit)
                      (set! index (+ index 1)))))
                unit)))
          (defstruct Vec
            (:cleanup cleanup-vec)
            (state SlotState (:cleanup cleanup-slot-state))
            (len i64)
            (capacity i64))
          (define (slots [v : (& v Vec)]) : (& v (__tl_dyn-array ,T))
            (& v.state.slots))
          (define (len [v : (& v Vec)]) : i64
            v.len)
          (define (capacity [v : (& v Vec)]) : i64
            v.capacity)
          ;; Expose only the live prefix. The returned Slice retains the Vec
          ;; owner's lifetime, so growth and backing replacement remain blocked
          ;; while the view is live.
          (define (view [v : (& source Vec)]) : (& source (Slice ,T))
            (slice-view (slots v) 0 (len v)))
          (define (view-mut [v : (&mut source Vec)]) : (&mut source (Slice ,T))
            (slice-mut-view (&mut v.state.slots) 0 v.len))
          (define (with-capacity [capacity : i64]) : Vec
            (let
              [cap : i64
                (if (< capacity 1)
                  1
                  capacity)]
              (Vec (SlotState (__tl_make-array) (__tl_make-array bool 0)) 0 cap)))
          (define (new) : Vec
            (with-capacity 4))
          (define (set-ref! [v : (&mut v Vec)] [index : i64] [value : ,T]) : unit
            ;; The non-aborting take cannot prove a raw replacement is in bounds.
            ;; Validate public lengths before cleanup or writing changes ownership.
            (when
              (or
                (< v.len 0)
                (> v.len (array-length v.state.slots))
                (> v.len (array-length v.state.live)))
              (tl_oob_abort))
            (if (if (>= index 0)
              (< index v.len)
              false)
              (let
                [taken : (Tuple bool ,T)
                  (__tl_array-take! v.state.slots v.state.live index)]
                (if (tuple-ref taken 0)
                  (,cleanup-function-expr (tuple-ref taken 1))
                  unit)
                (unsafe
                  (ptr-write!
                    (ptr-offset (__tl_array-data v.state.slots) index)
                    value))
                (set! (array-ref v.state.live index) true))
              (,cleanup-function-expr value)))
          (define (push-ref! [v : (&mut v Vec)] [value : ,T]) : unit
            (let
              [index : i64 v.len]
              (begin
                ;; Growth checks the new length and doubled capacity before
                ;; any field changes; a push within capacity cannot overflow.
                (if (>= index v.capacity)
                  (let
                    [next-capacity : i64
                      (if (< v.capacity 1)
                        1
                        (stdlib.checked_size.add v.capacity v.capacity))]
                    (stdlib.checked_size.add index 1)
                    (set! v.capacity next-capacity))
                  unit)
                (__tl_array-push! v.state.slots value)
                (__tl_array-push! v.state.live true)
                (set! v.len (+ index 1)))))
          (define (push-owned [v : Vec] [value : ,T]) : Vec
            (begin
              (push-ref! (&mut v) value)
              v))
          ,@cleanup-extra-decls)]
      ;; Construct the append/read/mutate core once, then splice that exact
      ;; declaration list into the generated module.
      [core-decls : Expr
        `(begin
          ;; The fields stay public, so code outside the module can default-
          ;; construct and embed a Vec, and can forge `len` or replace `slots`.
          ;; Every raw access below is therefore bounded by the backing's own
          ;; length, never by `len` alone (#10945).
          (defstruct Vec
            (slots (__tl_dyn-array ,T))
            (len i64))
          (define (slots [v : (& v Vec)]) : (& v (__tl_dyn-array ,T))
            (& v.slots))
          (define (len [v : (& v Vec)]) : i64
            v.len)
          (define (capacity [v : (& v Vec)]) : i64
            (array-length (slots v)))
          ;; The backing array is capacity-sized. Build the native Slice from
          ;; the live prefix so callers can never observe spare slots.
          (define (view [v : (& source Vec)]) : (& source (Slice ,T))
            (slice-view (slots v) 0 (len v)))
          (define (view-mut [v : (&mut source Vec)]) : (&mut source (Slice ,T))
            (slice-mut-view (&mut v.slots) 0 v.len))
          ;; Both initial allocation and growth use the same typed allocator.
          (define (allocate-slots [capacity : i64]) : (__tl_dyn-array ,T)
            (__tl_make-array ,T capacity))
          ,@capacity-decls
          (define (new) : Vec
            (with-capacity 4))
          ,@copy-get-decls
          ,@clone-get-decls
          (define (set-ref! [v : (&mut v Vec)] [index : i64] [value : ,T]) : unit
            (if (if (>= index 0)
              (< index v.len)
              false)
              (set! (array-ref v.slots index) value)
              unit))
          ;; Moves `count` live elements from the old backing at `src` into
          ;; `dst`: each is read bitwise exactly once, and the caller replaces
          ;; the old backing without reading it again.
          (unsafe
            (define (copy-range!
              [dst : (&mut dst (__tl_dyn-array ,T))]
              [src : (MutPtr ,T)]
              [index : i64]
              [count : i64]) : unit
              (if (>= index count)
                unit
                (begin
                  (set!
                    (array-ref dst index)
                    (unsafe
                      (ptr-read (ptr-offset src index))))
                  (unsafe
                    (copy-range! dst src (+ index 1) count))))))
          (define (grow [v : (&mut v Vec)]) : unit
            (let
              [old-cap : i64 (array-length v.slots)]
              ;; Copy at most the old backing: a forged `len` reads no further.
              [n : i64
                (if (> v.len old-cap)
                  old-cap
                  v.len)]
              [new-cap : i64
                (if (< old-cap 1)
                  1
                  (stdlib.checked_size.add old-cap old-cap))]
              [bigger : (__tl_dyn-array ,T) (allocate-slots new-cap)]
              (begin
                (unsafe
                  (copy-range! (&mut bigger) (__tl_array-data v.slots) 0 n))
                (set! v.slots bigger))))
          (define (push-ref! [v : (&mut v Vec)] [value : ,T]) : unit
            (let
              [index : i64 v.len]
              [cap : i64 (array-length v.slots)]
              ;; Backing capacity is nonnegative, so the unsigned comparison
              ;; also rejects negative indices. Only a full vector may grow:
              ;; its live prefix fits the old backing and doubling leaves a
              ;; spare slot. Checked growth traps if the new capacity overflows.
              (if (< (cast index : u64) (cast cap : u64))
                unit
                (if (= index cap)
                  (grow v)
                  (stdlib.vector.tl_oob_abort)))
              (unsafe
                (ptr-write! (ptr-offset (__tl_array-data v.slots) index) value))
              (set! v.len (+ index 1)))))]
      (match (if cleanup-owning
        cleanup-module-decls
        (match core-decls
          [(Expr.Begin core)
            (if core-only
              `(begin
                (module ,module-name)
                ,@core)
              (let
                [vec-name : Expr (expr-var "Vec")]
                [pop-name : Expr (expr-var "Pop")]
                [pop-empty-name : Expr (expr-var "Pop.Empty")]
                [pop-ok-name : Expr (expr-var "Pop.Ok")]
                [iter-name : Expr (expr-var "Iter")]
                [iter-next-name : Expr (expr-var "IterNext")]
                [iter-done-name : Expr (expr-var "IterNext.Done")]
                [iter-item-name : Expr (expr-var "IterNext.Item")]
                [iter-mut-name : Expr (expr-var "IterMut")]
                [iter-mut-next-name : Expr (expr-var "IterMutNext")]
                [iter-mut-done-name : Expr (expr-var "IterMutNext.Done")]
                [iter-mut-item-name : Expr (expr-var "IterMutNext.Item")]
                [into-iter-name : Expr (expr-var "IntoIter")]
                [into-next-name : Expr (expr-var "IntoNext")]
                [into-done-name : Expr (expr-var "IntoNext.Done")]
                [into-item-name : Expr (expr-var "IntoNext.Item")]
                [kind : String (type-kind T)]
                ;; Borrowed String storage has the public immutable `str` view
                ;; type. Other shared items retain their concrete element type,
                ;; including move-only aggregates.
                [iter-item-type : Expr
                  (match kind
                    ["string" (expr-var "str")]
                    [_ `,T])]
                ;; String elements are immutable by language policy, so their iterator
                ;; item is the ordinary borrowed `str` view. Other element kinds yield
                ;; an exclusive reference to their concrete element type.
                [iter-mut-borrow-name : Expr
                  (match kind
                    ["string" (expr-var "&")]
                    [_ (expr-var "&mut")])]
                [iter-mut-item-type : Expr
                  (match kind
                    ["string" (expr-var "str")]
                    [_ `,T])]
                ;; `next-mut`'s element reborrow, at the iterator borrow's
                ;; lifetime and at the source's.
                [iter-mut-state-item : Expr
                  `(,iter-mut-borrow-name state ,iter-mut-item-type)]
                [iter-mut-source-item : Expr
                  `(,iter-mut-borrow-name source ,iter-mut-item-type)]
                ;; A unit value has no reference form, so the equality hook
                ;; takes unit elements by value.
                [unit-element? : bool (string-eq kind "unit")]
                ;; A bare `unit` is not a type argument; pass it as a type
                ;; literal.
                [eq-type-arg : Expr
                  (if unit-element?
                    (comptime.type-expr T)
                    T)]
                [contains-item-type : Expr
                  (if unit-element?
                    T
                    `(& x ,iter-item-type))]
                [contains-slot : Expr
                  (if unit-element?
                    `(array-ref v.slots index)
                    `(& (array-ref v.slots index)))]
                [left-slot : Expr
                  (if unit-element?
                    `(array-ref left.slots index)
                    `(& (array-ref left.slots index)))]
                [right-slot : Expr
                  (if unit-element?
                    `(array-ref right.slots index)
                    `(& (array-ref right.slots index)))]
                `(begin
                  (module ,module-name)
                  (import (eq.eq ,eq-type-arg) as value_eq)
                  ,@core
                  (define (copy-from-slice!
                    [out : (&mut out ,vec-name)]
                    [source : (& source (Slice ,T))]) : unit
                    (let
                      [count : i64 (array-length source)]
                      [index : i64 0]
                      (while (< index count)
                        (push-ref!
                          out
                          (stdlib.clone.deep (array-ref source index)))
                        (set! index (+ index 1)))))
                  (define (from-slice [source : (& source (Slice ,T))]) : ,vec-name
                    (let
                      [out : ,vec-name (with-capacity (array-length source))]
                      (copy-from-slice! (&mut out) source)
                      out))
                  (define (clone-vec [source : (& source ,vec-name)]) : ,vec-name
                    (let
                      [out : ,vec-name (with-capacity (capacity source))]
                      (copy-from-slice! (&mut out) (view source))
                      out))
                  (defenum ,pop-name
                    (Empty)
                    (Ok ,T))
                  ;; Shared iteration retains the vector's source borrow. `next`
                  ;; reborrows an element through the stored array reference, so an
                  ;; Item keeps the source lifetime rather than the short borrow of
                  ;; iterator state.
                  (defstruct ,iter-name
                    (:lifetimes source)
                    (slots (& source (__tl_dyn-array ,T)))
                    (len i64)
                    (index i64))
                  (defenum ,iter-next-name
                    (:lifetimes source)
                    (Done)
                    (Item (& source ,iter-item-type)))
                  ;; This state owns the vector's exclusive source borrow. The
                  ;; fields are opaque: `next-mut` hands out each slot once, so
                  ;; only this module may move the cursor or reach the slots.
                  (defstruct ,iter-mut-name
                    (:lifetimes source)
                    (slots (&mut source (__tl_dyn-array ,T)) (:opaque))
                    (len i64 (:opaque))
                    (index i64 (:opaque)))
                  ;; As Rust's `IterMut`, an Item borrows the vector, not the
                  ;; iterator: items from one iterator may be live together, and
                  ;; the vector stays exclusively borrowed while any is.
                  (defenum ,iter-mut-next-name
                    (:lifetimes source)
                    (Done)
                    (Item ,iter-mut-source-item))
                  ;; Consuming iteration owns the moved backing storage. The bitmap
                  ;; records which live-prefix slots still own values, so each Item
                  ;; can move exactly once through private `__tl_array-take!`.
                  (defstruct ,into-iter-name
                    (slots (__tl_dyn-array ,T))
                    (live (__tl_dyn-array bool))
                    (len i64)
                    (index i64))
                  (defenum ,into-next-name
                    (Done)
                    (Item ,T))
                  (define (slots-mut [v : (&mut v ,vec-name)]) : (&mut
                      v
                      (__tl_dyn-array ,T))
                    (&mut v.slots))
                  (define (len-mut [v : (&mut v ,vec-name)]) : i64
                    v.len)
                  (define (is-empty? [v : (& v ,vec-name)]) : bool
                    (<= (len v) 0))
                  (define (iterator [v : (& source ,vec-name)]) : (,iter-name
                      source)
                    (,iter-name (& v.slots) v.len 0))
                  (define (next [iter : (&mut state (,iter-name source))]) : (,iter-next-name
                      source)
                    (let
                      [index : i64 iter.index]
                      (if (>= index iter.len)
                        (,iter-done-name)
                        (begin
                          (set! iter.index (+ index 1))
                          (,iter-item-name (& (array-ref iter.slots index)))))))
                  (define (iterator-mut [v : (&mut source ,vec-name)]) : (,iter-mut-name
                      source)
                    (,iter-mut-name (&mut v.slots) v.len 0))
                  (define (next-mut
                    [iter : (&mut state (,iter-mut-name source))]) : (,iter-mut-next-name
                      source)
                    (let
                      [index : i64 iter.index]
                      (if (>= index iter.len)
                        (,iter-mut-done-name)
                        (begin
                          (set! iter.index (+ index 1))
                          (let
                            [item : ,iter-mut-state-item
                              (,iter-mut-borrow-name
                                (array-ref iter.slots index))]
                            (,iter-mut-item-name
                              ;; SAFETY: as Rust's `IterMut`, the item gets the
                              ;; source's lifetime, not the iterator borrow's.
                              ;; The iterator holds the only exclusive borrow of
                              ;; the slots for `source`, `index` only grows, so
                              ;; each slot is handed out once, and the opaque
                              ;; fields keep other code from rewinding the
                              ;; cursor or reaching the slots. Items are
                              ;; therefore disjoint from each other and from
                              ;; everything the iterator still touches.
                              (unsafe
                                (ptr-read
                                  (ptr-cast
                                    (ptr-addr-of item)
                                    : (MutPtr ,iter-mut-source-item))))))))))
                  (define (into-live-slots [len : i64]) : (__tl_dyn-array bool)
                    (let
                      [live : (__tl_dyn-array bool) (__tl_make-array bool len)]
                      [index : i64 0]
                      (begin
                        (while (< index len)
                          (begin
                            (set! (array-ref live index) true)
                            (set! index (+ index 1))))
                        live)))
                  (define (into-iterator [v : ,vec-name]) : ,into-iter-name
                    (let
                      [len : i64 v.len]
                      [live : (__tl_dyn-array bool) (into-live-slots len)]
                      [slots : (__tl_dyn-array ,T) v.slots]
                      (,into-iter-name slots live len 0)))
                  (define (into-next [iter : (&mut state ,into-iter-name)]) : ,into-next-name
                    (let
                      [index : i64 iter.index]
                      (if (>= index iter.len)
                        (,into-done-name)
                        (let
                          [taken : (Tuple bool ,T)
                            (__tl_array-take! iter.slots iter.live index)]
                          (begin
                            (set! iter.index (+ index 1))
                            (if (tuple-ref taken 0)
                              (,into-item-name (tuple-ref taken 1))
                              (,into-done-name)))))))
                  (define (last [v : (& v ,vec-name)] [fallback : ,T]) : ,T
                    (get v (- (len v) 1) fallback))
                  (define (pop-ref! [v : (&mut v ,vec-name)]) : ,pop-name
                    (if (<= v.len 0)
                      (,pop-empty-name)
                      (let
                        [last-index : i64 (- v.len 1)]
                        [value : ,T
                          (stdlib.clone.deep (array-ref v.slots last-index))]
                        (begin
                          (set! v.len last-index)
                          (,pop-ok-name value)))))
                  (define (reverse-range!
                    [items : (&mut items (__tl_dyn-array ,T))]
                    [lo : i64]
                    [hi : i64]) : unit
                    (if (>= lo hi)
                      unit
                      (let
                        [tmp : ,T (stdlib.clone.deep (array-ref items lo))]
                        (begin
                          (set!
                            (array-ref items lo)
                            (stdlib.clone.deep (array-ref items hi)))
                          (set! (array-ref items hi) tmp)
                          (reverse-range! items (+ lo 1) (- hi 1))))))
                  (define (reverse-ref! [v : (&mut v ,vec-name)]) : unit
                    (let
                      [last-index : i64 (- v.len 1)]
                      (reverse-range! (&mut v.slots) 0 last-index)))
                  (defmacro (pop! [place : Expr]) : ,pop-name
                    (expr-mut-call0 (expr-var ,pop-helper-name) place))
                  (defmacro (reverse! [place : Expr]) : unit
                    (expr-mut-call0 (expr-var ,reverse-helper-name) place))
                  (define (fold-from
                    [v : (& v ,vec-name)]
                    [index : i64]
                    [acc : ,T]
                    [step : (-> ,T ,T ,T)]) : ,T
                    (if (>= index (len v))
                      acc
                      (fold-from
                        v
                        (+ index 1)
                        (step acc (stdlib.clone.deep (array-ref v.slots index)))
                        step)))
                  (define (fold
                    [v : (& v ,vec-name)]
                    [acc : ,T]
                    [step : (-> ,T ,T ,T)]) : ,T
                    (fold-from v 0 acc step))
                  (define (map-build-from
                    [v : (& v ,vec-name)]
                    [index : i64]
                    [out : (&mut out ,vec-name)]
                    [mapper : (-> ,T ,T)]) : unit
                    (if (>= index (len v))
                      unit
                      (begin
                        (push-ref!
                          out
                          (mapper (stdlib.clone.deep (array-ref v.slots index))))
                        (map-build-from v (+ index 1) out mapper))))
                  (define (map-from
                    [v : (& v ,vec-name)]
                    [index : i64]
                    [mapper : (-> ,T ,T)]) : ,vec-name
                    (let
                      [out : ,vec-name (new)]
                      (begin
                        (map-build-from v index (&mut out) mapper)
                        out)))
                  (define (map [v : (& v ,vec-name)] [mapper : (-> ,T ,T)]) : ,vec-name
                    (map-from v 0 mapper))
                  (define (contains?
                    [v : (& v ,vec-name)]
                    [x : ,contains-item-type]) : bool
                    (let
                      [index : i64 0]
                      [found : bool false]
                      (while (if found
                        false
                        (< index (len v)))
                        (if (value_eq.eq ,contains-slot x)
                          (set! found true)
                          (set! index (+ index 1))))
                      found))
                  ;; The canonical owner equality hook of this module's `Vec`,
                  ;; so a nominal type holding a vector can `(eq.gen T)`.
                  (define (eq-vec
                    [left : (& left ,vec-name)]
                    [right : (& right ,vec-name)]) : bool
                    (let
                      [count : i64 (len left)]
                      [index : i64 0]
                      [same : bool (= count (len right))]
                      (while (if same
                        (< index count)
                        false)
                        (if (value_eq.eq ,left-slot ,right-slot)
                          (set! index (+ index 1))
                          (set! same false)))
                      same)))))]
          [_ (comptime-error "vector: internal core declaration shape")]))
        [(Expr.Begin selected-decls)
          `(begin
            ,@selected-decls
            (defmacro (,(comptime.expr-var "set!")
              [place : Expr]
              [index : Expr]
              [value : Expr]) : unit
              (expr-mut-call2 (expr-var ,set-helper-name) place index value))
            (defmacro (push! [place : Expr] [value : Expr]) : unit
              (expr-mut-call1 (expr-var ,push-helper-name) place value)))]
        [_ (comptime-error "vector: internal selected declaration shape")]))))