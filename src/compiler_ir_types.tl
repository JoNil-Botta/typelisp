;; compiler_ir_types.tl - Self-hosted compiler IR model.
;;
;; Shared IR and its supporting closure stay independent of consuming layers.
;; See docs/compiler-core-ir-dependencies.md and its required dependency guard.
(import stdlib.iterator)
(import stdlib.string)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_builtin_ids as cbi)
(import compiler_ast_types as ast)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)
(import stdlib.hash)
(import stdlib.hashmap)
(import stdlib.arena)
(import stdlib.comptime)
(import stdlib.dense_list)
(import compiler_owned_view as owned_view)
(import (hashmap.hashmap String i64) as ir_label_map)
(import (hashmap.hashmap i64 i64) as ir_i64_i64_map)

(defstruct CompilerDebugFormalTypes
  (items (__tl_dyn-array i64)))

(define (clone-compiler-debug-formal-types
  [types : (& CompilerDebugFormalTypes)]) : CompilerDebugFormalTypes
  (let
    [count : i64 (array-length types.items)]
    [items : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref items i) (array-ref types.items i)))
    (CompilerDebugFormalTypes items)))

(import (hashmap.hashmap i64 CompilerDebugFormalTypes) as ir_debug_formal_map)

(defmacro (compiler-ir-global-shared-view [place : Expr]) : Expr
  `(owned_view.compiler-owned-shared-view ,place))

(defmacro (compiler-ir-array-shared-view [items : Expr] [index : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-offset (__tl_array-data ,items) ,index))))

;; A value that is not a Box is already the boxed value: a `(Box T)` payload
;; matched through a shared reference binds `(& T)` (SPEC section 5.13).
(defmacro (compiler-ir-box-shared-view [value : Expr]) : Expr
  (let
    [value-ty : comptime.Expr (comptime.expr-type value)]
    (if (string-eq (type-kind value-ty) "box")
      `(compiler-ir-typed-box-shared-view
        ,value
        ,(comptime.box-element-type value-ty))
      value)))

(defmacro (compiler-ir-box-field-shared-view [value : Expr] [field : Expr]) : Expr
  `(owned_view.compiler-owned-box-field-shared-view ,value ,field))

(defmacro (compiler-ir-typed-box-shared-view
  [value : Expr]
  ;; Spliced into the generated pointer element type.
  ;; lint-allow: unused-variable
  [inner-ty : Expr]) : Expr
  `(let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of ,value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr ,inner-ty))))))

(defenum CompilerIrBinOp
  (Add)
  (Sub)
  (Mul)
  (Div)
  (Mod)
  (SafeDiv)
  (SafeMod)
  (Eq)
  (Ne)
  (Lt)
  (Le)
  (Gt)
  (Ge)
  ;; IR-only masked-zero comparisons. These are introduced after use-count
  ;; analysis proves that an integer BitAnd feeds only a zero comparison, so
  ;; the backend can lower the operation directly with `test` without
  ;; materializing the BitAnd result.
  (BitTestEq)
  (BitTestNe)
  (And)
  (Or)
  (BitAnd)
  (BitOr)
  (BitXor)
  ;; Scalar shifts carry the independently typed RHS count encoded as unit
  ;; variants so `CompilerIrBinOp` stays a one-word Copy enum (8 B) instead of
  ;; inflating every `BinOp` instruction with a 24 B `AstType`. The BinOp
  ;; instruction's type field remains the lhs/result type; the encoded count
  ;; type is metadata used by lowering, optimization, and backend guards.
  (ShlI8)
  (ShlI16)
  (ShlI32)
  (ShlI64)
  (ShlU8)
  (ShlU16)
  (ShlU32)
  (ShlU64)
  (ShlOther)
  (ShrI8)
  (ShrI16)
  (ShrI32)
  (ShrI64)
  (ShrU8)
  (ShrU16)
  (ShrU32)
  (ShrU64)
  (ShrOther)
  ;; IR-only rotate right by an immediate count in `(0, width)`. The optimizer
  ;; forms it from `bit_or (shr x k) (shl x (width - k))` over an unsigned
  ;; 32/64-bit `x` once both shifts are single-use, so the backend emits one
  ;; `ror` instead of two shifts and an `or`. The count is an `i64` constant.
  (Rotr))

(define (compiler-ir-binop-shl [rhs-ty : (& ast.AstType)]) : CompilerIrBinOp
  (match rhs-ty
    [(I8) (ShlI8)]
    [(I16) (ShlI16)]
    [(I32) (ShlI32)]
    [(I64) (ShlI64)]
    [(U8) (ShlU8)]
    [(U16) (ShlU16)]
    [(U32) (ShlU32)]
    [(U64) (ShlU64)]
    [(or (Region _ inner) (Invalidate _ inner))
      (let
        [unwrapped : ast.AstType (ast.ty-node-get inner)]
        (compiler-ir-binop-shl (& unwrapped)))]
    [_ (ShlOther)]))

(define (compiler-ir-binop-shr [rhs-ty : (& ast.AstType)]) : CompilerIrBinOp
  (match rhs-ty
    [(I8) (ShrI8)]
    [(I16) (ShrI16)]
    [(I32) (ShrI32)]
    [(I64) (ShrI64)]
    [(U8) (ShrU8)]
    [(U16) (ShrU16)]
    [(U32) (ShrU32)]
    [(U64) (ShrU64)]
    [(or (Region _ inner) (Invalidate _ inner))
      (let
        [unwrapped : ast.AstType (ast.ty-node-get inner)]
        (compiler-ir-binop-shr (& unwrapped)))]
    [_ (ShrOther)]))

(define (compiler-ir-binop-shl? [op : (& CompilerIrBinOp)]) : bool
  (match op
    [(or (ShlI8) (ShlI16) (ShlI32) (ShlI64) (ShlU8) (ShlU16) (ShlU32) (ShlU64)
         (ShlOther))
      true]
    [_ false]))

(define (compiler-ir-binop-shr? [op : (& CompilerIrBinOp)]) : bool
  (match op
    [(or (ShrI8) (ShrI16) (ShrI32) (ShrI64) (ShrU8) (ShrU16) (ShrU32) (ShrU64)
         (ShrOther))
      true]
    [_ false]))

(define (compiler-ir-binop-shift? [op : (& CompilerIrBinOp)]) : bool
  (or (compiler-ir-binop-shl? op) (compiler-ir-binop-shr? op)))

(define (compiler-ir-binop-shift-count-type [op : (& CompilerIrBinOp)]) : ast.AstType
  (match op
    [(or (ShlI8) (ShrI8)) (I8)]
    [(or (ShlI16) (ShrI16)) (I16)]
    [(or (ShlI32) (ShrI32)) (I32)]
    [(or (ShlI64) (ShrI64)) (I64)]
    [(or (ShlU8) (ShrU8)) (U8)]
    [(or (ShlU16) (ShrU16)) (U16)]
    [(or (ShlU32) (ShrU32)) (U32)]
    [(or (ShlU64) (ShrU64)) (U64)]
    [_ (Unit)]))

;; Return the RHS operand type carried by a shift.  All non-shift operations
;; use the instruction operand type for both operands.
(define (compiler-ir-binop-rhs-type
  [op : CompilerIrBinOp]
  [operand-ty : ast.AstType]) : ast.AstType
  (if (compiler-ir-binop-shift? (& op))
    (compiler-ir-binop-shift-count-type (& op))
    operand-ty))

;; Scalar comparison instructions carry their operand type in the `BinOp`
;; type field. Their destination is always `bool`; every other binary op uses
;; the field as both operand and result type.
(define (compiler-ir-binop-compare? [op : (& CompilerIrBinOp)]) : bool
  (match op
    [(or (Eq) (Ne) (Lt) (Le) (Gt) (Ge) (BitTestEq) (BitTestNe)) true]
    [_ false]))

(define (compiler-ir-binop-result-type
  [op : (& CompilerIrBinOp)]
  [instruction-ty : ast.AstType]) : ast.AstType
  (if (compiler-ir-binop-compare? op)
    (Bool)
    instruction-ty))

(defenum CompilerIrUnOp
  (Neg)
  (Not)
  (BitNot)
  (Sqrt)
  ;; Number of significant bits of a 64-bit integer: floor(log2 x) + 1 for
  ;; x > 0 (signed operand) or x != 0 (unsigned operand), and 0 otherwise.
  ;; Introduced only by the optimizer's bit-length loop idiom (BITLEN).
  (BitLength))

(defenum CompilerIrMaskBinOp
  (And)
  (Or))

(defenum CompilerIrVectorReduceOp
  (Sum)
  (Min)
  (Max)
  (LastLane))

(defenum CompilerIrVectorPrefixOp
  (Sum)
  (Min)
  (Max)
  (All)
  (Any)
  (SplatLast))

(defenum CompilerIrMaskReduceOp
  (All)
  (Any))

;; Parsed symbols use their parser ID directly; synthesized/structural symbols
;; receive one generated ID whose pool entry owns the display spelling. Most IR
;; still stores that raw i64, avoiding a heap object for every name occurrence.
;; Typed boundaries use this one-word handle so packed structural keys and
;; missing-value sentinels cannot be rendered accidentally.
;;
;; The one-word representation is pinned by
;; `compiler-backend-source-span-symbol-provenance-ok?` in
;; `compiler_backend_tests.tl`, not here: `size-of` needs a `(type T)`
;; literal. Layout assertions for compiler types still belong in the
;; test-only modules outside `main.tl`'s closure: a literal anywhere in the
;; compiled program forces the tens-of-MB CTFE reflection/layout metadata
;; build for the whole compile (#5872, #5875).
(defstruct CompilerIrSymbolId
  (value i64))

(define (compiler-ir-symbol-id-size) : i64
  (comptime (size-of (type CompilerIrSymbolId))))

(define (compiler-ir-symbol-typed-id [symbol : i64]) : CompilerIrSymbolId
  (CompilerIrSymbolId symbol))

(define (compiler-ir-symbol-id-value [symbol : CompilerIrSymbolId]) : i64
  symbol.value)

(define (compiler-ir-symbol-id-eq?
  [left : CompilerIrSymbolId]
  [right : CompilerIrSymbolId]) : bool
  (= (compiler-ir-symbol-id-value left) (compiler-ir-symbol-id-value right)))

(define (compiler-ir-symbol-id-text [symbol : CompilerIrSymbolId]) : String
  (compiler-ir-symbol-text (compiler-ir-symbol-id-value symbol)))

(define (compiler-ir-symbol-id [symbol : i64]) : i64
  symbol)

;: Render a symbol id. This is the one choke point every emission and
;: diagnostic path goes through, so it is where the two symbol id spaces meet:
;: ids the IR's own derived-symbol table minted (see `compiler-ir-symbol` below)
;: render from that table, while only active renderable ids reach the front-end
;: pool. Ids outside both -- future compact handles the current pool has not
;: allocated, other tagged compiler identities, negative sentinels, and the
;: unallocated tail of the IR domain -- render as the empty string rather than
;: aborting, matching
;: `compiler-ir-label-text`: diagnostics reach this path with whatever the IR
;: happens to hold.
(define (compiler-ir-symbol-text [symbol : i64]) : String
  (cond
    [(< symbol 0) ""]
    [(compiler-ir-symbol-owned? symbol)
      (compiler-ir-array-shared-view
        compiler-ir-symbol-slots
        (compiler-ir-symbol-slot-unchecked symbol))]
    [(ci.intern-renderable-id? symbol) (ci.intern-str symbol)]
    [else ""]))

(define (compiler-ir-symbol-eq? [left : i64] [right : i64]) : bool
  (= left right))

(define (compiler-ir-symbol-clone [symbol : i64]) : i64
  symbol)

(define (compiler-ir-test-symbol [name : String]) : i64
  (compiler-ir-symbol name))

;; Block labels are interned, but into a table the IR owns rather than into the
;; front end's `intern` pool. That pool is fixed-size, sized for source
;; identifiers, and aborts when generated names exhaust it; a whole-program
;; self-compile creates far more block labels than that. This table grows, so
;; the id space is bounded by the labels actually created (refs #5718).
;;
;; The IR stores the id, not the spelling: identity is an integer compare and a
;; CFG map is integer-keyed, which is what the optimizer, register allocator and
;; backend want. Only emission and diagnostics ask for the text back. `-1` is
;; the absent label, matching the symbol family's negative-id contract.
;;
;; Storage (#8409). Each spelling is copied once, into the label arena below,
;; which is never released: `compiler-ir-label-text` hands out its descriptors.
;; Everything that grows lives in one generation arena instead: `slots`, the
;; descriptor of every id, and `index`, an open-addressing table of ids keyed by
;; the spelling's hash and compared against `slots`. Growing both builds the
;; replacement in a fresh arena, publishes it, then destroys the previous
;; generation, so only the current one is live. Nothing holds a generation's
;; arrays across a call: readers load the globals on every access.
(define compiler-ir-label-slots : (__tl_dyn-array String)
  (__tl_make-array String 0))

;; Twice the capacity of `slots`, so it is at most half full; -1 is empty.
(define compiler-ir-label-index : (__tl_dyn-array i64)
  (__tl_make-array i64 0))
(define compiler-ir-label-count : i64
  0)
(define compiler-ir-label-seeded : bool
  false)
(define compiler-ir-label-generation-arena-handle : i64
  0)

(define (compiler-ir-label-generation-arena-handle-value) : i64
  compiler-ir-label-generation-arena-handle)

;; A generation in its own arena: `capacity` slots holding the current ids'
;; descriptors, and an index over them.
(define (compiler-ir-label-generation-install! [capacity : i64]) : unit
  (let
    [retired : i64 compiler-ir-label-generation-arena-handle]
    [generation : i64 (arena.tl_arena_make)]
    (in-arena
      (unsafe
        (arena.from-raw-handle generation))
      (let
        [slots : (__tl_dyn-array String) (__tl_make-array String capacity)]
        [index : (__tl_dyn-array i64) (__tl_make-array i64 (* 2 capacity))]
        [position : i64 0]
        (while (< position (array-length index))
          (set! (array-ref index position) -1)
          (+= position 1))
        (for [id (iterator.range 0 compiler-ir-label-count)]
          (let
            [text : String
              (compiler-ir-array-shared-view compiler-ir-label-slots id)]
            (set!
              (array-ref slots id)
              (owned_view.compiler-owned-shared-view text))
            ;; Spellings are distinct, so each id takes the first empty
            ;; position of its probe sequence.
            (set! position (compiler-ir-label-home (& text) (& index)))
            (while (>= (array-ref index position) 0)
              (set!
                position
                (bit-and (+ position 1) (- (array-length index) 1))))
            (set! (array-ref index position) id)))
        (set! compiler-ir-label-slots slots)
        (set! compiler-ir-label-index index)))
    (set! compiler-ir-label-generation-arena-handle generation)
    (if (= retired 0)
      unit
      (unsafe
        (arena.tl_arena_destroy retired)))))

;; `name`'s first probe position in `index`, whose length is a power of two.
(define (compiler-ir-label-home
  [name : (& name str)]
  [index : (& index (__tl_dyn-array i64))]) : i64
  (let
    [hash : i64 (hash.string-key name)]
    (bit-and (bit-xor hash (shr hash 15)) (- (array-length index) 1))))

;; The index position holding `name`'s id, or the empty position where it
;; would go.
(define (compiler-ir-label-position [name : (& name str)]) : i64
  (let
    [mask : i64 (- (array-length compiler-ir-label-index) 1)]
    [position : i64 (compiler-ir-label-home name (& compiler-ir-label-index))]
    [found : bool false]
    (while (not found)
      (let
        [id : i64 (array-ref compiler-ir-label-index position)]
        (if (< id 0)
          (set! found true)
          (let
            [text : String
              (compiler-ir-array-shared-view compiler-ir-label-slots id)]
            (if (string.eq (& text) name)
              (set! found true)
              (set! position (bit-and (+ position 1) mask)))))))
    position))

;; The spellings outlive every lowering/optimizer scratch arena and every intern
;; floor reset -- an id handed to the backend must still render -- so they are
;; bound in a dedicated arena that is created once and only grows. This follows
;; CONTRIBUTING.md's full-lifetime compiler arena ownership rule.
(define compiler-ir-label-arena-handle : i64
  0)

(define (compiler-ir-label-arena-handle-value) : i64
  compiler-ir-label-arena-handle)

(define (compiler-ir-label-arena) : i64
  (if (= compiler-ir-label-arena-handle 0)
    (set! compiler-ir-label-arena-handle (arena.tl_arena_make))
    unit)
  compiler-ir-label-arena-handle)

(define (compiler-ir-label-seed!) : unit
  (unless
    compiler-ir-label-seeded
    (set! compiler-ir-label-count 0)
    (compiler-ir-label-generation-install! 1024)
    (set! compiler-ir-label-seeded true)))

(define (compiler-ir-label [name : (& str)]) : i64
  (compiler-ir-label-seed!)
  (compiler-ir-label-lookup name))

(define (compiler-ir-label-lookup [name : (& str)]) : i64
  (let
    [position : i64 (compiler-ir-label-position name)]
    [existing : i64 (array-ref compiler-ir-label-index position)]
    (if (>= existing 0)
      existing
      (let
        [id : i64 compiler-ir-label-count]
        (unless
          (< id (array-length compiler-ir-label-slots))
          (compiler-ir-label-generation-install!
            (* 2 (array-length compiler-ir-label-slots)))
          (set! position (compiler-ir-label-position name)))
        (set!
          (array-ref compiler-ir-label-slots id)
          (in-arena
            (unsafe
              (arena.from-raw-handle (compiler-ir-label-arena)))
            (string.copy name)))
        (set! (array-ref compiler-ir-label-index position) id)
        (set! compiler-ir-label-count (+ id 1))
        id))))

;: The id `name` already has, or -1 when it was never interned. Unlike
;: `compiler-ir-label` this never creates an id: a query that asks about a
;: spelling the program may not contain must not grow the table, because ids
;: are dense in [0, count) and side tables are sized from
;: `compiler-ir-label-count-value` before the query runs.
(define (compiler-ir-label-existing [name : (& str)]) : i64
  (if (not compiler-ir-label-seeded)
    -1
    (array-ref compiler-ir-label-index (compiler-ir-label-position name))))

;: Number of distinct labels interned so far. Ids are dense in [0, count),
;: so a side table indexed by label id needs exactly this many slots.
(define (compiler-ir-label-count-value) : i64
  compiler-ir-label-count)

(define (compiler-ir-label-text [label : i64]) : String
  (if (or (< label 0) (>= label compiler-ir-label-count))
    ""
    (compiler-ir-array-shared-view compiler-ir-label-slots label)))

(define (compiler-ir-label-none) : i64
  -1)

(define (compiler-ir-label-some? [label : i64]) : bool
  (>= label 0))

;; Derived symbols -- the `<module>/<name>` and `<path>::<module>/<name>`
;; logical spellings lowering mints for every function, global and call target
;; whose identity is not a parsed source symbol -- are interned into a table the
;; IR owns rather than into the front end's `intern` pool, for exactly the reason
;; block labels are (above): derived spellings are the bulk of a whole-program
;; self-compile's generated names. This table grows, so the id space is bounded
;; by the symbols actually created (refs #6293).
;;
;; Ids are `compiler-ir-symbol-base + dense-index`, placed in the fixed positive
;; domain [2*2^32, 3*2^32). This stays disjoint from the complete compact
;; `InternId(u32)` space rather than merely today's intern capacity, from the
;; cfg-key domain reserved by compiler_intern, from negative sentinels, and from
;; session structural records beginning at 2^62. The dense 32-bit payload
;; remains a single word, is independent of every pool resize, and leaves
;; headroom for optimizer-local small-field packing of a symbol identity.
;;
;; Two invariants this table owns:
;;
;; * Sole spelling authority. This table owns the spelling of every symbol it
;;   mints. The first-writer-wins `intern-composite-rendered-name` cache is
;;   neither consulted nor written on this path; that cache stays exclusively
;;   `ast-nominal-name-id-display`'s.
;; * Definition and call sites agree by construction. The key is the full
;;   display string, exactly as `intern-generated-canonical-name` keyed it, so
;;   two renders of one spelling return the same id no matter which call site
;;   produced it or how its components were split -- which is why emitted
;;   spellings stay byte-identical.
;;
;; What the table does not own is a spelling the intern pool's canonical
;; generated namespace already holds. That namespace is shared: a runtime name
;; like `tl_arena_current` is minted there at parse start and the backend then
;; decides "the runtime provides this" by comparing ids, so a derived symbol
;; spelled the same has to *be* that id. `compiler-ir-symbol-lookup` therefore
;; defers to an existing canonical generated id before minting one of its own.
(define (compiler-ir-symbol-base) : i64
  (ci.intern-ir-symbol-domain-base))

(define (compiler-ir-symbol-domain? [symbol : i64]) : bool
  (and
    (>= symbol (compiler-ir-symbol-base))
    (< symbol (ci.intern-ir-symbol-domain-limit))))

;; Capacity-independent raw encoding used by the table's mint path and by
;; namespace boundary tests. Encoding an index does not confer table ownership;
;; only the live dense prefix accepted by `compiler-ir-symbol-owned?` may index
;; the spelling table.
(define (compiler-ir-symbol-domain-id-for-index [index : i64]) : i64
  (if (or (< index 0) (>= index (ci.intern-compiler-identity-domain-width)))
    (ci.intern-compiler-identity-domain-overflow-abort)
    (+ (compiler-ir-symbol-base) index)))

(defmacro (compiler-ir-symbol-slot-unchecked [symbol : Expr]) : i64
  `(- ,symbol (compiler-ir-symbol-base)))

(define compiler-ir-symbol-slots : (__tl_dyn-array String)
  (__tl_make-array String 1024))
(define compiler-ir-symbol-count : i64
  0)
(define compiler-ir-symbol-ids : ir_label_map.Map
  (ir_label_map.with-capacity 2048))
(define compiler-ir-symbol-seeded : bool
  false)

(define (compiler-ir-symbol-grow!) : unit
  (let
    [old-len : i64 (array-length compiler-ir-symbol-slots)]
    [next : (__tl_dyn-array String) (__tl_make-array String (* old-len 2))]
    (for [index (iterator.range 0 old-len)]
      (set!
        (array-ref next index)
        (owned_view.compiler-owned-element-view compiler-ir-symbol-slots index)))
    (set! compiler-ir-symbol-slots next)))

;; Same arena rationale as the label table above: a symbol id handed to the
;; backend must still render after every lowering/optimizer scratch arena is
;; dropped and after every intern floor reset, so the slots, the map and the
;; copies of the spellings live in a dedicated arena created once that only
;; grows.
(define compiler-ir-symbol-arena-handle : i64
  0)

(define (compiler-ir-symbol-arena-handle-value) : i64
  compiler-ir-symbol-arena-handle)

(define (compiler-ir-symbol-arena) : i64
  (if (= compiler-ir-symbol-arena-handle 0)
    (set! compiler-ir-symbol-arena-handle (arena.tl_arena_make))
    unit)
  compiler-ir-symbol-arena-handle)

(define (compiler-ir-symbol-seed!) : unit
  (if compiler-ir-symbol-seeded
    unit
    (let
      [previous-arena : i64 (arena.tl_arena_current)]
      (unsafe
        (arena.tl_arena_set (compiler-ir-symbol-arena)))
      (set! compiler-ir-symbol-slots (__tl_make-array String 1024))
      (set! compiler-ir-symbol-ids (ir_label_map.with-capacity 2048))
      (set! compiler-ir-symbol-count 0)
      (set! compiler-ir-symbol-seeded true)
      (unsafe
        (arena.tl_arena_set previous-arena)))))

(define (compiler-ir-symbol [name : String]) : i64
  (compiler-ir-symbol-seed!)
  (compiler-ir-symbol-lookup name))

;; Resolution order, and the reason for it: this table's own answer first, so a
;; spelling it has already answered for never changes id; then the intern pool's
;; canonical generated namespace, so a spelling that namespace already owns --
;; every runtime and builtin name, minted at parse start, and every string
;; literal -- keeps the id the rest of the compiler compares against; only then
;; a fresh id of this table's own. Deferring is not memoized: the pool is
;; re-seeded on every intern reset, and the probe re-reads whatever the live
;; pool says.
(define (compiler-ir-symbol-lookup [name : String]) : i64
  (match (ir_label_map.get
    (& compiler-ir-symbol-ids)
    (compiler-ir-global-shared-view name))
    [(LookupFound id) id]
    [(LookupMissing)
      (let
        [pooled : i64
          (ci.intern-generated-canonical-name-existing
            (compiler-ir-global-shared-view name))]
        (if (>= pooled 0)
          pooled
          (compiler-ir-symbol-mint! (& name))))]))

(define (compiler-ir-symbol-mint! [name : (& str)]) : i64
  (let
    [index : i64 compiler-ir-symbol-count]
    [id : i64 (compiler-ir-symbol-domain-id-for-index index)]
    [previous-arena : i64 (arena.tl_arena_current)]
    (unsafe
      (arena.tl_arena_set (compiler-ir-symbol-arena)))
    (if (< index (array-length compiler-ir-symbol-slots))
      unit
      (compiler-ir-symbol-grow!))
    (let
      [owned : String (string.copy name)]
      (set! (array-ref compiler-ir-symbol-slots index) owned)
      (ir_label_map.insert-ref!
        (&mut compiler-ir-symbol-ids)
        (string.copy (& (array-ref compiler-ir-symbol-slots index)))
        id))
    (set! compiler-ir-symbol-count (+ index 1))
    (unsafe
      (arena.tl_arena_set previous-arena))
    id))

;: Number of distinct derived symbols interned so far. Dense indices cover
;: [0, count), so a side table indexed by derived symbol needs this many slots.
(define (compiler-ir-symbol-count-value) : i64
  compiler-ir-symbol-count)

;: True for the ids this table minted, and only those. Domain membership alone
;: is insufficient: the unallocated payload tail must never index the table.
(define (compiler-ir-symbol-owned? [symbol : i64]) : bool
  (and
    (compiler-ir-symbol-domain? symbol)
    (< (compiler-ir-symbol-slot-unchecked symbol) compiler-ir-symbol-count)))

;; Variants 0..4 (`Var`, `Global`, `GlobalAddr`, `Function`, `RuntimeGlobal`)
;; are kept contiguous and aligned with `CompilerIrUseKind` tags 0..4 so
;; hot operand-use checks avoid multi-branch tag chains. Rare string-literal
;; payloads are boxed so `CompilerIrValue` stays 16 B instead of 24 B.
(defenum CompilerIrValue
  (Var i64)
  (Global i64)
  (GlobalAddr i64)
  (Function i64)
  ;; Runtime-initialized globals name their hidden initializer explicitly.
  (RuntimeGlobal i64)
  (I64 i64)
  (F64 u64)
  (Bool bool)
  (Char char)
  (String (Box String))
  ;; Static 16-byte `{data_ptr, len}` descriptor emitted in `.rodata` (or
  ;; `.data.rel.ro` under PIC) ONLY for borrowed string literals `(& "lit")`.
  (StrDesc (Box String))
  (Bytes (Box String))
  (Unit)
  ;; A global initializer only: a compile-time-constant fixed array, of
  ;; scalars or of nested constant aggregates, as its exact inline bytes (#8369). The global's
  ;; cell points at its own writable copy of the bytes. The payload layout is
  ;; read by `compiler-ir-static-data-size` and `compiler-ir-static-data-relocs`.
  (StaticArray (Box String)))

;; A non-empty string literal inside a `StaticArray` value: its `{data, len}`
;; pair starts at `offset`, whose data word is the literal's address.
(defstruct CompilerIrStaticDataReloc
  (offset i64)
  (text String))

;; A `StaticArray` payload is the value's inline bytes (zero where a string's
;; data word goes), then one record per non-empty string literal in ascending
;; offset order -- its 8-byte offset, 8-byte text length and text -- and last
;; the inline byte count as 8 bytes. All numbers are little-endian.
(define (compiler-ir-static-data-word [payload : (& str)] [at : i64]) : i64
  (let
    [word : i64 0]
    (for [byte (iterator.range 0 8)]
      (set!
        word
        (bit-or
          word
          (shl (cast (string.string-ref payload (+ at byte)) : i64) (* 8 byte)))))
    word))

(define (compiler-ir-static-data-size [payload : (& str)]) : i64
  (compiler-ir-static-data-word payload (- (string.string-length payload) 8)))

(define (compiler-ir-static-data-relocs [payload : (& str)]) : (__tl_dyn-array
    CompilerIrStaticDataReloc)
  (let
    [end : i64 (- (string.string-length payload) 8)]
    [at : i64 (compiler-ir-static-data-size payload)]
    [count : i64 0]
    (while (< at end)
      (+= count 1)
      (+= at (+ 16 (compiler-ir-static-data-word payload (+ at 8)))))
    (let
      [relocs : (__tl_dyn-array CompilerIrStaticDataReloc)
        (__tl_make-array CompilerIrStaticDataReloc count)]
      (set! at (compiler-ir-static-data-size payload))
      (for [index (iterator.range 0 count)]
        (let
          [length : i64 (compiler-ir-static-data-word payload (+ at 8))]
          (set!
            (array-ref relocs index)
            (CompilerIrStaticDataReloc
              (compiler-ir-static-data-word payload at)
              (string.substring payload (+ at 16) length)))
          (+= at (+ 16 length))))
      relocs)))

(defenum CompilerIrMaybeValue
  (No)
  (Some CompilerIrValue))

(defstruct CompilerIrValueSeq
  (slots (__tl_dyn-array CompilerIrValue))
  (len i64))

(defstruct CompilerIrCallArgsTwo
  (first CompilerIrValue)
  (second CompilerIrValue))

(defenum CompilerIrCallArgs
  (Nil)
  (One CompilerIrValue)
  (Two (Box CompilerIrCallArgsTwo))
  (Array (__tl_dyn-array CompilerIrValue))
  ;; Assertion that this argument is the hidden output range. Consumers must
  ;; prove storage provenance and match the current callee ABI before treating
  ;; it as a call-scoped borrow or the result as its alias.
  (Sret (__tl_dyn-array CompilerIrValue) i64))

(define (compiler-ir-call-args-two
  [first : CompilerIrValue]
  [second : CompilerIrValue]) : CompilerIrCallArgs
  (Two (box (CompilerIrCallArgsTwo first second))))

(defenum CompilerIrSpmdBackend
  (Scalar)
  (Sse2)
  (Avx2)
  (Avx512))

(defenum CompilerIrSpmdValueClass
  (Uniform)
  (Varying)
  (Mask))

(defenum CompilerIrSpmdCallArg
  (Arg CompilerIrSpmdValueClass CompilerIrValue ast.AstType))

(defstruct CompilerIrSpmdCallArgSeq
  (slots (__tl_dyn-array CompilerIrSpmdCallArg))
  (len i64))

(defstruct CompilerIrSpmdCallArgBuilder
  (slots (__tl_dyn-array CompilerIrSpmdCallArg))
  (len i64))

;; Storage and sequence constructors for the macro templates in this file. A
;; template names nothing of this module by type: a module-qualified type
;; (`compiler_ir_types.CompilerIrValueSeq`) does not resolve when this module
;; is the compilation root, and an unqualified one does not resolve where the
;; macro expands in another module.
(define (compiler-ir-value-storage [count : i64]) : (__tl_dyn-array
    CompilerIrValue)
  (__tl_make-array CompilerIrValue count))

(define (compiler-ir-spmd-call-arg-storage [count : i64]) : (__tl_dyn-array
    CompilerIrSpmdCallArg)
  (__tl_make-array CompilerIrSpmdCallArg count))

(define (compiler-ir-phi-input-storage [count : i64]) : (__tl_dyn-array
    CompilerIrPhiInput)
  (__tl_make-array CompilerIrPhiInput count))

(define (compiler-ir-switch-case-storage [count : i64]) : (__tl_dyn-array
    CompilerIrSwitchCase)
  (__tl_make-array CompilerIrSwitchCase count))

(define (compiler-ir-c-abi-return-slot-storage [count : i64]) : (__tl_dyn-array
    CompilerIrCAbiReturnSlot)
  (__tl_make-array CompilerIrCAbiReturnSlot count))

(define (compiler-ir-value-seq-of
  [slots : (__tl_dyn-array CompilerIrValue)]
  [len : i64]) : CompilerIrValueSeq
  (CompilerIrValueSeq slots len))

(define (compiler-ir-spmd-call-arg-seq-of
  [slots : (__tl_dyn-array CompilerIrSpmdCallArg)]
  [len : i64]) : CompilerIrSpmdCallArgSeq
  (CompilerIrSpmdCallArgSeq slots len))

(define (compiler-ir-switch-case-seq-of
  [slots : (__tl_dyn-array CompilerIrSwitchCase)]
  [len : i64]) : CompilerIrSwitchCaseSeq
  (CompilerIrSwitchCaseSeq slots len))

(define (compiler-ir-c-abi-return-slot-seq-of
  [slots : (__tl_dyn-array CompilerIrCAbiReturnSlot)]
  [len : i64]) : CompilerIrCAbiReturnSlotSeq
  (CompilerIrCAbiReturnSlotSeq slots len))

(define (compiler-ir-phi-input-seq-of
  [slots : (__tl_dyn-array CompilerIrPhiInput)]
  [start : i64]
  [len : i64]) : CompilerIrPhiInputSeq
  (CompilerIrPhiInputSeq slots start len))

(define (compiler-ir-phi-input-of [value : CompilerIrValue] [label : i64]) : CompilerIrPhiInput
  (CompilerIrPhiInput value label))

;; Shape-preserving call-operand traversal belongs to the IR representation.
;; These macros emit direct calls to a pass-owned value mapper/visitor, avoiding
;; a capturing closure or an indirect call per operand. Extra context
;; expressions are passed before the visited value. Compact call-argument
;; forms remain compact; Array and Sret allocate only replacement storage.
;; Sret mapping preserves the call-scoped hidden return argument index.
;; Representation-sensitive operations intentionally stay explicit: positional
;; lookup/ABI indexing, lockstep comparison, first-error or first-hit traversal,
;; shape conversion, and folds that thread persistent owners. Using this visit
;; boundary for those would discard an index/early exit or need a separate
;; contract for transferring the accumulator owner between callbacks.
(defmacro (compiler-ir-value-seq-map
  [values : Expr]
  [mapper : Expr]
  [contexts : Expr ...]) : CompilerIrValueSeq
  `(let
    [value-seq ,values]
    [count : i64 value-seq.len]
    [source value-seq.slots]
    [out (compiler-ir-value-storage count)]
    [index : i64 0]
    (while (< index count)
      (set!
        (array-ref out index)
        (,mapper
          ,@contexts
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data source) index)))))
      (set! index (+ index 1)))
    (compiler-ir-value-seq-of out count)))

(defmacro (compiler-ir-value-seq-visit
  [values : Expr]
  [visitor : Expr]
  [contexts : Expr ...]) : unit
  `(let
    [value-seq ,values]
    [count : i64 value-seq.len]
    [source value-seq.slots]
    [index : i64 0]
    (while (< index count)
      (,visitor
        ,@contexts
        (unsafe
          (ptr-read (ptr-offset (__tl_array-data source) index))))
      (set! index (+ index 1)))))

(defmacro (compiler-ir-call-args-map
  [args : Expr]
  [mapper : Expr]
  [contexts : Expr ...]) : CompilerIrCallArgs
  `(let
    [call-args ,args]
    (match call-args
      [(compiler_ir_types.CompilerIrCallArgs.Nil)
        (compiler_ir_types.CompilerIrCallArgs.Nil)]
      [(compiler_ir_types.CompilerIrCallArgs.One value)
        (compiler_ir_types.CompilerIrCallArgs.One (,mapper ,@contexts value))]
      [(compiler_ir_types.CompilerIrCallArgs.Two pair-box)
        (let
          [pair (compiler-ir-box-shared-view pair-box)]
          (compiler-ir-call-args-two
            (,mapper ,@contexts pair.first)
            (,mapper ,@contexts pair.second)))]
      [(compiler_ir_types.CompilerIrCallArgs.Array values)
        (let
          [count : i64 (array-length values)]
          [out (compiler-ir-value-storage count)]
          [index : i64 0]
          (while (< index count)
            (set!
              (array-ref out index)
              (,mapper
                ,@contexts
                (unsafe
                  (ptr-read (ptr-offset (__tl_array-data values) index)))))
            (set! index (+ index 1)))
          (compiler_ir_types.CompilerIrCallArgs.Array out))]
      [(compiler_ir_types.CompilerIrCallArgs.Sret values sret-index)
        (let
          [count : i64 (array-length values)]
          [out (compiler-ir-value-storage count)]
          [index : i64 0]
          (while (< index count)
            (set!
              (array-ref out index)
              (,mapper
                ,@contexts
                (unsafe
                  (ptr-read (ptr-offset (__tl_array-data values) index)))))
            (set! index (+ index 1)))
          (compiler_ir_types.CompilerIrCallArgs.Sret out sret-index))])))

(defmacro (compiler-ir-call-args-visit
  [args : Expr]
  [visitor : Expr]
  [contexts : Expr ...]) : unit
  `(let
    [call-args ,args]
    (match call-args
      [(compiler_ir_types.CompilerIrCallArgs.Nil) unit]
      [(compiler_ir_types.CompilerIrCallArgs.One value)
        (,visitor ,@contexts value)]
      [(compiler_ir_types.CompilerIrCallArgs.Two pair-box)
        (let
          [pair (compiler-ir-box-shared-view pair-box)]
          (,visitor ,@contexts pair.first)
          (,visitor ,@contexts pair.second))]
      [(or (compiler_ir_types.CompilerIrCallArgs.Array values)
           (compiler_ir_types.CompilerIrCallArgs.Sret values _))
        (let
          [count : i64 (array-length values)]
          [index : i64 0]
          (while (< index count)
            (,visitor
              ,@contexts
              (unsafe
                (ptr-read (ptr-offset (__tl_array-data values) index))))
            (set! index (+ index 1))))])))

;; SPMD mapping changes only each value. The IR-owned mechanics preserve the
;; value class and type metadata, visit exactly logical [0, len), and allocate
;; one exact-size result array. The mapper and visitor receive extra contexts
;; followed by class and value.
(defmacro (compiler-ir-spmd-call-args-map
  [args : Expr]
  [mapper : Expr]
  [contexts : Expr ...]) : CompilerIrSpmdCallArgSeq
  `(let
    [spmd-args ,args]
    [count : i64 spmd-args.len]
    [source spmd-args.slots]
    [out (compiler-ir-spmd-call-arg-storage count)]
    [index : i64 0]
    (while (< index count)
      (match (unsafe
        (ptr-read (ptr-offset (__tl_array-data source) index)))
        [(compiler_ir_types.CompilerIrSpmdCallArg.Arg class value ty)
          (set!
            (array-ref out index)
            (compiler_ir_types.CompilerIrSpmdCallArg.Arg
              class
              (,mapper ,@contexts class value)
              ty))])
      (set! index (+ index 1)))
    (compiler-ir-spmd-call-arg-seq-of out count)))

(defmacro (compiler-ir-spmd-call-args-visit
  [args : Expr]
  [visitor : Expr]
  [contexts : Expr ...]) : unit
  `(let
    [spmd-args ,args]
    [count : i64 spmd-args.len]
    [source spmd-args.slots]
    [index : i64 0]
    (while (< index count)
      (match (unsafe
        (ptr-read (ptr-offset (__tl_array-data source) index)))
        [(compiler_ir_types.CompilerIrSpmdCallArg.Arg class value _)
          (,visitor ,@contexts class value)])
      (set! index (+ index 1)))))

(defenum CompilerIrSpmdCallResult
  (Unit)
  (Value i64 CompilerIrSpmdValueClass ast.AstType))

(defenum CompilerIrCAbiReturnSlot
  (Slot ast.AstType i64))

(defstruct CompilerIrCAbiReturnSlotSeq
  (slots (__tl_dyn-array CompilerIrCAbiReturnSlot))
  (len i64))

(defstruct CompilerIrPhiInput
  (value CompilerIrValue)
  (label i64))

(defstruct CompilerIrPhiInputSeq
  (slots (__tl_dyn-array CompilerIrPhiInput))
  (start i64)
  (len i64))

(defenum CompilerIrSwitchCase
  (Case i64 i64))

(defstruct CompilerIrSwitchCaseSeq
  (slots (__tl_dyn-array CompilerIrSwitchCase))
  (len i64))

(defstruct CompilerIrSwitchCaseBuilder
  (slots (__tl_dyn-array CompilerIrSwitchCase))
  (len i64))

(defstruct CompilerIrInstrVectorBinOpPayload
  (dst i64)
  (op CompilerIrBinOp)
  (lhs CompilerIrValue)
  (rhs CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrVectorUnOpPayload
  (dst i64)
  (op CompilerIrUnOp)
  (src CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrVectorPrefixPayload
  (dst i64)
  (op CompilerIrVectorPrefixOp)
  (src CompilerIrValue)
  (carry CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrVectorComparePayload
  (dst i64)
  (op CompilerIrBinOp)
  (lhs CompilerIrValue)
  (rhs CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrSelectPayload
  (dst i64)
  (mask CompilerIrValue)
  (on-true CompilerIrValue)
  (on-false CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrVectorStorePayload
  (base CompilerIrValue)
  (index CompilerIrValue)
  (value CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrPredicatedStorePayload
  (base CompilerIrValue)
  (index CompilerIrValue)
  (value CompilerIrValue)
  (mask CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrPredicatedLoadPayload
  (dst i64)
  (base CompilerIrValue)
  (index CompilerIrValue)
  (mask CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

;; A checked SPMD gather. The lowering has already validated every logical
;; index, in lane order, before this instruction is emitted. Direct indexes
;; load a contiguous i64 vector from `index-base` starting at `index`. When
;; `lane-offset` is true, the loaded values are offsets and the backend adds
;; the logical foreach lanes starting at `index`. `base` is the gathered
;; element data pointer.
(defstruct CompilerIrInstrGatherLoadPayload
  (dst i64)
  (base CompilerIrValue)
  (index-base CompilerIrValue)
  (index CompilerIrValue)
  (lane-offset bool)
  (lanes i64)
  (ty ast.AstType))

;; A checked intra-gang permutation. `selector-low` contains the first
;; min(lanes, selector vector width) i64 source-lane indexes and
;; `selector-high` contains the remaining indexes for 32-bit lane shapes.
;; The backend validates selectors for active destination lanes in logical
;; lane order before issuing the native permutation. `active-lanes` is the
;; current gang size, which is less than `lanes` for a tail gang.
(defstruct CompilerIrInstrVectorShufflePayload
  (dst i64)
  (source CompilerIrValue)
  (selector-low CompilerIrValue)
  (selector-high CompilerIrMaybeValue)
  (active-lanes CompilerIrValue)
  (lanes i64)
  (ty ast.AstType))

(defstruct CompilerIrInstrCallIndirectPayload
  (dst i64)
  (callee CompilerIrValue)
  (args CompilerIrCallArgs)
  (ty ast.AstType))

(defstruct CompilerIrInstrCallIndirectCPayload
  (dst i64)
  (callee CompilerIrValue)
  (args CompilerIrCallArgs)
  (ty ast.AstType))

(defstruct CompilerIrInstrCallCAbiStoreResultPayload
  (base CompilerIrValue)
  (name i64)
  (args CompilerIrCallArgs)
  (slots CompilerIrCAbiReturnSlotSeq))

(defstruct CompilerIrInstrCallIndirectCAbiStoreResultPayload
  (base CompilerIrValue)
  (callee CompilerIrValue)
  (args CompilerIrCallArgs)
  (slots CompilerIrCAbiReturnSlotSeq))

;; The imported descriptor owns a snapshot of the selected, checked TLCI row;
;; none of its fields is a mapped-image address or loader registry handle.
(defstruct CompilerIrImportedSpmdCall
  (package-owner String)
  (package-version String)
  (canonical-helper String)
  (signature String)
  (abi String)
  (backend String)
  (lanes i64)
  (args String)
  (result String)
  (index-param i64)
  (link-symbol String))

;; Same-program private SPMD helper ABI (#7405). Lowering records these facts
;; once, when it builds a generated scalar, AVX2, or AVX-512 helper, and attaches
;; one structurally equal copy to the helper (`CompilerIrFunctionAbi.SpmdPrivate`)
;; and one to every same-program `SpmdCall` that targets it
;; (`CompilerIrSpmdCallOrigin.Private`). The record is immutable facts only: no
;; per-call values, source AST, loader or TLCI state, or backend placement. It
;; is versioned separately from the imported catalog's serialized
;; `spmd-call-v1` row, and consumers read roles from it instead of from
;; generated helper or parameter spellings.
(defenum CompilerIrSpmdPrivateAbiSchema
  (V1))

;; Role of one physical helper parameter. `Source` is declared source parameter
;; `ordinal`, with the value class and source type the caller's argument has;
;; the physical (register storage) type is recorded beside the role.
;; `IndexBase` is the hidden uniform i64 logical-index base appended when the
;; helper cannot recover the index from one of its varying source parameters.
(defenum CompilerIrSpmdPrivateParamRole
  (ActiveMask)
  (Source i64 CompilerIrSpmdValueClass ast.AstType)
  (IndexBase))

;; One physical parameter: its ordinal in the helper signature, role, and
;; physical type. A descriptor lists every physical parameter in signature
;; order, so the ordinal of slot `i` is `i`; it is stored so that order is
;; checked rather than assumed.
(defenum CompilerIrSpmdPrivateParam
  (Param i64 CompilerIrSpmdPrivateParamRole ast.AstType))

(defstruct CompilerIrSpmdPrivateParamSeq
  (slots (__tl_dyn-array CompilerIrSpmdPrivateParam))
  (len i64))

;; How the helper recovers its logical lane indexes. `ReuseSource` names the
;; varying source parameter (by source ordinal) whose lanes already are the
;; indexes; `Appended` names the physical ordinal of the `IndexBase`
;; parameter. Scalar helpers run one lane and never recover an index.
(defenum CompilerIrSpmdPrivateIndex
  (None)
  (ReuseSource i64)
  (Appended i64))

;; The helper result: its class and source type. `Mask` is a varying bool; a
;; uniform result is returned once, not per lane.
(defenum CompilerIrSpmdPrivateResult
  (Unit)
  (Value CompilerIrSpmdValueClass ast.AstType))

(defstruct CompilerIrSpmdPrivateAbi
  (schema CompilerIrSpmdPrivateAbiSchema)
  (callee i64)
  (backend CompilerIrSpmdBackend)
  (lanes i64)
  (params CompilerIrSpmdPrivateParamSeq)
  (index CompilerIrSpmdPrivateIndex)
  (result CompilerIrSpmdPrivateResult))

;; Return-storage declarations are part of a signature, not a permission on a
;; call operand. Lowering records the same checked layout and physical
;; parameter classification that it uses to emit the function or foreign call.
;; A Sret argument remains an assertion until a consumer matches it against an
;; available declaration and proves the caller's storage extent.
(defenum CompilerIrReturnStorageConvention
  (InternalLeading)
  (SysV)
  (Win64))

(defstruct CompilerIrReturnStorageAbi
  (convention CompilerIrReturnStorageConvention)
  (index i64)
  (bytes i64)
  (alignment i64)
  (output ast.AstType)
  (physical-result ast.AstType)
  (physical-params ast.AstTypeList)
  (source-signature ast.AstType))

(defenum CompilerIrReturnStorage
  (None)
  (Some (Box CompilerIrReturnStorageAbi)))

;; ReturnStorage uses the ordinary machine calling convention with an explicit
;; hidden output parameter. SPMD helpers have their own private convention.
(defenum CompilerIrFunctionAbi
  (Ordinary)
  (ReturnStorage (Box CompilerIrReturnStorageAbi))
  (SpmdPrivate (Box CompilerIrSpmdPrivateAbi)))

(defenum CompilerIrSpmdCallOrigin
  (Private (Box CompilerIrSpmdPrivateAbi))
  (Imported (Box CompilerIrImportedSpmdCall)))

(defstruct CompilerIrInstrSpmdCallPayload
  (callee i64)
  (backend CompilerIrSpmdBackend)
  (lanes i64)
  (active-mask CompilerIrValue)
  (args CompilerIrSpmdCallArgSeq)
  (result CompilerIrSpmdCallResult)
  (origin CompilerIrSpmdCallOrigin))

;; Internal scalarized view of a source descriptor handle. This is deliberately
;; NOT an AstType: String and compatibility DynArray values remain one-word
;; pointers everywhere source types, layouts, and ABIs are classified. A value
;; created through this kind is instead seeded structurally by Pack/Word as a
;; two-GP-word register group: word0 is data_ptr and word1 is the nonnegative
;; length. Callers must materialize those words into descriptor storage before
;; crossing a source storage or ABI boundary.
(defenum CompilerIrDescriptorPairKind
  (OwnedString)
  (DynamicArray i64))

;; Variants are grouped into four contiguous categories (inline dst-defining,
;; non-defining, boxed dst-defining, and conditional-dst `SpmdCall`), with
;; oversized rare variants boxed to keep `CompilerIrInstr` at 80 bytes:
;;   0..26 : inline dst-defining variants (`dst : i64` at field 0)
;;   27..43: non-defining variants
;;   44..53: boxed dst-defining variants (`dst : i64` at field 0 of payload)
;;   54    : `SpmdCall` (conditional dst)
(defenum CompilerIrInstr
  ;; --- 0..26: inline dst-defining (`dst : i64` at field 0) ---
  (Mov i64 CompilerIrValue ast.AstType)
  (Alloc i64 ast.AstType)
  (AddrOf i64 i64 i64)
  (Gep i64 CompilerIrValue CompilerIrValue ast.AstType)
  (Load i64 CompilerIrValue ast.AstType)
  (Cast i64 CompilerIrValue ast.AstType ast.AstType)
  (Bitcast i64 CompilerIrValue ast.AstType ast.AstType)
  (BinOp i64 CompilerIrBinOp CompilerIrValue CompilerIrValue ast.AstType)
  (UnOp i64 CompilerIrUnOp CompilerIrValue ast.AstType)
  (LaneId i64 i64 ast.AstType)
  (Splat i64 CompilerIrValue i64 ast.AstType)
  (VectorReduce i64 CompilerIrVectorReduceOp CompilerIrValue i64 ast.AstType)
  (MaskBinOp i64 CompilerIrMaskBinOp CompilerIrValue CompilerIrValue i64)
  (MaskNot i64 CompilerIrValue i64)
  (MaskReduce i64 CompilerIrMaskReduceOp CompilerIrValue i64)
  (VectorLoad i64 CompilerIrValue CompilerIrValue i64 ast.AstType)
  (TailMask i64 CompilerIrValue CompilerIrValue i64)
  (EntryArgc i64)
  (EntryArgv i64)
  (EntryEnvp i64)
  (CpuId i64 CompilerIrValue CompilerIrValue i64)
  (Xgetbv i64 CompilerIrValue)
  ;; Raw Linux x86_64 syscall: dst var plus the operands (number then up to six
  ;; arguments) carried as call-args. Lowers to a `syscall` instruction.
  (Syscall i64 CompilerIrCallArgs)
  (Call i64 i64 CompilerIrCallArgs ast.AstType)
  (Phi i64 CompilerIrPhiInputSeq ast.AstType)
  ;; Multi-word register groups. A small (<=16 B) inline struct/enum whose fields
  ;; are all word-class can live in N general-purpose registers (N =
  ;; ceil(size/8)). The internal descriptor-pair capability above also uses a
  ;; two-word group while retaining its source handle type solely as provenance;
  ;; structural Pack/Word use, not source-type classification, marks that value
  ;; as a group. Pack forms `dst` from low word first and Word extracts `index`.
  ;; The allocator gives a group N adjacent homes (or an N*8-byte spill slot),
  ;; and the backend lowers the operations as register/slot word moves.
  (Pack i64 CompilerIrValueSeq ast.AstType)
  (Word i64 CompilerIrValue i64 ast.AstType)
  ;; --- 27..43: non-defining ---
  ;; Checked non-Copy move into an owned aggregate field/path. This is the
  ;; actual typed store, not a second proof-only record; raw/unsafe writes use
  ;; StorePtr and cannot establish an ownership edge.
  (StoreOwned CompilerIrValue CompilerIrValue ast.AstType)
  (StorePtr CompilerIrValue CompilerIrValue ast.AstType)
  (CopyBytes CompilerIrValue CompilerIrValue i64)
  (BoundsCheck CompilerIrValue CompilerIrValue i64)
  (VectorStore (Box CompilerIrInstrVectorStorePayload))
  (PredicatedStore (Box CompilerIrInstrPredicatedStorePayload))
  ;; System V C aggregate returns can arrive in two ABI result registers. These
  ;; instructions emit the call and immediately store those result slots into the
  ;; provided aggregate buffer, preserving the classifier's slot offsets.
  (CallCAbiStoreResult (Box CompilerIrInstrCallCAbiStoreResultPayload))
  (CallIndirectCAbiStoreResult
    (Box CompilerIrInstrCallIndirectCAbiStoreResultPayload))
  (TailCall i64 CompilerIrCallArgs ast.AstType)
  (Store i64 CompilerIrValue ast.AstType)
  (Jump i64)
  (Branch CompilerIrValue i64 i64)
  ;; A compare-chain edge produced only for an exhaustive enum match that is
  ;; eligible for dense switch formation.  It renders and executes exactly
  ;; like Branch; the distinct variant is the proof carried into the switch
  ;; former without recovering semantics from a label spelling.
  (TotalEnumBranch CompilerIrValue i64 i64)
  (Return CompilerIrMaybeValue)
  (TailCallIndirect CompilerIrValue CompilerIrCallArgs ast.AstType)
  (Switch CompilerIrValue i64 CompilerIrSwitchCaseSeq i64)
  ;; `trap-label = compiler-ir-label-none` is the optimizer's pending
  ;; exhaustive-enum proof.  The late total-switch pass materializes the final
  ;; enum case and abort block, then stores that block's explicit label here.
  ;; The ordinary default edge may subsequently point through a jump-only
  ;; preheader; backends never infer this proof from rendered label text.
  (TotalEnumSwitch CompilerIrValue i64 CompilerIrSwitchCaseSeq i64 i64)
  ;; --- 44..53: boxed dst-defining (`dst : i64` at field 0 of payload) ---
  (VectorBinOp (Box CompilerIrInstrVectorBinOpPayload))
  ;; Lane-wise unary op. Only float `Sqrt` is produced today.
  (VectorUnOp (Box CompilerIrInstrVectorUnOpPayload))
  ;; Inclusive, carry-seeded lane prefix. For associative `op`, the result
  ;; lanes are `out[0] = op(carry[lanes - 1], src[0])` and
  ;; `out[i] = op(out[i - 1], src[i])`. Sum with Unit carry is a
  ;; local prefix seeded with zero. SplatLast projects the last lane of a
  ;; local prefix into every lane and takes Unit carry.
  (VectorPrefix (Box CompilerIrInstrVectorPrefixPayload))
  (VectorCompare (Box CompilerIrInstrVectorComparePayload))
  (Select (Box CompilerIrInstrSelectPayload))
  (PredicatedLoad (Box CompilerIrInstrPredicatedLoadPayload))
  (GatherLoad (Box CompilerIrInstrGatherLoadPayload))
  (VectorShuffle (Box CompilerIrInstrVectorShufflePayload))
  (CallIndirect (Box CompilerIrInstrCallIndirectPayload))
  (CallIndirectC (Box CompilerIrInstrCallIndirectCPayload))
  ;; --- 54: conditional dst ---
  (SpmdCall (Box CompilerIrInstrSpmdCallPayload)))

(define (ir-instr-call-indirect
  [dst : i64]
  [callee : CompilerIrValue]
  [args : CompilerIrCallArgs]
  [ty : ast.AstType]) : CompilerIrInstr
  (CallIndirect (box (CompilerIrInstrCallIndirectPayload dst callee args ty))))

(define (ir-instr-call-indirect-c
  [dst : i64]
  [callee : CompilerIrValue]
  [args : CompilerIrCallArgs]
  [ty : ast.AstType]) : CompilerIrInstr
  (CallIndirectC (box (CompilerIrInstrCallIndirectCPayload dst callee args ty))))

(define (compiler-ir-descriptor-pair-handle-type
  [kind : CompilerIrDescriptorPairKind]) : ast.AstType
  (match kind
    [(OwnedString) (String)]
    [(DynamicArray elem) (DynArray elem)]))

(define (ir-instr-descriptor-pair-pack
  [dst : i64]
  [data : (& CompilerIrValue)]
  [length : (& CompilerIrValue)]
  [kind : CompilerIrDescriptorPairKind]) : CompilerIrInstr
  (Pack
    dst
    (compiler-ir-value-seq2
      (owned_view.compiler-owned-reference-shared-view data)
      (owned_view.compiler-owned-reference-shared-view length))
    (compiler-ir-descriptor-pair-handle-type kind)))

(define (ir-instr-descriptor-pair-data [dst : i64] [pair : CompilerIrValue]) : CompilerIrInstr
  (Word dst pair 0 (U64)))

(define (ir-instr-descriptor-pair-length [dst : i64] [pair : CompilerIrValue]) : CompilerIrInstr
  (Word dst pair 1 (I64)))

(define (ir-instr-vector-bin-op
  [dst : i64]
  [op : CompilerIrBinOp]
  [lhs : CompilerIrValue]
  [rhs : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (VectorBinOp
    (box (CompilerIrInstrVectorBinOpPayload dst op lhs rhs lanes ty))))

(define (ir-instr-vector-un-op
  [dst : i64]
  [op : CompilerIrUnOp]
  [src : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (VectorUnOp (box (CompilerIrInstrVectorUnOpPayload dst op src lanes ty))))

(define (ir-instr-vector-prefix
  [dst : i64]
  [op : CompilerIrVectorPrefixOp]
  [src : CompilerIrValue]
  [carry : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (VectorPrefix
    (box (CompilerIrInstrVectorPrefixPayload dst op src carry lanes ty))))

(define (ir-instr-vector-compare
  [dst : i64]
  [op : CompilerIrBinOp]
  [lhs : CompilerIrValue]
  [rhs : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (VectorCompare
    (box (CompilerIrInstrVectorComparePayload dst op lhs rhs lanes ty))))

(define (ir-instr-select
  [dst : i64]
  [mask : CompilerIrValue]
  [on-true : CompilerIrValue]
  [on-false : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (Select
    (box (CompilerIrInstrSelectPayload dst mask on-true on-false lanes ty))))

(define (ir-instr-vector-store
  [base : CompilerIrValue]
  [index : CompilerIrValue]
  [value : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (VectorStore
    (box (CompilerIrInstrVectorStorePayload base index value lanes ty))))

(define (ir-instr-predicated-store
  [base : CompilerIrValue]
  [index : CompilerIrValue]
  [value : CompilerIrValue]
  [mask : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (PredicatedStore
    (box (CompilerIrInstrPredicatedStorePayload base index value mask lanes ty))))

(define (ir-instr-predicated-load
  [dst : i64]
  [base : CompilerIrValue]
  [index : CompilerIrValue]
  [mask : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (PredicatedLoad
    (box (CompilerIrInstrPredicatedLoadPayload dst base index mask lanes ty))))

(define (ir-instr-gather-load
  [dst : i64]
  [base : CompilerIrValue]
  [index-base : CompilerIrValue]
  [index : CompilerIrValue]
  [lane-offset : bool]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (GatherLoad
    (box
      (CompilerIrInstrGatherLoadPayload
        dst
        base
        index-base
        index
        lane-offset
        lanes
        ty))))

(define (ir-instr-vector-shuffle
  [dst : i64]
  [source : CompilerIrValue]
  [selector-low : CompilerIrValue]
  [selector-high : CompilerIrMaybeValue]
  [active-lanes : CompilerIrValue]
  [lanes : i64]
  [ty : ast.AstType]) : CompilerIrInstr
  (VectorShuffle
    (box
      (CompilerIrInstrVectorShufflePayload
        dst
        source
        selector-low
        selector-high
        active-lanes
        lanes
        ty))))

(define (ir-instr-call-cabi-store-result
  [base : CompilerIrValue]
  [name : i64]
  [args : CompilerIrCallArgs]
  [slots : CompilerIrCAbiReturnSlotSeq]) : CompilerIrInstr
  (CallCAbiStoreResult
    (box (CompilerIrInstrCallCAbiStoreResultPayload base name args slots))))

(define (ir-instr-call-indirect-cabi-store-result
  [base : CompilerIrValue]
  [callee : CompilerIrValue]
  [args : CompilerIrCallArgs]
  [slots : CompilerIrCAbiReturnSlotSeq]) : CompilerIrInstr
  (CallIndirectCAbiStoreResult
    (box
      (CompilerIrInstrCallIndirectCAbiStoreResultPayload base callee args slots))))

(define (compiler-ir-spmd-call-arg-seq-empty) : CompilerIrSpmdCallArgSeq
  (CompilerIrSpmdCallArgSeq (__tl_make-array CompilerIrSpmdCallArg 0) 0))

(define (compiler-ir-spmd-call-arg-seq2
  [a : CompilerIrSpmdCallArg]
  [b : CompilerIrSpmdCallArg]) : CompilerIrSpmdCallArgSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSpmdCallArg)
      (__tl_make-array CompilerIrSpmdCallArg 2)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (CompilerIrSpmdCallArgSeq slots 2)))

;; The growable `{slots, len}` builders behind the IR sequences share one
;; implementation. `(compiler-ir-dense-builder T Builder Seq prefix to-seq
;; snapshot)` declares, for a builder struct over element type `T`:
;;   prefix-with-capacity  at least one slot (compiler-ir-builder-capacity)
;;   prefix-copy-range!    copy the first `count` slots
;;   prefix-grow!          double the storage, one slot from empty
;;   prefix-push!          append one element
;; and, by the bare-name options:
;;   to-seq    `share`: prefix-to-seq hands the builder's storage to `Seq`;
;;             `exact`: it reuses the storage only when full and otherwise
;;             copies into exact-size storage; `exact-offset` is `exact` for a
;;             `Seq` with a `start` field (set to 0); `_` declares none.
;;   snapshot  `snapshot` or `snapshot-seq` declares prefix-<name>, an
;;             exact-size copy of the live prefix that leaves the builder
;;             usable; `_` declares none.
;; Each family offers `-seq-borrow` for a checked slot reference. The existing
;; by-value `-seq-ref` keeps its shallow-copy contract for owned-value callers.
(defmacro (compiler-ir-dense-builder
  [T : type (:kind struct enum)]
  [builder-type : type (:kind struct)]
  [seq-type : type (:kind struct)]
  [prefix : Expr]
  [to-seq : Expr]
  [snapshot : Expr]) : Decls
  (let
    [prefix-text : String
      (match prefix
        [(Expr.Var value) value]
        [_
          (comptime-error
            "compiler-ir-dense-builder: prefix must be a bare name")])]
    [to-seq-shape : String
      (match to-seq
        [(Expr.Var value) value]
        [_
          (comptime-error
            "compiler-ir-dense-builder: to-seq must be a bare name")])]
    [snapshot-suffix : String
      (match snapshot
        [(Expr.Var value) value]
        [_
          (comptime-error
            "compiler-ir-dense-builder: snapshot must be a bare name")])]
    [builder : Expr (comptime.expr-var (type-nominal-name builder-type))]
    [seq : Expr (comptime.expr-var (type-nominal-name seq-type))]
    [with-capacity-name : Expr
      (comptime.expr-var (comptime.string-append prefix-text "-with-capacity"))]
    [copy-range-name : Expr
      (comptime.expr-var (comptime.string-append prefix-text "-copy-range!"))]
    [grow-name : Expr
      (comptime.expr-var (comptime.string-append prefix-text "-grow!"))]
    [push-name : Expr
      (comptime.expr-var (comptime.string-append prefix-text "-push!"))]
    [to-seq-name : Expr
      (comptime.expr-var (comptime.string-append prefix-text "-to-seq"))]
    [snapshot-name : Expr
      (comptime.expr-var
        (comptime.string-append
          (comptime.string-append prefix-text "-")
          snapshot-suffix))]
    [offset? : bool
      (match to-seq-shape
        ["exact-offset" true]
        [_ false])]
    [seq-of-builder : Expr
      (if offset?
        `(,seq builder.slots 0 builder.len)
        `(,seq builder.slots builder.len))]
    [seq-of-slots : Expr
      (if offset?
        `(,seq slots 0 builder.len)
        `(,seq slots builder.len))]
    [exact-copy : Expr
      `(let
        [slots : (__tl_dyn-array ,T) (__tl_make-array ,T builder.len)]
        (,copy-range-name (&mut slots) (& builder.slots) builder.len)
        ,seq-of-slots)]
    [to-seq-decls : ExprList
      (match to-seq-shape
        ["share"
          (match `(begin
            (define (,to-seq-name [builder : ,builder-type]) : ,seq-type
              ,seq-of-builder))
            [(Expr.Begin decls) decls]
            [_ (expr-list-empty)])]
        ["_" (expr-list-empty)]
        [_
          (match `(begin
            (define (,to-seq-name [builder : ,builder-type]) : ,seq-type
              (if (= builder.len (array-length builder.slots))
                ,seq-of-builder
                ,exact-copy)))
            [(Expr.Begin decls) decls]
            [_ (expr-list-empty)])])]
    [snapshot-decls : ExprList
      (match snapshot-suffix
        ["_" (expr-list-empty)]
        [_
          (match `(begin
            (define (,snapshot-name [builder : (& builder ,builder-type)]) : ,seq-type
              ,exact-copy))
            [(Expr.Begin decls) decls]
            [_ (expr-list-empty)])])]
    `(begin
      (define (,with-capacity-name [capacity : i64]) : ,builder-type
        (,builder
          (__tl_make-array ,T (compiler-ir-builder-capacity capacity))
          0))
      (define (,copy-range-name
        [dst : (&mut dst (__tl_dyn-array ,T))]
        [src : (& src (__tl_dyn-array ,T))]
        [count : i64]) : unit
        (let
          [index : i64 0]
          (while (< index count)
            (set!
              (array-ref dst index)
              (owned_view.compiler-owned-element-view src index))
            (set! index (+ index 1)))))
      (define (,grow-name [builder : (&mut builder ,builder-type)]) : unit
        (let
          [old-cap : i64 (array-length builder.slots)]
          [new-cap : i64
            (if (< old-cap 1)
              1
              (* old-cap 2))]
          [bigger : (__tl_dyn-array ,T) (__tl_make-array ,T new-cap)]
          (,copy-range-name (&mut bigger) (& builder.slots) builder.len)
          (set! builder.slots bigger)))
      (define (,push-name [builder : (&mut builder ,builder-type)] [item : ,T]) : unit
        (if (< builder.len (array-length builder.slots))
          unit
          (,grow-name builder))
        (let
          [index : i64 builder.len]
          (set! (array-ref builder.slots index) item)
          (set! builder.len (+ index 1))))
      ,@to-seq-decls
      ,@snapshot-decls)))

(compiler-ir-dense-builder
  CompilerIrSpmdCallArg
  CompilerIrSpmdCallArgBuilder
  CompilerIrSpmdCallArgSeq
  compiler-ir-spmd-call-arg-builder
  exact
  snapshot)

(define (compiler-ir-spmd-call-arg-seq-append
  [args : (& CompilerIrSpmdCallArgSeq)]
  [extra : CompilerIrSpmdCallArg]) : CompilerIrSpmdCallArgSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSpmdCallArg)
      (__tl_make-array CompilerIrSpmdCallArg (+ args.len 1))]
    (compiler-ir-spmd-call-arg-builder-copy-range!
      (&mut slots)
      (& args.slots)
      args.len)
    (set! (array-ref slots args.len) extra)
    (CompilerIrSpmdCallArgSeq slots (+ args.len 1))))

(define (ir-instr-spmd-call-with-origin
  [callee : i64]
  [backend : CompilerIrSpmdBackend]
  [lanes : i64]
  [active-mask : CompilerIrValue]
  [args : CompilerIrSpmdCallArgSeq]
  [result : CompilerIrSpmdCallResult]
  [origin : CompilerIrSpmdCallOrigin]) : CompilerIrInstr
  (SpmdCall
    (box
      (CompilerIrInstrSpmdCallPayload
        callee
        backend
        lanes
        active-mask
        args
        result
        origin))))

;; --- instruction operand API ------------------------------------------------
;;
;; One classification of every CompilerIrInstr operand, shared by the passes
;; that walk instructions generically. Each operand has one kind:
;;
;;   def    the var the instruction defines (`compiler-ir-instr-dst`); the
;;          SPMD call result var included.
;;   use    a CompilerIrValue operand, reported with a CompilerIrOperandRole.
;;          Call arguments, Pack words, SPMD call arguments, Return and
;;          VectorShuffle maybe-values and phi inputs are uses, visited in
;;          constructor order.
;;   type   an ast.AstType field: instruction types, SPMD argument/result types
;;          and C-ABI return-slot types.
;;   label  a block label: jump, branch and switch targets, a present
;;          TotalEnumSwitch trap label, the BoundsCheck success label and phi
;;          predecessor labels.
;;   slot   a raw var id that is neither a def nor a value use: AddrOf's
;;          storage var. No operand macro reads or rewrites a slot; a pass
;;          that treats one as a read (liveness) or renames it (var
;;          renumbering) matches AddrOf first.
;;   fixed  everything else is copied unchanged: ops, lane counts, sizes,
;;          symbols (callees, Store names), switch bases, the SPMD backend and
;;          origin descriptor.
;;
;; Pack words are uses: the backend reads every word of a register group, and
;; liveness already counts them. Most of the optimizer's program-summary
;; scanners skip them today, a possible gap in their address-taken facts that
;; adopting this classification closes.
;;
;; A pass that sees phi inputs as edge uses, reads a lanes-0 Select as scalar,
;; or otherwise departs from this table matches the variants it treats
;; specially first and falls through to a macro; the macros themselves have no
;; wildcard arm, so a new instruction does not compile until it is classified
;; here.
;;
;; The macros follow compiler-ir-call-args-map/visit: each expands at the call
;; site to one match with direct calls of a pass-owned mapper/visitor symbol,
;; extra context expressions first:
;;   (visitor ctx... role value)          (folder ctx... role acc value) -> acc
;;   (use-mapper ctx... role value) -> value
;;   (def-mapper ctx... dst) -> dst       (type-mapper ctx... ty) -> ty
;;   (label-mapper ctx... label) -> label (successor-visitor ctx... label)
;;   (value-eq ctx... a b) -> bool        (type-eq ctx... a b) -> bool
(defenum CompilerIrOperandRole
  ;; A one-lane value (stored values, indexes, carries, Pack words, returns).
  (Scalar)
  ;; An address the instruction reads, writes or calls through.
  (Address)
  ;; A lane vector. Select keeps its vector roles when `lanes` is 0.
  (Vector)
  ;; A lane mask, including an SPMD call's active mask.
  (Mask)
  ;; A call, syscall or uniform SPMD argument.
  (CallArg)
  ;; A phi input; it is read on the edge from its predecessor label.
  (PhiInput)
  ;; A branch condition or switch index.
  (Condition))

;; The macro templates below name roles through these functions. A
;; module-qualified nullary variant written in a template,
;; `(compiler_ir_types.CompilerIrOperandRole.Scalar)`, misresolves when this
;; module is the compilation root: the checker takes the first enum of the
;; module with a variant of that name (CompilerIrSpmdBackend.Scalar).
(define (compiler-ir-role-scalar) : CompilerIrOperandRole
  (Scalar))

(define (compiler-ir-role-address) : CompilerIrOperandRole
  (Address))

(define (compiler-ir-role-vector) : CompilerIrOperandRole
  (Vector))

(define (compiler-ir-role-mask) : CompilerIrOperandRole
  (Mask))

(define (compiler-ir-role-call-arg) : CompilerIrOperandRole
  (CallArg))

(define (compiler-ir-role-phi-input) : CompilerIrOperandRole
  (PhiInput))

(define (compiler-ir-role-condition) : CompilerIrOperandRole
  (Condition))

(define (compiler-ir-spmd-call-result-unit) : CompilerIrSpmdCallResult
  (Unit))

(define (compiler-ir-spmd-value-class-role [class : CompilerIrSpmdValueClass]) : CompilerIrOperandRole
  (match class
    [(Uniform) (CallArg)]
    [(Varying) (Vector)]
    [(Mask) (Mask)]))

;: The var `instr` defines, or `none` when it defines none. One of the
;: hottest primitives of an optimized self-compile.
(define (compiler-ir-instr-dst-or
  [instr : (& instr CompilerIrInstr)]
  [none : i64]) : i64
  (match instr
    [(or (Mov dst _ _) (Alloc dst _) (AddrOf dst _ _) (Gep dst _ _ _)
         (Load dst _ _) (Cast dst _ _ _) (Bitcast dst _ _ _) (BinOp dst _ _ _ _)
         (UnOp dst _ _ _) (Pack dst _ _) (Word dst _ _ _) (Call dst _ _ _)
         (Syscall dst _) (Phi dst _ _) (EntryArgc dst) (EntryArgv dst)
         (EntryEnvp dst) (CpuId dst _ _ _) (Xgetbv dst _) (Splat dst _ _ _)
         (VectorLoad dst _ _ _ _) (VectorReduce dst _ _ _ _) (LaneId dst _ _)
         (TailMask dst _ _ _) (MaskNot dst _ _) (MaskBinOp dst _ _ _ _)
         (MaskReduce dst _ _ _))
      dst]
    [(or (StoreOwned _ _ _) (StorePtr _ _ _) (CopyBytes _ _ _)
         (BoundsCheck _ _ _) (VectorStore _) (PredicatedStore _)
         (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _)
         (TailCall _ _ _) (Store _ _ _) (Jump _) (Branch _ _ _)
         (TotalEnumBranch _ _ _) (Return _) (TailCallIndirect _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      none]
    [(VectorBinOp payload) payload.dst]
    [(VectorUnOp payload) payload.dst]
    [(VectorPrefix payload) payload.dst]
    [(VectorCompare payload) payload.dst]
    [(Select payload) payload.dst]
    [(PredicatedLoad payload) payload.dst]
    [(GatherLoad payload) payload.dst]
    [(VectorShuffle payload) payload.dst]
    [(CallIndirect payload) payload.dst]
    [(CallIndirectC payload) payload.dst]
    [(SpmdCall payload)
      (match (& payload.result)
        [(Unit) none]
        [(Value dst _ _) dst])]))

;: The var `instr` defines, or -1. Var ids are nonnegative.
(define (compiler-ir-instr-dst [instr : (& instr CompilerIrInstr)]) : i64
  (compiler-ir-instr-dst-or instr -1))

;: The value type the instruction states for its destination: the type field
;: of a scalar result (a Cast's target, a comparison's `bool`, an SPMD call's
;: result type, a lanes-0 Select's type). `No` for instructions without a
;: destination and for destinations that are addresses (Alloc, AddrOf, Gep),
;: lane vectors or masks, or untyped machine results (Entry*, CpuId, Xgetbv,
;: Syscall).
(define (compiler-ir-instr-dst-type [instr : CompilerIrInstr]) : ast.AstMaybeType
  (match instr
    [(or (Mov _ _ ty) (Load _ _ ty) (Cast _ _ _ ty) (Bitcast _ _ _ ty)
         (UnOp _ _ _ ty) (VectorReduce _ _ _ _ ty) (Call _ _ _ ty) (Phi _ _ ty)
         (Pack _ _ ty) (Word _ _ _ ty))
      (Some ty)]
    [(CallIndirect (box payload)) (Some payload.ty)]
    [(CallIndirectC (box payload)) (Some payload.ty)]
    [(BinOp _ op _ _ ty) (Some (compiler-ir-binop-result-type (& op) ty))]
    [(MaskReduce _ _ _ _) (Some (Bool))]
    [(Select (box payload))
      (if (= payload.lanes 0)
        (Some payload.ty)
        (No))]
    [(SpmdCall (box (fields result)))
      (match result
        [(Unit) (No)]
        [(Value _ _ ty) (Some ty)])]
    [(or (Alloc _ _) (AddrOf _ _ _) (Gep _ _ _ _) (StoreOwned _ _ _)
         (StorePtr _ _ _) (CopyBytes _ _ _) (BoundsCheck _ _ _) (LaneId _ _ _)
         (Splat _ _ _ _) (VectorBinOp _) (VectorUnOp _) (VectorPrefix _)
         (VectorCompare _) (MaskBinOp _ _ _ _ _) (MaskNot _ _ _)
         (VectorLoad _ _ _ _ _) (VectorStore _) (PredicatedStore _)
         (PredicatedLoad _) (GatherLoad _) (VectorShuffle _) (TailMask _ _ _ _)
         (EntryArgc _) (EntryArgv _) (EntryEnvp _) (CpuId _ _ _ _) (Xgetbv _ _)
         (Syscall _ _) (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _)
         (TailCall _ _ _) (Store _ _ _) (Jump _) (Branch _ _ _)
         (TotalEnumBranch _ _ _) (Return _) (TailCallIndirect _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      (No)]))

;; Folds beside compiler-ir-value-seq-visit and compiler-ir-call-args-visit:
;; `(folder ctx... acc value)` returns the next accumulator.
;; The folds below update an accumulator PLACE in place (the `-into!` forms):
;; an aggregate accumulator is never copied into a fresh binding and back. The
;; expression forms bind one accumulator and fold into it.
(defmacro (compiler-ir-value-seq-fold-into!
  [values : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : unit
  `(let
    [value-seq ,values]
    [source value-seq.slots]
    [index : i64 0]
    (while (< index value-seq.len)
      (set!
        ,acc
        (,folder
          ,@contexts
          ,acc
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data source) index)))))
      (set! index (+ index 1)))))

(defmacro (compiler-ir-value-seq-fold
  [values : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [fold-acc ,acc]
    (compiler-ir-value-seq-fold-into! ,values fold-acc ,folder ,@contexts)
    fold-acc))

(defmacro (compiler-ir-call-args-fold-into!
  [args : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : unit
  `(match ,args
    [(compiler_ir_types.CompilerIrCallArgs.Nil) unit]
    [(compiler_ir_types.CompilerIrCallArgs.One value)
      (set! ,acc (,folder ,@contexts ,acc value))]
    [(compiler_ir_types.CompilerIrCallArgs.Two pair-box)
      (let
        [pair (compiler-ir-box-shared-view pair-box)]
        (set! ,acc (,folder ,@contexts ,acc pair.first))
        (set! ,acc (,folder ,@contexts ,acc pair.second)))]
    [(compiler_ir_types.CompilerIrCallArgs.Array values)
      (compiler-ir-value-array-fold-into! values ,acc ,folder ,@contexts)]
    [(compiler_ir_types.CompilerIrCallArgs.Sret values _)
      (compiler-ir-value-array-fold-into! values ,acc ,folder ,@contexts)]))

(defmacro (compiler-ir-call-args-fold
  [args : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [fold-acc ,acc]
    (compiler-ir-call-args-fold-into! ,args fold-acc ,folder ,@contexts)
    fold-acc))

(defmacro (compiler-ir-value-array-fold-into!
  [values : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : unit
  `(let
    [source ,values]
    [count : i64 (array-length source)]
    [index : i64 0]
    (while (< index count)
      (set!
        ,acc
        (,folder
          ,@contexts
          ,acc
          (unsafe
            (ptr-read (ptr-offset (__tl_array-data source) index)))))
      (set! index (+ index 1)))))

(defmacro (compiler-ir-value-array-fold
  [values : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [fold-acc ,acc]
    (compiler-ir-value-array-fold-into! ,values fold-acc ,folder ,@contexts)
    fold-acc))

;; Shared loop of the phi-input visit and fold. `acc` is `_` to visit, or the
;; accumulator variable to fold. With `role` `_` the callback receives the
;; value and label; with a role it receives the role and value (the operand
;; walk of compiler-ir-instr-fold-uses).
(defmacro (compiler-ir-phi-inputs-walk
  [inputs : Expr]
  [acc : Expr]
  [role : Expr]
  [f : Expr]
  [contexts : Expr ...]) : unit
  (let
    [visit? : bool
      (match acc
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [no-role? : bool
      (match role
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [step : Expr
      (if visit?
        (if no-role?
          `(,f ,@contexts input.value input.label)
          `(,f ,@contexts ,role input.value))
        (if no-role?
          `(set! ,acc (,f ,@contexts ,acc input.value input.label))
          `(set! ,acc (,f ,@contexts ,role ,acc input.value))))]
    `(let
      [phi-inputs ,inputs]
      [phi-slots phi-inputs.slots]
      [phi-index : i64 0]
      (while (< phi-index phi-inputs.len)
        (let
          [input
            (unsafe
              (ptr-read
                (ptr-offset
                  (__tl_array-data phi-slots)
                  (+ phi-inputs.start phi-index))))]
          ,step
          (set! phi-index (+ phi-index 1)))))))

;; phi-inputs-map with an optional operand role passed to the value mapper
;; before the value (`_` passes none).
(defmacro (compiler-ir-phi-inputs-rebuild
  [inputs : Expr]
  [value-mapper : Expr]
  [value-role : Expr]
  [label-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrPhiInputSeq
  (let
    [keep-values? : bool
      (match value-mapper
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [keep-labels? : bool
      (match label-mapper
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [no-role? : bool
      (match value-role
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [value-out : Expr
      (if keep-values?
        'input.value
        (if no-role?
          `(,value-mapper ,@contexts input.value)
          `(,value-mapper ,@contexts ,value-role input.value)))]
    [label-out : Expr
      (if keep-labels?
        'input.label
        `(,label-mapper ,@contexts input.label))]
    (if (if keep-values?
      keep-labels?
      false)
      inputs
      `(let
        [phi-inputs ,inputs]
        [phi-slots phi-inputs.slots]
        [phi-out (compiler-ir-phi-input-storage phi-inputs.len)]
        [phi-index : i64 0]
        (while (< phi-index phi-inputs.len)
          (let
            [input
              (unsafe
                (ptr-read
                  (ptr-offset
                    (__tl_array-data phi-slots)
                    (+ phi-inputs.start phi-index))))]
            (set!
              (array-ref phi-out phi-index)
              (compiler-ir-phi-input-of ,value-out ,label-out))
            (set! phi-index (+ phi-index 1))))
        (compiler-ir-phi-input-seq-of phi-out 0 phi-inputs.len)))))

;; Switch case target labels in case order: (visitor ctx... label).
(defmacro (compiler-ir-switch-cases-visit
  [cases : Expr]
  [visitor : Expr]
  [contexts : Expr ...]) : unit
  `(let
    [switch-cases ,cases]
    [case-slots switch-cases.slots]
    [case-index : i64 0]
    (while (< case-index switch-cases.len)
      (match (unsafe
        (ptr-read (ptr-offset (__tl_array-data case-slots) case-index)))
        [(compiler_ir_types.CompilerIrSwitchCase.Case _ case-label)
          (,visitor ,@contexts case-label)])
      (set! case-index (+ case-index 1)))))

;; Per-operand steps of the instruction macros below. `shape` is a bare name:
;; `value`, `maybe` (a CompilerIrMaybeValue), `values` (a CompilerIrValueSeq),
;; `args` (CompilerIrCallArgs), `spmd-args` or `phi-inputs` (whose roles come
;; from the SPMD value class and PhiInput; pass `_` as their role).
;; A use step visits `(f ctx... role value)`, or with an accumulator variable
;; `acc` (not `_`) folds `(set! acc (f ctx... role acc value))`.
(defmacro (compiler-ir-use-step
  [shape : Expr]
  [role : Expr]
  [operand : Expr]
  [acc : Expr]
  [f : Expr]
  [contexts : Expr ...]) : unit
  (let
    [visit? : bool
      (match acc
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [shape-name : String
      (match shape
        [(Expr.Var name) name]
        [_ (comptime-error "compiler-ir-use-step: shape must be a bare name")])]
    [value-step : Expr
      (if visit?
        `(,f ,@contexts ,role use-value)
        `(set! ,acc (,f ,@contexts ,role ,acc use-value)))]
    [spmd-step : Expr
      (if visit?
        `(,f ,@contexts (compiler-ir-spmd-value-class-role use-class) use-value)
        `(set!
          ,acc
          (,f
            ,@contexts
            (compiler-ir-spmd-value-class-role use-class)
            ,acc
            use-value)))]
    (match shape-name
      ["value"
        `(let
          [use-value ,operand]
          ,value-step)]
      ["maybe"
        `(match ,operand
          [(compiler_ir_types.CompilerIrMaybeValue.No) unit]
          [(compiler_ir_types.CompilerIrMaybeValue.Some use-value) ,value-step])]
      ["values"
        (if visit?
          `(compiler-ir-value-seq-visit ,operand ,f ,@contexts ,role)
          `(compiler-ir-value-seq-fold-into! ,operand ,acc ,f ,@contexts ,role))]
      ["args"
        (if visit?
          `(compiler-ir-call-args-visit ,operand ,f ,@contexts ,role)
          `(compiler-ir-call-args-fold-into! ,operand ,acc ,f ,@contexts ,role))]
      ["spmd-args"
        `(let
          [spmd-args ,operand]
          [spmd-slots spmd-args.slots]
          [spmd-index : i64 0]
          (while (< spmd-index spmd-args.len)
            (match (unsafe
              (ptr-read (ptr-offset (__tl_array-data spmd-slots) spmd-index)))
              [(compiler_ir_types.CompilerIrSpmdCallArg.Arg
                  use-class
                  use-value
                  _)
                ,spmd-step])
            (set! spmd-index (+ spmd-index 1))))]
      ["phi-inputs"
        `(compiler-ir-phi-inputs-walk
          ,operand
          ,acc
          (compiler-ir-role-phi-input)
          ,f
          ,@contexts)]
      [_ 'compiler-ir-unknown-operand-shape])))

;; A mapped use: `(mapper ctx... role value)` per value of the shape (`value`,
;; `maybe`, `values` or `args`); `_` keeps the operand as is.
(defmacro (compiler-ir-map-use
  [shape : Expr]
  [role : Expr]
  [operand : Expr]
  [mapper : Expr]
  [contexts : Expr ...]) : Expr
  (let
    [keep? : bool
      (match mapper
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [shape-name : String
      (match shape
        [(Expr.Var name) name]
        [_ (comptime-error "compiler-ir-map-use: shape must be a bare name")])]
    (if keep?
      operand
      (match shape-name
        ["value" `(,mapper ,@contexts ,role ,operand)]
        ["maybe"
          `(match ,operand
            [(compiler_ir_types.CompilerIrMaybeValue.No)
              (compiler_ir_types.CompilerIrMaybeValue.No)]
            [(compiler_ir_types.CompilerIrMaybeValue.Some use-value)
              (compiler_ir_types.CompilerIrMaybeValue.Some
                (,mapper ,@contexts ,role use-value))])]
        ["values"
          `(compiler-ir-value-seq-map ,operand ,mapper ,@contexts ,role)]
        ["args" `(compiler-ir-call-args-map ,operand ,mapper ,@contexts ,role)]
        [_ 'compiler-ir-unknown-operand-shape]))))

;; A mapped def, type or label: `(mapper ctx... operand)`; `_` keeps it.
(defmacro (compiler-ir-map-field
  [operand : Expr]
  [mapper : Expr]
  [contexts : Expr ...]) : Expr
  (match mapper
    [(Expr.Var name)
      (match name
        ["_" operand]
        [_ `(,mapper ,@contexts ,operand)])]
    [_ `(,mapper ,@contexts ,operand)]))

;; An absent trap label (`compiler-ir-label-none`) stays absent.
(defmacro (compiler-ir-map-trap-label
  [label : Expr]
  [mapper : Expr]
  [contexts : Expr ...]) : i64
  (match mapper
    [(Expr.Var name)
      (match name
        ["_" label]
        [_
          `(let
            [trap-label : i64 ,label]
            (if (= trap-label (compiler-ir-label-none))
              trap-label
              (,mapper ,@contexts trap-label)))])]
    [_
      `(let
        [trap-label : i64 ,label]
        (if (= trap-label (compiler-ir-label-none))
          trap-label
          (,mapper ,@contexts trap-label)))]))

(defmacro (compiler-ir-map-spmd-args
  [args : Expr]
  [use-mapper : Expr]
  [type-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrSpmdCallArgSeq
  (let
    [keep-uses? : bool
      (match use-mapper
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [keep-types? : bool
      (match type-mapper
        [(Expr.Var name)
          (match name
            ["_" true]
            [_ false])]
        [_ false])]
    [value-out : Expr
      (if keep-uses?
        'arg-value
        `(,use-mapper
          ,@contexts
          (compiler-ir-spmd-value-class-role arg-class)
          arg-value))]
    [type-out : Expr
      (if keep-types?
        'arg-ty
        `(,type-mapper ,@contexts arg-ty))]
    (if (if keep-uses?
      keep-types?
      false)
      args
      `(let
        [spmd-args ,args]
        [spmd-slots spmd-args.slots]
        [spmd-out (compiler-ir-spmd-call-arg-storage spmd-args.len)]
        [spmd-index : i64 0]
        (while (< spmd-index spmd-args.len)
          (match (unsafe
            (ptr-read (ptr-offset (__tl_array-data spmd-slots) spmd-index)))
            [(compiler_ir_types.CompilerIrSpmdCallArg.Arg
                arg-class
                arg-value
                arg-ty)
              (set!
                (array-ref spmd-out spmd-index)
                (compiler_ir_types.CompilerIrSpmdCallArg.Arg
                  arg-class
                  ,value-out
                  ,type-out))])
          (set! spmd-index (+ spmd-index 1)))
        (compiler-ir-spmd-call-arg-seq-of spmd-out spmd-args.len)))))

(defmacro (compiler-ir-map-spmd-result
  [result : Expr]
  [def-mapper : Expr]
  [type-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrSpmdCallResult
  `(match ,result
    [(compiler_ir_types.CompilerIrSpmdCallResult.Unit)
      (compiler-ir-spmd-call-result-unit)]
    [(compiler_ir_types.CompilerIrSpmdCallResult.Value
        result-dst
        class
        result-ty)
      (compiler_ir_types.CompilerIrSpmdCallResult.Value
        (compiler-ir-map-field result-dst ,def-mapper ,@contexts)
        class
        (compiler-ir-map-field result-ty ,type-mapper ,@contexts))]))

(defmacro (compiler-ir-map-switch-cases
  [cases : Expr]
  [label-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrSwitchCaseSeq
  (match label-mapper
    [(Expr.Var name)
      (match name
        ["_" cases]
        [_ `(compiler-ir-switch-cases-relabel ,cases ,label-mapper ,@contexts)])]
    [_ `(compiler-ir-switch-cases-relabel ,cases ,label-mapper ,@contexts)]))

(defmacro (compiler-ir-switch-cases-relabel
  [cases : Expr]
  [label-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrSwitchCaseSeq
  `(let
    [switch-cases ,cases]
    [case-slots switch-cases.slots]
    [case-out (compiler-ir-switch-case-storage switch-cases.len)]
    [case-index : i64 0]
    (while (< case-index switch-cases.len)
      (match (unsafe
        (ptr-read (ptr-offset (__tl_array-data case-slots) case-index)))
        [(compiler_ir_types.CompilerIrSwitchCase.Case tag case-label)
          (set!
            (array-ref case-out case-index)
            (compiler_ir_types.CompilerIrSwitchCase.Case
              tag
              (,label-mapper ,@contexts case-label)))])
      (set! case-index (+ case-index 1)))
    (compiler-ir-switch-case-seq-of case-out switch-cases.len)))

(defmacro (compiler-ir-map-c-abi-slots
  [slots : Expr]
  [type-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrCAbiReturnSlotSeq
  (match type-mapper
    [(Expr.Var name)
      (match name
        ["_" slots]
        [_ `(compiler-ir-c-abi-slots-retype ,slots ,type-mapper ,@contexts)])]
    [_ `(compiler-ir-c-abi-slots-retype ,slots ,type-mapper ,@contexts)]))

(defmacro (compiler-ir-c-abi-slots-retype
  [slots : Expr]
  [type-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrCAbiReturnSlotSeq
  `(let
    [return-slots ,slots]
    [slot-items return-slots.slots]
    [slot-out (compiler-ir-c-abi-return-slot-storage return-slots.len)]
    [slot-index : i64 0]
    (while (< slot-index return-slots.len)
      (match (unsafe
        (ptr-read (ptr-offset (__tl_array-data slot-items) slot-index)))
        [(compiler_ir_types.CompilerIrCAbiReturnSlot.Slot slot-ty offset)
          (set!
            (array-ref slot-out slot-index)
            (compiler_ir_types.CompilerIrCAbiReturnSlot.Slot
              (,type-mapper ,@contexts slot-ty)
              offset))])
      (set! slot-index (+ slot-index 1)))
    (compiler-ir-c-abi-return-slot-seq-of slot-out return-slots.len)))

;; Shared body of visit-uses and fold-uses; `acc` is `_` to visit.
(defmacro (compiler-ir-instr-walk-uses
  [instr : Expr]
  [acc : Expr]
  [f : Expr]
  [contexts : Expr ...]) : unit
  (let
    [tail : ExprList
      (match `(begin
        ,acc
        ,f
        ,@contexts)
        [(Expr.Begin items) items]
        [_ (expr-list-empty)])]
    [scalar : Expr '(compiler-ir-role-scalar)]
    [address : Expr '(compiler-ir-role-address)]
    [vector : Expr '(compiler-ir-role-vector)]
    [mask : Expr '(compiler-ir-role-mask)]
    [call-arg : Expr '(compiler-ir-role-call-arg)]
    [condition : Expr '(compiler-ir-role-condition)]
    `(match ,instr
      [(compiler_ir_types.CompilerIrInstr.Mov _ src _)
        (compiler-ir-use-step value ,scalar src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Alloc _ _) unit]
      [(compiler_ir_types.CompilerIrInstr.AddrOf _ _ _storage-words) unit]
      [(compiler_ir_types.CompilerIrInstr.Gep _ base offset _)
        (compiler-ir-use-step value ,address base ,@tail)
        (compiler-ir-use-step value ,scalar offset ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Load _ src _)
        (compiler-ir-use-step value ,address src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.StoreOwned ptr value _)
        (compiler-ir-use-step value ,address ptr ,@tail)
        (compiler-ir-use-step value ,scalar value ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.StorePtr ptr value _)
        (compiler-ir-use-step value ,address ptr ,@tail)
        (compiler-ir-use-step value ,scalar value ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.CopyBytes ptr src _)
        (compiler-ir-use-step value ,address ptr ,@tail)
        (compiler-ir-use-step value ,address src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.BoundsCheck index length _)
        (compiler-ir-use-step value ,scalar index ,@tail)
        (compiler-ir-use-step value ,scalar length ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Cast _ src _ _)
        (compiler-ir-use-step value ,scalar src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Bitcast _ src _ _)
        (compiler-ir-use-step value ,scalar src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.BinOp _ _ lhs rhs _)
        (compiler-ir-use-step value ,scalar lhs ,@tail)
        (compiler-ir-use-step value ,scalar rhs ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.UnOp _ _ src _)
        (compiler-ir-use-step value ,scalar src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.LaneId _ _ _) unit]
      [(compiler_ir_types.CompilerIrInstr.Splat _ value _ _)
        (compiler-ir-use-step value ,scalar value ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.VectorBinOp payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,vector payload.lhs ,@tail)
          (compiler-ir-use-step value ,vector payload.rhs ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorUnOp (box (fields src)))
        (compiler-ir-use-step value ,vector src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.VectorPrefix payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,vector payload.src ,@tail)
          (compiler-ir-use-step value ,scalar payload.carry ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorReduce _ _ src _ _)
        (compiler-ir-use-step value ,vector src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.VectorCompare payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,vector payload.lhs ,@tail)
          (compiler-ir-use-step value ,vector payload.rhs ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.MaskBinOp _ _ lhs rhs _)
        (compiler-ir-use-step value ,mask lhs ,@tail)
        (compiler-ir-use-step value ,mask rhs ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.MaskNot _ src _)
        (compiler-ir-use-step value ,mask src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.MaskReduce _ _ src _)
        (compiler-ir-use-step value ,mask src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Select payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,mask payload.mask ,@tail)
          (compiler-ir-use-step value ,vector payload.on-true ,@tail)
          (compiler-ir-use-step value ,vector payload.on-false ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorLoad _ base index _ _)
        (compiler-ir-use-step value ,address base ,@tail)
        (compiler-ir-use-step value ,scalar index ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.VectorStore payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.base ,@tail)
          (compiler-ir-use-step value ,scalar payload.index ,@tail)
          (compiler-ir-use-step value ,vector payload.value ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.PredicatedStore payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.base ,@tail)
          (compiler-ir-use-step value ,scalar payload.index ,@tail)
          (compiler-ir-use-step value ,vector payload.value ,@tail)
          (compiler-ir-use-step value ,mask payload.mask ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.PredicatedLoad payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.base ,@tail)
          (compiler-ir-use-step value ,scalar payload.index ,@tail)
          (compiler-ir-use-step value ,mask payload.mask ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.GatherLoad payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.base ,@tail)
          (compiler-ir-use-step value ,address payload.index-base ,@tail)
          (compiler-ir-use-step value ,scalar payload.index ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorShuffle payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,vector payload.source ,@tail)
          (compiler-ir-use-step value ,vector payload.selector-low ,@tail)
          (compiler-ir-use-step maybe ,vector payload.selector-high ,@tail)
          (compiler-ir-use-step value ,scalar payload.active-lanes ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.TailMask _ index len _)
        (compiler-ir-use-step value ,scalar index ,@tail)
        (compiler-ir-use-step value ,scalar len ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.EntryArgc _) unit]
      [(compiler_ir_types.CompilerIrInstr.EntryArgv _) unit]
      [(compiler_ir_types.CompilerIrInstr.EntryEnvp _) unit]
      [(compiler_ir_types.CompilerIrInstr.CpuId _ leaf subleaf _)
        (compiler-ir-use-step value ,scalar leaf ,@tail)
        (compiler-ir-use-step value ,scalar subleaf ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Xgetbv _ index)
        (compiler-ir-use-step value ,scalar index ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Syscall _ args)
        (compiler-ir-use-step args ,call-arg args ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Call _ _ args _)
        (compiler-ir-use-step args ,call-arg args ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.CallIndirect payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.callee ,@tail)
          (compiler-ir-use-step args ,call-arg payload.args ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.CallIndirectC payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.callee ,@tail)
          (compiler-ir-use-step args ,call-arg payload.args ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.CallCAbiStoreResult payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.base ,@tail)
          (compiler-ir-use-step args ,call-arg payload.args ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.CallIndirectCAbiStoreResult
          payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,address payload.base ,@tail)
          (compiler-ir-use-step value ,address payload.callee ,@tail)
          (compiler-ir-use-step args ,call-arg payload.args ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.SpmdCall payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (compiler-ir-use-step value ,mask payload.active-mask ,@tail)
          (compiler-ir-use-step spmd-args _ payload.args ,@tail))]
      [(compiler_ir_types.CompilerIrInstr.TailCall _ args _)
        (compiler-ir-use-step args ,call-arg args ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Store _ value _)
        (compiler-ir-use-step value ,scalar value ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Jump _) unit]
      [(compiler_ir_types.CompilerIrInstr.Branch cond _ _)
        (compiler-ir-use-step value ,condition cond ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.TotalEnumBranch cond _ _)
        (compiler-ir-use-step value ,condition cond ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Return value)
        (compiler-ir-use-step maybe ,scalar value ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Phi _ inputs _)
        (compiler-ir-use-step phi-inputs _ inputs ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Pack _ words _)
        (compiler-ir-use-step values ,scalar words ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Word _ src _ _)
        (compiler-ir-use-step value ,scalar src ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.TailCallIndirect callee args _)
        (compiler-ir-use-step value ,address callee ,@tail)
        (compiler-ir-use-step args ,call-arg args ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.Switch index _ _ _)
        (compiler-ir-use-step value ,condition index ,@tail)]
      [(compiler_ir_types.CompilerIrInstr.TotalEnumSwitch index _ _ _ _)
        (compiler-ir-use-step value ,condition index ,@tail)])))

;: Every use of `instr` in operand order: `(visitor ctx... role value)`.
(defmacro (compiler-ir-instr-visit-uses
  [instr : Expr]
  [visitor : Expr]
  [contexts : Expr ...]) : unit
  `(compiler-ir-instr-walk-uses ,instr _ ,visitor ,@contexts))

;: Fold every use of `instr` in operand order:
;: `(folder ctx... role acc value)` returns the next accumulator.
(defmacro (compiler-ir-instr-fold-uses
  [instr : Expr]
  [acc : Expr]
  [folder : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [fold-acc ,acc]
    (compiler-ir-instr-walk-uses ,instr fold-acc ,folder ,@contexts)
    fold-acc))

;: Rebuild `instr` with each use, def, type and label passed through its
;: mapper; slots and fixed fields are copied. A mapper given as `_` is the
;: identity and generates no call; the containers that kind owns (call
;: arguments, Pack words, SPMD arguments, phi inputs, switch cases, C-ABI
;: return slots) are then shared with `instr` rather than copied, so a deep
;: clone that must own fresh storage passes a real identity mapper. The SPMD
;: origin descriptor is copied with `clone` and its types are not mapped: a
;: pass that must re-home them matches SpmdCall first.
(defmacro (compiler-ir-instr-map
  [instr : Expr]
  [use-mapper : Expr]
  [def-mapper : Expr]
  [type-mapper : Expr]
  [label-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrInstr
  (let
    [use-tail : ExprList
      (match `(begin
        ,use-mapper
        ,@contexts)
        [(Expr.Begin items) items]
        [_ (expr-list-empty)])]
    [def-tail : ExprList
      (match `(begin
        ,def-mapper
        ,@contexts)
        [(Expr.Begin items) items]
        [_ (expr-list-empty)])]
    [type-tail : ExprList
      (match `(begin
        ,type-mapper
        ,@contexts)
        [(Expr.Begin items) items]
        [_ (expr-list-empty)])]
    [label-tail : ExprList
      (match `(begin
        ,label-mapper
        ,@contexts)
        [(Expr.Begin items) items]
        [_ (expr-list-empty)])]
    [scalar : Expr '(compiler-ir-role-scalar)]
    [address : Expr '(compiler-ir-role-address)]
    [vector : Expr '(compiler-ir-role-vector)]
    [mask : Expr '(compiler-ir-role-mask)]
    [call-arg : Expr '(compiler-ir-role-call-arg)]
    [condition : Expr '(compiler-ir-role-condition)]
    [phi-input : Expr '(compiler-ir-role-phi-input)]
    `(match ,instr
      [(compiler_ir_types.CompilerIrInstr.Mov dst src ty)
        (compiler_ir_types.CompilerIrInstr.Mov
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar src ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Alloc dst ty)
        (compiler_ir_types.CompilerIrInstr.Alloc
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.AddrOf dst src _storage-words)
        (compiler_ir_types.CompilerIrInstr.AddrOf
          (compiler-ir-map-field dst ,@def-tail)
          src
          _storage-words)]
      [(compiler_ir_types.CompilerIrInstr.Gep dst base offset ty)
        (compiler_ir_types.CompilerIrInstr.Gep
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,address base ,@use-tail)
          (compiler-ir-map-use value ,scalar offset ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Load dst src ty)
        (compiler_ir_types.CompilerIrInstr.Load
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,address src ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.StoreOwned ptr value ty)
        (compiler_ir_types.CompilerIrInstr.StoreOwned
          (compiler-ir-map-use value ,address ptr ,@use-tail)
          (compiler-ir-map-use value ,scalar value ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.StorePtr ptr value ty)
        (compiler_ir_types.CompilerIrInstr.StorePtr
          (compiler-ir-map-use value ,address ptr ,@use-tail)
          (compiler-ir-map-use value ,scalar value ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.CopyBytes ptr src size)
        (compiler_ir_types.CompilerIrInstr.CopyBytes
          (compiler-ir-map-use value ,address ptr ,@use-tail)
          (compiler-ir-map-use value ,address src ,@use-tail)
          size)]
      [(compiler_ir_types.CompilerIrInstr.BoundsCheck index length ok-label)
        (compiler_ir_types.CompilerIrInstr.BoundsCheck
          (compiler-ir-map-use value ,scalar index ,@use-tail)
          (compiler-ir-map-use value ,scalar length ,@use-tail)
          (compiler-ir-map-field ok-label ,@label-tail))]
      [(compiler_ir_types.CompilerIrInstr.Cast dst src from-ty to-ty)
        (compiler_ir_types.CompilerIrInstr.Cast
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar src ,@use-tail)
          (compiler-ir-map-field from-ty ,@type-tail)
          (compiler-ir-map-field to-ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Bitcast dst src from-ty to-ty)
        (compiler_ir_types.CompilerIrInstr.Bitcast
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar src ,@use-tail)
          (compiler-ir-map-field from-ty ,@type-tail)
          (compiler-ir-map-field to-ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.BinOp dst op lhs rhs ty)
        (compiler_ir_types.CompilerIrInstr.BinOp
          (compiler-ir-map-field dst ,@def-tail)
          op
          (compiler-ir-map-use value ,scalar lhs ,@use-tail)
          (compiler-ir-map-use value ,scalar rhs ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.UnOp dst op src ty)
        (compiler_ir_types.CompilerIrInstr.UnOp
          (compiler-ir-map-field dst ,@def-tail)
          op
          (compiler-ir-map-use value ,scalar src ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.LaneId dst lanes ty)
        (compiler_ir_types.CompilerIrInstr.LaneId
          (compiler-ir-map-field dst ,@def-tail)
          lanes
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Splat dst value lanes ty)
        (compiler_ir_types.CompilerIrInstr.Splat
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar value ,@use-tail)
          lanes
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorBinOp payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-vector-bin-op
            (compiler-ir-map-field payload.dst ,@def-tail)
            payload.op
            (compiler-ir-map-use value ,vector payload.lhs ,@use-tail)
            (compiler-ir-map-use value ,vector payload.rhs ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.VectorUnOp
          (box (fields dst op src lanes ty)))
        (ir-instr-vector-un-op
          (compiler-ir-map-field dst ,@def-tail)
          (clone-compiler-ir-un-op (& op))
          (compiler-ir-map-use value ,vector src ,@use-tail)
          lanes
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorPrefix payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-vector-prefix
            (compiler-ir-map-field payload.dst ,@def-tail)
            payload.op
            (compiler-ir-map-use value ,vector payload.src ,@use-tail)
            (compiler-ir-map-use value ,scalar payload.carry ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.VectorReduce dst op src lanes ty)
        (compiler_ir_types.CompilerIrInstr.VectorReduce
          (compiler-ir-map-field dst ,@def-tail)
          op
          (compiler-ir-map-use value ,vector src ,@use-tail)
          lanes
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorCompare payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-vector-compare
            (compiler-ir-map-field payload.dst ,@def-tail)
            payload.op
            (compiler-ir-map-use value ,vector payload.lhs ,@use-tail)
            (compiler-ir-map-use value ,vector payload.rhs ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.MaskBinOp dst op lhs rhs lanes)
        (compiler_ir_types.CompilerIrInstr.MaskBinOp
          (compiler-ir-map-field dst ,@def-tail)
          op
          (compiler-ir-map-use value ,mask lhs ,@use-tail)
          (compiler-ir-map-use value ,mask rhs ,@use-tail)
          lanes)]
      [(compiler_ir_types.CompilerIrInstr.MaskNot dst src lanes)
        (compiler_ir_types.CompilerIrInstr.MaskNot
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,mask src ,@use-tail)
          lanes)]
      [(compiler_ir_types.CompilerIrInstr.MaskReduce dst op src lanes)
        (compiler_ir_types.CompilerIrInstr.MaskReduce
          (compiler-ir-map-field dst ,@def-tail)
          op
          (compiler-ir-map-use value ,mask src ,@use-tail)
          lanes)]
      [(compiler_ir_types.CompilerIrInstr.Select payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-select
            (compiler-ir-map-field payload.dst ,@def-tail)
            (compiler-ir-map-use value ,mask payload.mask ,@use-tail)
            (compiler-ir-map-use value ,vector payload.on-true ,@use-tail)
            (compiler-ir-map-use value ,vector payload.on-false ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.VectorLoad dst base index lanes ty)
        (compiler_ir_types.CompilerIrInstr.VectorLoad
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,address base ,@use-tail)
          (compiler-ir-map-use value ,scalar index ,@use-tail)
          lanes
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.VectorStore payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-vector-store
            (compiler-ir-map-use value ,address payload.base ,@use-tail)
            (compiler-ir-map-use value ,scalar payload.index ,@use-tail)
            (compiler-ir-map-use value ,vector payload.value ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.PredicatedStore payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-predicated-store
            (compiler-ir-map-use value ,address payload.base ,@use-tail)
            (compiler-ir-map-use value ,scalar payload.index ,@use-tail)
            (compiler-ir-map-use value ,vector payload.value ,@use-tail)
            (compiler-ir-map-use value ,mask payload.mask ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.PredicatedLoad payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-predicated-load
            (compiler-ir-map-field payload.dst ,@def-tail)
            (compiler-ir-map-use value ,address payload.base ,@use-tail)
            (compiler-ir-map-use value ,scalar payload.index ,@use-tail)
            (compiler-ir-map-use value ,mask payload.mask ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.GatherLoad payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-gather-load
            (compiler-ir-map-field payload.dst ,@def-tail)
            (compiler-ir-map-use value ,address payload.base ,@use-tail)
            (compiler-ir-map-use value ,address payload.index-base ,@use-tail)
            (compiler-ir-map-use value ,scalar payload.index ,@use-tail)
            payload.lane-offset
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.VectorShuffle payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-vector-shuffle
            (compiler-ir-map-field payload.dst ,@def-tail)
            (compiler-ir-map-use value ,vector payload.source ,@use-tail)
            (compiler-ir-map-use value ,vector payload.selector-low ,@use-tail)
            (compiler-ir-map-use maybe ,vector payload.selector-high ,@use-tail)
            (compiler-ir-map-use value ,scalar payload.active-lanes ,@use-tail)
            payload.lanes
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.TailMask dst index len lanes)
        (compiler_ir_types.CompilerIrInstr.TailMask
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar index ,@use-tail)
          (compiler-ir-map-use value ,scalar len ,@use-tail)
          lanes)]
      [(compiler_ir_types.CompilerIrInstr.EntryArgc dst)
        (compiler_ir_types.CompilerIrInstr.EntryArgc
          (compiler-ir-map-field dst ,@def-tail))]
      [(compiler_ir_types.CompilerIrInstr.EntryArgv dst)
        (compiler_ir_types.CompilerIrInstr.EntryArgv
          (compiler-ir-map-field dst ,@def-tail))]
      [(compiler_ir_types.CompilerIrInstr.EntryEnvp dst)
        (compiler_ir_types.CompilerIrInstr.EntryEnvp
          (compiler-ir-map-field dst ,@def-tail))]
      [(compiler_ir_types.CompilerIrInstr.CpuId dst leaf subleaf reg-index)
        (compiler_ir_types.CompilerIrInstr.CpuId
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar leaf ,@use-tail)
          (compiler-ir-map-use value ,scalar subleaf ,@use-tail)
          reg-index)]
      [(compiler_ir_types.CompilerIrInstr.Xgetbv dst index)
        (compiler_ir_types.CompilerIrInstr.Xgetbv
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar index ,@use-tail))]
      [(compiler_ir_types.CompilerIrInstr.Syscall dst args)
        (compiler_ir_types.CompilerIrInstr.Syscall
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use args ,call-arg args ,@use-tail))]
      [(compiler_ir_types.CompilerIrInstr.Call dst name args ty)
        (compiler_ir_types.CompilerIrInstr.Call
          (compiler-ir-map-field dst ,@def-tail)
          name
          (compiler-ir-map-use args ,call-arg args ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.CallIndirect payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-call-indirect
            (compiler-ir-map-field payload.dst ,@def-tail)
            (compiler-ir-map-use value ,address payload.callee ,@use-tail)
            (compiler-ir-map-use args ,call-arg payload.args ,@use-tail)
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.CallIndirectC payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-call-indirect-c
            (compiler-ir-map-field payload.dst ,@def-tail)
            (compiler-ir-map-use value ,address payload.callee ,@use-tail)
            (compiler-ir-map-use args ,call-arg payload.args ,@use-tail)
            (compiler-ir-map-field payload.ty ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.CallCAbiStoreResult payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-call-cabi-store-result
            (compiler-ir-map-use value ,address payload.base ,@use-tail)
            payload.name
            (compiler-ir-map-use args ,call-arg payload.args ,@use-tail)
            (compiler-ir-map-c-abi-slots payload.slots ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.CallIndirectCAbiStoreResult
          payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-call-indirect-cabi-store-result
            (compiler-ir-map-use value ,address payload.base ,@use-tail)
            (compiler-ir-map-use value ,address payload.callee ,@use-tail)
            (compiler-ir-map-use args ,call-arg payload.args ,@use-tail)
            (compiler-ir-map-c-abi-slots payload.slots ,@type-tail)))]
      [(compiler_ir_types.CompilerIrInstr.SpmdCall payload-box)
        (let
          [payload (compiler-ir-box-shared-view payload-box)]
          (ir-instr-spmd-call-with-origin
            payload.callee
            payload.backend
            payload.lanes
            (compiler-ir-map-use value ,mask payload.active-mask ,@use-tail)
            (compiler-ir-map-spmd-args
              payload.args
              ,use-mapper
              ,type-mapper
              ,@contexts)
            (compiler-ir-map-spmd-result
              payload.result
              ,def-mapper
              ,type-mapper
              ,@contexts)
            (clone-compiler-ir-spmd-call-origin (& payload.origin))))]
      [(compiler_ir_types.CompilerIrInstr.TailCall name args ty)
        (compiler_ir_types.CompilerIrInstr.TailCall
          name
          (compiler-ir-map-use args ,call-arg args ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Store name value ty)
        (compiler_ir_types.CompilerIrInstr.Store
          name
          (compiler-ir-map-use value ,scalar value ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Jump label)
        (compiler_ir_types.CompilerIrInstr.Jump
          (compiler-ir-map-field label ,@label-tail))]
      [(compiler_ir_types.CompilerIrInstr.Branch cond true-label false-label)
        (compiler_ir_types.CompilerIrInstr.Branch
          (compiler-ir-map-use value ,condition cond ,@use-tail)
          (compiler-ir-map-field true-label ,@label-tail)
          (compiler-ir-map-field false-label ,@label-tail))]
      [(compiler_ir_types.CompilerIrInstr.TotalEnumBranch
          cond
          true-label
          false-label)
        (compiler_ir_types.CompilerIrInstr.TotalEnumBranch
          (compiler-ir-map-use value ,condition cond ,@use-tail)
          (compiler-ir-map-field true-label ,@label-tail)
          (compiler-ir-map-field false-label ,@label-tail))]
      [(compiler_ir_types.CompilerIrInstr.Return value)
        (compiler_ir_types.CompilerIrInstr.Return
          (compiler-ir-map-use maybe ,scalar value ,@use-tail))]
      [(compiler_ir_types.CompilerIrInstr.Phi dst inputs ty)
        (compiler_ir_types.CompilerIrInstr.Phi
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-phi-inputs-rebuild
            inputs
            ,use-mapper
            ,phi-input
            ,label-mapper
            ,@contexts)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Pack dst words ty)
        (compiler_ir_types.CompilerIrInstr.Pack
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use values ,scalar words ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Word dst src index ty)
        (compiler_ir_types.CompilerIrInstr.Word
          (compiler-ir-map-field dst ,@def-tail)
          (compiler-ir-map-use value ,scalar src ,@use-tail)
          index
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.TailCallIndirect callee args ty)
        (compiler_ir_types.CompilerIrInstr.TailCallIndirect
          (compiler-ir-map-use value ,address callee ,@use-tail)
          (compiler-ir-map-use args ,call-arg args ,@use-tail)
          (compiler-ir-map-field ty ,@type-tail))]
      [(compiler_ir_types.CompilerIrInstr.Switch index base cases default-label)
        (compiler_ir_types.CompilerIrInstr.Switch
          (compiler-ir-map-use value ,condition index ,@use-tail)
          base
          (compiler-ir-map-switch-cases cases ,@label-tail)
          (compiler-ir-map-field default-label ,@label-tail))]
      [(compiler_ir_types.CompilerIrInstr.TotalEnumSwitch
          index
          base
          cases
          default-label
          trap-label)
        (compiler_ir_types.CompilerIrInstr.TotalEnumSwitch
          (compiler-ir-map-use value ,condition index ,@use-tail)
          base
          (compiler-ir-map-switch-cases cases ,@label-tail)
          (compiler-ir-map-field default-label ,@label-tail)
          (compiler-ir-map-trap-label trap-label ,@label-tail))])))

;: `compiler-ir-instr-map` with only a use mapper.
(defmacro (compiler-ir-instr-map-uses
  [instr : Expr]
  [use-mapper : Expr]
  [contexts : Expr ...]) : CompilerIrInstr
  `(compiler-ir-instr-map ,instr ,use-mapper _ _ _ ,@contexts))

(define (compiler-ir-dst-replace [dst : i64] [_old : i64]) : i64
  dst)

;: `instr` with its destination var replaced; an instruction without one is
;: returned unchanged.
(define (compiler-ir-instr-with-dst [instr : CompilerIrInstr] [dst : i64]) : CompilerIrInstr
  (compiler-ir-instr-map instr _ compiler-ir-dst-replace _ _ dst))

;; --- Compiled-once use walks and rewrites -----------------------------------
;;
;; These helpers hold the single expansion of compiler-ir-instr-visit-uses and
;; compiler-ir-instr-map that every pass shares, the way
;; ast-expr-child-ids-into! / ast-expr-with-child-ids-from hold the AstExpr
;; walk: a pass collects an instruction's uses into a buffer it owns and walks
;; the buffer instead of expanding a per-variant match of its own. The buffer is
;; the caller's scratch: one per walk, cleared per instruction, so a warm walk
;; allocates nothing (allocations live until their arena is reset, so a buffer
;; per instruction would grow the compile's peak). CompilerIrValue is
;; move-only, so a use is collected as plain data: its role and the var or
;; symbol it names. A constant use is never collected: no walk inspects one and
;; no rewrite replaces one.
(defenum CompilerIrUseKind
  (VarUse)
  (GlobalUse)
  (GlobalAddrUse)
  (FunctionUse)
  (RuntimeGlobalUse)
  ;; A constant: never collected.
  (NoUse))

(defstruct CompilerIrUse
  (role CompilerIrOperandRole)
  (kind CompilerIrUseKind)
  (id i64))

(define (compiler-ir-use-fallback) : CompilerIrUse
  (CompilerIrUse (Scalar) (VarUse) -1))

(defstruct CompilerIrUseList
  (slots (__tl_dyn-array CompilerIrUse))
  (len i64))

(dense_list.compiler-dense-list-operations
  CompilerIrUse
  CompilerIrUseList
  compiler-ir-use-list
  caller-provided-fallback
  shared-zero-capacity
  compiler-ir-use-list-empty-storage)

;; Var ids or labels.
(defstruct CompilerIrIdList
  (slots (__tl_dyn-array i64))
  (len i64))

(dense_list.compiler-dense-list-operations
  i64
  CompilerIrIdList
  compiler-ir-id-list
  caller-provided-fallback
  shared-zero-capacity
  compiler-ir-id-list-empty-storage)

(defstruct CompilerIrMaybeValueList
  (slots (__tl_dyn-array CompilerIrMaybeValue))
  (len i64))

(dense_list.compiler-dense-list-operations
  CompilerIrMaybeValue
  CompilerIrMaybeValueList
  compiler-ir-maybe-value-list
  caller-provided-fallback
  shared-zero-capacity
  compiler-ir-maybe-value-list-empty-storage)

;; Outlined cold grow/initial-allocation path so `compiler-ir-id-push!` stays
;; a lean fast path without spilling registers or allocating stack frames.
(define (compiler-ir-id-push-slow!
  [ids : (&mut ids CompilerIrIdList)]
  [id : i64])
  (:cold) : unit
  (when (= (array-length ids.slots) 0) (set! ids.slots (__tl_make-array i64 4)))
  (compiler-ir-id-list-push ids id))

;; A list's first push takes four slots rather than the list default of one.
(define (compiler-ir-id-push! [ids : (&mut ids CompilerIrIdList)] [id : i64]) : unit
  (let
    [len : i64 ids.len]
    (if (< len (array-length ids.slots))
      (begin
        (set! (array-ref ids.slots len) id)
        (set! ids.len (+ len 1)))
      (compiler-ir-id-push-slow! ids id))))

;; Inline short-operand decoder for `CompilerIrValue`.
;; Expands as a safe 3-arm match (no `ptr-addr-of`, so no stack frame/spills,
;; and no inner jump table) with `Var` checked first via `test; jne` and zero
;; calls so `compiler-ir-instr-short-var-uses` stays a zero-frame leaf function.
(defmacro (compiler-ir-value-short-use-inline [value : Expr]) : Expr
  `(match ,value
    [(Var id)
      (if (< id 0)
        -2
        id)]
    [(or (Global _) (GlobalAddr _) (Function _) (RuntimeGlobal _)) -2]
    [_ -1]))

;; A short operand: a non-negative var id, -1 for a constant, -2 for a symbol
;; or a negative var id (so malformed vars fall through to full walks).
(define (compiler-ir-value-short-use [value : (& value CompilerIrValue)]) : i64
  (compiler-ir-value-short-use-inline value))

(define (compiler-ir-value-push-var-id!
  [ids : (&mut ids CompilerIrIdList)]
  [value : (& value CompilerIrValue)]) : unit
  (match value
    [(Var id) (compiler-ir-id-push! ids id)]
    [_ unit]))

(define (compiler-ir-call-args-push-var-ids!
  [ids : (&mut ids CompilerIrIdList)]
  [args : (& args CompilerIrCallArgs)]) : unit
  (match args
    [(Nil) unit]
    [(One value) (compiler-ir-value-push-var-id! ids value)]
    [(Two pair)
      (compiler-ir-value-push-var-id! ids (& pair.first))
      (compiler-ir-value-push-var-id! ids (& pair.second))]
    [(or (Array values) (Sret values _))
      (let
        [count : i64 (array-length values)]
        [index : i64 0]
        (while (< index count)
          (compiler-ir-value-push-var-id! ids (& (array-ref values index)))
          (set! index (+ index 1))))]))

;; Collect var ids for non-short instruction shapes directly through borrowed
;; references (no value copies, no shared-view bridge, and no giant stack frame
;; on the short-use fast path of `compiler-ir-instr-use-var-ids-into!`).
(define (compiler-ir-instr-complex-use-var-ids-into!
  [instr : (& instr CompilerIrInstr)]
  [out : (&mut out CompilerIrIdList)]) : unit
  (match instr
    [(or (Call _ _ args _) (TailCall _ args _) (Syscall _ args))
      (compiler-ir-call-args-push-var-ids! out args)]
    [(Phi _ inputs _)
      (let
        [index : i64 0]
        (while (< index inputs.len)
          (let
            [inp (compiler-ir-phi-input-seq-borrow inputs index)]
            (compiler-ir-value-push-var-id! out (& inp.value)))
          (set! index (+ index 1))))]
    [(Return maybe)
      (match maybe
        [(Some value) (compiler-ir-value-push-var-id! out value)]
        [(No) unit])]
    [(Pack _ words _)
      (let
        [index : i64 0]
        (while (< index words.len)
          (compiler-ir-value-push-var-id! out (& (array-ref words.slots index)))
          (set! index (+ index 1))))]
    [(TailCallIndirect callee args _)
      (compiler-ir-value-push-var-id! out callee)
      (compiler-ir-call-args-push-var-ids! out args)]
    [(CallIndirect payload)
      (compiler-ir-value-push-var-id! out (& payload.callee))
      (compiler-ir-call-args-push-var-ids! out (& payload.args))]
    [(CallIndirectC payload)
      (compiler-ir-value-push-var-id! out (& payload.callee))
      (compiler-ir-call-args-push-var-ids! out (& payload.args))]
    [(CallCAbiStoreResult payload)
      (compiler-ir-value-push-var-id! out (& payload.base))
      (compiler-ir-call-args-push-var-ids! out (& payload.args))]
    [(CallIndirectCAbiStoreResult payload)
      (compiler-ir-value-push-var-id! out (& payload.base))
      (compiler-ir-value-push-var-id! out (& payload.callee))
      (compiler-ir-call-args-push-var-ids! out (& payload.args))]
    [(SpmdCall payload)
      (compiler-ir-value-push-var-id! out (& payload.active-mask))
      (let
        [index : i64 0]
        (while (< index payload.args.len)
          (match (& (array-ref payload.args.slots index))
            [(Arg _ value _) (compiler-ir-value-push-var-id! out value)])
          (set! index (+ index 1))))]
    [(VectorBinOp payload)
      (compiler-ir-value-push-var-id! out (& payload.lhs))
      (compiler-ir-value-push-var-id! out (& payload.rhs))]
    [(VectorUnOp payload) (compiler-ir-value-push-var-id! out (& payload.src))]
    [(VectorPrefix payload)
      (compiler-ir-value-push-var-id! out (& payload.src))
      (compiler-ir-value-push-var-id! out (& payload.carry))]
    [(VectorCompare payload)
      (compiler-ir-value-push-var-id! out (& payload.lhs))
      (compiler-ir-value-push-var-id! out (& payload.rhs))]
    [(Select payload)
      (compiler-ir-value-push-var-id! out (& payload.mask))
      (compiler-ir-value-push-var-id! out (& payload.on-true))
      (compiler-ir-value-push-var-id! out (& payload.on-false))]
    [(VectorStore payload)
      (compiler-ir-value-push-var-id! out (& payload.base))
      (compiler-ir-value-push-var-id! out (& payload.index))
      (compiler-ir-value-push-var-id! out (& payload.value))]
    [(PredicatedStore payload)
      (compiler-ir-value-push-var-id! out (& payload.base))
      (compiler-ir-value-push-var-id! out (& payload.index))
      (compiler-ir-value-push-var-id! out (& payload.value))
      (compiler-ir-value-push-var-id! out (& payload.mask))]
    [(PredicatedLoad payload)
      (compiler-ir-value-push-var-id! out (& payload.base))
      (compiler-ir-value-push-var-id! out (& payload.index))
      (compiler-ir-value-push-var-id! out (& payload.mask))]
    [(GatherLoad payload)
      (compiler-ir-value-push-var-id! out (& payload.base))
      (compiler-ir-value-push-var-id! out (& payload.index-base))
      (compiler-ir-value-push-var-id! out (& payload.index))]
    [(VectorShuffle payload)
      (compiler-ir-value-push-var-id! out (& payload.source))
      (compiler-ir-value-push-var-id! out (& payload.selector-low))
      (match (& payload.selector-high)
        [(Some value) (compiler-ir-value-push-var-id! out value)]
        [(No) unit])
      (compiler-ir-value-push-var-id! out (& payload.active-lanes))]
    [(or (Alloc _ _) (Jump _) (LaneId _ _ _) (AddrOf _ _ _) (EntryArgc _)
         (EntryArgv _) (EntryEnvp _) (Gep _ _ _ _) (StorePtr _ _ _)
         (StoreOwned _ _ _) (VectorLoad _ _ _ _ _) (BinOp _ _ _ _ _)
         (BoundsCheck _ _ _) (TailMask _ _ _ _) (CpuId _ _ _ _)
         (CopyBytes _ _ _) (MaskBinOp _ _ _ _ _) (Mov _ _ _) (Cast _ _ _ _)
         (UnOp _ _ _ _) (Word _ _ _ _) (Store _ _ _) (Bitcast _ _ _ _)
         (Splat _ _ _ _) (Xgetbv _ _) (Load _ _ _) (Branch _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _) (TotalEnumBranch _ _ _)
         (VectorReduce _ _ _ _ _) (MaskNot _ _ _) (MaskReduce _ _ _ _))
      unit]))

;: The var uses of an instruction with at most two operands, in operand order:
;: `first` then `second`, each a var id, or negative for an operand that is not
;: a var: -1 for a constant or an absent operand, -2 for a symbol.
;: `fits?` is false for every other shape (calls, phis, returns, packs, SIMD
;: payloads); compiler-ir-instr-use-var-ids-into! collects those. The hottest
;: walks read this first, so most instructions are counted without a buffer.
(defstruct CompilerIrShortVarUses
  (fits? bool)
  (first i64)
  (second i64))

;; Emit a borrowed short-operand pair, either as var ids or into the
;; caller's use list. An absent operand has no role and generates no work.
(defmacro (compiler-ir-short-use-pair
  [mode : Expr]
  [first-role : Expr]
  [first : Expr]
  [second-role : Expr]
  [second : Expr]
  [vars? : Expr]
  [out : Expr]) : Expr
  (let
    [has-first?
      (match first
        [(Expr.Var "_") false]
        [_ true])]
    [has-second?
      (match second
        [(Expr.Var "_") false]
        [_ true])]
    (match mode
      [(Expr.Var "ids")
        `(CompilerIrShortVarUses
          true
          ,(if has-first?
            `(compiler-ir-value-short-use-inline ,first)
            '-1)
          ,(if has-second?
            `(compiler-ir-value-short-use-inline ,second)
            '-1))]
      [_
        `(begin
          ,(if has-first?
            `(compiler-ir-use-borrowed-push! ,out ,vars? ,first-role ,first)
            'unit)
          ,(if has-second?
            `(compiler-ir-use-borrowed-push! ,out ,vars? ,second-role ,second)
            'unit)
          true)])))

;; AddrOf's storage var is not a use. Decode common scalar operands in
;; operand order from the borrowed instruction, including symbols and roles
;; when the caller needs those.
(defmacro (compiler-ir-instr-decode-short-uses
  [instr : Expr]
  [mode : Expr]
  [vars? : Expr]
  [out : Expr]
  [fallback : Expr]) : Expr
  `(match ,instr
    [(or (Alloc _ _) (Jump _) (LaneId _ _ _) (AddrOf _ _ _) (EntryArgc _)
         (EntryArgv _) (EntryEnvp _))
      (compiler-ir-short-use-pair ,mode _ _ _ _ ,vars? ,out)]
    [(or (Gep _ a b _) (StorePtr a b _) (StoreOwned a b _)
         (VectorLoad _ a b _ _))
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-address)
        a
        (compiler-ir-role-scalar)
        b
        ,vars?
        ,out)]
    [(or (BinOp _ _ a b _) (BoundsCheck a b _) (TailMask _ a b _)
         (CpuId _ a b _))
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-scalar)
        a
        (compiler-ir-role-scalar)
        b
        ,vars?
        ,out)]
    [(CopyBytes a b _)
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-address)
        a
        (compiler-ir-role-address)
        b
        ,vars?
        ,out)]
    [(MaskBinOp _ _ a b _)
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-mask)
        a
        (compiler-ir-role-mask)
        b
        ,vars?
        ,out)]
    [(or (Mov _ src _) (Cast _ src _ _) (UnOp _ _ src _) (Word _ src _ _)
         (Store _ src _) (Bitcast _ src _ _) (Splat _ src _ _) (Xgetbv _ src))
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-scalar)
        src
        _
        _
        ,vars?
        ,out)]
    [(Load _ src _)
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-address)
        src
        _
        _
        ,vars?
        ,out)]
    [(or (Branch src _ _) (Switch src _ _ _) (TotalEnumSwitch src _ _ _ _)
         (TotalEnumBranch src _ _))
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-condition)
        src
        _
        _
        ,vars?
        ,out)]
    [(VectorReduce _ _ src _ _)
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-vector)
        src
        _
        _
        ,vars?
        ,out)]
    [(or (MaskNot _ src _) (MaskReduce _ _ src _))
      (compiler-ir-short-use-pair
        ,mode
        (compiler-ir-role-mask)
        src
        _
        _
        ,vars?
        ,out)]
    [_ ,fallback]))

(define (compiler-ir-instr-short-var-uses [instr : (& instr CompilerIrInstr)]) : CompilerIrShortVarUses
  (compiler-ir-instr-decode-short-uses
    instr
    ids
    _
    _
    (CompilerIrShortVarUses false -1 -1)))

;: Append the var ids `instr` uses to `out`, in operand order and with
;: repeats; AddrOf's storage var is not one.
(define (compiler-ir-instr-use-var-ids-into!
  [instr : (& instr CompilerIrInstr)]
  [out : (&mut out CompilerIrIdList)]) : unit
  (let
    [short : CompilerIrShortVarUses (compiler-ir-instr-short-var-uses instr)]
    (if short.fits?
      (begin
        (when (>= short.first 0) (compiler-ir-id-push! out short.first))
        (when (>= short.second 0) (compiler-ir-id-push! out short.second)))
      (compiler-ir-instr-complex-use-var-ids-into! instr out))))

(define (compiler-ir-use-list-push-slow!
  [out : (&mut out CompilerIrUseList)]
  [role : CompilerIrOperandRole]
  [kind : CompilerIrUseKind]
  [id : i64])
  (:cold) : unit
  (when
    (= (array-length out.slots) 0)
    (set! out.slots (__tl_make-array CompilerIrUse 4)))
  (compiler-ir-use-list-push out (CompilerIrUse role kind id)))

(define (compiler-ir-use-borrowed-push-non-var!
  [out : (&mut out CompilerIrUseList)]
  [role : CompilerIrOperandRole]
  [value : (& value CompilerIrValue)])
  (:cold) : unit
  (match value
    [(Global id)
      (let
        [len : i64 out.len]
        (if (< len (array-length out.slots))
          (begin
            (set! (array-ref out.slots len) (CompilerIrUse role (GlobalUse) id))
            (set! out.len (+ len 1)))
          (compiler-ir-use-list-push-slow! out role (GlobalUse) id)))]
    [(GlobalAddr id)
      (let
        [len : i64 out.len]
        (if (< len (array-length out.slots))
          (begin
            (set!
              (array-ref out.slots len)
              (CompilerIrUse role (GlobalAddrUse) id))
            (set! out.len (+ len 1)))
          (compiler-ir-use-list-push-slow! out role (GlobalAddrUse) id)))]
    [(Function id)
      (let
        [len : i64 out.len]
        (if (< len (array-length out.slots))
          (begin
            (set!
              (array-ref out.slots len)
              (CompilerIrUse role (FunctionUse) id))
            (set! out.len (+ len 1)))
          (compiler-ir-use-list-push-slow! out role (FunctionUse) id)))]
    [(RuntimeGlobal id)
      (let
        [len : i64 out.len]
        (if (< len (array-length out.slots))
          (begin
            (set!
              (array-ref out.slots len)
              (CompilerIrUse role (RuntimeGlobalUse) id))
            (set! out.len (+ len 1)))
          (compiler-ir-use-list-push-slow! out role (RuntimeGlobalUse) id)))]
    [_ unit]))

(define (compiler-ir-use-borrowed-push!
  [out : (&mut out CompilerIrUseList)]
  [vars? : bool]
  [role : CompilerIrOperandRole]
  [value : (& value CompilerIrValue)]) : unit
  (match value
    [(Var id)
      (when
        vars?
        (let
          [len : i64 out.len]
          (if (< len (array-length out.slots))
            (begin
              (set! (array-ref out.slots len) (CompilerIrUse role (VarUse) id))
              (set! out.len (+ len 1)))
            (compiler-ir-use-list-push-slow! out role (VarUse) id))))]
    [(I64 _) unit]
    [_ (compiler-ir-use-borrowed-push-non-var! out role value)]))

(define (compiler-ir-use-push!
  [out : (&mut out CompilerIrUseList)]
  [vars? : bool]
  [role : CompilerIrOperandRole]
  [value : CompilerIrValue]) : unit
  (compiler-ir-use-borrowed-push! out vars? role (& value)))

;; `value` as a use under `role`; a constant is a NoUse.
(define (compiler-ir-value-use
  [role : CompilerIrOperandRole]
  [value : (& value CompilerIrValue)]) : CompilerIrUse
  (match value
    [(Var id) (CompilerIrUse role (VarUse) id)]
    [(I64 _) (CompilerIrUse role (NoUse) -1)]
    [(Global id) (CompilerIrUse role (GlobalUse) id)]
    [(GlobalAddr id) (CompilerIrUse role (GlobalAddrUse) id)]
    [(Function id) (CompilerIrUse role (FunctionUse) id)]
    [(RuntimeGlobal id) (CompilerIrUse role (RuntimeGlobalUse) id)]
    [_ (CompilerIrUse role (NoUse) -1)]))

(define (compiler-ir-call-args-borrowed-uses-push!
  [out : (&mut out CompilerIrUseList)]
  [vars? : bool]
  [args : (& args CompilerIrCallArgs)]) : unit
  (match args
    [(Nil) unit]
    [(One value) (compiler-ir-use-borrowed-push! out vars? (CallArg) value)]
    [(Two pair)
      (compiler-ir-use-borrowed-push! out vars? (CallArg) (& pair.first))
      (compiler-ir-use-borrowed-push! out vars? (CallArg) (& pair.second))]
    [(or (Array values) (Sret values _))
      (let
        [count : i64 (array-length values)]
        [index : i64 0]
        (while (< index count)
          (compiler-ir-use-borrowed-push!
            out
            vars?
            (CallArg)
            (& (array-ref values index)))
          (set! index (+ index 1))))]))

;: Collect uses after the short decoder has reported a complex instruction.
(define (compiler-ir-instr-complex-uses-into!
  [instr : (& instr CompilerIrInstr)]
  [vars? : bool]
  [out : (&mut out CompilerIrUseList)]) : unit
  (match instr
    [(or (Call _ _ args _) (TailCall _ args _) (Syscall _ args))
      (compiler-ir-call-args-borrowed-uses-push! out vars? args)]
    [(Phi _ inputs _)
      (let
        [index : i64 0]
        (while (< index inputs.len)
          (let
            [inp (compiler-ir-phi-input-seq-borrow inputs index)]
            (compiler-ir-use-borrowed-push! out vars? (PhiInput) (& inp.value)))
          (set! index (+ index 1))))]
    [(Return maybe)
      (match maybe
        [(Some value) (compiler-ir-use-borrowed-push! out vars? (Scalar) value)]
        [(No) unit])]
    [(Pack _ words _)
      (let
        [index : i64 0]
        (while (< index words.len)
          (compiler-ir-use-borrowed-push!
            out
            vars?
            (Scalar)
            (& (array-ref words.slots index)))
          (set! index (+ index 1))))]
    [(TailCallIndirect callee args _)
      (compiler-ir-use-borrowed-push! out vars? (Address) callee)
      (compiler-ir-call-args-borrowed-uses-push! out vars? args)]
    [(CallIndirect payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.callee))
      (compiler-ir-call-args-borrowed-uses-push! out vars? (& payload.args))]
    [(CallIndirectC payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.callee))
      (compiler-ir-call-args-borrowed-uses-push! out vars? (& payload.args))]
    [(CallCAbiStoreResult payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.base))
      (compiler-ir-call-args-borrowed-uses-push! out vars? (& payload.args))]
    [(CallIndirectCAbiStoreResult payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.base))
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.callee))
      (compiler-ir-call-args-borrowed-uses-push! out vars? (& payload.args))]
    [(SpmdCall payload)
      (compiler-ir-use-borrowed-push! out vars? (Mask) (& payload.active-mask))
      (let
        [index : i64 0]
        (while (< index payload.args.len)
          (match (& (array-ref payload.args.slots index))
            [(Arg class value _)
              (compiler-ir-use-borrowed-push!
                out
                vars?
                (compiler-ir-spmd-value-class-role class)
                value)])
          (set! index (+ index 1))))]
    [(VectorBinOp payload)
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.lhs))
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.rhs))]
    [(VectorUnOp payload)
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.src))]
    [(VectorPrefix payload)
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.src))
      (compiler-ir-use-borrowed-push! out vars? (Scalar) (& payload.carry))]
    [(VectorCompare payload)
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.lhs))
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.rhs))]
    [(Select payload)
      (compiler-ir-use-borrowed-push! out vars? (Mask) (& payload.mask))
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.on-true))
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.on-false))]
    [(VectorStore payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.base))
      (compiler-ir-use-borrowed-push! out vars? (Scalar) (& payload.index))
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.value))]
    [(PredicatedStore payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.base))
      (compiler-ir-use-borrowed-push! out vars? (Scalar) (& payload.index))
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.value))
      (compiler-ir-use-borrowed-push! out vars? (Mask) (& payload.mask))]
    [(PredicatedLoad payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.base))
      (compiler-ir-use-borrowed-push! out vars? (Scalar) (& payload.index))
      (compiler-ir-use-borrowed-push! out vars? (Mask) (& payload.mask))]
    [(GatherLoad payload)
      (compiler-ir-use-borrowed-push! out vars? (Address) (& payload.base))
      (compiler-ir-use-borrowed-push!
        out
        vars?
        (Address)
        (& payload.index-base))
      (compiler-ir-use-borrowed-push! out vars? (Scalar) (& payload.index))]
    [(VectorShuffle payload)
      (compiler-ir-use-borrowed-push! out vars? (Vector) (& payload.source))
      (compiler-ir-use-borrowed-push!
        out
        vars?
        (Vector)
        (& payload.selector-low))
      (match (& payload.selector-high)
        [(Some value) (compiler-ir-use-borrowed-push! out vars? (Vector) value)]
        [(No) unit])
      (compiler-ir-use-borrowed-push!
        out
        vars?
        (Scalar)
        (& payload.active-lanes))]
    [(or (Alloc _ _) (Jump _) (LaneId _ _ _) (AddrOf _ _ _) (EntryArgc _)
         (EntryArgv _) (EntryEnvp _) (Gep _ _ _ _) (StorePtr _ _ _)
         (StoreOwned _ _ _) (VectorLoad _ _ _ _ _) (BinOp _ _ _ _ _)
         (BoundsCheck _ _ _) (TailMask _ _ _ _) (CpuId _ _ _ _)
         (CopyBytes _ _ _) (MaskBinOp _ _ _ _ _) (Mov _ _ _) (Cast _ _ _ _)
         (UnOp _ _ _ _) (Word _ _ _ _) (Store _ _ _) (Bitcast _ _ _ _)
         (Splat _ _ _ _) (Xgetbv _ _) (Load _ _ _) (Branch _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _) (TotalEnumBranch _ _ _)
         (VectorReduce _ _ _ _ _) (MaskNot _ _ _) (MaskReduce _ _ _ _))
      unit]))

;; The uses of `instr`, in operand order: its var uses too when `vars?`.
(define (compiler-ir-instr-uses-with-into!
  [instr : (& instr CompilerIrInstr)]
  [vars? : bool]
  [out : (&mut out CompilerIrUseList)]) : unit
  (unless
    (compiler-ir-instr-decode-short-uses instr collect vars? out false)
    (compiler-ir-instr-complex-uses-into! instr vars? out)))

;: Append the var and symbol uses of `instr` to `out`, in operand order.
(define (compiler-ir-instr-uses-into!
  [instr : (& instr CompilerIrInstr)]
  [out : (&mut out CompilerIrUseList)]) : unit
  (compiler-ir-instr-uses-with-into! instr true out))

;: Append the symbol uses of `instr` (globals, functions, runtime globals) to
;: `out`, in operand order. A program-wide symbol scan collects these: most
;: instructions name only vars and constants, so `out` stays empty for them and
;: a fresh `out` per instruction allocates nothing.
(define (compiler-ir-instr-symbol-uses-into!
  [instr : (& instr CompilerIrInstr)]
  [out : (&mut out CompilerIrUseList)]) : unit
  (compiler-ir-instr-uses-with-into! instr false out))

;: Whether a short instruction's operands are all vars and constants.
(define (compiler-ir-short-var-uses-symbol-free?
  [short : (& short CompilerIrShortVarUses)]) : bool
  (and short.fits? (>= short.first -1) (>= short.second -1)))

;: The value a use names.
(define (compiler-ir-use-value [use : (& use CompilerIrUse)]) : CompilerIrValue
  (match use.kind
    [(VarUse) (Var use.id)]
    [(GlobalUse) (Global use.id)]
    [(GlobalAddrUse) (GlobalAddr use.id)]
    [(FunctionUse) (Function use.id)]
    [(RuntimeGlobalUse) (RuntimeGlobal use.id)]
    [(NoUse) (Unit)]))

(define (compiler-ir-use-names?
  [use : (& use CompilerIrUse)]
  [value : (& value CompilerIrValue)]) : bool
  (let
    [named : CompilerIrUse (compiler-ir-value-use (Scalar) value)]
    (and (= named.id use.id) (= named.kind use.kind))))

(define (compiler-ir-value-collected? [value : (& value CompilerIrValue)]) : bool
  (match value
    [(or (Var _) (Global _) (GlobalAddr _) (Function _) (RuntimeGlobal _)) true]
    [_ false]))

;; Labels in compiler-ir-instr-map order: a phi's input labels, a branch's
;; true then false label, a switch's case labels, default and (when present)
;; trap label, a BoundsCheck success label.
(define (compiler-ir-instr-labels-into!
  [instr : (& instr CompilerIrInstr)]
  [out : (&mut out CompilerIrIdList)]) : unit
  (match instr
    [(Jump label) (compiler-ir-id-push! out label)]
    [(or (Branch _ on-true on-false) (TotalEnumBranch _ on-true on-false))
      (compiler-ir-id-push! out on-true)
      (compiler-ir-id-push! out on-false)]
    [(BoundsCheck _ _ ok-label) (compiler-ir-id-push! out ok-label)]
    [(Switch _ _ cases default-label)
      (compiler-ir-switch-case-labels-into! cases out)
      (compiler-ir-id-push! out default-label)]
    [(TotalEnumSwitch _ _ cases default-label trap-label)
      (compiler-ir-switch-case-labels-into! cases out)
      (compiler-ir-id-push! out default-label)
      (when
        (!= trap-label (compiler-ir-label-none))
        (compiler-ir-id-push! out trap-label))]
    [(Phi _ inputs _)
      (for [index (iterator.range 0 inputs.len)]
        (compiler-ir-id-push!
          out
          (compiler-ir-phi-input-seq-borrow inputs index).label))]
    [_ unit]))

(define (compiler-ir-switch-case-labels-into!
  [cases : (& cases CompilerIrSwitchCaseSeq)]
  [out : (&mut out CompilerIrIdList)]) : unit
  (for [index (iterator.range 0 cases.len)]
    (match (compiler-ir-switch-case-seq-borrow cases index)
      [(Case _ label) (compiler-ir-id-push! out label)])))

;: One instruction rewrite: `compiler-ir-instr-rewrite-begin!` collects the
;: uses, the pass records the replacements it wants (`-use!`, `-label!` after
;: `-labels!`, `-def!`) and `compiler-ir-instr-rewrite-finish` rebuilds the
;: instruction, or returns it untouched when nothing was replaced.
(defstruct CompilerIrInstrRewrite
  (uses CompilerIrUseList)
  (values CompilerIrMaybeValueList)
  (labels CompilerIrIdList)
  (dst i64)
  (changed? bool)
  (use-at i64)
  (label-at i64))

(define (compiler-ir-instr-rewrite-new) : CompilerIrInstrRewrite
  (CompilerIrInstrRewrite
    (compiler-ir-use-list-new)
    (compiler-ir-maybe-value-list-new)
    (compiler-ir-id-list-new)
    -1
    false
    0
    0))

(define (compiler-ir-instr-rewrite-begin!
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [instr : (& instr CompilerIrInstr)]) : unit
  (set! rw.uses.len 0)
  (set! rw.values.len 0)
  (set! rw.labels.len 0)
  (set! rw.dst -1)
  (set! rw.changed? false)
  (set! rw.use-at 0)
  (set! rw.label-at 0)
  (compiler-ir-instr-uses-into! instr (&mut rw.uses)))

(define (compiler-ir-instr-rewrite-use-at
  [rw : (& rw CompilerIrInstrRewrite)]
  [index : i64]) : CompilerIrUse
  (compiler-ir-use-list-get (& rw.uses) index (compiler-ir-use-fallback)))

;: Replace use `index` by `value`; a value naming the use itself keeps it.
(define (compiler-ir-instr-rewrite-use!
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [index : i64]
  [value : CompilerIrValue]) : unit
  (unless
    (compiler-ir-use-names?
      (& (compiler-ir-instr-rewrite-use-at rw index))
      (& value))
    (when
      (= (array-length rw.values.slots) 0)
      (set! rw.values.slots (__tl_make-array CompilerIrMaybeValue 4)))
    (while (< rw.values.len index)
      (compiler-ir-maybe-value-list-push (&mut rw.values) (No)))
    (compiler-ir-maybe-value-list-push (&mut rw.values) (Some value))
    (set! rw.changed? true)))

;: Collect the labels for `compiler-ir-instr-rewrite-label!`.
(define (compiler-ir-instr-rewrite-labels!
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [instr : (& instr CompilerIrInstr)]) : unit
  (compiler-ir-instr-labels-into! instr (&mut rw.labels)))

(define (compiler-ir-instr-rewrite-label!
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [index : i64]
  [label : i64]) : unit
  (when
    (!= label (compiler-ir-id-list-get (& rw.labels) index label))
    (set! (array-ref rw.labels.slots index) label)
    (set! rw.changed? true)))

;: Redefine the destination as `dst`.
(define (compiler-ir-instr-rewrite-def!
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [dst : i64]) : unit
  (set! rw.dst dst)
  (set! rw.changed? true))

(define (compiler-ir-rewrite-next-use
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [_role : CompilerIrOperandRole]
  [value : CompilerIrValue]) : CompilerIrValue
  (if (compiler-ir-value-collected? (& value))
    (let
      [index : i64 rw.use-at]
      (set! rw.use-at (+ index 1))
      (if (< index rw.values.len)
        (match (replace! (array-ref rw.values.slots index) (No))
          [(Some replaced) replaced]
          [(No) value])
        value))
    value))

(define (compiler-ir-rewrite-next-def
  [rw : (& rw CompilerIrInstrRewrite)]
  [dst : i64]) : i64
  (if (< rw.dst 0)
    dst
    rw.dst))

(define (compiler-ir-rewrite-next-label
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [label : i64]) : i64
  (let
    [index : i64 rw.label-at]
    (set! rw.label-at (+ index 1))
    (compiler-ir-id-list-get (& rw.labels) index label)))

;: `instr` with the recorded replacements; `instr` itself when there are none.
(define (compiler-ir-instr-rewrite-finish
  [rw : (&mut rw CompilerIrInstrRewrite)]
  [instr : CompilerIrInstr]) : CompilerIrInstr
  (if rw.changed?
    (compiler-ir-instr-map
      instr
      compiler-ir-rewrite-next-use
      compiler-ir-rewrite-next-def
      _
      compiler-ir-rewrite-next-label
      rw)
    instr))

;: Control-flow successor labels of a terminator, not deduplicated: a Jump
;: target, a branch's true then false label, a switch's default label, a
;: TotalEnumSwitch trap label unless -1 (label-none, literal for in-module use),
;: then the case labels in order. A BoundsCheck success label is not an edge.
(defmacro (compiler-ir-instr-visit-successors
  [instr : Expr]
  [visitor : Expr]
  [contexts : Expr ...]) : unit
  `(match ,instr
    [(compiler_ir_types.CompilerIrInstr.Mov _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Alloc _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.AddrOf _ _ _storage-words) unit]
    [(compiler_ir_types.CompilerIrInstr.Gep _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Load _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.StoreOwned _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.StorePtr _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.CopyBytes _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.BoundsCheck _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Cast _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Bitcast _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.BinOp _ _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.UnOp _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.LaneId _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Splat _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorBinOp _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorUnOp _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorPrefix _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorReduce _ _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorCompare _) unit]
    [(compiler_ir_types.CompilerIrInstr.MaskBinOp _ _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.MaskNot _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.MaskReduce _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Select _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorLoad _ _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorStore _) unit]
    [(compiler_ir_types.CompilerIrInstr.PredicatedStore _) unit]
    [(compiler_ir_types.CompilerIrInstr.PredicatedLoad _) unit]
    [(compiler_ir_types.CompilerIrInstr.GatherLoad _) unit]
    [(compiler_ir_types.CompilerIrInstr.VectorShuffle _) unit]
    [(compiler_ir_types.CompilerIrInstr.TailMask _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.EntryArgc _) unit]
    [(compiler_ir_types.CompilerIrInstr.EntryArgv _) unit]
    [(compiler_ir_types.CompilerIrInstr.EntryEnvp _) unit]
    [(compiler_ir_types.CompilerIrInstr.CpuId _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Xgetbv _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Syscall _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Call _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.CallIndirect _) unit]
    [(compiler_ir_types.CompilerIrInstr.CallIndirectC _) unit]
    [(compiler_ir_types.CompilerIrInstr.CallCAbiStoreResult _) unit]
    [(compiler_ir_types.CompilerIrInstr.CallIndirectCAbiStoreResult _) unit]
    [(compiler_ir_types.CompilerIrInstr.SpmdCall _) unit]
    [(compiler_ir_types.CompilerIrInstr.TailCall _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Store _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Jump label) (,visitor ,@contexts label)]
    [(compiler_ir_types.CompilerIrInstr.Branch _ true-label false-label)
      (,visitor ,@contexts true-label)
      (,visitor ,@contexts false-label)]
    [(compiler_ir_types.CompilerIrInstr.TotalEnumBranch
      _
      true-label
      false-label)
      (,visitor ,@contexts true-label)
      (,visitor ,@contexts false-label)]
    [(compiler_ir_types.CompilerIrInstr.Return _) unit]
    [(compiler_ir_types.CompilerIrInstr.Phi _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Pack _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Word _ _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.TailCallIndirect _ _ _) unit]
    [(compiler_ir_types.CompilerIrInstr.Switch _ _ cases default-label)
      (,visitor ,@contexts default-label)
      (compiler-ir-switch-cases-visit cases ,visitor ,@contexts)]
    [(compiler_ir_types.CompilerIrInstr.TotalEnumSwitch
      _
      _
      cases
      default-label
      trap-label)
      (,visitor ,@contexts default-label)
      (if (= trap-label -1)
        unit
        (,visitor ,@contexts trap-label))
      (compiler-ir-switch-cases-visit cases ,visitor ,@contexts)]))

;; --- Same-program private SPMD ABI (#7405) ------------------------------------
;;
;; Construction, clone, equality, rendering, and integrity checks for
;; `CompilerIrSpmdPrivateAbi`. The checks run in three places:
;; `compiler-ir-spmd-private-abi-shape-error` on one descriptor alone,
;; `compiler-ir-spmd-private-abi-signature-error` against the helper's own
;; signature, and `compiler-ir-spmd-private-call-error` against one call's
;; payload. `compiler-ir-spmd-private-abi-program-error` composes them over a
;; whole program and also requires each same-program call to carry exactly its
;; callee's descriptor. Every message names the function or call it is about and
;; one mismatched field; none renders IR.
(compiler-ir-dense-builder
  CompilerIrSpmdPrivateParam
  CompilerIrSpmdPrivateParamSeq
  CompilerIrSpmdPrivateParamSeq
  compiler-ir-spmd-private-param-seq
  _
  _)

(define (compiler-ir-spmd-private-param-seq-borrow
  [seq : (& seq CompilerIrSpmdPrivateParamSeq)]
  [index : i64]) : (& seq CompilerIrSpmdPrivateParam)
  (& (array-ref seq.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-spmd-private-param-seq-ref
  [seq : (& CompilerIrSpmdPrivateParamSeq)]
  [index : i64]) : CompilerIrSpmdPrivateParam
  (compiler-ir-array-shared-view seq.slots index))

(define (compiler-ir-function-abi-private [abi : CompilerIrSpmdPrivateAbi]) : CompilerIrFunctionAbi
  (SpmdPrivate (box abi)))

(define (compiler-ir-spmd-call-origin-private [abi : CompilerIrSpmdPrivateAbi]) : CompilerIrSpmdCallOrigin
  (Private (box abi)))

(define (compiler-ir-function-abi-ordinary? [abi : (& CompilerIrFunctionAbi)]) : bool
  (match abi
    [(Ordinary) true]
    [(ReturnStorage _) true]
    [(SpmdPrivate _) false]))

;; The number of `Source` parameters, which is also the source parameter count.
(define (compiler-ir-spmd-private-abi-source-count
  [abi : (& CompilerIrSpmdPrivateAbi)]) : i64
  (let
    [count : i64 0]
    (for [index (iterator.range 0 abi.params.len)]
      (match (compiler-ir-spmd-private-param-seq-borrow abi.params index)
        [(Param _ (Source _ _ _) _) (+= count 1)]
        [_ unit]))
    count))

;; --- clone ---
(define (compiler-ir-clone-spmd-private-param
  [pools : ast.AstNodePoolContext]
  [param : (& CompilerIrSpmdPrivateParam)]) : CompilerIrSpmdPrivateParam
  (match (owned_view.compiler-owned-reference-shared-view param)
    [(Param ordinal role ty)
      (Param
        ordinal
        (match role
          [(ActiveMask) (ActiveMask)]
          [(Source source class source-ty)
            (Source
              source
              (compiler-ir-clone-spmd-value-class class)
              (compiler-ir-clone-type pools source-ty))]
          [(IndexBase) (IndexBase)])
        (compiler-ir-clone-type pools ty))]))

(define (compiler-ir-clone-spmd-private-abi
  [pools : ast.AstNodePoolContext]
  [abi : CompilerIrSpmdPrivateAbi]) : CompilerIrSpmdPrivateAbi
  (let
    [params : CompilerIrSpmdPrivateParamSeq
      (compiler-ir-spmd-private-param-seq-with-capacity abi.params.len)]
    (for [index (iterator.range 0 abi.params.len)]
      (compiler-ir-spmd-private-param-seq-push!
        (&mut params)
        (compiler-ir-clone-spmd-private-param
          pools
          (compiler-ir-spmd-private-param-seq-borrow abi.params index))))
    (CompilerIrSpmdPrivateAbi
      (match abi.schema
        [(V1) (V1)])
      (compiler-ir-symbol-clone abi.callee)
      (compiler-ir-clone-spmd-backend abi.backend)
      abi.lanes
      params
      (match abi.index
        [(None) (None)]
        [(ReuseSource source) (ReuseSource source)]
        [(Appended ordinal) (Appended ordinal)])
      (match abi.result
        [(Unit) (Unit)]
        [(Value class ty)
          (Value
            (compiler-ir-clone-spmd-value-class class)
            (compiler-ir-clone-type pools ty))]))))

(define (compiler-ir-clone-return-storage-abi
  [pools : ast.AstNodePoolContext]
  [abi : CompilerIrReturnStorageAbi]) : CompilerIrReturnStorageAbi
  (CompilerIrReturnStorageAbi
    abi.convention
    abi.index
    abi.bytes
    abi.alignment
    (compiler-ir-clone-type pools abi.output)
    (compiler-ir-clone-type pools abi.physical-result)
    (compiler-ir-clone-type-list pools abi.physical-params)
    (compiler-ir-clone-type pools abi.source-signature)))

(define (compiler-ir-clone-return-storage
  [pools : ast.AstNodePoolContext]
  [storage : CompilerIrReturnStorage]) : CompilerIrReturnStorage
  (match storage
    [(CompilerIrReturnStorage.None) (CompilerIrReturnStorage.None)]
    [(CompilerIrReturnStorage.Some abi)
      (CompilerIrReturnStorage.Some
        (box (compiler-ir-clone-return-storage-abi pools (deref abi))))]))

(define (compiler-ir-clone-function-abi
  [pools : ast.AstNodePoolContext]
  [abi : (& CompilerIrFunctionAbi)]) : CompilerIrFunctionAbi
  (match (owned_view.compiler-owned-reference-shared-view abi)
    [(Ordinary) (Ordinary)]
    [(ReturnStorage storage)
      (ReturnStorage
        (box (compiler-ir-clone-return-storage-abi pools (deref storage))))]
    [(SpmdPrivate private-box)
      (compiler-ir-function-abi-private
        (compiler-ir-clone-spmd-private-abi pools (deref private-box)))]))

(define (compiler-ir-clone-spmd-call-origin
  [pools : ast.AstNodePoolContext]
  [origin : (& CompilerIrSpmdCallOrigin)]) : CompilerIrSpmdCallOrigin
  (match (owned_view.compiler-owned-reference-shared-view origin)
    [(Private private-box)
      (compiler-ir-spmd-call-origin-private
        (compiler-ir-clone-spmd-private-abi pools (deref private-box)))]
    [(Imported selected-box)
      (Imported
        (box (clone-compiler-ir-imported-spmd-call (& (deref selected-box)))))]))

;; --- equality ---
(define (compiler-ir-spmd-backend-eq?
  [left : CompilerIrSpmdBackend]
  [right : CompilerIrSpmdBackend]) : bool
  (match left
    [(Scalar)
      (match right
        [(Scalar) true]
        [_ false])]
    [(Sse2)
      (match right
        [(Sse2) true]
        [_ false])]
    [(Avx2)
      (match right
        [(Avx2) true]
        [_ false])]
    [(Avx512)
      (match right
        [(Avx512) true]
        [_ false])]))

(define (compiler-ir-spmd-value-class-eq?
  [left : CompilerIrSpmdValueClass]
  [right : CompilerIrSpmdValueClass]) : bool
  (match left
    [(Uniform)
      (match right
        [(Uniform) true]
        [_ false])]
    [(Varying)
      (match right
        [(Varying) true]
        [_ false])]
    [(Mask)
      (match right
        [(Mask) true]
        [_ false])]))

(define (compiler-ir-spmd-private-param-eq?
  [bases : i64]
  [left : (& CompilerIrSpmdPrivateParam)]
  [right : (& CompilerIrSpmdPrivateParam)]) : bool
  (match (owned_view.compiler-owned-reference-shared-view left)
    [(Param left-ordinal left-role left-ty)
      (match (owned_view.compiler-owned-reference-shared-view right)
        [(Param right-ordinal right-role right-ty)
          (and
            (= left-ordinal right-ordinal)
            (ast.ast-type-eq-with-seg-bases? bases left-ty right-ty)
            (match left-role
              [(ActiveMask)
                (match right-role
                  [(ActiveMask) true]
                  [_ false])]
              [(IndexBase)
                (match right-role
                  [(IndexBase) true]
                  [_ false])]
              [(Source left-source left-class left-source-ty)
                (match right-role
                  [(Source right-source right-class right-source-ty)
                    (and
                      (= left-source right-source)
                      (compiler-ir-spmd-value-class-eq? left-class right-class)
                      (ast.ast-type-eq-with-seg-bases?
                        bases
                        left-source-ty
                        right-source-ty))]
                  [_ false])]))])]))

(define (compiler-ir-spmd-private-index-eq?
  [left : CompilerIrSpmdPrivateIndex]
  [right : CompilerIrSpmdPrivateIndex]) : bool
  (match left
    [(None)
      (match right
        [(None) true]
        [_ false])]
    [(ReuseSource left-source)
      (match right
        [(ReuseSource right-source) (= left-source right-source)]
        [_ false])]
    [(Appended left-ordinal)
      (match right
        [(Appended right-ordinal) (= left-ordinal right-ordinal)]
        [_ false])]))

(define (compiler-ir-spmd-private-result-eq?
  [bases : i64]
  [left : (& CompilerIrSpmdPrivateResult)]
  [right : (& CompilerIrSpmdPrivateResult)]) : bool
  (match (owned_view.compiler-owned-reference-shared-view left)
    [(Unit)
      (match right
        [(Unit) true]
        [_ false])]
    [(Value left-class left-ty)
      (match (owned_view.compiler-owned-reference-shared-view right)
        [(Value right-class right-ty)
          (and
            (compiler-ir-spmd-value-class-eq? left-class right-class)
            (ast.ast-type-eq-with-seg-bases? bases left-ty right-ty))]
        [_ false])]))

;; Structural equality of two descriptors, field by field. Types compare
;; structurally, not by spelling.
(define (compiler-ir-spmd-private-abi-eq?
  [bases : i64]
  [left : CompilerIrSpmdPrivateAbi]
  [right : CompilerIrSpmdPrivateAbi]) : bool
  (and
    (match left.schema
      [(V1)
        (match right.schema
          [(V1) true])])
    (compiler-ir-symbol-eq? left.callee right.callee)
    (compiler-ir-spmd-backend-eq? left.backend right.backend)
    (= left.lanes right.lanes)
    (= left.params.len right.params.len)
    (let
      [same : bool true]
      [index : i64 0]
      (while (and same (< index left.params.len))
        (set!
          same
          (compiler-ir-spmd-private-param-eq?
            bases
            (compiler-ir-spmd-private-param-seq-borrow left.params index)
            (compiler-ir-spmd-private-param-seq-borrow right.params index)))
        (+= index 1))
      same)
    (compiler-ir-spmd-private-index-eq? left.index right.index)
    (compiler-ir-spmd-private-result-eq? bases (& left.result) (& right.result))))

;; --- rendering ---
(define (compiler-ir-spmd-private-param-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [param : (& CompilerIrSpmdPrivateParam)]) : String
  (match param
    [(Param ordinal role ty)
      (str_cat.str-cat
        (string.int->string ordinal)
        " "
        (match role
          [(ActiveMask) "active-mask"]
          [(IndexBase) "index-base"]
          [(Source source class source-ty)
            (str_cat.str-cat
              "source "
              (string.int->string source)
              " "
              (compiler-ir-spmd-value-class-render class)
              " "
              (compiler-ir-type-render
                structural-session
                type-segment-bases
                (& source-ty)))])
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]))

;; One stable line of text per descriptor, shared by the function header and
;; the call. Two descriptors render identically exactly when they are equal.
(define (compiler-ir-spmd-private-abi-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [abi : CompilerIrSpmdPrivateAbi]) : String
  (let
    [buf : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (str_cat.str-cat
          (match abi.schema
            [(V1) "spmd-private-v1"])
          " @"
          (compiler-ir-symbol-text abi.callee)
          " "
          (compiler-ir-spmd-backend-render abi.backend)
          " lanes "
          (string.int->string abi.lanes)
          " ["))]
    (for [index (iterator.range 0 abi.params.len)]
      (if (> index 0)
        (set! buf (text_buf.append buf ", "))
        unit)
      (set!
        buf
        (text_buf.append
          buf
          (compiler-ir-spmd-private-param-render
            structural-session
            type-segment-bases
            (compiler-ir-spmd-private-param-seq-borrow abi.params index)))))
    (text_buf.render
      (text_buf.append
        buf
        (str_cat.str-cat
          "] index "
          (match abi.index
            [(None) "none"]
            [(ReuseSource source)
              (str_cat.str-cat "source " (string.int->string source))]
            [(Appended ordinal)
              (str_cat.str-cat "appended " (string.int->string ordinal))])
          " result "
          (match abi.result
            [(Unit) "unit"]
            [(Value class ty)
              (str_cat.str-cat
                (compiler-ir-spmd-value-class-render class)
                " "
                (compiler-ir-type-render
                  structural-session
                  type-segment-bases
                  (& ty)))]))))))

;; --- integrity ---
(define (compiler-ir-spmd-type-bool? [ty : (& ast.AstType)]) : bool
  (match ty
    [(Bool) true]
    [_ false]))

(define (compiler-ir-spmd-type-unit? [ty : (& ast.AstType)]) : bool
  (match ty
    [(Unit) true]
    [_ false]))

(define (compiler-ir-spmd-type-i64? [ty : (& ast.AstType)]) : bool
  (match ty
    [(I64) true]
    [_ false]))

(define (compiler-ir-spmd-lanes-error
  [backend : CompilerIrSpmdBackend]
  [lanes : i64]) : String
  (match backend
    [(Scalar)
      (if (= lanes 1)
        ""
        (str_cat.str-cat
          "scalar descriptor has "
          (string.int->string lanes)
          " lanes, not 1"))]
    [_
      (if (and (>= lanes 2) (<= lanes 64) (= (bit-and lanes (- lanes 1)) 0))
        ""
        (str_cat.str-cat
          (compiler-ir-spmd-backend-render backend)
          " descriptor has "
          (string.int->string lanes)
          " lanes, not a power of two from 2 to 64"))]))

(define (compiler-ir-spmd-private-param-shape-error
  [abi : (& CompilerIrSpmdPrivateAbi)]
  [index : i64]) : String
  (match (compiler-ir-spmd-private-param-seq-borrow abi.params index)
    [(Param ordinal role ty)
      (cond
        [(not (= ordinal index))
          (str_cat.str-cat
            "physical parameter "
            (string.int->string index)
            " records ordinal "
            (string.int->string ordinal))]
        [else
          (match role
            [(ActiveMask)
              (cond
                [(not (= index 0))
                  (str_cat.str-cat
                    "active mask at physical parameter "
                    (string.int->string index)
                    ", not 0")]
                [(not (compiler-ir-spmd-type-bool? (& ty)))
                  "active mask parameter is not bool"]
                [else ""])]
            [(Source source class source-ty)
              (cond
                [(= index 0) "physical parameter 0 is not the active mask"]
                [(not (= source (- index 1)))
                  (str_cat.str-cat
                    "physical parameter "
                    (string.int->string index)
                    " maps source parameter "
                    (string.int->string source)
                    ", not "
                    (string.int->string (- index 1)))]
                [(and
                    (compiler-ir-spmd-value-class-eq? class (Mask))
                    (not (compiler-ir-spmd-type-bool? (& source-ty))))
                  (str_cat.str-cat
                    "mask source parameter "
                    (string.int->string source)
                    " is not bool")]
                [(and
                    (compiler-ir-spmd-value-class-eq? class (Varying))
                    (compiler-ir-spmd-type-bool? (& source-ty)))
                  (str_cat.str-cat
                    "varying source parameter "
                    (string.int->string source)
                    " is bool; a varying bool is a mask")]
                [else ""])]
            [(IndexBase)
              (cond
                [(= index 0) "physical parameter 0 is not the active mask"]
                [(not (= index (- abi.params.len 1)))
                  (str_cat.str-cat
                    "index base at physical parameter "
                    (string.int->string index)
                    " is not the last parameter")]
                [(not (compiler-ir-spmd-type-i64? (& ty)))
                  "index base parameter is not i64"]
                [else ""])])])]))

(define (compiler-ir-spmd-private-index-error [abi : CompilerIrSpmdPrivateAbi]) : String
  (let
    [last-index-base? : bool
      (and
        (> abi.params.len 1)
        (match (compiler-ir-spmd-private-param-seq-borrow
          abi.params
          (- abi.params.len 1))
          [(Param _ (IndexBase) _) true]
          [_ false]))]
    [scalar? : bool (compiler-ir-spmd-backend-eq? abi.backend (Scalar))]
    (match abi.index
      [(None)
        (if last-index-base?
          "index base parameter without an appended index mapping"
          "")]
      [(ReuseSource source)
        (cond
          [scalar? "scalar descriptor maps a logical index"]
          [last-index-base? "index base parameter with a reused source index"]
          [(or
              (< source 0)
              (>= source (compiler-ir-spmd-private-abi-source-count (& abi))))
            (str_cat.str-cat
              "reused index source parameter "
              (string.int->string source)
              " is out of range")]
          [else
            (match (compiler-ir-spmd-private-param-seq-borrow
              abi.params
              (+ source 1))
              [(Param _ (Source _ class _) _)
                (if (compiler-ir-spmd-value-class-eq? class (Varying))
                  ""
                  (str_cat.str-cat
                    "reused index source parameter "
                    (string.int->string source)
                    " is not varying"))]
              [_
                (str_cat.str-cat
                  "reused index source parameter "
                  (string.int->string source)
                  " is not a source parameter")])])]
      [(Appended ordinal)
        (cond
          [scalar? "scalar descriptor maps a logical index"]
          [(not (= ordinal (- abi.params.len 1)))
            (str_cat.str-cat
              "appended index maps physical parameter "
              (string.int->string ordinal)
              ", not the last")]
          [(not last-index-base?)
            "appended index mapping without an index base parameter"]
          [else ""])])))

(define (compiler-ir-spmd-private-result-shape-error
  [result : (& CompilerIrSpmdPrivateResult)]) : String
  (match result
    [(Unit) ""]
    [(Value class ty)
      (cond
        [(compiler-ir-spmd-type-unit? (& ty)) "valued result has type unit"]
        [(and
            (compiler-ir-spmd-value-class-eq? class (Mask))
            (not (compiler-ir-spmd-type-bool? (& ty))))
          "mask result is not bool"]
        [(and
            (compiler-ir-spmd-value-class-eq? class (Varying))
            (compiler-ir-spmd-type-bool? (& ty)))
          "varying result is bool; a varying bool is a mask"]
        [else ""])]))

;; A descriptor's own consistency, independent of any function or call: lane
;; count for the backend, the active mask first, source parameters contiguous
;; and in source order, an index base only as the last parameter and only with
;; an appended index mapping, and a result whose class fits its type.
(define (compiler-ir-spmd-private-abi-shape-error
  [abi : CompilerIrSpmdPrivateAbi]) : String
  (let
    [lanes-error : String (compiler-ir-spmd-lanes-error abi.backend abi.lanes)]
    [param-error : String ""]
    [index : i64 0]
    (cond
      [(> (string.string-length lanes-error) 0) lanes-error]
      [(< abi.params.len 1) "descriptor has no active mask parameter"]
      [else
        (while (and
          (= (string.string-length param-error) 0)
          (< index abi.params.len))
          (set!
            param-error
            (compiler-ir-spmd-private-param-shape-error (& abi) index))
          (+= index 1))
        (if (> (string.string-length param-error) 0)
          param-error
          (let
            [index-error : String
              (compiler-ir-spmd-private-index-error
                (compiler-ir-global-shared-view abi))]
            (if (> (string.string-length index-error) 0)
              index-error
              (compiler-ir-spmd-private-result-shape-error (& abi.result)))))])))

;; The helper side: the descriptor must be well formed, name this function, and
;; agree with the actual signature parameter by parameter and on the return type.
(define (compiler-ir-spmd-private-abi-signature-error
  [name : i64]
  [params : CompilerIrParamSeq]
  [ret : ast.AstType]
  [abi : CompilerIrSpmdPrivateAbi]) : String
  (let
    [bases : i64 (ast.ast-node-pool-reader-type-segment-bases)]
    [shape-error : String
      (compiler-ir-spmd-private-abi-shape-error
        (compiler-ir-global-shared-view abi))]
    [problem : String ""]
    [index : i64 0]
    (cond
      [(> (string.string-length shape-error) 0) (set! problem shape-error)]
      [(not (compiler-ir-symbol-eq? abi.callee name))
        (set!
          problem
          (str_cat.str-cat
            "descriptor names callee @"
            (compiler-ir-symbol-text abi.callee)))]
      [(not (= params.len abi.params.len))
        (set!
          problem
          (str_cat.str-cat
            "descriptor has "
            (string.int->string abi.params.len)
            " physical parameters, the signature has "
            (string.int->string params.len)))]
      [else
        (while (and (= (string.string-length problem) 0) (< index params.len))
          (match (compiler-ir-param-seq-ref params index)
            [(Param _ param-ty _)
              (match (compiler-ir-spmd-private-param-seq-ref abi.params index)
                [(Param _ _ abi-ty)
                  (if (ast.ast-type-eq-with-seg-bases? bases param-ty abi-ty)
                    unit
                    (set!
                      problem
                      (str_cat.str-cat
                        "physical parameter "
                        (string.int->string index)
                        " type differs from the signature")))])])
          (+= index 1))
        (if (> (string.string-length problem) 0)
          unit
          (match abi.result
            [(Unit)
              (if (compiler-ir-spmd-type-unit? (& ret))
                unit
                (set! problem "unit result but the signature returns a value"))]
            [(Value _ ty)
              (if (ast.ast-type-eq-with-seg-bases? bases ret ty)
                unit
                (set! problem "result type differs from the signature"))]))])
    (if (= (string.string-length problem) 0)
      ""
      (str_cat.str-cat
        "private SPMD ABI of @"
        (compiler-ir-symbol-text name)
        ": "
        problem))))

(define (compiler-ir-spmd-private-call-arg-error
  [bases : i64]
  [abi : CompilerIrSpmdPrivateAbi]
  [args : CompilerIrSpmdCallArgSeq]
  [index : i64]) : String
  (match (owned_view.compiler-owned-element-view args.slots index)
    [(Arg arg-class _ arg-ty)
      (match (compiler-ir-spmd-private-param-seq-ref abi.params (+ index 1))
        [(Param _ role _)
          (match role
            [(Source _ class source-ty)
              (cond
                [(not (compiler-ir-spmd-value-class-eq? arg-class class))
                  (str_cat.str-cat
                    "argument "
                    (string.int->string index)
                    " is "
                    (compiler-ir-spmd-value-class-render arg-class)
                    ", the descriptor says "
                    (compiler-ir-spmd-value-class-render class))]
                [(not (ast.ast-type-eq-with-seg-bases? bases arg-ty source-ty))
                  (str_cat.str-cat
                    "argument "
                    (string.int->string index)
                    " type differs from the descriptor")]
                [else ""])]
            [(IndexBase)
              (if (and
                (compiler-ir-spmd-value-class-eq? arg-class (Uniform))
                (compiler-ir-spmd-type-i64? (& arg-ty)))
                ""
                (str_cat.str-cat
                  "argument "
                  (string.int->string index)
                  " is not the uniform i64 index base"))]
            [(ActiveMask)
              (str_cat.str-cat
                "argument "
                (string.int->string index)
                " maps the active mask")])])]))

;; The call side: a same-program call's payload against the descriptor it
;; carries. Arguments follow the physical parameters after the active mask, in
;; order; the active mask travels separately in the payload.
(define (compiler-ir-spmd-private-call-error
  [payload : CompilerIrInstrSpmdCallPayload]
  [abi : CompilerIrSpmdPrivateAbi]) : String
  (let
    [bases : i64 (ast.ast-node-pool-reader-type-segment-bases)]
    [shape-error : String
      (compiler-ir-spmd-private-abi-shape-error
        (compiler-ir-global-shared-view abi))]
    [problem : String ""]
    [index : i64 0]
    (cond
      [(> (string.string-length shape-error) 0) (set! problem shape-error)]
      [(not (compiler-ir-symbol-eq? payload.callee abi.callee))
        (set!
          problem
          (str_cat.str-cat
            "the descriptor names callee @"
            (compiler-ir-symbol-text abi.callee)))]
      [(not (compiler-ir-spmd-backend-eq? payload.backend abi.backend))
        (set!
          problem
          (str_cat.str-cat
            "call backend "
            (compiler-ir-spmd-backend-render payload.backend)
            ", the descriptor says "
            (compiler-ir-spmd-backend-render abi.backend)))]
      [(not (= payload.lanes abi.lanes))
        (set!
          problem
          (str_cat.str-cat
            "call has "
            (string.int->string payload.lanes)
            " lanes, the descriptor "
            (string.int->string abi.lanes)))]
      [(not
          (match payload.active-mask
            [(or (Var _) (Bool _)) true]
            [_ false]))
        (set! problem "active mask is not a bool value")]
      [(not (= payload.args.len (- abi.params.len 1)))
        (set!
          problem
          (str_cat.str-cat
            "call has "
            (string.int->string payload.args.len)
            " arguments, the descriptor "
            (string.int->string (- abi.params.len 1))))]
      [else
        (while (and
          (= (string.string-length problem) 0)
          (< index payload.args.len))
          (set!
            problem
            (compiler-ir-spmd-private-call-arg-error
              bases
              (compiler-ir-global-shared-view abi)
              (compiler-ir-global-shared-view payload.args)
              index))
          (+= index 1))
        (if (> (string.string-length problem) 0)
          unit
          (match payload.result
            [(Unit)
              (match abi.result
                [(Unit) unit]
                [_ (set! problem "unit call of a valued helper")])]
            [(Value _ class ty)
              (match abi.result
                [(Unit) (set! problem "valued call of a unit helper")]
                [(Value abi-class abi-ty)
                  (cond
                    [(not (compiler-ir-spmd-value-class-eq? class abi-class))
                      (set!
                        problem
                        (str_cat.str-cat
                          "result is "
                          (compiler-ir-spmd-value-class-render class)
                          ", the descriptor says "
                          (compiler-ir-spmd-value-class-render abi-class)))]
                    [(not (ast.ast-type-eq-with-seg-bases? bases ty abi-ty))
                      (set! problem "result type differs from the descriptor")]
                    [else unit])])]))])
    (if (= (string.string-length problem) 0)
      ""
      (str_cat.str-cat
        "private SPMD call to @"
        (compiler-ir-symbol-text payload.callee)
        ": "
        problem))))

;; --- whole program ---
;; Whether any function in `functions` has symbol `name`. Only failed private
;; call lookups ask, so a valid program never pays for the scan.
(define (compiler-ir-function-seq-names?
  [functions : (& CompilerIrFunctionSeq)]
  [name : i64]) : bool
  (let
    [found : bool false]
    [index : i64 0]
    (while (and (not found) (< index functions.len))
      (match (compiler-ir-array-shared-view functions.slots index)
        [(Function function-name _ _ _ _ _ _)
          (set! found (compiler-ir-symbol-eq? function-name name))])
      (+= index 1))
    found))

(define (compiler-ir-spmd-private-call-callee-error
  [functions : (& CompilerIrFunctionSeq)]
  [private-index : (& private-index ir_i64_i64_map.Map)]
  [caller : i64]
  [payload : CompilerIrInstrSpmdCallPayload]) : String
  (let
    [slot : i64
      (match (ir_i64_i64_map.get
        (& private-index)
        (compiler-ir-symbol-id payload.callee))
        [(LookupFound found) found]
        [(LookupMissing) -1])]
    [problem : String
      (match payload.origin
        [(Imported _)
          (if (>= slot 0)
            "imported call targets a same-program private helper"
            "")]
        [(Private private-box)
          (let
            [call-error : String
              (compiler-ir-spmd-private-call-error
                (compiler-ir-global-shared-view payload)
                (compiler-ir-box-shared-view private-box))]
            (cond
              [(> (string.string-length call-error) 0) call-error]
              [(< slot 0)
                (str_cat.str-cat
                  "private SPMD call to @"
                  (compiler-ir-symbol-text payload.callee)
                  (if (compiler-ir-function-seq-names? functions payload.callee)
                    ": the callee has the ordinary ABI"
                    ": no same-program private helper has that name"))]
              [else
                (match (compiler-ir-array-shared-view functions.slots slot)
                  [(Function _ _ _ _ _ function-abi _)
                    (match function-abi
                      [(SpmdPrivate helper-box)
                        (if (compiler-ir-spmd-private-abi-eq?
                          (ast.ast-node-pool-reader-type-segment-bases)
                          (deref private-box)
                          (deref helper-box))
                          ""
                          (str_cat.str-cat
                            "private SPMD call to @"
                            (compiler-ir-symbol-text payload.callee)
                            ": the call's descriptor differs from the helper's"))]
                      [_
                        (str_cat.str-cat
                          "private SPMD call to @"
                          (compiler-ir-symbol-text payload.callee)
                          ": the callee has the ordinary ABI")])])]))])]
    (if (= (string.string-length problem) 0)
      ""
      (str_cat.str-cat "in @" (compiler-ir-symbol-text caller) ": " problem))))

(define (compiler-ir-spmd-private-instr-seq-error
  [functions : (& CompilerIrFunctionSeq)]
  [private-index : (& private-index ir_i64_i64_map.Map)]
  [caller : i64]
  [instrs : (& CompilerIrInstrSeq)]) : String
  (let
    [problem : String ""]
    [index : i64 0]
    (while (and (= (string.string-length problem) 0) (< index instrs.len))
      (match (compiler-ir-array-shared-view instrs.slots index)
        [(SpmdCall payload-box)
          (set!
            problem
            (compiler-ir-spmd-private-call-callee-error
              functions
              private-index
              caller
              (deref payload-box)))]
        [_ unit])
      (+= index 1))
    problem))

(define (compiler-ir-spmd-private-block-list-error
  [functions : (& CompilerIrFunctionSeq)]
  [private-index : (& private-index ir_i64_i64_map.Map)]
  [caller : i64]
  [blocks : (& CompilerIrBlockList)]) : String
  (match blocks
    [(Array seq)
      (let
        [problem : String ""]
        [index : i64 0]
        (while (and (= (string.string-length problem) 0) (< index seq.len))
          (match (compiler-ir-array-shared-view seq.slots index)
            [(Block _ instrs)
              (set!
                problem
                (compiler-ir-spmd-private-instr-seq-error
                  functions
                  private-index
                  caller
                  (& instrs)))])
          (+= index 1))
        problem)]))

;; Whole-program private SPMD ABI admission. Every private helper's descriptor
;; must match its own signature; every same-program call must pass its payload
;; check and carry a descriptor structurally equal to its callee's; an imported
;; call may not target a same-program private helper. Returns "" or the first
;; problem, prefixed with the function it was found in.
(define (compiler-ir-spmd-private-abi-program-error
  [functions : (& CompilerIrFunctionSeq)]) : String
  (let
    [private-index : ir_i64_i64_map.Map (ir_i64_i64_map.with-capacity 8)]
    [problem : String ""]
    [index : i64 0]
    (while (and (= (string.string-length problem) 0) (< index functions.len))
      (match (compiler-ir-array-shared-view functions.slots index)
        [(Function name params ret _ _ function-abi _)
          (match function-abi
            [(Ordinary) unit]
            [(ReturnStorage _) unit]
            [(SpmdPrivate private-box)
              (set!
                problem
                (compiler-ir-spmd-private-abi-signature-error
                  name
                  params
                  ret
                  (deref private-box)))
              (ir_i64_i64_map.insert-ref!
                (&mut private-index)
                (compiler-ir-symbol-id name)
                index)])])
      (+= index 1))
    (set! index 0)
    (while (and (= (string.string-length problem) 0) (< index functions.len))
      (match (compiler-ir-array-shared-view functions.slots index)
        [(Function name _ _ _ blocks _ _)
          (set!
            problem
            (compiler-ir-spmd-private-block-list-error
              functions
              private-index
              name
              (& blocks)))])
      (+= index 1))
    problem))

;; Compare segments without assembling temporary strings on every optimizer
;; integrity pass. The imported catalog is immutable; successful verification
;; should not change the optimizer's allocation schedule or generated assembly.
(define (compiler-ir-spmd-call-segment-eq-at?
  [text : (& text str)]
  [start : i64]
  [segment : (& str)]) : bool
  (let
    [length : i64 (string.string-length segment)]
    [text-length : i64 (string.string-length text)]
    [index : i64 0]
    (if (or (< start 0) (> (+ start length) text-length))
      false
      (begin
        (while (and
          (< index length)
          (=
            (string.string-ref text (+ start index))
            (string.string-ref segment index)))
          (+= index 1))
        (= index length)))))

(define (compiler-ir-spmd-call-signature-args-end
  [signature : (& signature str)]
  [args : (& args CompilerIrSpmdCallArgSeq)]
  [bases : i64]
  [position : i64]) : i64
  (for [index (iterator.range 0 args.len)]
    (match (array-ref args.slots index)
      [(Arg _ _ ty)
        (let
          [type-name : String (compiler-ir-type-name bases ty)]
          [next : i64 (+ position 1 (string.string-length type-name))]
          (if (and
            (compiler-ir-spmd-call-segment-eq-at? signature position " ")
            (compiler-ir-spmd-call-segment-eq-at?
              signature
              (+ position 1)
              (& type-name)))
            (set! position next)
            (return -1)))]))
  position)

(define (compiler-ir-spmd-call-signature-valid?
  [signature : (& signature str)]
  [payload : (& payload CompilerIrInstrSpmdCallPayload)]) : bool
  (let
    [bases : i64 (ast.ast-node-pool-reader-type-segment-bases)]
    [end : i64
      (compiler-ir-spmd-call-signature-args-end
        signature
        (& payload.args)
        bases
        3)]
    [result-type : String
      (match payload.result
        [(Unit) "unit"]
        [(Value _ _ ty) (compiler-ir-type-name bases ty)])]
    (and
      (compiler-ir-spmd-call-segment-eq-at? signature 0 "(->")
      (compiler-ir-spmd-call-segment-eq-at? signature end " ")
      (compiler-ir-spmd-call-segment-eq-at? signature (+ end 1) (& result-type))
      (compiler-ir-spmd-call-segment-eq-at?
        signature
        (+ end 1 (string.string-length result-type))
        ")")
      (=
        (string.string-length signature)
        (+ end 2 (string.string-length result-type))))))

(define (compiler-ir-spmd-call-args-code-valid-from?
  [code : (& str)]
  [args : (& args CompilerIrSpmdCallArgSeq)]) : bool
  (for [index (iterator.range 0 args.len)]
    (match (array-ref args.slots index)
      [(Arg class _ _)
        (unless
          (=
            (string.string-ref code index)
            (match class
              [(Uniform) 'u']
              [_ 'v']))
          (return false))
        unit]))
  true)

;; Return an empty error when the call payload agrees with the descriptor its
;; origin carries: a same-program call's private ABI, or an imported call's
;; selected catalog row. This deliberately uses only the owned IR descriptor
;; and call payload, never loader/TLCI state. Whether a private call's
;; descriptor is its callee's is a whole-program question, answered by
;; `compiler-ir-spmd-private-abi-program-error`.
(define (compiler-ir-spmd-call-descriptor-error
  [payload : CompilerIrInstrSpmdCallPayload]) : String
  (match (owned_view.compiler-owned-shared-view payload.origin)
    [(Private private-box)
      (compiler-ir-spmd-private-call-error payload (deref private-box))]
    [(Imported selected-box)
      (let
        [selected : CompilerIrImportedSpmdCall (deref selected-box)]
        [backend : String
          (match payload.backend
            [(Scalar) "scalar"]
            [(Sse2) "sse2"]
            [(Avx2) "avx2"]
            [(Avx512) "avx512"])]
        (if (and
          (> (string.string-length selected.package-owner) 0)
          (> (string.string-length selected.package-version) 0)
          (> (string.string-length selected.canonical-helper) 0)
          (compiler-ir-spmd-call-signature-valid?
            selected.signature
            (& payload))
          (string.eq selected.abi "spmd-call-v1")
          (string.eq selected.backend backend)
          (or
            (and (string.eq backend "scalar") (= payload.lanes 1))
            (and
              (string.eq backend "sse2")
              (or
                (= payload.lanes 2)
                (= payload.lanes 4)
                (= payload.lanes 8)
                (= payload.lanes 16)))
            (and
              (string.eq backend "avx512")
              (or
                (= payload.lanes 8)
                (= payload.lanes 16)
                (= payload.lanes 32)
                (= payload.lanes 64))))
          (= selected.lanes payload.lanes)
          (= (string.string-length selected.args) payload.args.len)
          (compiler-ir-spmd-call-args-code-valid-from?
            (& selected.args)
            (& payload.args))
          (string.eq
            selected.result
            (match payload.result
              [(Unit) "unit"]
              [(Value _ class _)
                (match class
                  [(Uniform) "u"]
                  [_ "v"])]))
          (or
            (= selected.index-param -1)
            (and
              (>= selected.index-param 0)
              (< selected.index-param payload.args.len)
              (match (owned_view.compiler-owned-element-view
                payload.args.slots
                selected.index-param)
                [(Arg class _ ty)
                  (and
                    (match class
                      [(Varying) true]
                      [_ false])
                    (match ty
                      [(I64) true]
                      [_ false]))])))
          (=
            (string.string-length selected.link-symbol)
            (+
              4
              (string.string-length (compiler-ir-symbol-text payload.callee))))
          (compiler-ir-spmd-call-segment-eq-at? selected.link-symbol 0 "_tl_")
          (compiler-ir-spmd-call-segment-eq-at?
            selected.link-symbol
            4
            (& (compiler-ir-symbol-text payload.callee))))
          ""
          (str_cat.str-cat
            "IR SPMD catalog descriptor mismatch for package "
            selected.package-owner
            "@"
            selected.package-version
            " helper "
            selected.canonical-helper)))]))

(defstruct CompilerIrInstrSeq
  (slots (__tl_dyn-array CompilerIrInstr))
  (len i64))

(defenum CompilerIrBlock
  (Block i64 CompilerIrInstrSeq))

(defstruct CompilerIrBlockSeq
  (slots (__tl_dyn-array CompilerIrBlock))
  (len i64))

;; A function body's blocks in order, as one dense sequence. Recursive walkers
;; match `compiler-ir-block-list-view` with slice patterns; builders push into a
;; `CompilerIrBlockBuilder`.
(defenum CompilerIrBlockList
  (Array CompilerIrBlockSeq))

(defenum CompilerIrParam
  (Param String ast.AstType i64))

;; `$` is excluded by lex.is-symbol-char, so source cannot spell this name.
;; SPEC 2.3 makes `\x01` spell `x01`, not byte 1. The invalid-symbol prefix
;; separates hidden ABI parameters from users without runtime allocation.
(define (compiler-ir-hidden-sret-param-name) : String
  "$__sret")

;; A global initializer's hidden result pointer names the global's inline cell,
;; which every `Global g` read also reaches: the same ABI slot, but never the
;; exclusive caller-provided object `$__sret` promises the optimizer.
(define (compiler-ir-global-init-sret-param-name) : String
  "$__sret_cell")

(defstruct CompilerIrParamSeq
  (slots (__tl_dyn-array CompilerIrParam))
  (len i64))

(defenum CompilerIrFunction
  (Function
    i64
    CompilerIrParamSeq
    ast.AstType
    i64
    CompilerIrBlockList
    CompilerIrFunctionAbi
    bool))

(defstruct CompilerIrFunctionSeq
  (slots (__tl_dyn-array CompilerIrFunction))
  (len i64))

;; Where a global's value lives. `Word` cells hold the value itself (a
;; scalar, a float, a one-word handle, a pointer to static bytes) or, for a
;; register group, its words. `Inline size align` cells ARE a memory-class
;; aggregate: the symbol's address is the aggregate's address, so a read of
;; `Global g` yields that constant address and the `RuntimeGlobal`
;; initializer writes the value through its leading hidden result pointer.
(defenum CompilerIrGlobalStorage
  (Word)
  (Inline i64 i64))

(defenum CompilerIrGlobal
  (Global i64 ast.AstType CompilerIrValue CompilerIrGlobalStorage))

(defstruct CompilerIrGlobalSeq
  (slots (__tl_dyn-array CompilerIrGlobal))
  (len i64))

(defenum CompilerIrExtern
  ;; `name-id` is the resolved language-level identity and `source-name-id` is
  ;; its parser identity. `symbol-id` is the exact ABI/linker spelling interned
  ;; by the parser or generated-symbol owner. A non-function type declares
  ;; undefined data at that symbol. Defined cells belong to CompilerIrGlobal.
  ;; A data symbol of another TypeLisp object carries that global's storage,
  ;; so a read of an inline cell names its address; everything else is `Word`.
  (Extern
    i64
    i64
    String
    ast.AstType
    ast.AstExternAbi
    i64
    ast.AstExternLinkInputList
    bool
    CompilerIrReturnStorage
    bool
    CompilerIrGlobalStorage
    bool))

(defstruct CompilerIrExternSeq
  (slots (__tl_dyn-array CompilerIrExtern))
  (len i64))

(defenum CompilerIrProgram
  (Program
    CompilerIrGlobalSeq
    CompilerIrFunctionSeq
    CompilerIrExternSeq
    CompilerIrReturnStorageAuthority))

;; Canonical semantic evidence is owned separately from mutable IR assertions.
;; Only lowering's completed typed boundary captures this catalog. Text IR has
;; no authority; authored tests supply independent canonical fixture evidence.
(defstruct CompilerIrReturnStorageAuthorityData
  (stamp ast.AstTypePoolStamp)
  (intern-table i64)
  (intern-generation i64)
  (target i64)
  (catalog CompilerIrReturnStorageIndex))

(defenum CompilerIrReturnStorageAuthority
  (None)
  (Invalid String)
  (Captured (Box CompilerIrReturnStorageAuthorityData)))

(defstruct CompilerIrReturnStorageDeclaration
  (name i64)
  (signature ast.AstType)
  (c-abi? bool)
  (storage CompilerIrReturnStorage))

;; A catalog belongs to the program revision from which it was built. These
;; are declarations, never cached call-site proofs: operands and storage are
;; checked again against the current function when a declaration is consumed.
(defstruct CompilerIrReturnStorageIndex
  (names ir_i64_i64_map.Map)
  (declarations (__tl_dyn-array CompilerIrReturnStorageDeclaration))
  (len i64)
  (type-count i64)
  (problem String))

(define (compiler-ir-return-storage-index-empty) : CompilerIrReturnStorageIndex
  (CompilerIrReturnStorageIndex
    (ir_i64_i64_map.with-capacity 1)
    (__tl_make-array CompilerIrReturnStorageDeclaration 0)
    0
    -1
    ""))

(define (compiler-ir-type-pool-count [pools : ast.AstNodePoolContext]) : i64
  (match (ast.ast-node-pool-context-type-stamp pools)
    [(ast.AstMaybeTypePoolStamp.Some stamp) stamp.count]
    [(ast.AstMaybeTypePoolStamp.No) -1]))

(define (compiler-ir-return-storage-type-id-valid?
  [bases : i64]
  [count : i64]
  [id : i64]
  [budget : (&mut budget i64)]
  [depth : i64]) : bool
  (and
    (>= id 0)
    (< id count)
    (compiler-ir-return-storage-type-valid?
      bases
      count
      (ast.ast-type-segment-bases-get bases id)
      budget
      depth)))

(define (compiler-ir-return-storage-type-list-valid?
  [bases : i64]
  [count : i64]
  [items : (& items ast.AstTypeList)]
  [budget : (&mut budget i64)]
  [depth : i64]) : bool
  (let
    [i : i64 0]
    (if (or (< items.len 0) (> items.len (array-length items.slots)))
      false
      (begin
        (while (< i items.len)
          (unless
            (compiler-ir-return-storage-type-id-valid?
              bases
              count
              (array-ref items.slots i)
              budget
              depth)
            (return false))
          (set! i (+ i 1)))
        true))))

;; Validate every referenced type id before equality/layout code can read it.
;; Work and depth limits make malformed cyclic or oversized metadata decline.
(define (compiler-ir-return-storage-type-valid?
  [bases : i64]
  [count : i64]
  [ty : ast.AstType]
  [budget : (&mut budget i64)]
  [depth : i64]) : bool
  (if (or (<= (deref budget) 0) (<= depth 0))
    false
    (begin
      (set! (deref budget) (- (deref budget) 1))
      (match ty
        [(ast.AstType.Func args result)
          (and
            (compiler-ir-return-storage-type-list-valid?
              bases
              count
              (deref args)
              budget
              (- depth 1))
            (compiler-ir-return-storage-type-id-valid?
              bases
              count
              result
              budget
              (- depth 1)))]
        [(ast.AstType.Tuple items)
          (compiler-ir-return-storage-type-list-valid?
            bases
            count
            (deref items)
            budget
            (- depth 1))]
        [(ast.AstType.Array inner len)
          (and
            (>= len 0)
            (compiler-ir-return-storage-type-id-valid?
              bases
              count
              inner
              budget
              (- depth 1)))]
        [(ast.AstType.DynArray inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.Slice inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.Box inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.Ptr inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.MutPtr inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.Ref _ inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.MutRef _ inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.Region _ inner)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [(ast.AstType.CFunc inner _)
          (compiler-ir-return-storage-type-id-valid?
            bases
            count
            inner
            budget
            (- depth 1))]
        [_ true]))))

(define (compiler-ir-return-storage-c?
  [abi : (& abi CompilerIrReturnStorageAbi)]) : bool
  (match abi.convention
    [(CompilerIrReturnStorageConvention.SysV) true]
    [(CompilerIrReturnStorageConvention.Win64) true]
    [_ false]))

(define (compiler-ir-return-storage-type? [ty : (& ty ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Struct _) true]
    [(ast.AstType.StructArgs _ _) true]
    [(ast.AstType.Enum _) true]
    [(ast.AstType.EnumArgs _ _) true]
    [(ast.AstType.Tuple _) true]
    [(ast.AstType.Array _ _) true]
    [(ast.AstType.DynArray _) true]
    [_ false]))

;; Lowering retypes an inline aggregate storage pointer to the physical `u64`
;; word of a by-reference argument copy. This cast preserves the address,
;; unlike arbitrary casts, so storage proofs and stack colouring trace through
;; it.
(define (compiler-ir-storage-address-cast?
  [from : (& from ast.AstType)]
  [to : (& to ast.AstType)]) : bool
  (and
    (match to
      [(ast.AstType.U64) true]
      [_ false])
    (compiler-ir-return-storage-type? from)))

(define (compiler-ir-return-storage-shape-error
  [bases : i64]
  [type-count : i64]
  [abi : (& abi CompilerIrReturnStorageAbi)]) : String
  (let
    [abi : CompilerIrReturnStorageAbi
      (owned_view.compiler-owned-reference-shared-view abi)]
    [count : i64 (ast.ast-type-list-len abi.physical-params)]
    [budget : i64 4096]
    (cond
      [(or (< count 0) (> count (array-length abi.physical-params.slots)))
        "invalid return-storage physical parameter list"]
      [(not
          (and
            (compiler-ir-return-storage-type-valid?
              bases
              type-count
              (compiler-ir-global-shared-view abi.output)
              (&mut budget)
              64)
            (compiler-ir-return-storage-type-valid?
              bases
              type-count
              (compiler-ir-global-shared-view abi.physical-result)
              (&mut budget)
              64)
            (compiler-ir-return-storage-type-valid?
              bases
              type-count
              (compiler-ir-global-shared-view abi.source-signature)
              (&mut budget)
              64)
            (compiler-ir-return-storage-type-list-valid?
              bases
              type-count
              abi.physical-params
              (&mut budget)
              64)))
        "invalid or excessive return-storage type metadata"]
      [(or (< abi.index 0) (>= abi.index count))
        "return-storage hidden argument index out of bounds"]
      [(or (< abi.bytes 0) (> abi.bytes 9223372036854775800))
        "return-storage byte extent out of bounds"]
      [(or
          (<= abi.alignment 0)
          (not (= (bit-and abi.alignment (- abi.alignment 1)) 0)))
        "return-storage alignment must be a positive power of two"]
      [(not (compiler-ir-return-storage-type? abi.output))
        "return-storage output must be an inline aggregate"]
      [(not
          (match (ast.ast-type-segment-bases-get
            bases
            (ast.ast-type-list-get
              abi.physical-params
              abi.index
              (ast.ast-type-id-fallback)))
            [(ast.AstType.U64) true]
            [_ false]))
        "return-storage hidden argument must have physical type u64"]
      [(and (compiler-ir-return-storage-c? abi) (not (= abi.index 0)))
        "C return-storage hidden argument must be first"]
      ;; One internal convention for nominal and structural results: the
      ;; hidden pointer leads the source arguments, after `__tl_env` for a
      ;; closure body.
      [(and
          (match abi.convention
            [(CompilerIrReturnStorageConvention.InternalLeading) true]
            [_ false])
          (> abi.index 1))
        "internal return-storage hidden argument must lead"]
      [else
        (match abi.source-signature
          [(ast.AstType.Func _ result-id)
            (if (ast.ast-type-eq-with-seg-bases?
              bases
              (ast.ast-type-segment-bases-get bases result-id)
              (compiler-ir-global-shared-view abi.output))
              (if (match (& abi.physical-result)
                [(ast.AstType.U64) true]
                [_
                  (and
                    (not (compiler-ir-return-storage-c? abi))
                    (ast.ast-type-eq-with-seg-bases?
                      bases
                      abi.physical-result
                      abi.output))])
                ""
                "return-storage physical result does not return its address")
              "return-storage source result differs from output type")]
          [_ "return-storage requires a function source signature"])])))

(define (compiler-ir-return-storage-function-error
  [bases : i64]
  [type-count : i64]
  [params : (& params CompilerIrParamSeq)]
  [result : ast.AstType]
  [abi : (& abi CompilerIrReturnStorageAbi)]) : String
  (let
    [abi : CompilerIrReturnStorageAbi
      (owned_view.compiler-owned-reference-shared-view abi)]
    [problem : String
      (compiler-ir-return-storage-shape-error bases type-count abi)]
    [budget : i64 4096]
    [i : i64 0]
    (cond
      [(> (string.string-length problem) 0) problem]
      [(compiler-ir-return-storage-c? abi)
        "internal function declares a foreign return-storage convention"]
      [(or (< params.len 0) (> params.len (array-length params.slots)))
        "invalid return-storage definition parameter list"]
      [(not
          (compiler-ir-return-storage-type-valid?
            bases
            type-count
            (compiler-ir-global-shared-view result)
            (&mut budget)
            64))
        "invalid return-storage definition result type"]
      [(not (= params.len (ast.ast-type-list-len abi.physical-params)))
        "return-storage physical parameter count differs from definition"]
      [(not (ast.ast-type-eq-with-seg-bases? bases result abi.physical-result))
        "return-storage physical result differs from definition"]
      [else
        (while (< i params.len)
          (begin
            (match (compiler-ir-param-seq-ref params i)
              [(CompilerIrParam.Param _ ty _)
                (unless
                  (compiler-ir-return-storage-type-valid?
                    bases
                    type-count
                    (compiler-ir-global-shared-view ty)
                    (&mut budget)
                    64)
                  (return "invalid return-storage definition parameter type"))
                (unless
                  (ast.ast-type-eq-with-seg-bases?
                    bases
                    ty
                    (ast.ast-type-segment-bases-get
                      bases
                      (ast.ast-type-list-get
                        abi.physical-params
                        i
                        (ast.ast-type-id-fallback))))
                  (return
                    "return-storage physical parameter differs from definition"))])
            (set! i (+ i 1))))
        ""])))

;; Several modules may declare the same foreign symbol (for example stdlib
;; arena hooks and the compiler's own intern runtime). Identical declarations
;; denote one entity and are recorded once. Any disagreement, or a repeated
;; definition, is conflicting evidence: the identity is withdrawn and the whole
;; catalog reports a problem, so no storage permission survives for it.
(define (compiler-ir-return-storage-index-add!
  [bases : i64]
  [index : (&mut index CompilerIrReturnStorageIndex)]
  [declaration : CompilerIrReturnStorageDeclaration]) : unit
  (let
    [name : i64 declaration.name]
    [position : i64 index.len]
    (match (ir_i64_i64_map.get (& index.names) name)
      [(ir_i64_i64_map.LookupFound at)
        (unless
          (and
            (>= at 0)
            (< at index.len)
            declaration.c-abi?
            (compiler-ir-return-storage-declaration-equal?
              bases
              (& (array-ref index.declarations at))
              (& declaration)))
          (begin
            (ir_i64_i64_map.insert-ref! (&mut index.names) name -1)
            (set!
              index.problem
              (str_cat.str-cat
                "conflicting return-storage declarations of @"
                (compiler-ir-symbol-text name)))))]
      [(ir_i64_i64_map.LookupMissing)
        (ir_i64_i64_map.insert-ref! (&mut index.names) name position)
        (set! (array-ref index.declarations position) declaration)
        (set! index.len (+ position 1))])))

(define (compiler-ir-return-storage-abi-equal?
  [bases : i64]
  [left : (& left CompilerIrReturnStorageAbi)]
  [right : (& right CompilerIrReturnStorageAbi)]) : bool
  (let
    [left : CompilerIrReturnStorageAbi
      (owned_view.compiler-owned-reference-shared-view left)]
    [right : CompilerIrReturnStorageAbi
      (owned_view.compiler-owned-reference-shared-view right)]
    [count : i64 (ast.ast-type-list-len left.physical-params)]
    [i : i64 0]
    (and
      (= left.index right.index)
      (= left.bytes right.bytes)
      (= left.alignment right.alignment)
      (string.eq
        (compiler-ir-return-storage-convention-render left.convention)
        (compiler-ir-return-storage-convention-render right.convention))
      (ast.ast-type-eq-with-seg-bases? bases left.output right.output)
      (ast.ast-type-eq-with-seg-bases?
        bases
        left.physical-result
        right.physical-result)
      (ast.ast-type-eq-with-seg-bases?
        bases
        left.source-signature
        right.source-signature)
      (= count (ast.ast-type-list-len right.physical-params))
      (begin
        (while (< i count)
          (unless
            (ast.ast-type-eq-with-seg-bases?
              bases
              (ast.ast-type-segment-bases-get
                bases
                (ast.ast-type-list-get
                  left.physical-params
                  i
                  (ast.ast-type-id-fallback)))
              (ast.ast-type-segment-bases-get
                bases
                (ast.ast-type-list-get
                  right.physical-params
                  i
                  (ast.ast-type-id-fallback))))
            (return false))
          (set! i (+ i 1)))
        true))))

(define (compiler-ir-return-storage-declaration-equal?
  [bases : i64]
  [left : (& left CompilerIrReturnStorageDeclaration)]
  [right : (& right CompilerIrReturnStorageDeclaration)]) : bool
  (let
    [left : CompilerIrReturnStorageDeclaration
      (owned_view.compiler-owned-reference-shared-view left)]
    [right : CompilerIrReturnStorageDeclaration
      (owned_view.compiler-owned-reference-shared-view right)]
    (and
      (= left.name right.name)
      (= left.c-abi? right.c-abi?)
      (ast.ast-type-eq-with-seg-bases? bases left.signature right.signature)
      (match left.storage
        [(CompilerIrReturnStorage.None)
          (match right.storage
            [(CompilerIrReturnStorage.None) true]
            [(CompilerIrReturnStorage.Some _) false])]
        [(CompilerIrReturnStorage.Some left-boxed)
          (match right.storage
            [(CompilerIrReturnStorage.None) false]
            [(CompilerIrReturnStorage.Some right-boxed)
              (let
                [left-abi : CompilerIrReturnStorageAbi
                  (compiler-ir-box-shared-view left-boxed)]
                [right-abi : CompilerIrReturnStorageAbi
                  (compiler-ir-box-shared-view right-boxed)]
                (compiler-ir-return-storage-abi-equal? bases left-abi right-abi))])]))))

;; Call only after validating the complete declared type against its live pool.
;; An extern CFunc is a data symbol whose value has this C function signature;
;; retain the outer kind in the declaration so a direct call cannot borrow its
;; indirect-only contract.
(define (compiler-ir-return-storage-foreign-signature
  [bases : i64]
  [signature : ast.AstType]) : ast.AstType
  (match (compiler-ir-global-shared-view signature)
    [(ast.AstType.CFunc inner _) (ast.ast-type-segment-bases-get bases inner)]
    [_ signature]))

(define (compiler-ir-return-storage-internal-extern-matches?
  [bases : i64]
  [signature : (& ast.AstType)]
  [decl : (& CompilerIrReturnStorageAbi)]) : bool
  (match signature
    [(ast.AstType.Func phys-params phys-ret-id)
      (let
        [param-count : i64 (ast.ast-type-list-len (& (deref phys-params)))]
        (if (or
          (!= param-count (ast.ast-type-list-len (& decl.physical-params)))
          (not
            (ast.ast-type-eq-with-seg-bases?
              bases
              (ast.ast-type-segment-bases-get bases phys-ret-id)
              (ast.clone-ast-type (& decl.physical-result)))))
          false
          (let
            [i : i64 0]
            (while (< i param-count)
              (unless
                (ast.ast-type-eq-with-seg-bases?
                  bases
                  (ast.ast-type-segment-bases-get
                    bases
                    (ast.ast-type-list-get
                      (& (deref phys-params))
                      i
                      (ast.ast-type-id-fallback)))
                  (ast.ast-type-segment-bases-get
                    bases
                    (ast.ast-type-list-get
                      (& decl.physical-params)
                      i
                      (ast.ast-type-id-fallback))))
                (return false))
              (set! i (+ i 1)))
            true)))]
    [_ false]))

(define (compiler-ir-return-storage-index-claims
  [bases : i64]
  [type-count : i64]
  [functions : (& functions CompilerIrFunctionSeq)]
  [externs : (& externs CompilerIrExternSeq)]) : CompilerIrReturnStorageIndex
  (when
    (or
      (< functions.len 0)
      (< externs.len 0)
      (> functions.len (array-length functions.slots))
      (> externs.len (array-length externs.slots))
      (> functions.len (- 9223372036854775807 externs.len)))
    (let
      [invalid : CompilerIrReturnStorageIndex
        (compiler-ir-return-storage-index-empty)]
      (set! invalid.problem "invalid return-storage declaration tables")
      (return invalid)))
  (let
    [index : CompilerIrReturnStorageIndex
      (CompilerIrReturnStorageIndex
        (ir_i64_i64_map.with-capacity (+ functions.len externs.len))
        (__tl_make-array
          CompilerIrReturnStorageDeclaration
          (+ functions.len externs.len))
        0
        type-count
        "")]
    [i : i64 0]
    (while (< i functions.len)
      (begin
        (match (compiler-ir-function-seq-ref functions i)
          [(CompilerIrFunction.Function name params result _ _ abi _)
            (match abi
              [(CompilerIrFunctionAbi.ReturnStorage storage)
                (let
                  [declaration : CompilerIrReturnStorageAbi
                    (compiler-ir-box-shared-view storage)]
                  [problem : String
                    (compiler-ir-return-storage-function-error
                      bases
                      type-count
                      params
                      result
                      declaration)]
                  (unless
                    (= (string.string-length problem) 0)
                    (set! index.problem problem))
                  (compiler-ir-return-storage-index-add!
                    bases
                    (&mut index)
                    (CompilerIrReturnStorageDeclaration
                      name
                      declaration.source-signature
                      false
                      (CompilerIrReturnStorage.Some storage))))]
              [_
                (compiler-ir-return-storage-index-add!
                  bases
                  (&mut index)
                  (CompilerIrReturnStorageDeclaration
                    name
                    (ast.AstType.Unit)
                    false
                    (CompilerIrReturnStorage.None)))])])
        (set! i (+ i 1))))
    (set! i 0)
    (while (< i externs.len)
      (begin
        (match (compiler-ir-extern-seq-ref externs i)
          [(CompilerIrExtern.Extern
              name
              _
              _
              signature
              abi
              _
              _
              provided
              storage
              body-available
              _
              _)
            ;; A provided export or available-externally body also has a
            ;; definition with this identity; the definition is authoritative
            ;; for internal calls.
            (unless
              (or provided body-available)
              (let
                [budget : i64 4096]
                (unless
                  (compiler-ir-return-storage-type-valid?
                    bases
                    type-count
                    (compiler-ir-global-shared-view signature)
                    (&mut budget)
                    64)
                  (set! index.problem "invalid foreign signature type identity")
                  (return index))
                (match (compiler-ir-global-shared-view storage)
                  [(CompilerIrReturnStorage.None) unit]
                  [(CompilerIrReturnStorage.Some boxed)
                    (let
                      [decl : CompilerIrReturnStorageAbi
                        (compiler-ir-box-shared-view boxed)]
                      [problem : String
                        (compiler-ir-return-storage-shape-error
                          bases
                          type-count
                          decl)]
                      (cond
                        [(> (string.string-length problem) 0)
                          (set! index.problem problem)]
                        [(ast.ast-extern-abi-c? (& abi))
                          (when
                            (or
                              (not (compiler-ir-return-storage-c? decl))
                              (not
                                (ast.ast-type-eq-with-seg-bases?
                                  bases
                                  (compiler-ir-return-storage-foreign-signature
                                    bases
                                    (compiler-ir-global-shared-view signature))
                                  decl.source-signature)))
                            (set!
                              index.problem
                              "return-storage differs from foreign declaration"))]
                        [(or
                            (compiler-ir-return-storage-c? decl)
                            (not
                              (compiler-ir-return-storage-internal-extern-matches?
                                bases
                                (& signature)
                                (& decl))))
                          (set!
                            index.problem
                            "return-storage differs from internal extern declaration")]
                        [else unit]))])
                (let
                  [decl-signature : ast.AstType
                    (if (ast.ast-extern-abi-c? (& abi))
                      signature
                      (match (& storage)
                        [(CompilerIrReturnStorage.Some boxed)
                          (ast.clone-ast-type
                            (& (deref boxed).source-signature))]
                        [(CompilerIrReturnStorage.None) signature]))]
                  (compiler-ir-return-storage-index-add!
                    bases
                    (&mut index)
                    (CompilerIrReturnStorageDeclaration
                      name
                      decl-signature
                      (ast.ast-extern-abi-c? abi)
                      storage)))))])
        (set! i (+ i 1))))
    index))

;; Deep copy each declaration and its type arrays. An IR metadata edit must
;; never mutate the independent canonical evidence through a shared Box/list.
(define (compiler-ir-clone-return-storage-index
  [pools : ast.AstNodePoolContext]
  [source : (& source CompilerIrReturnStorageIndex)]) : CompilerIrReturnStorageIndex
  (let
    [bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
    [out : CompilerIrReturnStorageIndex
      (CompilerIrReturnStorageIndex
        (ir_i64_i64_map.with-capacity source.len)
        (__tl_make-array CompilerIrReturnStorageDeclaration source.len)
        0
        source.type-count
        (string.copy source.problem))]
    [i : i64 0]
    (while (< i source.len)
      (let
        [item : CompilerIrReturnStorageDeclaration
          (compiler-ir-array-shared-view source.declarations i)]
        (compiler-ir-return-storage-index-add!
          bases
          (&mut out)
          (CompilerIrReturnStorageDeclaration
            item.name
            ;; Canonical type IDs name the retained job-owned prefix.
            ;; Clone all owned enum/list/Box payloads, preserving those
            ;; IDs; appending remapped nodes here would mutate a snapshot
            ;; independently of the live producer's cursor.
            (ast.clone-ast-type (& item.signature))
            item.c-abi?
            (clone-compiler-ir-return-storage (& item.storage))))
        (set! i (+ i 1))))
    out))

;; Called only by the completed typed lowerer, or independently authored
;; fixtures. Its input is canonical ABI/layout evidence, never mutable claims
;; recovered from an arbitrary program at a coloring/verification boundary.
(define (compiler-ir-return-storage-authority-capture
  [pools : ast.AstNodePoolContext]
  [interns : (& interns ci.InternCompatState)]
  [target : i64]
  [canonical : (& canonical CompilerIrReturnStorageIndex)]) : CompilerIrReturnStorageAuthority
  (let
    [owned : CompilerIrReturnStorageIndex
      (compiler-ir-clone-return-storage-index pools canonical)]
    (match (ast.ast-node-pool-context-type-stamp pools)
      [(ast.AstMaybeTypePoolStamp.Some stamp)
        (CompilerIrReturnStorageAuthority.Captured
          (box
            (CompilerIrReturnStorageAuthorityData
              stamp
              (ci.intern-compat-state-table-id interns)
              (ci.intern-compat-state-generation interns)
              target
              owned)))]
      [(ast.AstMaybeTypePoolStamp.No)
        (CompilerIrReturnStorageAuthority.Invalid
          "unavailable return-storage type-pool owner")])))

(define (compiler-ir-clone-return-storage-authority
  [pools : ast.AstNodePoolContext]
  [authority : CompilerIrReturnStorageAuthority]) : CompilerIrReturnStorageAuthority
  (match authority
    [(CompilerIrReturnStorageAuthority.None)
      (CompilerIrReturnStorageAuthority.None)]
    [(CompilerIrReturnStorageAuthority.Invalid problem)
      (CompilerIrReturnStorageAuthority.Invalid (string.copy problem))]
    [(CompilerIrReturnStorageAuthority.Captured boxed)
      (let
        [data : CompilerIrReturnStorageAuthorityData
          (compiler-ir-box-shared-view boxed)]
        (if (ast.ast-node-pool-context-type-stamp-valid? pools data.stamp)
          (compiler-ir-rehome-return-storage-authority pools data)
          (CompilerIrReturnStorageAuthority.Invalid
            "stale return-storage type-pool authority")))]))

;; The caller has established an identical canonical type-id prefix in this
;; destination pool, either the same live pool or the driver's types-only copy.
(define (compiler-ir-rehome-return-storage-authority
  [pools : ast.AstNodePoolContext]
  [data : (& data CompilerIrReturnStorageAuthorityData)]) : CompilerIrReturnStorageAuthority
  (let
    [owned : CompilerIrReturnStorageIndex
      (compiler-ir-clone-return-storage-index pools data.catalog)]
    (match (ast.ast-node-pool-context-type-stamp pools)
      [(ast.AstMaybeTypePoolStamp.Some stamp)
        (CompilerIrReturnStorageAuthority.Captured
          (box
            (CompilerIrReturnStorageAuthorityData
              stamp
              data.intern-table
              data.intern-generation
              data.target
              owned)))]
      [(ast.AstMaybeTypePoolStamp.No)
        (CompilerIrReturnStorageAuthority.Invalid
          "unavailable return-storage type-pool owner")])))

;; The driver copies the canonical type pool in ID order before retiring the
;; frontend owner. Check that complete stamped prefix before rebinding evidence
;; to the new owner; a same-sized unrelated pool is insufficient.
(define (compiler-ir-return-storage-authority-after-type-copy
  [old : ast.AstNodePoolContext]
  [next : ast.AstNodePoolContext]
  [authority : CompilerIrReturnStorageAuthority]) : CompilerIrReturnStorageAuthority
  (match authority
    [(CompilerIrReturnStorageAuthority.None)
      (CompilerIrReturnStorageAuthority.None)]
    [(CompilerIrReturnStorageAuthority.Invalid problem)
      (CompilerIrReturnStorageAuthority.Invalid (string.copy problem))]
    [(CompilerIrReturnStorageAuthority.Captured boxed)
      (let
        [data : CompilerIrReturnStorageAuthorityData
          (compiler-ir-box-shared-view boxed)]
        [i : i64 0]
        [bases : i64 (ast.ast-node-pool-context-type-segment-bases next)]
        (unless
          (ast.ast-node-pool-context-type-stamp-valid? old data.stamp)
          (return
            (CompilerIrReturnStorageAuthority.Invalid
              "stale return-storage type-pool authority")))
        (match (ast.ast-node-pool-context-type-stamp next)
          [(ast.AstMaybeTypePoolStamp.No)
            (return
              (CompilerIrReturnStorageAuthority.Invalid
                "unavailable return-storage destination pool"))]
          [(ast.AstMaybeTypePoolStamp.Some stamp)
            (when
              (< stamp.count data.stamp.count)
              (return
                (CompilerIrReturnStorageAuthority.Invalid
                  "incomplete return-storage destination prefix")))])
        (while (< i data.stamp.count)
          (unless
            (ast.ast-type-eq-with-seg-bases?
              bases
              (ast.ast-node-pool-context-type-get old i)
              (ast.ast-node-pool-context-type-get next i))
            (return
              (CompilerIrReturnStorageAuthority.Invalid
                "mismatching return-storage destination prefix")))
          (set! i (+ i 1)))
        (compiler-ir-rehome-return-storage-authority next data))]))

(define (compiler-ir-program-after-type-copy
  [old : ast.AstNodePoolContext]
  [next : ast.AstNodePoolContext]
  [program : CompilerIrProgram]) : CompilerIrProgram
  (match program
    [(CompilerIrProgram.Program globals functions externs authority)
      (CompilerIrProgram.Program
        globals
        functions
        externs
        (compiler-ir-return-storage-authority-after-type-copy
          old
          next
          authority))]))

;; Whether `next`, an independently owned intern table, mirrors `old`: the same
;; source and generated ids name the same spellings in both.
(define (compiler-ir-interns-mirror?
  [old : (& old ci.InternCompatState)]
  [next : (& next ci.InternCompatState)]) : bool
  (let
    [source-count : i64 (ci.intern-compat-state-pool-len old)]
    [generated-count : i64 (ci.intern-compat-state-generated-count old)]
    [ok : bool
      (and
        (= source-count (ci.intern-compat-state-pool-len next))
        (= generated-count (ci.intern-compat-state-generated-count next)))]
    [index : i64 0]
    (while (and ok (< index source-count))
      (set!
        ok
        (string.eq
          (ci.intern-compat-state-str old index)
          (ci.intern-compat-state-str next index)))
      (set! index (+ index 1)))
    (set! index 0)
    (while (and ok (< index generated-count))
      (let
        [id : i64 (- (- (ci.intern-capacity) 1) index)]
        (set!
          ok
          (string.eq
            (ci.intern-compat-state-str old id)
            (ci.intern-compat-state-str next id)))
        (set! index (+ index 1))))
    ok))

;; Move return-storage authority captured against `old` to `next`, an
;; independently owned intern table. The handoff is checked: the authority must
;; belong to `old`, and `next` must mirror it id for id; anything else
;; invalidates the authority instead of carrying evidence across tables.
(define (compiler-ir-program-after-intern-mirror
  [pools : ast.AstNodePoolContext]
  [old : (& old ci.InternCompatState)]
  [next : (& next ci.InternCompatState)]
  [program : CompilerIrProgram]) : CompilerIrProgram
  (match program
    [(CompilerIrProgram.Program globals functions externs authority)
      (CompilerIrProgram.Program
        globals
        functions
        externs
        (match authority
          [(CompilerIrReturnStorageAuthority.Captured boxed)
            (let
              [data : CompilerIrReturnStorageAuthorityData
                (compiler-ir-box-shared-view boxed)]
              (cond
                [(not
                    (and
                      (=
                        data.intern-table
                        (ci.intern-compat-state-table-id old))
                      (=
                        data.intern-generation
                        (ci.intern-compat-state-generation old))))
                  (CompilerIrReturnStorageAuthority.Invalid
                    "stale return-storage source-name authority")]
                [(not (compiler-ir-interns-mirror? old next))
                  (CompilerIrReturnStorageAuthority.Invalid
                    "return-storage intern handoff to a non-mirroring table")]
                [else
                  (CompilerIrReturnStorageAuthority.Captured
                    (box
                      (CompilerIrReturnStorageAuthorityData
                        data.stamp
                        (ci.intern-compat-state-table-id next)
                        (ci.intern-compat-state-generation next)
                        data.target
                        (compiler-ir-clone-return-storage-index
                          pools
                          data.catalog))))]))]
          [(CompilerIrReturnStorageAuthority.None)
            (CompilerIrReturnStorageAuthority.None)]
          [(CompilerIrReturnStorageAuthority.Invalid problem)
            (CompilerIrReturnStorageAuthority.Invalid problem)]))]))

;; Missing evidence preserves declaration shape for diagnostics but strips the
;; storage-reuse permission. Matching a current name alone is never sufficient.
(define (compiler-ir-return-storage-index-reconcile
  [bases : i64]
  [claims : CompilerIrReturnStorageIndex]
  [canonical : (& canonical CompilerIrReturnStorageIndex)]) : CompilerIrReturnStorageIndex
  (let
    [i : i64 0]
    (when
      (> (string.string-length canonical.problem) 0)
      (set!
        claims.problem
        (str_cat.str-cat
          "invalid canonical return-storage catalog: "
          (string.copy canonical.problem))))
    (while (< i claims.len)
      (let
        [claim : CompilerIrReturnStorageDeclaration
          (compiler-ir-array-shared-view claims.declarations i)]
        [permission : CompilerIrReturnStorage (CompilerIrReturnStorage.None)]
        (match (ir_i64_i64_map.get canonical.names claim.name)
          [(ir_i64_i64_map.LookupFound at)
            (when
              (and (>= at 0) (< at canonical.len))
              (let
                [original : CompilerIrReturnStorageDeclaration
                  (compiler-ir-array-shared-view canonical.declarations at)]
                (when
                  (and
                    (= original.c-abi? claim.c-abi?)
                    (ast.ast-type-eq-with-seg-bases?
                      bases
                      (compiler-ir-global-shared-view original.signature)
                      (compiler-ir-global-shared-view claim.signature)))
                  (match original.storage
                    [(CompilerIrReturnStorage.Some expected)
                      (match (compiler-ir-global-shared-view claim.storage)
                        [(CompilerIrReturnStorage.Some actual)
                          (let
                            [expected-value : CompilerIrReturnStorageAbi
                              (compiler-ir-box-shared-view expected)]
                            [actual-value : CompilerIrReturnStorageAbi
                              (compiler-ir-box-shared-view actual)]
                            (if (compiler-ir-return-storage-abi-equal?
                              bases
                              expected-value
                              actual-value)
                              (set!
                                permission
                                (CompilerIrReturnStorage.Some expected))
                              (set!
                                claims.problem
                                "return-storage ABI differs from canonical lowering evidence")))]
                        [(CompilerIrReturnStorage.None) unit])]
                    [(CompilerIrReturnStorage.None) unit]))))]
          [_ unit])
        (set!
          (array-ref claims.declarations i)
          (CompilerIrReturnStorageDeclaration
            claim.name
            claim.signature
            claim.c-abi?
            permission))
        (set! i (+ i 1))))
    claims))

;; Legacy/raw IR has no canonical evidence and therefore never grants reuse.
(define (compiler-ir-return-storage-index-build
  [_bases : i64]
  [_functions : (& functions CompilerIrFunctionSeq)]
  [_externs : (& externs CompilerIrExternSeq)]) : CompilerIrReturnStorageIndex
  (compiler-ir-return-storage-index-empty))

(define (compiler-ir-return-storage-index-authorized
  [pools : ast.AstNodePoolContext]
  [interns : (& interns ci.InternCompatState)]
  [target : i64]
  [functions : (& functions CompilerIrFunctionSeq)]
  [externs : (& externs CompilerIrExternSeq)]
  [authority : (& authority CompilerIrReturnStorageAuthority)]) : CompilerIrReturnStorageIndex
  (let
    [bases : i64 (ast.ast-node-pool-context-type-segment-bases pools)]
    [empty : CompilerIrReturnStorageIndex
      (compiler-ir-return-storage-index-empty)]
    [canonical : CompilerIrReturnStorageIndex
      (match (owned_view.compiler-owned-reference-shared-view authority)
        [(CompilerIrReturnStorageAuthority.None) empty]
        [(CompilerIrReturnStorageAuthority.Invalid problem)
          (set! empty.problem (string.copy problem))
          (return empty)]
        [(CompilerIrReturnStorageAuthority.Captured boxed)
          (let
            [data : CompilerIrReturnStorageAuthorityData
              (compiler-ir-box-shared-view boxed)]
            (unless
              (and
                (= data.intern-table (ci.intern-compat-state-table-id interns))
                (=
                  data.intern-generation
                  (ci.intern-compat-state-generation interns)))
              (set! empty.problem "stale return-storage source-name authority")
              (return empty))
            (unless
              (ast.ast-node-pool-context-type-stamp-valid? pools data.stamp)
              (set! empty.problem "stale return-storage type-pool authority")
              (return empty))
            (unless
              (or (< target 0) (= target data.target))
              (set! empty.problem "return-storage authority target mismatch")
              (return empty))
            data.catalog)])]
    (compiler-ir-return-storage-index-reconcile
      bases
      (compiler-ir-return-storage-index-claims
        bases
        (compiler-ir-type-pool-count pools)
        functions
        externs)
      canonical)))

;; Immutable, job-owned nominal representation facts captured from lowered
;; whole-program IR before optimization. The count map uses 0 for conflicting
;; evidence, 1 for a positively known one-word nominal handle, and >=2 for a
;; register group. Absence is intentionally distinct from KnownOneWord: both an
;; absent entry and an explicit conflict query as Unknown.
(defstruct CompilerIrRepresentationIndex
  (word-counts ir_i64_i64_map.Map)
  (class-masks ir_i64_i64_map.Map)
  ;; Bit w proves that inline word w keeps its declared type across variants.
  ;; Missing facts and words beyond the mask provide no speculation proof.
  (stable-word-masks ir_i64_i64_map.Map)
  ;; Bit w proves that inline words [w, w+1] unconditionally hold a DynArray
  ;; descriptor header `{data_ptr, length}` at byte offset `w * 8`.
  (header-word-masks ir_i64_i64_map.Map)
  ;; Header-free buffer proofs for nominal types:
  ;;   -1       => the nominal type itself contains no inline header anywhere
  ;;               (safe element type for a header-free DynArray buffer).
  ;;   mask > 0 => bit w proves the inline DynArray at byte offset `w * 8` has
  ;;               a provably header-free element type.
  ;;   0/absent => no proof.
  (header-free-word-masks ir_i64_i64_map.Map)
  (return-storage CompilerIrReturnStorageIndex))

(defenum CompilerIrRepresentationKind
  (KnownOneWord)
  (RegisterGroup i64 i64)
  (Unknown))

(define (compiler-ir-representation-index-empty) : CompilerIrRepresentationIndex
  (CompilerIrRepresentationIndex
    (ir_i64_i64_map.with-capacity 1)
    (ir_i64_i64_map.with-capacity 1)
    (ir_i64_i64_map.with-capacity 1)
    (ir_i64_i64_map.with-capacity 1)
    (ir_i64_i64_map.with-capacity 1)
    (compiler-ir-return-storage-index-empty)))

(define (compiler-ir-clone-representation-index
  [pools : ast.AstNodePoolContext]
  [index : (& index CompilerIrRepresentationIndex)]) : CompilerIrRepresentationIndex
  (CompilerIrRepresentationIndex
    (ir_i64_i64_map.clone-map (& index.word-counts))
    (ir_i64_i64_map.clone-map (& index.class-masks))
    (ir_i64_i64_map.clone-map (& index.stable-word-masks))
    (ir_i64_i64_map.clone-map (& index.header-word-masks))
    (ir_i64_i64_map.clone-map (& index.header-free-word-masks))
    (compiler-ir-clone-return-storage-index pools (& index.return-storage))))

(define (compiler-ir-representation-index-stable-mask-known?
  [index : (& index CompilerIrRepresentationIndex)]
  [key : i64]) : bool
  (ir_i64_i64_map.contains? (& index.stable-word-masks) key))

(define (compiler-ir-representation-index-stable-mask
  [index : (& index CompilerIrRepresentationIndex)]
  [key : i64]) : i64
  (match (ir_i64_i64_map.get (& index.stable-word-masks) key)
    [(LookupFound mask) mask]
    [(LookupMissing) 0]))

(define (compiler-ir-representation-index-set-stable-mask!
  [index : (&mut index CompilerIrRepresentationIndex)]
  [key : i64]
  [mask : i64]) : unit
  (ir_i64_i64_map.insert-ref! (&mut index.stable-word-masks) key mask))

(define (compiler-ir-representation-index-header-mask-known?
  [index : (& index CompilerIrRepresentationIndex)]
  [key : i64]) : bool
  (ir_i64_i64_map.contains? (& index.header-word-masks) key))

(define (compiler-ir-representation-index-header-mask
  [index : (& index CompilerIrRepresentationIndex)]
  [key : i64]) : i64
  (match (ir_i64_i64_map.get (& index.header-word-masks) key)
    [(LookupFound mask) mask]
    [(LookupMissing) 0]))

(define (compiler-ir-representation-index-set-header-mask!
  [index : (&mut index CompilerIrRepresentationIndex)]
  [key : i64]
  [mask : i64]) : unit
  (ir_i64_i64_map.insert-ref! (&mut index.header-word-masks) key mask))

(define (compiler-ir-representation-index-has-header-masks?
  [index : (& index CompilerIrRepresentationIndex)]) : bool
  (> (ir_i64_i64_map.len (& index.header-word-masks)) 0))

(define (compiler-ir-representation-index-header-free-mask
  [index : (& index CompilerIrRepresentationIndex)]
  [key : i64]) : i64
  (match (ir_i64_i64_map.get (& index.header-free-word-masks) key)
    [(LookupFound mask) mask]
    [(LookupMissing) 0]))

(define (compiler-ir-representation-index-set-header-free-mask!
  [index : (&mut index CompilerIrRepresentationIndex)]
  [key : i64]
  [mask : i64]) : unit
  (ir_i64_i64_map.insert-ref! (&mut index.header-free-word-masks) key mask))

(define (compiler-ir-representation-index-kind-for-key
  [index : (& index CompilerIrRepresentationIndex)]
  [key : i64]) : CompilerIrRepresentationKind
  (match (ir_i64_i64_map.get (& index.word-counts) key)
    [(LookupMissing) Unknown]
    [(LookupFound count)
      (if (= count 1)
        KnownOneWord
        (if (> count 1)
          (match (ir_i64_i64_map.get (& index.class-masks) key)
            [(LookupFound mask) (RegisterGroup count mask)]
            [(LookupMissing) (RegisterGroup count 0)])
          Unknown))]))

(define (compiler-ir-representation-index-kind
  [type-segment-bases : i64]
  [index : (& index CompilerIrRepresentationIndex)]
  [ty : (& ast.AstType)]) : CompilerIrRepresentationKind
  (match (ast.ast-aggregate-type-key type-segment-bases ty)
    [(Some key) (compiler-ir-representation-index-kind-for-key index key)]
    [(None) Unknown]))

(define (compiler-ir-value-seq-empty) : CompilerIrValueSeq
  (CompilerIrValueSeq (__tl_make-array CompilerIrValue 0) 0))

(define (compiler-ir-value-seq1 [a : CompilerIrValue]) : CompilerIrValueSeq
  (let
    [slots : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue 1)]
    (set! (array-ref slots 0) a)
    (CompilerIrValueSeq slots 1)))

(define (compiler-ir-value-seq2 [a : CompilerIrValue] [b : CompilerIrValue]) : CompilerIrValueSeq
  (let
    [slots : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue 2)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (CompilerIrValueSeq slots 2)))

(define (compiler-ir-value-seq3
  [a : CompilerIrValue]
  [b : CompilerIrValue]
  [c : CompilerIrValue]) : CompilerIrValueSeq
  (let
    [slots : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue 3)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (set! (array-ref slots 2) c)
    (CompilerIrValueSeq slots 3)))

(define (compiler-ir-value-seq4
  [a : CompilerIrValue]
  [b : CompilerIrValue]
  [c : CompilerIrValue]
  [d : CompilerIrValue]) : CompilerIrValueSeq
  (let
    [slots : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue 4)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (set! (array-ref slots 2) c)
    (set! (array-ref slots 3) d)
    (CompilerIrValueSeq slots 4)))

(define (compiler-ir-value-seq-count [values : (& values CompilerIrValueSeq)]) : i64
  values.len)

(define (compiler-ir-value-seq-borrow
  [values : (& values CompilerIrValueSeq)]
  [index : i64]) : (& values CompilerIrValue)
  (& (array-ref values.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-value-seq-ref
  [values : (& values CompilerIrValueSeq)]
  [index : i64]) : CompilerIrValue
  (compiler-ir-array-shared-view values.slots index))

(define (compiler-ir-phi-input-seq-empty) : CompilerIrPhiInputSeq
  (CompilerIrPhiInputSeq (__tl_make-array CompilerIrPhiInput 0) 0 0))

(define (compiler-ir-phi-input-seq-prepend
  [value : CompilerIrValue]
  [label : i64]
  [rest : (& CompilerIrPhiInputSeq)]) : CompilerIrPhiInputSeq
  (let
    [count : i64 (+ rest.len 1)]
    [slots : (__tl_dyn-array CompilerIrPhiInput)
      (__tl_make-array CompilerIrPhiInput count)]
    (set! (array-ref slots 0) (CompilerIrPhiInput value label))
    (for [index (iterator.range 0 rest.len)]
      (set!
        (array-ref slots (+ index 1))
        (compiler-ir-phi-input-seq-ref rest index)))
    (CompilerIrPhiInputSeq slots 0 count)))

(define (compiler-ir-phi-input-seq-count
  [inputs : (& inputs CompilerIrPhiInputSeq)]) : i64
  inputs.len)

(define (compiler-ir-phi-input-seq-borrow
  [inputs : (& inputs CompilerIrPhiInputSeq)]
  [index : i64]) : (& inputs CompilerIrPhiInput)
  (& (array-ref inputs.slots (+ inputs.start index))))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-phi-input-seq-ref
  [inputs : (& inputs CompilerIrPhiInputSeq)]
  [index : i64]) : CompilerIrPhiInput
  (compiler-ir-array-shared-view inputs.slots (+ inputs.start index)))

;; Copy the visible inputs, preserving values and order while moving one edge.
;; A single allocation avoids the quadratic copying of recursive prepend.
(define (compiler-ir-phi-input-seq-relabel
  [inputs : (& CompilerIrPhiInputSeq)]
  [from-label : i64]
  [to-label : i64]) : CompilerIrPhiInputSeq
  (if (<= inputs.len 0)
    (compiler-ir-phi-input-seq-empty)
    (let
      [slots : (__tl_dyn-array CompilerIrPhiInput)
        (__tl_make-array CompilerIrPhiInput inputs.len)]
      (for [index (iterator.range 0 inputs.len)]
        (let
          [input (compiler-ir-phi-input-seq-ref inputs index)]
          (set!
            (array-ref slots index)
            (CompilerIrPhiInput
              input.value
              (if (= input.label from-label)
                to-label
                input.label)))))
      (CompilerIrPhiInputSeq slots 0 inputs.len))))

(define (compiler-ir-switch-case-seq1 [a : CompilerIrSwitchCase]) : CompilerIrSwitchCaseSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSwitchCase)
      (__tl_make-array CompilerIrSwitchCase 1)]
    (set! (array-ref slots 0) a)
    (CompilerIrSwitchCaseSeq slots 1)))

(define (compiler-ir-switch-case-seq2
  [a : CompilerIrSwitchCase]
  [b : CompilerIrSwitchCase]) : CompilerIrSwitchCaseSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSwitchCase)
      (__tl_make-array CompilerIrSwitchCase 2)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (CompilerIrSwitchCaseSeq slots 2)))

(define (compiler-ir-switch-case-seq3
  [a : CompilerIrSwitchCase]
  [b : CompilerIrSwitchCase]
  [c : CompilerIrSwitchCase]) : CompilerIrSwitchCaseSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSwitchCase)
      (__tl_make-array CompilerIrSwitchCase 3)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (set! (array-ref slots 2) c)
    (CompilerIrSwitchCaseSeq slots 3)))

(define (compiler-ir-switch-case-seq-count
  [cases : (& cases CompilerIrSwitchCaseSeq)]) : i64
  cases.len)

(define (compiler-ir-switch-case-seq-borrow
  [cases : (& cases CompilerIrSwitchCaseSeq)]
  [index : i64]) : (& cases CompilerIrSwitchCase)
  (& (array-ref cases.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-switch-case-seq-ref
  [cases : (& cases CompilerIrSwitchCaseSeq)]
  [index : i64]) : CompilerIrSwitchCase
  (compiler-ir-array-shared-view cases.slots index))

(compiler-ir-dense-builder
  CompilerIrSwitchCase
  CompilerIrSwitchCaseBuilder
  CompilerIrSwitchCaseSeq
  compiler-ir-switch-case-builder
  exact
  _)

(define (compiler-ir-instr-seq-empty) : CompilerIrInstrSeq
  (CompilerIrInstrSeq (__tl_make-array CompilerIrInstr 0) 0))

(define (compiler-ir-instr-seq1 [first : CompilerIrInstr]) : CompilerIrInstrSeq
  (let
    [slots : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr 1)]
    (set! (array-ref slots 0) first)
    (CompilerIrInstrSeq slots 1)))

(define (compiler-ir-instr-seq2
  [first : CompilerIrInstr]
  [second : CompilerIrInstr]) : CompilerIrInstrSeq
  (let
    [slots : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr 2)]
    (set! (array-ref slots 0) first)
    (set! (array-ref slots 1) second)
    (CompilerIrInstrSeq slots 2)))

(define (compiler-ir-instr-seq3
  [first : CompilerIrInstr]
  [second : CompilerIrInstr]
  [third : CompilerIrInstr]) : CompilerIrInstrSeq
  (let
    [slots : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr 3)]
    (set! (array-ref slots 0) first)
    (set! (array-ref slots 1) second)
    (set! (array-ref slots 2) third)
    (CompilerIrInstrSeq slots 3)))

(define (compiler-ir-instr-seq4
  [first : CompilerIrInstr]
  [second : CompilerIrInstr]
  [third : CompilerIrInstr]
  [fourth : CompilerIrInstr]) : CompilerIrInstrSeq
  (let
    [slots : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr 4)]
    (set! (array-ref slots 0) first)
    (set! (array-ref slots 1) second)
    (set! (array-ref slots 2) third)
    (set! (array-ref slots 3) fourth)
    (CompilerIrInstrSeq slots 4)))

(define (compiler-ir-instr-seq5
  [first : CompilerIrInstr]
  [second : CompilerIrInstr]
  [third : CompilerIrInstr]
  [fourth : CompilerIrInstr]
  [fifth : CompilerIrInstr]) : CompilerIrInstrSeq
  (let
    [slots : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr 5)]
    (set! (array-ref slots 0) first)
    (set! (array-ref slots 1) second)
    (set! (array-ref slots 2) third)
    (set! (array-ref slots 3) fourth)
    (set! (array-ref slots 4) fifth)
    (CompilerIrInstrSeq slots 5)))

(defmacro (compiler-ir-instr-seq-count [instrs : Expr]) : Expr
  `(__tl-project-field-name ,instrs "len"))

(defmacro (compiler-ir-instr-seq-empty? [instrs : Expr]) : Expr
  `(= (__tl-project-field-name ,instrs "len") 0))

;; A borrow of the element, bounds-checked against the slot storage. A `share`d
;; sequence's storage can be longer than its len, so callers still keep
;; 0 <= index < len. Do not hold the borrow across a write to the same slots: a
;; write made through a shallow copy of the sequence is invisible to the
;; checker, and the borrow would observe it.
(defmacro (compiler-ir-instr-seq-borrow [instrs : Expr] [index : i64]) : Expr
  `(& (array-ref (__tl-project-field-name ,instrs "slots") ,index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(defmacro (compiler-ir-instr-seq-ref [instrs : Expr] [index : i64]) : CompilerIrInstr
  `(compiler-ir-array-shared-view
    (__tl-project-field-name ,instrs "slots")
    ,index))

;; Moves the element out of a sequence the caller owns, leaving a placeholder
;; jump that nothing may read: the consuming rewrites of #9013 take an
;; instruction this way instead of copying it out of a view.
(define (compiler-ir-instr-seq-take!
  [instrs : (&mut instrs CompilerIrInstrSeq)]
  [index : i64]) : CompilerIrInstr
  (replace!
    (array-ref instrs.slots index)
    (CompilerIrInstr.Jump (compiler-ir-label-none))))

(define (compiler-ir-instr-loop-dst-or
  [instr : (& CompilerIrInstr)]
  [fallback : i64]) : i64
  (match instr
    [(or (Mov dst _ _) (Gep dst _ _ _) (Load dst _ _) (Cast dst _ _ _)
         (Bitcast dst _ _ _) (BinOp dst _ _ _ _) (UnOp dst _ _ _) (Phi dst _ _))
      dst]
    [_ fallback]))

(define (compiler-ir-instr-array-loop-dst-or
  [slots : (& (__tl_dyn-array CompilerIrInstr))]
  [index : i64]
  [fallback : i64]) : i64
  (compiler-ir-instr-loop-dst-or (& (array-ref slots index)) fallback))

(define (compiler-ir-instr-seq-loop-dst-or
  [instrs : CompilerIrInstrSeq]
  [index : i64]
  [fallback : i64]) : i64
  (compiler-ir-instr-loop-dst-or
    (compiler-ir-instr-seq-borrow instrs index)
    fallback))

(define (compiler-ir-instr-return? [instr : (& CompilerIrInstr)]) : bool
  (match instr
    [(Return _) true]
    [_ false]))

(define (compiler-ir-instr-bounds-check? [instr : (& CompilerIrInstr)]) : bool
  (match instr
    [(BoundsCheck _ _ _) true]
    [_ false]))

;; Frame-destroying tail transfers need this conservative function-wide guard.
;; AddrOf creates a pointer to this frame; Alloc is included even before an
;; address is taken so storage-producing transformations remain conservative.
;; With neither producer, moves, casts, projections and calls cannot acquire a
;; pointer to this frame from valid input IR. This does not prove arbitrary IR
;; valid or validate unsafe integer-to-pointer operations.
;; Keep the classification exhaustive: a new instruction must make an explicit
;; decision about exposing local storage before tail transfers can use it.
(define (compiler-ir-instr-exposes-frame? [instr : (& instr CompilerIrInstr)]) : bool
  (match instr
    [(CompilerIrInstr.Alloc _ _) true]
    [(CompilerIrInstr.AddrOf _ _ _storage-words) true]
    [(CompilerIrInstr.Mov _ _ _) false]
    [(CompilerIrInstr.Gep _ _ _ _) false]
    [(CompilerIrInstr.Load _ _ _) false]
    [(CompilerIrInstr.StoreOwned _ _ _) false]
    [(CompilerIrInstr.StorePtr _ _ _) false]
    [(CompilerIrInstr.CopyBytes _ _ _) false]
    [(CompilerIrInstr.BoundsCheck _ _ _) false]
    [(CompilerIrInstr.Cast _ _ _ _) false]
    [(CompilerIrInstr.Bitcast _ _ _ _) false]
    [(CompilerIrInstr.BinOp _ _ _ _ _) false]
    [(CompilerIrInstr.UnOp _ _ _ _) false]
    [(CompilerIrInstr.LaneId _ _ _) false]
    [(CompilerIrInstr.Splat _ _ _ _) false]
    [(CompilerIrInstr.VectorBinOp _) false]
    [(CompilerIrInstr.VectorUnOp _) false]
    [(CompilerIrInstr.VectorPrefix _) false]
    [(CompilerIrInstr.VectorReduce _ _ _ _ _) false]
    [(CompilerIrInstr.VectorCompare _) false]
    [(CompilerIrInstr.MaskBinOp _ _ _ _ _) false]
    [(CompilerIrInstr.MaskNot _ _ _) false]
    [(CompilerIrInstr.MaskReduce _ _ _ _) false]
    [(CompilerIrInstr.Select _) false]
    [(CompilerIrInstr.VectorLoad _ _ _ _ _) false]
    [(CompilerIrInstr.VectorStore _) false]
    [(CompilerIrInstr.PredicatedStore _) false]
    [(CompilerIrInstr.PredicatedLoad _) false]
    [(CompilerIrInstr.GatherLoad _) false]
    [(CompilerIrInstr.VectorShuffle _) false]
    [(CompilerIrInstr.TailMask _ _ _ _) false]
    [(CompilerIrInstr.EntryArgc _) false]
    [(CompilerIrInstr.EntryArgv _) false]
    [(CompilerIrInstr.EntryEnvp _) false]
    [(CompilerIrInstr.CpuId _ _ _ _) false]
    [(CompilerIrInstr.Xgetbv _ _) false]
    [(CompilerIrInstr.Syscall _ _) false]
    [(CompilerIrInstr.Call _ _ _ _) false]
    [(CompilerIrInstr.CallIndirect _) false]
    [(CompilerIrInstr.CallIndirectC _) false]
    [(CompilerIrInstr.CallCAbiStoreResult _) false]
    [(CompilerIrInstr.CallIndirectCAbiStoreResult _) false]
    [(CompilerIrInstr.SpmdCall _) false]
    [(CompilerIrInstr.TailCall _ _ _) false]
    [(CompilerIrInstr.Store _ _ _) false]
    [(CompilerIrInstr.Jump _) false]
    [(CompilerIrInstr.Branch _ _ _) false]
    [(CompilerIrInstr.TotalEnumBranch _ _ _) false]
    [(CompilerIrInstr.Return _) false]
    [(CompilerIrInstr.Phi _ _ _) false]
    [(CompilerIrInstr.Pack _ _ _) false]
    [(CompilerIrInstr.Word _ _ _ _) false]
    [(CompilerIrInstr.TailCallIndirect _ _ _) false]
    [(CompilerIrInstr.Switch _ _ _ _) false]
    [(CompilerIrInstr.TotalEnumSwitch _ _ _ _ _) false]))

(define (compiler-ir-instrs-expose-frame?
  [instrs : (& instrs CompilerIrInstrSeq)]) : bool
  (if (or (< instrs.len 0) (> instrs.len (array-length instrs.slots)))
    true
    (let
      [index : i64 0]
      (while (< index instrs.len)
        (when
          (compiler-ir-instr-exposes-frame? (& (array-ref instrs.slots index)))
          (return true))
        (set! index (+ index 1)))
      false)))

(define (compiler-ir-block-exposes-frame? [block : (& block CompilerIrBlock)]) : bool
  (match block
    [(CompilerIrBlock.Block _ instrs) (compiler-ir-instrs-expose-frame? instrs)]))

;; Inspect logical entries directly, without converting or cloning block lists.
;; Invalid sequence lengths deny tail transfer before any slot is accessed.
(define (compiler-ir-blocks-expose-frame?
  [blocks : (& blocks CompilerIrBlockList)]) : bool
  (match blocks
    [(CompilerIrBlockList.Array seq)
      (if (or (< seq.len 0) (> seq.len (array-length seq.slots)))
        true
        (let
          [index : i64 0]
          (while (< index seq.len)
            (when
              (compiler-ir-block-exposes-frame? (& (array-ref seq.slots index)))
              (return true))
            (set! index (+ index 1)))
          false))]))

;; Whether a frame address this activation creates can outlive a frame-reusing
;; tail transfer, after LLVM's capture tracking. Alloc and AddrOf create one;
;; Mov, Gep, Phi, casts and arithmetic derive more from one. A load, store or
;; copy through one (its address role), a branch on one and a bounds check of
;; one keep it in the frame. Every other use may carry it out of the
;; activation: a call or syscall argument, a stored, returned or packed value,
;; a vector operand. Without such a use, nothing the tail transfer leaves
;; behind can reach the reused frame. An invalid sequence answers true.
(define (compiler-ir-frame-instr-uses?
  [derived : (& derived ir_i64_i64_map.Map)]
  [instr : (& CompilerIrInstr)]
  [uses : (&mut uses CompilerIrUseList)]
  [escape? : bool]) : bool
  (let
    [short : CompilerIrShortVarUses (compiler-ir-instr-short-var-uses instr)]
    (when
      (compiler-ir-short-var-uses-symbol-free? (& short))
      (let
        [derived? : bool
          (or
            (and
              (>= short.first 0)
              (ir_i64_i64_map.contains? derived short.first))
            (and
              (>= short.second 0)
              (ir_i64_i64_map.contains? derived short.second)))]
        ;; An escaping use also depends on its role. Consult the full walk
        ;; only when a short instruction has a derived operand.
        (when (or (not escape?) (not derived?)) (return derived?))))
    (set! uses.len 0)
    (compiler-ir-instr-uses-into! instr uses)
    (for [use (& uses)]
      (when
        (and
          (= use.kind (VarUse))
          (or
            (not escape?)
            (and (!= use.role (Address)) (!= use.role (Condition))))
          (ir_i64_i64_map.contains? derived use.id))
        (return true)))
    false))

;; The destination a frame address flows into through this instruction, or -1.
(define (compiler-ir-frame-propagating-dst [instr : (& instr CompilerIrInstr)]) : i64
  (match instr
    [(or (CompilerIrInstr.Mov dst _ _) (CompilerIrInstr.Gep dst _ _ _)
         (CompilerIrInstr.Phi dst _ _) (CompilerIrInstr.Cast dst _ _ _)
         (CompilerIrInstr.Bitcast dst _ _ _) (CompilerIrInstr.BinOp dst _ _ _ _)
         (CompilerIrInstr.UnOp dst _ _ _))
      dst]
    [_ -1]))

(define (compiler-ir-block-seq-vars-escape?
  [seq : (& seq CompilerIrBlockSeq)]
  [derived : (&mut derived ir_i64_i64_map.Map)]) : bool
  (let
    [uses : CompilerIrUseList (compiler-ir-use-list-new)]
    [changed : bool true]
    (while changed
      (set! changed false)
      (for [b (iterator.range 0 seq.len)]
        (match (& (array-ref seq.slots b))
          [(CompilerIrBlock.Block _ instrs)
            (for [i (iterator.range 0 instrs.len)]
              (let
                [instr (compiler-ir-instr-seq-borrow instrs i)]
                [dst : i64 (compiler-ir-frame-propagating-dst instr)]
                (when
                  (and
                    (>= dst 0)
                    (not (ir_i64_i64_map.contains? derived dst))
                    (compiler-ir-frame-instr-uses?
                      derived
                      instr
                      (&mut uses)
                      false))
                  (ir_i64_i64_map.insert-ref! derived dst 1)
                  (set! changed true))))])))
    (for [b (iterator.range 0 seq.len)]
      (match (& (array-ref seq.slots b))
        [(CompilerIrBlock.Block _ instrs)
          (for [i (iterator.range 0 instrs.len)]
            (let
              [instr (compiler-ir-instr-seq-borrow instrs i)]
              (when
                (and
                  (< (compiler-ir-frame-propagating-dst instr) 0)
                  (match instr
                    [(CompilerIrInstr.BoundsCheck _ _ _) false]
                    [_ true])
                  (compiler-ir-frame-instr-uses? derived instr (&mut uses) true))
                (return true))))]))
    false))

(define (compiler-ir-blocks-capture-frame?
  [blocks : (& blocks CompilerIrBlockList)]) : bool
  (match blocks
    [(CompilerIrBlockList.Array seq)
      (if (or (< seq.len 0) (> seq.len (array-length seq.slots)))
        true
        (let
          [derived : ir_i64_i64_map.Map (ir_i64_i64_map.with-capacity 8)]
          (for [b (iterator.range 0 seq.len)]
            (match (& (array-ref seq.slots b))
              [(CompilerIrBlock.Block _ instrs)
                (for [i (iterator.range 0 instrs.len)]
                  (match (& (array-ref instrs.slots i))
                    [(or (CompilerIrInstr.Alloc dst _)
                         (CompilerIrInstr.AddrOf dst _ _))
                      (ir_i64_i64_map.insert-ref! (&mut derived) dst 1)]
                    [_ unit]))]))
          (compiler-ir-block-seq-vars-escape? (& seq) (&mut derived))))]))

;; Whether any var id in `roots[0..root-count)` (or an address derived from
;; one via Mov/Gep/Phi/casts/arithmetic) escapes through a non-Address/Condition
;; use in `blocks`. Used by tail-call emission to detect when an incoming SysV
;; Memory-class parameter address can be observed after outgoing tail stack
;; arguments overwrite its incoming stack slots (#9289).
(define (compiler-ir-blocks-vars-escape?
  [blocks : (& blocks CompilerIrBlockList)]
  [roots : (& roots (__tl_dyn-array i64))]
  [root-count : i64]) : bool
  (if (<= root-count 0)
    false
    (match blocks
      [(CompilerIrBlockList.Array seq)
        (if (or (< seq.len 0) (> seq.len (array-length seq.slots)))
          true
          (let
            [derived : ir_i64_i64_map.Map
              (ir_i64_i64_map.with-capacity (+ root-count 8))]
            (for [i (iterator.range 0 root-count)]
              (ir_i64_i64_map.insert-ref! (&mut derived) (array-ref roots i) 1))
            (compiler-ir-block-seq-vars-escape? (& seq) (&mut derived))))])))

;; Blocks a frame address may have reached: every block holding a producer and
;; every block a CFG path leads to from one. Each block is pushed once.
(defstruct CompilerIrFrameWalk
  (marks (__tl_dyn-array bool))
  (stack (__tl_dyn-array i64))
  (depth i64)
  (unknown bool))

(define (compiler-ir-frame-walk-push!
  [walk : (&mut walk CompilerIrFrameWalk)]
  [index : i64]) : unit
  (unless
    (array-ref walk.marks index)
    (set! (array-ref walk.marks index) true)
    (set! (array-ref walk.stack walk.depth) index)
    (+= walk.depth 1)))

(define (compiler-ir-frame-walk-visit!
  [positions : (& positions ir_i64_i64_map.Map)]
  [walk : (&mut walk CompilerIrFrameWalk)]
  [label : i64]) : unit
  (match (ir_i64_i64_map.get positions label)
    [(ir_i64_i64_map.LookupFound at) (compiler-ir-frame-walk-push! walk at)]
    [(ir_i64_i64_map.LookupMissing) (set! walk.unknown true)]))

;; The per-site form of the guard above, after LLVM's tail-call marking: a
;; frame address exists only once an Alloc or AddrOf of this activation has
;; run, and that state flows forward along CFG edges. A tail transfer in block
;; `label` may retire the frame when no producer is in that block and no block
;; holding one reaches it. An edge to an unknown label, an unknown `label` or
;; an invalid sequence answers true.
(define (compiler-ir-blocks-expose-frame-at?
  [blocks : (& blocks CompilerIrBlockList)]
  [label : i64]) : bool
  (compiler-ir-blocks-expose-frame-at-given?
    blocks
    (compiler-ir-blocks-frame-may-escape? blocks)
    label))

;; The whole-function half of compiler-ir-blocks-expose-frame-at?: some
;; instruction creates a frame address and some use may carry one out of the
;; activation. It depends only on `blocks`, so a caller asking for several
;; sites of one function may compute it once.
(define (compiler-ir-blocks-frame-may-escape?
  [blocks : (& blocks CompilerIrBlockList)]) : bool
  (and
    (compiler-ir-blocks-expose-frame? blocks)
    (compiler-ir-blocks-capture-frame? blocks)))

;; compiler-ir-blocks-expose-frame-at? with its whole-function half,
;; `may-escape?`, already computed for `blocks`.
(define (compiler-ir-blocks-expose-frame-at-given?
  [blocks : (& blocks CompilerIrBlockList)]
  [may-escape? : bool]
  [label : i64]) : bool
  (if (not may-escape?)
    false
    (match blocks
      [(CompilerIrBlockList.Array seq)
        (let
          [count : i64 seq.len]
          [positions : ir_i64_i64_map.Map (ir_i64_i64_map.with-capacity count)]
          [walk : CompilerIrFrameWalk
            (CompilerIrFrameWalk
              (__tl_make-array bool count)
              (__tl_make-array i64 count)
              0
              false)]
          (for [index (iterator.range 0 count)]
            (match (& (array-ref seq.slots index))
              [(CompilerIrBlock.Block block-label _)
                (ir_i64_i64_map.insert-ref! (&mut positions) block-label index)]))
          (for [index (iterator.range 0 count)]
            (when
              (compiler-ir-block-exposes-frame? (& (array-ref seq.slots index)))
              (compiler-ir-frame-walk-push! (&mut walk) index)))
          (while (> walk.depth 0)
            (-= walk.depth 1)
            (match (& (array-ref seq.slots (array-ref walk.stack walk.depth)))
              [(CompilerIrBlock.Block _ instrs)
                (for [pos (iterator.range 0 instrs.len)]
                  (compiler-ir-instr-visit-successors
                    (& (array-ref instrs.slots pos))
                    compiler-ir-frame-walk-visit!
                    (& positions)
                    (&mut walk)))]))
          (or
            walk.unknown
            (match (ir_i64_i64_map.get (& positions) label)
              [(ir_i64_i64_map.LookupFound at) (array-ref walk.marks at)]
              [(ir_i64_i64_map.LookupMissing) true])))])))

(define (compiler-ir-instr-seq-phi?
  [instrs : (& instrs CompilerIrInstrSeq)]
  [index : i64]) : bool
  (match (& (array-ref instrs.slots index))
    [(Phi _ _ _) true]
    [_ false]))

(define (compiler-ir-instr-seq-bounds-check?
  [instrs : (& instrs CompilerIrInstrSeq)]
  [index : i64]) : bool
  (match (& (array-ref instrs.slots index))
    [(BoundsCheck _ _ _) true]
    [_ false]))

(defenum CompilerIrInstrScalarFact
  (Other)
  (BinOp i64 CompilerIrBinOp CompilerIrValue CompilerIrValue ast.AstType)
  (Jump i64)
  (Branch CompilerIrValue i64 i64)
  (Phi i64 CompilerIrPhiInputSeq ast.AstType))

(define (compiler-ir-instr-scalar-fact [instr : CompilerIrInstr]) : CompilerIrInstrScalarFact
  (match instr
    [(BinOp dst op lhs rhs ty) (BinOp dst op lhs rhs ty)]
    [(Jump target) (Jump target)]
    [(or (Branch cond yes no) (TotalEnumBranch cond yes no))
      (Branch cond yes no)]
    [(Phi dst inputs ty) (Phi dst inputs ty)]
    [_ (Other)]))

(define (compiler-ir-instr-seq-set!
  [instrs : (&mut instrs CompilerIrInstrSeq)]
  [index : i64]
  [instr : CompilerIrInstr]) : unit
  (set! (array-ref instrs.slots index) instr))

(define (compiler-ir-block [label : i64] [instrs : CompilerIrInstrSeq]) : CompilerIrBlock
  (Block label instrs))

(defmacro (compiler-ir-block-seq-count [blocks : Expr]) : Expr
  `(__tl-project-field-name ,blocks "len"))

;; The same checked borrow and 0 <= index < len precondition as
;; compiler-ir-instr-seq-borrow.
(defmacro (compiler-ir-block-seq-borrow [blocks : Expr] [index : Expr]) : Expr
  `(& (array-ref (__tl-project-field-name ,blocks "slots") ,index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(defmacro (compiler-ir-block-seq-ref [blocks : Expr] [index : Expr]) : Expr
  `(compiler-ir-array-shared-view
    (__tl-project-field-name ,blocks "slots")
    ,index))

;; compiler-ir-instr-seq-take! for blocks: the placeholder is an empty block.
(define (compiler-ir-block-seq-take!
  [blocks : (&mut blocks CompilerIrBlockSeq)]
  [index : i64]) : CompilerIrBlock
  (replace!
    (array-ref blocks.slots index)
    (CompilerIrBlock.Block
      (compiler-ir-label-none)
      (compiler-ir-instr-seq-empty))))

(define (compiler-ir-block-list-empty) : CompilerIrBlockList
  (Array (CompilerIrBlockSeq (__tl_make-array CompilerIrBlock 0) 0)))

(define (compiler-ir-block-list-seq [blocks : CompilerIrBlockList]) : CompilerIrBlockSeq
  (match blocks
    [(Array seq) seq]))

;; The live blocks as a borrowed slice, for slice-pattern walkers.
(define (compiler-ir-block-list-view [list : (& list CompilerIrBlockList)]) : (&
    list
    (Slice CompilerIrBlock))
  (match list
    [(Array seq) (slice-view seq.slots 0 seq.len)]))

(define (compiler-ir-param-seq-empty) : CompilerIrParamSeq
  (CompilerIrParamSeq (__tl_make-array CompilerIrParam 0) 0))

(define (compiler-ir-param-seq-prepend
  [param : CompilerIrParam]
  [rest : CompilerIrParamSeq]) : CompilerIrParamSeq
  (let
    [count : i64 (+ 1 rest.len)]
    [slots : (__tl_dyn-array CompilerIrParam)
      (__tl_make-array CompilerIrParam count)]
    (set! (array-ref slots 0) param)
    (for [index (iterator.range 0 rest.len)]
      (set!
        (array-ref slots (+ index 1))
        (owned_view.compiler-owned-element-view rest.slots index)))
    (CompilerIrParamSeq slots count)))

(define (compiler-ir-param-seq-append-one
  [params : CompilerIrParamSeq]
  [param : CompilerIrParam]) : CompilerIrParamSeq
  (let
    [count : i64 (+ params.len 1)]
    [slots : (__tl_dyn-array CompilerIrParam)
      (__tl_make-array CompilerIrParam count)]
    (for [index (iterator.range 0 params.len)]
      (set!
        (array-ref slots index)
        (owned_view.compiler-owned-element-view params.slots index)))
    (set! (array-ref slots params.len) param)
    (CompilerIrParamSeq slots count)))

(define (compiler-ir-param-seq-count [params : (& params CompilerIrParamSeq)]) : i64
  params.len)

;; Keep the checked aggregate-array path used by the other dense IR families.
(define (compiler-ir-param-seq-borrow
  [params : (& params CompilerIrParamSeq)]
  [index : i64]) : (& params CompilerIrParam)
  (& (array-ref params.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-param-seq-ref
  [params : (& params CompilerIrParamSeq)]
  [index : i64]) : CompilerIrParam
  (compiler-ir-array-shared-view params.slots index))

(define (compiler-ir-function-seq-empty) : CompilerIrFunctionSeq
  (CompilerIrFunctionSeq (__tl_make-array CompilerIrFunction 0) 0))

(define (compiler-ir-function-seq-count
  [functions : (& functions CompilerIrFunctionSeq)]) : i64
  functions.len)

;; Keep the checked array-ref path; aggregate enum array elements need the array macro,
;; as with instruction and block sequences.
(define (compiler-ir-function-seq-borrow
  [functions : (& functions CompilerIrFunctionSeq)]
  [index : i64]) : (& functions CompilerIrFunction)
  (& (array-ref functions.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-function-seq-ref
  [functions : (& functions CompilerIrFunctionSeq)]
  [index : i64]) : CompilerIrFunction
  (compiler-ir-array-shared-view functions.slots index))

(defstruct CompilerIrInstrBuilder
  (slots (__tl_dyn-array CompilerIrInstr))
  (len i64))

(defstruct CompilerIrValueBuilder
  (slots (__tl_dyn-array CompilerIrValue))
  (len i64))

(defstruct CompilerIrPhiInputBuilder
  (slots (__tl_dyn-array CompilerIrPhiInput))
  (len i64))

(defstruct CompilerIrBlockBuilder
  (slots (__tl_dyn-array CompilerIrBlock))
  (len i64))

(defstruct CompilerIrParamBuilder
  (slots (__tl_dyn-array CompilerIrParam))
  (len i64))

(defstruct CompilerIrFunctionBuilder
  (slots (__tl_dyn-array CompilerIrFunction))
  (len i64))

(defstruct CompilerIrGlobalBuilder
  (slots (__tl_dyn-array CompilerIrGlobal))
  (len i64))

(defstruct CompilerIrExternBuilder
  (slots (__tl_dyn-array CompilerIrExtern))
  (len i64))

(define (compiler-ir-builder-capacity [capacity : i64]) : i64
  (if (< capacity 1)
    1
    capacity))

(compiler-ir-dense-builder
  CompilerIrValue
  CompilerIrValueBuilder
  CompilerIrValueSeq
  compiler-ir-value-builder
  exact
  snapshot)

(define (compiler-ir-value-builder-append-seq!
  [builder : (&mut builder CompilerIrValueBuilder)]
  [values : (& CompilerIrValueSeq)]) : unit
  (let
    [index : i64 0]
    (while (< index values.len)
      (compiler-ir-value-builder-push!
        builder
        (compiler-ir-value-seq-ref values index))
      (set! index (+ index 1)))))

(define (compiler-ir-value-seq-prepend
  [value : (& CompilerIrValue)]
  [values : (& CompilerIrValueSeq)]) : CompilerIrValueSeq
  (let
    [builder : CompilerIrValueBuilder
      (compiler-ir-value-builder-with-capacity (+ values.len 1))]
    (compiler-ir-value-builder-push!
      (&mut builder)
      (owned_view.compiler-owned-reference-shared-view value))
    (compiler-ir-value-builder-append-seq! (&mut builder) values)
    (compiler-ir-value-builder-to-seq builder)))

(define (compiler-ir-value-seq-append-one
  [values : (& CompilerIrValueSeq)]
  [value : (& CompilerIrValue)]) : CompilerIrValueSeq
  (let
    [builder : CompilerIrValueBuilder
      (compiler-ir-value-builder-with-capacity (+ values.len 1))]
    (compiler-ir-value-builder-append-seq! (&mut builder) values)
    (compiler-ir-value-builder-push!
      (&mut builder)
      (owned_view.compiler-owned-reference-shared-view value))
    (compiler-ir-value-builder-to-seq builder)))

(define (compiler-ir-value-seq-append
  [head : (& CompilerIrValueSeq)]
  [tail : (& CompilerIrValueSeq)]) : CompilerIrValueSeq
  (let
    [builder : CompilerIrValueBuilder
      (compiler-ir-value-builder-with-capacity (+ head.len tail.len))]
    (compiler-ir-value-builder-append-seq! (&mut builder) head)
    (compiler-ir-value-builder-append-seq! (&mut builder) tail)
    (compiler-ir-value-builder-to-seq builder)))

(compiler-ir-dense-builder
  CompilerIrPhiInput
  CompilerIrPhiInputBuilder
  CompilerIrPhiInputSeq
  compiler-ir-phi-input-builder
  exact-offset
  _)

(define (compiler-ir-phi-input-builder-append-seq!
  [builder : (&mut builder CompilerIrPhiInputBuilder)]
  [inputs : (& CompilerIrPhiInputSeq)]) : unit
  (for [index (iterator.range 0 inputs.len)]
    (compiler-ir-phi-input-builder-push!
      builder
      (compiler-ir-phi-input-seq-ref inputs index))))

(compiler-ir-dense-builder
  CompilerIrInstr
  CompilerIrInstrBuilder
  CompilerIrInstrSeq
  compiler-ir-instr-builder
  share
  _)

(define (compiler-ir-instr-builder-new) : CompilerIrInstrBuilder
  ;; Seed for the common small block: optimizer IR blocks are short
  ;; (entry/guard/branch fragments), so 8 covers most without a grow and
  ;; keeps the transient padding small. Capacity is invisible to the final IR
  ;; (the escape clone right-sizes every seq).
  (compiler-ir-instr-builder-with-capacity 8))

(define (compiler-ir-instr-builder-append-seq-range!
  [builder : (&mut builder CompilerIrInstrBuilder)]
  [instrs : (& instrs CompilerIrInstrSeq)]
  [start : i64]
  [end : i64]) : unit
  (for [index (iterator.range start end)]
    (compiler-ir-instr-builder-push!
      builder
      (compiler-ir-instr-seq-ref instrs index))))

(compiler-ir-dense-builder
  CompilerIrBlock
  CompilerIrBlockBuilder
  CompilerIrBlockSeq
  compiler-ir-block-builder
  _
  _)

;; Open-addressed label -> block id table (slots hold `id + 1`, zero is
;; empty; the id identifies its key through `labels`). Fold multiplied high
;; bits into the slot before masking: pruned labels need not retain the dense
;; numbering of the original body.
(define (compiler-ir-label-id-slot [label : i64] [mask : i64]) : i64
  (let
    [mixed : i64 (* label -7046029254386353131)]
    (bit-and (bit-xor mixed (cast (shr (cast mixed : u64) 29) : i64)) mask)))

;; The block id `label` maps to in `slots`, or -1 when it has none.
(define (compiler-ir-label-id-find
  [slots : (& slots (__tl_dyn-array i64))]
  [labels : (& labels (__tl_dyn-array i64))]
  [label : i64]) : i64
  (let
    [mask : i64 (- (array-length slots) 1)]
    [slot : i64 (compiler-ir-label-id-slot label mask)]
    (while true
      (let
        [entry : i64 (array-ref slots slot)]
        (if (= entry 0)
          (return -1)
          (let
            [id : i64 (- entry 1)]
            (if (= (array-ref labels id) label)
              (return id)
              (set! slot (bit-and (+ slot 1) mask)))))))
    -1))

(define (compiler-ir-block-builder-new) : CompilerIrBlockBuilder
  ;; Seed for the common small function: most lowered functions have four
  ;; or fewer blocks, so 4 covers them without a grow and keeps the transient
  ;; padding small. Capacity is invisible to the final IR (the escape clone
  ;; right-sizes every seq).
  (compiler-ir-block-builder-with-capacity 4))

(define (compiler-ir-block-builder-append-list!
  [builder : (&mut builder CompilerIrBlockBuilder)]
  [blocks : CompilerIrBlockList]) : unit
  (match blocks
    [(Array seq)
      (let
        [count : i64 seq.len]
        [src : (__tl_dyn-array CompilerIrBlock) seq.slots]
        (for [index (iterator.range 0 count)]
          (compiler-ir-block-builder-push!
            builder
            (compiler-ir-array-shared-view src index))))]))

(define (compiler-ir-block-builder-append-slice!
  [builder : (&mut builder CompilerIrBlockBuilder)]
  [blocks : (& blocks (Slice CompilerIrBlock))]) : unit
  (match blocks
    [(slice) unit]
    [(slice block & rest)
      (compiler-ir-block-builder-push!
        builder
        (owned_view.compiler-owned-reference-shared-view block))
      (compiler-ir-block-builder-append-slice! builder rest)]))

(define (compiler-ir-block-builder-to-list [builder : CompilerIrBlockBuilder]) : CompilerIrBlockList
  (Array (CompilerIrBlockSeq builder.slots builder.len)))

;; Block-list literals expand to one builder and forward pushes, so each
;; expansion owns its storage. `carrier` is an unevaluated call whose arguments
;; are the blocks.
(defmacro (compiler-ir-blocks-push!
  [builder : Expr]
  [carrier : Expr]
  [index : Expr]) : unit
  (match index
    [(Expr.Int i)
      (match carrier
        [(Expr.Call _ blocks)
          (if (>= i (comptime.expr-list-length blocks))
            `unit
            `(begin
              (compiler-ir-block-builder-push!
                ,builder
                ,(comptime.expr-list-nth blocks i))
              (compiler-ir-blocks-push!
                ,builder
                ,carrier
                ,(comptime.expr-int (+ i 1)))))]
        [_ `unit])]
    [_ `unit]))

(defmacro (compiler-ir-blocks [blocks : CompilerIrBlock ...]) : CompilerIrBlockList
  `(let
    [blocks-builder
      (compiler-ir-block-builder-with-capacity
        ,(comptime.expr-int (comptime.expr-list-length blocks)))]
    (compiler-ir-blocks-push!
      (&mut blocks-builder)
      (__compiler-ir-blocks ,@blocks)
      0)
    (compiler-ir-block-builder-to-list blocks-builder)))

;; The blocks, in order, followed by every block of `tail`. The blocks are
;; evaluated first, in source order, then `tail` once.
(defmacro (compiler-ir-blocks-with-tail
  [tail : CompilerIrBlockList]
  [blocks : CompilerIrBlock ...]) : CompilerIrBlockList
  `(let
    [blocks-builder
      (compiler-ir-block-builder-with-capacity
        ,(comptime.expr-int (comptime.expr-list-length blocks)))]
    (compiler-ir-blocks-push!
      (&mut blocks-builder)
      (__compiler-ir-blocks ,@blocks)
      0)
    (compiler-ir-block-builder-append-list! (&mut blocks-builder) ,tail)
    (compiler-ir-block-builder-to-list blocks-builder)))

(compiler-ir-dense-builder
  CompilerIrParam
  CompilerIrParamBuilder
  CompilerIrParamSeq
  compiler-ir-param-builder
  share
  snapshot)

(compiler-ir-dense-builder
  CompilerIrFunction
  CompilerIrFunctionBuilder
  CompilerIrFunctionSeq
  compiler-ir-function-builder
  share
  snapshot)

(define (compiler-ir-function-builder-new) : CompilerIrFunctionBuilder
  (compiler-ir-function-builder-with-capacity 8))

(define (compiler-ir-function-builder-append-seq!
  [builder : (&mut builder CompilerIrFunctionBuilder)]
  [functions : (& CompilerIrFunctionSeq)]) : unit
  (let
    [index : i64 0]
    (while (< index functions.len)
      (compiler-ir-function-builder-push!
        builder
        (compiler-ir-array-shared-view functions.slots index))
      (set! index (+ index 1)))))

(define (compiler-ir-function-builder-from-seq
  [functions : (& CompilerIrFunctionSeq)]) : CompilerIrFunctionBuilder
  (let
    [builder : CompilerIrFunctionBuilder
      (compiler-ir-function-builder-with-capacity functions.len)]
    (compiler-ir-function-builder-append-seq! (&mut builder) functions)
    builder))

(define (compiler-ir-function-seq1 [func : (& CompilerIrFunction)]) : CompilerIrFunctionSeq
  (let
    [builder : CompilerIrFunctionBuilder
      (compiler-ir-function-builder-with-capacity 1)]
    (compiler-ir-function-builder-push!
      (&mut builder)
      (owned_view.compiler-owned-reference-shared-view func))
    (compiler-ir-function-builder-to-seq builder)))

(define (compiler-ir-function-seq-prepend
  [func : (& CompilerIrFunction)]
  [functions : (& CompilerIrFunctionSeq)]) : CompilerIrFunctionSeq
  (let
    [builder : CompilerIrFunctionBuilder
      (compiler-ir-function-builder-with-capacity (+ functions.len 1))]
    (compiler-ir-function-builder-push!
      (&mut builder)
      (owned_view.compiler-owned-reference-shared-view func))
    (compiler-ir-function-builder-append-seq! (&mut builder) functions)
    (compiler-ir-function-builder-to-seq builder)))

(define (compiler-ir-global-seq-empty) : CompilerIrGlobalSeq
  (CompilerIrGlobalSeq (__tl_make-array CompilerIrGlobal 0) 0))

(compiler-ir-dense-builder
  CompilerIrGlobal
  CompilerIrGlobalBuilder
  CompilerIrGlobalSeq
  compiler-ir-global-builder
  share
  snapshot-seq)

(define (compiler-ir-global-builder-from-seq
  [globals : (& CompilerIrGlobalSeq)]) : CompilerIrGlobalBuilder
  (let
    [builder : CompilerIrGlobalBuilder
      (compiler-ir-global-builder-with-capacity globals.len)]
    (compiler-ir-global-builder-copy-range!
      (&mut builder.slots)
      (& globals.slots)
      globals.len)
    (set! builder.len globals.len)
    builder))

(define (compiler-ir-extern-seq-empty) : CompilerIrExternSeq
  (CompilerIrExternSeq (__tl_make-array CompilerIrExtern 0) 0))

(define (compiler-ir-extern-seq1 [a : CompilerIrExtern]) : CompilerIrExternSeq
  (let
    [slots (__tl_make-array CompilerIrExtern 1)]
    (set! (array-ref slots 0) a)
    (CompilerIrExternSeq slots 1)))

(define (compiler-ir-extern-seq2 [a : CompilerIrExtern] [b : CompilerIrExtern]) : CompilerIrExternSeq
  (let
    [slots (__tl_make-array CompilerIrExtern 2)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (CompilerIrExternSeq slots 2)))

(define (compiler-ir-extern-seq4
  [a : CompilerIrExtern]
  [b : CompilerIrExtern]
  [c : CompilerIrExtern]
  [d : CompilerIrExtern]) : CompilerIrExternSeq
  (let
    [slots (__tl_make-array CompilerIrExtern 4)]
    (set! (array-ref slots 0) a)
    (set! (array-ref slots 1) b)
    (set! (array-ref slots 2) c)
    (set! (array-ref slots 3) d)
    (CompilerIrExternSeq slots 4)))

(define (compiler-ir-global-seq-count
  [globals : (& globals CompilerIrGlobalSeq)]) : i64
  globals.len)

(define (compiler-ir-global-seq-borrow
  [globals : (& globals CompilerIrGlobalSeq)]
  [index : i64]) : (& globals CompilerIrGlobal)
  (& (array-ref globals.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-global-seq-ref
  [globals : (& globals CompilerIrGlobalSeq)]
  [index : i64]) : CompilerIrGlobal
  (compiler-ir-array-shared-view globals.slots index))

(compiler-ir-dense-builder
  CompilerIrExtern
  CompilerIrExternBuilder
  CompilerIrExternSeq
  compiler-ir-extern-builder
  _
  snapshot-seq)

(define (compiler-ir-extern-builder-from-seq
  [externs : (& CompilerIrExternSeq)]) : CompilerIrExternBuilder
  (let
    [builder : CompilerIrExternBuilder
      (compiler-ir-extern-builder-with-capacity externs.len)]
    (compiler-ir-extern-builder-copy-range!
      (&mut builder.slots)
      (& externs.slots)
      externs.len)
    (set! builder.len externs.len)
    builder))

(define (compiler-ir-extern-seq-count
  [externs : (& externs CompilerIrExternSeq)]) : i64
  externs.len)

(define (compiler-ir-extern-seq-borrow
  [externs : (& externs CompilerIrExternSeq)]
  [index : i64]) : (& externs CompilerIrExtern)
  (& (array-ref externs.slots index)))

;; A by-value shallow copy of the element, for the callers that still
;; need an owned value; it reads without a bounds check.
(define (compiler-ir-extern-seq-ref
  [externs : (& externs CompilerIrExternSeq)]
  [index : i64]) : CompilerIrExtern
  (compiler-ir-array-shared-view externs.slots index))

(define (compiler-ir-extern-default-id
  [name-id : i64]
  [name : String]
  [ty : ast.AstType]) : CompilerIrExtern
  (Extern
    name-id
    name-id
    name
    ty
    (C)
    name-id
    (ast.ast-extern-link-input-list-new)
    false
    (CompilerIrReturnStorage.None)
    false
    (CompilerIrGlobalStorage.Word)
    false))

(define (compiler-ir-clone-value [value : (& CompilerIrValue)]) : CompilerIrValue
  (match value
    [(Var id) (Var id)]
    [(Global name) (Global (compiler-ir-symbol-clone name))]
    [(GlobalAddr name) (GlobalAddr (compiler-ir-symbol-clone name))]
    [(Function name) (Function (compiler-ir-symbol-clone name))]
    [(I64 n) (I64 n)]
    [(F64 n) (F64 n)]
    [(Bool b) (Bool b)]
    [(Char c) (Char c)]
    [(String s) (String (box (string.copy s)))]
    [(StrDesc s) (StrDesc (box (string.copy s)))]
    [(Bytes s) (Bytes (box (string.copy s)))]
    [(StaticArray s) (StaticArray (box (string.copy s)))]
    [(RuntimeGlobal init) (RuntimeGlobal (compiler-ir-symbol-clone init))]
    [(Unit) (Unit)]))

(define (compiler-ir-clone-spmd-backend [backend : CompilerIrSpmdBackend]) : CompilerIrSpmdBackend
  (match backend
    [(Scalar) (Scalar)]
    [(Sse2) (Sse2)]
    [(Avx2) (Avx2)]
    [(Avx512) (Avx512)]))

(define (compiler-ir-clone-spmd-value-class [class : CompilerIrSpmdValueClass]) : CompilerIrSpmdValueClass
  (match class
    [(Uniform) (Uniform)]
    [(Varying) (Varying)]
    [(Mask) (Mask)]))

(define (compiler-ir-clone-spmd-call-arg
  [pools : ast.AstNodePoolContext]
  [arg : (& CompilerIrSpmdCallArg)]) : CompilerIrSpmdCallArg
  (match (owned_view.compiler-owned-reference-shared-view arg)
    [(Arg class value ty)
      (Arg
        (compiler-ir-clone-spmd-value-class class)
        (compiler-ir-clone-value (& value))
        (compiler-ir-clone-type pools ty))]))

(define (compiler-ir-clone-spmd-call-arg-seq-fill
  [pools : ast.AstNodePoolContext]
  [src : (& (__tl_dyn-array CompilerIrSpmdCallArg))]
  [dst : (&mut dst (__tl_dyn-array CompilerIrSpmdCallArg))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (compiler-ir-clone-spmd-call-arg pools (& (array-ref src index))))
    (compiler-ir-clone-spmd-call-arg-seq-fill pools src dst (+ index 1) count)))

(define (compiler-ir-clone-spmd-call-arg-seq
  [pools : ast.AstNodePoolContext]
  [seq : CompilerIrSpmdCallArgSeq]) : CompilerIrSpmdCallArgSeq
  ;; A full IR clone must also deep-clone AstType. Keep this representation
  ;; traversal explicit instead of pretending the value-only SPMD mapper can
  ;; preserve metadata here.
  (let
    [count : i64 seq.len]
    [src : (__tl_dyn-array CompilerIrSpmdCallArg) seq.slots]
    [dst : (__tl_dyn-array CompilerIrSpmdCallArg)
      (__tl_make-array CompilerIrSpmdCallArg count)]
    (compiler-ir-clone-spmd-call-arg-seq-fill pools (& src) (&mut dst) 0 count)
    (CompilerIrSpmdCallArgSeq dst count)))

(define (compiler-ir-clone-spmd-call-result
  [pools : ast.AstNodePoolContext]
  [result : (& CompilerIrSpmdCallResult)]) : CompilerIrSpmdCallResult
  (match (owned_view.compiler-owned-reference-shared-view result)
    [(Unit) (Unit)]
    [(Value dst class ty)
      (Value
        dst
        (compiler-ir-clone-spmd-value-class class)
        (compiler-ir-clone-type pools ty))]))

(define (compiler-ir-phi-input-seq-reverse-onto
  [inputs : (& CompilerIrPhiInputSeq)]
  [acc : (& CompilerIrPhiInputSeq)]) : CompilerIrPhiInputSeq
  (let
    [builder : CompilerIrPhiInputBuilder
      (compiler-ir-phi-input-builder-with-capacity (+ inputs.len acc.len))]
    [index : i64 (- inputs.len 1)]
    (while (>= index 0)
      (compiler-ir-phi-input-builder-push!
        (&mut builder)
        (compiler-ir-phi-input-seq-ref inputs index))
      (-= index 1))
    (compiler-ir-phi-input-builder-append-seq! (&mut builder) acc)
    (compiler-ir-phi-input-builder-to-seq builder)))

;; Deep-clone a (flattened) AstType into the CURRENT arena. The builtin
;; clone$AstType copies the i64 ty-pool child ids verbatim, which only SHARES the
;; source's ty-pool nodes. That breaks the per-function optimizer arena
;; escape: a type pushed during optimization lives in the scratch arena, so a
;; shared id dangles once the scratch is rewound. Re-pushing each child here puts
;; the cloned subtree's nodes in the (enclosing) arena current during the escape
;; clone, so the escaped function owns valid type nodes after the rewind.
;; Variants without i64 children (nullary, and the String/lifetime-carrying named
;; types) have no ty-pool ids, so the builtin clone is correct for them.
(define (compiler-ir-clone-type-memo
  [pools : ast.AstNodePoolContext]
  [memo : (&mut memo ir_i64_i64_map.Map)]
  [ty : ast.AstType]) : ast.AstType
  (match (ast.ast-global-shared-view ty)
    [(Func args ret)
      (Func
        (box (compiler-ir-clone-type-list-memo pools memo (& (deref args))))
        (compiler-ir-clone-type-id pools memo ret))]
    [(Tuple elems)
      (Tuple
        (box (compiler-ir-clone-type-list-memo pools memo (& (deref elems)))))]
    [(Array elem len) (Array (compiler-ir-clone-type-id pools memo elem) len)]
    [(DynArray elem) (DynArray (compiler-ir-clone-type-id pools memo elem))]
    [(Slice elem) (Slice (compiler-ir-clone-type-id pools memo elem))]
    [(Box elem) (Box (compiler-ir-clone-type-id pools memo elem))]
    [(Region region inner)
      (Region region (compiler-ir-clone-type-id pools memo inner))]
    [(Invalidate lifetime inner)
      (Invalidate lifetime (compiler-ir-clone-type-id pools memo inner))]
    [(Ref region inner)
      (Ref region (compiler-ir-clone-type-id pools memo inner))]
    [(MutRef region inner)
      (MutRef region (compiler-ir-clone-type-id pools memo inner))]
    [(Ptr elem) (Ptr (compiler-ir-clone-type-id pools memo elem))]
    [(MutPtr elem) (MutPtr (compiler-ir-clone-type-id pools memo elem))]
    [_ (ast.clone-ast-type (& ty))]))

;; An unallocated memo: most types reach no compound node twice, so the first
;; insert pays for the table.
(define (compiler-ir-type-memo-empty) : ir_i64_i64_map.Map
  (ir_i64_i64_map.Map
    (__tl_make-array ir_i64_i64_map.GeneratedHashmapSlot 0)
    0
    0))

;; Only a node with several children multiplies the paths through a type DAG
;; (`(Tuple t t)` reaches `t` twice), so memos key just those nodes.
(define (compiler-ir-type-branches? [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (Func _ _) (Tuple _)) true]
    [_ false]))

;; The memo maps each branching source id to its clone, so one clone visits
;; each distinct branching node once instead of once per path.
(define (compiler-ir-clone-type-id
  [pools : ast.AstNodePoolContext]
  [memo : (&mut memo ir_i64_i64_map.Map)]
  [id : i64]) : i64
  (let
    [source : ast.AstType (ast.ast-node-pool-context-type-get (& pools) id)]
    (if (not (compiler-ir-type-branches? (& source)))
      (ast.ast-node-pool-context-type-push
        pools
        (compiler-ir-clone-type-memo pools memo source))
      (match (ir_i64_i64_map.get (& memo) id)
        [(LookupFound cloned) cloned]
        [(LookupMissing)
          (let
            [cloned : i64
              (ast.ast-node-pool-context-type-push
                pools
                (compiler-ir-clone-type-memo pools memo source))]
            (ir_i64_i64_map.insert-ref! memo id cloned)
            cloned)]))))

(define (compiler-ir-clone-type
  [pools : ast.AstNodePoolContext]
  [ty : ast.AstType]) : ast.AstType
  (match (& ty)
    [(or (Func _ _) (Tuple _) (Array _ _) (DynArray _) (Slice _) (Box _)
         (Region _ _) (Invalidate _ _) (Ref _ _) (MutRef _ _) (Ptr _)
         (MutPtr _))
      (let
        [memo : ir_i64_i64_map.Map (compiler-ir-type-memo-empty)]
        (compiler-ir-clone-type-memo pools (&mut memo) ty))]
    [_ (ast.clone-ast-type (& ty))]))

(define (compiler-ir-clone-type-list-into
  [pools : ast.AstNodePoolContext]
  [memo : (&mut memo ir_i64_i64_map.Map)]
  [tys : (& tys ast.AstTypeList)]
  [out : (&mut out ast.AstTypeList)]
  [index : i64]) : unit
  (unless
    (>= index (ast.ast-type-list-len tys))
    (ast.ast-type-list-push
      out
      (compiler-ir-clone-type-id
        pools
        memo
        (ast.ast-type-list-get tys index (ast.ast-type-id-fallback))))
    (compiler-ir-clone-type-list-into pools memo tys out (+ index 1))))

(define (compiler-ir-clone-type-list-memo
  [pools : ast.AstNodePoolContext]
  [memo : (&mut memo ir_i64_i64_map.Map)]
  [tys : (& ast.AstTypeList)]) : ast.AstTypeList
  (let
    [out : ast.AstTypeList
      (ast.ast-type-list-with-capacity (ast.ast-type-list-len tys))]
    (compiler-ir-clone-type-list-into pools memo tys (&mut out) 0)
    out))

(define (compiler-ir-clone-type-list
  [pools : ast.AstNodePoolContext]
  [tys : (& ast.AstTypeList)]) : ast.AstTypeList
  (let
    [memo : ir_i64_i64_map.Map (compiler-ir-type-memo-empty)]
    (compiler-ir-clone-type-list-memo pools (&mut memo) tys)))

(define (compiler-ir-clone-operand
  [_pools : ast.AstNodePoolContext]
  [_role : CompilerIrOperandRole]
  [value : CompilerIrValue]) : CompilerIrValue
  (compiler-ir-clone-value (& value)))

;; Labels are ids; mapping them through a real function still rebuilds every
;; label container, which the clone must own.
(define (compiler-ir-clone-label
  [_pools : ast.AstNodePoolContext]
  [label : i64]) : i64
  label)

;; Deep-clone an instruction into the current arena: every value, type and
;; container is rebuilt. The SPMD origin descriptor carries its own types, so
;; SpmdCall is cloned field by field.
(define (compiler-ir-clone-instr
  [pools : ast.AstNodePoolContext]
  [instr : CompilerIrInstr]) : CompilerIrInstr
  (match (compiler-ir-global-shared-view instr)
    [(SpmdCall
        (box (fields callee backend lanes active-mask args result origin)))
      (ir-instr-spmd-call-with-origin
        (compiler-ir-symbol-clone callee)
        (compiler-ir-clone-spmd-backend backend)
        lanes
        (compiler-ir-clone-value (& active-mask))
        (compiler-ir-clone-spmd-call-arg-seq pools args)
        (compiler-ir-clone-spmd-call-result pools (& result))
        (compiler-ir-clone-spmd-call-origin pools (& origin)))]
    [_
      (compiler-ir-instr-map
        instr
        compiler-ir-clone-operand
        _
        compiler-ir-clone-type
        compiler-ir-clone-label
        pools)]))

(define (compiler-ir-clone-instr-at
  [pools : ast.AstNodePoolContext]
  [src : (& (__tl_dyn-array CompilerIrInstr))]
  [index : i64]) : CompilerIrInstr
  (compiler-ir-clone-instr
    pools
    (compiler-ir-array-shared-view
      (owned_view.compiler-owned-reference-shared-view src)
      index)))

(define (compiler-ir-clone-instr-seq-fill
  [pools : ast.AstNodePoolContext]
  [src : (& (__tl_dyn-array CompilerIrInstr))]
  [dst : (&mut dst (__tl_dyn-array CompilerIrInstr))]
  [index : i64]
  [count : i64]) : unit
  (for [cursor (iterator.range index count)]
    (set! (array-ref dst cursor) (compiler-ir-clone-instr-at pools src cursor)))
  unit)

(define (compiler-ir-clone-instr-seq
  [pools : ast.AstNodePoolContext]
  [instrs : CompilerIrInstrSeq]) : CompilerIrInstrSeq
  (let
    [count : i64 instrs.len]
    [src : (__tl_dyn-array CompilerIrInstr) instrs.slots]
    [dst : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr count)]
    (compiler-ir-clone-instr-seq-fill pools (& src) (&mut dst) 0 count)
    (CompilerIrInstrSeq dst count)))

(define (compiler-ir-clone-block
  [pools : ast.AstNodePoolContext]
  [block : (& CompilerIrBlock)]) : CompilerIrBlock
  (match (owned_view.compiler-owned-reference-shared-view block)
    [(Block label instrs)
      (Block label (compiler-ir-clone-instr-seq pools instrs))]))

(define (compiler-ir-clone-block-list
  [pools : ast.AstNodePoolContext]
  [blocks : (& CompilerIrBlockList)]) : CompilerIrBlockList
  (match blocks
    [(Array seq)
      (let
        [count : i64 (compiler-ir-block-seq-count seq)]
        [out : CompilerIrBlockBuilder
          (compiler-ir-block-builder-with-capacity count)]
        (for [index (iterator.range 0 count)]
          (compiler-ir-block-builder-push!
            (&mut out)
            (compiler-ir-clone-block
              pools
              (compiler-ir-block-seq-borrow seq index))))
        (compiler-ir-block-builder-to-list out))]))

(define (compiler-ir-clone-param
  [pools : ast.AstNodePoolContext]
  [param : (& CompilerIrParam)]) : CompilerIrParam
  (match (owned_view.compiler-owned-reference-shared-view param)
    [(Param name ty id)
      (Param (string.copy name) (compiler-ir-clone-type pools ty) id)]))

(define (compiler-ir-clone-param-seq
  [pools : ast.AstNodePoolContext]
  [params : (& CompilerIrParamSeq)]) : CompilerIrParamSeq
  (let
    [builder : CompilerIrParamBuilder
      (compiler-ir-param-builder-with-capacity params.len)]
    (for [index (iterator.range 0 params.len)]
      (compiler-ir-param-builder-push!
        (&mut builder)
        (compiler-ir-clone-param
          pools
          (compiler-ir-param-seq-borrow params index))))
    (compiler-ir-param-builder-to-seq builder)))

(define (compiler-ir-clone-function
  [pools : ast.AstNodePoolContext]
  [func : (& CompilerIrFunction)]) : CompilerIrFunction
  (match (owned_view.compiler-owned-reference-shared-view func)
    [(Function name params ret vars blocks function-abi cold?)
      (Function
        (compiler-ir-symbol-clone name)
        (compiler-ir-clone-param-seq pools (& params))
        (compiler-ir-clone-type pools ret)
        vars
        (compiler-ir-clone-block-list pools (& blocks))
        (compiler-ir-clone-function-abi pools (& function-abi))
        cold?)]))

(define (compiler-ir-clone-function-seq
  [pools : ast.AstNodePoolContext]
  [functions : (& CompilerIrFunctionSeq)]) : CompilerIrFunctionSeq
  (let
    [slots : (__tl_dyn-array CompilerIrFunction)
      (__tl_make-array CompilerIrFunction functions.len)]
    (for [index (iterator.range 0 functions.len)]
      (set!
        (array-ref slots index)
        (compiler-ir-clone-function pools (& (array-ref functions.slots index)))))
    (CompilerIrFunctionSeq slots functions.len)))

(define (compiler-ir-clone-global
  [pools : ast.AstNodePoolContext]
  [global : (& CompilerIrGlobal)]) : CompilerIrGlobal
  (match (owned_view.compiler-owned-reference-shared-view global)
    [(Global name ty value storage)
      (Global
        (compiler-ir-symbol-clone name)
        (compiler-ir-clone-type pools ty)
        (compiler-ir-clone-value (& value))
        (compiler-ir-global-storage-clone (& storage)))]))

(define (compiler-ir-clone-global-seq
  [pools : ast.AstNodePoolContext]
  [globals : (& CompilerIrGlobalSeq)]) : CompilerIrGlobalSeq
  (let
    [slots : (__tl_dyn-array CompilerIrGlobal)
      (__tl_make-array CompilerIrGlobal globals.len)]
    (for [index (iterator.range 0 globals.len)]
      (set!
        (array-ref slots index)
        (compiler-ir-clone-global
          pools
          (compiler-ir-global-seq-borrow globals index))))
    (CompilerIrGlobalSeq slots globals.len)))

(define (compiler-ir-clone-extern
  [pools : ast.AstNodePoolContext]
  [extern : (& CompilerIrExtern)]) : CompilerIrExtern
  (match (owned_view.compiler-owned-reference-shared-view extern)
    [(Extern
        name-id
        source-name-id
        name
        ty
        abi
        symbol-id
        links
        provided
        storage
        body-available
        cell
        cold?)
      (Extern
        name-id
        source-name-id
        (string.copy name)
        (compiler-ir-clone-type pools ty)
        (clone-ast-extern-abi (& abi))
        symbol-id
        (clone-ast-extern-link-input-list (& links))
        provided
        (compiler-ir-clone-return-storage pools storage)
        body-available
        (compiler-ir-global-storage-clone (& cell))
        cold?)]))

(define (compiler-ir-clone-extern-seq
  [pools : ast.AstNodePoolContext]
  [externs : (& CompilerIrExternSeq)]) : CompilerIrExternSeq
  (let
    [slots : (__tl_dyn-array CompilerIrExtern)
      (__tl_make-array CompilerIrExtern externs.len)]
    (for [index (iterator.range 0 externs.len)]
      (set!
        (array-ref slots index)
        (compiler-ir-clone-extern
          pools
          (compiler-ir-extern-seq-borrow externs index))))
    (CompilerIrExternSeq slots externs.len)))

(define (clone-ast-extern-abi [abi : (& ast.AstExternAbi)]) : ast.AstExternAbi
  (match abi
    [(ast.AstExternAbi.C) ast.AstExternAbi.C]
    [(ast.AstExternAbi.CVarargsOpen) ast.AstExternAbi.CVarargsOpen]
    [(ast.AstExternAbi.CVarargsTyped inner)
      (ast.AstExternAbi.CVarargsTyped (ast.clone-ast-type inner))]
    [(ast.AstExternAbi.TypeLisp) ast.AstExternAbi.TypeLisp]))

(define (clone-ast-extern-link-input [item : (& ast.AstExternLinkInput)]) : ast.AstExternLinkInput
  (match item
    [(ast.AstExternLinkInput.Lib name)
      (ast.AstExternLinkInput.Lib (string.copy name))]
    [(ast.AstExternLinkInput.Search path)
      (ast.AstExternLinkInput.Search (string.copy path))]
    [(ast.AstExternLinkInput.Arg arg)
      (ast.AstExternLinkInput.Arg (string.copy arg))]))

(define (clone-ast-extern-link-input-list
  [items : (& ast.AstExternLinkInputList)]) : ast.AstExternLinkInputList
  (let
    [slots : (__tl_dyn-array ast.AstExternLinkInput)
      (__tl_make-array ast.AstExternLinkInput items.len)]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (clone-ast-extern-link-input (& (array-ref items.slots index)))))
    (ast.AstExternLinkInputList slots items.len)))

(define (clone-compiler-ir-un-op [op : (& CompilerIrUnOp)]) : CompilerIrUnOp
  (deref op))

(define (clone-compiler-ir-bin-op [op : (& CompilerIrBinOp)]) : CompilerIrBinOp
  (deref op))

(define (clone-compiler-ir-maybe-value [value : (& CompilerIrMaybeValue)]) : CompilerIrMaybeValue
  (match value
    [(No) (No)]
    [(Some inner) (Some (compiler-ir-clone-value inner))]))

(define (clone-compiler-ir-value-seq [seq : (& CompilerIrValueSeq)]) : CompilerIrValueSeq
  (let
    [slots : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (compiler-ir-clone-value (& (array-ref seq.slots index)))))
    (CompilerIrValueSeq slots seq.len)))

(define (clone-compiler-ir-call-args [args : (& CompilerIrCallArgs)]) : CompilerIrCallArgs
  (match args
    [(Nil) (Nil)]
    [(One value) (One (compiler-ir-clone-value value))]
    [(Two pair)
      (compiler-ir-call-args-two
        (compiler-ir-clone-value (& pair.first))
        (compiler-ir-clone-value (& pair.second)))]
    [(Array slots)
      (let
        [len : i64 (array-length slots)]
        [out : (__tl_dyn-array CompilerIrValue)
          (__tl_make-array CompilerIrValue len)]
        (for [index (iterator.range 0 len)]
          (set!
            (array-ref out index)
            (compiler-ir-clone-value (& (array-ref slots index)))))
        (Array out))]
    [(Sret slots index)
      (let
        [len : i64 (array-length slots)]
        [out : (__tl_dyn-array CompilerIrValue)
          (__tl_make-array CompilerIrValue len)]
        (for [slot (iterator.range 0 len)]
          (set!
            (array-ref out slot)
            (compiler-ir-clone-value (& (array-ref slots slot)))))
        (Sret out index))]))

(define (clone-compiler-ir-spmd-call-arg [arg : (& CompilerIrSpmdCallArg)]) : CompilerIrSpmdCallArg
  (match arg
    [(Arg class value ty)
      (Arg class (compiler-ir-clone-value value) (ast.clone-ast-type ty))]))

(define (clone-compiler-ir-spmd-call-arg-seq
  [seq : (& CompilerIrSpmdCallArgSeq)]) : CompilerIrSpmdCallArgSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSpmdCallArg)
      (__tl_make-array CompilerIrSpmdCallArg seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-spmd-call-arg (& (array-ref seq.slots index)))))
    (CompilerIrSpmdCallArgSeq slots seq.len)))

(define (clone-compiler-ir-spmd-call-result
  [result : (& CompilerIrSpmdCallResult)]) : CompilerIrSpmdCallResult
  (match result
    [(Unit) (Unit)]
    [(Value dst class ty) (Value dst class (ast.clone-ast-type ty))]))

(define (clone-compiler-ir-c-abi-return-slot
  [slot : (& CompilerIrCAbiReturnSlot)]) : CompilerIrCAbiReturnSlot
  (match slot
    [(Slot ty offset) (Slot (ast.clone-ast-type ty) offset)]))

(define (clone-compiler-ir-c-abi-return-slot-seq
  [seq : (& CompilerIrCAbiReturnSlotSeq)]) : CompilerIrCAbiReturnSlotSeq
  (let
    [slots : (__tl_dyn-array CompilerIrCAbiReturnSlot)
      (__tl_make-array CompilerIrCAbiReturnSlot seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-c-abi-return-slot (& (array-ref seq.slots index)))))
    (CompilerIrCAbiReturnSlotSeq slots seq.len)))

(define (clone-compiler-ir-phi-input [input : (& CompilerIrPhiInput)]) : CompilerIrPhiInput
  (CompilerIrPhiInput (compiler-ir-clone-value (& input.value)) input.label))

(define (clone-compiler-ir-phi-input-seq [seq : (& CompilerIrPhiInputSeq)]) : CompilerIrPhiInputSeq
  (let
    [slots : (__tl_dyn-array CompilerIrPhiInput)
      (__tl_make-array CompilerIrPhiInput seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-phi-input
          (& (array-ref seq.slots (+ seq.start index))))))
    (CompilerIrPhiInputSeq slots 0 seq.len)))

(define (clone-compiler-ir-switch-case-seq [seq : (& CompilerIrSwitchCaseSeq)]) : CompilerIrSwitchCaseSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSwitchCase)
      (__tl_make-array CompilerIrSwitchCase seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (match (array-ref seq.slots index)
          [(Case tag label) (Case tag label)])))
    (CompilerIrSwitchCaseSeq slots seq.len)))

(define (clone-compiler-ir-imported-spmd-call
  [call : (& CompilerIrImportedSpmdCall)]) : CompilerIrImportedSpmdCall
  (CompilerIrImportedSpmdCall
    (string.copy (& call.package-owner))
    (string.copy (& call.package-version))
    (string.copy (& call.canonical-helper))
    (string.copy (& call.signature))
    (string.copy (& call.abi))
    (string.copy (& call.backend))
    call.lanes
    (string.copy (& call.args))
    (string.copy (& call.result))
    call.index-param
    (string.copy (& call.link-symbol))))

(define (clone-compiler-ir-spmd-private-param
  [param : (& CompilerIrSpmdPrivateParam)]) : CompilerIrSpmdPrivateParam
  (match param
    [(Param ordinal role ty)
      (Param
        ordinal
        (match role
          [(ActiveMask) (ActiveMask)]
          [(Source source class source-ty)
            (Source source class (ast.clone-ast-type source-ty))]
          [(IndexBase) (IndexBase)])
        (ast.clone-ast-type ty))]))

(define (clone-compiler-ir-spmd-private-param-seq
  [seq : (& CompilerIrSpmdPrivateParamSeq)]) : CompilerIrSpmdPrivateParamSeq
  (let
    [slots : (__tl_dyn-array CompilerIrSpmdPrivateParam)
      (__tl_make-array CompilerIrSpmdPrivateParam seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-spmd-private-param (& (array-ref seq.slots index)))))
    (CompilerIrSpmdPrivateParamSeq slots seq.len)))

(define (clone-compiler-ir-spmd-private-abi
  [abi : (& CompilerIrSpmdPrivateAbi)]) : CompilerIrSpmdPrivateAbi
  (CompilerIrSpmdPrivateAbi
    (match abi.schema
      [(V1) (V1)])
    abi.callee
    (match abi.backend
      [(Scalar) (Scalar)]
      [(Sse2) (Sse2)]
      [(Avx2) (Avx2)]
      [(Avx512) (Avx512)])
    abi.lanes
    (clone-compiler-ir-spmd-private-param-seq (& abi.params))
    (match abi.index
      [(None) (None)]
      [(ReuseSource source) (ReuseSource source)]
      [(Appended ordinal) (Appended ordinal)])
    (match (& abi.result)
      [(Unit) (Unit)]
      [(Value class ty)
        (Value
          (compiler-ir-clone-spmd-value-class class)
          (ast.clone-ast-type ty))])))

(define (clone-compiler-ir-return-storage-convention
  [convention : (& CompilerIrReturnStorageConvention)]) : CompilerIrReturnStorageConvention
  (match convention
    [(InternalLeading) (InternalLeading)]
    [(SysV) (SysV)]
    [(Win64) (Win64)]))

(define (clone-compiler-ir-return-storage-abi
  [abi : (& CompilerIrReturnStorageAbi)]) : CompilerIrReturnStorageAbi
  (CompilerIrReturnStorageAbi
    (clone-compiler-ir-return-storage-convention (& abi.convention))
    abi.index
    abi.bytes
    abi.alignment
    (ast.clone-ast-type (& abi.output))
    (ast.clone-ast-type (& abi.physical-result))
    (ast.clone-ast-type-list (& abi.physical-params))
    (ast.clone-ast-type (& abi.source-signature))))

(define (clone-compiler-ir-return-storage
  [storage : (& CompilerIrReturnStorage)]) : CompilerIrReturnStorage
  (match storage
    [(CompilerIrReturnStorage.None) (CompilerIrReturnStorage.None)]
    [(CompilerIrReturnStorage.Some abi)
      (CompilerIrReturnStorage.Some
        (box (clone-compiler-ir-return-storage-abi abi)))]))

(define (clone-compiler-ir-function-abi [abi : (& CompilerIrFunctionAbi)]) : CompilerIrFunctionAbi
  (match abi
    [(Ordinary) (Ordinary)]
    [(ReturnStorage storage)
      (ReturnStorage (box (clone-compiler-ir-return-storage-abi storage)))]
    [(SpmdPrivate private-abi)
      (SpmdPrivate (box (clone-compiler-ir-spmd-private-abi private-abi)))]))

(define (clone-compiler-ir-spmd-call-origin
  [origin : (& CompilerIrSpmdCallOrigin)]) : CompilerIrSpmdCallOrigin
  (match origin
    [(Private private-abi)
      (Private (box (clone-compiler-ir-spmd-private-abi private-abi)))]
    [(Imported selected)
      (Imported (box (clone-compiler-ir-imported-spmd-call selected)))]))

(define (clone-compiler-ir-instr [instr : (& CompilerIrInstr)]) : CompilerIrInstr
  (match instr
    [(Mov dst value ty)
      (Mov dst (compiler-ir-clone-value value) (ast.clone-ast-type ty))]
    [(Alloc dst ty) (Alloc dst (ast.clone-ast-type ty))]
    [(AddrOf dst src words) (AddrOf dst src words)]
    [(Gep dst base offset ty)
      (Gep
        dst
        (compiler-ir-clone-value base)
        (compiler-ir-clone-value offset)
        (ast.clone-ast-type ty))]
    [(Load dst src ty)
      (Load dst (compiler-ir-clone-value src) (ast.clone-ast-type ty))]
    [(StoreOwned dst value ty)
      (StoreOwned
        (compiler-ir-clone-value dst)
        (compiler-ir-clone-value value)
        (ast.clone-ast-type ty))]
    [(StorePtr dst value ty)
      (StorePtr
        (compiler-ir-clone-value dst)
        (compiler-ir-clone-value value)
        (ast.clone-ast-type ty))]
    [(CopyBytes dst src size)
      (CopyBytes
        (compiler-ir-clone-value dst)
        (compiler-ir-clone-value src)
        size)]
    [(BoundsCheck index len ok-label)
      (BoundsCheck
        (compiler-ir-clone-value index)
        (compiler-ir-clone-value len)
        ok-label)]
    [(Cast dst value from-ty to-ty)
      (Cast
        dst
        (compiler-ir-clone-value value)
        (ast.clone-ast-type from-ty)
        (ast.clone-ast-type to-ty))]
    [(Bitcast dst value from-ty to-ty)
      (Bitcast
        dst
        (compiler-ir-clone-value value)
        (ast.clone-ast-type from-ty)
        (ast.clone-ast-type to-ty))]
    [(BinOp dst op lhs rhs ty)
      (BinOp
        dst
        (clone-compiler-ir-bin-op op)
        (compiler-ir-clone-value lhs)
        (compiler-ir-clone-value rhs)
        (ast.clone-ast-type ty))]
    [(UnOp dst op value ty)
      (UnOp dst op (compiler-ir-clone-value value) (ast.clone-ast-type ty))]
    [(LaneId dst lanes ty) (LaneId dst lanes (ast.clone-ast-type ty))]
    [(Splat dst value lanes ty)
      (Splat dst (compiler-ir-clone-value value) lanes (ast.clone-ast-type ty))]
    [(VectorBinOp payload)
      (ir-instr-vector-bin-op
        payload.dst
        (clone-compiler-ir-bin-op (& payload.op))
        (compiler-ir-clone-value (& payload.lhs))
        (compiler-ir-clone-value (& payload.rhs))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(VectorUnOp payload)
      (ir-instr-vector-un-op
        payload.dst
        (clone-compiler-ir-un-op (& payload.op))
        (compiler-ir-clone-value (& payload.src))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(VectorPrefix payload)
      (ir-instr-vector-prefix
        payload.dst
        (match payload.op
          [(Sum) (Sum)]
          [(Min) (Min)]
          [(Max) (Max)]
          [(All) (All)]
          [(Any) (Any)]
          [(SplatLast) (SplatLast)])
        (compiler-ir-clone-value (& payload.src))
        (compiler-ir-clone-value (& payload.carry))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(VectorReduce dst op value lanes ty)
      (VectorReduce
        dst
        op
        (compiler-ir-clone-value value)
        lanes
        (ast.clone-ast-type ty))]
    [(VectorCompare payload)
      (ir-instr-vector-compare
        payload.dst
        (clone-compiler-ir-bin-op (& payload.op))
        (compiler-ir-clone-value (& payload.lhs))
        (compiler-ir-clone-value (& payload.rhs))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(MaskBinOp dst op lhs rhs lanes)
      (MaskBinOp
        dst
        op
        (compiler-ir-clone-value lhs)
        (compiler-ir-clone-value rhs)
        lanes)]
    [(MaskNot dst value lanes)
      (MaskNot dst (compiler-ir-clone-value value) lanes)]
    [(MaskReduce dst op value lanes)
      (MaskReduce dst op (compiler-ir-clone-value value) lanes)]
    [(Select payload)
      (ir-instr-select
        payload.dst
        (compiler-ir-clone-value (& payload.mask))
        (compiler-ir-clone-value (& payload.on-true))
        (compiler-ir-clone-value (& payload.on-false))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(VectorLoad dst base index lanes ty)
      (VectorLoad
        dst
        (compiler-ir-clone-value base)
        (compiler-ir-clone-value index)
        lanes
        (ast.clone-ast-type ty))]
    [(VectorStore payload)
      (ir-instr-vector-store
        (compiler-ir-clone-value (& payload.base))
        (compiler-ir-clone-value (& payload.index))
        (compiler-ir-clone-value (& payload.value))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(PredicatedStore payload)
      (ir-instr-predicated-store
        (compiler-ir-clone-value (& payload.base))
        (compiler-ir-clone-value (& payload.index))
        (compiler-ir-clone-value (& payload.value))
        (compiler-ir-clone-value (& payload.mask))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(PredicatedLoad payload)
      (ir-instr-predicated-load
        payload.dst
        (compiler-ir-clone-value (& payload.base))
        (compiler-ir-clone-value (& payload.index))
        (compiler-ir-clone-value (& payload.mask))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(GatherLoad payload)
      (ir-instr-gather-load
        payload.dst
        (compiler-ir-clone-value (& payload.base))
        (compiler-ir-clone-value (& payload.index-base))
        (compiler-ir-clone-value (& payload.index))
        payload.lane-offset
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(VectorShuffle payload)
      (ir-instr-vector-shuffle
        payload.dst
        (compiler-ir-clone-value (& payload.source))
        (compiler-ir-clone-value (& payload.selector-low))
        (clone-compiler-ir-maybe-value (& payload.selector-high))
        (compiler-ir-clone-value (& payload.active-lanes))
        payload.lanes
        (ast.clone-ast-type (& payload.ty)))]
    [(TailMask dst index limit lanes)
      (TailMask
        dst
        (compiler-ir-clone-value index)
        (compiler-ir-clone-value limit)
        lanes)]
    [(EntryArgc dst) (EntryArgc dst)]
    [(EntryArgv dst) (EntryArgv dst)]
    [(EntryEnvp dst) (EntryEnvp dst)]
    [(CpuId dst leaf subleaf reg)
      (CpuId
        dst
        (compiler-ir-clone-value leaf)
        (compiler-ir-clone-value subleaf)
        reg)]
    [(Xgetbv dst index) (Xgetbv dst (compiler-ir-clone-value index))]
    [(Syscall dst args) (Syscall dst (clone-compiler-ir-call-args args))]
    [(Call dst name args ty)
      (Call dst name (clone-compiler-ir-call-args args) (ast.clone-ast-type ty))]
    [(CallIndirect payload)
      (ir-instr-call-indirect
        payload.dst
        (compiler-ir-clone-value (& payload.callee))
        (clone-compiler-ir-call-args (& payload.args))
        (ast.clone-ast-type (& payload.ty)))]
    [(CallIndirectC payload)
      (ir-instr-call-indirect-c
        payload.dst
        (compiler-ir-clone-value (& payload.callee))
        (clone-compiler-ir-call-args (& payload.args))
        (ast.clone-ast-type (& payload.ty)))]
    [(CallCAbiStoreResult payload)
      (ir-instr-call-cabi-store-result
        (compiler-ir-clone-value (& payload.base))
        payload.name
        (clone-compiler-ir-call-args (& payload.args))
        (clone-compiler-ir-c-abi-return-slot-seq (& payload.slots)))]
    [(CallIndirectCAbiStoreResult payload)
      (ir-instr-call-indirect-cabi-store-result
        (compiler-ir-clone-value (& payload.base))
        (compiler-ir-clone-value (& payload.callee))
        (clone-compiler-ir-call-args (& payload.args))
        (clone-compiler-ir-c-abi-return-slot-seq (& payload.slots)))]
    [(SpmdCall payload)
      (ir-instr-spmd-call-with-origin
        payload.callee
        (match payload.backend
          [(Scalar) (Scalar)]
          [(Sse2) (Sse2)]
          [(Avx2) (Avx2)]
          [(Avx512) (Avx512)])
        payload.lanes
        (compiler-ir-clone-value (& payload.active-mask))
        (clone-compiler-ir-spmd-call-arg-seq (& payload.args))
        (clone-compiler-ir-spmd-call-result (& payload.result))
        (clone-compiler-ir-spmd-call-origin (& payload.origin)))]
    [(TailCall name args ty)
      (TailCall name (clone-compiler-ir-call-args args) (ast.clone-ast-type ty))]
    [(Store name value ty)
      (Store name (compiler-ir-clone-value value) (ast.clone-ast-type ty))]
    [(Jump label) (Jump label)]
    [(Branch cond true-label false-label)
      (Branch (compiler-ir-clone-value cond) true-label false-label)]
    [(TotalEnumBranch cond true-label false-label)
      (TotalEnumBranch (compiler-ir-clone-value cond) true-label false-label)]
    [(Return value) (Return (clone-compiler-ir-maybe-value value))]
    [(Phi dst inputs ty)
      (Phi dst (clone-compiler-ir-phi-input-seq inputs) (ast.clone-ast-type ty))]
    [(Pack dst values ty)
      (Pack dst (clone-compiler-ir-value-seq values) (ast.clone-ast-type ty))]
    [(Word dst value index ty)
      (Word dst (compiler-ir-clone-value value) index (ast.clone-ast-type ty))]
    [(TailCallIndirect callee args ty)
      (TailCallIndirect
        (compiler-ir-clone-value callee)
        (clone-compiler-ir-call-args args)
        (ast.clone-ast-type ty))]
    [(Switch value default-label cases min-tag)
      (Switch
        (compiler-ir-clone-value value)
        default-label
        (clone-compiler-ir-switch-case-seq cases)
        min-tag)]
    [(TotalEnumSwitch value default-label cases min-tag trap-label)
      (TotalEnumSwitch
        (compiler-ir-clone-value value)
        default-label
        (clone-compiler-ir-switch-case-seq cases)
        min-tag
        trap-label)]))

(define (clone-compiler-ir-instr-seq [seq : (& CompilerIrInstrSeq)]) : CompilerIrInstrSeq
  (let
    [slots : (__tl_dyn-array CompilerIrInstr)
      (__tl_make-array CompilerIrInstr seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-instr (& (array-ref seq.slots index)))))
    (CompilerIrInstrSeq slots seq.len)))

(define (clone-compiler-ir-block [block : (& CompilerIrBlock)]) : CompilerIrBlock
  (match block
    [(Block label instrs) (Block label (clone-compiler-ir-instr-seq instrs))]))

(define (clone-compiler-ir-block-seq [seq : (& CompilerIrBlockSeq)]) : CompilerIrBlockSeq
  (let
    [slots : (__tl_dyn-array CompilerIrBlock)
      (__tl_make-array CompilerIrBlock seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-block (& (array-ref seq.slots index)))))
    (CompilerIrBlockSeq slots seq.len)))

(define (clone-compiler-ir-block-list [blocks : (& CompilerIrBlockList)]) : CompilerIrBlockList
  (match blocks
    [(Array seq) (Array (clone-compiler-ir-block-seq seq))]))

(define (clone-compiler-ir-param [param : (& CompilerIrParam)]) : CompilerIrParam
  (match param
    [(Param name ty id) (Param (string.copy name) (ast.clone-ast-type ty) id)]))

(define (clone-compiler-ir-param-seq [seq : (& CompilerIrParamSeq)]) : CompilerIrParamSeq
  (let
    [slots : (__tl_dyn-array CompilerIrParam)
      (__tl_make-array CompilerIrParam seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-param (& (array-ref seq.slots index)))))
    (CompilerIrParamSeq slots seq.len)))

(define (clone-compiler-ir-function [func : (& CompilerIrFunction)]) : CompilerIrFunction
  (match func
    [(Function name params ret vars blocks function-abi cold?)
      (Function
        name
        (clone-compiler-ir-param-seq params)
        (ast.clone-ast-type ret)
        vars
        (clone-compiler-ir-block-list blocks)
        (clone-compiler-ir-function-abi function-abi)
        cold?)]))

(define (clone-compiler-ir-function-seq [seq : (& CompilerIrFunctionSeq)]) : CompilerIrFunctionSeq
  (let
    [slots : (__tl_dyn-array CompilerIrFunction)
      (__tl_make-array CompilerIrFunction seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-function (& (array-ref seq.slots index)))))
    (CompilerIrFunctionSeq slots seq.len)))

(define (clone-compiler-ir-global [global : (& CompilerIrGlobal)]) : CompilerIrGlobal
  (match global
    [(Global name ty value storage)
      (Global
        name
        (ast.clone-ast-type ty)
        (compiler-ir-clone-value value)
        (compiler-ir-global-storage-clone storage))]))

(define (clone-compiler-ir-global-seq [seq : (& CompilerIrGlobalSeq)]) : CompilerIrGlobalSeq
  (let
    [slots : (__tl_dyn-array CompilerIrGlobal)
      (__tl_make-array CompilerIrGlobal seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-global (& (array-ref seq.slots index)))))
    (CompilerIrGlobalSeq slots seq.len)))

(define (clone-compiler-ir-extern [extern : (& CompilerIrExtern)]) : CompilerIrExtern
  (match extern
    [(Extern
        name-id
        source-name-id
        name
        ty
        abi
        symbol-id
        links
        provided
        storage
        body-available
        cell
        cold?)
      (Extern
        name-id
        source-name-id
        (string.copy name)
        (ast.clone-ast-type ty)
        (clone-ast-extern-abi abi)
        symbol-id
        (clone-ast-extern-link-input-list links)
        provided
        (clone-compiler-ir-return-storage storage)
        body-available
        (compiler-ir-global-storage-clone cell)
        cold?)]))

(define (clone-compiler-ir-extern-seq [seq : (& CompilerIrExternSeq)]) : CompilerIrExternSeq
  (let
    [slots : (__tl_dyn-array CompilerIrExtern)
      (__tl_make-array CompilerIrExtern seq.len)]
    (for [index (iterator.range 0 seq.len)]
      (set!
        (array-ref slots index)
        (clone-compiler-ir-extern (& (array-ref seq.slots index)))))
    (CompilerIrExternSeq slots seq.len)))

(define (clone-compiler-ir-return-storage-declaration
  [decl : (& CompilerIrReturnStorageDeclaration)]) : CompilerIrReturnStorageDeclaration
  (CompilerIrReturnStorageDeclaration
    decl.name
    (ast.clone-ast-type (& decl.signature))
    decl.c-abi?
    (clone-compiler-ir-return-storage (& decl.storage))))

(define (clone-compiler-ir-return-storage-index
  [index : (& CompilerIrReturnStorageIndex)]) : CompilerIrReturnStorageIndex
  (let
    [declarations : (__tl_dyn-array CompilerIrReturnStorageDeclaration)
      (__tl_make-array CompilerIrReturnStorageDeclaration index.len)]
    (for [i (iterator.range 0 index.len)]
      (set!
        (array-ref declarations i)
        (clone-compiler-ir-return-storage-declaration
          (& (array-ref index.declarations i)))))
    (CompilerIrReturnStorageIndex
      (ir_i64_i64_map.clone-map (& index.names))
      declarations
      index.len
      index.type-count
      (string.copy (& index.problem)))))

(define (clone-compiler-ir-return-storage-authority
  [authority : (& CompilerIrReturnStorageAuthority)]) : CompilerIrReturnStorageAuthority
  (match authority
    [(CompilerIrReturnStorageAuthority.None)
      (CompilerIrReturnStorageAuthority.None)]
    [(CompilerIrReturnStorageAuthority.Invalid problem)
      (CompilerIrReturnStorageAuthority.Invalid (string.copy problem))]
    [(CompilerIrReturnStorageAuthority.Captured data)
      (CompilerIrReturnStorageAuthority.Captured
        (box
          (CompilerIrReturnStorageAuthorityData
            (ast.AstTypePoolStamp
              data.stamp.cursor-cell
              data.stamp.revision
              data.stamp.segment-bases
              data.stamp.count)
            data.intern-table
            data.intern-generation
            data.target
            (clone-compiler-ir-return-storage-index (& data.catalog)))))]))

(define (clone-compiler-ir-program [program : (& CompilerIrProgram)]) : CompilerIrProgram
  (match program
    [(Program globals functions externs authority)
      (Program
        (clone-compiler-ir-global-seq globals)
        (clone-compiler-ir-function-seq functions)
        (clone-compiler-ir-extern-seq externs)
        (clone-compiler-ir-return-storage-authority authority))]))

;; Relocate only the program shell whose lists are allocated by the enclosing
;; lowerer arena. Function payloads already live in lower-ir-arena and remain
;; valid until the optimizer's normal post-clone release.
(define (compiler-ir-clone-function-seq-shell [seq : CompilerIrFunctionSeq]) : CompilerIrFunctionSeq
  (let
    [count : i64 seq.len]
    [source : (__tl_dyn-array CompilerIrFunction) seq.slots]
    [dest : (__tl_dyn-array CompilerIrFunction)
      (__tl_make-array CompilerIrFunction count)]
    (for [i (iterator.range 0 count)]
      (set!
        (array-ref dest i)
        (owned_view.compiler-owned-element-view source i)))
    (CompilerIrFunctionSeq dest count)))

(define (compiler-ir-clone-program-shell
  [pools : ast.AstNodePoolContext]
  [program : (& CompilerIrProgram)]) : CompilerIrProgram
  (match (owned_view.compiler-owned-reference-shared-view program)
    [(Program globals functions externs authority)
      (Program
        (compiler-ir-clone-global-seq pools (& globals))
        (compiler-ir-clone-function-seq-shell functions)
        (compiler-ir-clone-extern-seq pools (& externs))
        (compiler-ir-clone-return-storage-authority pools authority))]))

(define (compiler-ir-type-list-render-at
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [types : (& types ast.AstTypeList)]
  [index : i64]) : String
  (if (>= index (ast.ast-type-list-len types))
    ""
    (str_cat.str-cat
      (compiler-ir-type-render
        structural-session
        type-segment-bases
        (&
          (ast.ast-type-segment-bases-get
            type-segment-bases
            (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))))
      (if (>= (+ index 1) (ast.ast-type-list-len types))
        ""
        (str_cat.str-cat
          " "
          (compiler-ir-type-list-render-at
            structural-session
            type-segment-bases
            types
            (+ index 1)))))))

(define (compiler-ir-type-list-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [types : (& ast.AstTypeList)]) : String
  (compiler-ir-type-list-render-at
    structural-session
    type-segment-bases
    types
    0))

(define (compiler-ir-lifetime-list-render-at
  [structural-session : cis.InternStructuralSessionHandle]
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [index : i64]) : String
  (if (>= index (ast.ast-lifetime-list-len lifetimes))
    ""
    (str_cat.str-cat
      (compiler-ir-syntax-name-render
        structural-session
        (ast.ast-lifetime-list-get lifetimes index (ast.ast-lifetime-fallback)))
      (if (>= (+ index 1) (ast.ast-lifetime-list-len lifetimes))
        ""
        (str_cat.str-cat
          " "
          (compiler-ir-lifetime-list-render-at
            structural-session
            lifetimes
            (+ index 1)))))))

(define (compiler-ir-lifetime-list-render
  [structural-session : cis.InternStructuralSessionHandle]
  [lifetimes : (& ast.AstLifetimeList)]) : String
  (compiler-ir-lifetime-list-render-at structural-session lifetimes 0))

(define (compiler-ir-nominal-lifetime-render
  [structural-session : cis.InternStructuralSessionHandle]
  [name : String]
  [lifetimes : (& ast.AstLifetimeList)]) : String
  (str_cat.str-cat
    "("
    name
    " "
    (compiler-ir-lifetime-list-render structural-session lifetimes)
    ")"))

(define (compiler-ir-syntax-name-render
  [structural-session : cis.InternStructuralSessionHandle]
  [name-id : i64]) : String
  ;; Type variables and lifetimes share the source/syntax identity boundary.
  ;; Decoding a structural id is not enough: the resulting source slot still
  ;; belongs to that session, even while a different owner is installed. A
  ;; session that holds no spelling for the slot defers to the installed
  ;; pool's own renderable ids.
  (let
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        structural-session
        name-id
        -1)]
    [session-text : String
      (if (and
        (!= structural-session.address 0)
        (cis.intern-structural-session-source-name-component-valid?
          structural-session
          source-id))
        (ci.intern-source-name-session-handle-str
          (cis.intern-structural-session-handle-source-names structural-session)
          source-id)
        "")]
    (cond
      [(> (string.string-length (& session-text)) 0) session-text]
      [(ci.intern-renderable-id? source-id) (ci.intern-str source-id)]
      [(ci.intern-renderable-id? name-id) (ci.intern-str name-id)]
      [else (str_cat.str-cat "<id:" (string.int->string name-id) ">")])))

(define (compiler-ir-type-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [ty : (& ast.AstType)])
  (:cold) : String
  (match ty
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
    [(Unit) "unit"]
    [(Never) "never"]
    [(Expr) "Expr"]
    [(ExprList) "ExprList"]
    [(Func args ret)
      (str_cat.str-cat
        "(-> "
        (compiler-ir-type-list-render
          structural-session
          type-segment-bases
          (& (deref args)))
        " "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases ret)))
        ")")]
    [(CFunc signature mode)
      (str_cat.str-cat
        "(CFunc "
        (ast.ast-c-function-mode-name mode)
        " "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases signature)))
        ")")]
    [(Tuple elems)
      (str_cat.str-cat
        "(Tuple "
        (compiler-ir-type-list-render
          structural-session
          type-segment-bases
          (& (deref elems)))
        ")")]
    [(Array elem count)
      (str_cat.str-cat
        "(Array "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        " "
        (string.int->string count)
        ")")]
    [(DynArray elem)
      (str_cat.str-cat
        "(__tl_dyn-array "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(Slice elem)
      (str_cat.str-cat
        "(Slice "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(Box elem)
      (str_cat.str-cat
        "(Box "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(Region region inner)
      (str_cat.str-cat
        "(Region "
        (compiler-ir-syntax-name-render structural-session region)
        " "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(Invalidate lifetime inner)
      (str_cat.str-cat
        "(Invalidate "
        (compiler-ir-syntax-name-render structural-session lifetime)
        " "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(Ref region inner)
      (str_cat.str-cat
        "(& "
        (compiler-ir-syntax-name-render structural-session region)
        " "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(MutRef region inner)
      (str_cat.str-cat
        "(&mut "
        (compiler-ir-syntax-name-render structural-session region)
        " "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(or (Enum name) (Struct name)) (ast.ast-nominal-name-id-display name)]
    [(or (EnumArgs name lifetimes) (StructArgs name lifetimes))
      (compiler-ir-nominal-lifetime-render
        structural-session
        (ast.ast-nominal-name-id-display name)
        (& (deref lifetimes)))]
    [(Var name) (compiler-ir-syntax-name-render structural-session name)]
    [(VarArgs name lifetimes)
      (compiler-ir-nominal-lifetime-render
        structural-session
        (compiler-ir-syntax-name-render structural-session name)
        (& (deref lifetimes)))]
    [(Ptr elem)
      (str_cat.str-cat
        "(Ptr "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(MutPtr elem)
      (str_cat.str-cat
        "(MutPtr "
        (compiler-ir-type-render
          structural-session
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]))

(define (compiler-ir-u64-payload-render [value : u64]) : String
  (string.int->string (cast value : i64)))

(define (compiler-ir-value-render [value : (& CompilerIrValue)])
  (:cold) : String
  (match value
    [(Var id) (str_cat.str-cat "%" (string.int->string id))]
    [(Global name) (str_cat.str-cat "@" (compiler-ir-symbol-text name))]
    [(GlobalAddr name) (str_cat.str-cat "&@" (compiler-ir-symbol-text name))]
    [(Function name) (str_cat.str-cat "fn@" (compiler-ir-symbol-text name))]
    [(I64 value) (string.int->string value)]
    [(F64 value)
      (str_cat.str-cat "float-bits:" (compiler-ir-u64-payload-render value))]
    [(Bool value)
      (if value
        "true"
        "false")]
    [(Char value) (string.int->string (cast value : i64))]
    [(String value) (string.copy value)]
    [(StrDesc value) (str_cat.str-cat "&\"" (string.copy value) "\"")]
    [(Bytes value)
      (str_cat.str-cat
        "<bytes:"
        (string.int->string (string.string-length value))
        ">")]
    [(RuntimeGlobal init)
      (str_cat.str-cat "runtime-init@" (compiler-ir-symbol-text init))]
    [(Unit) "unit"]
    [(StaticArray _) "<static-array>"]))

(define (compiler-ir-value-seq-render-from
  [values : (& CompilerIrValueSeq)]
  [index : i64]) : String
  (if (>= index values.len)
    ""
    (str_cat.str-cat
      (if (= index 0)
        ""
        ", ")
      (compiler-ir-value-render (compiler-ir-value-seq-borrow values index))
      (compiler-ir-value-seq-render-from values (+ index 1)))))

(define (compiler-ir-value-seq-render [values : (& CompilerIrValueSeq)]) : String
  (compiler-ir-value-seq-render-from values 0))

(define (compiler-ir-switch-case-render [case : (& CompilerIrSwitchCase)]) : String
  (match case
    [(Case tag label)
      (str_cat.str-cat
        (string.int->string tag)
        ":"
        (compiler-ir-label-text label))]))

(define (compiler-ir-switch-case-seq-render-from
  [cases : (& cases CompilerIrSwitchCaseSeq)]
  [index : i64])
  (:cold) : String
  (if (>= index cases.len)
    ""
    (str_cat.str-cat
      (if (= index 0)
        ""
        ", ")
      (compiler-ir-switch-case-render
        (compiler-ir-switch-case-seq-borrow cases index))
      (compiler-ir-switch-case-seq-render-from cases (+ index 1)))))

(define (compiler-ir-switch-case-seq-render
  [cases : (& cases CompilerIrSwitchCaseSeq)]) : String
  (compiler-ir-switch-case-seq-render-from cases 0))

(define (compiler-ir-call-args-array [values : (& CompilerIrValueSeq)]) : CompilerIrCallArgs
  (let
    [count : i64 values.len]
    [out : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue count)]
    (compiler-ir-value-builder-copy-range! (&mut out) (& values.slots) count)
    (Array out)))

(define (compiler-ir-call-args-from-seq [values : (& CompilerIrValueSeq)]) : CompilerIrCallArgs
  (cond
    [(= values.len 0) (Nil)]
    [(= values.len 1) (One (compiler-ir-value-seq-ref values 0))]
    [(= values.len 2)
      (compiler-ir-call-args-two
        (compiler-ir-value-seq-ref values 0)
        (compiler-ir-value-seq-ref values 1))]
    [else (compiler-ir-call-args-array values)]))

(define (compiler-ir-call-args-sret-from-seq
  [values : (& CompilerIrValueSeq)]
  [index : i64]) : CompilerIrCallArgs
  (let
    [count : i64 values.len]
    [out : (__tl_dyn-array CompilerIrValue)
      (__tl_make-array CompilerIrValue count)]
    (compiler-ir-value-builder-copy-range! (&mut out) (& values.slots) count)
    (Sret out index)))

(define (compiler-ir-call-args-array-render
  [values : (& (__tl_dyn-array CompilerIrValue))]
  [index : i64]) : String
  (if (>= index (array-length values))
    ""
    (str_cat.str-cat
      (compiler-ir-value-render (& (array-ref values index)))
      (if (= (+ index 1) (array-length values))
        ""
        (str_cat.str-cat
          ", "
          (compiler-ir-call-args-array-render values (+ index 1)))))))

(define (compiler-ir-call-args-render [args : (& CompilerIrCallArgs)])
  (:cold) : String
  (match args
    [(Nil) ""]
    [(One a) (compiler-ir-value-render a)]
    [(Two pair)
      (str_cat.str-cat
        (compiler-ir-value-render (& pair.first))
        ", "
        (compiler-ir-value-render (& pair.second)))]
    [(Array values) (compiler-ir-call-args-array-render values 0)]
    [(Sret values index)
      (str_cat.str-cat
        "[sret arg "
        (string.int->string index)
        "] "
        (compiler-ir-call-args-array-render values 0))]))

(define (compiler-ir-call-args-count [args : (& CompilerIrCallArgs)]) : i64
  (match args
    [(Nil) 0]
    [(One _) 1]
    [(Two _) 2]
    [(or (Array values) (Sret values _)) (array-length values)]))

(define (compiler-ir-spmd-backend-render [backend : CompilerIrSpmdBackend]) : String
  (match backend
    [(Scalar) "scalar"]
    [(Sse2) "sse2"]
    [(Avx2) "avx2"]
    [(Avx512) "avx512"]))

(define (compiler-ir-spmd-value-class-render [class : CompilerIrSpmdValueClass]) : String
  (match class
    [(Uniform) "uniform"]
    [(Varying) "varying"]
    [(Mask) "mask"]))

(define (compiler-ir-spmd-call-arg-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [arg : (& CompilerIrSpmdCallArg)]) : String
  (match (owned_view.compiler-owned-reference-shared-view arg)
    [(Arg class value ty)
      (str_cat.str-cat
        (compiler-ir-spmd-value-class-render class)
        " "
        (compiler-ir-value-render value)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]))

(define (compiler-ir-spmd-call-arg-seq-render-from
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [seq : CompilerIrSpmdCallArgSeq]
  [index : i64]) : String
  (let
    [count : i64 seq.len]
    [slots : (__tl_dyn-array CompilerIrSpmdCallArg)
      (compiler-ir-global-shared-view seq.slots)]
    (if (>= index count)
      ""
      (str_cat.str-cat
        (compiler-ir-spmd-call-arg-render
          structural-session
          type-segment-bases
          (& (array-ref slots index)))
        (if (= (+ index 1) count)
          ""
          (str_cat.str-cat
            ", "
            (compiler-ir-spmd-call-arg-seq-render-from
              structural-session
              type-segment-bases
              seq
              (+ index 1))))))))

(define (compiler-ir-spmd-call-args-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [args : (& CompilerIrSpmdCallArgSeq)]) : String
  (compiler-ir-spmd-call-arg-seq-render-from
    structural-session
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view args)
    0))

(define (compiler-ir-spmd-call-arg-seq-count
  [args : (& CompilerIrSpmdCallArgSeq)]) : i64
  args.len)

(define (compiler-ir-spmd-result-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [result : (& CompilerIrSpmdCallResult)]) : String
  (match result
    [(Unit) "unit"]
    [(Value _ class ty)
      (str_cat.str-cat
        (compiler-ir-spmd-value-class-render class)
        " "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]))

(define (compiler-ir-tail-call-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [name : i64]
  [args : (& CompilerIrCallArgs)]
  [ty : (& ast.AstType)]) : String
  (str_cat.str-cat
    "  tailcall "
    (compiler-ir-symbol-text name)
    "("
    (compiler-ir-call-args-render args)
    ") : "
    (compiler-ir-type-render structural-session type-segment-bases ty)))

;; Origin suffix of a rendered `spmd_call`: the full private descriptor, or the
;; selected imported helper and the symbol it links to.
(define (compiler-ir-spmd-call-origin-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [origin : (& CompilerIrSpmdCallOrigin)]) : String
  (match (owned_view.compiler-owned-reference-shared-view origin)
    [(Private private-box)
      (str_cat.str-cat
        " private "
        (compiler-ir-spmd-private-abi-render
          structural-session
          type-segment-bases
          (deref private-box)))]
    [(Imported selected-box)
      (let
        [selected : CompilerIrImportedSpmdCall (deref selected-box)]
        (str_cat.str-cat
          " imported "
          selected.package-owner
          "/"
          selected.canonical-helper
          " "
          selected.abi
          " "
          selected.link-symbol))]))

(define (compiler-ir-spmd-call-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [callee : i64]
  [backend : CompilerIrSpmdBackend]
  [lanes : i64]
  [active-mask : (& CompilerIrValue)]
  [args : (& CompilerIrSpmdCallArgSeq)]
  [result : (& CompilerIrSpmdCallResult)]
  [origin : (& CompilerIrSpmdCallOrigin)]) : String
  (str_cat.str-cat
    "  spmd_call "
    (compiler-ir-symbol-text callee)
    " backend "
    (compiler-ir-spmd-backend-render backend)
    " lanes "
    (string.int->string lanes)
    " mask "
    (compiler-ir-value-render active-mask)
    "("
    (compiler-ir-spmd-call-args-render
      structural-session
      type-segment-bases
      args)
    ") : "
    (compiler-ir-spmd-result-render
      structural-session
      type-segment-bases
      result)
    (compiler-ir-spmd-call-origin-render
      structural-session
      type-segment-bases
      origin)))

(define (compiler-ir-tail-call-indirect-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [callee : (& CompilerIrValue)]
  [args : (& CompilerIrCallArgs)]
  [ty : (& ast.AstType)]) : String
  (str_cat.str-cat
    "  tailcall* "
    (compiler-ir-value-render callee)
    "("
    (compiler-ir-call-args-render args)
    ") : "
    (compiler-ir-type-render structural-session type-segment-bases ty)))

(define (compiler-ir-bin-op-render [op : (& CompilerIrBinOp)]) : String
  (match op
    [(BitAnd) "bit_and"]
    [(BitOr) "bit_or"]
    [(BitXor) "bit_xor"]
    [_ (compiler-ir-binop-name op)]))

(define (compiler-ir-un-op-tag [op : (& CompilerIrUnOp)]) : i64
  (match op
    [(Neg) 0]
    [(Not) 1]
    [(BitNot) 2]
    [(Sqrt) 3]
    [(BitLength) 4]))

(define (compiler-ir-un-op-eq?
  [a : (& CompilerIrUnOp)]
  [b : (& CompilerIrUnOp)]) : bool
  (= (compiler-ir-un-op-tag a) (compiler-ir-un-op-tag b)))

(define (compiler-ir-un-op-render [op : CompilerIrUnOp]) : String
  (match op
    [(Neg) "neg"]
    [(Not) "not"]
    [(BitNot) "bit_not"]
    [(Sqrt) "sqrt"]
    [(BitLength) "bit_length"]))

(define (compiler-ir-mask-bin-op-render [op : CompilerIrMaskBinOp]) : String
  (match op
    [(And) "and"]
    [(Or) "or"]))

(define (compiler-ir-vector-reduce-op-render [op : CompilerIrVectorReduceOp]) : String
  (match op
    [(Sum) "sum"]
    [(Min) "min"]
    [(Max) "max"]
    [(LastLane) "last_lane"]))

(define (compiler-ir-vector-prefix-op-render [op : CompilerIrVectorPrefixOp]) : String
  (match op
    [(Sum) "sum"]
    [(Min) "min"]
    [(Max) "max"]
    [(All) "all"]
    [(Any) "any"]
    [(SplatLast) "splat_last"]))

(define (compiler-ir-mask-reduce-op-render [op : CompilerIrMaskReduceOp]) : String
  (match op
    [(All) "all"]
    [(Any) "any"]))

(define (compiler-ir-dst-render [dst : i64]) : String
  (str_cat.str-cat "  %" (string.int->string dst) " = "))

(define (compiler-ir-typed-value-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [value : (& CompilerIrValue)]
  [ty : (& ast.AstType)]) : String
  (str_cat.str-cat
    (compiler-ir-value-render value)
    " : "
    (compiler-ir-type-render structural-session type-segment-bases ty)))

(define (compiler-ir-maybe-value-render [value : (& CompilerIrMaybeValue)]) : String
  (match (owned_view.compiler-owned-reference-shared-view value)
    [(No) ""]
    [(Some inner) (compiler-ir-value-render inner)]))

(define (compiler-ir-phi-input-seq-render-from
  [inputs : (& CompilerIrPhiInputSeq)]
  [index : i64])
  (:cold) : String
  (if (>= index inputs.len)
    ""
    (let
      [input (compiler-ir-phi-input-seq-ref inputs index)]
      (str_cat.str-cat
        (if (= index 0)
          ""
          ", ")
        "["
        (compiler-ir-value-render input.value)
        ", "
        (compiler-ir-label-text input.label)
        "]"
        (compiler-ir-phi-input-seq-render-from inputs (+ index 1))))))

(define (compiler-ir-phi-input-seq-render [inputs : (& CompilerIrPhiInputSeq)]) : String
  (compiler-ir-phi-input-seq-render-from inputs 0))

(define (compiler-ir-c-abi-return-slot-seq-render-from
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [slots : (& (__tl_dyn-array CompilerIrCAbiReturnSlot))]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (match (& (array-ref slots index))
      [(Slot ty offset)
        (str_cat.str-cat
          (compiler-ir-type-render structural-session type-segment-bases (& ty))
          "@"
          (string.int->string offset)
          (if (= (+ index 1) count)
            ""
            (str_cat.str-cat
              ", "
              (compiler-ir-c-abi-return-slot-seq-render-from
                structural-session
                type-segment-bases
                slots
                (+ index 1)
                count))))])))

(define (compiler-ir-c-abi-return-slot-seq-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [slots : (& CompilerIrCAbiReturnSlotSeq)]) : String
  (compiler-ir-c-abi-return-slot-seq-render-from
    structural-session
    type-segment-bases
    (& slots.slots)
    0
    slots.len))

(define (compiler-ir-instr-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [instr : (& CompilerIrInstr)])
  (:cold) : String
  (match (owned_view.compiler-owned-reference-shared-view instr)
    [(Mov dst value ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "mov "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& value)
          (& ty)))]
    [(Alloc dst ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "alloc "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(AddrOf dst src _storage-words)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "addr_of %"
        (string.int->string src)
        (if (= _storage-words 0)
          ""
          (str_cat.str-cat " storage " (string.int->string _storage-words))))]
    [(Gep dst base offset ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "gep "
        (compiler-ir-value-render base)
        ", "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& offset)
          (& ty)))]
    [(Load dst source ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "load "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& source)
          (& ty)))]
    [(StoreOwned ptr value ty)
      (str_cat.str-cat
        "  store_owned "
        (compiler-ir-value-render value)
        " -> "
        (compiler-ir-value-render ptr)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(StorePtr ptr value ty)
      (str_cat.str-cat
        "  store_ptr "
        (compiler-ir-value-render ptr)
        ", "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& value)
          (& ty)))]
    [(CopyBytes dst src count)
      (str_cat.str-cat
        "  copy_bytes "
        (compiler-ir-value-render dst)
        ", "
        (compiler-ir-value-render src)
        ", "
        (string.int->string count))]
    [(BoundsCheck index length message)
      (str_cat.str-cat
        "  bounds_check "
        (compiler-ir-value-render index)
        ", "
        (compiler-ir-value-render length)
        " message \""
        (compiler-ir-label-text message)
        "\"")]
    [(Cast dst value from to)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "cast "
        (compiler-ir-value-render value)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& from))
        " to "
        (compiler-ir-type-render structural-session type-segment-bases (& to)))]
    [(Bitcast dst value from to)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "bitcast "
        (compiler-ir-value-render value)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& from))
        " to "
        (compiler-ir-type-render structural-session type-segment-bases (& to)))]
    [(BinOp dst op lhs rhs ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        (compiler-ir-bin-op-render (& op))
        " "
        (compiler-ir-value-render lhs)
        ", "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& rhs)
          (& ty)))]
    [(UnOp dst op value ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        (compiler-ir-un-op-render op)
        " "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& value)
          (& ty)))]
    [(LaneId dst lanes ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "lane_id "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(Splat dst value lanes ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "splat "
        (compiler-ir-value-render value)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorBinOp (box (fields dst op lhs rhs lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_"
        (compiler-ir-bin-op-render (& op))
        " "
        (compiler-ir-value-render lhs)
        ", "
        (compiler-ir-value-render rhs)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorUnOp (box (fields dst op src lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_"
        (compiler-ir-un-op-render op)
        " "
        (compiler-ir-value-render src)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorPrefix (box (fields dst op src carry lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_prefix_"
        (compiler-ir-vector-prefix-op-render op)
        " "
        (compiler-ir-value-render src)
        ", carry "
        (compiler-ir-value-render carry)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorReduce dst op value lanes ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_reduce_"
        (compiler-ir-vector-reduce-op-render op)
        " "
        (compiler-ir-value-render value)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorCompare (box (fields dst op lhs rhs lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_compare_"
        (compiler-ir-bin-op-render (& op))
        " "
        (compiler-ir-value-render lhs)
        ", "
        (compiler-ir-value-render rhs)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(MaskBinOp dst op lhs rhs lanes)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "mask_"
        (compiler-ir-mask-bin-op-render op)
        " "
        (compiler-ir-value-render lhs)
        ", "
        (compiler-ir-value-render rhs)
        " lanes "
        (string.int->string lanes))]
    [(MaskNot dst value lanes)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "mask_not "
        (compiler-ir-value-render value)
        " lanes "
        (string.int->string lanes))]
    [(MaskReduce dst op value lanes)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "mask_reduce_"
        (compiler-ir-mask-reduce-op-render op)
        " "
        (compiler-ir-value-render value)
        " lanes "
        (string.int->string lanes))]
    [(Select (box (fields dst mask on-true on-false lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "select "
        (compiler-ir-value-render mask)
        ", "
        (compiler-ir-value-render on-true)
        ", "
        (compiler-ir-value-render on-false)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorLoad dst base index lanes ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_load "
        (compiler-ir-value-render base)
        ", "
        (compiler-ir-value-render index)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorStore (box (fields base index value lanes ty)))
      (str_cat.str-cat
        "  vector_store "
        (compiler-ir-value-render base)
        ", "
        (compiler-ir-value-render index)
        ", "
        (compiler-ir-value-render value)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(PredicatedStore (box (fields base index value mask lanes ty)))
      (str_cat.str-cat
        "  predicated_store "
        (compiler-ir-value-render base)
        ", "
        (compiler-ir-value-render index)
        ", "
        (compiler-ir-value-render value)
        " mask "
        (compiler-ir-value-render mask)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(PredicatedLoad (box (fields dst base index mask lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "predicated_load "
        (compiler-ir-value-render base)
        ", "
        (compiler-ir-value-render index)
        " mask "
        (compiler-ir-value-render mask)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(GatherLoad (box (fields dst base index-base index lane-offset lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "gather_load "
        (compiler-ir-value-render base)
        ", "
        (compiler-ir-value-render index-base)
        ", "
        (compiler-ir-value-render index)
        " lane_offset "
        (if lane-offset
          "true"
          "false")
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(VectorShuffle
        (box
          (fields dst source selector-low selector-high active-lanes lanes ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "vector_shuffle "
        (compiler-ir-value-render source)
        ", "
        (compiler-ir-value-render selector-low)
        ", "
        (compiler-ir-maybe-value-render (& selector-high))
        " active "
        (compiler-ir-value-render active-lanes)
        " lanes "
        (string.int->string lanes)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(TailMask dst index length lanes)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "tail_mask "
        (compiler-ir-value-render index)
        ", "
        (compiler-ir-value-render length)
        " lanes "
        (string.int->string lanes))]
    [(EntryArgc dst)
      (str_cat.str-cat (compiler-ir-dst-render dst) "entry_argc")]
    [(EntryArgv dst)
      (str_cat.str-cat (compiler-ir-dst-render dst) "entry_argv")]
    [(EntryEnvp dst)
      (str_cat.str-cat (compiler-ir-dst-render dst) "entry_envp")]
    [(CpuId dst leaf subleaf word)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "cpuid "
        (compiler-ir-value-render leaf)
        ", "
        (compiler-ir-value-render subleaf)
        " word "
        (string.int->string word))]
    [(Xgetbv dst index)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "xgetbv "
        (compiler-ir-value-render index))]
    [(Syscall dst args)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "syscall("
        (compiler-ir-call-args-render (& args))
        ")")]
    [(Call dst name args ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "call "
        (compiler-ir-symbol-text name)
        "("
        (compiler-ir-call-args-render (& args))
        ") : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(CallIndirect (box (fields dst callee args ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "call* "
        (compiler-ir-value-render callee)
        "("
        (compiler-ir-call-args-render (& args))
        ") : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(CallIndirectC (box (fields dst callee args ty)))
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "call_c* "
        (compiler-ir-value-render callee)
        "("
        (compiler-ir-call-args-render (& args))
        ") : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(CallCAbiStoreResult (box (fields base name args slots)))
      (str_cat.str-cat
        "  call_c_store "
        (compiler-ir-symbol-text name)
        "("
        (compiler-ir-call-args-render (& args))
        ") -> "
        (compiler-ir-value-render base)
        " ["
        (compiler-ir-c-abi-return-slot-seq-render
          structural-session
          type-segment-bases
          (& slots))
        "]")]
    [(CallIndirectCAbiStoreResult (box (fields base callee args slots)))
      (str_cat.str-cat
        "  call_c_store* "
        (compiler-ir-value-render callee)
        "("
        (compiler-ir-call-args-render (& args))
        ") -> "
        (compiler-ir-value-render base)
        " ["
        (compiler-ir-c-abi-return-slot-seq-render
          structural-session
          type-segment-bases
          (& slots))
        "]")]
    [(TailCall name args ty)
      (compiler-ir-tail-call-render
        structural-session
        type-segment-bases
        name
        (& args)
        (& ty))]
    [(TailCallIndirect callee args ty)
      (compiler-ir-tail-call-indirect-render
        structural-session
        type-segment-bases
        (& callee)
        (& args)
        (& ty))]
    [(SpmdCall
        (box (fields callee backend lanes active-mask args result origin)))
      (compiler-ir-spmd-call-render
        structural-session
        type-segment-bases
        callee
        backend
        lanes
        (& active-mask)
        (& args)
        (& result)
        (& origin))]
    [(Store global value ty)
      (str_cat.str-cat
        "  store @"
        (compiler-ir-symbol-text global)
        ", "
        (compiler-ir-typed-value-render
          structural-session
          type-segment-bases
          (& value)
          (& ty)))]
    [(Jump label) (str_cat.str-cat "  jump " (compiler-ir-label-text label))]
    [(or (Branch test on-true on-false) (TotalEnumBranch test on-true on-false))
      (str_cat.str-cat
        "  branch "
        (compiler-ir-value-render test)
        ", "
        (compiler-ir-label-text on-true)
        ", "
        (compiler-ir-label-text on-false))]
    [(Return value)
      (str_cat.str-cat "  return " (compiler-ir-maybe-value-render (& value)))]
    [(Phi dst inputs ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "phi "
        (compiler-ir-phi-input-seq-render (& inputs))
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(Pack dst values ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "pack ["
        (compiler-ir-value-seq-render (& values))
        "] : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(Word dst value index ty)
      (str_cat.str-cat
        (compiler-ir-dst-render dst)
        "word "
        (compiler-ir-value-render value)
        ", "
        (string.int->string index)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(or (Switch index base cases default-label)
         (TotalEnumSwitch index base cases default-label _))
      (str_cat.str-cat
        "  switch "
        (compiler-ir-value-render index)
        " base "
        (string.int->string base)
        " ["
        (compiler-ir-switch-case-seq-render cases)
        "] default "
        (compiler-ir-label-text default-label))]))

;; Render into a segmented text buffer: appending one instruction is O(its
;; rendered size), so a full program render is linear in output bytes rather
;; than copying the remaining text once per element.
(define (compiler-ir-instr-seq-render-into
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [buf : text_buf.TextBuf]
  [instrs : CompilerIrInstrSeq]
  [index : i64]) : text_buf.TextBuf
  (if (>= index (compiler-ir-instr-seq-count instrs))
    buf
    (compiler-ir-instr-seq-render-into
      structural-session
      type-segment-bases
      (text_buf.append
        (text_buf.append
          buf
          (compiler-ir-instr-render
            structural-session
            type-segment-bases
            (compiler-ir-instr-seq-borrow instrs index)))
        "\n")
      instrs
      (+ index 1))))

(define (compiler-ir-instr-seq-render-from
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [instrs : (& CompilerIrInstrSeq)]
  [index : i64]) : String
  (text_buf.render
    (compiler-ir-instr-seq-render-into
      structural-session
      type-segment-bases
      (text_buf.empty)
      (owned_view.compiler-owned-reference-shared-view instrs)
      index)))

(define (compiler-ir-block-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [block : (& CompilerIrBlock)]) : String
  (match block
    [(Block label instrs)
      (str_cat.str-cat
        (compiler-ir-label-text label)
        ":
"
        (compiler-ir-instr-seq-render-from
          structural-session
          type-segment-bases
          (& instrs)
          0))]))

(define (compiler-ir-block-list-render-into
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [buf : text_buf.TextBuf]
  [blocks : (& blocks (Slice CompilerIrBlock))])
  (:cold) : text_buf.TextBuf
  (match blocks
    [(slice) buf]
    [(slice block)
      (text_buf.append
        buf
        (compiler-ir-block-render structural-session type-segment-bases block))]
    [(slice block & rest)
      (compiler-ir-block-list-render-into
        structural-session
        type-segment-bases
        (text_buf.append
          (text_buf.append
            buf
            (compiler-ir-block-render
              structural-session
              type-segment-bases
              block))
          "\n")
        rest)]))

(define (compiler-ir-block-list-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [blocks : (& CompilerIrBlockList)]) : String
  (text_buf.render
    (compiler-ir-block-list-render-into
      structural-session
      type-segment-bases
      (text_buf.empty)
      (compiler-ir-block-list-view blocks))))

(define (compiler-ir-param-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [param : (& CompilerIrParam)]) : String
  (match (owned_view.compiler-owned-reference-shared-view param)
    [(Param name ty var)
      (str_cat.str-cat
        name
        "=%"
        (string.int->string var)
        ":"
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]))

(define (compiler-ir-param-seq-render-from
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [params : (& CompilerIrParamSeq)]
  [index : i64]) : String
  (if (>= index params.len)
    ""
    (let
      [param (compiler-ir-param-seq-ref params index)]
      (str_cat.str-cat
        (compiler-ir-param-render
          structural-session
          type-segment-bases
          (& param))
        (if (= (+ index 1) params.len)
          ""
          (str_cat.str-cat
            ", "
            (compiler-ir-param-seq-render-from
              structural-session
              type-segment-bases
              params
              (+ index 1))))))))

(define (compiler-ir-param-seq-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [params : (& CompilerIrParamSeq)]) : String
  (compiler-ir-param-seq-render-from
    structural-session
    type-segment-bases
    params
    0))

(define (compiler-ir-function-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [func : (& CompilerIrFunction)])
  (:cold) : String
  (match (owned_view.compiler-owned-reference-shared-view func)
    [(Function name params ret vars blocks function-abi cold?)
      (str_cat.str-cat
        "function @"
        (compiler-ir-symbol-text name)
        "("
        (compiler-ir-param-seq-render
          structural-session
          type-segment-bases
          (& params))
        ") -> "
        (compiler-ir-type-render structural-session type-segment-bases (& ret))
        " vars "
        (string.int->string vars)
        (match function-abi
          [(Ordinary) ""]
          [(ReturnStorage storage)
            (str_cat.str-cat
              " abi "
              (compiler-ir-return-storage-render
                structural-session
                type-segment-bases
                (deref storage)))]
          [(SpmdPrivate private-box)
            (str_cat.str-cat
              " abi "
              (compiler-ir-spmd-private-abi-render
                structural-session
                type-segment-bases
                (deref private-box)))])
        (if cold?
          " cold"
          "")
        " {\n"
        (compiler-ir-block-list-render
          structural-session
          type-segment-bases
          (& blocks))
        "}\n")]))

(define (compiler-ir-return-storage-convention-render
  [convention : CompilerIrReturnStorageConvention]) : String
  (match convention
    [(CompilerIrReturnStorageConvention.InternalLeading) "internal-leading"]
    [(CompilerIrReturnStorageConvention.SysV) "sysv"]
    [(CompilerIrReturnStorageConvention.Win64) "win64"]))

(define (compiler-ir-return-storage-render
  [session : cis.InternStructuralSessionHandle]
  [bases : i64]
  [storage : CompilerIrReturnStorageAbi])
  (:cold) : String
  (str_cat.str-cat
    "return-storage "
    (compiler-ir-return-storage-convention-render storage.convention)
    " arg "
    (string.int->string storage.index)
    " bytes "
    (string.int->string storage.bytes)
    " align "
    (string.int->string storage.alignment)
    " output "
    (compiler-ir-type-render session bases storage.output)
    " result "
    (compiler-ir-type-render session bases storage.physical-result)
    " params ("
    (compiler-ir-type-list-render session bases storage.physical-params)
    ") source "
    (compiler-ir-type-render session bases storage.source-signature)))

(define (compiler-ir-function-seq-render-into-from
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [buf : text_buf.TextBuf]
  [functions : (& CompilerIrFunctionSeq)]
  [index : i64])
  (:cold) : text_buf.TextBuf
  (if (>= index functions.len)
    buf
    (compiler-ir-function-seq-render-into-from
      structural-session
      type-segment-bases
      (let
        [rendered : text_buf.TextBuf
          (text_buf.append
            buf
            (compiler-ir-function-render
              structural-session
              type-segment-bases
              (& (array-ref functions.slots index))))]
        (if (= (+ index 1) functions.len)
          rendered
          (text_buf.append rendered "\n")))
      functions
      (+ index 1))))

(define (compiler-ir-function-seq-render-into
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [buf : (& text_buf.TextBuf)]
  [functions : (& CompilerIrFunctionSeq)]) : text_buf.TextBuf
  (compiler-ir-function-seq-render-into-from
    structural-session
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view buf)
    functions
    0))

(define (compiler-ir-global-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [global : (& CompilerIrGlobal)]) : String
  (match (owned_view.compiler-owned-reference-shared-view global)
    [(Global name ty value storage)
      (str_cat.str-cat
        "global @"
        (compiler-ir-symbol-text name)
        " : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty))
        " = "
        (compiler-ir-value-render value)
        (compiler-ir-global-storage-render (& storage))
        "\n")]))

(define (compiler-ir-global-storage-clone
  [storage : (& CompilerIrGlobalStorage)]) : CompilerIrGlobalStorage
  (match storage
    [(Word) (CompilerIrGlobalStorage.Word)]
    [(Inline size align) (CompilerIrGlobalStorage.Inline size align)]))

;; The inline byte size of a global's storage, or 0 for a word cell.
(define (compiler-ir-global-storage-inline-size
  [storage : (& CompilerIrGlobalStorage)]) : i64
  (match storage
    [(Word) 0]
    [(Inline size _) size]))

(define (compiler-ir-global-storage-render
  [storage : (& CompilerIrGlobalStorage)]) : String
  (match storage
    [(Word) ""]
    [(Inline size align)
      (str_cat.str-cat
        " inline "
        (string.int->string size)
        " "
        (string.int->string align))]))

(define (compiler-ir-global-seq-render-into
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [buf : text_buf.TextBuf]
  [globals : (& CompilerIrGlobalSeq)])
  (:cold) : text_buf.TextBuf
  (let
    [out : text_buf.TextBuf buf]
    (for [index (iterator.range 0 globals.len)]
      (set!
        out
        (text_buf.append
          out
          (compiler-ir-global-render
            structural-session
            type-segment-bases
            (compiler-ir-global-seq-borrow globals index)))))
    out))

(define (compiler-ir-extern-abi-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [abi : (& ast.AstExternAbi)]) : String
  (match abi
    [(C) "c"]
    [(CVarargsOpen) "c-varargs"]
    [(CVarargsTyped ty)
      (str_cat.str-cat
        "c-varargs:"
        (compiler-ir-type-render structural-session type-segment-bases (& ty)))]
    [(TypeLisp) "typelisp"]))

(define (compiler-ir-extern-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [extern : (& CompilerIrExtern)]) : String
  (match (owned_view.compiler-owned-reference-shared-view extern)
    [(Extern name _ symbol ty abi _ _ weak storage _ _ cold?)
      (str_cat.str-cat
        "extern @"
        (compiler-ir-symbol-text name)
        " symbol \""
        symbol
        "\" : "
        (compiler-ir-type-render structural-session type-segment-bases (& ty))
        " abi "
        (compiler-ir-extern-abi-render
          structural-session
          type-segment-bases
          (& abi))
        (if weak
          " weak"
          "")
        (match storage
          [(CompilerIrReturnStorage.None) ""]
          [(CompilerIrReturnStorage.Some boxed)
            (str_cat.str-cat
              " "
              (compiler-ir-return-storage-render
                structural-session
                type-segment-bases
                (compiler-ir-box-shared-view boxed)))])
        (if cold?
          " cold"
          "")
        "\n")]))

(define (compiler-ir-extern-seq-render-into
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [buf : text_buf.TextBuf]
  [externs : (& CompilerIrExternSeq)])
  (:cold) : text_buf.TextBuf
  (let
    [out : text_buf.TextBuf buf]
    (for [index (iterator.range 0 externs.len)]
      (set!
        out
        (text_buf.append
          out
          (compiler-ir-extern-render
            structural-session
            type-segment-bases
            (compiler-ir-extern-seq-borrow externs index)))))
    out))

(define (compiler-ir-program-render
  [structural-session : cis.InternStructuralSessionHandle]
  [type-segment-bases : i64]
  [program : (& CompilerIrProgram)]) : String
  (match program
    [(Program globals functions externs _authority)
      (let
        [globals-buf : text_buf.TextBuf
          (compiler-ir-global-seq-render-into
            structural-session
            type-segment-bases
            (text_buf.append (text_buf.empty) "typelisp-ir v1\n")
            (& globals))]
        [globals-sep-buf : text_buf.TextBuf
          (if (= (compiler-ir-global-seq-count globals) 0)
            globals-buf
            (text_buf.append globals-buf "\n"))]
        [externs-buf : text_buf.TextBuf
          (compiler-ir-extern-seq-render-into
            structural-session
            type-segment-bases
            globals-sep-buf
            (& externs))]
        [externs-sep-buf : text_buf.TextBuf
          (if (= (compiler-ir-extern-seq-count externs) 0)
            externs-buf
            (text_buf.append externs-buf "\n"))]
        (text_buf.render
          (compiler-ir-function-seq-render-into
            structural-session
            type-segment-bases
            (& externs-sep-buf)
            (& functions))))]))

(defenum CompilerIrEffect
  (Pure)
  (MemoryRead)
  (CpuProbe)
  (MemoryWrite)
  (ControlFlow)
  (Unknown))

(define (compiler-ir-effect-eq? [a : CompilerIrEffect] [b : CompilerIrEffect]) : bool
  (match a
    [(Pure)
      (match b
        [(Pure) true]
        [_ false])]
    [(MemoryRead)
      (match b
        [(MemoryRead) true]
        [_ false])]
    [(CpuProbe)
      (match b
        [(CpuProbe) true]
        [_ false])]
    [(MemoryWrite)
      (match b
        [(MemoryWrite) true]
        [_ false])]
    [(ControlFlow)
      (match b
        [(ControlFlow) true]
        [_ false])]
    [(Unknown)
      (match b
        [(Unknown) true]
        [_ false])]))

(define (compiler-ir-effect-has-side-effect? [effect : CompilerIrEffect]) : bool
  (match effect
    [(or (Pure) (MemoryRead)) false]
    [(or (CpuProbe) (MemoryWrite) (ControlFlow) (Unknown)) true]))

;; Runtime call semantics are keyed by the source-symbol identities installed
;; alongside the active interner. Generated or hygienic symbols with identical
;; display text are ordinary unknown calls.
(define (compiler-ir-runtime-memory-read-id? [name : i64]) : bool
  (and
    (>= name 0)
    (or
      (= name cbi.compiler-builtin-id-tl-region-mark)
      (= name cbi.compiler-builtin-id-tl-stdin-eof-label))))

(define (compiler-ir-runtime-memory-write-id? [name : i64]) : bool
  (and
    (>= name 0)
    (or
      (compiler-ir-symbol-eq? name cbi.compiler-builtin-id-tl-alloc)
      (= name cbi.compiler-builtin-id-tl-int-to-string)
      (= name cbi.compiler-builtin-id-tl-substring)
      (= name cbi.compiler-builtin-id-tl-string-concat)
      (= name cbi.compiler-builtin-id-tl-string-concat3)
      (= name cbi.compiler-builtin-id-tl-string-concat4)
      (= name cbi.compiler-builtin-id-tl-string-concat5)
      (= name cbi.compiler-builtin-id-tl-region-reset)
      (= name cbi.compiler-builtin-id-tl-array-zero)
      (= name cbi.compiler-builtin-id-tl-mem-fill8)
      (= name cbi.compiler-builtin-id-tl-flush-stdout-label))))

(define (compiler-ir-runtime-control-flow-id? [name : i64]) : bool
  (and
    (>= name 0)
    (or
      (= name cbi.compiler-builtin-id-tl-abort-label)
      (= name cbi.compiler-builtin-id-tl-oob-abort)
      (= name cbi.compiler-builtin-id-tl-div-abort)
      (= name cbi.compiler-builtin-id-tl-shift-abort))))

(define (compiler-ir-direct-call-effect-id [name : i64]) : CompilerIrEffect
  (cond
    [(compiler-ir-runtime-memory-read-id? name) MemoryRead]
    [(compiler-ir-runtime-memory-write-id? name) MemoryWrite]
    [(compiler-ir-runtime-control-flow-id? name) ControlFlow]
    [else Unknown]))

(define (compiler-ir-instr-effect [instr : (& CompilerIrInstr)]) : CompilerIrEffect
  (match instr
    [(or (Mov _ _ _) (AddrOf _ _ _) (Gep _ _ _ _) (Cast _ _ _ _)
         (Bitcast _ _ _ _) (BinOp _ _ _ _ _) (UnOp _ _ _ _) (Phi _ _ _)
         (LaneId _ _ _) (Splat _ _ _ _) (VectorBinOp _) (VectorUnOp _)
         (VectorPrefix _) (VectorReduce _ _ _ _ _) (VectorCompare _)
         (MaskBinOp _ _ _ _ _) (MaskNot _ _ _) (MaskReduce _ _ _ _) (Select _)
         (TailMask _ _ _ _) (Pack _ _ _) (Word _ _ _ _))
      Pure]
    [(or (Load _ _ _) (VectorLoad _ _ _ _ _) (PredicatedLoad _) (GatherLoad _)
         (EntryArgc _) (EntryArgv _) (EntryEnvp _))
      MemoryRead]
    [(or (StoreOwned _ _ _) (Alloc _ _) (StorePtr _ _ _) (CopyBytes _ _ _)
         (Store _ _ _) (VectorStore _) (PredicatedStore _))
      MemoryWrite]
    ;; Selector validation may call the standard nonreturning OOB abort path,
    ;; but the valid path falls through like an ordinary instruction. Unknown
    ;; keeps it effectful without classifying it as a CFG terminator.
    [(or (VectorShuffle _) (Syscall _ _) (CallIndirect _) (CallIndirectC _)
         (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _) (SpmdCall _))
      Unknown]
    [(or (CpuId _ _ _ _) (Xgetbv _ _)) CpuProbe]
    [(Call _ name _ _) (compiler-ir-direct-call-effect-id name)]
    [(or (BoundsCheck _ _ _) (TailCall _ _ _) (Jump _) (Branch _ _ _)
         (TotalEnumBranch _ _ _) (Return _) (TailCallIndirect _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      ControlFlow]))

;; Safe-language faults an instruction can raise. A pass that deletes, skips,
;; duplicates, reorders or runs an instruction once has to preserve them. This
;; is orthogonal to `CompilerIrEffect`: a division is effect-free but can fault.
;; Resource exhaustion is not a preserved fault, so `Alloc` is `None` and a dead
;; allocation may be deleted. Both matches below are exhaustive on purpose: a
;; new instruction or operator does not compile until it has a fault row.
(defenum CompilerIrFault
  ;; Cannot fault.
  (None)
  ;; Faults for some operand values: a zero or MIN / -1 divisor, or a shift
  ;; count outside the shifted width. A pass may prove particular operands safe.
  (Operands)
  ;; A checked failure site, which faults exactly when its check fails.
  (Check)
  ;; May fault, or not return, inside a callee.
  (Call))

(define (compiler-ir-binop-fault [op : (& CompilerIrBinOp)]) : CompilerIrFault
  (match op
    ;; SafeDiv and SafeMod are emitted only once the divisor is proven neither
    ;; zero nor MIN / -1.
    [(or (Add) (Sub) (Mul) (SafeDiv) (SafeMod) (Eq) (Ne) (Lt) (Le) (Gt) (Ge)
         (BitTestEq) (BitTestNe) (And) (Or) (BitAnd) (BitOr) (BitXor) (Rotr))
      None]
    [(or (Div) (Mod) (ShlI8) (ShlI16) (ShlI32) (ShlI64) (ShlU8) (ShlU16)
         (ShlU32) (ShlU64) (ShlOther) (ShrI8) (ShrI16) (ShrI32) (ShrI64) (ShrU8)
         (ShrU16) (ShrU32) (ShrU64) (ShrOther))
      Operands]))

;; Whether some operands make OP fault. This is the operator-level answer every
;; pass shares; a pass that proves the operands safe may still admit it.
(define (compiler-ir-binop-may-fault? [op : (& CompilerIrBinOp)]) : bool
  (match (compiler-ir-binop-fault op)
    [(None) false]
    [_ true]))

;; `SafeDiv` and `SafeMod` cannot fault only because a guard proved the divisor
;; safe on the paths into their block. The proof does not travel with them,
;; unless the divisor is a literal other than 0 and -1, which needs no guard.
(define (compiler-ir-binop-guard-proven?
  [op : (& CompilerIrBinOp)]
  [rhs : (& CompilerIrValue)]) : bool
  (match op
    [(or (SafeDiv) (SafeMod))
      (match rhs
        [(I64 divisor) (or (= divisor 0) (= divisor -1))]
        [_ true])]
    [_ false]))

;; Whether OP may run where the original program did not run it: hoisted out
;; of a loop, sunk into a successor, or speculated above a guard. Every pass
;; that moves an operator out of its block asks this one question.
(define (compiler-ir-binop-speculatable?
  [op : (& CompilerIrBinOp)]
  [rhs : (& CompilerIrValue)]) : bool
  (not
    (or
      (compiler-ir-binop-guard-proven? op rhs)
      (compiler-ir-binop-may-fault? op))))

(define (compiler-ir-instr-fault [instr : (& CompilerIrInstr)]) : CompilerIrFault
  (match instr
    [(BinOp _ op _ _ _) (compiler-ir-binop-fault (& op))]
    [(VectorBinOp payload-box)
      (compiler-ir-binop-fault (& (deref payload-box).op))]
    ;; Selector validation takes the out-of-bounds abort path.
    [(or (VectorShuffle _) (BoundsCheck _ _ _)) Check]
    [(or (Syscall _ _) (Call _ _ _ _) (CallIndirect _) (CallIndirectC _)
         (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _) (SpmdCall _)
         (TailCall _ _ _) (TailCallIndirect _ _ _))
      Call]
    ;; Safe code reaches a memory access only through its explicit checks.
    [(or (Mov _ _ _) (AddrOf _ _ _) (Gep _ _ _ _) (Cast _ _ _ _)
         (Bitcast _ _ _ _) (UnOp _ _ _ _) (Phi _ _ _) (LaneId _ _ _)
         (Splat _ _ _ _) (VectorUnOp _) (VectorPrefix _)
         (VectorReduce _ _ _ _ _) (VectorCompare _) (MaskBinOp _ _ _ _ _)
         (MaskNot _ _ _) (MaskReduce _ _ _ _) (Select _) (TailMask _ _ _ _)
         (Load _ _ _) (StoreOwned _ _ _) (VectorLoad _ _ _ _ _)
         (PredicatedLoad _) (GatherLoad _) (EntryArgc _) (EntryArgv _)
         (EntryEnvp _) (CpuId _ _ _ _) (Xgetbv _ _) (Alloc _ _) (StorePtr _ _ _)
         (CopyBytes _ _ _) (Store _ _ _) (VectorStore _) (PredicatedStore _)
         (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _) (Return _) (Pack _ _ _)
         (Word _ _ _ _) (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      None]))

;; Source provenance side table for the lowered IR. Kept OUTSIDE
;; `CompilerIrProgram` so the optimizer and liveness data model stay unchanged.
;; It maps an IR function's name (including generated global-init functions) to
;; the source path id and `AstSourceSpan` of the source construct that produced
;; it, so backend diagnostics can report a real line/column instead of falling
;; back to `path:1:1`.
;;
;; The table is a deterministic dense sequence keyed by function symbol ID;
;; rendering is reserved for diagnostics. Entries are appended in lowering order
;; and lookup scans newest-to-oldest.
(defstruct CompilerDebugPathRemap
  (from String)
  (to String))

;; The first equals sign is the separator so the replacement may contain '='.
(define (compiler-debug-path-remap-parse [spec : (& str)]) : CompilerDebugPathRemap
  (let
    [length : i64 (string.string-length spec)]
    [index : i64 0]
    (while (and (< index length) (not (= (string.string-ref spec index) '=')))
      (+= index 1))
    (if (or (= index 0) (>= index length))
      (CompilerDebugPathRemap "" "")
      (CompilerDebugPathRemap
        (string.substring spec 0 index)
        (string.substring spec (+ index 1) (- length (+ index 1)))))))

(define (compiler-debug-path-remap-matches?
  [remap : (& CompilerDebugPathRemap)]
  [path : (& str)]) : bool
  (and
    (> (string.string-length (& remap.from)) 0)
    (string.is-string-prefix-at path (& remap.from) 0)))

(define (compiler-debug-path-remap
  [remap : (& CompilerDebugPathRemap)]
  [path : String])
  (:cold) : String
  (if (compiler-debug-path-remap-matches? remap (& path))
    (let
      [from-length (string.string-length (& remap.from))]
      (str_cat.str-cat
        (string.copy (& remap.to))
        (string.substring
          (& path)
          from-length
          (- (string.string-length (& path)) from-length))
        ""))
    path))

(defstruct CompilerSourceLocation
  (path-id i64)
  (span ast.AstSourceSpan))

(defenum CompilerMaybeSourceLocation
  (No)
  (Some CompilerSourceLocation))

;; A function's span: its symbol, the source path id and the span. Entries are
;; plain inline records, so a slot costs exactly its fields.
(defstruct CompilerSourceSpansEntry
  (name CompilerIrSymbolId)
  (path-id i64)
  (span ast.AstSourceSpan))

(defstruct CompilerSourceSpansEntryList
  (slots (__tl_dyn-array CompilerSourceSpansEntry))
  (len i64))

;; Instruction spans are keyed by typed function symbols instead of rendered
;; strings: a value entry is (function symbol id, function-local destination
;; var id), and a store entry is (function symbol id, function-local stored
;; name id). Bounds success labels are likewise function-local. The wrapper
;; keeps the function identity out of the raw structural/sentinel lane while
;; preserving the three-word enum layout. Building and comparing these keys
;; costs a couple of integer moves where the string keys cost an int->string,
;; three appends, an allocation, and byte-wise equality per probed entry.
;; Refs #5142 and #5139.
(defenum CompilerSourceSpansInstrKey
  (Value CompilerIrSymbolId i64)
  (Store CompilerIrSymbolId i64)
  ;; Bounds checks have no destination value; their fresh success label is
  ;; unique within the function and remains stable through optimization.
  (Bounds CompilerIrSymbolId i64))

(define (compiler-source-spans-instr-key-size) : i64
  (comptime (size-of (type CompilerSourceSpansInstrKey))))

;; An instruction's span. The key is stored flat -- its function, its value,
;; name or label id, and its variant as `kind` -- so the record's 44 bytes of
;; fields fill a 48-byte slot instead of a 24-byte tagged key plus the rest.
(defstruct CompilerSourceSpansInstrEntry
  (function CompilerIrSymbolId)
  (id i64)
  (path-id i64)
  (span ast.AstSourceSpan)
  (kind i32))

;; `kind` values of the key variants.
(define (compiler-source-spans-instr-kind-value) : i32
  (cast 0 : i32))

(define (compiler-source-spans-instr-kind-store) : i32
  (cast 1 : i32))

(define (compiler-source-spans-instr-kind-bounds) : i32
  (cast 2 : i32))

(define (compiler-source-spans-instr-entry
  [key : CompilerSourceSpansInstrKey]
  [path-id : i64]
  [span : ast.AstSourceSpan]) : CompilerSourceSpansInstrEntry
  (match key
    [(Value function id)
      (CompilerSourceSpansInstrEntry
        function
        id
        path-id
        span
        (compiler-source-spans-instr-kind-value))]
    [(Store function id)
      (CompilerSourceSpansInstrEntry
        function
        id
        path-id
        span
        (compiler-source-spans-instr-kind-store))]
    [(Bounds function id)
      (CompilerSourceSpansInstrEntry
        function
        id
        path-id
        span
        (compiler-source-spans-instr-kind-bounds))]))

(define (compiler-source-spans-instr-entry-key
  [entry : (& entry CompilerSourceSpansInstrEntry)]) : CompilerSourceSpansInstrKey
  (cond
    [(= entry.kind (compiler-source-spans-instr-kind-value))
      (Value (CompilerIrSymbolId entry.function.value) entry.id)]
    [(= entry.kind (compiler-source-spans-instr-kind-store))
      (Store (CompilerIrSymbolId entry.function.value) entry.id)]
    [else (Bounds (CompilerIrSymbolId entry.function.value) entry.id)]))

(defstruct CompilerSourceSpansInstrEntryList
  (slots (__tl_dyn-array CompilerSourceSpansInstrEntry))
  (len i64)
  (index (__tl_dyn-array i64))
  (debug? bool))

;; Source SPMD identities are independent of instruction numbering and survive
;; optimization, register remapping and backend specialization unchanged.
(defstruct CompilerSpmdSiteId
  (function CompilerIrSymbolId)
  (ordinal i64))

(defenum CompilerSpmdForm
  (Foreach)
  (Reduce)
  (Scan)
  (Compact)
  (Broadcast)
  (Shuffle))

(defenum CompilerSpmdBackend
  (Scalar)
  (Sse2)
  (Avx2)
  (Avx512))

(defenum CompilerSpmdRoute
  (NativeGangs)
  (CompilerFallback)
  (SpecifiedScalar)
  (ScalarBackend)
  (Inactive)
  (Rejected))

;; Codes describe the first structural condition at the selected route. They
;; are facts; warning severity and rendered text belong to consumers.
(defenum CompilerSpmdReason
  (DirectMap)
  (MaskedMap)
  (ContiguousReduction)
  (FusedReduction)
  (ContiguousScan)
  (ScalarBackendSelected)
  (OrderedCompact)
  (ExplicitAtomic)
  (ScalarCrossLane)
  (IndexType)
  (MapShape)
  (DuplicateDestination)
  (DependentStores)
  (MixedLaneShape)
  (ReductionValueShape)
  (ScanInputShape)
  (ScanOutputShape)
  (LaneType)
  (Operator)
  (NumericPolicy)
  (VaryingWhile)
  (VaryingIf)
  (VaryingEnumMatch)
  (VaryingMatch)
  (ShuffleShape)
  (UnsupportedShift)
  (UnsupportedMap)
  (ForeachActive)
  (PrivateHelper)
  (NotLowered)
  (UnsupportedSource))

;; POD snapshots use the same canonical path IDs and spans as instruction
;; locations. No AST node, provenance composite, or frontend arena is retained.
(defstruct CompilerSpmdMacroFrame
  (name-id i64))

(defstruct CompilerSpmdDecision
  (site CompilerSpmdSiteId)
  (parent-ordinal i64)
  (form CompilerSpmdForm)
  (backend CompilerSpmdBackend)
  (lanes i64)
  (route CompilerSpmdRoute)
  (reason CompilerSpmdReason)
  (primary CompilerSourceLocation)
  (actionable CompilerSourceLocation)
  (frame-start i64)
  (frame-count i64))

(define compiler-spmd-max-macro-frames : i64
  8)

(defstruct CompilerSpmdDecisionList
  (slots (__tl_dyn-array CompilerSpmdDecision))
  (len i64))

(define (compiler-spmd-decision-list-empty) : CompilerSpmdDecisionList
  (CompilerSpmdDecisionList (__tl_make-array CompilerSpmdDecision 0) 0))

(define (clone-ast-source-span [span : (& ast.AstSourceSpan)]) : ast.AstSourceSpan
  (ast.AstSourceSpan span.start-line span.start-col span.end-line span.end-col))

(define (clone-compiler-source-location [loc : (& CompilerSourceLocation)]) : CompilerSourceLocation
  (CompilerSourceLocation loc.path-id (clone-ast-source-span (& loc.span))))

(define (clone-compiler-spmd-decision [item : (& CompilerSpmdDecision)]) : CompilerSpmdDecision
  (CompilerSpmdDecision
    (CompilerSpmdSiteId
      (CompilerIrSymbolId item.site.function.value)
      item.site.ordinal)
    item.parent-ordinal
    (match item.form
      [(Foreach) (Foreach)]
      [(Reduce) (Reduce)]
      [(Scan) (Scan)]
      [(Compact) (Compact)]
      [(Broadcast) (Broadcast)]
      [(Shuffle) (Shuffle)])
    (match item.backend
      [(Scalar) (Scalar)]
      [(Sse2) (Sse2)]
      [(Avx2) (Avx2)]
      [(Avx512) (Avx512)])
    item.lanes
    (match item.route
      [(NativeGangs) (NativeGangs)]
      [(CompilerFallback) (CompilerFallback)]
      [(SpecifiedScalar) (SpecifiedScalar)]
      [(ScalarBackend) (ScalarBackend)]
      [(Inactive) (Inactive)]
      [(Rejected) (Rejected)])
    (match item.reason
      [(DirectMap) (DirectMap)]
      [(MaskedMap) (MaskedMap)]
      [(ContiguousReduction) (ContiguousReduction)]
      [(FusedReduction) (FusedReduction)]
      [(ContiguousScan) (ContiguousScan)]
      [(ScalarBackendSelected) (ScalarBackendSelected)]
      [(OrderedCompact) (OrderedCompact)]
      [(ExplicitAtomic) (ExplicitAtomic)]
      [(ScalarCrossLane) (ScalarCrossLane)]
      [(IndexType) (IndexType)]
      [(MapShape) (MapShape)]
      [(DuplicateDestination) (DuplicateDestination)]
      [(DependentStores) (DependentStores)]
      [(MixedLaneShape) (MixedLaneShape)]
      [(ReductionValueShape) (ReductionValueShape)]
      [(ScanInputShape) (ScanInputShape)]
      [(ScanOutputShape) (ScanOutputShape)]
      [(LaneType) (LaneType)]
      [(Operator) (Operator)]
      [(NumericPolicy) (NumericPolicy)]
      [(VaryingWhile) (VaryingWhile)]
      [(VaryingIf) (VaryingIf)]
      [(VaryingEnumMatch) (VaryingEnumMatch)]
      [(VaryingMatch) (VaryingMatch)]
      [(ShuffleShape) (ShuffleShape)]
      [(UnsupportedShift) (UnsupportedShift)]
      [(UnsupportedMap) (UnsupportedMap)]
      [(ForeachActive) (ForeachActive)]
      [(PrivateHelper) (PrivateHelper)]
      [(NotLowered) (NotLowered)]
      [(UnsupportedSource) (UnsupportedSource)])
    (clone-compiler-source-location (& item.primary))
    (clone-compiler-source-location (& item.actionable))
    item.frame-start
    item.frame-count))

(define (clone-compiler-spmd-macro-frame [item : (& CompilerSpmdMacroFrame)]) : CompilerSpmdMacroFrame
  (CompilerSpmdMacroFrame item.name-id))

(define (compiler-spmd-decision-list-append!
  [items : (&mut items CompilerSpmdDecisionList)]
  [item : CompilerSpmdDecision]) : unit
  (let
    [len : i64 items.len]
    (when
      (>= len (array-length items.slots))
      (let
        [grown : (__tl_dyn-array CompilerSpmdDecision)
          (__tl_make-array
            CompilerSpmdDecision
            (compiler-source-spans-entry-list-capacity-for (+ len 1)))]
        (for [index (iterator.range 0 len)]
          (set!
            (array-ref grown index)
            (clone-compiler-spmd-decision (& (array-ref items.slots index)))))
        (set! items.slots grown)))
    (set! (array-ref items.slots len) item)
    (set! items.len (+ len 1))))

(define (compiler-spmd-decision-list-escape
  [items : (& items CompilerSpmdDecisionList)]) : CompilerSpmdDecisionList
  (let
    [copy : (__tl_dyn-array CompilerSpmdDecision)
      (__tl_make-array CompilerSpmdDecision items.len)]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref copy index)
        (clone-compiler-spmd-decision (& (array-ref items.slots index)))))
    (CompilerSpmdDecisionList copy items.len)))

(defstruct CompilerSpmdMacroFrameList
  (slots (__tl_dyn-array CompilerSpmdMacroFrame))
  (len i64))

(define (compiler-spmd-macro-frame-list-empty) : CompilerSpmdMacroFrameList
  (CompilerSpmdMacroFrameList (__tl_make-array CompilerSpmdMacroFrame 0) 0))

(define (compiler-spmd-macro-frame-list-append!
  [items : (&mut items CompilerSpmdMacroFrameList)]
  [item : CompilerSpmdMacroFrame]) : unit
  (let
    [len : i64 items.len]
    (when
      (>= len (array-length items.slots))
      (let
        [grown : (__tl_dyn-array CompilerSpmdMacroFrame)
          (__tl_make-array
            CompilerSpmdMacroFrame
            (compiler-source-spans-entry-list-capacity-for (+ len 1)))]
        (for [index (iterator.range 0 len)]
          (set!
            (array-ref grown index)
            (clone-compiler-spmd-macro-frame (& (array-ref items.slots index)))))
        (set! items.slots grown)))
    (set! (array-ref items.slots len) item)
    (set! items.len (+ len 1))))

(define (compiler-spmd-macro-frame-list-escape
  [items : (& items CompilerSpmdMacroFrameList)]) : CompilerSpmdMacroFrameList
  (let
    [copy : (__tl_dyn-array CompilerSpmdMacroFrame)
      (__tl_make-array CompilerSpmdMacroFrame items.len)]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref copy index)
        (clone-compiler-spmd-macro-frame (& (array-ref items.slots index)))))
    (CompilerSpmdMacroFrameList copy items.len)))

(defstruct CompilerSpmdDecisions
  (decisions CompilerSpmdDecisionList)
  (frames CompilerSpmdMacroFrameList))

(define (compiler-spmd-decisions-empty) : CompilerSpmdDecisions
  (CompilerSpmdDecisions
    (compiler-spmd-decision-list-empty)
    (compiler-spmd-macro-frame-list-empty)))

(define (compiler-spmd-decisions-escape
  [facts : (& facts CompilerSpmdDecisions)]) : CompilerSpmdDecisions
  (CompilerSpmdDecisions
    (compiler-spmd-decision-list-escape (& facts.decisions))
    (compiler-spmd-macro-frame-list-escape (& facts.frames))))

(define (compiler-source-spans-spmd [spans : (& spans CompilerSourceSpans)]) : (&
    spans
    CompilerSpmdDecisions)
  (match spans
    [(Spans _ _ _ facts) facts]))

(define (compiler-source-spans-set-spmd
  [spans : CompilerSourceSpans]
  [facts : CompilerSpmdDecisions]) : CompilerSourceSpans
  (match spans
    [(Spans entries instructions count _)
      (Spans entries instructions count facts)]))

(defenum CompilerSourceSpans
  (Spans
    CompilerSourceSpansEntryList
    CompilerSourceSpansInstrEntryList
    i64
    CompilerSpmdDecisions))

(defenum CompilerMaybeSourceSpan
  (No)
  (Some ast.AstSourceSpan))

(define (compiler-maybe-source-location-span
  [location : CompilerMaybeSourceLocation]) : CompilerMaybeSourceSpan
  (match location
    [(No) (No)]
    [(Some found) (Some found.span)]))

(define (compiler-source-spans-entry-list-empty) : CompilerSourceSpansEntryList
  (CompilerSourceSpansEntryList (__tl_make-array CompilerSourceSpansEntry 0) 0))

(define (compiler-source-spans-instr-entry-list-from-slots
  [slots : (__tl_dyn-array CompilerSourceSpansInstrEntry)]
  [len : i64]
  [debug? : bool]) : CompilerSourceSpansInstrEntryList
  (CompilerSourceSpansInstrEntryList slots len (__tl_make-array i64 0) debug?))

(define (compiler-source-spans-instr-entry-list-empty [debug? : bool]) : CompilerSourceSpansInstrEntryList
  (compiler-source-spans-instr-entry-list-from-slots
    (__tl_make-array CompilerSourceSpansInstrEntry 0)
    0
    debug?))

(define (compiler-source-spans-empty-with-debug [debug? : bool]) : CompilerSourceSpans
  (Spans
    (compiler-source-spans-entry-list-empty)
    (compiler-source-spans-instr-entry-list-empty debug?)
    0
    (compiler-spmd-decisions-empty)))

(define (compiler-source-spans-empty) : CompilerSourceSpans
  (compiler-source-spans-empty-with-debug false))

;; Instruction-span policy is captured at lowering and follows the job's spans
;; through optimizer remaps. An empty or cleared table still has that policy.
(define (compiler-source-spans-debug? [spans : (& CompilerSourceSpans)]) : bool
  (match spans
    [(Spans _ instructions _ _) instructions.debug?]))

(define (compiler-source-spans-clear-instrs [spans : CompilerSourceSpans]) : CompilerSourceSpans
  (match spans
    [(Spans entries instructions _ spmd)
      (Spans
        entries
        (compiler-source-spans-instr-entry-list-empty instructions.debug?)
        0
        spmd)]))

(define (compiler-source-spans-entry-list-count
  [entries : (& entries CompilerSourceSpansEntryList)]) : i64
  entries.len)

(define (compiler-source-spans-entry-list-copy-array-range!
  [dst : (&mut dst (__tl_dyn-array CompilerSourceSpansEntry))]
  [src : (& src (__tl_dyn-array CompilerSourceSpansEntry))]
  [index : i64]
  [count : i64]) : unit
  (for [i (iterator.range index count)]
    (set! (array-ref dst i) (array-ref src i))))

(define (compiler-source-spans-entry-list-capacity-for [count : i64]) : i64
  (let
    [min-cap : i64
      (if (< count 4)
        4
        count)]
    [cap : i64 4]
    (while (< cap min-cap)
      (set! cap (* cap 2)))
    cap))

(define (compiler-source-spans-entry-list-append
  [entries : CompilerSourceSpansEntryList]
  [entry : CompilerSourceSpansEntry]) : CompilerSourceSpansEntryList
  (let
    [slots : (__tl_dyn-array CompilerSourceSpansEntry) entries.slots]
    [len : i64 entries.len]
    [cap : i64 (array-length slots)]
    (if (< len cap)
      (begin
        (set! (array-ref slots len) entry)
        (CompilerSourceSpansEntryList slots (+ len 1)))
      (let
        [new-cap : i64
          (compiler-source-spans-entry-list-capacity-for (+ len 1))]
        [bigger : (__tl_dyn-array CompilerSourceSpansEntry)
          (__tl_make-array CompilerSourceSpansEntry new-cap)]
        (compiler-source-spans-entry-list-copy-array-range!
          (&mut bigger)
          (& slots)
          0
          len)
        (set! (array-ref bigger len) entry)
        (CompilerSourceSpansEntryList bigger (+ len 1))))))

(define (compiler-source-spans-instr-entry-list-copy-array-range!
  [dst : (&mut dst (__tl_dyn-array CompilerSourceSpansInstrEntry))]
  [src : (& src (__tl_dyn-array CompilerSourceSpansInstrEntry))]
  [index : i64]
  [count : i64]) : unit
  (for [i (iterator.range index count)]
    (set! (array-ref dst i) (array-ref src i))))

;; Bucket heads and links store slot + 1, leaving zero as the end marker.
;; Index word zero records the prefix installed in the shared backing array.
;; Small, local tables use the dense list alone.
;; Speculative inliner snapshots can still read a shorter prefix. Before an
;; append replaces a discarded suffix, unlink it in reverse insertion order.
(define (compiler-source-spans-instr-bucket
  [function : i64]
  [id : i64]
  [kind : i32]
  [next-base : i64]) : i64
  (let
    [mixed : u64 (+ (cast function : u64) (* 1000003 (cast id : u64)))]
    [mixed : u64 (+ (* 16777619 mixed) (cast kind : u64))]
    (+ 1 (bit-and (cast (bit-xor mixed (shr mixed 23)) : i64) (- next-base 2)))))

(define (compiler-source-spans-instr-index-link!
  [index : (&mut (__tl_dyn-array i64))]
  [entry : (& CompilerSourceSpansInstrEntry)]
  [next-base : i64]
  [slot : i64]) : unit
  (let
    [bucket : i64
      (compiler-source-spans-instr-bucket
        entry.function.value
        entry.id
        entry.kind
        next-base)]
    (set! (array-ref index (+ next-base slot)) (array-ref index bucket))
    (set! (array-ref index bucket) (+ slot 1))))

(define (compiler-source-spans-instr-entry-list-index
  [entries : CompilerSourceSpansInstrEntryList]) : CompilerSourceSpansInstrEntryList
  (let
    [cap : i64 (array-length entries.slots)]
    (if (or (< entries.len 32) (> (array-length entries.index) 0))
      entries
      (let
        [len : i64 entries.len]
        [slots : (__tl_dyn-array CompilerSourceSpansInstrEntry) entries.slots]
        [next-base : i64
          (+ 1 (* 2 (compiler-source-spans-entry-list-capacity-for cap)))]
        [index : (__tl_dyn-array i64) (__tl_make-array i64 (+ next-base cap))]
        (for [slot (iterator.range 0 len)]
          (compiler-source-spans-instr-index-link!
            (&mut index)
            (& (array-ref slots slot))
            next-base
            slot))
        (set! (array-ref index 0) len)
        (CompilerSourceSpansInstrEntryList slots len index entries.debug?)))))

(define (compiler-source-spans-index-instrs [spans : CompilerSourceSpans]) : CompilerSourceSpans
  (match spans
    [(Spans entries instructions count facts)
      (Spans
        entries
        (compiler-source-spans-instr-entry-list-index instructions)
        count
        facts)]))

(define (compiler-source-spans-instr-entry-list-append
  [entries : CompilerSourceSpansInstrEntryList]
  [entry : CompilerSourceSpansInstrEntry]) : CompilerSourceSpansInstrEntryList
  (let
    [slots : (__tl_dyn-array CompilerSourceSpansInstrEntry) entries.slots]
    [len : i64 entries.len]
    [cap : i64 (array-length slots)]
    [index : (__tl_dyn-array i64) entries.index]
    [indexed? : bool (> (array-length index) 0)]
    (if (< len cap)
      (begin
        (when
          indexed?
          (let
            [installed : i64 (array-ref index 0)]
            [next-base : i64 (- (array-length index) cap)]
            (while (> installed len)
              (-= installed 1)
              (let
                [old : (& slots CompilerSourceSpansInstrEntry)
                  (& (array-ref slots installed))]
                [bucket : i64
                  (compiler-source-spans-instr-bucket
                    old.function.value
                    old.id
                    old.kind
                    next-base)]
                (set!
                  (array-ref index bucket)
                  (array-ref index (+ next-base installed)))))
            (compiler-source-spans-instr-index-link!
              (&mut index)
              (& entry)
              next-base
              len)
            (set! (array-ref index 0) (+ len 1))))
        (set! (array-ref slots len) entry)
        (CompilerSourceSpansInstrEntryList slots (+ len 1) index entries.debug?))
      (let
        [new-cap : i64
          (compiler-source-spans-entry-list-capacity-for (+ len 1))]
        [bigger : (__tl_dyn-array CompilerSourceSpansInstrEntry)
          (__tl_make-array CompilerSourceSpansInstrEntry new-cap)]
        (compiler-source-spans-instr-entry-list-copy-array-range!
          (&mut bigger)
          (& slots)
          0
          len)
        (set! (array-ref bigger len) entry)
        (let
          [grown : CompilerSourceSpansInstrEntryList
            (compiler-source-spans-instr-entry-list-from-slots
              bigger
              (+ len 1)
              entries.debug?)]
          (if indexed?
            (compiler-source-spans-instr-entry-list-index grown)
            grown))))))

;; --- spans escape -----------------------------------------------------------
;;
;; Copy a spans table into whichever arena is current at the call so it can
;; outlive the arena that produced it. Both entry kinds are flat inline
;; records over POD fields -- an interned symbol id or instruction key, a path
;; id, and the four i32 line/column words of `AstSourceSpan` -- in the default
;; inline layout, so duplicating the two slot arrays leaves no pointer
;; back into the source arena. Only the live prefix is copied: an escaped table
;; is handed to consumers that clear or rebuild the instruction side, never to
;; one that appends onto the retained spare capacity.
(define (compiler-source-spans-entry-list-escape
  [entries : (& entries CompilerSourceSpansEntryList)]) : CompilerSourceSpansEntryList
  (let
    [copy : (__tl_dyn-array CompilerSourceSpansEntry)
      (__tl_make-array CompilerSourceSpansEntry entries.len)]
    (compiler-source-spans-entry-list-copy-array-range!
      (&mut copy)
      (& entries.slots)
      0
      entries.len)
    (CompilerSourceSpansEntryList copy entries.len)))

(define (compiler-source-spans-instr-entry-list-escape
  [entries : (& entries CompilerSourceSpansInstrEntryList)]) : CompilerSourceSpansInstrEntryList
  (let
    [copy : (__tl_dyn-array CompilerSourceSpansInstrEntry)
      (__tl_make-array CompilerSourceSpansInstrEntry entries.len)]
    (compiler-source-spans-instr-entry-list-copy-array-range!
      (&mut copy)
      (& entries.slots)
      0
      entries.len)
    (compiler-source-spans-instr-entry-list-from-slots
      copy
      entries.len
      entries.debug?)))

(define (compiler-source-spans-escape [spans : (& spans CompilerSourceSpans)]) : CompilerSourceSpans
  (match spans
    [(Spans entries instr-entries instr-count spmd)
      (Spans
        (compiler-source-spans-entry-list-escape entries)
        (compiler-source-spans-instr-entry-list-escape instr-entries)
        instr-count
        (compiler-spmd-decisions-escape spmd))]))

(define (compiler-source-spans-instr-entry-list-lookup-fields
  [entries : (& entries CompilerSourceSpansInstrEntryList)]
  [function : i64]
  [id : i64]
  [kind : i32]) : CompilerMaybeSourceLocation
  (let
    [next-base : i64
      (- (array-length entries.index) (array-length entries.slots))]
    [indexed? : bool (> (array-length entries.index) 0)]
    [slot : i64
      (if indexed?
        (-
          (array-ref
            entries.index
            (compiler-source-spans-instr-bucket function id kind next-base))
          1)
        (- entries.len 1))]
    (while (>= slot 0)
      (when
        (< slot entries.len)
        (let
          [entry : (& entries CompilerSourceSpansInstrEntry)
            (& (array-ref entries.slots slot))]
          (when
            (and
              (= entry.id id)
              (= entry.function.value function)
              (= entry.kind kind))
            (return
              (Some
                (CompilerSourceLocation
                  entry.path-id
                  (clone-ast-source-span (& entry.span))))))))
      (set!
        slot
        (if indexed?
          (- (array-ref entries.index (+ next-base slot)) 1)
          (- slot 1))))
    (No)))

(define (compiler-source-spans-instr-entry-list-lookup
  [entries : (& CompilerSourceSpansInstrEntryList)]
  [key : CompilerSourceSpansInstrKey]) : CompilerMaybeSourceLocation
  (match key
    [(Value function id)
      (compiler-source-spans-instr-entry-list-lookup-fields
        entries
        function.value
        id
        (compiler-source-spans-instr-kind-value))]
    [(Store function id)
      (compiler-source-spans-instr-entry-list-lookup-fields
        entries
        function.value
        id
        (compiler-source-spans-instr-kind-store))]
    [(Bounds function id)
      (compiler-source-spans-instr-entry-list-lookup-fields
        entries
        function.value
        id
        (compiler-source-spans-instr-kind-bounds))]))

;; Record `name -> span`. Function names are unique in lowered programs. The
;; dense list stores new entries at the end, and lookup scans newest-to-oldest,
;; so the most recently recorded binding wins without O(n^2) appends.
(define (compiler-source-spans-insert
  [spans : CompilerSourceSpans]
  [name : CompilerIrSymbolId]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (match spans
    [(Spans entries instr-entries instr-count spmd)
      (Spans
        (compiler-source-spans-entry-list-append
          entries
          (CompilerSourceSpansEntry name 0 span))
        instr-entries
        instr-count
        spmd)]))

(define (compiler-source-spans-insert-located
  [spans : CompilerSourceSpans]
  [name : CompilerIrSymbolId]
  [path-id : i64]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (match spans
    [(Spans entries instr-entries instr-count spmd)
      (Spans
        (compiler-source-spans-entry-list-append
          entries
          (CompilerSourceSpansEntry name path-id span))
        instr-entries
        instr-count
        spmd)]))

(define (compiler-source-spans-entry-array-lookup
  [slots : (& (__tl_dyn-array CompilerSourceSpansEntry))]
  [index : i64]
  [name : CompilerIrSymbolId]) : CompilerMaybeSourceSpan
  (if (< index 0)
    (No)
    (let
      [span-entry : CompilerSourceSpansEntry
        (array-ref
          (owned_view.compiler-owned-reference-shared-view slots)
          index)]
      [entry-name : CompilerIrSymbolId span-entry.name]
      [span : ast.AstSourceSpan span-entry.span]
      (if (compiler-ir-symbol-id-eq? entry-name name)
        (Some span)
        (compiler-source-spans-entry-array-lookup slots (- index 1) name)))))

(define (compiler-source-spans-entry-array-lookup-location
  [slots : (& (__tl_dyn-array CompilerSourceSpansEntry))]
  [index : i64]
  [name : CompilerIrSymbolId]) : CompilerMaybeSourceLocation
  (if (< index 0)
    (No)
    (let
      [span-entry : CompilerSourceSpansEntry
        (array-ref
          (owned_view.compiler-owned-reference-shared-view slots)
          index)]
      [entry-name : CompilerIrSymbolId span-entry.name]
      [path-id : i64 span-entry.path-id]
      [span : ast.AstSourceSpan span-entry.span]
      (if (compiler-ir-symbol-id-eq? entry-name name)
        (Some (CompilerSourceLocation path-id span))
        (compiler-source-spans-entry-array-lookup-location
          slots
          (- index 1)
          name)))))

(define (compiler-source-spans-entry-list-lookup
  [entries : (& CompilerSourceSpansEntryList)]
  [name : CompilerIrSymbolId]) : CompilerMaybeSourceSpan
  (compiler-source-spans-entry-array-lookup
    (& entries.slots)
    (- entries.len 1)
    name))

(define (compiler-source-spans-lookup-location
  [spans : (& CompilerSourceSpans)]
  [name : CompilerIrSymbolId]) : CompilerMaybeSourceLocation
  (match spans
    [(Spans entries _ _ spmd)
      (compiler-source-spans-entry-array-lookup-location
        (& entries.slots)
        (- entries.len 1)
        name)]))

(define (compiler-source-spans-lookup
  [spans : (& CompilerSourceSpans)]
  [name : CompilerIrSymbolId]) : CompilerMaybeSourceSpan
  (match spans
    [(Spans entries _ _ spmd)
      (compiler-source-spans-entry-list-lookup (& entries) name)]))

(define (compiler-source-spans-insert-instr-entry
  [spans : CompilerSourceSpans]
  [key : CompilerSourceSpansInstrKey]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (match spans
    [(Spans entries instr-entries instr-count spmd)
      (Spans
        entries
        (compiler-source-spans-instr-entry-list-append
          instr-entries
          (compiler-source-spans-instr-entry key 0 span))
        (+ instr-count 1)
        spmd)]))

(define (compiler-source-spans-insert-instr-entry-located
  [spans : CompilerSourceSpans]
  [key : CompilerSourceSpansInstrKey]
  [path-id : i64]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (match spans
    [(Spans entries instr-entries instr-count spmd)
      (Spans
        entries
        (compiler-source-spans-instr-entry-list-append
          instr-entries
          (compiler-source-spans-instr-entry key path-id span))
        (+ instr-count 1)
        spmd)]))

(define (compiler-source-spans-insert-instr
  [spans : CompilerSourceSpans]
  [function : CompilerIrSymbolId]
  [instr : (& CompilerIrInstr)]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (compiler-source-spans-insert-instr-unlocated spans function instr span))

(defenum CompilerSourceSpansMaybeInstrKey
  (No)
  (Some CompilerSourceSpansInstrKey))

;; An instruction's span key: its destination value, the name a Store writes, or
;; a BoundsCheck's success label. Other stores, control flow and C-ABI result
;; stores have none.
(define (compiler-source-spans-instr-key
  [function : CompilerIrSymbolId]
  [instr : (& CompilerIrInstr)]) : CompilerSourceSpansMaybeInstrKey
  (match instr
    [(Store name _ _) (Some (Store function name))]
    [(BoundsCheck _ _ ok-label) (Some (Bounds function ok-label))]
    [_
      (let
        [dst : i64 (compiler-ir-instr-dst instr)]
        (if (< dst 0)
          (No)
          (Some (Value function dst))))]))

(define (compiler-source-spans-insert-instr-unlocated
  [spans : CompilerSourceSpans]
  [function : CompilerIrSymbolId]
  [instr : (& CompilerIrInstr)]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (match (compiler-source-spans-instr-key function instr)
    [(No) spans]
    [(Some key) (compiler-source-spans-insert-instr-entry spans key span)]))

(define (compiler-source-spans-insert-instr-located
  [spans : CompilerSourceSpans]
  [function : CompilerIrSymbolId]
  [instr : (& CompilerIrInstr)]
  [path-id : i64]
  [span : ast.AstSourceSpan]) : CompilerSourceSpans
  (match (compiler-source-spans-instr-key function instr)
    [(No) spans]
    [(Some key)
      (compiler-source-spans-insert-instr-entry-located spans key path-id span)]))

;; --- bounds-check clone-suffix fallback -----------------------------------
;; A BoundsCheck carries no destination value, so its span is keyed by its
;; fresh ok-label. Every clone family in the optimizer that copies a KEPT
;; check must uniquify that label -- two blocks may not define the same
;; assembly symbol -- by APPENDING a suffix to the original spelling:
;;   `__bce_fast`    opt-bce-mb-fast-label / opt-bce-mb-clone-instr (the
;;                   multi-block bounds-check versioner's fast clone)
;;   `__licm_false`  opt-licm-unswitch-clone-label (the unswitched false clone)
;;   `__u<digits>`   opt-unroll-copy-suffix (unroll trip copies; the
;;                   single-block versioner clones its kept checks through the
;;                   same helper with copy 0, spelling `__u0`; unsigned-bound
;;                   narrowing shares that spelling for its entry check)
;; The copy then misses the span table and the backend silently degrades
;; `tl_oob_abort_at` (file:line:col plus index/length) to the bare
;; `tl_oob_abort`. A clone's kept check traps at exactly the source check its
;; original was lowered from, so stripping the suffix and retrying yields the
;; right span. The passes stack (a versioned clone can be unrolled), hence the
;; loop; a bounded fuel keeps a pathological user label from spinning.
(define (compiler-source-spans-label-suffix-len
  [text : (& text str)]
  [suffix : (& str)]) : i64
  (let
    [n : i64 (string.string-length text)]
    [m : i64 (string.string-length suffix)]
    (if (and (> n m) (string.is-string-prefix-at text suffix (- n m)))
      m
      0)))

(define (compiler-source-spans-label-digit-at?
  [text : (& text str)]
  [index : i64]) : bool
  (let
    [c : char (string.string-ref text index)]
    (and (>= c '0') (<= c '9'))))

;; Length of a trailing `__u<digits>` unroll-copy suffix, or 0.
(define (compiler-source-spans-label-unroll-suffix-len [text : (& text str)]) : i64
  (let
    [marker : String "__u"]
    [n : i64 (string.string-length text)]
    [digits : i64 n]
    (while (and
      (> digits 0)
      (compiler-source-spans-label-digit-at? text (- digits 1)))
      (-= digits 1))
    (if (or (= digits n) (< digits 4))
      0
      (if (string.is-string-prefix-at text (& marker) (- digits 3))
        (- n (- digits 3))
        0))))

;; Length of the one trailing clone suffix `text` carries, or 0.
(define (compiler-source-spans-bounds-clone-suffix-len [text : (& text str)]) : i64
  (let
    [fast-part : String "__bce_fast_part"]
    [fast-part-len : i64
      (compiler-source-spans-label-suffix-len text (& fast-part))]
    (if (> fast-part-len 0)
      fast-part-len
      (let
        [fast : String "__bce_fast"]
        [fast-len : i64 (compiler-source-spans-label-suffix-len text (& fast))]
        (if (> fast-len 0)
          fast-len
          (let
            [unswitch : String "__licm_false"]
            [unswitch-len : i64
              (compiler-source-spans-label-suffix-len text (& unswitch))]
            (if (> unswitch-len 0)
              unswitch-len
              (compiler-source-spans-label-unroll-suffix-len text))))))))

(define (compiler-source-spans-lookup-bounds-with-fuel
  [instr-entries : (& CompilerSourceSpansInstrEntryList)]
  [function : CompilerIrSymbolId]
  [ok-label : i64]
  [fuel : i64]) : CompilerMaybeSourceLocation
  (match (compiler-source-spans-instr-entry-list-lookup
    instr-entries
    (Bounds function ok-label))
    [(Some found) (Some found)]
    [(No)
      (if (<= fuel 0)
        (No)
        (let
          [text : String (compiler-ir-label-text ok-label)]
          [drop : i64 (compiler-source-spans-bounds-clone-suffix-len text)]
          (if (= drop 0)
            (No)
            (let
              [base : i64
                (compiler-ir-label-existing
                  (&
                    (string.substring
                      (& text)
                      0
                      (- (string.string-length (& text)) drop))))]
              (if (< base 0)
                (No)
                (compiler-source-spans-lookup-bounds-with-fuel
                  instr-entries
                  function
                  base
                  (- fuel 1)))))))]))

(define (compiler-source-spans-lookup-bounds
  [instr-entries : (& CompilerSourceSpansInstrEntryList)]
  [function : CompilerIrSymbolId]
  [ok-label : i64]) : CompilerMaybeSourceLocation
  ;; An empty table can never answer. Skip decoding clone-label suffixes.
  (if (= instr-entries.len 0)
    (No)
    (compiler-source-spans-lookup-bounds-with-fuel
      instr-entries
      function
      ok-label
      8)))

(define (compiler-source-spans-lookup-instr-location
  [spans : (& CompilerSourceSpans)]
  [function : CompilerIrSymbolId]
  [instr : (& CompilerIrInstr)]) : CompilerMaybeSourceLocation
  (match spans
    [(Spans _ instr-entries _ _)
      (if (= instr-entries.len 0)
        (No)
        (match instr
          [(BoundsCheck _ _ label)
            (compiler-source-spans-lookup-bounds
              (& instr-entries)
              function
              label)]
          [(Store name _ _)
            (compiler-source-spans-instr-entry-list-lookup-fields
              (& instr-entries)
              function.value
              name
              (compiler-source-spans-instr-kind-store))]
          [_
            (let
              [dst : i64 (compiler-ir-instr-dst instr)]
              (if (< dst 0)
                (No)
                (compiler-source-spans-instr-entry-list-lookup-fields
                  (& instr-entries)
                  function.value
                  dst
                  (compiler-source-spans-instr-kind-value))))]))]))

(define (compiler-source-spans-lookup-instr
  [spans : (& CompilerSourceSpans)]
  [function : CompilerIrSymbolId]
  [instr : (& CompilerIrInstr)]) : CompilerMaybeSourceSpan
  (compiler-maybe-source-location-span
    (compiler-source-spans-lookup-instr-location spans function instr)))

(define (compiler-source-spans-count [spans : (& CompilerSourceSpans)]) : i64
  (match spans
    [(Spans entries _ _ spmd) (compiler-source-spans-entry-list-count entries)]))

(define (compiler-source-spans-instr-count [spans : (& CompilerSourceSpans)]) : i64
  (match spans
    [(Spans _ _ instr-count _) instr-count]))

(define (compiler-source-spans-append-new
  [base : CompilerSourceSpans]
  [complete : (& complete CompilerSourceSpans)]) : CompilerSourceSpans
  (match base
    [(Spans base-entries base-instructions base-count base-facts)
      (let
        [entry-start : i64 base-entries.len]
        [instruction-start : i64 base-instructions.len]
        [decision-start : i64 base-facts.decisions.len]
        [frame-start : i64 base-facts.frames.len]
        [out : CompilerSourceSpans
          (Spans base-entries base-instructions base-count base-facts)]
        (match complete
          [(Spans entries instructions _ facts)
            (for [index (iterator.range entry-start entries.len)]
              (let
                [entry : (& complete CompilerSourceSpansEntry)
                  (& (array-ref entries.slots index))]
                (set!
                  out
                  (compiler-source-spans-insert-located
                    out
                    (CompilerIrSymbolId entry.name.value)
                    entry.path-id
                    (clone-ast-source-span (& entry.span))))))
            (for [index (iterator.range instruction-start instructions.len)]
              (let
                [entry : (& complete CompilerSourceSpansInstrEntry)
                  (& (array-ref instructions.slots index))]
                (set!
                  out
                  (compiler-source-spans-insert-instr-entry-located
                    out
                    (compiler-source-spans-instr-entry-key entry)
                    entry.path-id
                    (clone-ast-source-span (& entry.span))))))
            (set!
              out
              (match out
                [(Spans output-entries output-instructions output-count output)
                  (for [index
                    (iterator.range decision-start facts.decisions.len)]
                    (compiler-spmd-decision-list-append!
                      (&mut output.decisions)
                      (clone-compiler-spmd-decision
                        (& (array-ref facts.decisions.slots index)))))
                  (for [index (iterator.range frame-start facts.frames.len)]
                    (compiler-spmd-macro-frame-list-append!
                      (&mut output.frames)
                      (clone-compiler-spmd-macro-frame
                        (& (array-ref facts.frames.slots index)))))
                  (Spans output-entries output-instructions output-count output)]))])
        out)]))

(defenum CompilerIrSummary
  (Summary i64 i64 i64 i64 i64 i64 i64 i64 i64 i64 i64))

(define (compiler-ir-summary-globals [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary globals _ _ _ _ _ _ _ _ _ _) globals]))

(define (compiler-ir-summary-functions [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ functions _ _ _ _ _ _ _ _ _) functions]))

(define (compiler-ir-summary-externs [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ externs _ _ _ _ _ _ _ _) externs]))

(define (compiler-ir-summary-blocks [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ blocks _ _ _ _ _ _ _) blocks]))

(define (compiler-ir-summary-instructions [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ instructions _ _ _ _ _ _) instructions]))

(define (compiler-ir-summary-vars [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ _ vars _ _ _ _ _) vars]))

(define (compiler-ir-summary-empty-blocks [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ _ _ empty-blocks _ _ _ _) empty-blocks]))

(define (compiler-ir-summary-max-instructions-function
  [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ _ _ _ max-instructions-function _ _ _)
      max-instructions-function]))

(define (compiler-ir-summary-max-instructions-block
  [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ _ _ _ _ max-instructions-block _ _)
      max-instructions-block]))

(define (compiler-ir-summary-call-arg-entries [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ _ _ _ _ _ call-arg-entries _) call-arg-entries]))

(define (compiler-ir-summary-phi-input-entries [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary _ _ _ _ _ _ _ _ _ _ phi-input-entries) phi-input-entries]))

(define (compiler-ir-summary-score [summary : CompilerIrSummary]) : i64
  (match summary
    [(Summary globals functions externs blocks instructions vars _ _ _ _ _)
      (+
        globals
        (+
          (* functions 10)
          (+
            (* externs 100)
            (+ (* blocks 1000) (+ (* instructions 10000) (* vars 100000))))))]))

(define (compiler-ir-max-i64 [a : i64] [b : i64]) : i64
  (if (> a b)
    a
    b))

(define (compiler-ir-instr-call-arg-count [instr : (& CompilerIrInstr)]) : i64
  (match instr
    [(or (Call _ _ args _) (TailCall _ args _) (TailCallIndirect _ args _))
      (compiler-ir-call-args-count args)]
    [(CallIndirect payload) (compiler-ir-call-args-count (& payload.args))]
    [(CallIndirectC payload) (compiler-ir-call-args-count (& payload.args))]
    [(CallCAbiStoreResult payload)
      (compiler-ir-call-args-count (& payload.args))]
    [(CallIndirectCAbiStoreResult payload)
      (compiler-ir-call-args-count (& payload.args))]
    [(SpmdCall payload) (compiler-ir-spmd-call-arg-seq-count (& payload.args))]
    [_ 0]))

(define (compiler-ir-instr-phi-input-count [instr : (& CompilerIrInstr)]) : i64
  (match instr
    [(Phi _ inputs _) (compiler-ir-phi-input-seq-count inputs)]
    [_ 0]))

(define (compiler-ir-instr-seq-call-arg-count-from
  [slots : (& (__tl_dyn-array CompilerIrInstr))]
  [count : i64]
  [acc : i64]) : i64
  (for [index (iterator.range 0 count)]
    (set!
      acc
      (+ acc (compiler-ir-instr-call-arg-count (& (array-ref slots index))))))
  acc)

(define (compiler-ir-instr-seq-call-arg-count [instrs : (& CompilerIrInstrSeq)]) : i64
  (compiler-ir-instr-seq-call-arg-count-from (& instrs.slots) instrs.len 0))

(define (compiler-ir-instr-seq-phi-input-count-from
  [slots : (& (__tl_dyn-array CompilerIrInstr))]
  [count : i64]
  [acc : i64]) : i64
  (for [index (iterator.range 0 count)]
    (set!
      acc
      (+ acc (compiler-ir-instr-phi-input-count (& (array-ref slots index))))))
  acc)

(define (compiler-ir-instr-seq-phi-input-count
  [instrs : (& CompilerIrInstrSeq)]) : i64
  (compiler-ir-instr-seq-phi-input-count-from (& instrs.slots) instrs.len 0))

(define (compiler-ir-block-list-count [blocks : (& blocks CompilerIrBlockList)]) : i64
  (match blocks
    [(Array seq) seq.len]))

(define (compiler-ir-block-list-empty-count
  [blocks : (& blocks (Slice CompilerIrBlock))]) : i64
  (match blocks
    [(slice) 0]
    [(slice block & rest)
      (match block
        [(Block _ instrs)
          (+
            (if (= (compiler-ir-instr-seq-count instrs) 0)
              1
              0)
            (compiler-ir-block-list-empty-count rest))])]))

(define (compiler-ir-block-list-max-instruction-count
  [blocks : (& blocks (Slice CompilerIrBlock))]) : i64
  (match blocks
    [(slice) 0]
    [(slice block & rest)
      (match block
        [(Block _ instrs)
          (compiler-ir-max-i64
            (compiler-ir-instr-seq-count instrs)
            (compiler-ir-block-list-max-instruction-count rest))])]))

(define (compiler-ir-block-list-call-arg-count
  [blocks : (& blocks (Slice CompilerIrBlock))]) : i64
  (match blocks
    [(slice) 0]
    [(slice block & rest)
      (match block
        [(Block _ instrs)
          (+
            (compiler-ir-instr-seq-call-arg-count (& instrs))
            (compiler-ir-block-list-call-arg-count rest))])]))

(define (compiler-ir-block-list-phi-input-count
  [blocks : (& blocks (Slice CompilerIrBlock))]) : i64
  (match blocks
    [(slice) 0]
    [(slice block & rest)
      (match block
        [(Block _ instrs)
          (+
            (compiler-ir-instr-seq-phi-input-count (& instrs))
            (compiler-ir-block-list-phi-input-count rest))])]))

(define (compiler-ir-block-list-instruction-count
  [blocks : (& CompilerIrBlockList)]) : i64
  (match blocks
    [(Array seq)
      (let
        [count : i64 (compiler-ir-block-seq-count seq)]
        [total : i64 0]
        (for [index (iterator.range 0 count)]
          (match (compiler-ir-block-seq-borrow seq index)
            [(Block _ instrs) (+= total (compiler-ir-instr-seq-count instrs))]))
        total)]))

;; Result-slot ABI. A function with a nominal result slot returns that slot on
;; every path: the slot var itself, or the result of a call that received the
;; slot as its own hidden output and so returns it by the same rule. Callers
;; may therefore hand a callee any storage nothing else reads as its slot (a
;; fresh box, a fresh constructor field) and find the result there.
(define (compiler-ir-value-var-or [value : CompilerIrValue] [fallback : i64]) : i64
  (match value
    [(CompilerIrValue.Var id) id]
    [_ fallback]))

;; The var a call passes as its hidden output: the marked `Sret` argument, or
;; else the leading argument (a forwarded slot rides there unmarked, in the
;; hidden result position); -1 when that argument is not a var.
(define (compiler-ir-call-args-slot-var [args : CompilerIrCallArgs]) : i64
  (match args
    [(CompilerIrCallArgs.Nil) (- 0 1)]
    [(CompilerIrCallArgs.One a) (compiler-ir-value-var-or a (- 0 1))]
    [(CompilerIrCallArgs.Two (box pair))
      (compiler-ir-value-var-or pair.first (- 0 1))]
    [(CompilerIrCallArgs.Array values)
      (if (> (array-length values) 0)
        (compiler-ir-value-var-or
          (compiler-ir-array-shared-view values 0)
          (- 0 1))
        (- 0 1))]
    [(CompilerIrCallArgs.Sret values index)
      (if (and (>= index 0) (< index (array-length values)))
        (compiler-ir-value-var-or
          (compiler-ir-array-shared-view values index)
          (- 0 1))
        (- 0 1))]))

;; The var `instr` defines by a call that received `slot-var` as its hidden
;; output, or -1.
(define (compiler-ir-instr-slot-call-dst
  [instr : CompilerIrInstr]
  [slot-var : i64]) : i64
  (match instr
    [(CompilerIrInstr.Call dst _ args _)
      (if (= (compiler-ir-call-args-slot-var args) slot-var)
        dst
        (- 0 1))]
    [(CompilerIrInstr.CallIndirect (box payload))
      (if (= (compiler-ir-call-args-slot-var payload.args) slot-var)
        payload.dst
        (- 0 1))]
    [_ (- 0 1)]))

;; 1 when `instr` returns something other than the slot or a marked call
;; result, else 0.
(define (compiler-ir-instr-slot-return-violation
  [instr : CompilerIrInstr]
  [slot-var : i64]
  [marks : (& marks (__tl_dyn-array i64))]) : i64
  (match instr
    [(CompilerIrInstr.Return returned)
      (match returned
        [(CompilerIrMaybeValue.Some value)
          (let
            [id : i64 (compiler-ir-value-var-or value (- 0 1))]
            (if (or
              (= id slot-var)
              (and
                (>= id 0)
                (< id (array-length marks))
                (= (array-ref marks id) 1)))
              0
              1))]
        [(CompilerIrMaybeValue.No) 1])]
    [_ 0]))

;; Pass 1 marks the calls that received the slot; pass 2 counts the returns
;; that hand back anything else.
(define (compiler-ir-instr-seq-slot-scan
  [instrs : CompilerIrInstrSeq]
  [slot-var : i64]
  [marks : (&mut marks (__tl_dyn-array i64))]
  [check? : bool]) : i64
  (let
    [count : i64 (compiler-ir-instr-seq-count instrs)]
    [index : i64 0]
    [violations : i64 0]
    (while (< index count)
      (if check?
        (set!
          violations
          (+
            violations
            (compiler-ir-instr-slot-return-violation
              (compiler-ir-instr-seq-ref instrs index)
              slot-var
              marks)))
        (let
          [dst : i64
            (compiler-ir-instr-slot-call-dst
              (compiler-ir-instr-seq-ref instrs index)
              slot-var)]
          (if (and (>= dst 0) (< dst (array-length marks)))
            (set! (array-ref marks dst) 1)
            unit)))
      (set! index (+ index 1)))
    violations))

(define (compiler-ir-block-list-slot-scan
  [blocks : CompilerIrBlockList]
  [slot-var : i64]
  [marks : (&mut marks (__tl_dyn-array i64))]
  [check? : bool]) : i64
  (match blocks
    [(CompilerIrBlockList.Array seq)
      (let
        [count : i64 (compiler-ir-block-seq-count seq)]
        [total : i64 0]
        [index : i64 0]
        (while (< index count)
          (begin
            (match (compiler-ir-block-seq-ref seq index)
              [(CompilerIrBlock.Block _ instrs)
                (set!
                  total
                  (+
                    total
                    (compiler-ir-instr-seq-slot-scan
                      instrs
                      slot-var
                      marks
                      check?)))])
            (set! index (+ index 1))))
        total)]))

;; The number of return points of a function with result slot `slot-var` (and
;; `var-count` vars) that violate the result-slot ABI.
(define (compiler-ir-block-list-slot-return-violations
  [blocks : CompilerIrBlockList]
  [slot-var : i64]
  [var-count : i64]) : i64
  (let
    [marks : (__tl_dyn-array i64) (__tl_make-array i64 var-count)]
    [index : i64 0]
    (while (< index var-count)
      (set! (array-ref marks index) 0)
      (set! index (+ index 1)))
    (compiler-ir-block-list-slot-scan
      (compiler-ir-global-shared-view blocks)
      slot-var
      (&mut marks)
      false)
    (compiler-ir-block-list-slot-scan
      (compiler-ir-global-shared-view blocks)
      slot-var
      (&mut marks)
      true)))

(define (compiler-ir-function-block-count [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _) (compiler-ir-block-list-count blocks)]))

(define (compiler-ir-function-instruction-count [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _)
      (compiler-ir-block-list-instruction-count (& blocks))]))

(define (compiler-ir-function-empty-block-count [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _)
      (compiler-ir-block-list-empty-count (compiler-ir-block-list-view blocks))]))

(define (compiler-ir-function-max-instruction-count
  [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _)
      (compiler-ir-block-list-instruction-count (& blocks))]))

(define (compiler-ir-function-max-block-instruction-count
  [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _)
      (compiler-ir-block-list-max-instruction-count
        (compiler-ir-block-list-view blocks))]))

(define (compiler-ir-function-call-arg-count [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _)
      (compiler-ir-block-list-call-arg-count
        (compiler-ir-block-list-view blocks))]))

(define (compiler-ir-function-phi-input-count [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ _ blocks _ _)
      (compiler-ir-block-list-phi-input-count
        (compiler-ir-block-list-view blocks))]))

(define (compiler-ir-function-var-count [func : (& CompilerIrFunction)]) : i64
  (match func
    [(Function _ _ _ vars _ _ _) vars]))

(define (compiler-ir-function-seq-block-count
  [functions : (& CompilerIrFunctionSeq)]) : i64
  (let
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (+=
        acc
        (compiler-ir-function-block-count (& (array-ref functions.slots index)))))
    acc))

(define (compiler-ir-function-seq-instruction-count
  [functions : CompilerIrFunctionSeq]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (+=
        acc
        (compiler-ir-function-instruction-count (& (array-ref slots index)))))
    acc))

(define (compiler-ir-function-seq-empty-block-count
  [functions : (& functions CompilerIrFunctionSeq)]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (+=
        acc
        (compiler-ir-function-empty-block-count (& (array-ref slots index)))))
    acc))

(define (compiler-ir-function-seq-max-instruction-count
  [functions : (& functions CompilerIrFunctionSeq)]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (set!
        acc
        (compiler-ir-max-i64
          acc
          (compiler-ir-function-max-instruction-count
            (& (array-ref slots index))))))
    acc))

(define (compiler-ir-function-seq-max-block-instruction-count
  [functions : (& functions CompilerIrFunctionSeq)]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (set!
        acc
        (compiler-ir-max-i64
          acc
          (compiler-ir-function-max-block-instruction-count
            (& (array-ref slots index))))))
    acc))

(define (compiler-ir-function-seq-call-arg-count
  [functions : (& functions CompilerIrFunctionSeq)]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (+= acc (compiler-ir-function-call-arg-count (& (array-ref slots index)))))
    acc))

(define (compiler-ir-function-seq-phi-input-count
  [functions : CompilerIrFunctionSeq]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (+=
        acc
        (compiler-ir-function-phi-input-count (& (array-ref slots index)))))
    acc))

(define (compiler-ir-function-seq-var-count [functions : CompilerIrFunctionSeq]) : i64
  (let
    [slots : (__tl_dyn-array CompilerIrFunction) functions.slots]
    [count : i64 functions.len]
    [acc : i64 0]
    (for [index (iterator.range 0 count)]
      (+= acc (compiler-ir-function-var-count (& (array-ref slots index)))))
    acc))

(define (compiler-ir-program-summary [program : (& CompilerIrProgram)]) : CompilerIrSummary
  (match (owned_view.compiler-owned-reference-shared-view program)
    [(Program globals functions externs _authority)
      (Summary
        (compiler-ir-global-seq-count globals)
        (compiler-ir-function-seq-count functions)
        (compiler-ir-extern-seq-count externs)
        (compiler-ir-function-seq-block-count functions)
        (compiler-ir-function-seq-instruction-count
          (compiler-ir-global-shared-view functions))
        (compiler-ir-function-seq-var-count
          (compiler-ir-global-shared-view functions))
        (compiler-ir-function-seq-empty-block-count functions)
        (compiler-ir-function-seq-max-instruction-count functions)
        (compiler-ir-function-seq-max-block-instruction-count functions)
        (compiler-ir-function-seq-call-arg-count functions)
        (compiler-ir-function-seq-phi-input-count functions))]))

(define (compiler-ir-type-list-name-at
  [type-segment-bases : i64]
  [types : (& types ast.AstTypeList)]
  [index : i64]) : String
  (if (>= index (ast.ast-type-list-len types))
    ""
    (str_cat.str-cat
      " "
      (compiler-ir-type-name
        type-segment-bases
        (&
          (ast.ast-type-segment-bases-get
            type-segment-bases
            (ast.ast-type-list-get types index (ast.ast-type-id-fallback)))))
      (compiler-ir-type-list-name-at type-segment-bases types (+ index 1)))))

(define (compiler-ir-type-list-name
  [type-segment-bases : i64]
  [types : (& ast.AstTypeList)]) : String
  (compiler-ir-type-list-name-at type-segment-bases types 0))

(define (compiler-ir-type-name
  [type-segment-bases : i64]
  [ty : (& ast.AstType)]) : String
  (match ty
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
    [(Unit) "unit"]
    [(Never) "never"]
    [(Expr) "Expr"]
    [(ExprList) "ExprList"]
    [(Func args ret)
      (str_cat.str-cat
        "(->"
        (compiler-ir-type-list-name type-segment-bases (& (deref args)))
        " "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases ret)))
        ")")]
    [(CFunc signature mode)
      (str_cat.str-cat
        "(CFunc "
        (ast.ast-c-function-mode-name mode)
        " "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases signature)))
        ")")]
    [(Tuple elems)
      (str_cat.str-cat
        "(Tuple"
        (compiler-ir-type-list-name type-segment-bases (& (deref elems)))
        ")")]
    [(Array elem count)
      (str_cat.str-cat
        "(Array "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        " "
        (string.int->string count)
        ")")]
    [(DynArray elem)
      (str_cat.str-cat
        "(__tl_dyn-array "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(Slice elem)
      (str_cat.str-cat
        "(Slice "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(Box elem)
      (str_cat.str-cat
        "(Box "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(Region region inner)
      (str_cat.str-cat
        "(in "
        (compiler-ir-syntax-name-render
          (cis.InternStructuralSessionHandle 0)
          region)
        " "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(Invalidate lifetime inner)
      (str_cat.str-cat
        "(:invalidate "
        (compiler-ir-syntax-name-render
          (cis.InternStructuralSessionHandle 0)
          lifetime)
        " "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(Ref region inner)
      (str_cat.str-cat
        "(& "
        (compiler-ir-syntax-name-render
          (cis.InternStructuralSessionHandle 0)
          region)
        " "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(MutRef region inner)
      (str_cat.str-cat
        "(&mut "
        (compiler-ir-syntax-name-render
          (cis.InternStructuralSessionHandle 0)
          region)
        " "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases inner)))
        ")")]
    [(or (Enum name) (Struct name)) (ast.ast-nominal-name-id-display name)]
    [(or (EnumArgs name lifetimes) (StructArgs name lifetimes))
      (compiler-ir-nominal-lifetime-render
        (cis.InternStructuralSessionHandle 0)
        (ast.ast-nominal-name-id-display name)
        (& (deref lifetimes)))]
    [(Var name)
      (str_cat.str-cat
        "'"
        (compiler-ir-syntax-name-render
          (cis.InternStructuralSessionHandle 0)
          name)
        "'")]
    [(VarArgs name lifetimes)
      (compiler-ir-nominal-lifetime-render
        (cis.InternStructuralSessionHandle 0)
        (compiler-ir-syntax-name-render
          (cis.InternStructuralSessionHandle 0)
          name)
        (& (deref lifetimes)))]
    [(Ptr elem)
      (str_cat.str-cat
        "(Ptr "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]
    [(MutPtr elem)
      (str_cat.str-cat
        "(MutPtr "
        (compiler-ir-type-name
          type-segment-bases
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))
        ")")]))

(define (compiler-ir-binop-name [op : (& CompilerIrBinOp)]) : String
  (match op
    [(Add) "add"]
    [(Sub) "sub"]
    [(Mul) "mul"]
    [(Div) "div"]
    [(Mod) "mod"]
    [(SafeDiv) "safe_div"]
    [(SafeMod) "safe_mod"]
    [(Eq) "eq"]
    [(Ne) "ne"]
    [(Lt) "lt"]
    [(Le) "le"]
    [(Gt) "gt"]
    [(Ge) "ge"]
    [(BitTestEq) "bit_test_eq"]
    [(BitTestNe) "bit_test_ne"]
    [(And) "and"]
    [(Or) "or"]
    [(BitAnd) "bitand"]
    [(BitOr) "bitor"]
    [(BitXor) "bitxor"]
    [(or (ShlI8) (ShlI16) (ShlI32) (ShlI64) (ShlU8) (ShlU16) (ShlU32) (ShlU64)
         (ShlOther))
      "shl"]
    [(or (ShrI8) (ShrI16) (ShrI32) (ShrI64) (ShrU8) (ShrU16) (ShrU32) (ShrU64)
         (ShrOther))
      "shr"]
    [(Rotr) "rotr"]))

(defstruct CompilerIrRepresentationVarTypes
  (present (__tl_dyn-array i64))
  (items (__tl_dyn-array ast.AstType)))

(define (compiler-ir-representation-name-prefix?
  [name : (& str)]
  [prefix : String]) : bool
  (let
    [prefix-len : i64 (string.string-length prefix)]
    (and
      (>= (string.string-length name) prefix-len)
      (string.eq (string.substring name 0 prefix-len) prefix))))

;; The physical group spelling is an IR-owned capability produced by lowering,
;; never a user-name convention. The encoded mask is two bits because all
;; currently lowered nominal register groups contain exactly two machine words.
(define (compiler-ir-representation-abi-group-mask-from-name [name : String]) : i64
  (let
    [prefix : String "__tl_internal_abi_group_m"]
    [prefix-len : i64 (string.string-length prefix)]
    (if (not (compiler-ir-representation-name-prefix? (& name) prefix))
      -1
      (let
        [n : i64 (string.string-length name)]
        [delimiter : i64 (+ prefix-len 2)]
        (if (or
          (>= (+ prefix-len 2) n)
          (not (= (cast (string.string-ref name (+ prefix-len 1)) : i64) 95))
          (not (= (cast (string.string-ref name delimiter) : i64) 95))
          (>= (+ delimiter 1) n))
          -1
          (let
            [digit : i64 (cast (string.string-ref name prefix-len) : i64)]
            (if (and (>= digit 48) (<= digit 51))
              (- digit 48)
              -1)))))))

(define (compiler-ir-representation-owned-aggregate-name
  [type-segment-bases : i64]
  [ty : (& ast.AstType)]) : i64
  (match ty
    [(or (Struct name) (StructArgs name _))
      (if (compiler-ir-symbol-owned? name)
        name
        -1)]
    [(or (Region _ inner) (Invalidate _ inner))
      (compiler-ir-representation-owned-aggregate-name
        type-segment-bases
        (& (ast.ast-type-segment-bases-get type-segment-bases inner)))]
    [_ -1]))

(define (compiler-ir-representation-abi-group-mask
  [type-segment-bases : i64]
  [ty : (& ast.AstType)]) : i64
  (let
    [name : i64
      (compiler-ir-representation-owned-aggregate-name type-segment-bases ty)]
    (if (< name 0)
      -1
      (compiler-ir-representation-abi-group-mask-from-name
        (compiler-ir-symbol-text name)))))

(define (compiler-ir-representation-internal-transport?
  [type-segment-bases : i64]
  [ty : (& ast.AstType)]) : bool
  (let
    [name : i64
      (compiler-ir-representation-owned-aggregate-name type-segment-bases ty)]
    (and
      (>= name 0)
      (compiler-ir-representation-name-prefix?
        (& (compiler-ir-symbol-text name))
        "__tl_internal_abi_"))))

(define (compiler-ir-representation-index-merge-group
  [index : CompilerIrRepresentationIndex]
  [key : i64]
  [word-count : i64]
  [class-mask : i64]) : CompilerIrRepresentationIndex
  (let
    ;; Views: the maps are updated in place and `index` is returned whole.
    [counts : ir_i64_i64_map.Map
      (owned_view.compiler-owned-shared-view index.word-counts)]
    [masks : ir_i64_i64_map.Map
      (owned_view.compiler-owned-shared-view index.class-masks)]
    (if (< word-count 2)
      (begin
        ;; A malformed group is explicit unresolved evidence, not a one-word
        ;; proof. Preserve any prior conflict and fail closed deterministically.
        (ir_i64_i64_map.insert-ref! (&mut counts) key 0)
        (ir_i64_i64_map.insert-ref! (&mut masks) key 0)
        (CompilerIrRepresentationIndex
          counts
          masks
          index.stable-word-masks
          index.header-word-masks
          index.header-free-word-masks
          index.return-storage))
      (match (ir_i64_i64_map.get (& counts) key)
        [(LookupMissing)
          (ir_i64_i64_map.insert-ref! (&mut counts) key word-count)
          (ir_i64_i64_map.insert-ref! (&mut masks) key class-mask)
          (CompilerIrRepresentationIndex
            counts
            masks
            index.stable-word-masks
            index.header-word-masks
            index.header-free-word-masks
            index.return-storage)]
        [(LookupFound found-count)
          (match (ir_i64_i64_map.get (& masks) key)
            [(LookupFound found-mask)
              (if (and (= found-count word-count) (= found-mask class-mask))
                index
                (begin
                  (ir_i64_i64_map.insert-ref! (&mut counts) key 0)
                  (ir_i64_i64_map.insert-ref! (&mut masks) key 0)
                  (CompilerIrRepresentationIndex
                    counts
                    masks
                    index.stable-word-masks
                    index.header-word-masks
                    index.header-free-word-masks
                    index.return-storage)))]
            [(LookupMissing)
              (ir_i64_i64_map.insert-ref! (&mut counts) key 0)
              (ir_i64_i64_map.insert-ref! (&mut masks) key 0)
              (CompilerIrRepresentationIndex
                counts
                masks
                index.stable-word-masks
                index.header-word-masks
                index.header-free-word-masks
                index.return-storage)])]))))

(define (compiler-ir-representation-index-merge-one-word
  [index : CompilerIrRepresentationIndex]
  [key : i64]) : CompilerIrRepresentationIndex
  (if (ir_i64_i64_map.contains? (& index.word-counts) key)
    index
    (let
      [counts : ir_i64_i64_map.Map index.word-counts]
      (ir_i64_i64_map.insert-ref! (&mut counts) key 1)
      (CompilerIrRepresentationIndex
        counts
        index.class-masks
        index.stable-word-masks
        index.header-word-masks
        index.header-free-word-masks
        index.return-storage))))

(define (compiler-ir-representation-var-type-set!
  [types : (& types CompilerIrRepresentationVarTypes)]
  [var : i64]
  [ty : ast.AstType]) : unit
  (unless
    (or (< var 0) (>= var (array-length types.present)))
    (owned_view.compiler-owned-cell-set! types.present var 1)
    (owned_view.compiler-owned-cell-set! types.items var ty)))

(define (compiler-ir-representation-param-types!
  [params : (& CompilerIrParamSeq)]
  [types : (& types CompilerIrRepresentationVarTypes)]) : unit
  (for [position (iterator.range 0 params.len)]
    (match (compiler-ir-param-seq-ref params position)
      [(Param _ ty var) (compiler-ir-representation-var-type-set! types var ty)])))

(define (compiler-ir-representation-instr-def-type!
  [instr : (& CompilerIrInstr)]
  [types : (& types CompilerIrRepresentationVarTypes)]) : unit
  (match instr
    ;; The index does not type indirect-call results or a scalar Select.
    [(or (CallIndirect _) (CallIndirectC _) (Select _)) unit]
    [_
      (match (compiler-ir-instr-dst-type
        (owned_view.compiler-owned-reference-shared-view instr))
        [(No) unit]
        [(Some ty)
          (compiler-ir-representation-var-type-set!
            types
            (compiler-ir-instr-dst instr)
            ty)])]))

(define (compiler-ir-representation-instr-types!
  [instrs : (& CompilerIrInstrSeq)]
  [types : (& types CompilerIrRepresentationVarTypes)]) : unit
  (for [i (iterator.range 0 (compiler-ir-instr-seq-count instrs))]
    (compiler-ir-representation-instr-def-type!
      (compiler-ir-instr-seq-borrow instrs i)
      types)))

(define (compiler-ir-representation-block-types!
  [blocks : (& CompilerIrBlockList)]
  [types : (& types CompilerIrRepresentationVarTypes)]) : unit
  (match blocks
    [(Array seq)
      (for [i (iterator.range 0 (compiler-ir-block-seq-count seq))]
        (match (compiler-ir-block-seq-ref seq i)
          [(Block _ instrs)
            (compiler-ir-representation-instr-types! instrs types)]))]))

(define (compiler-ir-representation-function-var-types
  [func : (& CompilerIrFunction)]) : CompilerIrRepresentationVarTypes
  (match func
    [(Function _ params _ vars blocks _ _)
      (let
        [types : CompilerIrRepresentationVarTypes
          (CompilerIrRepresentationVarTypes
            (__tl_make-array i64 vars)
            (__tl_make-array ast.AstType vars))]
        (compiler-ir-representation-param-types! (& params) types)
        (compiler-ir-representation-block-types! (& blocks) types)
        types)]))

(define (compiler-ir-representation-float-type? [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (F64) (F32)) true]
    [_ false]))

(define (compiler-ir-representation-pack-word-sse?
  [types : (& CompilerIrRepresentationVarTypes)]
  [value : (& CompilerIrValue)]) : bool
  (match value
    [(F64 _) true]
    [(Var var)
      (and
        (>= var 0)
        (< var (array-length types.present))
        (not (= (array-ref types.present var) 0))
        (compiler-ir-representation-float-type? (& (array-ref types.items var))))]
    [_ false]))

(define (compiler-ir-representation-pack-class-mask
  [types : (& CompilerIrRepresentationVarTypes)]
  [words : (& CompilerIrValueSeq)]
  [position : i64]
  [mask : i64]) : i64
  (if (>= position words.len)
    mask
    (compiler-ir-representation-pack-class-mask
      types
      words
      (+ position 1)
      (if (compiler-ir-representation-pack-word-sse?
        types
        (compiler-ir-value-seq-borrow words position))
        (bit-or
          mask
          (if (= position 0)
            1
            2))
        mask))))

(define (compiler-ir-representation-merge-group-type
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [ty : (& ast.AstType)]
  [word-count : i64]
  [class-mask : i64]) : CompilerIrRepresentationIndex
  (match (ast.ast-aggregate-type-key type-segment-bases ty)
    [(Some key)
      (compiler-ir-representation-index-merge-group
        index
        key
        word-count
        class-mask)]
    [(None) index]))

(define (compiler-ir-representation-collect-signature-type
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [ty : (& ast.AstType)]) : CompilerIrRepresentationIndex
  (let
    [mask : i64
      (compiler-ir-representation-abi-group-mask type-segment-bases ty)]
    (if (< mask 0)
      index
      (compiler-ir-representation-merge-group-type
        type-segment-bases
        index
        ty
        2
        mask))))

(define (compiler-ir-representation-collect-signature-params-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [params : (& CompilerIrParamSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position params.len)
    index
    (match (compiler-ir-param-seq-borrow params position)
      [(Param _ ty _)
        (compiler-ir-representation-collect-signature-params-from
          type-segment-bases
          (compiler-ir-representation-collect-signature-type
            type-segment-bases
            index
            (& ty))
          params
          (+ position 1))])))

(define (compiler-ir-representation-collect-signature-params
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [params : (& CompilerIrParamSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-signature-params-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    params
    0))

(define (compiler-ir-representation-collect-group-instrs-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [types : CompilerIrRepresentationVarTypes]
  [instrs : (& CompilerIrInstrSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-instr-seq-count instrs))
    index
    (match (compiler-ir-instr-seq-ref instrs position)
      [(Pack _ words ty)
        (compiler-ir-representation-collect-group-instrs-from
          type-segment-bases
          (compiler-ir-representation-merge-group-type
            type-segment-bases
            index
            (& ty)
            (compiler-ir-value-seq-count words)
            (compiler-ir-representation-pack-class-mask (& types) (& words) 0 0))
          types
          instrs
          (+ position 1))]
      [_
        (compiler-ir-representation-collect-group-instrs-from
          type-segment-bases
          index
          types
          instrs
          (+ position 1))])))

(define (compiler-ir-representation-collect-group-instrs
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [types : (& CompilerIrRepresentationVarTypes)]
  [instrs : (& CompilerIrInstrSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-group-instrs-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    (owned_view.compiler-owned-reference-shared-view types)
    instrs
    0))

(define (compiler-ir-representation-collect-group-block-seq-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [types : CompilerIrRepresentationVarTypes]
  [blocks : (& CompilerIrBlockSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-block-seq-count blocks))
    index
    (match (compiler-ir-block-seq-ref blocks position)
      [(Block _ instrs)
        (compiler-ir-representation-collect-group-block-seq-from
          type-segment-bases
          (compiler-ir-representation-collect-group-instrs
            type-segment-bases
            (& index)
            (& types)
            (& instrs))
          types
          blocks
          (+ position 1))])))

(define (compiler-ir-representation-collect-group-blocks
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [types : (& CompilerIrRepresentationVarTypes)]
  [blocks : (& CompilerIrBlockList)]) : CompilerIrRepresentationIndex
  (match (owned_view.compiler-owned-reference-shared-view blocks)
    [(Array seq)
      (compiler-ir-representation-collect-group-block-seq-from
        type-segment-bases
        (owned_view.compiler-owned-reference-shared-view index)
        (owned_view.compiler-owned-reference-shared-view types)
        seq
        0)]))

(define (compiler-ir-representation-collect-group-function
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [func : (& CompilerIrFunction)]) : CompilerIrRepresentationIndex
  (match func
    [(Function _ params ret-ty _ blocks _ _)
      (let
        [types : CompilerIrRepresentationVarTypes
          (compiler-ir-representation-function-var-types func)]
        (compiler-ir-representation-collect-group-blocks
          type-segment-bases
          (&
            (compiler-ir-representation-collect-signature-type
              type-segment-bases
              (compiler-ir-representation-collect-signature-params
                type-segment-bases
                index
                (& params))
              (& ret-ty)))
          (& types)
          (& blocks)))]))

(define (compiler-ir-representation-collect-group-function-seq-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [functions : (& CompilerIrFunctionSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-function-seq-count functions))
    index
    (compiler-ir-representation-collect-group-function-seq-from
      type-segment-bases
      (compiler-ir-representation-collect-group-function
        type-segment-bases
        (& index)
        (& (array-ref functions.slots position)))
      functions
      (+ position 1))))

(define (compiler-ir-representation-collect-group-functions
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [functions : (& CompilerIrFunctionSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-group-function-seq-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    functions
    0))

(define (compiler-ir-representation-collect-one-type-list-from
  [type-segment-bases : i64]
  [require-layout : bool]
  [index : CompilerIrRepresentationIndex]
  [types : (& ast.AstTypeList)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position types.len)
    index
    (compiler-ir-representation-collect-one-type-list-from
      type-segment-bases
      require-layout
      (compiler-ir-representation-collect-one-type
        type-segment-bases
        require-layout
        (& index)
        (&
          (ast.ast-type-segment-bases-get
            type-segment-bases
            (array-ref types.slots position))))
      types
      (+ position 1))))

(define (compiler-ir-representation-collect-one-type-list
  [type-segment-bases : i64]
  [require-layout : bool]
  [index : (& CompilerIrRepresentationIndex)]
  [types : (& ast.AstTypeList)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-one-type-list-from
    type-segment-bases
    require-layout
    (owned_view.compiler-owned-reference-shared-view index)
    types
    0))

;; Collecting is idempotent: a second walk of the same type under the same
;; require-layout merges nothing new, and a tuple's own walk is its items'
;; walks. An item equal to its previous sibling is skipped (`(Tuple t t)`
;; reaches `t` twice). Past `compiler-ir-representation-tuple-walk-budget`
;; tuple visits, `walked` records each visited tuple id, so any tuple DAG costs
;; its distinct tuples, not its paths, and a small tuple allocates nothing.
(define compiler-ir-representation-tuple-walk-budget : i64
  64)

(define (compiler-ir-representation-collect-one-tuple-items
  [type-segment-bases : i64]
  [walked : (&mut walked ir_i64_i64_map.Map)]
  [visits : (&mut visits i64)]
  [require-layout : bool]
  [index : CompilerIrRepresentationIndex]
  [types : (& ast.AstTypeList)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position types.len)
    index
    (let
      [id : i64 (array-ref types.slots position)]
      [next : CompilerIrRepresentationIndex
        (if (or
          (and (> position 0) (= id (array-ref types.slots (- position 1))))
          (ir_i64_i64_map.contains? (& walked) id))
          index
          (match (ast.ast-type-segment-bases-get type-segment-bases id)
            [(Tuple items)
              (if (<
                (deref visits)
                compiler-ir-representation-tuple-walk-budget)
                (set! (deref visits) (+ (deref visits) 1))
                (ir_i64_i64_map.insert-ref! walked id 1))
              (compiler-ir-representation-collect-one-tuple-items
                type-segment-bases
                walked
                visits
                require-layout
                index
                (& (deref items))
                0)]
            [_
              (compiler-ir-representation-collect-one-type
                type-segment-bases
                require-layout
                (& index)
                (& (ast.ast-type-segment-bases-get type-segment-bases id)))]))]
      (compiler-ir-representation-collect-one-tuple-items
        type-segment-bases
        walked
        visits
        require-layout
        next
        types
        (+ position 1)))))

(define (compiler-ir-representation-collect-one-type
  [type-segment-bases : i64]
  [require-layout : bool]
  [index : (& CompilerIrRepresentationIndex)]
  [ty : (& ast.AstType)]) : CompilerIrRepresentationIndex
  (let
    [snapshot : CompilerIrRepresentationIndex
      (owned_view.compiler-owned-reference-shared-view index)]
    [with-nominal : CompilerIrRepresentationIndex
      (match (ast.ast-aggregate-type-key type-segment-bases ty)
        [(Some key)
          (if (compiler-ir-representation-internal-transport?
            type-segment-bases
            ty)
            (compiler-ir-representation-collect-signature-type
              type-segment-bases
              snapshot
              ty)
            (if (and
              require-layout
              (not (ir_i64_i64_map.contains? (& index.word-counts) key)))
              (compiler-ir-representation-index-merge-group snapshot key 0 0)
              (compiler-ir-representation-index-merge-one-word snapshot key)))]
        [(None) snapshot])]
    (match ty
      [(Func args ret)
        (compiler-ir-representation-collect-one-type
          type-segment-bases
          require-layout
          (&
            (compiler-ir-representation-collect-one-type-list
              type-segment-bases
              require-layout
              (& with-nominal)
              (& (deref args))))
          (& (ast.ast-type-segment-bases-get type-segment-bases ret)))]
      [(Tuple items)
        (let
          [walked : ir_i64_i64_map.Map (compiler-ir-type-memo-empty)]
          [visits : i64 0]
          (compiler-ir-representation-collect-one-tuple-items
            type-segment-bases
            (&mut walked)
            (&mut visits)
            require-layout
            with-nominal
            (& (deref items))
            0))]
      [(or (Region _ elem) (Invalidate _ elem))
        (compiler-ir-representation-collect-one-type
          type-segment-bases
          require-layout
          (& with-nominal)
          (& (ast.ast-type-segment-bases-get type-segment-bases elem)))]
      [(or (Array elem _) (DynArray elem) (Box elem) (Ref _ elem)
           (MutRef _ elem) (Ptr elem) (MutPtr elem))
        ;; A referent is not passed by value. The ordinary evidence pass can
        ;; visit it only after all required extern layouts are protected.
        (if require-layout
          with-nominal
          (compiler-ir-representation-collect-one-type
            type-segment-bases
            false
            (& with-nominal)
            (& (ast.ast-type-segment-bases-get type-segment-bases elem))))]
      [_ with-nominal])))

(define (compiler-ir-representation-collect-one-param-seq-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [params : (& CompilerIrParamSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position params.len)
    index
    (match (compiler-ir-param-seq-borrow params position)
      [(Param _ ty _)
        (compiler-ir-representation-collect-one-param-seq-from
          type-segment-bases
          (compiler-ir-representation-collect-one-type
            type-segment-bases
            false
            (& index)
            (& ty))
          params
          (+ position 1))])))

(define (compiler-ir-representation-collect-one-param-seq
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [params : (& CompilerIrParamSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-one-param-seq-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    params
    0))

(define (compiler-ir-representation-collect-one-instr
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [instr : (& CompilerIrInstr)]) : CompilerIrRepresentationIndex
  (match instr
    [(or (Mov _ _ ty) (Alloc _ ty) (Gep _ _ _ ty) (Load _ _ ty)
         (StoreOwned _ _ ty) (StorePtr _ _ ty) (BinOp _ _ _ _ ty)
         (UnOp _ _ _ ty) (Splat _ _ _ ty) (VectorReduce _ _ _ _ ty)
         (VectorLoad _ _ _ _ ty) (Call _ _ _ ty) (TailCall _ _ ty)
         (Store _ _ ty) (Phi _ _ ty) (Pack _ _ ty) (Word _ _ _ ty)
         (TailCallIndirect _ _ ty))
      (compiler-ir-representation-collect-one-type
        type-segment-bases
        false
        (& index)
        (& ty))]
    [(CallIndirect payload)
      (compiler-ir-representation-collect-one-type
        type-segment-bases
        false
        (& index)
        (& payload.ty))]
    [(CallIndirectC payload)
      (compiler-ir-representation-collect-one-type
        type-segment-bases
        false
        (& index)
        (& payload.ty))]
    [(or (Cast _ _ from-ty to-ty) (Bitcast _ _ from-ty to-ty))
      (compiler-ir-representation-collect-one-type
        type-segment-bases
        false
        (&
          (compiler-ir-representation-collect-one-type
            type-segment-bases
            false
            (& index)
            (& from-ty)))
        (& to-ty))]
    [_ index]))

(define (compiler-ir-representation-collect-one-instrs-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [instrs : CompilerIrInstrSeq]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-instr-seq-count instrs))
    index
    (compiler-ir-representation-collect-one-instrs-from
      type-segment-bases
      (compiler-ir-representation-collect-one-instr
        type-segment-bases
        index
        (compiler-ir-instr-seq-borrow instrs position))
      instrs
      (+ position 1))))

(define (compiler-ir-representation-collect-one-instrs
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [instrs : (& CompilerIrInstrSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-one-instrs-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    (owned_view.compiler-owned-reference-shared-view instrs)
    0))

(define (compiler-ir-representation-collect-one-block-seq-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [blocks : (& CompilerIrBlockSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-block-seq-count blocks))
    index
    (match (compiler-ir-block-seq-ref blocks position)
      [(Block _ instrs)
        (compiler-ir-representation-collect-one-block-seq-from
          type-segment-bases
          (compiler-ir-representation-collect-one-instrs
            type-segment-bases
            (& index)
            (& instrs))
          blocks
          (+ position 1))])))

(define (compiler-ir-representation-collect-one-blocks
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [blocks : (& CompilerIrBlockList)]) : CompilerIrRepresentationIndex
  (match (owned_view.compiler-owned-reference-shared-view blocks)
    [(Array seq)
      (compiler-ir-representation-collect-one-block-seq-from
        type-segment-bases
        (owned_view.compiler-owned-reference-shared-view index)
        seq
        0)]))

(define (compiler-ir-representation-collect-one-function
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [func : (& CompilerIrFunction)]) : CompilerIrRepresentationIndex
  (match func
    [(Function _ params ret-ty _ blocks _ _)
      (compiler-ir-representation-collect-one-blocks
        type-segment-bases
        (&
          (compiler-ir-representation-collect-one-type
            type-segment-bases
            false
            (&
              (compiler-ir-representation-collect-one-param-seq
                type-segment-bases
                index
                (& params)))
            (& ret-ty)))
        (& blocks))]))

(define (compiler-ir-representation-collect-one-function-seq-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [functions : (& CompilerIrFunctionSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-function-seq-count functions))
    index
    (compiler-ir-representation-collect-one-function-seq-from
      type-segment-bases
      (compiler-ir-representation-collect-one-function
        type-segment-bases
        (& index)
        (& (array-ref functions.slots position)))
      functions
      (+ position 1))))

(define (compiler-ir-representation-collect-one-functions
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [functions : (& CompilerIrFunctionSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-one-function-seq-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    functions
    0))

(define (compiler-ir-representation-collect-one-globals-from
  [type-segment-bases : i64]
  [index : CompilerIrRepresentationIndex]
  [globals : (& CompilerIrGlobalSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position (compiler-ir-global-seq-count globals))
    index
    (match (compiler-ir-global-seq-borrow globals position)
      [(Global _ ty _ _)
        (compiler-ir-representation-collect-one-globals-from
          type-segment-bases
          (compiler-ir-representation-collect-one-type
            type-segment-bases
            false
            (& index)
            (& ty))
          globals
          (+ position 1))])))

(define (compiler-ir-representation-collect-one-globals
  [type-segment-bases : i64]
  [index : (& CompilerIrRepresentationIndex)]
  [globals : (& CompilerIrGlobalSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-one-globals-from
    type-segment-bases
    (owned_view.compiler-owned-reference-shared-view index)
    globals
    0))

(define (compiler-ir-representation-collect-one-externs-from
  [type-segment-bases : i64]
  [require-layout : bool]
  [index : CompilerIrRepresentationIndex]
  [externs : (& CompilerIrExternSeq)]
  [position : i64]) : CompilerIrRepresentationIndex
  (if (>= position externs.len)
    index
    (match (compiler-ir-extern-seq-borrow externs position)
      [(Extern _ _ _ ty abi _ _ _ _ _ _ _)
        (compiler-ir-representation-collect-one-externs-from
          type-segment-bases
          require-layout
          (if (and
            require-layout
            (match abi
              [(TypeLisp) false]
              [_ true]))
            index
            (compiler-ir-representation-collect-one-type
              type-segment-bases
              require-layout
              (& index)
              (& ty)))
          externs
          (+ position 1))])))

(define (compiler-ir-representation-collect-one-externs
  [type-segment-bases : i64]
  [require-layout : bool]
  [index : (& CompilerIrRepresentationIndex)]
  [externs : (& CompilerIrExternSeq)]) : CompilerIrRepresentationIndex
  (compiler-ir-representation-collect-one-externs-from
    type-segment-bases
    require-layout
    (owned_view.compiler-owned-reference-shared-view index)
    externs
    0))

(define (compiler-ir-representation-index-build
  [type-segment-bases : i64]
  [program : (& CompilerIrProgram)]
  [initial : CompilerIrRepresentationIndex]) : CompilerIrRepresentationIndex
  (match program
    [(Program globals functions externs _authority)
      (let
        ;; Group evidence is complete before positive one-word evidence is
        ;; admitted. Thus an ordinary occurrence of a real group can never
        ;; conflict with its Pack/signature, while genuinely contradictory
        ;; group observations remain explicit Unknown. TypeLisp externs require
        ;; positive layout/signature evidence before ordinary occurrences can
        ;; imply one word; a missing layout stays Unknown through that pass.
        [groups : CompilerIrRepresentationIndex
          (compiler-ir-representation-collect-one-externs
            type-segment-bases
            true
            (&
              (compiler-ir-representation-collect-group-functions
                type-segment-bases
                (& initial)
                (& functions)))
            (& externs))]
        [storage : CompilerIrReturnStorageIndex
          (compiler-ir-return-storage-index-build
            type-segment-bases
            functions
            externs)]
        [representations : CompilerIrRepresentationIndex
          (compiler-ir-representation-collect-one-externs
            type-segment-bases
            false
            (&
              (compiler-ir-representation-collect-one-functions
                type-segment-bases
                (&
                  (compiler-ir-representation-collect-one-globals
                    type-segment-bases
                    (& groups)
                    (& globals)))
                (& functions)))
            (& externs))]
        (CompilerIrRepresentationIndex
          representations.word-counts
          representations.class-masks
          representations.stable-word-masks
          representations.header-word-masks
          representations.header-free-word-masks
          storage))]))

;; `initial` carries the layout-derived group facts lowering preserved before
;; it retired the typecheck caches (#8532).
(define (compiler-ir-representation-index-with-authority
  [pools : ast.AstNodePoolContext]
  [interns : (& interns ci.InternCompatState)]
  [target : i64]
  [program : (& program CompilerIrProgram)]
  [initial : CompilerIrRepresentationIndex]) : CompilerIrRepresentationIndex
  (match program
    [(CompilerIrProgram.Program _ functions externs authority)
      (let
        ;; Establish owner validity before the nominal representation walk can
        ;; follow any type IDs belonging to a captured program.
        [storage : CompilerIrReturnStorageIndex
          (compiler-ir-return-storage-index-authorized
            pools
            interns
            target
            functions
            externs
            authority)]
        [base : CompilerIrRepresentationIndex
          (if (= (string.string-length storage.problem) 0)
            (compiler-ir-representation-index-build
              (ast.ast-node-pool-context-type-segment-bases pools)
              program
              initial)
            (compiler-ir-representation-index-empty))]
        (CompilerIrRepresentationIndex
          base.word-counts
          base.class-masks
          base.stable-word-masks
          base.header-word-masks
          base.header-free-word-masks
          storage))]))

;; Test support: a descriptor's rendering without its generated callee name,
;; the one part a test cannot spell: "<backend> lanes N [...] index ... result".
(define (compiler-ir-test-spmd-private-abi-shape
  [abi : (& CompilerIrSpmdPrivateAbi)]) : String
  (let
    [text : String
      (compiler-ir-spmd-private-abi-render
        (cis.InternStructuralSessionHandle 0)
        (ast.ast-node-pool-reader-type-segment-bases)
        (owned_view.compiler-owned-reference-shared-view abi))]
    [length : i64 (string.string-length text)]
    [index : i64 0]
    [spaces : i64 0]
    (while (and (< spaces 2) (< index length))
      (if (= (string.string-ref text index) ' ')
        (+= spaces 1)
        unit)
      (+= index 1))
    (string.substring text index (- length index))))

;; Test support: the shapes of every private helper in `functions`, in function order,
;; separated by " | ".
(define (compiler-ir-test-spmd-private-abi-shapes
  [functions : (& CompilerIrFunctionSeq)]) : String
  (let
    [out : String ""]
    (for [index (iterator.range 0 functions.len)]
      (match (compiler-ir-function-seq-borrow functions index)
        [(Function _ _ _ _ _ function-abi _)
          (match function-abi
            [(Ordinary) unit]
            [(ReturnStorage _) unit]
            [(SpmdPrivate private-box)
              (let
                [separator : String
                  (if (= (string.string-length out) 0)
                    ""
                    " | ")]
                (set!
                  out
                  (str_cat.str-cat
                    out
                    separator
                    (compiler-ir-test-spmd-private-abi-shape
                      (& (deref private-box))))))])]))
    out))

;; Test support: the private SPMD ABI a helper called with exactly `args` and
;; `result` would have, with each physical parameter typed as its source type
;; and no index mapping.
(define (compiler-ir-test-spmd-private-abi
  [callee : i64]
  [backend : CompilerIrSpmdBackend]
  [lanes : i64]
  [args : CompilerIrSpmdCallArgSeq]
  [result : CompilerIrSpmdCallResult]) : CompilerIrSpmdPrivateAbi
  (let
    [params : CompilerIrSpmdPrivateParamSeq
      (compiler-ir-spmd-private-param-seq-with-capacity (+ args.len 1))]
    (compiler-ir-spmd-private-param-seq-push!
      (&mut params)
      (CompilerIrSpmdPrivateParam.Param 0 (ActiveMask) (Bool)))
    (for [index (iterator.range 0 args.len)]
      (match (owned_view.compiler-owned-element-view args.slots index)
        [(Arg class _ ty)
          (compiler-ir-spmd-private-param-seq-push!
            (&mut params)
            (CompilerIrSpmdPrivateParam.Param
              (+ index 1)
              (Source
                index
                (compiler-ir-clone-spmd-value-class class)
                (ast.clone-ast-type (& ty)))
              (ast.clone-ast-type (& ty))))]))
    (CompilerIrSpmdPrivateAbi
      (V1)
      callee
      backend
      lanes
      params
      (None)
      (match result
        [(Unit) (Unit)]
        [(Value _ class ty)
          (Value
            (compiler-ir-clone-spmd-value-class class)
            (ast.clone-ast-type (& ty)))]))))

;; Test support: a same-program SPMD call carrying the descriptor
;; `compiler-ir-test-spmd-private-abi` derives from its own payload.
(define (compiler-ir-test-spmd-private-call
  [callee : i64]
  [backend : CompilerIrSpmdBackend]
  [lanes : i64]
  [active-mask : (& CompilerIrValue)]
  [args : (& CompilerIrSpmdCallArgSeq)]
  [result : (& CompilerIrSpmdCallResult)]) : CompilerIrInstr
  (let
    [abi : CompilerIrSpmdPrivateAbi
      (compiler-ir-test-spmd-private-abi
        callee
        (compiler-ir-clone-spmd-backend backend)
        lanes
        (owned_view.compiler-owned-reference-shared-view args)
        (owned_view.compiler-owned-reference-shared-view result))]
    (ir-instr-spmd-call-with-origin
      callee
      backend
      lanes
      (owned_view.compiler-owned-reference-shared-view active-mask)
      (owned_view.compiler-owned-reference-shared-view args)
      (owned_view.compiler-owned-reference-shared-view result)
      (compiler-ir-spmd-call-origin-private abi))))

;; --- debug type graph (#8237) ----------------------------------------------
;; Under debug info, lowering records one target-independent graph of the
;; types a debug binding can have, with every layout the DWARF and CodeView
;; emitters need, so neither reconstructs a layout or asks the typechecker.
;; Node ids are dense, in first-reach order from the roots, and a parent always
;; precedes its children. A nominal type reached again while its own layout is
;; still being built is referenced through a `forward` node, so the graph has
;; no cycle. A node's members are contiguous: a struct or tuple lists its
;; fields; an enum lists each variant as a header (type -1, variant = its tag,
;; offset -1) followed by that variant's payload fields.
;;
;; Kinds and what `target`/`count` mean:
;; - scalar: an integer, float, bool, char or zero-sized unit/never.
;; - struct, tuple: inline fields; `register-words` is 1 or 2 when the value
;;   travels in one register or a register pair.
;; - enum: an i64 tag at offset 0 (`target` is its node), `count` variants;
;;   a variant's tag value is its declaration index.
;; - array: `count` inline elements of `target`.
;; - pointer: 8 bytes addressing a `target` value (Box, Ptr, and references
;;   other than the views below). A borrow of str points to a String descriptor.
;; - view: 16 bytes {data@0, len@8} over `target` elements: `(& (Slice T))`
;;   and `(& bytes)`, DynArray, and String. String records both typed fields
;;   and travels as a register pair.
;; - function: an 8-byte code pointer; forward: the nominal `target`;
;;   opaque: a type with no runtime layout.
(define compiler-debug-type-scalar : i64
  0)
(define compiler-debug-type-struct : i64
  1)
(define compiler-debug-type-tuple : i64
  2)
(define compiler-debug-type-enum : i64
  3)
(define compiler-debug-type-array : i64
  4)
(define compiler-debug-type-pointer : i64
  5)
(define compiler-debug-type-view : i64
  6)
(define compiler-debug-type-function : i64
  7)
(define compiler-debug-type-forward : i64
  8)
(define compiler-debug-type-opaque : i64
  9)

;; A function's physical parameter order, recorded before ABI lowering
;; erases source types. Nonnegative entries identify nodes in the debug type
;; graph. Hidden parameters use -1 and separate source storage uses -2.
(defenum CompilerDebugFormals
  (None)
  (Table ir_debug_formal_map.Map))

(define (compiler-debug-formals-add
  [formals : CompilerDebugFormals]
  [function : i64]
  [types : (__tl_dyn-array i64)]) : CompilerDebugFormals
  (let
    [map
      (match formals
        [(None) (ir_debug_formal_map.new)]
        [(Table map) map])]
    (ir_debug_formal_map.insert-ref!
      (&mut map)
      function
      (CompilerDebugFormalTypes types))
    (Table map)))

(define (compiler-debug-formals-lookup
  [formals : (& CompilerDebugFormals)]
  [function : i64]) : (__tl_dyn-array i64)
  (match formals
    [(Table map)
      (match (ir_debug_formal_map.get map function)
        [(LookupFound types) types.items]
        [(LookupMissing) (__tl_make-array i64 0)])]
    [(None) (__tl_make-array i64 0)]))

(defstruct CompilerDebugTypeNode
  (kind i64)
  (name String)
  (size i64)
  (align i64)
  (target i64)
  (count i64)
  (register-words i64)
  (first-member i64)
  (member-count i64))

(defstruct CompilerDebugTypeMember
  (variant i64)
  (name String)
  (name-id i64)
  (type i64)
  (offset i64))

(defstruct CompilerDebugTypeGraph
  (nodes (__tl_dyn-array CompilerDebugTypeNode))
  (node-count i64)
  (members (__tl_dyn-array CompilerDebugTypeMember))
  (member-count i64))

;; Coordinates refer to the IR emitted by lowering, before any pass can
;; renumber variables or change blocks. An instruction index is a boundary
;; (the number of instructions already emitted into that block).
(defstruct CompilerDebugPoint
  (block i64)
  (index i64))

(defenum CompilerDebugScopeKind
  (Function)
  (Lambda)
  (Let)
  (MatchArm))

(defenum CompilerDebugLocation
  (Value i64)
  (Address i64)
  (Moved))

(defenum CompilerDebugRecord
  (Enter
    i64
    CompilerDebugScopeKind
    i64
    CompilerDebugPoint
    CompilerMaybeSourceLocation)
  (Exit i64 CompilerDebugPoint)
  (Binding i64 String i64 i64 CompilerMaybeSourceLocation)
  (Location i64 CompilerDebugPoint CompilerDebugLocation))

;; Row indices are job-local identities. Scope and binding IDs occupy
;; separate rows even when two source names use the same physical IR var.
(defstruct CompilerDebugBindings
  (slots (__tl_dyn-array CompilerDebugRecord))
  (len i64))

(define (compiler-debug-bindings-empty) : CompilerDebugBindings
  (CompilerDebugBindings (__tl_make-array CompilerDebugRecord 0) 0))

(define (compiler-debug-record-copy [record : (& CompilerDebugRecord)]) : CompilerDebugRecord
  (match record
    [(Enter parent kind function point source)
      (Enter parent kind function point source)]
    [(Exit scope point) (Exit scope point)]
    [(Binding scope spelling type-id param source)
      (Binding scope (string.copy (& spelling)) type-id param source)]
    [(Location binding point location) (Location binding point location)]))

(define (compiler-debug-bindings-push!
  [bindings : (&mut bindings CompilerDebugBindings)]
  [record : CompilerDebugRecord]) : i64
  (let
    [index : i64 bindings.len]
    (when
      (>= index (array-length bindings.slots))
      (let
        [grown : (__tl_dyn-array CompilerDebugRecord)
          (__tl_make-array CompilerDebugRecord (+ 32 (* 2 index)))]
        (for [old (iterator.range 0 index)]
          (set!
            (array-ref grown old)
            (compiler-debug-record-copy (& (array-ref bindings.slots old)))))
        (set! bindings.slots grown)))
    (set! (array-ref bindings.slots index) record)
    (set! bindings.len (+ index 1))
    index))

(define (compiler-debug-point-render [point : CompilerDebugPoint]) : String
  (str_cat.str-cat
    (compiler-ir-label-text point.block)
    ":"
    (string.int->string point.index)))

(define (compiler-debug-source-render [source : CompilerMaybeSourceLocation]) : String
  (match source
    [(No) "unknown"]
    [(Some loc)
      (str_cat.str-cat
        (string.int->string loc.path-id)
        ":"
        (string.int->string (cast loc.span.start-line : i64))
        ":"
        (string.int->string (cast loc.span.start-col : i64))
        "-"
        (string.int->string (cast loc.span.end-line : i64))
        ":"
        (string.int->string (cast loc.span.end-col : i64)))]))

(define (compiler-debug-scope-kind-render [kind : CompilerDebugScopeKind]) : String
  (match kind
    [(Function) "function"]
    [(Lambda) "lambda"]
    [(Let) "let"]
    [(MatchArm) "match-arm"]))

(define (compiler-debug-location-render [location : CompilerDebugLocation]) : String
  (match location
    [(Value var) (str_cat.str-cat "value %" (string.int->string var))]
    [(Address var) (str_cat.str-cat "address %" (string.int->string var))]
    [(Moved) "moved"]))

(defstruct CompilerDebugPointBounds
  (functions ir_i64_i64_map.Map)
  (blocks (__tl_dyn-array ir_i64_i64_map.Map)))

(define (compiler-debug-block-bounds [blocks : (& CompilerIrBlockList)]) : ir_i64_i64_map.Map
  (match blocks
    [(Array seq)
      (let
        [n : i64 (compiler-ir-block-seq-count seq)]
        [bounds : ir_i64_i64_map.Map
          (ir_i64_i64_map.with-capacity (+ (* n 2) 1))]
        (for [i (iterator.range 0 n)]
          (match (compiler-ir-block-seq-borrow seq i)
            [(Block label instrs)
              (ir_i64_i64_map.insert-ref!
                (&mut bounds)
                label
                (compiler-ir-instr-seq-count instrs))]))
        bounds)]))

(define (compiler-debug-point-bounds
  [program : (& CompilerIrProgram)]
  [enabled? : bool]) : CompilerDebugPointBounds
  (match program
    [(Program _ functions _ _)
      (let
        [n : i64
          (if enabled?
            functions.len
            0)]
        [symbols : ir_i64_i64_map.Map
          (ir_i64_i64_map.with-capacity (+ (* n 2) 1))]
        [blocks : (__tl_dyn-array ir_i64_i64_map.Map)
          (__tl_make-array ir_i64_i64_map.Map n)]
        (for [i (iterator.range 0 n)]
          (match (compiler-ir-function-seq-borrow functions i)
            [(Function symbol _ _ _ body _ _)
              (ir_i64_i64_map.insert-ref! (&mut symbols) symbol i)
              (set! (array-ref blocks i) (compiler-debug-block-bounds body))]))
        (CompilerDebugPointBounds symbols blocks))]))

;; The block label and instruction boundary must exist in the function
;; being printed. Labels such as entry are shared by different functions.
(define (compiler-debug-point-valid?
  [bounds : (& CompilerDebugPointBounds)]
  [function : i64]
  [point : CompilerDebugPoint]) : bool
  (let
    [i : i64 (ir_i64_i64_map.get-value-or (& bounds.functions) function -1)]
    (and
      (>= i 0)
      (>= point.index 0)
      (<=
        point.index
        (ir_i64_i64_map.get-value-or
          (& (array-ref bounds.blocks i))
          point.block
          -1)))))

(define (compiler-debug-scope-function
  [bindings : (& CompilerDebugBindings)]
  [scope : i64]) : i64
  (if (>= scope 0)
    (match (& (array-ref bindings.slots scope))
      [(Enter _ _ function _ _) function]
      [_ -1])
    -1))

(define (compiler-debug-bindings-render
  [bindings : (& bindings CompilerDebugBindings)]
  [graph : (& graph CompilerDebugTypeGraph)]
  [program : (& CompilerIrProgram)]
  [lowered-coordinates? : bool]) : String
  (let
    [bounds : CompilerDebugPointBounds
      (compiler-debug-point-bounds program lowered-coordinates?)]
    [buf : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (if lowered-coordinates?
          "\ndebug-bindings v1 locations=lowered\n"
          "\ndebug-bindings v1 locations=unknown\n"))]
    (for [index (iterator.range 0 bindings.len)]
      (let
        [id : String (string.int->string index)]
        [row : String
          (match (& (array-ref bindings.slots index))
            [(Enter parent kind function point source)
              (str_cat.str-cat
                "  scope "
                id
                " "
                (compiler-debug-scope-kind-render kind)
                " parent="
                (string.int->string parent)
                " function=@"
                (compiler-ir-symbol-text function)
                " source="
                (compiler-debug-source-render source)
                (if (compiler-debug-point-valid? (& bounds) function point)
                  (str_cat.str-cat " at=" (compiler-debug-point-render point))
                  "")
                "\n")]
            [(Exit scope point)
              (if lowered-coordinates?
                (str_cat.str-cat
                  "  end "
                  (string.int->string scope)
                  (if (compiler-debug-point-valid?
                    (& bounds)
                    (compiler-debug-scope-function bindings scope)
                    point)
                    (str_cat.str-cat " at=" (compiler-debug-point-render point))
                    "")
                  "\n")
                "")]
            [(Binding scope name type-id param source)
              (let
                [type-name : String
                  (if (and (>= type-id 0) (< type-id graph.node-count))
                    (string.copy (& (array-ref graph.nodes type-id).name))
                    "unknown")]
                (str_cat.str-cat
                  "  binding "
                  id
                  " scope="
                  (string.int->string scope)
                  " name="
                  (string.copy (& name))
                  " type=t"
                  (string.int->string type-id)
                  "("
                  type-name
                  ") param="
                  (string.int->string param)
                  " source="
                  (compiler-debug-source-render source)
                  "\n"))]
            [(Location binding point location)
              (match (& (array-ref bindings.slots binding))
                [(Binding scope _ _ _ _)
                  (if (compiler-debug-point-valid?
                    (& bounds)
                    (compiler-debug-scope-function bindings scope)
                    point)
                    (str_cat.str-cat
                      "  location "
                      (string.int->string binding)
                      " at="
                      (compiler-debug-point-render point)
                      " "
                      (compiler-debug-location-render location)
                      "\n")
                    "")]
                [_ ""])])]
        (set! buf (text_buf.append buf row))))
    (text_buf.render buf)))

(define (compiler-debug-type-graph-empty) : CompilerDebugTypeGraph
  (CompilerDebugTypeGraph
    (__tl_make-array CompilerDebugTypeNode 0)
    0
    (__tl_make-array CompilerDebugTypeMember 0)
    0))

;; Append NODE and return its id.
(define (compiler-debug-type-graph-push-node!
  [graph : (&mut graph CompilerDebugTypeGraph)]
  [node : CompilerDebugTypeNode]) : i64
  (let
    [id : i64 graph.node-count]
    (when
      (>= id (array-length graph.nodes))
      (let
        [grown : (__tl_dyn-array CompilerDebugTypeNode)
          (__tl_make-array CompilerDebugTypeNode (+ 16 (* 2 id)))]
        (for [index (iterator.range 0 id)]
          (set!
            (array-ref grown index)
            (owned_view.compiler-owned-array-element-shared-view
              graph.nodes
              index)))
        (set! graph.nodes grown)))
    (set! (array-ref graph.nodes id) node)
    (set! graph.node-count (+ id 1))
    id))

(define (compiler-debug-type-graph-set-node!
  [graph : (&mut graph CompilerDebugTypeGraph)]
  [id : i64]
  [node : CompilerDebugTypeNode]) : unit
  (set! (array-ref graph.nodes id) node))

(define (compiler-debug-type-graph-push-member!
  [graph : (&mut graph CompilerDebugTypeGraph)]
  [member : CompilerDebugTypeMember]) : unit
  (let
    [index : i64 graph.member-count]
    (when
      (>= index (array-length graph.members))
      (let
        [grown : (__tl_dyn-array CompilerDebugTypeMember)
          (__tl_make-array CompilerDebugTypeMember (+ 16 (* 2 index)))]
        (for [copy (iterator.range 0 index)]
          (set!
            (array-ref grown copy)
            (owned_view.compiler-owned-array-element-shared-view
              graph.members
              copy)))
        (set! graph.members grown)))
    (set! (array-ref graph.members index) member)
    (set! graph.member-count (+ index 1))))

(define (compiler-debug-type-kind-name [kind : i64]) : String
  (cond
    [(= kind compiler-debug-type-scalar) "scalar"]
    [(= kind compiler-debug-type-struct) "struct"]
    [(= kind compiler-debug-type-tuple) "tuple"]
    [(= kind compiler-debug-type-enum) "enum"]
    [(= kind compiler-debug-type-array) "array"]
    [(= kind compiler-debug-type-pointer) "pointer"]
    [(= kind compiler-debug-type-view) "view"]
    [(= kind compiler-debug-type-function) "function"]
    [(= kind compiler-debug-type-forward) "forward"]
    [else "opaque"]))

;; One line per node and per member, deterministic for golden tests:
;; `tN kind name size=S align=A [target=tM] [count=C] [regs=R]`, then
;; `  .field tM @offset` or `  variant name =tag` / `    .index tM @offset`.
(define (compiler-debug-type-graph-render
  [graph : (& graph CompilerDebugTypeGraph)]) : String
  (let
    [buf : text_buf.TextBuf
      (text_buf.append
        (text_buf.empty)
        (str_cat.str-cat
          "debug-types v1 nodes="
          (string.int->string graph.node-count)
          "\n"))]
    (for [id (iterator.range 0 graph.node-count)]
      (let
        [node : CompilerDebugTypeNode
          (owned_view.compiler-owned-array-element-shared-view graph.nodes id)]
        (set!
          buf
          (text_buf.append
            buf
            (str_cat.str-cat
              "t"
              (string.int->string id)
              " "
              (compiler-debug-type-kind-name node.kind)
              " "
              node.name
              " size="
              (string.int->string node.size)
              " align="
              (string.int->string node.align)
              (if (>= node.target 0)
                (str_cat.str-cat " target=t" (string.int->string node.target))
                "")
              (if (>= node.count 0)
                (str_cat.str-cat " count=" (string.int->string node.count))
                "")
              (if (> node.register-words 0)
                (str_cat.str-cat
                  " regs="
                  (string.int->string node.register-words))
                "")
              "\n")))
        (for [member
          (iterator.range
            node.first-member
            (+ node.first-member node.member-count))]
          (let
            [row : CompilerDebugTypeMember
              (owned_view.compiler-owned-array-element-shared-view
                graph.members
                member)]
            (set!
              buf
              (text_buf.append
                buf
                (if (< row.type 0)
                  (str_cat.str-cat
                    "  variant "
                    row.name
                    " ="
                    (string.int->string row.variant)
                    "\n")
                  (str_cat.str-cat
                    (if (< row.variant 0)
                      "  ."
                      "    .")
                    row.name
                    " t"
                    (string.int->string row.type)
                    " @"
                    (string.int->string row.offset)
                    "\n"))))))))
    (text_buf.render buf)))

;; The instructions that end a block: control never reaches an instruction
;; after one, and a block that does not end in one falls through to the next.
(define (compiler-ir-instr-terminator? [instr : (& instr CompilerIrInstr)]) : bool
  (match instr
    [(or (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _) (Return _)
         (TailCall _ _ _) (TailCallIndirect _ _ _) (Switch _ _ _ _)
         (TotalEnumSwitch _ _ _ _ _))
      true]
    [(Call _ _ _ ty)
      (match (& ty)
        [(ast.AstType.Never) true]
        [_ false])]
    [(CallIndirect payload)
      (match (& payload.ty)
        [(ast.AstType.Never) true]
        [_ false])]
    [(CallIndirectC payload)
      (match (& payload.ty)
        [(ast.AstType.Never) true]
        [_ false])]
    [_ false]))

;; Canonical IR-level CFG coldness analysis shared by the optimizer and backend.
;; Least fixed point over direct calls/tail calls to `is_cold` functions/externs
;; and proven terminal aborts, propagating backward to predecessors whose every
;; successor is cold.
(define (compiler-ir-cold-callees-build
  [functions : (& CompilerIrFunctionSeq)]
  [externs : (& CompilerIrExternSeq)]) : ir_i64_i64_map.Map
  (let
    [fcount : i64 (compiler-ir-function-seq-count functions)]
    [ecount : i64 (compiler-ir-extern-seq-count externs)]
    [found : i64 0]
    (for [i (iterator.range 0 fcount)]
      (match (compiler-ir-function-seq-borrow functions i)
        [(Function _ _ _ _ _ _ cold?) (when cold? (+= found 1))]))
    (for [i (iterator.range 0 ecount)]
      (match (compiler-ir-extern-seq-borrow externs i)
        [(Extern _ _ _ _ _ _ _ _ _ _ _ cold?) (when cold? (+= found 1))]))
    (if (= found 0)
      (ir_i64_i64_map.with-capacity 0)
      (let
        [out : ir_i64_i64_map.Map
          (ir_i64_i64_map.with-capacity (+ (* found 2) 1))]
        (for [i (iterator.range 0 fcount)]
          (match (compiler-ir-function-seq-borrow functions i)
            [(Function name _ _ _ _ _ cold?)
              (when cold? (ir_i64_i64_map.insert-ref! (&mut out) name 1))]))
        (for [i (iterator.range 0 ecount)]
          (match (compiler-ir-extern-seq-borrow externs i)
            [(Extern name _ _ _ _ _ _ _ _ _ _ cold?)
              (when cold? (ir_i64_i64_map.insert-ref! (&mut out) name 1))]))
        out))))

(define (compiler-ir-cold-abort-callee? [cname : i64]) : bool
  (or
    (compiler-ir-runtime-control-flow-id? cname)
    (let
      [text : String (compiler-ir-symbol-text cname)]
      (or
        (string.eq (& text) "tl_oob_abort")
        (string.eq (& text) "tl_div_abort")
        (string.eq (& text) "tl_shift_abort")
        (string.eq (& text) ".L_tl_abort")
        (string.eq (& text) "stdlib/io.tl::stdlib.io/panic")
        (string.eq (& text) "stdlib\\io.tl::stdlib.io/panic")
        (string.eq (& text) "stdlib.io/panic")
        (string.eq (& text) "_tl_stdlib_io_stdlib_io_panic")))))

(define (compiler-ir-cold-callee-seed?
  [cname : i64]
  [cold-callees : (& ir_i64_i64_map.Map)]) : bool
  (or
    (compiler-ir-cold-abort-callee? cname)
    (ir_i64_i64_map.contains? cold-callees cname)))

(define (compiler-ir-instr-cold-seed?
  [instr : (& CompilerIrInstr)]
  [cold-callees : (& ir_i64_i64_map.Map)]) : bool
  (match instr
    [(Call _ cname _ _) (compiler-ir-cold-callee-seed? cname cold-callees)]
    [(TailCall cname _ _) (compiler-ir-cold-callee-seed? cname cold-callees)]
    [(CallCAbiStoreResult payload-box)
      (compiler-ir-cold-callee-seed? (deref payload-box).name cold-callees)]
    [_ false]))

(define (compiler-ir-block-cold-seed?
  [instrs : (& CompilerIrInstrSeq)]
  [cold-callees : (& ir_i64_i64_map.Map)]) : bool
  (let
    [m : i64 (compiler-ir-instr-seq-count instrs)]
    (for [j (iterator.range 0 m)]
      (when
        (compiler-ir-instr-cold-seed?
          (compiler-ir-instr-seq-borrow instrs j)
          cold-callees)
        (return true)))
    false))

(define (compiler-ir-cold-target-is-cold?
  [label : i64]
  [label-idx : (& ir_i64_i64_map.Map)]
  [cold : (& (__tl_dyn-array bool))]) : bool
  (let
    [idx : i64 (ir_i64_i64_map.get-value-or label-idx label -1)]
    (and (>= idx 0) (array-ref cold idx))))

(define (compiler-ir-cold-switch-cases-all-cold?
  [cases : (& CompilerIrSwitchCaseSeq)]
  [label-idx : (& ir_i64_i64_map.Map)]
  [cold : (& (__tl_dyn-array bool))]) : bool
  (for [k (iterator.range 0 cases.len)]
    (match (compiler-ir-switch-case-seq-borrow cases k)
      [(Case _ target)
        (unless
          (compiler-ir-cold-target-is-cold? target label-idx cold)
          (return false))]))
  true)

(define (compiler-ir-block-all-succs-cold?
  [instrs : (& CompilerIrInstrSeq)]
  [label-idx : (& ir_i64_i64_map.Map)]
  [cold : (& (__tl_dyn-array bool))]) : bool
  (let
    [m : i64 (compiler-ir-instr-seq-count instrs)]
    (if (= m 0)
      false
      (match (compiler-ir-instr-seq-borrow instrs (- m 1))
        [(Jump target) (compiler-ir-cold-target-is-cold? target label-idx cold)]
        [(or (Branch _ t f) (TotalEnumBranch _ t f))
          (and
            (compiler-ir-cold-target-is-cold? t label-idx cold)
            (compiler-ir-cold-target-is-cold? f label-idx cold))]
        [(Switch _ _ cases default-label)
          (and
            (compiler-ir-cold-target-is-cold? default-label label-idx cold)
            (compiler-ir-cold-switch-cases-all-cold? cases label-idx cold))]
        [(TotalEnumSwitch _ _ cases default-label trap-label)
          (and
            (compiler-ir-cold-target-is-cold? default-label label-idx cold)
            (compiler-ir-cold-switch-cases-all-cold? cases label-idx cold)
            (if (compiler-ir-label-some? trap-label)
              (compiler-ir-cold-target-is-cold? trap-label label-idx cold)
              true))]
        [_ false]))))

(define (compiler-ir-cold-block-labels
  [blocks : (& CompilerIrBlockList)]
  [cold-callees : (& ir_i64_i64_map.Map)]) : (__tl_dyn-array i64)
  (match blocks
    [(Array seq)
      (let
        [n : i64 (compiler-ir-block-seq-count seq)]
        [any-seed? : bool false]
        (for [i (iterator.range 0 n)]
          (match (compiler-ir-block-seq-borrow seq i)
            [(Block _ instrs)
              (when
                (compiler-ir-block-cold-seed? instrs cold-callees)
                (set! any-seed? true))]))
        (if (not any-seed?)
          (__tl_make-array i64 0)
          (let
            [label-idx : ir_i64_i64_map.Map
              (ir_i64_i64_map.with-capacity (+ (* n 2) 1))]
            [cold : (__tl_dyn-array bool) (__tl_make-array bool n)]
            [changed? : bool true]
            [cold-count : i64 0]
            (for [i (iterator.range 0 n)]
              (match (compiler-ir-block-seq-borrow seq i)
                [(Block label instrs)
                  (ir_i64_i64_map.insert-ref! (&mut label-idx) label i)
                  (when
                    (compiler-ir-block-cold-seed? instrs cold-callees)
                    (set! (array-ref cold i) true)
                    (+= cold-count 1))]))
            (while changed?
              (set! changed? false)
              (let
                [i : i64 (- n 1)]
                (while (>= i 0)
                  (when
                    (not (array-ref cold i))
                    (match (compiler-ir-block-seq-borrow seq i)
                      [(Block _ instrs)
                        (when
                          (compiler-ir-block-all-succs-cold?
                            instrs
                            (& label-idx)
                            (& cold))
                          (set! (array-ref cold i) true)
                          (+= cold-count 1)
                          (set! changed? true))]))
                  (-= i 1))))
            (let
              [out : (__tl_dyn-array i64) (__tl_make-array i64 cold-count)]
              [write : i64 0]
              (for [i (iterator.range 0 n)]
                (when
                  (array-ref cold i)
                  (match (compiler-ir-block-seq-borrow seq i)
                    [(Block label _)
                      (set! (array-ref out write) label)
                      (+= write 1)])))
              out))))]))

(define (compiler-ir-cold-block-label-set
  [blocks : (& CompilerIrBlockList)]
  [cold-callees : (& ir_i64_i64_map.Map)]) : ir_i64_i64_map.Map
  (let
    [labels : (__tl_dyn-array i64)
      (compiler-ir-cold-block-labels blocks cold-callees)]
    [count : i64 (array-length (& labels))]
    (if (= count 0)
      (ir_i64_i64_map.with-capacity 0)
      (let
        [out : ir_i64_i64_map.Map
          (ir_i64_i64_map.with-capacity (+ (* count 2) 1))]
        (for [i (iterator.range 0 count)]
          (ir_i64_i64_map.insert-ref! (&mut out) (array-ref labels i) 1))
        out))))