;; compiler_ast_types.tl - Self-hosted model of the real TypeLisp AST.
;; Pooled IDs and source views retain their owner's lifetime and identity;
;; see docs/compiler-state-and-facts.md before changing shared accessors.
;; Parser/typechecker registries and inferred/lowered facts live elsewhere.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import compiler_intern as ci)
(import compiler_builtin_ids as cbi)
(import stdlib.dense_list)
(import compiler_owned_view as owned_view)

;; Arena access for the node-pool grow paths -- a regrown pool array must
;; be allocated in the persistent program arena, never a transient scratch arena
;; (which gets destroyed, leaving the global pool dangling). arena.tl has no
;; imports, so this adds no cycle.
(import stdlib.arena)
(import stdlib.io)
(import stdlib.string)

;; One cursor per backing store owns the append position, segment growth and
;; canonical index. Installed and explicit handles share it, including after
;; index growth or truncation. Fresh pools get independent cursors.
(defstruct AstTypePoolCursor
  (revision i64)
  (count i64)
  (segment-count i64)
  (segment-bases i64)
  (base-arena i64)
  (storage-arena i64)
  (dedup-slots (MutPtr i64))
  (dedup-capacity i64)
  (dedup-count i64)
  ;; The list store (`ast-type-pool-list-intern!`): words in use and allocated,
  ;; and its hash-consing index. Its words address lives in the segment-base
  ;; table, where `bases` readers find it.
  (list-len i64)
  (list-capacity i64)
  (list-index (MutPtr i64))
  (list-index-capacity i64)
  (list-index-count i64))

(define ast-type-pool-next-revision : i64
  1)

(define (ast-type-pool-revision-fresh!) : i64
  (let
    [next : i64 ast-type-pool-next-revision]
    (if (or (<= next 0) (= next 9223372036854775807))
      (ci.intern-runtime-abort-string "tl: type pool revision exhausted\n")
      (begin
        (set! ast-type-pool-next-revision (+ next 1))
        next))))

(define (ast-type-pool-cursor-new
  [revision : i64]
  [segment-bases : i64]
  [segment-count : i64]
  [base-arena : i64]
  [storage-arena : i64]
  [dedup-capacity : i64]) : u64
  (let
    [cell : (__tl_dyn-array AstTypePoolCursor)
      (__tl_make-array
        (AstTypePoolCursor
          revision
          0
          segment-count
          segment-bases
          base-arena
          storage-arena
          (ty-node-dedup-slots-new dedup-capacity)
          dedup-capacity
          0
          0
          0
          (ptr-null : (MutPtr i64))
          0
          0))]
    (unsafe
      (ptr->int (__tl_array-data cell)))))

(defmacro (ast-type-pool-cursor-ptr [cell : Expr]) : Expr
  `(int->ptr ,cell : (MutPtr AstTypePoolCursor)))

(define (ast-type-pool-cursor-count [cell : u64]) : i64
  (unsafe
    (deref (ast-type-pool-cursor-ptr cell)).count))

(define (ast-type-pool-cursor-segment-count [cell : u64]) : i64
  (unsafe
    (deref (ast-type-pool-cursor-ptr cell)).segment-count))

(define (ast-type-pool-cursor-live-revision [cell : u64]) : i64
  (unsafe
    (deref (ast-type-pool-cursor-ptr cell)).revision))

(define (ast-type-pool-cursor-storage-arena [cell : u64]) : i64
  (unsafe
    (deref (ast-type-pool-cursor-ptr cell)).storage-arena))

;; Start a new revision whose logical length is `mark`. Retirement is terminal.
;; A mark beyond the live length would expose never-written slots.
(define (ast-type-pool-revision-truncate! [cell : u64] [mark : i64]) : i64
  (when
    (= (ast-type-pool-cursor-live-revision cell) 0)
    (ci.intern-runtime-abort-string "tl: truncate retired type pool\n"))
  (if (or (< mark 0) (> mark (ast-type-pool-cursor-count cell)))
    (ci.intern-runtime-abort-string
      "tl: type pool truncate mark outside the live length\n")
    (let
      [revision : i64 (ast-type-pool-revision-fresh!)]
      (unsafe
        (set! (deref (ast-type-pool-cursor-ptr cell)).revision revision)
        (set! (deref (ast-type-pool-cursor-ptr cell)).count mark))
      revision)))

;; Invalidate retained evidence without changing the length (a base-arena
;; rebinding changes payload ownership, not node identity).
(define (ast-type-pool-revision-invalidate! [cell : u64]) : i64
  (ast-type-pool-revision-truncate! cell (ast-type-pool-cursor-count cell)))

(defmacro (ast-global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (ast-array-shared-view [items : Expr] [index : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-offset (__tl_array-data ,items) ,index))))

;; Recover the address of the complete place through a fixed-array reference
;; cell. During the owned-value bootstrap, taking `ptr-addr-of` on an aggregate
;; parameter directly can instead expose one projected payload field.
(defmacro (ast-place-address [place : Expr]) : Expr
  `(let
    [shared-ref (& ,place)]
    (unsafe
      (ptr-read (ptr-cast (__tl_array-data (array shared-ref)) : (Ptr u64))))))

;; An explicit shallow read of a local aggregate place. Use it only for a place
;; whose arena-backed owner remains live for the duration of the copied view.
(defmacro (ast-place-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(define (ast-decl-box-shared-view [value : (Box AstDecl)]) : AstDecl
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstDecl))))))

(cfg
  compiler-arena-debug
  (extern (tl_arena_debug_protect_never_reset [handle : i64]) : unit (:symbol "tl_arena_debug_protect_never_reset")))
(cfg
  compiler-arena-debug
  (extern (tl_arena_debug_assert_pool_install [handle : i64]) : unit (:symbol "tl_arena_debug_assert_pool_install")))

(define (compiler-arena-debug-protect-never-reset! [_handle : i64]) : unit
  (cfg compiler-arena-debug (tl_arena_debug_protect_never_reset _handle) unit))

(cfg
  compiler-arena-debug
  (extern (tl_arena_debug_retire_protected [handle : i64]) : unit (:symbol "tl_arena_debug_retire_protected")))

;; Only an explicit terminal owner boundary may call this after unpublishing
;; every retained view. Ordinary destroy/reset remains forbidden in debug mode.
(define (compiler-arena-retire-protected-owner! [handle : i64]) : unit
  (cfg
    compiler-arena-debug
    (tl_arena_debug_retire_protected handle)
    (unsafe
      (arena.tl_arena_destroy handle))))

(define (compiler-arena-debug-assert-pool-install! [_handle : i64]) : unit
  (cfg compiler-arena-debug (tl_arena_debug_assert_pool_install _handle) unit))

;; Compiler AST pool storage starts with 16 MiB instead of a general arena's
;; 64 MiB. Larger inputs append general chunks that pack multiple segments.
(define (ast-node-pool-arena-make) : i64
  (arena.tl_arena_make_small))

;; Hash/equality helpers for the ty-node hash-consing table below.
(import stdlib.hash)
(import stdlib.string)

;; Canonical nominal identity shared by symbols, type equality, backend ABI
;; metadata, and regalloc. Qualified names retain their structural owner, while
;; a root-qualified spelling collapses to the same key as its plain base. Opaque
;; generated and IR-owned ids are non-renderable and therefore remain distinct
;; even when their display text matches a qualified source name.
(define (ast-nominal-name-id-key [name-id : i64]) : i64
  (if (not (ci.intern-renderable-id? name-id))
    name-id
    (if (ci.intern-qualified? name-id)
      (let
        [module-id : i64 (ci.intern-qualified-module-id name-id)]
        [base-id : i64 (ci.intern-qualified-base-id name-id)]
        (if (or (< module-id 0) (= module-id cbi.compiler-builtin-id-fix-empty))
          base-id
          (ci.intern-composite-pair-id module-id base-id)))
      name-id)))

;; Nominal AST nodes carry either a parser intern id or a structural module/name
;; id. Rendering must decode the latter instead of indexing the intern pool with
;; the composite value.
(define (ast-nominal-name-id-part-display [name-id : i64]) : String
  (ci.intern-syntax-name-text-or name-id "<structural-nominal>"))

(define (ast-nominal-name-id-display [name-id : i64]) : String
  (if (or
    (ci.intern-composite-pair-id? name-id)
    (ci.intern-composite-triple-id? name-id))
    (let
      [cached : String (ci.intern-composite-rendered-name name-id)]
      (if (> (string.string-length cached) 0)
        cached
        (ci.intern-composite-rendered-name-record!
          name-id
          (&
            (if (ci.intern-composite-triple-id? name-id)
              (str_cat.str-cat
                (ast-nominal-name-id-part-display
                  (ci.intern-composite-left-id-unchecked name-id))
                "/"
                (ast-nominal-name-id-part-display
                  (ci.intern-composite-middle-id-unchecked name-id))
                "."
                (ast-nominal-name-id-part-display
                  (ci.intern-composite-right-id-unchecked name-id)))
              (str_cat.str-cat
                (ast-nominal-name-id-part-display
                  (ci.intern-composite-left-id-unchecked name-id))
                "/"
                (ast-nominal-name-id-part-display
                  (ci.intern-composite-right-id-unchecked name-id))))))))
    (ast-nominal-name-id-part-display name-id)))

;; Explicit display boundary for specialization/normalization.  Unlike the
;; legacy helper above, every source/generated/structural lookup is resolved
;; through the supplied intern owner and therefore remains valid while another
;; compatibility table is installed by a caller or test harness.
(define (ast-nominal-name-id-display-with-intern-state
  [state : ci.InternCompatState]
  [name-id : i64]) : String
  (let
    [mutable-state : ci.InternCompatState (ast-place-shared-view state)]
    (if (or
      (ci.intern-compat-state-composite-pair-id? state name-id)
      (ci.intern-compat-state-composite-triple-id? state name-id))
      (let
        [cached : String
          (ci.intern-compat-state-composite-rendered-name state name-id)]
        (if (> (string.string-length cached) 0)
          cached
          (ci.intern-compat-state-composite-rendered-name-record!
            (&mut mutable-state)
            name-id
            (&
              (if (ci.intern-compat-state-composite-triple-id? state name-id)
                (str_cat.str-cat
                  (ci.intern-compat-state-str
                    state
                    (ci.intern-compat-state-composite-left-id-unchecked
                      state
                      name-id))
                  "/"
                  (ci.intern-compat-state-str
                    state
                    (ci.intern-compat-state-composite-middle-id-unchecked
                      state
                      name-id))
                  "."
                  (ci.intern-compat-state-str
                    state
                    (ci.intern-compat-state-composite-right-id-unchecked
                      state
                      name-id)))
                (str_cat.str-cat
                  (ci.intern-compat-state-str
                    state
                    (ci.intern-compat-state-composite-left-id-unchecked
                      state
                      name-id))
                  "/"
                  (ci.intern-compat-state-str
                    state
                    (ci.intern-compat-state-composite-right-id-unchecked
                      state
                      name-id))))))))
      (if (ci.intern-renderable-id? name-id)
        (ci.intern-compat-state-str state name-id)
        "<structural-nominal>"))))

(defstruct AstSourceSpan
  (start-line i32)
  (start-col i32)
  (end-line i32)
  (end-col i32))

(define (ast-source-span-box-shared-view [value : (Box AstSourceSpan)]) : AstSourceSpan
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstSourceSpan))))))

(define (ast-source-span
  [start-line : i64]
  [start-col : i64]
  [end-line : i64]
  [end-col : i64]) : AstSourceSpan
  (AstSourceSpan
    (cast start-line : i32)
    (cast start-col : i32)
    (cast end-line : i32)
    (cast end-col : i32)))

(define (ast-source-span-start-line [span : AstSourceSpan]) : i64
  (cast span.start-line : i64))

(define (ast-source-span-start-col [span : AstSourceSpan]) : i64
  (cast span.start-col : i64))

(define (ast-source-span-end-line [span : AstSourceSpan]) : i64
  (cast span.end-line : i64))

(define (ast-source-span-end-col [span : AstSourceSpan]) : i64
  (cast span.end-col : i64))

(defenum AstLiteral
  (Int i64 String)
  (Float String)
  (Bool bool)
  (Char char)
  (String i64)
  (Unit))

(define (ast-lit-string-id [string-id : i64]) : AstLiteral
  (String string-id))

(define (ast-lit-generated-string [text : String]) : AstLiteral
  (String (ci.intern-generated-canonical-name text)))

(define (ast-lit-int [value : i64]) : AstLiteral
  (Int value ""))

(define (ast-lit-int-text [lit : AstLiteral]) : String
  (match lit
    [(Int value text)
      (if (> (string.string-length text) 0)
        text
        (string.int->string value))]
    [_ ""]))

(define (ast-int-literal-negative? [text : (& text str)]) : bool
  (and (> (string.string-length text) 0) (= (string.string-ref text 0) '-')))

(define (ast-int-literal-digits-start [text : (& text str)]) : i64
  (if (ast-int-literal-negative? text)
    1
    0))

(define (ast-int-literal-base [text : (& text str)]) : i64
  (let
    [start : i64 (ast-int-literal-digits-start text)]
    [n : i64 (string.string-length text)]
    (if (< (+ start 1) n)
      (if (= (string.string-ref text start) '0')
        (let
          [prefix : char (string.string-ref text (+ start 1))]
          (cond
            [(or (= prefix 'x') (= prefix 'X')) 16]
            [(or (= prefix 'b') (= prefix 'B')) 2]
            [else 10]))
        10)
      10)))

(define (ast-int-literal-value-start [text : (& text str)]) : i64
  (let
    [start : i64 (ast-int-literal-digits-start text)]
    [base : i64 (ast-int-literal-base text)]
    (if (= base 10)
      start
      (+ start 2))))

(define (ast-int-literal-digit-value [c : char]) : i64
  (cond
    [(and (>= c '0') (<= c '9')) (- (cast c : i64) (cast '0' : i64))]
    [(and (>= c 'a') (<= c 'f')) (+ 10 (- (cast c : i64) (cast 'a' : i64)))]
    [(and (>= c 'A') (<= c 'F')) (+ 10 (- (cast c : i64) (cast 'A' : i64)))]
    [else 0]))

(define (ast-int-literal-skip-leading-zeroes
  [text : (& text str)]
  [start : i64]
  [end : i64]) : i64
  (let
    [i : i64 start]
    (while (and (< i end) (= (string.string-ref text i) '0'))
      (+= i 1))
    i))

(define (ast-int-literal-magnitude-leq-limit?
  [text : (& text str)]
  [start : i64]
  [end : i64]
  [limit : (& limit str)]) : bool
  (let
    [mag-start : i64 (ast-int-literal-skip-leading-zeroes text start end)]
    [mag-len : i64 (- end mag-start)]
    [limit-len : i64 (string.string-length limit)]
    (cond
      [(= mag-len 0) true]
      [(< mag-len limit-len) true]
      [(> mag-len limit-len) false]
      [else
        (let
          [i : i64 0]
          [result : i64 0]
          (while (and (< i mag-len) (= result 0))
            (let
              [actual : i64
                (ast-int-literal-digit-value
                  (string.string-ref text (+ mag-start i)))]
              [want : i64
                (ast-int-literal-digit-value (string.string-ref limit i))]
              (if (< actual want)
                (set! result -1)
                (if (> actual want)
                  (set! result 1)
                  unit))
              (+= i 1)))
          (<= result 0))])))

(define (ast-int-literal-magnitude-fits-limit?
  [text : (& text str)]
  [limit-dec : (& limit-dec str)]
  [limit-hex : (& limit-hex str)]
  [limit-bin : (& limit-bin str)]) : bool
  (let
    [base : i64 (ast-int-literal-base text)]
    [start : i64 (ast-int-literal-value-start text)]
    [end : i64 (string.string-length text)]
    (cond
      [(= base 16)
        (ast-int-literal-magnitude-leq-limit? text start end limit-hex)]
      [(= base 2)
        (ast-int-literal-magnitude-leq-limit? text start end limit-bin)]
      [else (ast-int-literal-magnitude-leq-limit? text start end limit-dec)])))

;; Rebuild the checked source magnitude as unsigned bits. The lexer payload is
;; only an i64 compatibility field and may already have crossed a signed
;; boundary before contextual typing selects the literal's actual type.
(define (ast-int-literal-u64-magnitude [text : (& text str)]) : u64
  (let
    [base : u64 (cast (ast-int-literal-base text) : u64)]
    [n : i64 (string.string-length text)]
    [value : u64 (cast 0 : u64)]
    (for [i (iterator.range (ast-int-literal-value-start text) n)]
      (set!
        value
        (+
          (* value base)
          (cast (ast-int-literal-digit-value (string.string-ref text i)) : u64))))
    value))

(define (ast-int-literal-i64-bits [text : (& text str)]) : i64
  (let
    [magnitude : u64 (ast-int-literal-u64-magnitude text)]
    (if (ast-int-literal-negative? text)
      (cast (- (cast 0 : u64) magnitude) : i64)
      (cast magnitude : i64))))

;; Return the exact low 64 bits selected by checked literal source text, or the
;; compatibility payload for compiler-generated literals that have no text.
(define (ast-int-literal-value-or-payload [payload : i64] [text : (& text str)]) : i64
  (if (> (string.string-length text) 0)
    (ast-int-literal-i64-bits text)
    payload))

(defenum AstBinOp
  (Add)
  (Sub)
  (Mul)
  (Div)
  (Mod)
  (Eq)
  (Ne)
  (Lt)
  (Le)
  (Gt)
  (Ge)
  (And)
  (Or)
  (BitAnd)
  (BitOr)
  (BitXor)
  (Shl)
  (Shr))

(defenum AstUnOp
  (Neg)
  (Not)
  (BitNot))

(defenum AstReduceOp
  (Sum)
  (Min)
  (Max)
  (All)
  (Any))

;; C ABI, call effect and nullability belong to the canonical value type.
;; A nullable value can be stored, but only a checked non-null value is callable.
(defenum AstCFunctionMode
  (Nullable)
  (NonNull)
  (UnsafeNullable)
  (UnsafeNonNull))

(define (ast-c-function-mode-key [mode : AstCFunctionMode]) : i64
  (match mode
    [(Nullable) 0]
    [(NonNull) 1]
    [(UnsafeNullable) 2]
    [(UnsafeNonNull) 3]))

(define (ast-c-function-mode-nullable? [mode : AstCFunctionMode]) : bool
  (match mode
    [(or (Nullable) (UnsafeNullable)) true]
    [_ false]))

(define (ast-c-function-mode-unsafe? [mode : AstCFunctionMode]) : bool
  (match mode
    [(or (UnsafeNullable) (UnsafeNonNull)) true]
    [_ false]))

(define (ast-c-function-mode-name [mode : AstCFunctionMode]) : String
  (match mode
    [(Nullable) "nullable"]
    [(NonNull) "non-null"]
    [(UnsafeNullable) "unsafe-nullable"]
    [(UnsafeNonNull) "unsafe-non-null"]))

(define (ast-c-function-mode-eq? [a : AstCFunctionMode] [b : AstCFunctionMode]) : bool
  (= (ast-c-function-mode-key a) (ast-c-function-mode-key b)))

(defenum AstType
  (I64)
  (I32)
  (I16)
  (I8)
  (U64)
  (U32)
  (U16)
  (U8)
  (F64)
  (F32)
  (Bool)
  (Char)
  (String)
  (Str)
  (Bytes)
  (Unit)
  (Never)
  ;; User-facing macro code-as-data type. This is a single concrete
  ;; compile-time-only type; the produced runtime type is tracked internally by
  ;; CTFE values, not as a source-level type parameter.
  (Expr)
  (ExprList)
  ;; Func and Tuple carry a list id of child type ids in the type pool's list
  ;; store (`ast-type-pool-list-intern!`); Func's second operand is the result
  ;; type id.
  (Func i64 i64)
  (Tuple i64)
  (Array i64 i64)
  (DynArray i64)
  (Box i64)
  (Region i64 i64)
  (Ref i64 i64)
  (MutRef i64 i64)
  ;; The Args variants carry a nominal name and a lifetime list id in the type
  ;; pool's list store (`ast-type-pool-list-intern!`).
  (Enum i64)
  (EnumArgs i64 i64)
  (Struct i64)
  (StructArgs i64 i64)
  (Var i64)
  (VarArgs i64 i64)
  (Ptr i64)
  (MutPtr i64)
  ;; Borrowed, unsized contiguous view. Source syntax and runtime semantics are
  ;; intentionally added in a later packet; this node is kept internal here.
  (Slice i64)
  ;; The signature id names a Func node used only for its parameter/result
  ;; structure. The wrapper is never equivalent to an ordinary Func value.
  ;; Keeping two scalar operands preserves the existing AstType node footprint.
  (CFunc i64 AstCFunctionMode)
  ;; `(:invalidate r T)`: a callable parameter of type T whose call destroys
  ;; the owner of lifetime `r` (#6670). The first operand is the lifetime name,
  ;; the second the inner type id. It is part of the callable's identity but
  ;; lowers exactly as T. Appended so every established AstType tag is stable.
  (Invalidate i64 i64))

(defstruct AstTypeList
  (slots (__tl_dyn-array i64))
  (len i64))

(defstruct AstLifetimeList
  (slots (__tl_dyn-array i64))
  (len i64))

(defenum AstMaybeType
  (No)
  (Some AstType))

(defenum AstMaybeNominalKey
  (None)
  (Some i64))

(defenum AstBorrowLifetime
  (Inferred)
  (Named i64))

(defenum AstParam
  (Param i64 AstType bool))

(defstruct AstParamList
  (slots (__tl_dyn-array AstParam))
  (len i64))

(defstruct AstMacroTypeKindList
  (slots (__tl_dyn-array i64))
  (len i64))

(defenum AstMacroParam
  (Param i64 AstType bool AstMacroTypeKindList))

(defstruct AstMacroParamList
  (slots (__tl_dyn-array AstMacroParam))
  (len i64))

(defenum AstFieldCleanup
  (No)
  (Fn ci.InternSyntaxId)
  (Owned))

(defenum AstFieldDef
  (Def ci.InternSyntaxId AstType AstFieldCleanup bool))

(defstruct AstFieldDefList
  (slots (__tl_dyn-array AstFieldDef))
  (len i64))

;; The declared `(:align N)` values of a `(:repr c)` struct's fields, by field
;; index (0 for a field that declares none). The array ends at the last field
;; that declares one, so a struct without field alignment shares one empty
;; array and the metadata costs nothing per field.
(defstruct AstFieldAligns
  (slots (__tl_dyn-array i64)))

;; `(:repr c)` carries the struct's declared `(:align N)` value (0 when absent)
;; and its fields' declared values. Explicit alignment is C-layout metadata
;; only.
(defenum AstStructRepr
  (Default)
  (C i64 AstFieldAligns))

;; How an extern is called. `C` and the C varargs forms are user externs.
;; `TypeLisp` is a package dependency's TypeLisp function as its consumer sees
;; it (#8485). It is called exactly like `C` today; it is the fact a
;; TypeLisp-to-TypeLisp calling convention will select on.
(defenum AstExternAbi
  (C)
  (CVarargsOpen)
  (CVarargsTyped AstType)
  (TypeLisp))

(defenum AstExternKind
  (Value)
  (Function))

(defenum AstExternLinkInput
  (Lib String)
  (Search String)
  (Arg String))

(defstruct AstExternLinkInputList
  (slots (__tl_dyn-array AstExternLinkInput))
  (len i64))

;; Linker-facing spellings are always ordinary renderable intern names. Syntax
;; identities must be reduced explicitly, so structural keys and missing raw
;; sentinels cannot reach render or surface-serialization paths.
(defenum AstFnExport
  (No)
  (Export ci.InternId))

(defenum AstSpmdParamClass
  (Uniform)
  (Varying))

(defstruct AstSpmdParamClassList
  (slots (__tl_dyn-array AstSpmdParamClass))
  (len i64))

(defenum AstSpmdResultClass
  (Unit)
  (Uniform)
  (Varying))

;; `index-param` is -1 for `none`, otherwise it is the zero-based source
;; parameter index named by the declaration.
(defstruct AstSpmdSpecialization
  (lanes i64)
  (args (Box AstSpmdParamClassList))
  (result AstSpmdResultClass)
  (index-param i64))

(defstruct AstSpmdSpecializationList
  (slots (__tl_dyn-array AstSpmdSpecialization))
  (len i64))

(defenum AstSpmdCallable
  (No)
  (Callable AstSpmdSpecializationList))

;; Package imports remain ordinary scalar externs outside SPMD regions.  The
;; loader copies just the TLCI selection fields into this AST-owned form so the
;; metadata has the same compile-job lifetime as the synthetic extern and the
;; lowerer does not depend on loader/TLCI global state. Every copied text field
;; is renderable linker/interface metadata, so keep it in the same nominal lane
;; as export symbols instead of reopening raw i64 identity boundaries.
(defstruct AstImportedSpmdSpecialization
  (abi ci.InternId)
  (backend ci.InternId)
  (lanes i64)
  (args ci.InternId)
  (result ci.InternId)
  (index-param i64)
  (symbol ci.InternId))

(defstruct AstImportedSpmdSpecializationList
  (slots (__tl_dyn-array AstImportedSpmdSpecialization))
  (len i64))

(defstruct AstImportedSpmdCallable
  (signature ci.InternId)
  (specializations AstImportedSpmdSpecializationList))

(defstruct AstImportedSpmdCallableList
  (slots (__tl_dyn-array AstImportedSpmdCallable))
  (len i64))

(defenum AstImportedSpmdMetadata
  (No)
  ;; Validated dependency identity, canonical helper name, and every TLCI
  ;; callable record having that name. Keep identity as owned strings rather
  ;; than adding otherwise-unused names to the package surface identity table.
  ;; An empty list marks a package-owned extern for which no record exists.
  (Package String String ci.InternId (Box AstImportedSpmdCallableList))
  ;; Hydrated from a `.tli` v3 `HAS_SPMD_EXPR` compact body so `foreach`
  ;; typecheck and lowering can inline pure stdlib/package scalar helpers
  ;; without loading their source modules.
  (Inline AstParamList AstType i64))

;; Export and callable metadata are mutually exclusive. Keep the common `No`
;; and export cases inline at the old `AstFnExport` footprint, while boxing the
;; rare specialization list so every ordinary function remains allocation-free.
(defenum AstFnMetadata
  (No)
  (Export ci.InternId)
  (SpmdCallable (Box AstSpmdSpecializationList)))

(defenum AstExternMetadata
  ;; The final word packs whether the ABI was explicit and whether the
  ;; link-symbol spelling is the declaration's source spelling. The latter is
  ;; established at the parser/loader boundary so lowering never has to render
  ;; two ids and compare their bytes to recover that identity fact. Packing the
  ;; bits preserves the compact boxed metadata layout.
  (Metadata
    AstExternAbi
    ci.InternId
    AstExternLinkInputList
    i64
    AstImportedSpmdMetadata))

(define (ast-extern-metadata-flags
  [explicit-abi : bool]
  [symbol-matches-source : bool]) : i64
  (+
    (if explicit-abi
      1
      0)
    (if symbol-matches-source
      2
      0)))

(define (ast-extern-metadata-flags-explicit-abi? [flags : i64]) : bool
  (not (= (bit-and flags 1) 0)))

(define (ast-extern-metadata-flags-symbol-matches-source? [flags : i64]) : bool
  (not (= (bit-and flags 2) 0)))

;; A hydrated TypeLisp data symbol whose library global has a runtime
;; initializer, so a memory-class value lives inline in the library's cell.
(define ast-extern-metadata-flag-runtime-cell : i64
  4)

(define (ast-extern-metadata-flags-runtime-cell? [flags : i64]) : bool
  (not (= (bit-and flags ast-extern-metadata-flag-runtime-cell) 0)))

(defenum AstStructCleanup
  (No)
  (Fn ci.InternSyntaxId))

(defenum AstEnumCleanup
  (No)
  (Fn ci.InternSyntaxId))

(defenum AstVariantPayloadCleanup
  (No)
  (Fn ci.InternSyntaxId)
  (Owned))

(defstruct AstVariantPayloadCleanupList
  (slots (__tl_dyn-array AstVariantPayloadCleanup))
  (len i64))

(defenum AstVariantDef
  (Def i64 AstTypeList AstVariantPayloadCleanupList))

(defstruct AstVariantDefList
  (slots (__tl_dyn-array AstVariantDef))
  (len i64))

(defenum AstPattern
  (Var i64 AstMaybeType)
  (Tuple (Box AstPatternList))
  (Wildcard)
  (Binding i64)
  (Variant i64 (Box AstPatternList))
  (Literal AstLiteral)
  (Array (Box AstPatternList))
  ;; `(slice p1 ... pk)` or `(slice p1 ... pk & rest)` over a borrowed Slice.
  ;; With `true`, the last item is the rest pattern (a binding or `_`) and the
  ;; items before it are the k element patterns.
  (Slice (Box AstPatternList) bool)
  ;; `(or p1 ... pn)`: the alternatives, tried in order.
  (Or (Box AstPatternList))
  ;; `(fields ...)`: a by-name struct pattern whose entries are all `Field`.
  (Fields (Box AstPatternList))
  ;; One `(fields ...)` entry: the field name and a one-element list holding
  ;; the pattern that field's value is matched against. Only `Fields` holds it.
  (Field i64 (Box AstPatternList)))

(defstruct AstPatternList
  (slots (__tl_dyn-array AstPattern))
  (len i64))

(define (clone-ast-literal [literal : (& AstLiteral)]) : AstLiteral
  (match literal
    [(AstLiteral.Int value text) (AstLiteral.Int value (string.copy text))]
    [(AstLiteral.Float text) (AstLiteral.Float (string.copy text))]
    [(AstLiteral.Bool value) (AstLiteral.Bool value)]
    [(AstLiteral.Char value) (AstLiteral.Char value)]
    [(AstLiteral.String id) (AstLiteral.String id)]
    [(AstLiteral.Unit) AstLiteral.Unit]))

(define (clone-ast-pattern [pattern : (& AstPattern)]) : AstPattern
  (match pattern
    [(Var name ty) (Var name ty)]
    [(Tuple items) (Tuple (box (clone-ast-pattern-list items)))]
    [(Wildcard) Wildcard]
    [(Binding name) (Binding name)]
    [(Variant name items) (Variant name (box (clone-ast-pattern-list items)))]
    [(Literal literal) (Literal (clone-ast-literal literal))]
    [(Array items) (Array (box (clone-ast-pattern-list items)))]
    [(Slice items rest?) (Slice (box (clone-ast-pattern-list items)) rest?)]
    [(Or items) (Or (box (clone-ast-pattern-list items)))]
    [(Fields items) (Fields (box (clone-ast-pattern-list items)))]
    [(Field name items) (Field name (box (clone-ast-pattern-list items)))]))

(define (clone-ast-pattern-list [items : (& AstPatternList)]) : AstPatternList
  (let
    [slots : (__tl_dyn-array AstPattern)
      (__tl_make-array AstPattern (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (clone-ast-pattern (& (array-ref items.slots index)))))
    (AstPatternList slots items.len)))

;; A Box owns its payload, so by-value ownership correctly forbids extracting an
;; owner-bearing list with `__tl-box-place`. These read-only walkers need the
;; same shallow handle view used by arena-backed AST nodes, not ownership of the
;; boxed allocation itself.
(define (ast-pattern-list-box-shared-view [value : (Box AstPatternList)]) : AstPatternList
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstPatternList))))))

(define (ast-imported-spmd-callable-list-box-shared-view
  [value : (Box AstImportedSpmdCallableList)]) : AstImportedSpmdCallableList
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read
        (int->ptr (cast address : u64) : (Ptr AstImportedSpmdCallableList))))))

(define (ast-extern-metadata-box-shared-view [value : (Box AstExternMetadata)]) : AstExternMetadata
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstExternMetadata))))))

(defenum AstLetBinding
  (Binding i64 AstMaybeType i64))

(defstruct AstLetBindingList
  (slots (__tl_dyn-array AstLetBinding))
  (len i64))

(defenum AstResourceBinding
  (Binding i64 i64 i64 bool))

(defstruct AstResourceBindingList
  (slots (__tl_dyn-array AstResourceBinding))
  (len i64))

(defenum AstMatchArm
  (Arm AstPattern i64))

(defstruct AstMatchArmList
  (slots (__tl_dyn-array AstMatchArm))
  (len i64))

;; Boxed payload for `AstExpr.Lambda`. Lambdas are rare in the AST, but their
;; inline payload (an AstParamList plus an AstMaybeType) would make
;; `AstExpr.Lambda` the largest `AstExpr` variant -- and because a defenum is
;; laid out as `tag + max(variant)`, every node in the flat node pool would pay
;; for it. Boxing the payload collapses the variant to one word, shrinking every
;; node (pool footprint and the per-node `ast-node-get` copy) without slowing
;; the common small variants.
(defenum AstLambda
  (Lambda AstParamList AstMaybeType i64))

(define (ast-lambda-box-shared-view [value : (Box AstLambda)]) : AstLambda
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstLambda))))))

(define (ast-param-list-shallow-copy [value : (& value AstParamList)]) : AstParamList
  (let
    [count : i64 value.len]
    [slots : (__tl_dyn-array AstParam) (__tl_make-array AstParam count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (ast-array-shared-view value.slots index)))
    (AstParamList slots count)))

(define (ast-lambda-box-owned-copy [value : (Box AstLambda)]) : AstLambda
  (match (deref value)
    [(Lambda params maybe-ret body-box)
      (Lambda (ast-param-list-shallow-copy (& params)) maybe-ret body-box)]))

;; Boxed payload for `AstExpr.SpmdScan`. With ten fields including two
;; inline `AstType`s, the variant would be the largest `AstExpr` variant,
;; which sets the size of every node in the flat pool. spmd-scan is rare, so
;; boxing its payload collapses the variant to one word and shrinks every node.
(defenum AstSpmdScan
  (Scan AstReduceOp i64 AstType i64 i64 i64 AstType i64 i64 i64))

(define (ast-spmd-scan-box-shared-view [value : (Box AstSpmdScan)]) : AstSpmdScan
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstSpmdScan))))))

;; Boxed payload for `AstExpr.SpmdCompact`. The compact surface carries the
;; logical range binding, the selected-output slot binding, its uniform initial
;; cursor, the predicate, and the selected-only body.
(defenum AstSpmdCompact
  (Compact i64 AstType i64 i64 i64 AstType i64 i64 i64))

(define (ast-spmd-compact-box-shared-view [value : (Box AstSpmdCompact)]) : AstSpmdCompact
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstSpmdCompact))))))

;; Boxed payloads for wide AstExpr variants.
;; AstExpr.Let inlines AstLetBindingList; AstExpr.SpmdReduce has
;; an inline AstType plus six scalars. Boxing both keeps them off the row size.
(defenum AstLet
  (Let AstLetBindingList i64))

(define (ast-let-box-shared-view [value : (Box AstLet)]) : AstLet
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstLet))))))

(defenum AstSpmdReduce
  (Reduce AstReduceOp i64 AstType i64 i64 i64 i64))

(define (ast-spmd-reduce-box-shared-view [value : (Box AstSpmdReduce)]) : AstSpmdReduce
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstSpmdReduce))))))

;; Boxed payloads for wide AstExpr variants.
;; AstExpr.Foreach inlines an AstType plus four scalars;
;; AstExpr.WithResource inlines two list heads. Boxing both keeps them off the
;; row size.
;; `Foreach` is a rank-1 domain: name, index type, start, end, body.
;; `Foreach2` is a rank-2 domain in binding order -- the outer coordinate's
;; name, type, start and end, then the inner (fastest-varying) coordinate's,
;; then the body. Both coordinates keep their ordinal: the inner one is never
;; folded into the outer or vice versa.
(defenum AstForeach
  (Foreach i64 AstType i64 i64 i64)
  (Foreach2 i64 AstType i64 i64 i64 AstType i64 i64 i64))

(define (ast-foreach-box-shared-view [value : (Box AstForeach)]) : AstForeach
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstForeach))))))

(defenum AstWithResource
  (WithResource AstResourceBindingList AstExprList))

(define (ast-with-resource-box-shared-view [value : (Box AstWithResource)]) : AstWithResource
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstWithResource))))))

;; Boxed payload for `AstExpr.Match`. `AstExpr.Match i64 AstMatchArmList` would
;; be one of the largest variants (its arm list inlines AstMatchArm ->
;; AstPattern -> AstMaybeType -> AstType). Boxing it collapses the variant to
;; one word.
(defenum AstMatch
  (Match i64 AstMatchArmList))

(define (ast-match-box-shared-view [value : (Box AstMatch)]) : AstMatch
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstMatch))))))

(defenum AstExpr
  (Literal AstLiteral)
  (Var i64)
  (Binary AstBinOp i64 i64)
  (Unary AstUnOp i64)
  (Call i64 AstExprList)
  (If i64 i64 i64)
  (Let (Box AstLet))
  (Lambda (Box AstLambda))
  (Tuple AstExprList)
  (TupleRef i64 i64)
  ;; Expression variant named `Array`; this is not unsized array type syntax.
  (Array AstExprList)
  (DynArray AstExprList)
  ;; Public `(make-array T N)`: unlike the private runtime-sized MakeArray,
  ;; `N` must fold to a non-negative compile-time integer and the result is
  ;; `(Array T N)`.
  (FixedMakeArray i64 i64)
  (MakeArray i64 i64)
  (ArrayRef i64 i64)
  (ArraySet i64 i64 i64)
  ;; Private checked move-out from private dynamic-buffer storage. The
  ;; second operand is a parallel bool liveness bitmap; the result is `(Tuple
  ;; bool T)` whose payload is meaningful only when its leading flag is true.
  (ArrayTake i64 i64 i64)
  (ArrayPush i64 i64)
  (StringRef i64 i64)
  ;; Direct body forms remain distinct from an explicit `Begin`: every form
  ;; must be unit-valued, whereas `Begin` discards its non-final values.
  (While i64 AstExprList)
  (Begin AstExprList)
  ;; `(unsafe expr+)`: a `begin`-like block that additionally marks an
  ;; unsafe context (same runtime/type behavior as `begin`; the
  ;; unsafe-context flag is consumed by later raw-pointer ops).
  (Unsafe AstExprList)
  (Set i64 i64)
  ;; Move-safe replacement of an initialized mutable place. The place remains
  ;; an expression so lowering can evaluate every projection exactly once.
  (Replace i64 i64)
  (Ann i64 i64)
  (Cast i64 i64)
  (Borrow bool i64 i64)
  (Match (Box AstMatch))
  (Foreach (Box AstForeach))
  (SpmdReduce (Box AstSpmdReduce))
  (SpmdScan (Box AstSpmdScan))
  (SpmdCompact (Box AstSpmdCompact))
  (SpmdBroadcast i64 i64)
  (SpmdShuffle i64 i64)
  (SpmdProgramIndex)
  (SpmdProgramCount)
  (StructGet i64 i64)
  (StructSet i64 i64 i64)
  (WithRegion i64 AstExprList)
  (WithEscape i64 AstExprList)
  (WithScratch AstExprList)
  (InArena i64 AstExprList)
  (WithResource (Box AstWithResource))
  (Box i64)
  (BoxGet i64)
  (BoxTake i64)
  (BoxSet i64 i64)
  ;; Compile-time-only type value literal: `(type T)`.
  (TypeLiteral i64)
  ;; Compile-time evaluation form `(comptime expr)`. Parsed and
  ;; type-checked (as the inner expression's type); evaluated by CTFE.
  (Comptime i64)
  ;; Macro quote syntax. The reader desugars prefix quote tokens into
  ;; these list-headed forms before parsing:
  ;;   'x       -> (quote x)
  ;;   `x       -> (quasiquote x)
  ;;   ,x       -> (unquote x)
  ;;   ,@xs     -> (unquote-splicing xs)
  (Quote i64)
  (Quasiquote i64)
  (Unquote i64)
  (UnquoteSplicing i64)
  ;; Macro-only call operand syntax: `[expr ...]` bracket clauses are parsed
  ;; only inside call argument lists. Ordinary typechecking rejects this node;
  ;; macro binding consumes it for `ExprClause` operands.
  (BracketClause AstExprList)
  ;; Narrow Result-like propagation form `(try expr)`. The
  ;; convention recognizes concrete enums with one `Ok*` and one `Err*`
  ;; variant; the `Err*` variant carries exactly one payload and an operand's
  ;; `Ok*` variant at most one.
  (Try i64)
  ;; General function-local early exit: `(return expr)` checks `expr` against
  ;; the enclosing function's return type and has the internal `never` type.
  (Return i64)
  ;; Loop-local early exits for scalar `while` loops. Both are zero-operand
  ;; forms and have the internal `never` type.
  (Break)
  (Continue)
  ;; Null raw-pointer construction `(ptr-null : T)` where `T` is `(Ptr U)` or
  ;; `(MutPtr U)`. Lowers to a pointer-sized zero; type is `T`.
  ;; The operand is an AstTypeId into the owning context's type pool, not an
  ;; inline AstType, which would widen the AstExpr row. Resolve it with the
  ;; reader that matches the pool the node came from.
  (PtrNull i64)
  ;; Null check `(ptr-null? p)` on a raw pointer. Result is `bool`.
  (PtrNullCheck i64)
  ;; Unsafe raw-pointer operations. The typechecker admits these only
  ;; inside `(unsafe ...)`; lowering maps them to existing pointer IR.
  (PtrAddrOf i64)
  (PtrRead i64)
  (PtrWrite i64 i64)
  (PtrOffset i64 i64)
  (PtrCast i64 i64)
  (PtrToInt i64)
  (IntToPtr i64 i64)
  ;; Low-level FFI bridge operations used by stdlib. These expose raw backing
  ;; storage and process entry state without synthesizing runtime wrapper calls.
  (StringData i64)
  (StringFromBytes i64 i64)
  (ArrayData i64)
  ;; Loader-generated payload for `(include-bin name "path")`. This is not a
  ;; source expression; it typechecks as `(__tl_dyn-array u8)` and lowers to
  ;; static data.
  (BinaryData String)
  (ProgramArgc)
  (ProgramArgv)
  (ProgramEnvp)
  ;; Inline CPU feature instructions. These lower directly to x86_64 `cpuid`
  ;; and `xgetbv` instructions, avoiding emitted forwarding helpers.
  (CpuIdEax i64 i64)
  (CpuIdEbx i64 i64)
  (CpuIdEcx i64 i64)
  (CpuIdEdx i64 i64)
  (Xgetbv i64)
  ;; Raw Linux x86_64 syscall. `(unsafe (syscall number a0 .. a5))` lowers
  ;; directly to a `syscall` instruction: the number plus up to six arguments.
  ;; Returns the raw kernel result in an i64 (negative is `-errno`); callers
  ;; translate errno.
  (Syscall AstExprList)
  ;; Private scalar-`for` planners stay append-only so self-hosted enum tag
  ;; ordinals for every established surface expression remain stable.
  ;; Every name operand is an expression so quasiquote can substitute a fresh
  ;; hygienic variable before the checker validates the final shape. Step's
  ;; optional item annotation is a type-syntax expression id; -1 means inferred.
  ;; Keep these payloads in the already-established AstExprList family. Four or
  ;; six inline i64 fields would exceed the pool's pinned 32-byte AstExpr stride,
  ;; while adding compiler-private nominal payload types to the public AST's
  ;; clone graph makes surface pruning retain unrelated helper families during
  ;; self-hosting.
  (ForOwnedState AstExprList)
  (ForOwnedStep AstExprList)
  ;; Sparse diagnostic provenance retained across macro expansion. The wrapper
  ;; is transparent to language semantics: `inner` is the produced expression,
  ;; while the provenance intern ID packs the caller path (-1 means inherit)
  ;; and primary-origin path, followed by the user-facing macro name. A negative
  ;; macro name marks caller-origin syntax without adding an expansion label.
  ;; The node's own source view (see `ast-expr-source-view-with-pools`)
  ;; supplies the invocation span. It costs one node only at an actual
  ;; expansion boundary.
  (MacroExpansion i64 i64 i64)
  ;; `(foreach-active [lane : i64] body...)`: inside a foreach gang, run BODY
  ;; once per active lane in increasing lane order, with the lane-number
  ;; binding LANE (interned name) uniform. The body is one expression id; the
  ;; parser wraps several body forms in a `Begin`. Appended so every
  ;; established AstExpr tag ordinal stays stable.
  (ForeachActive i64 i64)
  ;; `(lane-value expr)`: inside a foreach-active body, the current lane's
  ;; value of the varying EXPR, as a uniform value.
  (LaneValue i64)
  ;; `(CloneOut form step)`: a `with-scratch` or `with-escape` FORM with its
  ;; clone-out STEP, which expansion produces: the prelude `__tl-clone-out`
  ;; expansion over the hidden result binding (`tc-clone-out-result-name`),
  ;; or that binding alone for a Copy result. The step runs in the enclosing
  ;; arena after the body and before the rewind or destroy. Appended so every
  ;; established AstExpr tag ordinal stays stable.
  (CloneOut i64 i64))

;; Tuple-place writes reuse `StructSet` internally so the public place syntax
;; can land without changing the serialized AstExpr ABI. Interned struct field
;; IDs are non-negative; negative field IDs are therefore an unambiguous private
;; encoding for literal tuple indexes.
(define (ast-tuple-set-field-id-from-index [index : i64]) : i64
  (- 0 (+ index 1)))

(define (ast-tuple-set-field-id? [field-id : i64]) : bool
  (< field-id 0))

(define (ast-tuple-set-index-from-field-id [field-id : i64]) : i64
  (- 0 (+ field-id 1)))

;; --- segmented AST node pool ---
;; AstExpr nodes live in fixed-size segments, referenced by AstNodeId (a flat
;; logical index) instead of i64. Parsing appends nodes without per-node boxes,
;; traversal resolves a segment and offset, and growth never relocates nodes,
;; and the loader needs no per-file deep clone (nodes already persist in the pool).
;; The pool is process-global and reset per compile (see ast-node-pool-reset!),
;; reusing its allocated segments; AstNodeId values stay valid because the pool only
;; grows within a compile (callers truncate via ast-node-pool-len and
;; ast-node-pool-reset-to! on parse error). The process-global pool is only the
;; compatibility fallback: compiler and lint drivers install state-owned pools
;; sized for their workloads before parsing. Keep enough room for direct
;; parser/typechecker smoke users without permanently paying for a second
;; selfhost-sized backing array. The fallback
;; retains the proven grow path for larger legacy callers.
;; Plain mutable globals keep the hot compatibility path simple and avoid the
;; global-struct reassignment that previously tripped an opt2 miscompile.
;;
;; Expression rows live in fixed segments that never relocate (#8863); a row
;; id splits into `(shr id ast-expr-node-pool-segment-shift)` and its offset.
;; A segment and its span slots are allocated whole, so the segment size is the
;; step by which a compile's allocator peak moves as its row count crosses a
;; segment boundary; segments are kept small so that step stays well inside the
;; peak-memory budget (#9060).
(define ast-expr-node-pool-segment-shift : i64
  14)
(define ast-expr-node-pool-segment-size : i64
  16384)
(define ast-type-node-pool-segment-size : i64
  1024)

;; Source provenance is owned by the expression pool, but deliberately does not
;; add another AstSourceSpan-sized column to every 32-byte AstExpr row.  A small
;; aligned i32 slot accompanies each expression segment.  Zero means no source
;; provenance, a positive value indexes the sparse canonical-span records, and
;; a negative value indexes the sparse ReSpan records used by an exceptional
;; view of an already-owned semantic node (principally quasiquote splices).
;;
;; `owner-node` is the newest row when the record first established a canonical
;; span.  It makes suffix rollback deterministic: records are appended in node
;; push order and can be retired when their owner/view id is at or above a mark.
(defstruct AstExprCanonicalSpanRecord
  (semantic-node i32)
  (owner-node i32)
  (span AstSourceSpan))

(defstruct AstExprReSpan
  (view-node i32)
  (semantic-node i32)
  (span AstSourceSpan))

;; An escaped record starts with the same logical fields as a wide span.
;; Only a ReSpan with more than two views uses the buffer. Its live length
;; is in the escape word, so reusing a slot also resets its middle views.
(defstruct AstExprSpanOverflow
  (record AstExprCanonicalSpanRecord)
  (middle (MutPtr AstSourceSpan))
  (capacity i64)
  (shared? bool))

;; Compact slots retain both complete i32 ids: the first word holds the
;; record's first i32 field in bits 0-31 and its second in bits 32-63. The
;; coordinate word holds the line delta (end line - start line, 0-254) in bits
;; 0-7, the u12 end column in bits 8-19, the u12 start column in bits 20-31 and
;; the signed i32 start line in bits 32-63. Every other coordinate takes tag 255
;; in bits 0-7. The remaining bits count intermediate views, and the first
;; word holds an exact logical-record pointer. The table recycles overflow
;; slots when a record becomes compact.
(define ast-expr-span-packed-escape-tag : i64
  255)

;; The escape value has no coordinates. Callers retain an exact AstSourceSpan
;; separately when a column or line delta cannot be represented.
(defmacro (ast-source-span-pack
  [start-line : Expr]
  [start-col : Expr]
  [end-line : Expr]
  [end-col : Expr]) : Expr
  `(let
    [start-line : i64 (cast ,start-line : i64)]
    [start-col : i64 (cast ,start-col : i64)]
    [end-line : i64 (cast ,end-line : i64)]
    [end-col : i64 (cast ,end-col : i64)]
    [delta : i64 (- end-line start-line)]
    (if (and
      (= (shr (bit-or start-col end-col) 12) 0)
      (< (cast delta : u64) (cast 255 : u64)))
      (bit-or
        (shl start-line 32)
        (bit-or (shl start-col 20) (bit-or (shl end-col 8) delta)))
      ast-expr-span-packed-escape-tag)))

(defmacro (ast-source-span-unpack [coordinates : Expr]) : Expr
  `(let
    [coordinate-word : i64 ,coordinates]
    [start-line : i64 (shr coordinate-word 32)]
    (AstSourceSpan
      (cast start-line : i32)
      (cast (bit-and (shr coordinate-word 20) 4095) : i32)
      (cast (+ start-line (bit-and coordinate-word 255)) : i32)
      (cast (bit-and (shr coordinate-word 8) 4095) : i32))))

(defenum AstMaybeSourceSpan
  (No)
  (Some AstSourceSpan))

(define ast-expr-span-record-initial-capacity : i64
  64)
(define ast-expr-span-slot-bytes : i64
  4)
(define ast-expr-semantic-wrapper-fuel-limit : i64
  ;; Keep a generous fixed guard so malformed/cyclic in-place rewrites fail closed
  ;; without walking a multi-million-node pool before every span write.
  256)

;: The inline storage tag of `expr`: the first word of its 32-byte row, which
;: the pool's push paths read to dispatch span registration.
(define (ast-expr-storage-tag [expr : (& expr AstExpr)]) : i64
  (unsafe
    (ptr-read (int->ptr (ast-place-address expr) : (Ptr i64)))))

;; The provenance-bearing variant's tag, read from a constructed row so it
;; follows AstExpr's layout instead of a handwritten copy of its variant order
;; (a stale copy sent MacroExpansion wrappers past span registration, #8832).
(define ast-expr-macro-expansion-storage-tag : i64
  (ast-expr-storage-tag (& (MacroExpansion 0 0 0))))
(define ast-expr-span-slot-segment-bytes : i64
  (* ast-expr-node-pool-segment-size ast-expr-span-slot-bytes))

;; Span records live in segments that never relocate (#8772). The stable
;; table has `ast-expr-span-record-max-segments + 5` words in its base arena:
;; word 0 is total capacity, word 1 is segment 0's capacity, and word `2 + K`
;; is segment K's address. The trailing words retain the owning arena, reusable
;; overflow slots and shared append count, in that order.
;; Every alias shares record cursors just as it shares the expression cursor.
;; Segment 0 doubles up to one full segment; later fixed-size segments grow
;; without copying. Truncation retires metadata and node IDs for every alias.
;; The accessor macros spell the segment shift (16) and mask (65535) literally.
(define ast-expr-span-record-segment-shift : i64
  16)
(define ast-expr-span-record-segment-size : i64
  65536)
(define ast-expr-span-record-max-segments : i64
  ;; 64M records per kind; growth past them panics instead of writing outside
  ;; the table.
  1024)

(define (ast-expr-span-table-word [table : i64] [index : i64]) : i64
  (unsafe
    (ptr-read (ptr-offset (int->ptr table : (Ptr i64)) index))))

(define (ast-expr-span-table-word-set!
  [table : i64]
  [index : i64]
  [value : i64]) : unit
  (unsafe
    (ptr-write! (ptr-offset (int->ptr table : (MutPtr i64)) index) value)))

;: Records addressable in TABLE without growth.
(defmacro (ast-expr-span-table-capacity [table : Expr]) : Expr
  `(unsafe
    (ptr-read (int->ptr ,table : (Ptr i64)))))

;: Byte address of physical record INDEX; the caller proved it addressable.
(defmacro (ast-expr-packed-span-record-address [table : Expr] [index : Expr]) : Expr
  `(let
    [record-table : i64 ,table]
    [record-index : i64 ,index]
    (+
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr record-table : (Ptr i64))
            (+ (shr record-index 16) 2))))
      (* (bit-and record-index 65535) 16))))

;: Decode one id without constructing coordinates. OFFSET is 0 or 1.
(defmacro (ast-expr-packed-span-record-node
  [table : Expr]
  [index : Expr]
  [offset : Expr]) : Expr
  `(let
    [address : i64 (ast-expr-packed-span-record-address ,table ,index)]
    [tag : u8
      (unsafe
        (ptr-read (ptr-offset (int->ptr address : (Ptr u8)) 8)))]
    [data : i64
      (if (= tag (cast ast-expr-span-packed-escape-tag : u8))
        (unsafe
          (ptr-read (int->ptr address : (Ptr i64))))
        address)]
    (cast
      (unsafe
        (ptr-read (ptr-offset (int->ptr data : (Ptr i32)) ,offset)))
      : i64)))

;: Decode by value; no packed row or overflow pointer escapes the accessor.
(define (ast-expr-canonical-record-get [table : i64] [index : i64]) : AstExprCanonicalSpanRecord
  (let
    [address : i64 (ast-expr-packed-span-record-address table index)]
    [ids : i64
      (unsafe
        (ptr-read (int->ptr address : (Ptr i64))))]
    [coordinates : i64
      (unsafe
        (ptr-read (ptr-offset (int->ptr address : (Ptr i64)) 1)))]
    [tag : i64 (bit-and coordinates 255)]
    (if (= tag ast-expr-span-packed-escape-tag)
      (unsafe
        (ptr-read (int->ptr ids : (Ptr AstExprCanonicalSpanRecord))))
      (AstExprCanonicalSpanRecord
        (cast ids : i32)
        (cast (shr ids 32) : i32)
        (ast-source-span-unpack coordinates)))))

(defmacro (ast-expr-canonical-record-set!
  [table : Expr]
  [index : Expr]
  [record : Expr]) : Expr
  `(let
    [record-value : AstExprCanonicalSpanRecord ,record]
    (ast-expr-packed-span-record-store!
      ,table
      ,index
      record-value.semantic-node
      record-value.owner-node
      record-value.span)))

(define (ast-expr-respan-record-get [table : i64] [index : i64]) : AstExprReSpan
  (let
    [record-value : AstExprCanonicalSpanRecord
      (ast-expr-canonical-record-get table index)]
    (AstExprReSpan
      record-value.semantic-node
      record-value.owner-node
      record-value.span)))

(defmacro (ast-expr-respan-record-set!
  [table : Expr]
  [index : Expr]
  [record : Expr]) : Expr
  `(let
    [record-value : AstExprReSpan ,record]
    (ast-expr-packed-span-record-store!
      ,table
      ,index
      record-value.view-node
      record-value.semantic-node
      record-value.span)))

;; Logical setters pass the record's two i32 ids (in field order) and its span.
;; A compact row is written inline, ids in the first word with the first id in
;; bits 0-31; a wide span, or a row that held one, takes the overflow writer,
;; which consumes a temporary record synchronously and never retains it.
(defmacro (ast-expr-packed-span-record-store!
  [table : Expr]
  [index : Expr]
  [first-id : Expr]
  [second-id : Expr]
  [span : Expr]) : Expr
  `(let
    [store-table : i64 ,table]
    [store-index : i64 ,index]
    [store-first : i32 ,first-id]
    [store-second : i32 ,second-id]
    [store-span : AstSourceSpan ,span]
    [store-address : i64
      (ast-expr-packed-span-record-address store-table store-index)]
    [store-coordinates : i64
      (ast-source-span-pack
        store-span.start-line
        store-span.start-col
        store-span.end-line
        store-span.end-col)]
    [store-compact? : bool
      (not (= store-coordinates ast-expr-span-packed-escape-tag))]
    [store-old-tag : i64
      (cast
        (unsafe
          (ptr-read (ptr-offset (int->ptr store-address : (Ptr u8)) 8)))
        : i64)]
    (if (or
      (not store-compact?)
      (= store-old-tag ast-expr-span-packed-escape-tag))
      (let
        [store-record : AstExprCanonicalSpanRecord
          (AstExprCanonicalSpanRecord store-first store-second store-span)]
        (ast-expr-span-record-overflow-write!
          store-table
          store-index
          (unsafe
            (ptr-cast
              (ptr-addr-of store-record)
              : (Ptr AstExprCanonicalSpanRecord)))
          store-compact?))
      (unsafe
        (ptr-write!
          (int->ptr store-address : (MutPtr i64))
          (bit-or
            (bit-and (cast store-first : i64) 4294967295)
            (shl (cast store-second : i64) 32)))
        (ptr-write!
          (ptr-offset (int->ptr store-address : (MutPtr i64)) 1)
          store-coordinates)))))

;; Wide writes reuse their existing slot. On a compact transition, recycle it
;; and clear the tag before retrying: the valid input then takes the hot path,
;; so the retry cannot allocate or recurse again.
(define (ast-expr-span-record-overflow-write!
  [table : i64]
  [index : i64]
  [record-data : (Ptr AstExprCanonicalSpanRecord)]
  [compact? : bool]) : unit
  (let
    [address : i64 (ast-expr-packed-span-record-address table index)]
    [free-index : i64 (+ ast-expr-span-record-max-segments 3)]
    [old-tag : i64
      (cast
        (unsafe
          (ptr-read (ptr-offset (int->ptr address : (Ptr u8)) 8)))
        : i64)]
    [old-slot : i64
      (if (= old-tag ast-expr-span-packed-escape-tag)
        (unsafe
          (ptr-read (int->ptr address : (Ptr i64))))
        0)]
    (if compact?
      (begin
        (unsafe
          (ptr-write!
            (int->ptr old-slot : (MutPtr i64))
            (ast-expr-span-table-word table free-index)))
        (ast-expr-span-table-word-set! table free-index old-slot)
        (unsafe
          (ptr-write! (ptr-offset (int->ptr address : (MutPtr i64)) 1) 0))
        (let
          [record : AstExprCanonicalSpanRecord
            (unsafe
              (ptr-read record-data))]
          (ast-expr-packed-span-record-store!
            table
            index
            record.semantic-node
            record.owner-node
            record.span)))
      (let
        [free : i64 (ast-expr-span-table-word table free-index)]
        [slot : i64
          (cond
            [(not (= old-slot 0)) old-slot]
            [(not (= free 0))
              (ast-expr-span-table-word-set!
                table
                free-index
                (unsafe
                  (ptr-read (int->ptr free : (Ptr i64)))))
              free]
            [else
              (let
                [owner : i64
                  (ast-expr-span-table-word
                    table
                    (+ ast-expr-span-record-max-segments 2))]
                [storage : (__tl_dyn-array AstExprSpanOverflow)
                  (in-arena
                    (unsafe
                      (arena.from-raw-handle owner))
                    (__tl_make-array AstExprSpanOverflow 1))]
                (cast
                  (unsafe
                    (ptr->int (__tl_array-data storage)))
                  : i64))])]
        (unsafe
          (ptr-write!
            (int->ptr slot : (MutPtr AstExprCanonicalSpanRecord))
            (ptr-read record-data))
          (ptr-write! (int->ptr address : (MutPtr i64)) slot)
          (ptr-write!
            (ptr-offset (int->ptr address : (MutPtr i64)) 1)
            ast-expr-span-packed-escape-tag))))))

(define (ast-expr-respan-middle-count [table : i64] [index : i64]) : i64
  (let
    [word : i64
      (ast-expr-span-table-word
        (ast-expr-packed-span-record-address table index)
        1)]
    (if (= (bit-and word 255) ast-expr-span-packed-escape-tag)
      (shr word 8)
      0)))

;; The caller proved INDEX names an escaped ReSpan. The pointer is private
;; to the span store and remains valid across segment growth.
(define (ast-expr-respan-overflow [table : i64] [index : i64]) : (MutPtr
    AstExprSpanOverflow)
  (unsafe
    (int->ptr
      (ast-expr-span-table-word
        (ast-expr-packed-span-record-address table index)
        0)
      : (MutPtr AstExprSpanOverflow))))

;; AT is below the live middle count in this record's escape word.
(define (ast-expr-respan-middle-get [table : i64] [index : i64] [at : i64]) : AstSourceSpan
  (unsafe
    (ptr-read
      (ptr-offset (deref (ast-expr-respan-overflow table index)).middle at))))

;; Promote the just-written ReSpan, keeping the canonical and outer spans
;; in their usual locations. The table owns (and can recycle) all storage.
(define (ast-expr-respan-reserve-middle!
  [table : i64]
  [count : i64]
  [extend-latest? : bool]) : (MutPtr AstExprSpanOverflow)
  (let
    [index : i64 (- (ast-expr-span-table-count table) 1)]
    [address : i64 (ast-expr-packed-span-record-address table index)]
    (unsafe
      (unless
        (= (ast-expr-span-table-word address 1) ast-expr-span-packed-escape-tag)
        (let
          [record : AstExprCanonicalSpanRecord
            (ast-expr-canonical-record-get table index)]
          (ast-expr-span-record-overflow-write!
            table
            index
            (ptr-cast (ptr-addr-of record) : (Ptr AstExprCanonicalSpanRecord))
            false)))
      (ast-expr-span-table-word-set!
        address
        1
        (bit-or (shl count 8) ast-expr-span-packed-escape-tag))
      (let
        [slot : (MutPtr AstExprSpanOverflow)
          (ast-expr-respan-overflow table index)]
        ;; Only the latest record can extend a prefix in place. Earlier
        ;; borrowers see fewer elements and rollback retires later ones
        ;; first. Never reuse borrowed storage for a new independent row.
        (when
          (and
            extend-latest?
            (> count 1)
            (or (deref slot).shared? (= (deref slot).capacity 0)))
          (let
            [prev : (MutPtr AstExprSpanOverflow)
              (ast-expr-respan-overflow table (- index 1))]
            (when
              (>= (deref prev).capacity count)
              (set! (deref slot).middle (deref prev).middle)
              (set! (deref slot).capacity (deref prev).capacity)
              (set! (deref slot).shared? true)
              (return slot))))
        (when
          (or (deref slot).shared? (< (deref slot).capacity count))
          (let
            [owner : i64
              (ast-expr-span-table-word
                table
                (+ ast-expr-span-record-max-segments 2))]
            [capacity : i64
              (if extend-latest?
                (* 2 count)
                count)]
            [storage : (__tl_dyn-array AstSourceSpan)
              (in-arena
                (arena.from-raw-handle owner)
                (__tl_make-array AstSourceSpan capacity))]
            (set! (deref slot).middle (__tl_array-data storage))
            (set! (deref slot).capacity capacity)
            (set! (deref slot).shared? false)))
        slot))))

;; Compaction preserves the middle views. Applying one more view also
;; moves the previous outer span into the last middle position.
(define (ast-expr-respan-copy-middle!
  [dest : i64]
  [source : i64]
  [index : i64]
  [extend? : bool]) : unit
  (let
    [count : i64 (ast-expr-respan-middle-count source index)]
    (when
      (or extend? (> count 0))
      (let
        [slot : (MutPtr AstExprSpanOverflow)
          (ast-expr-respan-reserve-middle!
            dest
            (if extend?
              (+ count 1)
              count)
            (and
              extend?
              (= source dest)
              (= (+ index 2) (ast-expr-span-table-count dest))))]
        [out : (MutPtr AstSourceSpan)
          (unsafe
            (deref slot).middle)]
        (unsafe
          (unless
            (deref slot).shared?
            (for [at (iterator.range 0 count)]
              (ptr-write!
                (ptr-offset out at)
                (ast-expr-respan-middle-get source index at))))
          (when
            extend?
            (ptr-write!
              (ptr-offset out count)
              (__tl-project-field
                (ast-expr-respan-record-get source index)
                span))))))))

(define (ast-expr-span-table-count [table : i64]) : i64
  (ast-expr-span-table-word table (+ ast-expr-span-record-max-segments 4)))

(define (ast-expr-span-table-set-count! [table : i64] [count : i64]) : unit
  (ast-expr-span-table-word-set!
    table
    (+ ast-expr-span-record-max-segments 4)
    count))

;; make-array zero-fills even reused arenas. Unused slots start with tag zero;
;; table segment addresses and the overflow free-list head also start at zero.
(define (ast-expr-span-segment-new [owner : i64] [records : i64]) : i64
  (let
    [segment : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle owner))
        (__tl_make-array i64 (* records 2)))]
    (cast
      (unsafe
        (ptr->int (__tl_array-data segment)))
      : i64)))

;: A record table in OWNER whose segment 0 holds CAPACITY records,
;: clamped to the initial capacity and one full segment.
(define (ast-expr-span-table-new [owner : i64] [capacity : i64]) : i64
  (let
    [words : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle owner))
        (__tl_make-array i64 (+ ast-expr-span-record-max-segments 5)))]
    [table : i64
      (cast
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data words) : (Ptr u8))))
        : i64)]
    [first : i64
      (cond
        [(< capacity ast-expr-span-record-initial-capacity)
          ast-expr-span-record-initial-capacity]
        [(> capacity ast-expr-span-record-segment-size)
          ast-expr-span-record-segment-size]
        [else capacity])]
    (ast-expr-span-table-word-set!
      table
      (+ ast-expr-span-record-max-segments 2)
      owner)
    (ast-expr-span-table-word-set! table 0 first)
    (ast-expr-span-table-word-set! table 1 first)
    (ast-expr-span-table-word-set!
      table
      2
      (ast-expr-span-segment-new owner first))
    table))

;; Copy segment 0 into one of exactly REQUESTED records (at most a full
;; segment; never shrinking it). Every alias reads the shared table header;
;; the superseded data copy stays under one segment.
;; Segment 0 only grows while it is the table's last segment.
(define (ast-expr-span-table-grow-first-to!
  [table : i64]
  [owner : i64]
  [requested : i64]) : unit
  (let
    [old-capacity : i64 (ast-expr-span-table-word table 1)]
    [old-base : i64 (ast-expr-span-table-word table 2)]
    [capacity : i64
      (if (> requested ast-expr-span-record-segment-size)
        ast-expr-span-record-segment-size
        requested)]
    (when
      (> capacity old-capacity)
      (let
        [new-base : i64 (ast-expr-span-segment-new owner capacity)]
        ;; The table is shared by all snapshots. Old segment-zero addresses
        ;; never escape, so copying packed slots preserves unique overflow owners.
        (for [index (iterator.range 0 old-capacity)]
          (let
            [word : i64 (* index 2)]
            (unsafe
              (ptr-write!
                (ptr-offset (int->ptr new-base : (MutPtr i64)) word)
                (ptr-read (ptr-offset (int->ptr old-base : (Ptr i64)) word)))
              (ptr-write!
                (ptr-offset (int->ptr new-base : (MutPtr i64)) (+ word 1))
                (ptr-read
                  (ptr-offset (int->ptr old-base : (Ptr i64)) (+ word 1)))))))
        (ast-expr-span-table-word-set! table 2 new-base)
        (ast-expr-span-table-word-set! table 1 capacity)
        (ast-expr-span-table-word-set! table 0 capacity)))))

;: Make record INDEX of TABLE addressable: grow segment 0 by doubling while it
;: is below a full segment, otherwise add the missing segments (never copying).
(define (ast-expr-span-table-ensure! [table : i64] [owner : i64] [index : i64]) : unit
  (unless
    (< index (ast-expr-span-table-capacity table))
    (let
      [segment : i64 (shr index ast-expr-span-record-segment-shift)]
      (when
        (>= segment ast-expr-span-record-max-segments)
        (io.panic "AST span records exceed their segment table"))
      (if (= segment 0)
        (let
          [capacity : i64 (ast-expr-span-table-word table 1)]
          (while (<= capacity index)
            (set! capacity (* capacity 2)))
          (ast-expr-span-table-grow-first-to! table owner capacity))
        (begin
          (ast-expr-span-table-grow-first-to!
            table
            owner
            ast-expr-span-record-segment-size)
          (for [missing (iterator.range 1 (+ segment 1))]
            (when
              (= (ast-expr-span-table-word table (+ missing 2)) 0)
              (ast-expr-span-table-word-set!
                table
                (+ missing 2)
                (ast-expr-span-segment-new
                  owner
                  ast-expr-span-record-segment-size))))
          (ast-expr-span-table-word-set!
            table
            0
            (* (+ segment 1) ast-expr-span-record-segment-size)))))))

(define (ast-source-span-encloses?
  [outer : AstSourceSpan]
  [inner : AstSourceSpan]) : bool
  (and
    (or
      (< outer.start-line inner.start-line)
      (and
        (= outer.start-line inner.start-line)
        (<= outer.start-col inner.start-col)))
    (or
      (> outer.end-line inner.end-line)
      (and (= outer.end-line inner.end-line) (>= outer.end-col inner.end-col)))))

(define (ast-source-span-eq? [a : AstSourceSpan] [b : AstSourceSpan]) : bool
  (and
    (= a.start-line b.start-line)
    (= a.start-col b.start-col)
    (= a.end-line b.end-line)
    (= a.end-col b.end-col)))

(define (ast-expr-span-slot-biased-segment-base
  [segment : (& (__tl_dyn-array i32))]
  [segment-index : i64]) : i64
  (-
    (cast
      (unsafe
        (ptr->int
          (ptr-cast
            (__tl_array-data
              (owned_view.compiler-owned-reference-shared-view segment))
            : (Ptr u8))))
      : i64)
    (* segment-index ast-expr-span-slot-segment-bytes)))

(define (ast-expr-span-slot-get-from-bases [segment-bases : i64] [id : i64]) : i64
  (let
    [biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr segment-bases : (Ptr i64))
            (shr id ast-expr-node-pool-segment-shift))))]
    (cfg
      test
      (when
        (= biased-base 0)
        (io.panic "AST source spans consumed by compaction")))
    (cast
      (unsafe
        (ptr-read
          (int->ptr (+ biased-base (* id ast-expr-span-slot-bytes)) : (Ptr i32))))
      : i64)))

;: Store span slot `id` inline. The per-push span paths use this directly;
;: every other writer goes through `ast-expr-span-slot-set-in-bases!`.
(defmacro (ast-expr-span-slot-store!
  [segment-bases : Expr]
  [id : Expr]
  [value : Expr]) : Expr
  `(let
    [slot-bases : i64 ,segment-bases]
    [slot-id : i64 ,id]
    [slot-value : i64 ,value]
    [slot-biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr slot-bases : (Ptr i64))
            (shr slot-id ast-expr-node-pool-segment-shift))))]
    (unsafe
      (ptr-write!
        (int->ptr
          (+ slot-biased-base (* slot-id ast-expr-span-slot-bytes))
          : (MutPtr i32))
        (cast slot-value : i32)))))

(define (ast-expr-span-slot-set-in-bases!
  [segment-bases : i64]
  [id : i64]
  [value : i64]) : unit
  (ast-expr-span-slot-store! segment-bases id value))

;; --- node row strides: the single source of truth ---
;; `size-of` on an enum type value reports the handle width, not the compiler's
;; inline enum representation, so the inline row stride has to be stated here
;; and kept aligned with the compiler's own layout. These two numbers are
;; load-bearing POINTER ARITHMETIC, not bookkeeping: every unchecked pool load
;; and store multiplies an id by them, and the biased-base tables subtract a
;; segment multiple of them from each segment's real data pointer. A value that
;; disagrees with the compiler's layout produces wrong addresses silently --
;; memory corruption, not a type error. `ast-node-stride-pinned?` cross-checks
;; both against the layout the compiler actually gives an array slot.
;;
;; They are macros that expand to a compile-time constant, so every use carries
;; an immediate, not a call. In particular the segment-bases getters' lowered
;; bodies stay small enough for the single-block inliner, which prices them
;; before any pass could fold a call away. A literal-initialised global is not
;; used: naming the stride that way perturbed the seed compiler's inliner, so
;; that stage1 miscompiled `tc-move-check-expr`.
(defmacro (ast-expr-node-bytes) : Expr
  '(comptime
    (if (= (size-of (type String)) 16)
      40
      32)))

(define (ast-expr-node-words) : i64
  (/ (ast-expr-node-bytes) 8))

(defmacro (ast-type-node-bytes) : Expr
  '24)

;; Raw expression-node read keyed by the pool's segment-bases pointer rather
;; than a pool value, mirroring `ast-type-segment-bases-get` on the type side.
(define (ast-expr-segment-bases-get [segment-bases : i64] [id : i64]) : AstExpr
  (unsafe
    (ptr-read
      (int->ptr
        (+
          (ptr-read
            (ptr-offset
              (int->ptr segment-bases : (Ptr i64))
              (shr id ast-expr-node-pool-segment-shift)))
          (* id (ast-expr-node-bytes)))
        : (Ptr AstExpr)))))

;; Raw type-node read keyed by the pool's segment-bases pointer rather than a
;; pool value. Identical addressing to `ty-node-get`.
(define (ast-type-segment-bases-get [segment-bases : i64] [id : i64]) : AstType
  (unsafe
    (ptr-read
      (int->ptr
        (+
          (ptr-read
            (ptr-offset (int->ptr segment-bases : (Ptr i64)) (shr id 10)))
          (* id (ast-type-node-bytes)))
        : (Ptr AstType)))))

(define ast-expr-node-pool-segment-bytes : i64
  ;; Arena allocation per segment, plus the array's separately profiled
  ;; 16-byte header.
  (* ast-expr-node-pool-segment-size (ast-expr-node-bytes)))
(define ast-type-node-pool-segment-bytes : i64
  (* ast-type-node-pool-segment-size (ast-type-node-bytes)))
(define ast-node-pool-max-segments : i64
  ;; Preserve the former type pool's practical four-million-node ceiling while
  ;; keeping the fixed base table small (32 KiB per pool).
  4096)

;; --- sentinel encodings for the AstExpr row ---
;; `AstExpr.Borrow` carries a single i64 instead of an inline
;; `AstBorrowLifetime`, which would widen the row, with -1 as the "absent"
;; encoding, which is safe because a borrow lifetime name is an intern id (>= 0).
(define ast-borrow-lifetime-id-absent : i64
  -1)

(define (ast-borrow-lifetime-to-id [lifetime : AstBorrowLifetime]) : i64
  (match lifetime
    [(Inferred) ast-borrow-lifetime-id-absent]
    [(Named name) name]))

(define (ast-borrow-lifetime-from-id [id : i64]) : AstBorrowLifetime
  (if (< id 0)
    (Inferred)
    (Named id)))

(define (ast-node-pool-segment-base-table-new) : (__tl_dyn-array i64)
  (__tl_make-array i64 (+ ast-node-pool-max-segments 1)))

;; Expression storage has exactly one allocation cursor, kept in two words
;; after its segment-base slots. Every value copy of an expression pool state,
;; the global compatibility mirror, and every context cell over the same
;; storage share that table, so they share one next id and one segment count;
;; the `count`/`segment-count` fields of a state value are caches. A node id is
;; issued once, so a stale alias appends instead of overwriting a newer node.
;; Only an explicit truncation moves the cursor back, and never past the end.
(define ast-expr-pool-cursor-count-slot : i64
  ast-node-pool-max-segments)
(define ast-expr-pool-cursor-segments-slot : i64
  (+ ast-node-pool-max-segments 1))

(define (ast-expr-node-pool-segment-base-table-new [segment-count : i64]) : (__tl_dyn-array
    i64)
  (let
    [table : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ ast-node-pool-max-segments 2))]
    (set! (array-ref table ast-expr-pool-cursor-segments-slot) segment-count)
    table))

(define (ast-expr-pool-cursor-get [bases : i64] [slot : i64]) : i64
  (unsafe
    (ptr-read (ptr-offset (int->ptr bases : (Ptr i64)) slot))))

(define (ast-expr-pool-cursor-set! [bases : i64] [slot : i64] [value : i64]) : unit
  (unsafe
    (ptr-write! (ptr-offset (int->ptr bases : (MutPtr i64)) slot) value)))

(define (ast-expr-pool-cursor-count [bases : i64]) : i64
  (ast-expr-pool-cursor-get bases ast-expr-pool-cursor-count-slot))

(define (ast-expr-pool-cursor-segments [bases : i64]) : i64
  (ast-expr-pool-cursor-get bases ast-expr-pool-cursor-segments-slot))

;; Install backing node and span-slot segments until `id` is addressable,
;; using the shared segment count so a stale alias never replaces a segment.
;; Returns the storage arena holding the segments.
(define (ast-expr-pool-cursor-cover!
  [bases : i64]
  [span-slot-bases : i64]
  [storage-arena : i64]
  [id : i64]) : i64
  (let
    [storage-root : i64 storage-arena]
    (while (>=
      id
      (* (ast-expr-pool-cursor-segments bases) ast-expr-node-pool-segment-size))
      (let
        [segment-index : i64 (ast-expr-pool-cursor-segments bases)]
        (if (>= segment-index ast-node-pool-max-segments)
          (ci.intern-runtime-abort-string
            "tl: expression pool segment table exhausted\n")
          unit)
        (if (= storage-root 0)
          (set! storage-root (arena.tl_arena_make))
          unit)
        (let
          [new-segment : (__tl_dyn-array AstExpr)
            (in-arena
              (unsafe
                (arena.from-raw-handle storage-root))
              (__tl_make-array AstExpr ast-expr-node-pool-segment-size))]
          [new-span-slots : (__tl_dyn-array i32)
            (in-arena
              (unsafe
                (arena.from-raw-handle storage-root))
              (__tl_make-array i32 ast-expr-node-pool-segment-size))]
          (unsafe
            (ptr-write!
              (ptr-offset (int->ptr bases : (MutPtr i64)) segment-index)
              (ast-expr-node-pool-biased-segment-base new-segment segment-index)))
          (unsafe
            (ptr-write!
              (ptr-offset
                (int->ptr span-slot-bases : (MutPtr i64))
                segment-index)
              (ast-expr-span-slot-biased-segment-base
                new-span-slots
                segment-index)))
          (ast-expr-pool-cursor-set!
            bases
            ast-expr-pool-cursor-segments-slot
            (+ segment-index 1)))))
    storage-root))

(define (ast-expr-pool-cursor-claim! [bases : i64]) : i64
  (let
    [id : i64 (ast-expr-pool-cursor-count bases)]
    (ast-expr-pool-cursor-set! bases ast-expr-pool-cursor-count-slot (+ id 1))
    id))

(define (ast-expr-pool-cursor-truncate! [bases : i64] [mark : i64]) : unit
  (if (or (< mark 0) (> mark (ast-expr-pool-cursor-count bases)))
    (ci.intern-runtime-abort-string
      "tl: expression pool truncate mark outside the live length\n")
    (ast-expr-pool-cursor-set! bases ast-expr-pool-cursor-count-slot mark)))

(define (ast-expr-node-pool-biased-segment-base
  [segment : (& (__tl_dyn-array AstExpr))]
  [segment-index : i64]) : i64
  (-
    (cast
      (unsafe
        (ptr->int
          (ptr-cast
            (__tl_array-data
              (owned_view.compiler-owned-reference-shared-view segment))
            : (Ptr u8))))
      : i64)
    (* segment-index ast-expr-node-pool-segment-bytes)))

(define ast-node-pool-first-segment : (__tl_dyn-array AstExpr)
  (__tl_make-array AstExpr ast-expr-node-pool-segment-size))
(define ast-node-pool-segment-bases : i64
  (let
    [bases : (__tl_dyn-array i64) (ast-expr-node-pool-segment-base-table-new 1)]
    (set!
      (array-ref bases 0)
      (ast-expr-node-pool-biased-segment-base (& ast-node-pool-first-segment) 0))
    (cast
      (unsafe
        (ptr->int (ptr-cast (__tl_array-data bases) : (Ptr u8))))
      : i64)))
(define ast-node-pool-segment-count : i64
  1)

;; The compatibility pool mirrors every expression segment with a provenance
;; slot segment.  Sparse record payloads live in the pool's base arena and grow
;; independently of the dense slot index.
(define ast-node-span-slot-first-segment : (__tl_dyn-array i32)
  (__tl_make-array i32 ast-expr-node-pool-segment-size))
(define ast-node-span-slot-segment-bases : i64
  (let
    [bases : (__tl_dyn-array i64) (ast-node-pool-segment-base-table-new)]
    (set!
      (array-ref bases 0)
      (ast-expr-span-slot-biased-segment-base
        (& ast-node-span-slot-first-segment)
        0))
    (cast
      (unsafe
        (ptr->int (ptr-cast (__tl_array-data bases) : (Ptr u8))))
      : i64)))
(define ast-node-canonical-span-records : i64
  (ast-expr-span-table-new
    (arena.tl_arena_current)
    ast-expr-span-record-initial-capacity))
(define ast-node-respan-records : i64
  (ast-expr-span-table-new
    (arena.tl_arena_current)
    ast-expr-span-record-initial-capacity))

;; The program (base) arena, captured at global-init while it is the
;; active arena (the seed make-array above proves an allocation has happened, so
;; this is the real base handle, not the pre-allocation 0 sentinel). The node
;; pools live here for the whole program; a grow MUST allocate the new backing
;; array here too, otherwise -- if the grow fires while a transient scratch arena
;; is active (lowering/optimize) -- the regrown global array is freed when that
;; scratch arena is destroyed, leaving the pool dangling (a non-deterministic
;; use-after-free).
(define node-pool-base-arena : i64
  (arena.tl_arena_current))

;; Stable identity of the installed pool arena. Unlike `node-pool-base-arena`,
;; this does not advance when payload persistence grows the arena chain.
(define node-pool-owner-arena : i64
  node-pool-base-arena)
(define ast-node-pool-storage-arena : i64
  0)
(define ast-node-pool-count : i64
  0)

(define (node-pool-segment-count-for-capacity
  [capacity : i64]
  [segment-size : i64]) : i64
  (let
    [normalized : i64
      (if (< capacity 1)
        1
        capacity)]
    [segments : i64 (/ (+ normalized (- segment-size 1)) segment-size)]
    (if (> segments ast-node-pool-max-segments)
      ast-node-pool-max-segments
      segments)))

;: Current node count (also the next AstNodeId that ast-node-push will assign).
(define (ast-node-pool-len) : i64
  (ast-expr-pool-cursor-count ast-node-pool-segment-bases))

(define (ast-expr-semantic-node-from-bases-fuel
  [expr-segment-bases : i64]
  [count : i64]
  [id : i64]
  [fuel : i64]) : i64
  ;; Loaded rows are normally backward-pointing, but ownership-preserving
  ;; in-place rewrites may legally copy a wrapper whose child has a later id.
  ;; Bounds plus finite fuel admit that case while cycles still fail closed.
  (if (or (< id 0) (>= id count) (<= fuel 0))
    -1
    ;; The row view is consumed by this match before recursion. This walker
    ;; never installs, resets, grows, or rewrites an expression pool, so no
    ;; view survives a generation or exact-row mutation boundary.
    (match (ast-expr-segment-bases-shared-view expr-segment-bases id)
      [(MacroExpansion inner _ _)
        (if (or (< inner 0) (>= inner count) (= inner id))
          -1
          (ast-expr-semantic-node-from-bases-fuel
            expr-segment-bases
            count
            inner
            (- fuel 1)))]
      [_ id])))

(define (ast-expr-semantic-node-from-bases
  [expr-segment-bases : i64]
  [count : i64]
  [id : i64]) : i64
  (ast-expr-semantic-node-from-bases-fuel
    expr-segment-bases
    count
    id
    (if (< count ast-expr-semantic-wrapper-fuel-limit)
      count
      ast-expr-semantic-wrapper-fuel-limit)))

;; In-place rewrites of persistent nodes (#8757). A session that caches parsed
;; programs (the LSP, `typelisp test`, `typelisp doc`) keeps them below its AST
;; floor across checks, but typecheck rewrites some parsed nodes in place: a
;; dotted local field becomes a projection whose children are new nodes above
;; the floor. The next reset discards those children, and the cached node would
;; then point at whatever the next parse puts there. So every write to a node
;; below the protected floor first records the node's words and span slot at
;; their addresses, and the session restores them, newest first, before it
;; resets the pool to that floor: each check sees its cached programs exactly as
;; parsed. A floor of 0 protects nothing and drops the journal.
(define ast-node-protected-journal-stride : i64
  (+ (ast-expr-node-words) 4))
(define ast-node-protected-floor : i64
  0)
(define ast-node-protected-journal : (__tl_dyn-array i64)
  (__tl_make-array i64 0))
(define ast-node-protected-journal-len : i64
  0)

;: Protect nodes below `floor` from in-place rewrites outliving a reset to it.
(define (ast-node-protected-floor-set! [floor : i64]) : unit
  (set! ast-node-protected-floor floor)
  (when (<= floor 0) (set! ast-node-protected-journal-len 0)))

;: Entries waiting for `ast-node-protected-restore!`.
(define (ast-node-protected-journal-count) : i64
  ast-node-protected-journal-len)

(define (ast-node-protected-journal-grow!) : unit
  (let
    [old-capacity : i64 (array-length ast-node-protected-journal)]
    [new-capacity : i64
      (if (< old-capacity ast-node-protected-journal-stride)
        (* 64 ast-node-protected-journal-stride)
        (* old-capacity 2))]
    [next : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle node-pool-base-arena))
        (__tl_make-array i64 new-capacity))]
    [used : i64
      (* ast-node-protected-journal-len ast-node-protected-journal-stride)]
    (for [i (iterator.range 0 used)]
      (set! (array-ref next i) (array-ref ast-node-protected-journal i)))
    (set! ast-node-protected-journal next)))

;; Record node `id`, stored at address `dest` with its span slot in
;; `slot-bases` holding `prior-slot`, before a write replaces it.
(define (ast-node-protected-note!
  [id : i64]
  [dest : i64]
  [slot-bases : i64]
  [prior-slot : i64]) : unit
  (when
    (< id ast-node-protected-floor)
    (when
      (>
        (*
          (+ ast-node-protected-journal-len 1)
          ast-node-protected-journal-stride)
        (array-length ast-node-protected-journal))
      (ast-node-protected-journal-grow!))
    (let
      [at : i64
        (* ast-node-protected-journal-len ast-node-protected-journal-stride)]
      [source : (Ptr i64)
        (unsafe
          (int->ptr dest : (Ptr i64)))]
      [words : i64 (ast-expr-node-words)]
      (set! (array-ref ast-node-protected-journal at) dest)
      (for [word (iterator.range 0 words)]
        (set!
          (array-ref ast-node-protected-journal (+ at (+ word 1)))
          (unsafe
            (ptr-read (ptr-offset source word)))))
      (set!
        (array-ref ast-node-protected-journal (+ at (+ words 1)))
        slot-bases)
      (set! (array-ref ast-node-protected-journal (+ at (+ words 2))) id)
      (set!
        (array-ref ast-node-protected-journal (+ at (+ words 3)))
        prior-slot)
      (+= ast-node-protected-journal-len 1))))

;: Undo every recorded in-place write, newest first, and empty the journal.
(define (ast-node-protected-restore!) : unit
  (let
    [words : i64 (ast-expr-node-words)]
    (while (> ast-node-protected-journal-len 0)
      (-= ast-node-protected-journal-len 1)
      (let
        [at : i64
          (* ast-node-protected-journal-len ast-node-protected-journal-stride)]
        [dest : (MutPtr i64)
          (unsafe
            (int->ptr (array-ref ast-node-protected-journal at) : (MutPtr i64)))]
        (for [word (iterator.range 0 words)]
          (unsafe
            (ptr-write!
              (ptr-offset dest word)
              (array-ref ast-node-protected-journal (+ at (+ word 1))))))
        (ast-expr-span-slot-set-in-bases!
          (array-ref ast-node-protected-journal (+ at (+ words 1)))
          (array-ref ast-node-protected-journal (+ at (+ words 2)))
          (array-ref ast-node-protected-journal (+ at (+ words 3))))))))

;; Only the newest row receives its own provenance. Its id also marks
;; the rollback boundary for the canonical record and optional ReSpan.
(defmacro (ast-expr-attach-span!
  [cell : Expr]
  [view : Expr]
  [located : Expr]
  [viewed? : Expr]
  [view-span : Expr]) : unit
  `(let
    [attach-cell : (MutPtr AstExprNodePoolState) ,cell]
    [base-arena : i64
      (unsafe
        (deref attach-cell).base-arena)]
    [span-slots : i64
      (unsafe
        (deref attach-cell).span-slot-segment-bases)]
    [canonical-records : i64
      (unsafe
        (deref attach-cell).canonical-span-records)]
    [respan-records : i64
      (unsafe
        (deref attach-cell).respan-records)]
    [attach-view : i64 ,view]
    [index : i64 (ast-expr-span-table-count canonical-records)]
    (when
      (>= index (ast-expr-span-table-capacity canonical-records))
      (ast-expr-span-table-ensure! canonical-records base-arena index))
    (ast-expr-canonical-record-set!
      canonical-records
      index
      (AstExprCanonicalSpanRecord
        (cast attach-view : i32)
        (cast attach-view : i32)
        ,located))
    (ast-expr-span-table-set-count! canonical-records (+ index 1))
    (if ,viewed?
      (let
        [view-index : i64 (ast-expr-span-table-count respan-records)]
        (when
          (>= view-index (ast-expr-span-table-capacity respan-records))
          (ast-expr-span-table-ensure! respan-records base-arena view-index))
        (ast-expr-respan-record-set!
          respan-records
          view-index
          (AstExprReSpan
            (cast attach-view : i32)
            (cast (- 0 (+ index 1)) : i32)
            ,view-span))
        (ast-expr-span-table-set-count! respan-records (+ view-index 1))
        (ast-expr-span-slot-store!
          span-slots
          attach-view
          (- 0 (+ view-index 1))))
      (ast-expr-span-slot-store! span-slots attach-view (+ index 1)))))

;; Whether SLOT, the span slot of the row at ID, is the row's own provenance
;; rather than a copy of its expansion child's.
(define (ast-expr-span-slot-own?
  [slot : i64]
  [id : i64]
  [canonical-records : i64]
  [respan-records : i64]) : bool
  (if (> slot 0)
    (and
      (<= slot (ast-expr-span-table-count canonical-records))
      (= (ast-expr-packed-span-record-node canonical-records (- slot 1) 0) id))
    (if (< slot 0)
      (let
        [index : i64 (- (- 0 slot) 1)]
        (and
          (< index (ast-expr-span-table-count respan-records))
          (= (ast-expr-packed-span-record-node respan-records index 0) id)))
      false)))

(defmacro (ast-expr-span-note-impl!
  [span-slots : Expr]
  [canonical-records : Expr]
  [respan-records : Expr]
  [pool-len : Expr]
  [id : Expr]
  [node : Expr]) : unit
  `(match ,node
    [(MacroExpansion inner _ _)
      (let
        [span-pool-len : i64 ,pool-len]
        [inner-slot : i64
          (if (or (< inner 0) (>= inner span-pool-len))
            0
            (ast-expr-span-slot-get-from-bases ,span-slots inner))]
        [valid? : bool
          (if (> inner-slot 0)
            (<= inner-slot (ast-expr-span-table-count ,canonical-records))
            (and
              (< inner-slot 0)
              (<= (- 0 inner-slot) (ast-expr-span-table-count ,respan-records))))]
        (ast-expr-span-slot-store!
          ,span-slots
          ,id
          (if valid?
            inner-slot
            0)))]
    [_ unit]))

(define (ast-expr-span-note-active! [id : i64] [node : (& AstExpr)]) : unit
  (ast-expr-span-note-impl!
    ast-node-span-slot-segment-bases
    ast-node-canonical-span-records
    ast-node-respan-records
    (ast-node-pool-len)
    id
    node))

;: Append `node` to the active pool and return its AstNodeId.
(define (ast-node-push-active [node : AstExpr]) : i64
  (let
    [bases : i64 ast-node-pool-segment-bases]
    [claimed : i64 (ast-expr-pool-cursor-claim! bases)]
    (set!
      ast-node-pool-storage-arena
      (ast-expr-pool-cursor-cover!
        bases
        ast-node-span-slot-segment-bases
        ast-node-pool-storage-arena
        claimed))
    (set! ast-node-pool-segment-count (ast-expr-pool-cursor-segments bases))
    (let
      [id : i64 claimed]
      [biased-base : i64
        (unsafe
          (ptr-read
            (ptr-offset
              (int->ptr ast-node-pool-segment-bases : (Ptr i64))
              (shr id ast-expr-node-pool-segment-shift))))]
      [dest : (MutPtr i64)
        (unsafe
          (int->ptr (+ biased-base (* id (ast-expr-node-bytes))) : (MutPtr i64)))]
      [source : (Ptr i64)
        (unsafe
          (int->ptr (ast-place-address node) : (Ptr i64)))]
      [storage-tag : i64
        (unsafe
          (ptr-read source))]
      (unsafe
        (ptr-write! dest (ptr-read source))
        (ptr-write! (ptr-offset dest 1) (ptr-read (ptr-offset source 1)))
        (ptr-write! (ptr-offset dest 2) (ptr-read (ptr-offset source 2)))
        (ptr-write! (ptr-offset dest 3) (ptr-read (ptr-offset source 3)))
        (when
          (= (comptime (size-of (type String))) 16)
          (ptr-write! (ptr-offset dest 4) (ptr-read (ptr-offset source 4)))))
      (set! ast-node-pool-count (+ id 1))
      ;; A truncated slot can still contain its prior generation's index.
      (ast-expr-span-slot-set-in-bases! ast-node-span-slot-segment-bases id 0)
      ;; Avoid a full AstExpr variant dispatch on the overwhelmingly common
      ;; non-wrapper push path. The inline tag is already in the source row
      ;; copied above; only the provenance-bearing variant needs work.
      (if (= storage-tag ast-expr-macro-expansion-storage-tag)
        (ast-expr-span-note-active! id (& node))
        unit)
      (ast-node-pool-active-context-capture-expr!)
      id)))

;: Append `node` to the selected AST pool and return its AstNodeId.
(define (ast-node-push [node : AstExpr]) : i64
  (if ast-node-pool-compat-context-explicit?
    (ast-node-pool-context-expr-push
      (array-ref ast-node-pool-compat-context-cell 0)
      node)
    (ast-node-push-active node)))

;: Read the node at `id` from the installed AST pool.
;;
;; IDs below `count` prove both indices valid. Avoid two redundant bounds checks
;; in this hottest compiler operation, but cast through bytes so pointer offset
;; uses AstExpr's real inline stride (`ast-expr-node-bytes`) rather than
;; pointer-word stride.
;; Compatibility contexts install their backing state at the context boundary,
;; keeping the path branch-free.
(define (ast-node-get [id : i64]) : AstExpr
  (let
    [biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr ast-node-pool-segment-bases : (Ptr i64))
            (shr id ast-expr-node-pool-segment-shift))))]
    (unsafe
      (ptr-read
        (int->ptr (+ biased-base (* id (ast-expr-node-bytes))) : (Ptr AstExpr))))))

;: Overwrite the node at `id` in the selected AST pool (used when a node is
;; rewritten in place).
(define (ast-node-set! [id : i64] [node : AstExpr]) : unit
  (if ast-node-pool-compat-context-explicit?
    (ast-node-pool-context-expr-set!
      (array-ref ast-node-pool-compat-context-cell 0)
      id
      (& node))
    (let
      [biased-base : i64
        (unsafe
          (ptr-read
            (ptr-offset
              (int->ptr ast-node-pool-segment-bases : (Ptr i64))
              (shr id ast-expr-node-pool-segment-shift))))]
      [dest : (MutPtr i64)
        (unsafe
          (int->ptr (+ biased-base (* id (ast-expr-node-bytes))) : (MutPtr i64)))]
      [source : (Ptr i64)
        (unsafe
          (int->ptr (ast-place-address node) : (Ptr i64)))]
      [prior-slot : i64
        (ast-expr-span-slot-get-from-bases ast-node-span-slot-segment-bases id)]
      (ast-node-protected-note!
        id
        (+ biased-base (* id (ast-expr-node-bytes)))
        ast-node-span-slot-segment-bases
        prior-slot)
      (unsafe
        (ptr-write! dest (ptr-read source))
        (ptr-write! (ptr-offset dest 1) (ptr-read (ptr-offset source 1)))
        (ptr-write! (ptr-offset dest 2) (ptr-read (ptr-offset source 2)))
        (ptr-write! (ptr-offset dest 3) (ptr-read (ptr-offset source 3)))
        (when
          (= (comptime (size-of (type String))) 16)
          (ptr-write! (ptr-offset dest 4) (ptr-read (ptr-offset source 4)))))
      ;; An in-place rewrite keeps the row's own source provenance. Only an
      ;; expansion frame without one takes its child's provenance.
      (match (& node)
        [(MacroExpansion _ _ _)
          (when
            (not
              (ast-expr-span-slot-own?
                prior-slot
                id
                ast-node-canonical-span-records
                ast-node-respan-records))
            (ast-expr-span-slot-set-in-bases!
              ast-node-span-slot-segment-bases
              id
              0)
            (ast-expr-span-note-active! id (& node))
            (ast-node-pool-active-context-capture-expr!))]
        [_ unit]))))

;: Truncate the pool back to `mark` nodes (used to discard nodes from a failed
;: parse). Reset to 0 between compiles so a fresh compile reuses its segments.
(define (ast-expr-span-reset-to!
  [span-slots : i64]
  [canonical-records : i64]
  [respan-records : i64]
  [live-count : i64]
  [mark : i64]) : unit
  (if (= mark 0)
    (begin
      ;; Reused ids clear their own slots on push, so the common whole-compile
      ;; reset is O(1) even for a million-node pool.
      (ast-expr-span-table-set-count! canonical-records 0)
      (ast-expr-span-table-set-count! respan-records 0))
    (let
      [canonical-count : i64 (ast-expr-span-table-count canonical-records)]
      [respan-count : i64 (ast-expr-span-table-count respan-records)]
      ;; Records are appended in owner order, so a rollback touches only
      ;; the discarded suffix and the records whose owner lies in it.
      (for [id (iterator.range mark live-count)]
        (ast-expr-span-slot-set-in-bases! span-slots id 0))
      (while (and
        (> canonical-count 0)
        (>=
          (cast
            (__tl-project-field
              (ast-expr-canonical-record-get
                canonical-records
                (- canonical-count 1))
              owner-node)
            : i64)
          mark))
        (let
          [record : AstExprCanonicalSpanRecord
            (ast-expr-canonical-record-get
              canonical-records
              (- canonical-count 1))]
          [semantic : i64 (cast record.semantic-node : i64)]
          (if (and
            (< semantic mark)
            (=
              (ast-expr-span-slot-get-from-bases span-slots semantic)
              canonical-count))
            (ast-expr-span-slot-set-in-bases! span-slots semantic 0)
            unit)
          (-= canonical-count 1)))
      (while (and
        (> respan-count 0)
        (>=
          (cast
            (__tl-project-field
              (ast-expr-respan-record-get respan-records (- respan-count 1))
              view-node)
            : i64)
          mark))
        (-= respan-count 1))
      (ast-expr-span-table-set-count! canonical-records canonical-count)
      (ast-expr-span-table-set-count! respan-records respan-count))))

(define (ast-expr-span-reset-active-to! [mark : i64]) : unit
  (ast-expr-span-reset-to!
    ast-node-span-slot-segment-bases
    ast-node-canonical-span-records
    ast-node-respan-records
    (ast-node-pool-len)
    mark))

(define (ast-node-pool-truncate! [mark : i64]) : unit
  (ast-expr-span-reset-active-to! mark)
  (ast-expr-pool-cursor-truncate! ast-node-pool-segment-bases mark)
  (set! ast-node-pool-count mark)
  (ast-node-pool-active-context-capture-expr!))

(define (ast-node-pool-reset-to! [mark : i64]) : unit
  (ast-node-pool-truncate! mark))

(define (ast-node-pool-reset!) : unit
  (ast-node-pool-truncate! 0))

;; State-owned expression node pools are the migration substrate for compiler
;; workers. The current compiler hot path still uses the process-global wrappers
;; above until parser/typechecker/driver state is threaded through every call.
(defstruct AstExprNodePoolState
  (segment-bases i64)
  (count i64)
  (base-arena i64)
  (storage-arena i64)
  (segment-count i64)
  (span-slot-segment-bases i64)
  ;; Record table addresses (see `ast-expr-span-table-new`).
  (canonical-span-records i64)
  (respan-records i64))

(define (ast-expr-node-pool-state-with-base-arena
  [pool : AstExprNodePoolState]
  [base-arena : i64]) : AstExprNodePoolState
  (AstExprNodePoolState
    pool.segment-bases
    pool.count
    base-arena
    pool.storage-arena
    pool.segment-count
    pool.span-slot-segment-bases
    pool.canonical-span-records
    pool.respan-records))

(defenum AstExprNodePoolPushResult
  (AstExprNodePoolPushOk AstExprNodePoolState i64))

(define (node-pool-state-normalize-capacity [capacity : i64]) : i64
  (if (< capacity 1)
    1
    capacity))

(define (ast-expr-node-pool-state-init [capacity : i64] [base-arena : i64]) : AstExprNodePoolState
  (let
    [segment-count : i64
      (node-pool-segment-count-for-capacity
        capacity
        ast-expr-node-pool-segment-size)]
    [segment-bases : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle base-arena))
        (ast-expr-node-pool-segment-base-table-new segment-count))]
    [span-slot-segment-bases : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle base-arena))
        (ast-node-pool-segment-base-table-new))]
    [canonical-span-records : i64
      (ast-expr-span-table-new base-arena ast-expr-span-record-initial-capacity)]
    [respan-records : i64
      (ast-expr-span-table-new base-arena ast-expr-span-record-initial-capacity)]
    [storage-root : i64 (ast-node-pool-arena-make)]
    (for [segment-index (iterator.range 0 segment-count)]
      (let
        [segment : (__tl_dyn-array AstExpr)
          (in-arena
            (unsafe
              (arena.from-raw-handle storage-root))
            (__tl_make-array AstExpr ast-expr-node-pool-segment-size))]
        [span-slots : (__tl_dyn-array i32)
          (in-arena
            (unsafe
              (arena.from-raw-handle storage-root))
            (__tl_make-array i32 ast-expr-node-pool-segment-size))]
        (set!
          (array-ref segment-bases segment-index)
          (ast-expr-node-pool-biased-segment-base (& segment) segment-index))
        (set!
          (array-ref span-slot-segment-bases segment-index)
          (ast-expr-span-slot-biased-segment-base (& span-slots) segment-index))))
    (AstExprNodePoolState
      (cast
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data segment-bases) : (Ptr u8))))
        : i64)
      0
      base-arena
      storage-root
      segment-count
      (cast
        (unsafe
          (ptr->int
            (ptr-cast (__tl_array-data span-slot-segment-bases) : (Ptr u8))))
        : i64)
      canonical-span-records
      respan-records)))

(define (ast-expr-node-pool-state-create [capacity : i64]) : AstExprNodePoolState
  (ast-expr-node-pool-state-init capacity (arena.tl_arena_current)))

(define (ast-expr-node-pool-state-len [pool : (& pool AstExprNodePoolState)]) : i64
  (ast-expr-pool-cursor-count pool.segment-bases))

(define (ast-expr-node-pool-state-span-reset-to
  [pool : AstExprNodePoolState]
  [mark : i64]) : AstExprNodePoolState
  (ast-expr-span-reset-to!
    pool.span-slot-segment-bases
    pool.canonical-span-records
    pool.respan-records
    (ast-expr-node-pool-state-len pool)
    mark)
  (set! pool.count mark)
  pool)

(define (ast-expr-node-pool-state-reset-to
  [pool : AstExprNodePoolState]
  [mark : i64]) : AstExprNodePoolState
  (let
    [reset : AstExprNodePoolState
      (ast-expr-node-pool-state-span-reset-to pool mark)]
    (ast-expr-pool-cursor-truncate! reset.segment-bases mark)
    reset))

;; Hot explicit-owner pushes mutate the one-element pool cell directly. The
;; segment table is stable for the owner's lifetime: growth (the shared cursor cover) installs a fresh
;; segment before `id` is resolved, and no node reference is kept across that
;; growth or a later reset. This avoids rebuilding and returning the 8-field
;; state value for every expression while retaining the value API below for
;; snapshot-oriented callers and tests.
(define (ast-expr-node-pool-state-canonical-records-reserve-in-place!
  [pool : (&mut pool AstExprNodePoolState)]
  [capacity : i64]) : unit
  ;; Segments past the first grow without copying, so a reserve only sizes
  ;; segment 0, exactly, up to one full segment: a large expected pool starts
  ;; with a full first segment instead of doubling through the small sizes.
  (ast-expr-span-table-grow-first-to!
    pool.canonical-span-records
    pool.base-arena
    capacity))

(define (ast-expr-node-pool-state-note-span-cell-ptr!
  [cell : (MutPtr AstExprNodePoolState)]
  [id : i64]
  [node : (& AstExpr)]) : unit
  (let
    [seg-bases : i64
      (unsafe
        (deref cell).segment-bases)]
    [span-slots : i64
      (unsafe
        (deref cell).span-slot-segment-bases)]
    [canonical-records : i64
      (unsafe
        (deref cell).canonical-span-records)]
    [respan-records : i64
      (unsafe
        (deref cell).respan-records)]
    [pool-len : i64 (ast-expr-pool-cursor-count seg-bases)]
    (ast-expr-span-note-impl!
      span-slots
      canonical-records
      respan-records
      pool-len
      id
      node)))

(define (ast-expr-node-pool-state-push-in-place!
  [pool : (&mut pool AstExprNodePoolState)]
  [node : AstExpr]) : i64
  (ast-expr-node-pool-state-push-cell-ptr!
    (unsafe
      (int->ptr (ast-place-address pool) : (MutPtr AstExprNodePoolState)))
    (& node)))

(define (ast-expr-node-pool-state-push
  [pool : AstExprNodePoolState]
  [node : AstExpr]) : AstExprNodePoolPushResult
  (let
    [next : AstExprNodePoolState pool]
    [id : i64 (ast-expr-node-pool-state-push-in-place! (&mut next) node)]
    (AstExprNodePoolPushOk next id)))

(define (ast-expr-node-pool-state-get
  [pool : (& pool AstExprNodePoolState)]
  [id : i64]) : AstExpr
  (let
    [biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr pool.segment-bases : (Ptr i64))
            (shr id ast-expr-node-pool-segment-shift))))]
    (unsafe
      (ptr-read
        (int->ptr (+ biased-base (* id (ast-expr-node-bytes))) : (Ptr AstExpr))))))

(define (ast-expr-span-from-slot
  [slot : i64]
  [canonical-records : i64]
  [canonical-count : i64]
  [respans : i64]
  [respan-count : i64]) : AstMaybeSourceSpan
  (if (> slot 0)
    (let
      [index : i64 (- slot 1)]
      (if (or (< index 0) (>= index canonical-count))
        (No)
        (Some
          (__tl-project-field
            (ast-expr-canonical-record-get canonical-records index)
            span))))
    (if (< slot 0)
      (let
        [index : i64 (- (- 0 slot) 1)]
        (if (or (< index 0) (>= index respan-count))
          (No)
          (Some
            (__tl-project-field (ast-expr-respan-record-get respans index) span))))
      (No))))

(define (ast-expr-canonical-span-from-store
  [expr-segment-bases : i64]
  [span-slot-segment-bases : i64]
  [count : i64]
  [canonical-records : i64]
  [canonical-count : i64]
  [id : i64]) : AstMaybeSourceSpan
  (let
    [semantic : i64
      (ast-expr-semantic-node-from-bases expr-segment-bases count id)]
    (if (< semantic 0)
      (No)
      (let
        [slot : i64
          (ast-expr-span-slot-get-from-bases span-slot-segment-bases semantic)]
        (if (or (<= slot 0) (> slot canonical-count))
          (No)
          (Some
            (__tl-project-field
              (ast-expr-canonical-record-get canonical-records (- slot 1))
              span)))))))

(define (ast-expr-node-pool-state-canonical-span
  [pool : (& pool AstExprNodePoolState)]
  [id : i64]) : AstMaybeSourceSpan
  (ast-expr-canonical-span-from-store
    pool.segment-bases
    pool.span-slot-segment-bases
    (ast-expr-node-pool-state-len pool)
    pool.canonical-span-records
    (ast-expr-span-table-count pool.canonical-span-records)
    id))

(define (ast-expr-node-pool-state-view-span
  [pool : (& pool AstExprNodePoolState)]
  [id : i64]) : AstMaybeSourceSpan
  (if (or (< id 0) (>= id (ast-expr-node-pool-state-len pool)))
    (No)
    (let
      [slot : i64
        (ast-expr-span-slot-get-from-bases pool.span-slot-segment-bases id)]
      (if (= slot 0)
        (ast-expr-node-pool-state-canonical-span pool id)
        (ast-expr-span-from-slot
          slot
          pool.canonical-span-records
          (ast-expr-span-table-count pool.canonical-span-records)
          pool.respan-records
          (ast-expr-span-table-count pool.respan-records))))))

;; The span that locates an error arising inside the row at ID: the row's own
;; source provenance, or, for a copy made to show another source view, that of
;; the row it copies (`ast-expr-node-pool-state-source-view-cell-ptr!`).
(define (ast-expr-located-span-from-store
  [expr-segment-bases : i64]
  [span-slot-segment-bases : i64]
  [count : i64]
  [canonical-records : i64]
  [respan-records : i64]
  [id : i64]) : AstMaybeSourceSpan
  (let
    [cur : i64 id]
    [fuel : i64 ast-expr-semantic-wrapper-fuel-limit]
    [canonical-count : i64 (ast-expr-span-table-count canonical-records)]
    [respan-count : i64 (ast-expr-span-table-count respan-records)]
    (while (and (>= cur 0) (< cur count) (> fuel 0))
      (let
        [slot : i64
          (ast-expr-span-slot-get-from-bases span-slot-segment-bases cur)]
        (if (< slot 0)
          (let
            [index : i64 (- (- 0 slot) 1)]
            (when (>= index respan-count) (return (No)))
            (let
              [view : i64
                (ast-expr-packed-span-record-node respan-records index 0)]
              [source : i64
                (ast-expr-packed-span-record-node respan-records index 1)]
              (cond
                [(!= view cur) (set! cur view)]
                [(and (< source 0) (<= (- 0 source) canonical-count))
                  (return
                    (Some
                      (__tl-project-field
                        (ast-expr-canonical-record-get
                          canonical-records
                          (- (- 0 source) 1))
                        span)))]
                [else
                  (return
                    (ast-expr-span-from-slot
                      slot
                      canonical-records
                      canonical-count
                      respan-records
                      respan-count))])))
          (return
            (if (= slot 0)
              (ast-expr-canonical-span-from-store
                expr-segment-bases
                span-slot-segment-bases
                count
                canonical-records
                canonical-count
                cur)
              (ast-expr-span-from-slot
                slot
                canonical-records
                canonical-count
                respan-records
                respan-count)))))
      (-= fuel 1))
    (No)))

(define (ast-expr-node-pool-state-located-span
  [pool : (& pool AstExprNodePoolState)]
  [id : i64]) : AstMaybeSourceSpan
  (ast-expr-located-span-from-store
    pool.segment-bases
    pool.span-slot-segment-bases
    (ast-expr-node-pool-state-len pool)
    pool.canonical-span-records
    pool.respan-records
    id))

(define (ast-expr-own-span [id : i64]) : AstMaybeSourceSpan
  (if (or (< id 0) (>= id (ast-node-pool-len)))
    (No)
    (if (ast-expr-span-slot-own?
      (ast-expr-span-slot-get-from-bases ast-node-span-slot-segment-bases id)
      id
      ast-node-canonical-span-records
      ast-node-respan-records)
      (ast-expr-located-span id)
      (No))))

(define (ast-expr-located-span [id : i64]) : AstMaybeSourceSpan
  (ast-expr-located-span-from-store
    ast-node-pool-segment-bases
    ast-node-span-slot-segment-bases
    (ast-node-pool-len)
    ast-node-canonical-span-records
    ast-node-respan-records
    id))

(define (ast-expr-node-pool-state-canonical-span-count
  [pool : (& AstExprNodePoolState)]) : i64
  (ast-expr-span-table-count pool.canonical-span-records))

(define (ast-expr-canonical-span [id : i64]) : AstMaybeSourceSpan
  (ast-expr-canonical-span-from-store
    ast-node-pool-segment-bases
    ast-node-span-slot-segment-bases
    (ast-node-pool-len)
    ast-node-canonical-span-records
    (ast-expr-span-table-count ast-node-canonical-span-records)
    id))

(define (ast-expr-view-span [id : i64]) : AstMaybeSourceSpan
  (if (or (< id 0) (>= id (ast-node-pool-len)))
    (No)
    (let
      [slot : i64
        (ast-expr-span-slot-get-from-bases ast-node-span-slot-segment-bases id)]
      (if (= slot 0)
        (ast-expr-canonical-span id)
        (ast-expr-span-from-slot
          slot
          ast-node-canonical-span-records
          (ast-expr-span-table-count ast-node-canonical-span-records)
          ast-node-respan-records
          (ast-expr-span-table-count ast-node-respan-records))))))

;; Store the row and journal any protected predecessor. The returned slot is
;; the prior provenance; a semantic rewrite must update it before publishing.
(define (ast-expr-node-pool-state-write-row-bases!
  [segment-bases : i64]
  [span-slot-segment-bases : i64]
  [id : i64]
  [node : (& node AstExpr)]) : i64
  (let
    [biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr segment-bases : (Ptr i64))
            (shr id ast-expr-node-pool-segment-shift))))]
    [dest : (MutPtr i64)
      (unsafe
        (int->ptr (+ biased-base (* id (ast-expr-node-bytes))) : (MutPtr i64)))]
    [source : (Ptr i64)
      (unsafe
        (int->ptr (ast-place-address node) : (Ptr i64)))]
    [prior-slot : i64
      (ast-expr-span-slot-get-from-bases span-slot-segment-bases id)]
    (ast-node-protected-note!
      id
      (+ biased-base (* id (ast-expr-node-bytes)))
      span-slot-segment-bases
      prior-slot)
    (unsafe
      (ptr-write! dest (ptr-read source))
      (ptr-write! (ptr-offset dest 1) (ptr-read (ptr-offset source 1)))
      (ptr-write! (ptr-offset dest 2) (ptr-read (ptr-offset source 2)))
      (ptr-write! (ptr-offset dest 3) (ptr-read (ptr-offset source 3)))
      (when
        (= (comptime (size-of (type String))) 16)
        (ptr-write! (ptr-offset dest 4) (ptr-read (ptr-offset source 4)))))
    prior-slot))

(define (ast-expr-node-pool-state-set-cell-ptr!
  [cell : (MutPtr AstExprNodePoolState)]
  [id : i64]
  [node : (& node AstExpr)]) : unit
  (let
    [seg-bases : i64
      (unsafe
        (deref cell).segment-bases)]
    [span-slots : i64
      (unsafe
        (deref cell).span-slot-segment-bases)]
    [canonical-records : i64
      (unsafe
        (deref cell).canonical-span-records)]
    [respan-records : i64
      (unsafe
        (deref cell).respan-records)]
    [prior-slot : i64
      (ast-expr-node-pool-state-write-row-bases! seg-bases span-slots id node)]
    ;; An in-place rewrite keeps the row's own source provenance. Only an
    ;; expansion frame without one takes its child's provenance.
    (match node
      [(MacroExpansion _ _ _)
        (when
          (not
            (ast-expr-span-slot-own?
              prior-slot
              id
              canonical-records
              respan-records))
          (ast-expr-span-slot-set-in-bases! span-slots id 0)
          (ast-expr-node-pool-state-note-span-cell-ptr! cell id node))]
      [_ unit])))

(define (ast-expr-node-pool-state-set!
  [pool : AstExprNodePoolState]
  [id : i64]
  [node : AstExpr]) : AstExprNodePoolState
  (ast-expr-node-pool-state-set-cell-ptr!
    (unsafe
      (int->ptr (ast-place-address pool) : (MutPtr AstExprNodePoolState)))
    id
    (& node))
  pool)

(define (ast-node-pool-state-capture) : AstExprNodePoolState
  (AstExprNodePoolState
    ast-node-pool-segment-bases
    (ast-node-pool-len)
    node-pool-base-arena
    ast-node-pool-storage-arena
    ast-node-pool-segment-count
    ast-node-span-slot-segment-bases
    ast-node-canonical-span-records
    ast-node-respan-records))

;; --- AstType node pool (segmented flat ty ids) ---
;; AstType's recursive children are stored as i64 ids into this pool instead of
;; (Box AstType), mirroring the AstExpr pool above. The pool is PERSISTENT for a
;; compile (types live for the whole compile, never per-form like the expression
;; pool); ty-node-pool-reset! clears it between compiles (REPL/LSP). The
;; process-global compatibility fallback is deliberately modest: normal compile
;; and lint entry points install state-owned pools before parsing. With
;; hash-consed pushes (below), a 1K-node first segment covers direct smoke
;; callers while additional segments grow on demand.
(define (ast-type-node-pool-biased-segment-base
  [segment : (& (__tl_dyn-array AstType))]
  [segment-index : i64]) : i64
  (-
    (cast
      (unsafe
        (ptr->int
          (ptr-cast
            (__tl_array-data
              (owned_view.compiler-owned-reference-shared-view segment))
            : (Ptr u8))))
      : i64)
    (* segment-index ast-type-node-pool-segment-bytes)))

;; The storage arena of segments and lists, made on first use: the installed
;; bootstrap pool starts without one.
(define (ast-type-pool-cursor-storage! [cursor : (MutPtr AstTypePoolCursor)]) : i64
  (unsafe
    (when
      (= (deref cursor).storage-arena 0)
      (set! (deref cursor).storage-arena (arena.tl_arena_make)))
    (deref cursor).storage-arena))

;; The append cursor only ever needs the next segment. Its storage arena and
;; segment table are shared by every writer.
(define (ast-type-pool-cursor-cover! [cursor : (MutPtr AstTypePoolCursor)]) : unit
  (unsafe
    (let
      [segment-index : i64 (deref cursor).segment-count]
      (when
        (>= segment-index ast-node-pool-max-segments)
        (ci.intern-runtime-abort-string
          "tl: type pool segment table exhausted\n"))
      (let
        [new-segment : (__tl_dyn-array AstType)
          (in-arena
            (arena.from-raw-handle (ast-type-pool-cursor-storage! cursor))
            (__tl_make-array AstType ast-type-node-pool-segment-size))]
        (ptr-write!
          (ptr-offset
            (int->ptr (deref cursor).segment-bases : (MutPtr i64))
            segment-index)
          (ast-type-node-pool-biased-segment-base new-segment segment-index))
        (set! (deref cursor).segment-count (+ segment-index 1))))))

;; --- type-pool list store ----------------------------------------------------
;; Lists of plain i64 values carried by type nodes (the child type ids of Func
;; and Tuple, and the lifetime names of EnumArgs/StructArgs/VarArgs) are
;; interned beside the segments, so a node holds a list id instead of a boxed
;; list and copies as plain words. A list is `[len, item...]` at word offset
;; `id` of one append-only buffer of the pool; id 0 is the empty list and is
;; never stored, so word 0 holds the words in use, which lets a reader validate
;; an untrusted list id (`ast-type-list-store-valid?`; the optimizer's
;; return-storage verify still reads the installed reader pool, #11430). The buffer's address sits in the slot after the segment bases, so a `bases` reader resolves a list id exactly
;; as it resolves a node id, in the same pool. Interning is hash-consed: equal
;; contents get one id, so list equality is id equality within a pool.
;;
;; The store is never truncated. A node only names lists interned before it was
;; pushed, so every node that survives a truncation keeps a valid list, and a
;; replay re-finds its lists instead of growing the store. A fresh pool starts
;; with an empty store, `ast-type-pool-dedup-copy!` copies it verbatim into a
;; clone (ids carry over), and compaction re-interns lists into its destination.
(define ast-type-pool-list-store-slot : i64
  ast-node-pool-max-segments)

(define (ast-type-list-store-words [bases : i64]) : (MutPtr i64)
  (unsafe
    (int->ptr
      (ptr-read
        (ptr-offset (int->ptr bases : (Ptr i64)) ast-type-pool-list-store-slot))
      : (MutPtr i64))))

;: Length of list `list` in the type pool whose segment bases are `bases`.
(define (ast-type-list-store-len [bases : i64] [list : i64]) : i64
  (if (= list 0)
    0
    (unsafe
      (ptr-read (ptr-offset (ast-type-list-store-words bases) list)))))

;: Whether `list` names a stored list of the type pool whose segment bases are
;: `bases`: the empty list, or an id inside the words in use.
(define (ast-type-list-store-valid? [bases : i64] [list : i64]) : bool
  (when (= list 0) (return true))
  (unsafe
    (let
      [words : (MutPtr i64) (ast-type-list-store-words bases)]
      (when (or (< list 0) (= (cast (ptr->int words) : i64) 0)) (return false))
      (let
        [used : i64 (ptr-read words)]
        (and
          (< list used)
          (<= (+ list (+ (ptr-read (ptr-offset words list)) 1)) used))))))

;: Item `index` of list `list`; `index` must be below the list's length.
(define (ast-type-list-store-get [bases : i64] [list : i64] [index : i64]) : i64
  (unsafe
    (ptr-read
      (ptr-offset (ast-type-list-store-words bases) (+ list (+ index 1))))))

(define (ast-type-pool-list-hash [items : (Ptr i64)] [len : i64]) : i64
  (let
    [h : i64 (* (+ len 1) 6364136223846793005)]
    (for [i (iterator.range 0 len)]
      (set!
        h
        (bit-xor
          (* h 6364136223846793005)
          (unsafe
            (ptr-read (ptr-offset items i))))))
    h))

(define (ast-type-pool-list-words-new
  [cursor : (MutPtr AstTypePoolCursor)]
  [count : i64]) : (MutPtr i64)
  (in-arena
    (unsafe
      (arena.from-raw-handle (ast-type-pool-cursor-storage! cursor)))
    (let
      [words : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      (unsafe
        (__tl_array-data words)))))

;; Index the stored list `id` in a table of `capacity` (a power of two) slots.
(define (ast-type-pool-list-index-put!
  [index : (MutPtr i64)]
  [capacity : i64]
  [words : (MutPtr i64)]
  [id : i64]) : unit
  (unsafe
    (let
      [mask : i64 (- capacity 1)]
      [at : i64
        (ty-node-dedup-slot-index
          (ast-type-pool-list-hash
            (ptr-cast (ptr-offset words (+ id 1)) : (Ptr i64))
            (ptr-read (ptr-offset words id)))
          mask)]
      (while (!= (ptr-read (ptr-offset index at)) 0)
        (set! at (bit-and (+ at 1) mask)))
      (ptr-write! (ptr-offset index at) id))))

;; Make room for `extra` more words and one more index entry, rehashing the
;; index at half load.
(define (ast-type-pool-list-reserve!
  [cursor : (MutPtr AstTypePoolCursor)]
  [extra : i64]) : unit
  (unsafe
    (let
      [bases : i64 (deref cursor).segment-bases]
      [used : i64
        (if (= (deref cursor).list-len 0)
          1
          (deref cursor).list-len)]
      [capacity : i64 (deref cursor).list-capacity]
      (when
        (> (+ used extra) capacity)
        (let
          [new-capacity : i64 (+ (* capacity 2) (+ (+ used extra) 256))]
          [old : (MutPtr i64) (ast-type-list-store-words bases)]
          [words : (MutPtr i64)
            (ast-type-pool-list-words-new cursor new-capacity)]
          (for [i (iterator.range 0 (deref cursor).list-len)]
            (ptr-write! (ptr-offset words i) (ptr-read (ptr-offset old i))))
          (ptr-write!
            (ptr-offset
              (int->ptr bases : (MutPtr i64))
              ast-type-pool-list-store-slot)
            (cast (ptr->int words) : i64))
          (set! (deref cursor).list-len used)
          (set! (deref cursor).list-capacity new-capacity)))
      (when
        (>=
          (* (+ (deref cursor).list-index-count 1) 2)
          (deref cursor).list-index-capacity)
        (let
          [old-capacity : i64 (deref cursor).list-index-capacity]
          [old-index : (MutPtr i64) (deref cursor).list-index]
          [new-capacity : i64
            (if (= old-capacity 0)
              64
              (* old-capacity 2))]
          [index : (MutPtr i64)
            (ast-type-pool-list-words-new cursor new-capacity)]
          [words : (MutPtr i64) (ast-type-list-store-words bases)]
          (for [i (iterator.range 0 old-capacity)]
            (let
              [id : i64 (ptr-read (ptr-offset old-index i))]
              (when
                (> id 0)
                (ast-type-pool-list-index-put! index new-capacity words id))))
          (set! (deref cursor).list-index index)
          (set! (deref cursor).list-index-capacity new-capacity))))))

;: Intern the first `len` items of `items` into the list store of the type pool
;: whose cursor is `cell` and return the list id. Equal contents share one id.
(define (ast-type-pool-list-intern!
  [cell : u64]
  [items : (& items (__tl_dyn-array i64))]
  [len : i64]) : i64
  (when (= len 0) (return 0))
  (unsafe
    (let
      [cursor : (MutPtr AstTypePoolCursor) (ast-type-pool-cursor-ptr cell)]
      [source : (Ptr i64)
        (ptr-cast (__tl_array-data (deref items)) : (Ptr i64))]
      (ast-type-pool-list-reserve! cursor (+ len 1))
      (let
        [words : (MutPtr i64)
          (ast-type-list-store-words (deref cursor).segment-bases)]
        [index : (MutPtr i64) (deref cursor).list-index]
        [mask : i64 (- (deref cursor).list-index-capacity 1)]
        [at : i64
          (ty-node-dedup-slot-index (ast-type-pool-list-hash source len) mask)]
        (while true
          (let
            [id : i64 (ptr-read (ptr-offset index at))]
            (when
              (= id 0)
              (let
                [fresh : i64 (deref cursor).list-len]
                (ptr-write! (ptr-offset words fresh) len)
                (for [i (iterator.range 0 len)]
                  (ptr-write!
                    (ptr-offset words (+ fresh (+ i 1)))
                    (ptr-read (ptr-offset source i))))
                (set! (deref cursor).list-len (+ fresh (+ len 1)))
                (ptr-write! words (deref cursor).list-len)
                (ptr-write! (ptr-offset index at) fresh)
                (set!
                  (deref cursor).list-index-count
                  (+ (deref cursor).list-index-count 1))
                (return fresh)))
            (when
              (and
                (= (ptr-read (ptr-offset words id)) len)
                (ast-type-pool-list-items-eq?
                  (ptr-cast (ptr-offset words (+ id 1)) : (Ptr i64))
                  source
                  len))
              (return id))
            (set! at (bit-and (+ at 1) mask))))
        0))))

(define (ast-type-pool-list-items-eq?
  [a : (Ptr i64)]
  [b : (Ptr i64)]
  [len : i64]) : bool
  (for [i (iterator.range 0 len)]
    (unless
      (=
        (unsafe
          (ptr-read (ptr-offset a i)))
        (unsafe
          (ptr-read (ptr-offset b i))))
      (return false)))
  true)

;; Give the independent pool `dest` a verbatim copy of `source`'s list store in
;; its own storage arena, so every list id keeps its meaning there.
(define (ast-type-pool-list-store-copy!
  [source : (MutPtr AstTypePoolCursor)]
  [dest : (MutPtr AstTypePoolCursor)]) : unit
  (unsafe
    (let
      [len : i64 (deref source).list-len]
      [capacity : i64 (deref source).list-index-capacity]
      (when
        (> len 0)
        (let
          [from : (MutPtr i64)
            (ast-type-list-store-words (deref source).segment-bases)]
          [words : (MutPtr i64) (ast-type-pool-list-words-new dest len)]
          [index : (MutPtr i64) (ast-type-pool-list-words-new dest capacity)]
          (for [i (iterator.range 0 len)]
            (ptr-write! (ptr-offset words i) (ptr-read (ptr-offset from i))))
          (for [i (iterator.range 0 capacity)]
            (ptr-write!
              (ptr-offset index i)
              (ptr-read (ptr-offset (deref source).list-index i))))
          (ptr-write!
            (ptr-offset
              (int->ptr (deref dest).segment-bases : (MutPtr i64))
              ast-type-pool-list-store-slot)
            (cast (ptr->int words) : i64))
          (set! (deref dest).list-len len)
          (set! (deref dest).list-capacity len)
          (set! (deref dest).list-index index)
          (set! (deref dest).list-index-capacity capacity)
          (set! (deref dest).list-index-count (deref source).list-index-count))))))

(define ty-node-pool-first-segment : (__tl_dyn-array AstType)
  (__tl_make-array AstType ast-type-node-pool-segment-size))
(define ty-node-pool-segment-bases : i64
  (let
    [bases : (__tl_dyn-array i64) (ast-node-pool-segment-base-table-new)]
    (set!
      (array-ref bases 0)
      (ast-type-node-pool-biased-segment-base (& ty-node-pool-first-segment) 0))
    (cast
      (unsafe
        (ptr->int (ptr-cast (__tl_array-data bases) : (Ptr u8))))
      : i64)))
(define ty-node-pool-revision-cell : u64
  (ast-type-pool-cursor-new
    (ast-type-pool-revision-fresh!)
    ty-node-pool-segment-bases
    1
    node-pool-base-arena
    0
    131072))
(define ty-node-pool-exhausted : bool
  false)

;: `ast-type-list-store-len` / `-get` on the installed type pool.
(define (ty-node-list-len [list : i64]) : i64
  (ast-type-list-store-len ty-node-pool-segment-bases list))

(define (ty-node-list-get [list : i64] [index : i64]) : i64
  (ast-type-list-store-get ty-node-pool-segment-bases list index))

;: Current type-node count (also the next ty id ty-node-push will assign).
(define (ty-node-pool-len) : i64
  (ast-type-pool-cursor-count ty-node-pool-revision-cell))

(define (ty-node-pool-capacity) : i64
  (*
    (ast-type-pool-cursor-segment-count ty-node-pool-revision-cell)
    ast-type-node-pool-segment-size))

(define (ty-node-pool-exhausted?) : bool
  ty-node-pool-exhausted)

(define (ty-node-pool-exhausted-message) : String
  "compiler: AstType node pool exhausted")

;; State values retain a revision for stamping facts. The live append state
;; resides in the cursor, so copying this handle does not fork the index.
(defstruct AstTypeNodePoolState
  (segment-bases i64)
  (base-arena i64)
  (exhausted bool)
  (revision i64)
  (revision-cell u64))

(define (ast-type-node-pool-state-with-base-arena
  [pool : AstTypeNodePoolState]
  [base-arena : i64]) : AstTypeNodePoolState
  (unless
    (=
      base-arena
      (unsafe
        (deref (ast-type-pool-cursor-ptr pool.revision-cell)).base-arena))
    (set! pool.revision (ast-type-pool-revision-invalidate! pool.revision-cell))
    (unsafe
      (set!
        (deref (ast-type-pool-cursor-ptr pool.revision-cell)).base-arena
        base-arena)))
  (set! pool.base-arena base-arena)
  pool)

(defenum AstTypeNodePoolPushResult
  (AstTypeNodePoolPushOk AstTypeNodePoolState i64))

(define (ast-type-node-pool-state-dedup-capacity [capacity : i64]) : i64
  (let
    [want
      : i64
      ;; Large ordinary transformer bodies (the scalar `for` source port, for
      ;; one) need a large uniqueness budget in a self-host check; retain
      ;; headroom instead of falling back to millions of duplicate raw type
      ;; nodes.
      (if (< capacity 131072)
        131072
        capacity)]
    [cap : i64 1]
    (while (< cap want)
      (set! cap (* cap 2)))
    cap))

(define (ast-type-node-pool-state-init [capacity : i64] [base-arena : i64]) : AstTypeNodePoolState
  (let
    [cap : i64 (node-pool-state-normalize-capacity capacity)]
    [segment-count : i64
      (node-pool-segment-count-for-capacity cap ast-type-node-pool-segment-size)]
    [dedup-cap : i64 (ast-type-node-pool-state-dedup-capacity cap)]
    [segment-bases : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle base-arena))
        (ast-node-pool-segment-base-table-new))]
    [base-address : i64
      (unsafe
        (cast (ptr->int (__tl_array-data segment-bases)) : i64))]
    [revision : i64 (ast-type-pool-revision-fresh!)]
    [storage-root : i64 (ast-node-pool-arena-make)]
    [revision-cell : u64
      (in-arena
        (unsafe
          (arena.from-raw-handle base-arena))
        (ast-type-pool-cursor-new
          revision
          base-address
          segment-count
          base-arena
          storage-root
          dedup-cap))]
    (for [segment-index (iterator.range 0 segment-count)]
      (let
        [segment : (__tl_dyn-array AstType)
          (in-arena
            (unsafe
              (arena.from-raw-handle storage-root))
            (__tl_make-array AstType ast-type-node-pool-segment-size))]
        (set!
          (array-ref segment-bases segment-index)
          (ast-type-node-pool-biased-segment-base (& segment) segment-index))))
    (AstTypeNodePoolState base-address base-arena false revision revision-cell)))

(define (ast-type-node-pool-state-create [capacity : i64]) : AstTypeNodePoolState
  (ast-type-node-pool-state-init capacity (arena.tl_arena_current)))

(define (ast-type-node-pool-state-len [pool : (& pool AstTypeNodePoolState)]) : i64
  (ast-type-pool-cursor-count pool.revision-cell))

(define (ast-type-node-pool-state-reset-to
  [pool : AstTypeNodePoolState]
  [mark : i64]) : AstTypeNodePoolState
  (set! pool.revision (ast-type-pool-truncate! pool.revision-cell mark false))
  (set! pool.exhausted false)
  pool)

(define (ast-type-pool-append!
  [cursor : (MutPtr AstTypePoolCursor)]
  [node : (& AstType)]) : i64
  (unsafe
    (let
      [id : i64 (deref cursor).count]
      (when
        (= (deref cursor).revision 0)
        (ci.intern-runtime-abort-string "tl: append to retired type pool\n"))
      (when
        (>= (shr id 10) (deref cursor).segment-count)
        (ast-type-pool-cursor-cover! cursor))
      (let
        [biased-base : i64
          (ptr-read
            (ptr-offset
              (int->ptr (deref cursor).segment-bases : (Ptr i64))
              (shr id 10)))]
        [dest : (MutPtr i64)
          (int->ptr (+ biased-base (* id (ast-type-node-bytes))) : (MutPtr i64))]
        [row : AstType (deref node)]
        [source : (Ptr i64) (ptr-cast (ptr-addr-of row) : (Ptr i64))]
        (ptr-write! dest (ptr-read source))
        (ptr-write! (ptr-offset dest 1) (ptr-read (ptr-offset source 1)))
        (ptr-write! (ptr-offset dest 2) (ptr-read (ptr-offset source 2)))
        (set! (deref cursor).count (+ id 1))
        id))))

(define (ast-type-node-pool-state-push
  [pool : AstTypeNodePoolState]
  [node : (& AstType)]) : AstTypeNodePoolPushResult
  (let
    [id : i64 (ast-type-pool-push! pool.revision-cell node)]
    (set! pool.revision (ast-type-pool-cursor-live-revision pool.revision-cell))
    (AstTypeNodePoolPushOk pool id)))

(define (ast-type-node-pool-state-get
  [pool : (& pool AstTypeNodePoolState)]
  [id : i64]) : AstType
  (ast-type-segment-bases-get pool.segment-bases id))

;: Append `node` to the installed pool unconditionally and return its type ID.
(define (ty-node-push-raw [node : (& AstType)]) : i64
  (unsafe
    (ast-type-pool-append!
      (ast-type-pool-cursor-ptr ty-node-pool-revision-cell)
      node)))

;; --- ty-node hash-consing ----------------------------------------------------
;; Type nodes are immutable and constructed
;; bottom-up, so identical subtrees can share one id: children are already
;; deduplicated when their parent is pushed, which makes shallow field
;; equality (child ids included) exact structural equality. Without it a
;; compile pushes millions of nodes for a few thousand distinct types;
;; hash-consing collapses the pool by orders of magnitude, shrinking both the
;; node-slot footprint and the pre-sized pool itself. The dedup table is a
;; growable open-addressing map from node hash to id (+1; 0 = empty), cleared
;; on pool truncate/reset. Passing half load doubles the table and rehashes
;; (`ty-node-dedup-grow!`) instead of degrading: a table that stopped indexing
;; left equal types with distinct ids, which both balloons the pool and busts
;; every id-keyed downstream cache.
;;
;; Equality is explicit field-wise matching, NOT a byte compare of the slots:
;; enum slot tails beyond a variant's payload are uninitialized, so a byte
;; compare would dedup nondeterministically and break the stage2 == stage3
;; fixpoint. String payloads (lifetime names) compare by content.
;;
;; A dedup slots array ends with its dirty log: past the table's `capacity`
;; slots, a count cell, then up to `ty-node-dedup-log-capacity` indices of table
;; slots filled since the last clear. Every alias of the array (pool states,
;; captured cells, the installed globals) shares the log, so a clear through any
;; alias empties exactly the slots any alias filled. A count above the log
;; capacity means the log overflowed, or a grow rehashed the table into place:
;; the next clear then empties the whole table. Which slot holds an entry never
;; affects which id a node resolves to, so the log only bounds the work.
(define ty-node-dedup-log-capacity : i64
  16384)
(define ty-node-dedup-log-words : i64
  16385)

(define (ty-node-dedup-slots-new [capacity : i64]) : (MutPtr i64)
  (let
    [slots : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ capacity ty-node-dedup-log-words))]
    (unsafe
      (__tl_array-data slots))))

;; Log table slot IDX as filled. TABLE points at the first of CAPACITY table
;; slots; the log follows them.
(define (ty-node-dedup-note-filled!
  [table : (MutPtr i64)]
  [capacity : i64]
  [idx : i64]) : unit
  (unsafe
    (let
      [count-cell : (MutPtr i64) (ptr-offset table capacity)]
      [count : i64 (ptr-read count-cell)]
      (if (< count ty-node-dedup-log-capacity)
        (begin
          (ptr-write! (ptr-offset count-cell (+ count 1)) idx)
          (ptr-write! count-cell (+ count 1)))
        (ptr-write! count-cell (+ ty-node-dedup-log-capacity 1))))))

;; Empty the logged slots, or the whole table when the log overflowed.
(define (ast-type-pool-dedup-clear! [cell : u64]) : unit
  (unsafe
    (let
      [cursor : (MutPtr AstTypePoolCursor) (ast-type-pool-cursor-ptr cell)]
      [slots : (MutPtr i64) (deref cursor).dedup-slots]
      [capacity : i64 (deref cursor).dedup-capacity]
      [log : (MutPtr i64) (ptr-offset slots capacity)]
      [count : i64 (ptr-read log)]
      (if (> count ty-node-dedup-log-capacity)
        (for [i (iterator.range 0 capacity)]
          (ptr-write! (ptr-offset slots i) 0))
        (for [i (iterator.range 1 (+ count 1))]
          (ptr-write! (ptr-offset slots (ptr-read (ptr-offset log i))) 0)))
      (ptr-write! log 0)
      (set! (deref cursor).dedup-count 0))))

;; Explicit resets can retain every ID. Installed resets have historically
;; started a new generation even at the current length. Both renew stamps.
(define (ast-type-pool-truncate!
  [cell : u64]
  [mark : i64]
  [force-generation? : bool]) : i64
  (let
    [drops-ids? : bool (< mark (ast-type-pool-cursor-count cell))]
    [revision : i64 (ast-type-pool-revision-truncate! cell mark)]
    (ast-type-pool-dedup-clear! cell)
    (when
      (and
        (= cell ty-node-pool-revision-cell)
        (or drops-ids? force-generation?))
      (+= ty-node-pool-generation 1))
    (ast-node-pool-refresh-type-revision! cell revision)
    revision))

;; Copy the occupied slots and log into an independent pool's arena. When the
;; log overflowed the full array is needed to retain every indexed ID. The list
;; store is copied whole, so list ids in the copied rows keep their meaning.
(define (ast-type-pool-dedup-copy! [source-cell : u64] [dest-cell : u64]) : unit
  (unsafe
    (let
      [source : (MutPtr AstTypePoolCursor)
        (ast-type-pool-cursor-ptr source-cell)]
      [dest : (MutPtr AstTypePoolCursor) (ast-type-pool-cursor-ptr dest-cell)]
      [slots : (MutPtr i64) (deref source).dedup-slots]
      [capacity : i64 (deref source).dedup-capacity]
      [copy : (MutPtr i64) (ty-node-dedup-slots-new capacity)]
      [count : i64 (ptr-read (ptr-offset slots capacity))]
      (if (> count ty-node-dedup-log-capacity)
        (for [i (iterator.range 0 (+ capacity ty-node-dedup-log-words))]
          (ptr-write! (ptr-offset copy i) (ptr-read (ptr-offset slots i))))
        (begin
          (for [i (iterator.range 1 (+ count 1))]
            (let
              [at : i64 (ptr-read (ptr-offset slots (+ capacity i)))]
              (ptr-write! (ptr-offset copy (+ capacity i)) at)
              (ptr-write! (ptr-offset copy at) (ptr-read (ptr-offset slots at)))))
          (ptr-write! (ptr-offset copy capacity) count)))
      (set! (deref dest).dedup-slots copy)
      (set! (deref dest).dedup-capacity capacity)
      (set! (deref dest).dedup-count (deref source).dedup-count)
      (ast-type-pool-list-store-copy! source dest))))

;; Upper bound on the doubling above: 2^24 slots indexes 8.4M distinct type
;; nodes for 128 MiB of table. No self-host workload comes within an order of
;; magnitude of it; it exists so a pathological input degrades to
;; plain-append behaviour rather than to an unbounded table.
(define ty-node-dedup-max-capacity : i64
  16777216)

(define (ty-node-dedup-clear!) : unit
  (ast-type-pool-dedup-clear! ty-node-pool-revision-cell))

(define (ty-node-list-hash [list : i64] [seed : i64]) : i64
  (for [index (iterator.range 0 (ty-node-list-len list))]
    (set! seed (hash.combine seed (ty-node-list-get list index))))
  (hash.combine seed 13))

;; Map a node hash onto a dedup slot. `ty-node-hash-value` is deliberately left
;; alone (its values are also the file's documented, test-pinned hash contract);
;; what it is NOT is a table index. Whole families of nodes hash to
;; `constant + id` -- `(AstType.Var name)` is `4062 + name`, `(AstType.Box
;; inner)` is `3014 + inner`, and so on for Struct/Enum/DynArray/Ptr/MutPtr/
;; Consume -- so masking the raw hash piles every one of them into the same few
;; thousand low slots while the rest of the table stays empty, and probe chains
;; grow long at that high local load.
;;
;; A Fibonacci/Knuth multiply spreads them: consecutive ids step through the
;; table by a fixed odd stride instead of landing next to each other, and two
;; families whose hashes differ by a constant get pseudo-random relative
;; offsets. `ty-node-hash-value` is normalized below 2^31 and the multiplier is
;; below 2^32, so the product stays under 2^63 and never overflows i64.
;;
;; This cannot change which id a node gets. Slot choice only affects the ORDER
;; slots are visited; dedup equality is exact structural equality and probing
;; stops only at an empty slot, so a node still resolves to the id of its first
;; structurally-equal predecessor, or is appended. Ids -- and therefore the
;; generated assembly -- are identical either way.
(define (ty-node-dedup-slot-index [hash : i64] [mask : i64]) : i64
  (bit-and (* hash 2654435761) mask))

(define (ty-node-hash-value [node : (& AstType)]) : i64
  (match node
    [(I64) 1]
    [(I32) 2]
    [(I16) 3]
    [(I8) 4]
    [(U64) 5]
    [(U32) 6]
    [(U16) 7]
    [(U8) 8]
    [(F64) 9]
    [(F32) 10]
    [(Bool) 11]
    [(Char) 12]
    [(String) 13]
    [(Str) 14]
    [(Bytes) 35]
    [(Unit) 15]
    [(Never) 16]
    [(Expr) 17]
    [(ExprList) 18]
    [(Func args ret) (hash.combine (ty-node-list-hash args 19) ret)]
    [(Tuple elems) (ty-node-list-hash elems 20)]
    [(Array elem count) (hash.combine (hash.combine 21 elem) count)]
    [(DynArray elem) (hash.combine 22 elem)]
    [(Box inner) (hash.combine 23 inner)]
    [(Region name inner) (hash.combine (hash.combine 24 name) inner)]
    [(Ref name inner) (hash.combine (hash.combine 25 name) inner)]
    [(MutRef name inner) (hash.combine (hash.combine 26 name) inner)]
    [(Enum name) (hash.combine 27 name)]
    [(EnumArgs name lifetimes) (hash.combine (hash.combine 28 name) lifetimes)]
    [(Struct name) (hash.combine 29 name)]
    [(StructArgs name lifetimes)
      (hash.combine (hash.combine 30 name) lifetimes)]
    [(Var name) (hash.combine 31 name)]
    [(VarArgs name lifetimes) (hash.combine (hash.combine 32 name) lifetimes)]
    [(CFunc signature mode)
      (hash.combine (hash.combine 38 signature) (ast-c-function-mode-key mode))]
    [(Ptr inner) (hash.combine 33 inner)]
    [(MutPtr inner) (hash.combine 34 inner)]
    [(Slice elem) (hash.combine 37 elem)]
    [(Invalidate name inner) (hash.combine (hash.combine 39 name) inner)]))

;; Shallow structural equality between a stored node and a candidate node. Child
;; ids compare as plain integers because children are themselves deduplicated.
(define (ty-node-shallow-value-eq? [a : AstType] [b : AstType]) : bool
  (ast-type-children-eq? a b false ty-node-pool-segment-bases ast-type-id-same?))

(define (ty-node-shallow-eq? [a-id : i64] [b : (& AstType)]) : bool
  (ty-node-shallow-value-eq?
    (ty-node-get a-id)
    (owned_view.compiler-owned-reference-shared-view b)))

;; Fast multiplicative hash used solely to choose a dedup bucket in
;; `ast-type-pool-dedup-*`. Keeps `ty-node-hash-value`'s documented public hash
;; contract intact while avoiding `stdlib.hash.combine`/`normalize` overhead on
;; every type interning probe. Because dedup equality is exact structural
;; equality, bucket choice never changes assigned type IDs.
(define (ty-node-dedup-hash [node : (& node AstType)]) : i64
  (let
    [words : (Ptr i64)
      (unsafe
        (int->ptr (ast-place-address node) : (Ptr i64)))]
    [tag : i64
      (unsafe
        (ptr-read words))]
    (match node
      [(or (I64) (I32) (I16) (I8) (U64) (U32) (U16) (U8) (F64) (F32) (Bool)
           (Char) (String) (Str) (Bytes) (Unit) (Never) (Expr) (ExprList))
        (+ tag 1)]
      [(or (DynArray _) (Box _) (Enum _) (Struct _) (Var _) (Ptr _) (MutPtr _)
           (Slice _) (Tuple _))
        (bit-xor
          (* (+ tag 1) 6364136223846793005)
          (unsafe
            (ptr-read (ptr-offset words 1))))]
      [(or (Array _ _) (Region _ _) (Ref _ _) (MutRef _ _) (CFunc _ _)
           (Invalidate _ _) (EnumArgs _ _) (StructArgs _ _) (VarArgs _ _)
           (Func _ _))
        (bit-xor
          (*
            (bit-xor
              (* (+ tag 1) 6364136223846793005)
              (unsafe
                (ptr-read (ptr-offset words 1))))
            1442695040888963407)
          (unsafe
            (ptr-read (ptr-offset words 2))))])))

(define (ty-node-shallow-ptr-eq? [a : (Ptr AstType)] [b : (& b AstType)]) : bool
  (let
    [aw : (Ptr i64)
      (unsafe
        (ptr-cast a : (Ptr i64)))]
    [bw : (Ptr i64)
      (unsafe
        (int->ptr (ast-place-address b) : (Ptr i64)))]
    (if (not
      (=
        (unsafe
          (ptr-read aw))
        (unsafe
          (ptr-read bw))))
      false
      (match b
        [(or (I64) (I32) (I16) (I8) (U64) (U32) (U16) (U8) (F64) (F32) (Bool)
             (Char) (String) (Str) (Bytes) (Unit) (Never) (Expr) (ExprList))
          true]
        [(or (DynArray _) (Box _) (Enum _) (Struct _) (Var _) (Ptr _) (MutPtr _)
             (Slice _) (Tuple _))
          (=
            (unsafe
              (ptr-read (ptr-offset aw 1)))
            (unsafe
              (ptr-read (ptr-offset bw 1))))]
        [(or (Array _ _) (Region _ _) (Ref _ _) (MutRef _ _) (CFunc _ _)
             (Invalidate _ _) (EnumArgs _ _) (StructArgs _ _) (VarArgs _ _)
             (Func _ _))
          (and
            (=
              (unsafe
                (ptr-read (ptr-offset aw 1)))
              (unsafe
                (ptr-read (ptr-offset bw 1))))
            (=
              (unsafe
                (ptr-read (ptr-offset aw 2)))
              (unsafe
                (ptr-read (ptr-offset bw 2)))))]))))

;; `ty-node-shallow-ptr-eq?` over two places: the pool's exact dedup equality.
(define (ty-node-shallow-ref-eq? [a : (& a AstType)] [b : (& b AstType)]) : bool
  (ty-node-shallow-ptr-eq?
    (unsafe
      (int->ptr (ast-place-address a) : (Ptr AstType)))
    b))

;; Rehash the immutable rows into a replacement index in the pool's base
;; arena. Publish the pointer and capacity together in the shared cursor.
(define (ast-type-pool-dedup-grow! [cursor : (MutPtr AstTypePoolCursor)]) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle (deref cursor).base-arena))
    (unsafe
      (let
        [old-slots : (MutPtr i64) (deref cursor).dedup-slots]
        [old-capacity : i64 (deref cursor).dedup-capacity]
        [new-capacity : i64 (* old-capacity 2)]
        [new-slots : (MutPtr i64) (ty-node-dedup-slots-new new-capacity)]
        [segment-bases : i64 (deref cursor).segment-bases]
        [mask : i64 (- new-capacity 1)]
        (for [i (iterator.range 0 old-capacity)]
          (let
            [slot : i64 (ptr-read (ptr-offset old-slots i))]
            (unless
              (= slot 0)
              (let
                [row-id : i64 (- slot 1)]
                [biased-base : i64
                  (ptr-read
                    (ptr-offset
                      (int->ptr segment-bases : (Ptr i64))
                      (shr row-id 10)))]
                [row-ptr : (Ptr AstType)
                  (int->ptr
                    (+ biased-base (* row-id (ast-type-node-bytes)))
                    : (Ptr AstType))]
                [idx : i64
                  (ty-node-dedup-slot-index
                    (ty-node-dedup-hash (& (ptr-read row-ptr)))
                    mask)]
                (while (not (= (ptr-read (ptr-offset new-slots idx)) 0))
                  (set! idx (bit-and (+ idx 1) mask)))
                (ptr-write! (ptr-offset new-slots idx) slot)))))
        ;; The rehash fills slots it does not log.
        (ptr-write!
          (ptr-offset new-slots new-capacity)
          (+ ty-node-dedup-log-capacity 1))
        (set! (deref cursor).dedup-slots new-slots)
        (set! (deref cursor).dedup-capacity new-capacity)))))

(define (ty-node-dedup-grow!) : unit
  (unsafe
    (ast-type-pool-dedup-grow!
      (ast-type-pool-cursor-ptr ty-node-pool-revision-cell))))

;; Probe before appending. Every indexed ID belongs to the live prefix because
;; truncation clears the same index seen by all writers.
(define (ast-type-pool-dedup-probe-push!
  [cursor : (MutPtr AstTypePoolCursor)]
  [node : (& AstType)]) : i64
  (unsafe
    (let
      [capacity : i64 (deref cursor).dedup-capacity]
      [mask : i64 (- capacity 1)]
      [slots : (MutPtr i64) (deref cursor).dedup-slots]
      [segment-bases : i64 (deref cursor).segment-bases]
      [idx : i64 (ty-node-dedup-slot-index (ty-node-dedup-hash node) mask)]
      [result : i64 -1]
      (while (< result 0)
        (let
          [slot : i64 (ptr-read (ptr-offset slots idx))]
          (if (= slot 0)
            (let
              [id : i64 (ast-type-pool-append! cursor node)]
              (ptr-write! (ptr-offset slots idx) (+ id 1))
              (ty-node-dedup-note-filled! slots capacity idx)
              (set! (deref cursor).dedup-count (+ (deref cursor).dedup-count 1))
              (set! result id))
            (let
              [row-id : i64 (- slot 1)]
              [biased-base : i64
                (ptr-read
                  (ptr-offset
                    (int->ptr segment-bases : (Ptr i64))
                    (shr row-id 10)))]
              [row-ptr : (Ptr AstType)
                (int->ptr
                  (+ biased-base (* row-id (ast-type-node-bytes)))
                  : (Ptr AstType))]
              (if (ty-node-shallow-ptr-eq? row-ptr node)
                (set! result row-id)
                (set! idx (bit-and (+ idx 1) mask)))))))
      result)))

(define (ast-type-pool-push! [cell : u64] [node : (& AstType)]) : i64
  (unsafe
    (let
      [cursor : (MutPtr AstTypePoolCursor) (ast-type-pool-cursor-ptr cell)]
      [capacity : i64 (deref cursor).dedup-capacity]
      (when
        (= (deref cursor).revision 0)
        (ci.intern-runtime-abort-string "tl: append to retired type pool\n"))
      (when
        (>= (* (deref cursor).dedup-count 2) capacity)
        (when
          (>= capacity ty-node-dedup-max-capacity)
          (return (ast-type-pool-append! cursor node)))
        (ast-type-pool-dedup-grow! cursor))
      (ast-type-pool-dedup-probe-push! cursor node))))

;: Append a type to the installed pool, reusing its canonical ID on a hit.
(define (ty-node-push [node : (& AstType)]) : i64
  (if ast-node-pool-compat-context-explicit?
    (ast-type-pool-cell-push!
      (array-ref ast-node-pool-compat-context-cell 0).type-pool
      node)
    (ast-type-pool-push! ty-node-pool-revision-cell node)))

;: Intern the first `len` ids of `items` into the list store of the pool that
;: `ty-node-push` appends to.
(define (ty-node-list-intern
  [items : (& items (__tl_dyn-array i64))]
  [len : i64]) : i64
  (ast-type-pool-list-intern!
    (if ast-node-pool-compat-context-explicit?
      (ast-type-pool-cell-cursor
        (array-ref ast-node-pool-compat-context-cell 0).type-pool)
      ty-node-pool-revision-cell)
    items
    len))

;: Read the type node at `id` from the installed type pool.
;;
;; As with `ast-node-get`, cast the inner backing store through bytes so the
;; unchecked load uses AstType's real inline stride (`ast-type-node-bytes`).
(define (ty-node-get [id : i64]) : AstType
  (let
    [biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr ty-node-pool-segment-bases : (Ptr i64))
            (shr id 10))))]
    (unsafe
      (ptr-read
        (int->ptr (+ biased-base (* id (ast-type-node-bytes))) : (Ptr AstType))))))

;; Identity of the current type-node id space: bumped whenever ids may change
;; meaning (truncation discards ids; a pool-state install swaps the whole
;; space), so id-keyed side caches can guard on it. Immutable hash-consed
;; nodes make a stable generation sufficient for cache validity.
(define ty-node-pool-generation : i64
  0)

(define (ty-node-pool-generation-value) : i64
  ty-node-pool-generation)

;: Truncate the pool back to `mark` nodes (discard from a failed parse).
;; Dedup entries above `mark` would dangle, so the table is cleared; truncation
;; happens at most a few times per compile (parse rollback, per-compile reset).
(define (ty-node-pool-truncate! [mark : i64]) : unit
  (ast-type-pool-truncate! ty-node-pool-revision-cell mark true)
  unit)

(define (ty-node-pool-reset-to! [mark : i64]) : unit
  (ty-node-pool-truncate! mark)
  (set! ty-node-pool-exhausted false))

(define (ty-node-pool-reset!) : unit
  (ty-node-pool-truncate! 0)
  (set! ty-node-pool-exhausted false))

(define (ty-node-pool-state-capture) : AstTypeNodePoolState
  (AstTypeNodePoolState
    ty-node-pool-segment-bases
    (unsafe
      (deref (ast-type-pool-cursor-ptr ty-node-pool-revision-cell)).base-arena)
    ty-node-pool-exhausted
    (ast-type-pool-cursor-live-revision ty-node-pool-revision-cell)
    ty-node-pool-revision-cell))

(define (ast-node-pool-state-capture-to-cell! [cell-address : u64]) : unit
  (let
    [cell : (MutPtr i64)
      (unsafe
        (int->ptr cell-address : (MutPtr i64)))]
    (unsafe
      (ptr-write! cell ast-node-pool-segment-bases)
      (ptr-write! (ptr-offset cell 1) (ast-node-pool-len))
      (ptr-write! (ptr-offset cell 2) node-pool-base-arena)
      (ptr-write! (ptr-offset cell 3) ast-node-pool-storage-arena)
      (ptr-write! (ptr-offset cell 4) ast-node-pool-segment-count)
      (ptr-write! (ptr-offset cell 5) ast-node-span-slot-segment-bases)
      (ptr-write! (ptr-offset cell 6) ast-node-canonical-span-records)
      (ptr-write! (ptr-offset cell 7) ast-node-respan-records))))

(define (ty-node-pool-state-capture-to-cell! [cell-address : u64]) : unit
  (ast-type-pool-cell-write! cell-address (ty-node-pool-state-capture)))

(unsafe
  (define (ast-node-pools-state-install!
    [expr-pool : (& expr-pool AstExprNodePoolState)]
    [type-pool : (& type-pool AstTypeNodePoolState)]
    [owner-arena : i64]) : unit
    (set! ast-node-pool-segment-bases expr-pool.segment-bases)
    (set! ast-node-pool-count expr-pool.count)
    (set! ast-node-pool-storage-arena expr-pool.storage-arena)
    (set! ast-node-pool-segment-count expr-pool.segment-count)
    (set! ast-node-span-slot-segment-bases expr-pool.span-slot-segment-bases)
    (set! ast-node-canonical-span-records expr-pool.canonical-span-records)
    (set! ast-node-respan-records expr-pool.respan-records)
    (set! ty-node-pool-segment-bases type-pool.segment-bases)
    (set! ty-node-pool-revision-cell type-pool.revision-cell)
    (+= ty-node-pool-generation 1)
    (set! ty-node-pool-exhausted type-pool.exhausted)
    ;; Driver-created states allocate both pools in one persistent arena. Keep
    ;; the shared compatibility grow/persist target there after both installs.
    (set! node-pool-base-arena expr-pool.base-arena)
    (set! node-pool-owner-arena owner-arena)))

;; A pool context names a pair of shared state cells; it does not own them.
;; Each cell is a one-element dynamic array allocated in the pool's owner arena
;; (see `ast-node-pool-context-new-with-pool-owner`), and the context stores
;; the address of each cell's element storage directly, so the context is a
;; Copy handle independent of dynamic-array representation.
(defstruct AstNodePoolContext
  (expr-pool u64)
  (type-pool u64)
  (owner-arena i64))

;; Address of the state record in a cell. The cell macros below expand in
;; other modules too, so their templates name no module-local types.
(defmacro (ast-pool-cell-data [descriptor : Expr]) : Expr
  descriptor)

(define (ast-expr-pool-cell-ptr [descriptor : u64]) : (MutPtr
    AstExprNodePoolState)
  (unsafe
    (int->ptr descriptor : (MutPtr AstExprNodePoolState))))

(define (ast-type-pool-cell-ptr [descriptor : u64]) : (MutPtr
    AstTypeNodePoolState)
  (unsafe
    (int->ptr descriptor : (MutPtr AstTypeNodePoolState))))

(defmacro (ast-expr-pool-cell-read [descriptor : Expr]) : Expr
  `(unsafe
    (ptr-read (ast-expr-pool-cell-ptr ,descriptor))))

(defmacro (ast-type-pool-cell-read [descriptor : Expr]) : Expr
  `(unsafe
    (ptr-read (ast-type-pool-cell-ptr ,descriptor))))

(defmacro (ast-expr-pool-cell-write! [descriptor : Expr] [state : Expr]) : Expr
  `(unsafe
    (ptr-write! (ast-expr-pool-cell-ptr ,descriptor) ,state)))

(defmacro (ast-type-pool-cell-write! [descriptor : Expr] [state : Expr]) : Expr
  `(unsafe
    (ptr-write! (ast-type-pool-cell-ptr ,descriptor) ,state)))

;; Element-storage address of a one-element state cell.
(defmacro (ast-pool-cell-descriptor [cell : Expr]) : Expr
  `(unsafe
    (ptr->int (__tl_array-data ,cell))))

(unsafe
  (define (ast-node-pools-cells-install!
    [expr-cell : u64]
    [type-cell : u64]
    [owner-arena : i64]) : unit
    (let
      [expr-pool : AstExprNodePoolState (ast-expr-pool-cell-read expr-cell)]
      [type-pool : AstTypeNodePoolState (ast-type-pool-cell-read type-cell)]
      (unsafe
        (ast-node-pools-state-install! expr-pool type-pool owner-arena)))))

(define (ast-node-pool-context-shared-view
  [pools : (& pools AstNodePoolContext)]) : AstNodePoolContext
  (AstNodePoolContext pools.expr-pool pools.type-pool pools.owner-arena))

;; Clone the wrapper cells while retaining their backing storage and cursor.
(define (ast-node-pool-context-clone [pools : AstNodePoolContext]) : AstNodePoolContext
  (let
    [expr-cell : (__tl_dyn-array AstExprNodePoolState)
      (__tl_make-array (ast-expr-pool-cell-read pools.expr-pool))]
    [type-cell : (__tl_dyn-array AstTypeNodePoolState)
      (__tl_make-array (ast-type-pool-cell-read pools.type-pool))]
    (AstNodePoolContext
      (ast-pool-cell-descriptor expr-cell)
      (ast-pool-cell-descriptor type-cell)
      pools.owner-arena)))

;; Sibling wrappers over shared segments can adopt a refreshed revision
;; snapshot. The append cursor and index are already shared.
(define (ast-node-pool-context-adopt-newer-cells!
  [target-expr-cell-address : u64]
  [target-type-cell-address : u64]
  [source-expr-cell-address : u64]
  [source-type-cell-address : u64]) : unit
  (let
    [target-expr-cell : (MutPtr AstExprNodePoolState)
      (unsafe
        (int->ptr target-expr-cell-address : (MutPtr AstExprNodePoolState)))]
    [target-type-cell : (MutPtr AstTypeNodePoolState)
      (unsafe
        (int->ptr target-type-cell-address : (MutPtr AstTypeNodePoolState)))]
    [source-expr-cell : (Ptr AstExprNodePoolState)
      (unsafe
        (int->ptr source-expr-cell-address : (Ptr AstExprNodePoolState)))]
    [source-type-cell : (Ptr AstTypeNodePoolState)
      (unsafe
        (int->ptr source-type-cell-address : (Ptr AstTypeNodePoolState)))]
    [target-expr : AstExprNodePoolState
      (unsafe
        (ptr-read target-expr-cell))]
    [source-expr : AstExprNodePoolState
      (unsafe
        (ptr-read source-expr-cell))]
    [target-type : AstTypeNodePoolState
      (unsafe
        (ptr-read target-type-cell))]
    [source-type : AstTypeNodePoolState
      (unsafe
        (ptr-read source-type-cell))]
    (if (and
      (= target-expr.segment-bases source-expr.segment-bases)
      (> source-expr.count target-expr.count))
      (unsafe
        (ptr-write! target-expr-cell source-expr))
      unit)
    (if (and
      (= target-type.revision-cell source-type.revision-cell)
      (not (= source-type.revision target-type.revision))
      (> source-type.revision 0)
      (=
        source-type.revision
        (ast-type-pool-cursor-live-revision source-type.revision-cell)))
      (unsafe
        (ptr-write! target-type-cell source-type))
      unit)
    (ast-node-pool-compat-context-sync-installed!)))

(define (ast-node-pool-context-adopt-newer!
  [target : AstNodePoolContext]
  [source : AstNodePoolContext]) : unit
  (ast-node-pool-context-adopt-newer-cells!
    (ast-pool-cell-data target.expr-pool)
    (ast-pool-cell-data target.type-pool)
    (ast-pool-cell-data source.expr-pool)
    (ast-pool-cell-data source.type-pool)))

(define (ast-node-pool-context-from-cells
  [expr-pool : (__tl_dyn-array AstExprNodePoolState)]
  [type-pool : (__tl_dyn-array AstTypeNodePoolState)]
  [owner-arena : i64]) : AstNodePoolContext
  (AstNodePoolContext
    (ast-pool-cell-descriptor expr-pool)
    (ast-pool-cell-descriptor type-pool)
    owner-arena))

;; R3-P2b: these two cells are POOL STATE, not caller state. Any context that is
;; later installed hands them to `ast-node-pool-context-install!`, which points
;; the process-global `ast-node-pool-active-context` straight at them; from then
;; on every push, every `ast-node-pool-context-capture-active!` and every
;; `ast-node-pool-context-active-live` reader writes THROUGH these arrays. They
;; therefore have to outlive every transient arena that can be current while a
;; context is built -- the same invariant `node-pool-base-arena` above states
;; for the pool backing arrays, one level up.
;;
;; A transient arena that is only REWOUND hides a violation; one that is
;; DESTROYED turns it into a hard use-after-free, and macro expansion runs under
;; a per-declaration generation that is `tl_arena_destroy`d: an
;; import-placeholder expansion rebases the active pools onto captured CTFE
;; syntax pools, the context it installs owns cells in that declaration's
;; generation, and the next `capture-active!` -- two splices later, after the
;; generation is gone -- writes into freed pages. The class is pinned by
;; `tests/integration/arena_pool_context_escape.tl`.
;;
;; THE RULE, stated once so every constructor below can be checked against it:
;;
;;   the cells of an `AstNodePoolContext` must be allocated in the arena that
;;   owns the POOL they describe -- never in "whatever arena is current".
;;
;; Every constructor names that owner explicitly:
;;
;;   * `ast-node-pool-context-new-with-capacities-in-arena` describes a FRESH
;;     pool, so the owner is that pool's own `shared-arena` ("the context cells
;;     are part of the pool's retained ownership graph").
;;   * `ast-node-pool-context-capture-active-raw` describes the ACTIVE pool, so
;;     the base arena owns its cells outside a serial edit. During an edit,
;;     matching captures use the admission checkpoint described below.
;;   * `ast-node-pool-context-new` takes the owner as an argument and has no
;;     default, so a new call site cannot silently inherit the current arena.
;;
;; R3-P2c: an earlier form of this fix gated a redirect INSIDE
;; `ast-node-pool-context-new` on a global flag set while a macro-walk
;; generation was live. That was wrong in both directions:
;;
;;   * it OVERRODE a caller that had already chosen a deliberate owner.
;;     `-new-with-capacities-in-arena` sets the arena to the new pool's
;;     `shared-arena` and then calls this constructor; with the flag on, the
;;     cells were redirected to the GLOBAL base arena instead, so a pool built
;;     during an expansion described itself with cells owned by a different
;;     arena's lifetime. On an `embedded-stdlib-tlci` build the default native
;;     stdlib route re-hydrates the surface through exactly that constructor
;;     from inside macro expansion.
;;   * it was BYPASSABLE. Any future constructor that built cells without
;;     consulting the flag was silently outside the rule.
;;
;; Taking the owner as a parameter fixes both: there is no ambient default to
;; get wrong, and adding a constructor forces the author to name an owner.
;;
;; Arena handles identify stable roots, so targeting the named owner does not
;; require recapturing or republishing a physical chain head afterwards.
;; Pool contexts built by `ast-node-pool-context-new-with-pool-owner`, each two
;; fresh cells; the macro walk reports how many each fired declaration builds.
(cfg
  compile-profile
  (define ast-node-pool-context-profile-allocations : i64
    0))

(define (ast-node-pool-context-new-with-pool-owner
  [expr-pool : AstExprNodePoolState]
  [type-pool : AstTypeNodePoolState]
  [allocation-owner-arena : i64]
  [pool-owner-arena : i64]) : AstNodePoolContext
  (let
    [expr-cell : (__tl_dyn-array AstExprNodePoolState)
      (if (= allocation-owner-arena 0)
        (__tl_make-array AstExprNodePoolState 1)
        (in-arena
          (unsafe
            (arena.from-raw-handle allocation-owner-arena))
          (__tl_make-array AstExprNodePoolState 1)))]
    [type-cell : (__tl_dyn-array AstTypeNodePoolState)
      (if (= allocation-owner-arena 0)
        (__tl_make-array AstTypeNodePoolState 1)
        (in-arena
          (unsafe
            (arena.from-raw-handle allocation-owner-arena))
          (__tl_make-array AstTypeNodePoolState 1)))]
    (begin
      (cfg
        compile-profile
        (+= ast-node-pool-context-profile-allocations 1)
        unit)
      (unsafe
        (ptr-write!
          (ptr-cast (__tl_array-data expr-cell) : (MutPtr AstExprNodePoolState))
          expr-pool)
        (ptr-write!
          (ptr-cast (__tl_array-data type-cell) : (MutPtr AstTypeNodePoolState))
          type-pool))
      (AstNodePoolContext
        (ast-pool-cell-descriptor expr-cell)
        (ast-pool-cell-descriptor type-cell)
        pool-owner-arena))))

(define (ast-node-pool-context-new
  [expr-pool : (& AstExprNodePoolState)]
  [type-pool : (& AstTypeNodePoolState)]
  [owner-arena : i64]) : AstNodePoolContext
  (ast-node-pool-context-new-with-pool-owner
    (deref expr-pool)
    (deref type-pool)
    owner-arena
    owner-arena))

;; Captures must survive nested macro generations. During a loader edit its
;; admission checkpoint provides that lifetime; edit end restores the caller's
;; live wrapper cells before retiring the suffix.
(define (ast-node-pool-context-capture-active-raw) : AstNodePoolContext
  (let
    [captured : AstNodePoolContext
      (ast-node-pool-context-new-with-pool-owner
        (ast-node-pool-state-capture)
        (ty-node-pool-state-capture)
        (ast-edit-capture-arena
          ast-node-pool-segment-bases
          ty-node-pool-revision-cell
          node-pool-base-arena)
        node-pool-owner-arena)]
    (ast-node-pool-state-capture-to-cell!
      (ast-pool-cell-data captured.expr-pool))
    captured))

;; R3-P2c: THE BACKSTOP, and the answer to "what prevents the next one".
;;
;; Naming an owner at every constructor (above) is a rule a NEW call site can
;; still get wrong, typically from a producer nobody had enumerated. So the
;; guard is moved off the producers and onto the one place every escape of this
;; class must pass: the moment a transient generation is destroyed.
;;
;; `ast-node-pool-context-transient-witness` is the generation handle that is
;; live right now, published by the macro walk around each expansion.
;; `install!` records it, so the process-global always knows whether the cells it
;; currently aliases belong to a transient arena and to WHICH one. Before a
;; generation is destroyed the walk asks
;; `ast-node-pool-active-context-owned-by?`, and if the answer is yes it
;; RESEATS: re-captures the identical pool state into base-arena-owned cells and
;; re-installs. The pool state is copied by value, so nothing is lost; only the
;; cells the global aliases change, and they change to storage that outlives
;; every generation.
;;
;; This is why no future producer has to be enumerated. It does not matter which
;; path built the context or whether its author knew the rule: if it published
;; into the global from inside a generation, the destroy repairs it first.
(define ast-node-pool-context-transient-witness : i64
  0)
(define ast-node-pool-active-context-owner : i64
  0)

(define (ast-node-pool-context-transient-witness! [generation : i64]) : unit
  (set! ast-node-pool-context-transient-witness generation))

(define (ast-node-pool-active-context-owned-by? [generation : i64]) : bool
  (and (not (= generation 0)) (= ast-node-pool-active-context-owner generation)))

(define (ast-node-pool-active-context-reseat!) : unit
  (if (not ast-node-pool-active-context-installed?)
    (set! ast-node-pool-active-context-owner 0)
    (let
      [saved-witness : i64 ast-node-pool-context-transient-witness]
      [_clear : unit (set! ast-node-pool-context-transient-witness 0)]
      [fresh : AstNodePoolContext (ast-node-pool-context-capture-active-raw)]
      [_install : unit
        (unsafe
          (ast-node-pool-context-install! fresh))]
      (set! ast-node-pool-context-transient-witness saved-witness)
      (set! ast-node-pool-active-context-owner 0))))

(define ast-node-pool-compat-context-explicit? : bool
  false)
(define ast-node-pool-compat-context-cell : (__tl_dyn-array AstNodePoolContext)
  (__tl_make-array (ast-node-pool-context-capture-active-raw)))
(define ast-node-pool-compat-saved-context-cell : (__tl_dyn-array
    AstNodePoolContext)
  (__tl_make-array (ast-node-pool-context-capture-active-raw)))

(define (ast-node-pool-context-capture-active) : AstNodePoolContext
  (if ast-node-pool-compat-context-explicit?
    (let
      [compat : AstNodePoolContext
        (array-ref ast-node-pool-compat-context-cell 0)]
      (ast-node-pool-context-new-with-pool-owner
        (ast-expr-pool-cell-read compat.expr-pool)
        (ast-type-pool-cell-read compat.type-pool)
        ;; Describes the compat pool, so the compat pool's base arena owns it.
        (__tl-project-field
          (ast-expr-pool-cell-read compat.expr-pool)
          base-arena)
        compat.owner-arena))
    (ast-node-pool-context-capture-active-raw)))

(define ast-node-pool-active-context-installed? : bool
  false)
(define ast-node-pool-active-context : AstNodePoolContext
  (ast-node-pool-context-capture-active))

(define (ast-node-pool-active-context-capture-expr!) : unit
  (if ast-node-pool-active-context-installed?
    (ast-node-pool-state-capture-to-cell!
      (ast-pool-cell-data
        (__tl-project-field ast-node-pool-active-context expr-pool)))
    unit))

;; Compatibility selection can point the globals at a different pool while
;; leaving the active wrapper installed. Refresh the matching wrappers only.
(define (ast-type-pool-cell-refresh-revision!
  [type-cell : u64]
  [cursor : u64]
  [revision : i64]) : unit
  (unsafe
    (let
      [state : (MutPtr AstTypeNodePoolState) (ast-type-pool-cell-ptr type-cell)]
      (when
        (= (deref state).revision-cell cursor)
        (set! (deref state).revision revision)))))

(define (ast-node-pool-refresh-type-revision! [cursor : u64] [revision : i64]) : unit
  (when
    ast-node-pool-compat-context-explicit?
    (ast-type-pool-cell-refresh-revision!
      (array-ref ast-node-pool-compat-context-cell 0).type-pool
      cursor
      revision))
  (when
    ast-node-pool-active-context-installed?
    (ast-type-pool-cell-refresh-revision!
      (__tl-project-field ast-node-pool-active-context type-pool)
      cursor
      revision)))

(define ast-node-pool-reader-explicit? : bool
  false)
(define ast-node-pool-reader-context : AstNodePoolContext
  (ast-node-pool-context-capture-active))

(define (ast-node-pool-reader-use! [pools : AstNodePoolContext]) : unit
  (set! ast-node-pool-reader-context pools)
  (set! ast-node-pool-reader-explicit? true))

(define (ast-node-pool-reader-clear!) : unit
  (set! ast-node-pool-reader-explicit? false))

;; The selected cells and backing arenas must stay live through
;; ast-node-pool-compat-context-clear!, which restores the previous pool.
(unsafe
  (define (ast-node-pool-compat-context-use! [pools : AstNodePoolContext]) : unit
    (set!
      (array-ref ast-node-pool-compat-saved-context-cell 0)
      (ast-node-pool-context-capture-active-raw))
    (set! (array-ref ast-node-pool-compat-context-cell 0) pools)
    (set! ast-node-pool-compat-context-explicit? true)
    (let
      [context : AstNodePoolContext
        (array-ref ast-node-pool-compat-context-cell 0)]
      (unsafe
        (ast-node-pools-cells-install!
          context.expr-pool
          context.type-pool
          context.owner-arena)))))

(define (ast-node-pool-compat-context-clear!) : unit
  (when
    ast-node-pool-compat-context-explicit?
    (let
      [context : AstNodePoolContext
        (array-ref ast-node-pool-compat-saved-context-cell 0)]
      (unsafe
        (ast-node-pools-cells-install!
          context.expr-pool
          context.type-pool
          context.owner-arena)))
    (set! ast-node-pool-compat-context-explicit? false)))

(define (ast-node-pool-compat-context-active?) : bool
  ast-node-pool-compat-context-explicit?)

(define (ast-node-pool-compat-context-current) : AstNodePoolContext
  (array-ref ast-node-pool-compat-context-cell 0))

(define (ast-node-pool-compat-context-sync-installed!) : unit
  (if ast-node-pool-compat-context-explicit?
    (let
      [context : AstNodePoolContext
        (array-ref ast-node-pool-compat-context-cell 0)]
      (unsafe
        (ast-node-pools-cells-install!
          context.expr-pool
          context.type-pool
          context.owner-arena)))
    unit))

(define (ast-node-pool-context-snapshot [pools : AstNodePoolContext]) : AstNodePoolContext
  (ast-node-pool-context-new-with-pool-owner
    (ast-expr-pool-cell-read pools.expr-pool)
    (ast-type-pool-cell-read pools.type-pool)
    (ast-node-pool-context-payload-arena pools)
    pools.owner-arena))

(define (ast-node-pool-context-capture-active! [pools : AstNodePoolContext]) : unit
  (unless
    ast-node-pool-compat-context-explicit?
    (ast-node-pool-state-capture-to-cell! (ast-pool-cell-data pools.expr-pool))
    (ty-node-pool-state-capture-to-cell! (ast-pool-cell-data pools.type-pool))))

(define (ast-node-pool-context-adopt-active-expr! [pools : AstNodePoolContext]) : unit
  (let
    [state : AstExprNodePoolState (ast-expr-pool-cell-read pools.expr-pool)]
    (when
      (and
        (= state.segment-bases ast-node-pool-segment-bases)
        (< state.count ast-node-pool-count))
      (ast-node-pool-state-capture-to-cell! pools.expr-pool))))

;; This owner explicitly takes over subsequent global expression updates.
(unsafe
  (define (ast-node-pool-context-publish-newer! [pools : AstNodePoolContext]) : unit
    (unless
      ast-node-pool-compat-context-explicit?
      (ast-node-pool-context-adopt-active-expr! pools)
      (unsafe
        (ast-node-pool-context-install! pools)))))

(define (ast-node-pool-active-context-clear!) : unit
  (set! ast-node-pool-active-context-installed? false))

;: Whether an explicit pool context is installed, i.e. whether
;: `ast-node-pool-context-active-live` shares cells with the pushers.
(define (ast-node-pool-has-active-context?) : bool
  ast-node-pool-active-context-installed?)

;: The installed pool context, SHARING its cells with the globals the pushers
;: read. `ast-node-pool-context-capture-active` snapshots into fresh wrapper
;: cells over the same backing storage.
;: Only meaningful while `ast-node-pool-has-active-context?` holds.
(define (ast-node-pool-context-active-live) : AstNodePoolContext
  ast-node-pool-active-context)

(define (ast-node-pool-active-context-expr-cell-address) : u64
  (ast-pool-cell-data
    (__tl-project-field-name ast-node-pool-active-context "expr-pool")))

(define (ast-node-pool-active-context-type-cell-address) : u64
  (ast-pool-cell-data
    (__tl-project-field-name ast-node-pool-active-context "type-pool")))

;; The newest segment of the active node-pool chain. The pool arena's live
;; chain is only reachable from this head (overflow segments link newest->root
;; by `prev`), so a reset/destroy that starts from the make() root handle leaks
;; every overflow segment. Callers releasing a grown pool arena must destroy
;; from this head.
(define (ast-node-pool-base-arena-handle) : i64
  node-pool-base-arena)

(define (ast-node-pool-owner-arena-handle) : i64
  node-pool-owner-arena)

(define (ast-node-pool-expr-storage-arena-handle) : i64
  ast-node-pool-storage-arena)

(define (ast-node-pool-type-storage-arena-handle) : i64
  (ast-type-pool-cursor-storage-arena ty-node-pool-revision-cell))

;; Installs borrowed storage in the process-global pool. The caller must
;; replace it before either wrapper cell or either pool's backing storage
;; can be reset or released.
(unsafe
  (define (ast-node-pool-context-install! [pools : AstNodePoolContext]) : unit
    (if ast-node-pool-compat-context-explicit?
      unit
      (in-arena
        (unsafe
          (arena.from-raw-handle (ast-node-pool-context-base-arena pools)))
        (compiler-arena-debug-assert-pool-install!
          (__tl-project-field
            (ast-expr-pool-cell-read pools.expr-pool)
            base-arena))
        (unsafe
          (ast-node-pools-cells-install!
            pools.expr-pool
            pools.type-pool
            pools.owner-arena))
        (let
          [stable : AstNodePoolContext pools]
          [source : (Ptr i64)
            (unsafe
              (int->ptr (ast-place-address stable) : (Ptr i64)))]
          [dest : (MutPtr i64)
            (unsafe
              (ptr-cast
                (ptr-addr-of ast-node-pool-active-context)
                : (MutPtr i64)))]
          (unsafe
            (ptr-write! dest (ptr-read source))
            (ptr-write! (ptr-offset dest 1) (ptr-read (ptr-offset source 1)))
            (ptr-write! (ptr-offset dest 2) (ptr-read (ptr-offset source 2)))))
        ;; R3-P2c: remember WHICH transient generation, if any, was live when
        ;; these cells were published. See `ast-node-pool-active-context-reseat!`.
        (set!
          ast-node-pool-active-context-owner
          ast-node-pool-context-transient-witness)
        (set! ast-node-pool-active-context-installed? true)))))

;; A nested check borrows its argument pools. Save the selected cells, including
;; the distinction between a legacy scalar installation and an explicit owner.
(defstruct AstPoolSelection
  (pools AstNodePoolContext)
  (installed bool)
  (transient-owner i64))

(define (ast-pool-selection-save) : AstPoolSelection
  (AstPoolSelection
    (if ast-node-pool-active-context-installed?
      (ast-node-pool-context-active-live)
      (ast-node-pool-context-capture-active))
    ast-node-pool-active-context-installed?
    ast-node-pool-active-context-owner))

(define (ast-node-pool-context-matches-storage? [pools : AstNodePoolContext]) : bool
  (and
    (=
      (ast-node-pool-context-expr-segment-bases pools)
      ast-node-pool-segment-bases)
    (=
      (ast-type-pool-cell-read pools.type-pool).revision-cell
      ty-node-pool-revision-cell)))

(define (ast-node-pool-context-capture-writes! [pools : AstNodePoolContext]) : unit
  (when
    (ast-node-pool-context-matches-storage? pools)
    (ast-node-pool-context-capture-active! pools)))

;; A phase may switch wrappers while appending to its caller's storage. Keep
;; those appends when reselecting the caller; leave an unrelated owner alone.
(unsafe
  (define (ast-pool-selection-restore! [saved : AstPoolSelection]) : unit
    (unless
      ast-node-pool-compat-context-explicit?
      (ast-node-pool-context-capture-writes! saved.pools)
      (unsafe
        (ast-node-pool-context-install! saved.pools))
      (set! ast-node-pool-active-context-installed? saved.installed)
      (set! ast-node-pool-active-context-owner saved.transient-owner))))

;; Commit an alias's completed writes into the selected storage. Helpers
;; cannot transfer ownership of a foreign pool or install their wrapper cells.
(define (ast-node-pool-context-publish-to-compat! [pools : AstNodePoolContext]) : unit
  (when
    (ast-node-pool-context-matches-storage? pools)
    (unsafe
      (ast-node-pools-cells-install!
        pools.expr-pool
        pools.type-pool
        node-pool-owner-arena))
    (if ast-node-pool-compat-context-explicit?
      (let
        [selected : AstNodePoolContext (ast-node-pool-compat-context-current)]
        (ast-node-pool-state-capture-to-cell! selected.expr-pool)
        (ty-node-pool-state-capture-to-cell! selected.type-pool))
      (when
        ast-node-pool-active-context-installed?
        (ast-node-pool-context-capture-active!
          (ast-node-pool-context-active-live))))))

(defmacro (ast-node-pool-context-expr-len [pools : Expr]) : i64
  `(ast-expr-pool-cursor-count
    (unsafe
      (deref
        (ast-expr-pool-cell-ptr (__tl-project-field-name ,pools "expr-pool"))).segment-bases)))

(defmacro (ast-node-pool-context-expr-capacity [pools : Expr]) : i64
  `(*
    (ast-node-pool-context-expr-segment-count ,pools)
    ast-expr-node-pool-segment-size))

(defmacro (ast-node-pool-context-expr-segment-count [pools : Expr]) : i64
  `(ast-expr-pool-cursor-segments
    (unsafe
      (deref
        (ast-expr-pool-cell-ptr (__tl-project-field-name ,pools "expr-pool"))).segment-bases)))

(defmacro (ast-node-pool-context-expr-segment-bytes [pools : Expr]) : i64
  `(*
    (ast-node-pool-context-expr-segment-count ,pools)
    ast-expr-node-pool-segment-bytes))

(defmacro (ast-node-pool-context-type-len [pools : Expr]) : i64
  `(ast-type-pool-cursor-count
    (unsafe
      (deref
        (ast-type-pool-cell-ptr (__tl-project-field-name ,pools "type-pool"))).revision-cell)))

(defmacro (ast-node-pool-context-type-capacity [pools : Expr]) : i64
  `(*
    (ast-node-pool-context-type-segment-count ,pools)
    ast-type-node-pool-segment-size))

(defmacro (ast-node-pool-context-type-segment-count [pools : Expr]) : i64
  `(ast-type-pool-cursor-segment-count
    (unsafe
      (deref
        (ast-type-pool-cell-ptr (__tl-project-field-name ,pools "type-pool"))).revision-cell)))

(defmacro (ast-node-pool-context-type-segment-bytes [pools : Expr]) : i64
  `(*
    (ast-node-pool-context-type-segment-count ,pools)
    ast-type-node-pool-segment-bytes))

(defmacro (ast-node-pool-context-expr-storage-arena [pools : Expr]) : i64
  `(unsafe
    (deref
      (ast-expr-pool-cell-ptr (__tl-project-field-name ,pools "expr-pool"))).storage-arena))

(defmacro (ast-node-pool-context-type-storage-arena [pools : Expr]) : i64
  `(ast-type-pool-cursor-storage-arena
    (unsafe
      (deref
        (ast-type-pool-cell-ptr (__tl-project-field-name ,pools "type-pool"))).revision-cell)))

(defmacro (ast-node-pool-context-type-exhausted? [pools : Expr]) : bool
  `(unsafe
    (deref
      (ast-type-pool-cell-ptr (__tl-project-field-name ,pools "type-pool"))).exhausted))

(defmacro (ast-node-pool-context-base-arena [pools : Expr]) : i64
  `(unsafe
    (deref
      (ast-expr-pool-cell-ptr (__tl-project-field-name ,pools "expr-pool"))).base-arena))

(defmacro (ast-node-pool-context-owner-arena [pools : Expr]) : i64
  `(__tl-project-field-name ,pools "owner-arena"))

;; During a serial loader edit, logical rows keep their existing IDs and
;; segment addresses. Their variable-sized payloads and capture cells follow
;; the edit checkpoint. Foreign pools and the directories used to grow either pool
;; keep their own structural owners.
(define ast-edit-payload-arena : i64
  0)
(define ast-edit-expr-bases : i64
  0)
(define ast-edit-type-cursor : u64
  (cast 0 : u64))
(define ast-edit-entry-selection : AstPoolSelection
  (AstPoolSelection (AstNodePoolContext 0 0 0) false 0))

(define (ast-node-pool-edit-owner-set! [owner : i64]) : unit
  (if (= owner 0)
    (unsafe
      ;; Captures made during this edit can survive a nested macro generation,
      ;; but their wrapper cells may belong to the suffix about to be retired.
      ;; Publish the final cursors through the original caller's live cells.
      (when
        (and
          (= ast-edit-type-cursor ty-node-pool-revision-cell)
          (= ast-edit-expr-bases ast-node-pool-segment-bases))
        (if ast-edit-entry-selection.installed
          (ast-pool-selection-restore! ast-edit-entry-selection)
          (ast-node-pool-active-context-clear!))))
    (begin
      (set!
        ast-edit-entry-selection
        (AstPoolSelection
          (ast-node-pool-context-active-live)
          ast-node-pool-active-context-installed?
          ast-node-pool-active-context-owner))
      (set! ast-edit-expr-bases ast-node-pool-segment-bases)
      (set! ast-edit-type-cursor ty-node-pool-revision-cell)))
  (set! ast-edit-payload-arena owner))

(define (ast-edit-capture-arena [bases : i64] [cursor : u64] [base : i64]) : i64
  (if (and
    (> ast-edit-payload-arena 0)
    (= ast-edit-expr-bases bases)
    (= ast-edit-type-cursor cursor))
    ast-edit-payload-arena
    base))

(define (ast-node-pool-context-payload-arena [pools : AstNodePoolContext]) : i64
  (ast-edit-capture-arena
    (ast-node-pool-context-expr-segment-bases pools)
    (ast-type-pool-cell-read pools.type-pool).revision-cell
    (ast-node-pool-context-base-arena pools)))

;; Segments have no interior pointers into their backing arenas, so adding one
;; never copies or relocates prior nodes. Expression and type segments use
;; separate small-root storage chains; payloads, dedup state, segment tables,
;; and context cells remain in `base-arena`.
(define (ast-node-pool-storage-arenas-destroy!
  [expr-storage : i64]
  [type-storage : i64]
  [base-arena : i64]) : unit
  (let
    [current-arena : i64 (arena.tl_arena_current)]
    (if (or (= current-arena expr-storage) (= current-arena type-storage))
      (unsafe
        (arena.tl_arena_set base-arena))
      unit)
    (if (= expr-storage 0)
      unit
      (unsafe
        (arena.tl_arena_destroy expr-storage)))
    (if (or (= type-storage 0) (= type-storage expr-storage))
      unit
      (unsafe
        (arena.tl_arena_destroy type-storage)))))

(define (ast-node-pool-context-type-retire!
  [pools : (& pools AstNodePoolContext)]) : unit
  (let
    [state : AstTypeNodePoolState (ast-type-pool-cell-read pools.type-pool)]
    (unsafe
      (set! (deref (ast-type-pool-cursor-ptr state.revision-cell)).revision 0))))

(define (ast-node-pool-context-destroy-storage! [pools : AstNodePoolContext]) : unit
  (ast-node-pool-context-type-retire! (& pools))
  (ast-node-pool-storage-arenas-destroy!
    (ast-node-pool-context-expr-storage-arena pools)
    (ast-node-pool-context-type-storage-arena pools)
    (ast-node-pool-context-base-arena pools)))

(define (ast-node-pool-context-new-with-capacities-in-arena
  [expr-capacity : i64]
  [type-capacity : i64]
  [base-arena : i64]) : AstNodePoolContext
  (let
    [expr-pool : AstExprNodePoolState
      (ast-expr-node-pool-state-init expr-capacity base-arena)]
    [type-pool : AstTypeNodePoolState
      (ast-type-node-pool-state-init type-capacity expr-pool.base-arena)]
    [shared-arena : i64 type-pool.base-arena]
    ;; The context cells are part of the pool's retained ownership graph. If
    ;; they land in the caller's active scratch arena, committing the pool and
    ;; releasing that scratch arena leaves every explicit pool access dangling.
    [pools : AstNodePoolContext
      (ast-node-pool-context-new-with-pool-owner
        (ast-expr-node-pool-state-with-base-arena expr-pool shared-arena)
        (ast-type-node-pool-state-with-base-arena type-pool shared-arena)
        shared-arena
        shared-arena)]
    pools))

(define (ast-node-pool-context-new-with-capacities
  [expr-capacity : i64]
  [type-capacity : i64]) : AstNodePoolContext
  (ast-node-pool-context-new-with-capacities-in-arena
    expr-capacity
    type-capacity
    (arena.tl_arena_current)))

(define (ast-node-pool-context-reset-to!
  [pools : AstNodePoolContext]
  [expr-mark : i64]
  [type-mark : i64]) : unit
  (ast-expr-pool-cell-write!
    pools.expr-pool
    (ast-expr-node-pool-state-reset-to
      (ast-expr-pool-cell-read pools.expr-pool)
      expr-mark))
  (ast-type-pool-cell-write!
    pools.type-pool
    (ast-type-node-pool-state-reset-to
      (ast-type-pool-cell-read pools.type-pool)
      type-mark))
  (ast-node-pool-compat-context-sync-installed!))

;; Clear the shared index without changing any live IDs.
(define (ast-node-pool-context-type-dedup-clear! [pools : AstNodePoolContext]) : unit
  (ast-type-pool-dedup-clear!
    (ast-type-pool-cell-read pools.type-pool).revision-cell))

(define (ast-node-pool-context-expr-installed? [pools : AstNodePoolContext]) : bool
  (if (ast-node-pool-compat-context-active?)
    (=
      (ast-node-pool-context-expr-cell-address pools)
      (ast-node-pool-context-expr-cell-address
        (ast-node-pool-compat-context-current)))
    (and
      (ast-node-pool-has-active-context?)
      (=
        (ast-node-pool-context-expr-cell-address pools)
        (ast-node-pool-context-expr-cell-address
          (ast-node-pool-context-active-live))))))

(define (ast-node-pool-context-expr-cell-address [pools : AstNodePoolContext]) : i64
  (cast
    (unsafe
      (ptr->int (ptr-cast (ast-expr-pool-cell-ptr pools.expr-pool) : (Ptr u8))))
    : i64))

;; Publish a completed explicit expression-pool transaction to transitional
;; global constructors when its cells belong to the installed owner. Callers
;; that build and then truncate temporary nodes must invoke this only after the
;; durable cursor is known; exposing each intermediate cursor lets a nested
;; legacy constructor observe replacement nodes that are about to be rewound.
(define (ast-node-pool-context-expr-sync-installed!
  [pools : AstNodePoolContext]) : unit
  (if (not (ast-node-pool-context-expr-installed? pools))
    unit
    (let
      [state : AstExprNodePoolState (ast-expr-pool-cell-read pools.expr-pool)]
      (set! ast-node-pool-segment-bases state.segment-bases)
      (set! ast-node-pool-count state.count)
      (set! ast-node-pool-storage-arena state.storage-arena)
      (set! ast-node-pool-segment-count state.segment-count)
      (set! ast-node-span-slot-segment-bases state.span-slot-segment-bases)
      (set! ast-node-canonical-span-records state.canonical-span-records)
      (set! ast-node-respan-records state.respan-records)
      (set! node-pool-base-arena state.base-arena)
      (set! node-pool-owner-arena pools.owner-arena))))

(define (ast-node-pool-context-expr-push
  [pools : AstNodePoolContext]
  [node : AstExpr]) : i64
  (let
    [id : i64
      (ast-expr-node-pool-state-push-cell-ptr!
        (ast-expr-pool-cell-ptr pools.expr-pool)
        (& node))]
    ;; Compatibility adapters historically require eager publication.
    ;; Ordinary explicit owners publish at their stable phase boundary.
    (ast-node-pool-compat-context-sync-installed!)
    id))

(define (ast-expr-push-with-source-span
  [pools : AstNodePoolContext]
  [node : AstExpr]
  [span : AstSourceSpan]) : i64
  ;; A parsed leaf and its source provenance are published together.
  (let
    [expr-cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr pools.expr-pool)]
    [id : i64 (ast-expr-node-pool-state-push-cell-ptr! expr-cell (& node))]
    [view : i64
      (ast-expr-node-pool-state-source-view-cell-ptr! expr-cell id span)]
    (ast-node-pool-compat-context-sync-installed!)
    view))

;; Mutate an `AstExprNodePoolState` cell directly in place from a borrowed
;; `AstExpr`, avoiding the 2x 72-byte cell copy (`tl_copy_chunks_9`) and
;; 40-byte value copy that `ptr-read` + `push-in-place!` + `ptr-write!` paid
;; on every AST node push.
(define (ast-expr-node-pool-state-push-cell-ptr!
  [cell : (MutPtr AstExprNodePoolState)]
  [node : (& node AstExpr)]) : i64
  (let
    [segment-bases : i64
      (unsafe
        (deref cell).segment-bases)]
    [id : i64 (ast-expr-pool-cursor-claim! segment-bases)]
    [segment : i64 (shr id ast-expr-node-pool-segment-shift)]
    [segment-count : i64 (ast-expr-pool-cursor-segments segment-bases)]
    (if (< segment segment-count)
      (unsafe
        (set! (deref cell).segment-count segment-count))
      (unsafe
        (set!
          (deref cell).storage-arena
          (ast-expr-pool-cursor-cover!
            segment-bases
            (deref cell).span-slot-segment-bases
            (deref cell).storage-arena
            id))
        (set!
          (deref cell).segment-count
          (ast-expr-pool-cursor-segments segment-bases))))
    (let
      [biased-base : i64
        (unsafe
          (ptr-read (ptr-offset (int->ptr segment-bases : (Ptr i64)) segment)))]
      [dest : (MutPtr i64)
        (unsafe
          (int->ptr (+ biased-base (* id (ast-expr-node-bytes))) : (MutPtr i64)))]
      [source : (Ptr i64)
        (unsafe
          (int->ptr (ast-place-address node) : (Ptr i64)))]
      [storage-tag : i64
        (unsafe
          (ptr-read source))]
      (unsafe
        (ptr-write! dest storage-tag)
        (ptr-write! (ptr-offset dest 1) (ptr-read (ptr-offset source 1)))
        (ptr-write! (ptr-offset dest 2) (ptr-read (ptr-offset source 2)))
        (ptr-write! (ptr-offset dest 3) (ptr-read (ptr-offset source 3)))
        (when
          (= (comptime (size-of (type String))) 16)
          (ptr-write! (ptr-offset dest 4) (ptr-read (ptr-offset source 4))))
        (set! (deref cell).count (+ id 1))
        (ast-expr-span-slot-store! (deref cell).span-slot-segment-bases id 0))
      (when
        (= storage-tag ast-expr-macro-expansion-storage-tag)
        (ast-expr-node-pool-state-note-span-cell-ptr! cell id node))
      id)))

;; Scalar cell-address entrypoint for an aggregate pool embedded in a borrowed
;; outer state object. This avoids materializing an owned AstNodePoolContext at
;; the boundary while retaining the same grow/base-arena synchronization.
(define (ast-node-pool-context-expr-push-cells
  [expr-cell-address : u64]
  [type-cell-address : u64]
  [node : (& AstExpr)]) : i64
  (let
    [expr-cell : (MutPtr AstExprNodePoolState)
      (unsafe
        (int->ptr expr-cell-address : (MutPtr AstExprNodePoolState)))]
    [current-base-arena : i64
      (unsafe
        (deref expr-cell).base-arena)]
    [id : i64 (ast-expr-node-pool-state-push-cell-ptr! expr-cell node)]
    [next-base-arena : i64
      (unsafe
        (deref expr-cell).base-arena)]
    (when
      (not (= current-base-arena next-base-arena))
      (let
        [type-cell : (MutPtr AstTypeNodePoolState)
          (unsafe
            (int->ptr type-cell-address : (MutPtr AstTypeNodePoolState)))]
        (unsafe
          (ptr-write!
            type-cell
            (ast-type-node-pool-state-with-base-arena
              (ptr-read type-cell)
              next-base-arena)))))
    (when
      ast-node-pool-compat-context-explicit?
      (ast-node-pool-compat-context-sync-installed!))
    id))

(define (ast-node-pool-context-expr-push-borrowed
  [pools : (& pools AstNodePoolContext)]
  [node : (& AstExpr)]) : i64
  (ast-node-pool-context-expr-push-cells
    (ast-pool-cell-data pools.expr-pool)
    (ast-pool-cell-data pools.type-pool)
    node))

;; Immediate representation-level view of one row in the current pool
;; generation. Segments never relocate, so appending or rewriting other rows
;; cannot invalidate the address; reset/generation handoff and rewriting this
;; exact row still end the view's lifetime. Keeping this as a macro lets
;; aggregate call lowering hand the stable row directly to the callee instead
;; of returning it through a second 32-byte value slot.
(defmacro (ast-expr-segment-bases-shared-view
  [segment-bases : Expr]
  [id : Expr]) : Expr
  `(let
    [bases-address : i64 ,segment-bases]
    [row-id : i64 ,id]
    [biased-base : i64
      (unsafe
        (ptr-read
          (ptr-offset
            (int->ptr bases-address : (Ptr i64))
            (shr row-id ast-expr-node-pool-segment-shift))))]
    (unsafe
      (ptr-read
        (int->ptr
          (+ biased-base (* row-id (ast-expr-node-bytes)))
          : (Ptr AstExpr))))))

;; Segment-bases pointer of the context's live expr-pool cell. A grow appends to
;; this table in place and never moves it, and a push rewrites the cell without
;; changing the pointer, so a walk may cache it across reads; only installing a
;; different pool context invalidates it.
(define (ast-node-pool-context-expr-segment-bases
  [pools : (& pools AstNodePoolContext)]) : i64
  (__tl-project-field
    (unsafe
      (ptr-read (ast-expr-pool-cell-ptr pools.expr-pool)))
    segment-bases))

;; The prepared owner's rows remain stable throughout this read-only scan.
;; A segment walk loads its biased base once and reads only live row tags;
;; no row or view survives a pool mutation or generation handoff.
(define (ast-node-pool-context-has-spmd? [pools : (& pools AstNodePoolContext)]) : bool
  (let
    [bases : i64 (ast-node-pool-context-expr-segment-bases pools)]
    [count : i64 (ast-node-pool-context-expr-len pools)]
    [index : i64 0]
    (while (< index count)
      (let
        [end : i64
          (if (< (+ index ast-expr-node-pool-segment-size) count)
            (+ index ast-expr-node-pool-segment-size)
            count)]
        [base : i64
          (unsafe
            (ptr-read
              (ptr-offset
                (int->ptr bases : (Ptr i64))
                (shr index ast-expr-node-pool-segment-shift))))]
        [address : i64 (+ base (* index (ast-expr-node-bytes)))]
        [remaining : i64 (- end index)]
        (while (> remaining 0)
          (match (unsafe
            (ptr-read (int->ptr address : (Ptr AstExpr))))
            [(or (Foreach _) (SpmdReduce _) (SpmdScan _) (SpmdCompact _)
                 (SpmdBroadcast _ _) (SpmdShuffle _ _))
              (return true)]
            [_ unit])
          (+= address (ast-expr-node-bytes))
          (-= remaining 1))
        (set! index end)))
    false))

;; Segment-bases pointer of the process-global (installed) expression pool, the
;; one `ast-node-get` reads.
(define (ast-node-pool-active-expr-segment-bases) : i64
  ast-node-pool-segment-bases)

(define (ast-node-pool-context-expr-get
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : AstExpr
  (ast-expr-segment-bases-get
    (ast-node-pool-context-expr-segment-bases pools)
    id))

;; Expansion markers can show their child's slot but don't charge for it.
(define (ast-expr-own-slot [cell : (MutPtr AstExprNodePoolState)] [id : i64]) : i64
  (unsafe
    (if (or
      (< id 0)
      (>= id (ast-expr-pool-cursor-count (deref cell).segment-bases)))
      0
      (let
        [slot : i64
          (ast-expr-span-slot-get-from-bases
            (deref cell).span-slot-segment-bases
            id)]
        (if (ast-expr-span-slot-own?
          slot
          id
          (deref cell).canonical-span-records
          (deref cell).respan-records)
          slot
          0)))))

(define (ast-expr-slot-view-count [respans : i64] [slot : i64]) : i64
  (cond
    [(> slot 0) 1]
    [(= slot 0) 0]
    [else (+ 2 (ast-expr-respan-middle-count respans (- (- 0 slot) 1)))]))

;; Budgeted walks charge once per source view, including every selected cfg.
(define (ast-node-pool-context-expr-span-view-count
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : i64
  (let
    [cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr pools.expr-pool)]
    (ast-expr-slot-view-count
      (unsafe
        (deref cell).respan-records)
      (ast-expr-own-slot cell id))))

;; Read a row's own views in application order, from located to outermost.
;; AT is zero-based and below the view count.
(define (ast-expr-slot-view-at
  [canonical : i64]
  [respans : i64]
  [slot : i64]
  [at : i64]) : AstSourceSpan
  (if (> slot 0)
    (__tl-project-field
      (ast-expr-canonical-record-get canonical (- slot 1))
      span)
    (let
      [index : i64 (- (- 0 slot) 1)]
      (cond
        [(= at 0)
          (ast-expr-respan-located-span
            canonical
            (& (ast-expr-respan-record-get respans index)))]
        [(<= at (ast-expr-respan-middle-count respans index))
          (ast-expr-respan-middle-get respans index (- at 1))]
        [else
          (__tl-project-field (ast-expr-respan-record-get respans index) span)]))))

(define (ast-node-pool-context-expr-span-view-at
  [pools : (& pools AstNodePoolContext)]
  [id : i64]
  [at : i64]) : AstSourceSpan
  (unsafe
    (let
      [cell : (MutPtr AstExprNodePoolState)
        (ast-expr-pool-cell-ptr pools.expr-pool)]
      (ast-expr-slot-view-at
        (deref cell).canonical-span-records
        (deref cell).respan-records
        (ast-expr-span-slot-get-from-bases
          (deref cell).span-slot-segment-bases
          id)
        at))))

;; A surface record for a just-pushed row. Longer sequences are temporary
;; decoder storage, copied into the destination pool before it escapes.
(defenum AstExprOwnProvenance
  (Own AstSourceSpan)
  (View AstSourceSpan AstSourceSpan)
  (Many (__tl_dyn-array AstSourceSpan)))

(define (ast-node-pool-context-expr-attach-provenance!
  [pools : (& pools AstNodePoolContext)]
  [id : i64]
  [provenance : (& AstExprOwnProvenance)]) : unit
  (let
    [cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr pools.expr-pool)]
    (match provenance
      [(Own span) (ast-expr-attach-span! cell id span false span)]
      [(View located view) (ast-expr-attach-span! cell id located true view)]
      [(Many spans)
        (let
          [last : i64 (- (array-length spans) 1)]
          (ast-expr-attach-span!
            cell
            id
            (array-ref spans 0)
            true
            (array-ref spans last))
          (let
            [slot : (MutPtr AstExprSpanOverflow)
              (ast-expr-respan-reserve-middle!
                (unsafe
                  (deref cell).respan-records)
                (- last 1)
                false)]
            (for [at (iterator.range 1 last)]
              (unsafe
                (ptr-write!
                  (ptr-offset (deref slot).middle (- at 1))
                  (array-ref spans at))))))])
    (ast-node-pool-compat-context-sync-installed!)))

(define (ast-node-pool-context-expr-located-span
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : AstMaybeSourceSpan
  (let
    [cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr pools.expr-pool)]
    [seg-bases : i64
      (unsafe
        (deref cell).segment-bases)]
    (ast-expr-located-span-from-store
      seg-bases
      (unsafe
        (deref cell).span-slot-segment-bases)
      (ast-expr-pool-cursor-count seg-bases)
      (unsafe
        (deref cell).canonical-span-records)
      (unsafe
        (deref cell).respan-records)
      id)))

;; The outermost view that encloses the located span. For a set! in a
;; match arm these are the target, assignment and pattern, in that order.
(define (ast-node-pool-context-expr-form-span
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : AstMaybeSourceSpan
  (match (ast-node-pool-context-expr-located-span pools id)
    [(No) (AstMaybeSourceSpan.No)]
    [(Some located)
      (match (ast-node-pool-context-expr-view-span pools id)
        [(Some view)
          (when (ast-source-span-encloses? view located) (return (Some view)))
          (let
            [owner : i64 (ast-node-pool-context-expr-source-owner pools id)]
            [at : i64
              (- (ast-node-pool-context-expr-span-view-count pools owner) 2)]
            (while (> at 0)
              (let
                [span : AstSourceSpan
                  (ast-node-pool-context-expr-span-view-at pools owner at)]
                (when
                  (ast-source-span-encloses? span located)
                  (return (Some span))))
              (-= at 1))
            (Some located))]
        [(No) (Some located)])]))

;; The located span of the row at ID when that row holds source provenance of
;; its own (a source view was applied to it), as opposed to none or one an
;; expansion frame derived from its child.
(define (ast-node-pool-context-expr-own-span
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : AstMaybeSourceSpan
  (if (= (ast-expr-own-slot (ast-expr-pool-cell-ptr pools.expr-pool) id) 0)
    (No)
    (ast-node-pool-context-expr-located-span pools id)))

(define (ast-node-pool-context-expr-view-span
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : AstMaybeSourceSpan
  (let
    [cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr pools.expr-pool)]
    [seg-bases : i64
      (unsafe
        (deref cell).segment-bases)]
    [pool-len : i64 (ast-expr-pool-cursor-count seg-bases)]
    (if (or (< id 0) (>= id pool-len))
      (No)
      (let
        [span-slots : i64
          (unsafe
            (deref cell).span-slot-segment-bases)]
        [canonical-records : i64
          (unsafe
            (deref cell).canonical-span-records)]
        [slot : i64 (ast-expr-span-slot-get-from-bases span-slots id)]
        (cond
          ;; The common canonical slot: decode its packed coordinates in place.
          [(> slot 0)
            (let
              [index : i64 (- slot 1)]
              (if (>= index (ast-expr-span-table-count canonical-records))
                (No)
                (let
                  [coordinates : i64
                    (unsafe
                      (ptr-read
                        (ptr-offset
                          (int->ptr
                            (ast-expr-packed-span-record-address
                              canonical-records
                              index)
                            : (Ptr i64))
                          1)))]
                  (if (=
                    (bit-and coordinates 255)
                    ast-expr-span-packed-escape-tag)
                    (Some
                      (__tl-project-field
                        (ast-expr-canonical-record-get canonical-records index)
                        span))
                    (Some (ast-source-span-unpack coordinates))))))]
          [(= slot 0)
            (ast-expr-canonical-span-from-store
              seg-bases
              span-slots
              pool-len
              canonical-records
              (ast-expr-span-table-count canonical-records)
              id)]
          [else
            (let
              [respan-records : i64
                (unsafe
                  (deref cell).respan-records)]
              (ast-expr-span-from-slot
                slot
                canonical-records
                (ast-expr-span-table-count canonical-records)
                respan-records
                (ast-expr-span-table-count respan-records)))])))))

;; SPAN's start packed as `(line << 32) | column`.
(define (ast-source-span-start-packed [span : AstSourceSpan]) : i64
  (bit-or
    (shl (cast span.start-line : i64) 32)
    (bit-and (cast span.start-col : i64) 4294967295)))

;; Recover the node that owns an expression's recorded source span: the node
;; itself, or for an expansion frame the child whose provenance it shows.
;; Exceptional ReSpan views keep their own identity; missing or stale sidecar
;; entries cannot authorize a source identity.
(define (ast-node-pool-context-expr-source-owner
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : i64
  (let
    [cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr pools.expr-pool)]
    [pool-len : i64
      (ast-expr-pool-cursor-count
        (unsafe
          (deref cell).segment-bases))]
    [slot : i64
      (if (and (>= id 0) (< id pool-len))
        (ast-expr-span-slot-get-from-bases
          (unsafe
            (deref cell).span-slot-segment-bases)
          id)
        0)]
    [owner : i64
      (cond
        [(and
            (> slot 0)
            (<=
              slot
              (ast-expr-span-table-count
                (unsafe
                  (deref cell).canonical-span-records))))
          (cast
            (ast-expr-canonical-record-get
              (unsafe
                (deref cell).canonical-span-records)
              (- slot 1)).semantic-node
            : i64)]
        [(and
            (< slot 0)
            (<=
              (- 0 slot)
              (ast-expr-span-table-count
                (unsafe
                  (deref cell).respan-records))))
          (cast
            (ast-expr-respan-record-get
              (unsafe
                (deref cell).respan-records)
              (- (- 0 slot) 1)).view-node
            : i64)]
        [else -1])]
    (if (and (>= owner 0) (< owner pool-len))
      owner
      -1)))

(define (ast-node-pool-context-expr-canonical-span-count
  [pools : (& pools AstNodePoolContext)]) : i64
  (ast-expr-span-table-count
    (unsafe
      (deref (ast-expr-pool-cell-ptr pools.expr-pool)).canonical-span-records)))

(define (ast-node-pool-context-expr-respan-count
  [pools : (& pools AstNodePoolContext)]) : i64
  (ast-expr-span-table-count
    (unsafe
      (deref (ast-expr-pool-cell-ptr pools.expr-pool)).respan-records)))

(define (ast-node-pool-context-expr-set!
  [pools : AstNodePoolContext]
  [id : i64]
  [node : (& AstExpr)]) : unit
  (ast-expr-node-pool-state-set-cell-ptr!
    (ast-expr-pool-cell-ptr pools.expr-pool)
    id
    node)
  (ast-node-pool-compat-context-sync-installed!))

(define (ast-node-pool-context-expr-truncate!
  [pools : AstNodePoolContext]
  [mark : i64]) : unit
  (ast-expr-pool-cell-write!
    pools.expr-pool
    (ast-expr-node-pool-state-reset-to
      (ast-expr-pool-cell-read pools.expr-pool)
      mark))
  (ast-node-pool-compat-context-sync-installed!))

(define (ast-node-pool-context-type-push
  [pools : AstNodePoolContext]
  [node : AstType]) : i64
  (ast-type-pool-cell-push! pools.type-pool (& node)))

(define (ast-type-pool-cell-cursor [type-cell-address : u64]) : u64
  (unsafe
    (deref (ast-type-pool-cell-ptr type-cell-address)).revision-cell))

(define (ast-type-pool-cell-push!
  [type-cell-address : u64]
  [node : (& AstType)]) : i64
  (unsafe
    (let
      [state : (MutPtr AstTypeNodePoolState)
        (ast-type-pool-cell-ptr type-cell-address)]
      [cell : u64 (deref state).revision-cell]
      [id : i64 (ast-type-pool-push! cell node)]
      [revision : i64 (ast-type-pool-cursor-live-revision cell)]
      (when
        (!= (deref state).revision revision)
        (set! (deref state).revision revision))
      id)))

;; Leave room for lowering to round a byte extent up to a whole stack slot.
(define ast-inline-layout-max-size : i64
  9223372036854775800)

(define (ast-array-layout-too-large? [stride : i64] [count : i64]) : bool
  (and (> stride 0) (> count (/ ast-inline-layout-max-size stride))))

;; A borrowed Slice or `bytes` is a fat reference: two integer-class words, the
;; data pointer and then the signed length, with no referent record in memory.
;; Every other reference is one pointer word. `referent` is the reference's
;; immediate referent with its Region wrappers already stripped.
(define (ast-type-fat-referent? [referent : (& AstType)]) : bool
  (match referent
    [(or (Slice _) (Bytes)) true]
    [_ false]))

;; `ast-type-fat-referent?` for the referent node `inner` of the type pool at
;; `type-segment-bases`, peeling Region wrappers.
(define (ast-type-segment-bases-fat-referent?
  [type-segment-bases : i64]
  [inner : i64]) : bool
  (match (ast-type-segment-bases-get type-segment-bases inner)
    [(Region _ nested)
      (ast-type-segment-bases-fat-referent? type-segment-bases nested)]
    [(or (Slice _) (Bytes)) true]
    [_ false]))

;; Return the canonical nominal identity for aggregate metadata. Region is a
;; transparent ownership wrapper; every non-aggregate shape stays explicit as
;; None so callers never need an empty-string or integer sentinel.
(define (ast-aggregate-type-key [type-segment-bases : i64] [ty : (& AstType)]) : AstMaybeNominalKey
  (match ty
    [(or (Struct name) (StructArgs name _) (Enum name) (EnumArgs name _))
      (Some (ast-nominal-name-id-key name))]
    [(Region _ inner)
      (ast-aggregate-type-key
        type-segment-bases
        (& (ast-type-segment-bases-get type-segment-bases inner)))]
    [_ None]))

;; Segment-bases pointer of the context's live type storage.
(define (ast-node-pool-context-type-segment-bases
  [pools : (& pools AstNodePoolContext)]) : i64
  (__tl-project-field (ast-type-pool-cell-read pools.type-pool) segment-bases))

(define (ast-node-pool-context-type-cell-address
  [pools : (& pools AstNodePoolContext)]) : i64
  (cast
    (unsafe
      (ptr->int (ptr-cast (ast-type-pool-cell-ptr pools.type-pool) : (Ptr u8))))
    : i64))

(define (ast-node-pool-context-type-live-revision
  [pools : (& pools AstNodePoolContext)]) : i64
  (let
    [state : (MutPtr AstTypeNodePoolState)
      (ast-type-pool-cell-ptr pools.type-pool)]
    (unsafe
      (ast-type-pool-cursor-live-revision (deref state).revision-cell))))

;; A stamp names type storage by its single cursor cell, not by whichever
;; state cell or context produced it: every alias of one storage shares that
;; cursor and therefore one logical length. It never dereferences the captured
;; address. Consumers pass their currently live context, whose own cursor is
;; compared first and only then read. Revisions are process-unique, so a reused
;; cursor address cannot revive a stamp. Evidence for ids below `count` stays
;; valid until that storage is truncated or retired. This is an internal
;; compiler owner boundary, not validation of pointers from a source program.
(defstruct AstTypePoolStamp
  (cursor-cell u64)
  (revision i64)
  (segment-bases i64)
  (count i64))

(defenum AstMaybeTypePoolStamp
  (No)
  (Some AstTypePoolStamp))

(define (ast-node-pool-context-type-stamp
  [pools : (& pools AstNodePoolContext)]) : AstMaybeTypePoolStamp
  (let
    [state : AstTypeNodePoolState (ast-type-pool-cell-read pools.type-pool)]
    (if (and
      (> state.revision 0)
      (not (= state.revision-cell (cast 0 : u64)))
      (=
        state.revision
        (ast-type-pool-cursor-live-revision state.revision-cell)))
      (AstMaybeTypePoolStamp.Some
        (AstTypePoolStamp
          state.revision-cell
          state.revision
          state.segment-bases
          (ast-type-pool-cursor-count state.revision-cell)))
      (AstMaybeTypePoolStamp.No))))

(define (ast-node-pool-context-type-stamp-valid?
  [pools : (& pools AstNodePoolContext)]
  [stamp : (& stamp AstTypePoolStamp)]) : bool
  (match (ast-node-pool-context-type-stamp pools)
    [(AstMaybeTypePoolStamp.Some current)
      (and
        (= stamp.cursor-cell current.cursor-cell)
        (= stamp.revision current.revision)
        (= stamp.segment-bases current.segment-bases)
        (>= stamp.count 0)
        (<= stamp.count current.count))]
    [(AstMaybeTypePoolStamp.No) false]))

;; Identify the selected wrapper cell for compatibility dispatch. Aliases can
;; share the backing cursor without being the selected wrapper.
(define (ast-node-pool-context-type-installed?
  [pools : (& pools AstNodePoolContext)]) : bool
  (if (ast-node-pool-compat-context-active?)
    (let
      [current : AstNodePoolContext (ast-node-pool-compat-context-current)]
      (=
        (ast-node-pool-context-type-cell-address pools)
        (ast-node-pool-context-type-cell-address (& current))))
    (and
      (ast-node-pool-has-active-context?)
      (let
        [current : AstNodePoolContext (ast-node-pool-context-active-live)]
        (=
          (ast-node-pool-context-type-cell-address pools)
          (ast-node-pool-context-type-cell-address (& current)))))))

(define (ast-node-pool-context-type-get
  [pools : (& pools AstNodePoolContext)]
  [id : i64]) : AstType
  (ast-type-segment-bases-get
    (ast-node-pool-context-type-segment-bases pools)
    id))

;; Lowered IR retains AstType ids but no AstExpr ids. Clone the small canonical
;; type pool in id order so a compile driver can retire the checked-expression
;; arena before optimize/backend without rewriting any IR types. Raw pushes
;; deep-persist owned payloads while retaining intentional duplicate ids; copy
;; the source dedup index verbatim because every indexed id stays unchanged.
(define (ast-node-pool-context-clone-types-only [source : AstNodePoolContext]) : AstNodePoolContext
  (let
    [source-state : AstTypeNodePoolState
      (ast-type-pool-cell-read source.type-pool)]
    [count : i64 (ast-type-node-pool-state-len source-state)]
    [previous-arena : i64 (arena.tl_arena_current)]
    [new-arena : i64 (ast-node-pool-arena-make)]
    [_set-new-arena : unit
      (unsafe
        (arena.tl_arena_set new-arena))]
    [dest : AstNodePoolContext
      (ast-node-pool-context-new-with-capacities-in-arena
        1
        (+ (* count 2) 1024)
        new-arena)]
    (let
      [cloned : AstTypeNodePoolState (ast-type-pool-cell-read dest.type-pool)]
      (unsafe
        (let
          [cursor : (MutPtr AstTypePoolCursor)
            (ast-type-pool-cursor-ptr cloned.revision-cell)]
          (for [i (iterator.range 0 count)]
            (ast-type-pool-append!
              cursor
              (& (ast-type-node-pool-state-get source-state i))))))
      (ast-type-pool-dedup-copy!
        source-state.revision-cell
        cloned.revision-cell))
    (unsafe
      (arena.tl_arena_set previous-arena))
    dest))

;; Explicit reader used by compile-job phases. The pools value is intentionally
;; part of the call so interleaved jobs cannot observe whichever context a
;; compatibility caller most recently installed.
;; Legacy/test bridge for public adapters whose historical API has no pools
;; parameter. Explicit compile-job entry points never call this helper.
(define (ast-node-pool-reader-type-segment-bases) : i64
  (if ast-node-pool-reader-explicit?
    (ast-node-pool-context-type-segment-bases ast-node-pool-reader-context)
    ty-node-pool-segment-bases))

(define (ast-node-pool-reader-type-live-revision) : i64
  (if ast-node-pool-reader-explicit?
    (ast-node-pool-context-type-live-revision (& ast-node-pool-reader-context))
    (ast-type-pool-cursor-live-revision ty-node-pool-revision-cell)))

;; Legacy/test bridge for APIs that now require a pools value. Capturing the
;; compatibility globals is intentionally outside every compile-job path.
(define (ast-node-pool-reader-context-current) : AstNodePoolContext
  (if ast-node-pool-reader-explicit?
    ast-node-pool-reader-context
    (ast-node-pool-context-capture-active)))

;; Legacy/test adapter for callers that still run against the installed reader
;; context. Production lower/optimize/regalloc/backend paths use the explicit
;; twin above (or hoist its segment-bases pointer for hot recursive walks).
(define (ast-node-pool-reader-type-get [id : i64]) : AstType
  (if ast-node-pool-reader-explicit?
    (ast-node-pool-context-type-get ast-node-pool-reader-context id)
    (ty-node-get id)))

(define (ast-node-pool-reader-type-push [node : (& AstType)]) : i64
  (if ast-node-pool-reader-explicit?
    (ast-type-pool-cell-push! ast-node-pool-reader-context.type-pool node)
    (ty-node-push node)))

;: Intern the first `len` ids of `items` (type ids or lifetime names) into the
;: list store of `pools`' type pool.
(define (ast-id-list-intern-with-pools
  [pools : (& pools AstNodePoolContext)]
  [items : (& items (__tl_dyn-array i64))]
  [len : i64]) : i64
  (ast-type-pool-list-intern!
    (ast-type-pool-cell-cursor pools.type-pool)
    items
    len))

;: The type pool cursor that `ast-node-pool-reader-type-push` appends to.
(define (ast-node-pool-reader-type-cursor) : u64
  (cond
    [ast-node-pool-reader-explicit?
      (ast-type-pool-cell-cursor ast-node-pool-reader-context.type-pool)]
    [ast-node-pool-compat-context-explicit?
      (ast-type-pool-cell-cursor
        (array-ref ast-node-pool-compat-context-cell 0).type-pool)]
    [else ty-node-pool-revision-cell]))

;: Intern the first `len` ids of `items` into the list store of the type pool
;: that `ast-node-pool-reader-type-push` appends to.
(define (ast-id-list-intern
  [items : (& items (__tl_dyn-array i64))]
  [len : i64]) : i64
  (ast-type-pool-list-intern! (ast-node-pool-reader-type-cursor) items len))

(define (ast-node-pool-reader-type-exhausted?) : bool
  (if ast-node-pool-reader-explicit?
    (ast-node-pool-context-type-exhausted? ast-node-pool-reader-context)
    (ty-node-pool-exhausted?)))

(defstruct AstExprList
  (slots (__tl_dyn-array i64))
  (len i64))

(defstruct AstExprClause
  (first i64)
  (second i64))

(defstruct AstExprClauseList
  (slots (__tl_dyn-array AstExprClause))
  (len i64))

(defstruct AstExprBindingClause
  ;; Macro binding names can carry renderable, generated, hygiene, or
  ;; structural syntax identities. Preserve that mixed domain nominally.
  (name ci.InternSyntaxId)
  (has-type bool)
  (ty i64)
  (init i64)
  ;; Produced-type metadata is populated lazily only for transformers that
  ;; call `expr-type`; ordinary syntax-only binding captures keep the untyped
  ;; sentinel and pay no caller typecheck cost.
  (init-produced AstType)
  ;; The module-level function the initializer calls directly, as its module
  ;; and declaration name ids, or -1 and -1. Captured like `init-produced`,
  ;; only for transformers that ask for it (`expr-binding-clause-init-callee`).
  (init-callee-module i64)
  (init-callee-name i64)
  (span AstSourceSpan))

(defstruct AstExprBindingClauseList
  (slots (__tl_dyn-array AstExprBindingClause))
  (len i64))

(define (clone-ast-expr-list [items : (& AstExprList)]) : AstExprList
  (let
    [slots : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set! (array-ref slots index) (array-ref items.slots index)))
    (AstExprList slots items.len)))

(define (clone-ast-expr-clause [item : (& AstExprClause)]) : AstExprClause
  (AstExprClause item.first item.second))

(define (clone-ast-expr-clause-list [items : (& AstExprClauseList)]) : AstExprClauseList
  (let
    [slots : (__tl_dyn-array AstExprClause)
      (__tl_make-array AstExprClause (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (clone-ast-expr-clause (& (array-ref items.slots index)))))
    (AstExprClauseList slots items.len)))

(define (clone-ast-expr-binding-clause [item : (& AstExprBindingClause)]) : AstExprBindingClause
  (AstExprBindingClause
    (ci.InternSyntaxId item.name.value)
    item.has-type
    item.ty
    item.init
    (deref (& item.init-produced))
    item.init-callee-module
    item.init-callee-name
    (AstSourceSpan
      item.span.start-line
      item.span.start-col
      item.span.end-line
      item.span.end-col)))

(define (clone-ast-expr-binding-clause-list
  [items : (& AstExprBindingClauseList)]) : AstExprBindingClauseList
  (let
    [slots : (__tl_dyn-array AstExprBindingClause)
      (__tl_make-array AstExprBindingClause (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (clone-ast-expr-binding-clause (& (array-ref items.slots index)))))
    (AstExprBindingClauseList slots items.len)))

(define (clone-ast-let-binding [item : (& AstLetBinding)]) : AstLetBinding
  (match item
    [(AstLetBinding.Binding name ty init) (AstLetBinding.Binding name ty init)]))

(define (clone-ast-let-binding-list [items : (& AstLetBindingList)]) : AstLetBindingList
  (let
    [slots : (__tl_dyn-array AstLetBinding)
      (__tl_make-array AstLetBinding (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (clone-ast-let-binding (& (array-ref items.slots index)))))
    (AstLetBindingList slots items.len)))

(define (clone-ast-match-arm [item : (& AstMatchArm)]) : AstMatchArm
  (match item
    [(AstMatchArm.Arm pattern body)
      (AstMatchArm.Arm (clone-ast-pattern pattern) body)]))

(define (clone-ast-match-arm-list [items : (& AstMatchArmList)]) : AstMatchArmList
  (let
    [slots : (__tl_dyn-array AstMatchArm)
      (__tl_make-array AstMatchArm (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (clone-ast-match-arm (& (array-ref items.slots index)))))
    (AstMatchArmList slots items.len)))

(defenum AstMaybeModuleName
  (No)
  (Some i64))

(defenum AstMaybeImportAlias
  (No)
  (Some i64))

(defenum AstImportKind
  (Module)
  ;; File-backed unqualified imports are classified by the loader after it
  ;; establishes the longest loadable dotted module prefix.
  (ModuleAll)
  (ModuleItem i64)
  (Macro i64 AstMaybeModuleName)
  (MacroDecls i64 AstMaybeModuleName))

(defenum AstImportSpec
  (Spec
    AstImportKind
    String
    AstMaybeModuleName
    AstMaybeImportAlias
    (Box AstSourceSpan)))

;; The alias binds a module for ordinary qualified lookup. Selected and
;; wildcard imports bind individual names instead.
(define (ast-import-module-alias-target
  [kind : AstImportKind]
  [expected : AstMaybeModuleName]
  [alias : i64]) : i64
  (match kind
    [(or (Module) (Macro _ _) (MacroDecls _ _))
      (match expected
        [(Some target) target]
        [(No) alias])]
    [_ -1]))

(defenum AstDispatchIsa
  (Scalar)
  (Avx2)
  (Avx512))

(defenum AstDispatchVariant
  (Variant AstDispatchIsa i64))

(defstruct AstDispatchVariantList
  (slots (__tl_dyn-array AstDispatchVariant))
  (len i64))

(defenum AstGeneratedDeclMeta
  (No)
  (Some String String AstExprList String))

(defenum AstDeclMetaValue
  (Runtime i64)
  (Comptime AstGeneratedDeclMeta i64))

;; Keep the per-declaration metadata field pointer-sized. An inline tagged
;; AstDeclMeta adds both a tag and a payload word to every AstDecl slot, while
;; only compile-time or marked declarations need their own tagged storage.
(defstruct AstDeclMeta
  (value (Box AstDeclMetaValue)))

(define ast-decl-meta-runtime : AstDeclMeta
  (AstDeclMeta (box (Runtime 0))))

(define (ast-decl-meta-runtime-shared-view) : AstDeclMeta
  (ast-global-shared-view ast-decl-meta-runtime))

;; Parsing and surface hydration share the same allocation rule: the ordinary
;; unmarked runtime declaration uses the singleton metadata box.
(define (ast-decl-meta-runtime-with-aggregate-markers [markers : i64]) : AstDeclMeta
  (if (= markers 0)
    (ast-decl-meta-runtime-shared-view)
    (AstDeclMeta (box (Runtime markers)))))

(defenum AstTestIgnoreReason
  (No)
  (Some String))

(defenum AstTestMetadataValue
  (None)
  (Metadata AstTestIgnoreReason bool i64 String))

;; Keep test metadata pointer-sized in `AstDecl`: ordinary declarations share
;; the allocation-free `None` value, while annotated tests own one boxed row.
;; Future execution metadata can extend `AstTestMetadataValue` without growing
;; every declaration slot again.
(defstruct AstTestMetadata
  (value (Box AstTestMetadataValue)))

(define ast-test-metadata-none : AstTestMetadata
  (AstTestMetadata (box AstTestMetadataValue.None)))

(define (ast-test-metadata-none-shared-view) : AstTestMetadata
  (ast-global-shared-view ast-test-metadata-none))

(define (ast-test-metadata-new
  [ignore-reason : AstTestIgnoreReason]
  [slow : bool]
  [timeout-ms : i64]
  [should-fail : String]) : AstTestMetadata
  (match ignore-reason
    [(No)
      (if (or slow (> timeout-ms 0) (> (string.string-length should-fail) 0))
        (AstTestMetadata
          (box (AstTestMetadataValue.Metadata No slow timeout-ms should-fail)))
        (ast-test-metadata-none-shared-view))]
    [(Some reason)
      (AstTestMetadata
        (box
          (AstTestMetadataValue.Metadata
            (Some reason)
            slow
            timeout-ms
            should-fail)))]))

(define (ast-test-metadata-ignore-reason
  [metadata : (& metadata AstTestMetadata)]) : AstTestIgnoreReason
  (match (& (__tl-box-place metadata.value))
    [(None) No]
    ;; A shallow view: the reason's text stays owned by the metadata row.
    [(Metadata reason _ _ _)
      (owned_view.compiler-owned-reference-shared-view reason)]))

(define (ast-test-metadata-slow? [metadata : (& metadata AstTestMetadata)]) : bool
  (match (__tl-box-place metadata.value)
    [(None) false]
    [(Metadata _ slow _ _) slow]))

;; The empty string is the unannotated state. Explicit rationales are nonempty.
(define (ast-test-metadata-should-fail
  [metadata : (& metadata AstTestMetadata)]) : String
  (match (& (__tl-box-place metadata.value))
    [(None) ""]
    [(Metadata _ _ _ reason) (string.copy reason)]))

(define (ast-test-metadata-timeout-ms [metadata : (& AstTestMetadata)]) : i64
  (match (__tl-box-place metadata.value)
    [(None) 0]
    [(Metadata _ _ milliseconds _) milliseconds]))

;; `AstExternMetadata` is larger than the other `AstDecl.Extern` fields
;; combined. Keeping it inline made Extern the layout ceiling for every
;; declaration slot, including the whole-program vectors rebuilt around macro
;; splices. Extern declarations are rare, so box their metadata and keep the
;; common declaration vectors compact.
(defenum AstDecl
  (Module i64)
  (ModuleBody i64 (Box AstDeclList))
  (Def AstDeclMeta i64 AstMaybeType i64)
  (DefFn AstDeclMeta i64 AstParamList AstType i64 AstFnMetadata)
  (DefMacro AstDeclMeta i64 AstMacroParamList AstType i64)
  (Extern AstDeclMeta i64 AstExternKind (Box AstExternMetadata) AstType)
  (DefEnum AstDeclMeta i64 AstEnumCleanup AstVariantDefList)
  (DefEnumLifetimes
    AstDeclMeta
    i64
    AstLifetimeList
    AstEnumCleanup
    AstVariantDefList)
  (DefStruct AstDeclMeta i64 AstStructRepr AstStructCleanup AstFieldDefList)
  (DefStructLifetimes
    AstDeclMeta
    i64
    AstLifetimeList
    AstStructRepr
    AstStructCleanup
    AstFieldDefList)
  (Import AstDeclMeta AstImportSpec)
  (IncludeStr i64 String)
  (IncludeStrComptime i64 String)
  (IncludeStrLzss i64 String)
  (IncludeBin i64 String)
  (DefDispatch AstDeclMeta i64 AstDispatchVariantList)
  (Test i64 i64 AstTestMetadata AstSourceSpan)
  (Unsafe (Box AstDecl)))

(defstruct AstDeclList
  (slots (__tl_dyn-array AstDecl))
  (offset i64)
  (len i64)
  (prependable bool))

(define (ast-decl-list-box-shared-view [value : (Box AstDeclList)]) : AstDeclList
  (let
    [address : i64
      (unsafe
        (ptr-read (ptr-cast (ptr-addr-of value) : (Ptr i64))))]
    (unsafe
      (ptr-read (int->ptr (cast address : u64) : (Ptr AstDeclList))))))

(defenum AstDeclListStep
  (Nil)
  (Cons AstDecl AstDeclList))

(defstruct AstDeclPathList
  (slots (__tl_dyn-array String))
  ;; One allocation with two `slots`-capacity lanes: effective owner IDs,
  ;; followed by physical provenance IDs. This preserves the historical list
  ;; value width while keeping provenance attached to every path. Refs #5482.
  (owner-ids (__tl_dyn-array i64))
  (offset i64)
  (len i64)
  (prependable bool))

(define (clone-ast-decl-path-list [value : (& value AstDeclPathList)]) : AstDeclPathList
  (let
    [count : i64 value.len]
    [src-offset : i64 value.offset]
    [src-cap : i64 (array-length value.slots)]
    [dst-slots : (__tl_dyn-array String) (__tl_make-array String count)]
    [dst-owner-ids : (__tl_dyn-array i64) (__tl_make-array i64 (* count 2))]
    (for [index (iterator.range 0 count)]
      (let
        [src-index : i64 (+ src-offset index)]
        (set!
          (array-ref dst-slots index)
          (string.copy (& (array-ref value.slots src-index))))
        (set!
          (array-ref dst-owner-ids index)
          (array-ref value.owner-ids src-index))
        (set!
          (array-ref dst-owner-ids (+ count index))
          (array-ref value.owner-ids (+ src-cap src-index)))))
    (AstDeclPathList dst-slots dst-owner-ids 0 count true)))

(defenum AstDeclPathListStep
  (Nil)
  (Cons String AstDeclPathList))

(defstruct AstDeclModuleList
  (slots (__tl_dyn-array i64))
  (offset i64)
  (len i64)
  (prependable bool))

(defenum AstProgram
  (Program (Box AstDeclList)))

(define (clone-ast-param [item : (& AstParam)]) : AstParam
  (match item
    [(AstParam.Param name ty mut?) (AstParam.Param name ty mut?)]))

(define (clone-ast-param-list [items : (& AstParamList)]) : AstParamList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstParam) (__tl_make-array AstParam count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-param (& (array-ref items.slots index)))))
    (AstParamList slots count)))

(define (clone-ast-macro-type-kind-list [items : (& AstMacroTypeKindList)]) : AstMacroTypeKindList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (array-ref items.slots index)))
    (AstMacroTypeKindList slots count)))

(define (clone-ast-macro-param [item : (& AstMacroParam)]) : AstMacroParam
  (match item
    [(AstMacroParam.Param name ty rest? type-kinds)
      (AstMacroParam.Param
        name
        ty
        rest?
        (clone-ast-macro-type-kind-list type-kinds))]))

(define (clone-ast-macro-param-list [items : (& AstMacroParamList)]) : AstMacroParamList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstMacroParam)
      (__tl_make-array AstMacroParam count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-macro-param (& (array-ref items.slots index)))))
    (AstMacroParamList slots count)))

(define (clone-ast-field-def [item : (& AstFieldDef)]) : AstFieldDef
  (match item
    [(AstFieldDef.Def name ty cleanup opaque?)
      (AstFieldDef.Def name ty cleanup opaque?)]))

(define (clone-ast-field-def-list [items : (& AstFieldDefList)]) : AstFieldDefList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstFieldDef) (__tl_make-array AstFieldDef count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-field-def (& (array-ref items.slots index)))))
    (AstFieldDefList slots count)))

(define (clone-ast-source-span [span : (& AstSourceSpan)]) : AstSourceSpan
  (AstSourceSpan span.start-line span.start-col span.end-line span.end-col))

(define (clone-ast-variant-payload-cleanup
  [item : (& AstVariantPayloadCleanup)]) : AstVariantPayloadCleanup
  (match item
    [(AstVariantPayloadCleanup.No) AstVariantPayloadCleanup.No]
    [(AstVariantPayloadCleanup.Fn name)
      (AstVariantPayloadCleanup.Fn (ci.InternSyntaxId name.value))]
    [(AstVariantPayloadCleanup.Owned) AstVariantPayloadCleanup.Owned]))

(define (clone-ast-variant-payload-cleanup-list
  [items : (& AstVariantPayloadCleanupList)]) : AstVariantPayloadCleanupList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstVariantPayloadCleanup)
      (__tl_make-array AstVariantPayloadCleanup count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-variant-payload-cleanup (& (array-ref items.slots index)))))
    (AstVariantPayloadCleanupList slots count)))

(define (clone-ast-variant-def [item : (& AstVariantDef)]) : AstVariantDef
  (match item
    [(AstVariantDef.Def name types cleanups)
      (AstVariantDef.Def
        name
        (ast-type-list-slice types 0)
        (clone-ast-variant-payload-cleanup-list cleanups))]))

(define (clone-ast-variant-def-list [items : (& AstVariantDefList)]) : AstVariantDefList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstVariantDef)
      (__tl_make-array AstVariantDef count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-variant-def (& (array-ref items.slots index)))))
    (AstVariantDefList slots count)))

(define (clone-ast-extern-abi [abi : (& AstExternAbi)]) : AstExternAbi
  (match abi
    [(AstExternAbi.C) AstExternAbi.C]
    [(AstExternAbi.CVarargsOpen) AstExternAbi.CVarargsOpen]
    [(AstExternAbi.CVarargsTyped elem) (AstExternAbi.CVarargsTyped elem)]
    [(AstExternAbi.TypeLisp) AstExternAbi.TypeLisp]))

(define (clone-ast-extern-link-input [item : (& AstExternLinkInput)]) : AstExternLinkInput
  (match item
    [(AstExternLinkInput.Lib text) (AstExternLinkInput.Lib (string.copy text))]
    [(AstExternLinkInput.Search text)
      (AstExternLinkInput.Search (string.copy text))]
    [(AstExternLinkInput.Arg text) (AstExternLinkInput.Arg (string.copy text))]))

(define (clone-ast-extern-link-input-list [items : (& AstExternLinkInputList)]) : AstExternLinkInputList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstExternLinkInput)
      (__tl_make-array AstExternLinkInput count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-extern-link-input (& (array-ref items.slots index)))))
    (AstExternLinkInputList slots count)))

(define (clone-ast-extern-metadata [meta : (& AstExternMetadata)]) : AstExternMetadata
  (match meta
    [(AstExternMetadata.Metadata abi symbol links flags spmd)
      (AstExternMetadata.Metadata
        (clone-ast-extern-abi abi)
        symbol
        (clone-ast-extern-link-input-list links)
        flags
        (ast-imported-spmd-metadata-clone spmd))]))

(define (clone-ast-dispatch-variant [item : (& AstDispatchVariant)]) : AstDispatchVariant
  (match item
    [(AstDispatchVariant.Variant isa name)
      (AstDispatchVariant.Variant
        (match isa
          [(AstDispatchIsa.Scalar) AstDispatchIsa.Scalar]
          [(AstDispatchIsa.Avx2) AstDispatchIsa.Avx2]
          [(AstDispatchIsa.Avx512) AstDispatchIsa.Avx512])
        name)]))

(define (clone-ast-dispatch-variant-list [items : (& AstDispatchVariantList)]) : AstDispatchVariantList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array AstDispatchVariant)
      (__tl_make-array AstDispatchVariant count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-ast-dispatch-variant (& (array-ref items.slots index)))))
    (AstDispatchVariantList slots count)))

(define (clone-ast-generated-decl-meta [meta : (& AstGeneratedDeclMeta)]) : AstGeneratedDeclMeta
  (match meta
    [(AstGeneratedDeclMeta.No) AstGeneratedDeclMeta.No]
    [(AstGeneratedDeclMeta.Some generator item args key)
      (AstGeneratedDeclMeta.Some
        (string.copy generator)
        (string.copy item)
        (clone-ast-expr-list args)
        (string.copy key))]))

(define (clone-ast-decl-meta [meta : (& AstDeclMeta)]) : AstDeclMeta
  (match (& (__tl-box-place meta.value))
    [(AstDeclMetaValue.Runtime markers)
      (ast-decl-meta-runtime-with-aggregate-markers markers)]
    [(AstDeclMetaValue.Comptime generated markers)
      (AstDeclMeta
        (box
          (AstDeclMetaValue.Comptime
            (clone-ast-generated-decl-meta generated)
            markers)))]))

(define (clone-ast-test-metadata [metadata : (& AstTestMetadata)]) : AstTestMetadata
  (match (& (__tl-box-place metadata.value))
    [(AstTestMetadataValue.None) (ast-test-metadata-none-shared-view)]
    [(AstTestMetadataValue.Metadata ignore-reason slow timeout-ms should-fail)
      (AstTestMetadata
        (box
          (AstTestMetadataValue.Metadata
            (match ignore-reason
              [(AstTestIgnoreReason.No) AstTestIgnoreReason.No]
              [(AstTestIgnoreReason.Some reason)
                (AstTestIgnoreReason.Some (string.copy reason))])
            slow
            timeout-ms
            (string.copy should-fail))))]))

(define (clone-ast-import-spec [spec : (& AstImportSpec)]) : AstImportSpec
  (match spec
    [(AstImportSpec.Spec kind path module-name alias span)
      (AstImportSpec.Spec
        kind
        (string.copy path)
        module-name
        alias
        (box (clone-ast-source-span span)))]))

(define (clone-ast-decl [decl : (& AstDecl)]) : AstDecl
  (match decl
    [(AstDecl.Module name) (AstDecl.Module name)]
    [(AstDecl.ModuleBody name body)
      (AstDecl.ModuleBody name (box (clone-ast-decl-list body)))]
    [(AstDecl.Def decl-meta name maybe-ty value)
      (AstDecl.Def (clone-ast-decl-meta decl-meta) name maybe-ty value)]
    [(AstDecl.DefFn decl-meta name params ret body metadata)
      (AstDecl.DefFn
        (clone-ast-decl-meta decl-meta)
        name
        (clone-ast-param-list params)
        ret
        body
        (ast-fn-metadata-clone metadata))]
    [(AstDecl.DefMacro decl-meta name params ret body)
      (AstDecl.DefMacro
        (clone-ast-decl-meta decl-meta)
        name
        (clone-ast-macro-param-list params)
        ret
        body)]
    [(AstDecl.Extern decl-meta name kind metadata ty)
      (AstDecl.Extern
        (clone-ast-decl-meta decl-meta)
        name
        kind
        (box (clone-ast-extern-metadata metadata))
        ty)]
    [(AstDecl.DefEnum decl-meta name cleanup variants)
      (AstDecl.DefEnum
        (clone-ast-decl-meta decl-meta)
        name
        cleanup
        (clone-ast-variant-def-list variants))]
    [(AstDecl.DefEnumLifetimes decl-meta name lifetimes cleanup variants)
      (AstDecl.DefEnumLifetimes
        (clone-ast-decl-meta decl-meta)
        name
        (ast-lifetime-list-copy lifetimes)
        cleanup
        (clone-ast-variant-def-list variants))]
    [(AstDecl.DefStruct decl-meta name repr cleanup fields)
      (AstDecl.DefStruct
        (clone-ast-decl-meta decl-meta)
        name
        (ast-struct-repr-copy repr)
        cleanup
        (clone-ast-field-def-list fields))]
    [(AstDecl.DefStructLifetimes decl-meta name lifetimes repr cleanup fields)
      (AstDecl.DefStructLifetimes
        (clone-ast-decl-meta decl-meta)
        name
        (ast-lifetime-list-copy lifetimes)
        (ast-struct-repr-copy repr)
        cleanup
        (clone-ast-field-def-list fields))]
    [(AstDecl.Import decl-meta spec)
      (AstDecl.Import
        (clone-ast-decl-meta decl-meta)
        (clone-ast-import-spec spec))]
    [(AstDecl.IncludeStr name path)
      (AstDecl.IncludeStr name (string.copy path))]
    [(AstDecl.IncludeStrComptime name path)
      (AstDecl.IncludeStrComptime name (string.copy path))]
    [(AstDecl.IncludeStrLzss name path)
      (AstDecl.IncludeStrLzss name (string.copy path))]
    [(AstDecl.IncludeBin name path)
      (AstDecl.IncludeBin name (string.copy path))]
    [(AstDecl.DefDispatch decl-meta name variants)
      (AstDecl.DefDispatch
        (clone-ast-decl-meta decl-meta)
        name
        (clone-ast-dispatch-variant-list variants))]
    [(AstDecl.Test name body metadata span)
      (AstDecl.Test name body (clone-ast-test-metadata metadata) span)]
    [(AstDecl.Unsafe inner) (AstDecl.Unsafe (box (clone-ast-decl inner)))]))

(define (clone-ast-decl-list [value : (& value AstDeclList)]) : AstDeclList
  (let
    [count : i64 value.len]
    [src-offset : i64 value.offset]
    [dst-slots : (__tl_dyn-array AstDecl) (__tl_make-array AstDecl count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst-slots index)
        (clone-ast-decl (& (array-ref value.slots (+ src-offset index))))))
    (AstDeclList dst-slots 0 count true)))

(define (clone-ast-decl-module-list [value : (& value AstDeclModuleList)]) : AstDeclModuleList
  (let
    [count : i64 value.len]
    [src-offset : i64 value.offset]
    [dst-slots : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref dst-slots index)
        (array-ref value.slots (+ src-offset index))))
    (AstDeclModuleList dst-slots 0 count true)))

(define (clone-ast-program [program : (& AstProgram)]) : AstProgram
  (match program
    [(AstProgram.Program decls)
      (AstProgram.Program (box (clone-ast-decl-list decls)))]))

(define (ast-type-id-fallback) : i64
  0)

;; Shared zero-length backing store for the empty i64-slot lists below.
;;
;; `(__tl_make-array i64 0)` is not free: it still runs `tl_alloc` and the
;; `tl_array_zero` call the make-array lowering emits for a non-literal length,
;; and the self-compile builds millions of empty lists (`ast-variant-def-fallback`
;; alone builds one type list and one cleanup list per call). A zero-length array
;; can never be indexed and never be written -- `push` only stores after `grow`
;; has replaced `slots` with private storage, because `len < array-length slots`
;; is false at capacity 0 -- so one program-lifetime array is safe to hand to
;; every empty list. Only the `slots` fat pointer is shared; the list struct
;; itself is a per-value copy, so a later `grow` rebinds that copy's field and
;; leaves this array untouched.
;;
;; This global is initialized at startup in the program arena, so it outlives
;; every per-phase arena that can hold a list pointing at it.
(define ast-empty-i64-slots : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (ast-id-slots-with-capacity [capacity : i64]) : (__tl_dyn-array i64)
  (if (<= capacity 0)
    (ast-global-shared-view ast-empty-i64-slots)
    (__tl_make-array i64 capacity)))

(define (ast-type-list-with-capacity [capacity : i64]) : AstTypeList
  (AstTypeList (ast-id-slots-with-capacity capacity) 0))

(define (ast-type-list-new) : AstTypeList
  (ast-type-list-with-capacity 0))

;: A fresh builder copy of list `list` of the type pool whose segment bases are
;: `bases`.
(define (ast-type-list-from-store [bases : i64] [list : i64]) : AstTypeList
  (let
    [len : i64 (ast-type-list-store-len bases list)]
    [out : AstTypeList (ast-type-list-with-capacity len)]
    (for [i (iterator.range 0 len)]
      (ast-type-list-push (&mut out) (ast-type-list-store-get bases list i)))
    out))

;: `ast-type-list-from-store` on the installed type pool.
(define (ty-node-type-list [list : i64]) : AstTypeList
  (ast-type-list-from-store ty-node-pool-segment-bases list))

(define (ast-type-list-len [v : (& v AstTypeList)]) : i64
  v.len)

(define (ast-type-list-empty? [v : (& v AstTypeList)]) : bool
  (= (ast-type-list-len v) 0))

(define (ast-type-list-get
  [v : (& v AstTypeList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index (ast-type-list-len v)))
    (array-ref v.slots index)
    fallback))

(define (ast-type-list-copy-range
  [dst : (&mut dst (__tl_dyn-array i64))]
  [src : (& src (__tl_dyn-array i64))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (ast-type-list-copy-range dst src (+ index 1) count)))

(define (ast-type-list-grow [v : (&mut v AstTypeList)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (array-length v.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array i64) (__tl_make-array i64 new-cap)]
    (ast-type-list-copy-range (&mut bigger) (& v.slots) 0 n)
    (set! v.slots bigger)))

(define (ast-type-list-push [v : (&mut v AstTypeList)] [value : i64]) : unit
  (if (< v.len (array-length v.slots))
    unit
    (ast-type-list-grow v))
  (let
    [index : i64 v.len]
    (set! (array-ref v.slots index) value)
    (set! v.len (+ index 1))))

(define (ast-type-list-append-from
  [out : (&mut out AstTypeList)]
  [items : (& items AstTypeList)]
  [index : i64]) : unit
  (unless
    (>= index (ast-type-list-len items))
    (ast-type-list-push
      out
      (ast-type-list-get items index (ast-type-id-fallback)))
    (ast-type-list-append-from out items (+ index 1))))

(define (ast-type-list-slice-into
  [out : (&mut out AstTypeList)]
  [items : (& items AstTypeList)]
  [start : i64]
  [index : i64]) : unit
  (unless
    (>= index (ast-type-list-len items))
    (if (>= index start)
      (ast-type-list-push
        out
        (ast-type-list-get items index (ast-type-id-fallback)))
      unit)
    (ast-type-list-slice-into out items start (+ index 1))))

(define (ast-type-list-slice [items : (& items AstTypeList)] [start : i64]) : AstTypeList
  (let
    [len : i64 (ast-type-list-len items)]
    [out : AstTypeList
      (ast-type-list-with-capacity
        (if (< start len)
          (- len start)
          0))]
    (ast-type-list-slice-into (&mut out) items start 0)
    out))

(define (ast-type-list-cons-id [head : i64] [rest : (& AstTypeList)]) : AstTypeList
  (let
    [out : AstTypeList
      (ast-type-list-with-capacity (+ 1 (ast-type-list-len rest)))]
    (ast-type-list-push (&mut out) head)
    (ast-type-list-append-from (&mut out) rest 0)
    out))

(define (ast-type-cons [head : (& AstType)] [rest : (& AstTypeList)]) : AstTypeList
  (ast-type-list-cons-id (ast-node-pool-reader-type-push head) rest))

(define (ast-ty-func [args : AstTypeList] [ret : (& AstType)]) : AstType
  (Func
    (ast-id-list-intern (& args.slots) args.len)
    (ast-node-pool-reader-type-push ret)))

;; Legacy/test adapter. Compile-job callers use the explicit-pools twin below.
(define (ast-ty-tuple [elems : AstTypeList]) : AstType
  (Tuple (ast-id-list-intern (& elems.slots) elems.len)))

(define (ast-ty-enum-args [name : i64] [lifetimes : AstLifetimeList]) : AstType
  (EnumArgs name (ast-id-list-intern (& lifetimes.slots) lifetimes.len)))

(define (ast-ty-struct-args [name : i64] [lifetimes : AstLifetimeList]) : AstType
  (StructArgs name (ast-id-list-intern (& lifetimes.slots) lifetimes.len)))

(define (ast-ty-var-args [name : i64] [lifetimes : AstLifetimeList]) : AstType
  (VarArgs name (ast-id-list-intern (& lifetimes.slots) lifetimes.len)))

(define (ast-ty-array [elem : (& AstType)] [count : i64]) : AstType
  (Array (ast-node-pool-reader-type-push elem) count))

(define (ast-ty-dyn-array [elem : (& AstType)]) : AstType
  (DynArray (ast-node-pool-reader-type-push elem)))

(define (ast-ty-slice [elem : (& AstType)]) : AstType
  (Slice (ast-node-pool-reader-type-push elem)))

(define (ast-ty-box [elem : (& AstType)]) : AstType
  (Box (ast-node-pool-reader-type-push elem)))

(define (ast-ty-region [region : i64] [inner : (& AstType)]) : AstType
  (Region region (ast-node-pool-reader-type-push inner)))

(define (ast-ty-ref [region : i64] [inner : (& AstType)]) : AstType
  (Ref region (ast-node-pool-reader-type-push inner)))

;; How many `(:invalidate r T)` nodes this process has built or decoded (#6670).
;; Every such node starts at one of the constructors below; the rest are copies.
;; While it is zero no type carries the effect, so checkers skip its work.
(define ast-invalidate-type-count : i64
  0)

(define (ast-ty-invalidate-id [lifetime : i64] [inner : i64]) : AstType
  (+= ast-invalidate-type-count 1)
  (Invalidate lifetime inner))

(define (ast-ty-invalidate [lifetime : i64] [inner : (& AstType)]) : AstType
  (ast-ty-invalidate-id lifetime (ast-node-pool-reader-type-push inner)))

(define (ast-ty-mut-ref [region : i64] [inner : (& AstType)]) : AstType
  (MutRef region (ast-node-pool-reader-type-push inner)))

(define (ast-ty-ptr [elem : (& AstType)]) : AstType
  (Ptr (ast-node-pool-reader-type-push elem)))

(define (ast-ty-mut-ptr [elem : (& AstType)]) : AstType
  (MutPtr (ast-node-pool-reader-type-push elem)))

(define (ast-type-cons-with-pools
  [pools : AstNodePoolContext]
  [head : (& AstType)]
  [rest : (& AstTypeList)]) : AstTypeList
  (ast-type-list-cons-id (ast-type-pool-cell-push! pools.type-pool head) rest))

(define (ast-ty-func-with-pools
  [pools : AstNodePoolContext]
  [args : AstTypeList]
  [ret : (& AstType)]) : AstType
  (Func
    (ast-id-list-intern-with-pools (& pools) (& args.slots) args.len)
    (ast-type-pool-cell-push! pools.type-pool ret)))

(define (ast-ty-tuple-with-pools
  [pools : AstNodePoolContext]
  [elems : AstTypeList]) : AstType
  (Tuple (ast-id-list-intern-with-pools (& pools) (& elems.slots) elems.len)))

;: A fresh builder copy of type list `list` of `pools`' type pool.
(define (ast-node-pool-context-type-list
  [pools : AstNodePoolContext]
  [list : i64]) : AstTypeList
  (ast-type-list-from-store
    (ast-node-pool-context-type-segment-bases (& pools))
    list))

(define (ast-ty-array-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]
  [count : i64]) : AstType
  (Array (ast-type-pool-cell-push! pools.type-pool elem) count))

(define (ast-ty-dyn-array-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]) : AstType
  (DynArray (ast-type-pool-cell-push! pools.type-pool elem)))

(define (ast-ty-slice-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]) : AstType
  (Slice (ast-type-pool-cell-push! pools.type-pool elem)))

(define (ast-ty-box-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]) : AstType
  (Box (ast-type-pool-cell-push! pools.type-pool elem)))

(define (ast-ty-region-with-pools
  [pools : AstNodePoolContext]
  [region : i64]
  [inner : (& AstType)]) : AstType
  (Region region (ast-type-pool-cell-push! pools.type-pool inner)))

(define (ast-ty-ref-with-pools
  [pools : AstNodePoolContext]
  [region : i64]
  [inner : (& AstType)]) : AstType
  (Ref region (ast-type-pool-cell-push! pools.type-pool inner)))

(define (ast-ty-invalidate-with-pools
  [pools : AstNodePoolContext]
  [lifetime : i64]
  [inner : (& AstType)]) : AstType
  (ast-ty-invalidate-id
    lifetime
    (ast-type-pool-cell-push! pools.type-pool inner)))

(define (ast-ty-mut-ref-with-pools
  [pools : AstNodePoolContext]
  [region : i64]
  [inner : (& AstType)]) : AstType
  (MutRef region (ast-type-pool-cell-push! pools.type-pool inner)))

(define (ast-ty-ptr-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]) : AstType
  (Ptr (ast-type-pool-cell-push! pools.type-pool elem)))

(define (ast-ty-mut-ptr-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]) : AstType
  (MutPtr (ast-type-pool-cell-push! pools.type-pool elem)))

(define (ast-lifetime-fallback) : i64
  cbi.compiler-builtin-id-fix-empty)

(define (ast-lifetime-list-with-capacity [capacity : i64]) : AstLifetimeList
  (AstLifetimeList (ast-id-slots-with-capacity capacity) 0))

(define (ast-lifetime-list-new) : AstLifetimeList
  (ast-lifetime-list-with-capacity 0))

;: A fresh copy of list `list` of the type pool whose segment bases are `bases`.
(define (ast-lifetime-list-from-store [bases : i64] [list : i64]) : AstLifetimeList
  (let
    [len : i64 (ast-type-list-store-len bases list)]
    [out : AstLifetimeList (ast-lifetime-list-with-capacity len)]
    (for [i (iterator.range 0 len)]
      (ast-lifetime-list-push (&mut out) (ast-type-list-store-get bases list i)))
    out))

;: `ast-lifetime-list-from-store` on the installed type pool.
(define (ty-node-lifetimes [list : i64]) : AstLifetimeList
  (ast-lifetime-list-from-store ty-node-pool-segment-bases list))

(define (ast-lifetime-list-len [v : (& v AstLifetimeList)]) : i64
  v.len)

(define (ast-lifetime-list-empty? [v : (& v AstLifetimeList)]) : bool
  (= (ast-lifetime-list-len v) 0))

(define (ast-lifetime-list-get
  [v : (& v AstLifetimeList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index (ast-lifetime-list-len v)))
    (array-ref v.slots index)
    fallback))

(define (ast-lifetime-list-copy-range
  [dst : (&mut dst (__tl_dyn-array i64))]
  [src : (& src (__tl_dyn-array i64))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (ast-lifetime-list-copy-range dst src (+ index 1) count)))

(define (ast-lifetime-list-grow [v : (&mut v AstLifetimeList)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (array-length v.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array i64) (__tl_make-array i64 new-cap)]
    (ast-lifetime-list-copy-range (&mut bigger) (& v.slots) 0 n)
    (set! v.slots bigger)))

(define (ast-lifetime-list-push [v : (&mut v AstLifetimeList)] [value : i64]) : unit
  (if (< v.len (array-length v.slots))
    unit
    (ast-lifetime-list-grow v))
  (let
    [index : i64 v.len]
    (set! (array-ref v.slots index) value)
    (set! v.len (+ index 1))))

(define (ast-lifetime-list-append-from
  [out : (&mut out AstLifetimeList)]
  [items : (& items AstLifetimeList)]
  [index : i64]) : unit
  (unless
    (>= index (ast-lifetime-list-len items))
    (ast-lifetime-list-push
      out
      (ast-lifetime-list-get items index (ast-lifetime-fallback)))
    (ast-lifetime-list-append-from out items (+ index 1))))

(define (ast-lifetime-cons [head : i64] [rest : (& AstLifetimeList)]) : AstLifetimeList
  (let
    [out : AstLifetimeList
      (ast-lifetime-list-with-capacity (+ 1 (ast-lifetime-list-len rest)))]
    (ast-lifetime-list-push (&mut out) head)
    (ast-lifetime-list-append-from (&mut out) rest 0)
    out))

;; How many comptime parameters this process has built (#8578). Every one
;; starts at `ast-comptime-param-id`; the rest are copies. While it is zero no
;; call can pass a comptime argument, so the checker skips that work.
(define ast-comptime-param-count : i64
  0)

(define (ast-param-id [name : i64] [ty : AstType] [is-comptime : bool]) : AstParam
  (Param name ty is-comptime))

(define (ast-comptime-param-id [name : i64] [ty : AstType]) : AstParam
  (+= ast-comptime-param-count 1)
  (Param name ty true))

(define (ast-param-fallback) : AstParam
  (Param 0 (Unit) false))

(dense_list.compiler-dense-list-operations
  AstParam
  AstParamList
  ast-param-list
  caller-provided-fallback
  shared-zero-capacity
  ast-param-list-empty-storage
  len
  append-from)

(define (ast-param-cons [head : (& AstParam)] [rest : (& AstParamList)]) : AstParamList
  (let
    [out : AstParamList
      (ast-param-list-with-capacity (+ 1 (ast-param-list-len rest)))]
    (ast-param-list-push (&mut out) (deref head))
    (ast-param-list-append-from (&mut out) rest 0)
    out))

(define (ast-macro-type-kind-list-empty) : AstMacroTypeKindList
  (AstMacroTypeKindList (__tl_make-array i64 0) 0))

(define (ast-macro-type-kind-list-with-length [len : i64]) : AstMacroTypeKindList
  (let
    [count : i64
      (if (< len 0)
        0
        len)]
    (AstMacroTypeKindList (__tl_make-array i64 count) count)))

(define (ast-macro-type-kind-list-len [kinds : (& kinds AstMacroTypeKindList)]) : i64
  kinds.len)

(define (ast-macro-type-kind-list-empty?
  [kinds : (& kinds AstMacroTypeKindList)]) : bool
  (= (ast-macro-type-kind-list-len kinds) 0))

(define (ast-macro-type-kind-list-get
  [kinds : (& kinds AstMacroTypeKindList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index (ast-macro-type-kind-list-len kinds)))
    (array-ref kinds.slots index)
    fallback))

(define (ast-macro-type-kind-list-set!
  [kinds : (&mut kinds AstMacroTypeKindList)]
  [index : i64]
  [kind : i64]) : unit
  (let
    [count : i64 kinds.len]
    (if (and (>= index 0) (< index count))
      (set! (array-ref kinds.slots index) kind)
      unit)))

(define (ast-macro-type-kind-list-eq-at?
  [a : (& a AstMacroTypeKindList)]
  [b : (& b AstMacroTypeKindList)]
  [index : i64]) : bool
  (if (not
    (= (ast-macro-type-kind-list-len a) (ast-macro-type-kind-list-len b)))
    false
    (if (>= index (ast-macro-type-kind-list-len a))
      true
      (and
        (=
          (ast-macro-type-kind-list-get a index 0)
          (ast-macro-type-kind-list-get b index 0))
        (ast-macro-type-kind-list-eq-at? a b (+ index 1))))))

(define (ast-macro-type-kind-list-eq?
  [a : (& a AstMacroTypeKindList)]
  [b : (& b AstMacroTypeKindList)]) : bool
  (ast-macro-type-kind-list-eq-at? a b 0))

(define (ast-macro-type-kind-list-copy-from
  [source : (& source AstMacroTypeKindList)]
  [out : (&mut out AstMacroTypeKindList)]
  [index : i64]) : unit
  (unless
    (>= index (ast-macro-type-kind-list-len source))
    (ast-macro-type-kind-list-set!
      out
      index
      (ast-macro-type-kind-list-get source index 0))
    (ast-macro-type-kind-list-copy-from source out (+ index 1))))

(define (ast-macro-type-kind-list-copy
  [source : (& source AstMacroTypeKindList)]) : AstMacroTypeKindList
  (let
    [out : AstMacroTypeKindList
      (ast-macro-type-kind-list-with-length
        (ast-macro-type-kind-list-len source))]
    (ast-macro-type-kind-list-copy-from source (&mut out) 0)
    out))

(define (ast-macro-param-with-type-kinds
  [name : i64]
  [ty : AstType]
  [variadic : bool]
  [type-kinds : AstMacroTypeKindList]) : AstMacroParam
  (Param name ty variadic type-kinds))

(define (ast-macro-param [name : i64] [ty : AstType] [variadic : bool]) : AstMacroParam
  (ast-macro-param-with-type-kinds
    name
    ty
    variadic
    (ast-macro-type-kind-list-empty)))

(define (ast-macro-param-fallback) : AstMacroParam
  (Param 0 (Unit) false (ast-macro-type-kind-list-empty)))

(dense_list.compiler-dense-list-operations
  AstMacroParam
  AstMacroParamList
  ast-macro-param-list
  caller-provided-fallback
  zero-capacity
  compiler-dense-list-unused-shared-zero-storage
  len)

(define (ast-field-cleanup-fn-id [name : ci.InternSyntaxId]) : AstFieldCleanup
  (Fn name))

(define (ast-field-def-id
  [name : ci.InternSyntaxId]
  [ty : AstType]
  [cleanup : AstFieldCleanup]) : AstFieldDef
  (Def name ty cleanup false))

(define (ast-field-def-with-opacity-id
  [name : ci.InternSyntaxId]
  [ty : AstType]
  [cleanup : AstFieldCleanup]
  [opaque? : bool]) : AstFieldDef
  (Def name ty cleanup opaque?))

(define (ast-field-def-opaque? [field : (& AstFieldDef)]) : bool
  (match field
    [(Def _ _ _ opaque?) opaque?]))

(define ast-struct-has-opaque-field-bit : i64
  8)

(define (ast-struct-markers-with-field
  [markers : i64]
  [field : (& AstFieldDef)]) : i64
  (if (ast-field-def-opaque? field)
    (bit-or markers ast-struct-has-opaque-field-bit)
    markers))

(define (ast-decl-opaque-field? [decl : (& AstDecl)] [index : i64]) : bool
  (match decl
    [(or (DefStruct _ _ _ _ fields) (DefStructLifetimes _ _ _ _ _ fields))
      (and
        (>= index 0)
        (< index fields.len)
        (ast-field-def-opaque? (& (array-ref fields.slots index))))]
    [_ false]))

(define (ast-field-def-fallback) : AstFieldDef
  (Def (ci.intern-syntax-id-from-raw 0) (Unit) No false))

(dense_list.compiler-dense-list-operations
  AstFieldDef
  AstFieldDefList
  ast-field-def-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage
  len
  empty?
  append-from)

(define (ast-field-def-cons
  [head : (& AstFieldDef)]
  [rest : (& AstFieldDefList)]) : AstFieldDefList
  (let
    [out : AstFieldDefList (ast-field-def-list-with-capacity (+ 1 rest.len))]
    (ast-field-def-list-push
      (&mut out)
      (owned_view.compiler-owned-reference-shared-view head))
    (ast-field-def-list-append-from (&mut out) rest 0)
    out))

(define (ast-extern-link-input-fallback) : AstExternLinkInput
  (Arg ""))

(dense_list.compiler-dense-list-operations
  AstExternLinkInput
  AstExternLinkInputList
  ast-extern-link-input-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage
  len)

(define (ast-fn-export-id [name : ci.InternId]) : AstFnExport
  (Export name))

(define (ast-spmd-param-class-list-with-capacity [capacity : i64]) : AstSpmdParamClassList
  (AstSpmdParamClassList
    (__tl_make-array
      AstSpmdParamClass
      (if (< capacity 1)
        1
        capacity))
    0))

(define (ast-spmd-param-class-list-new) : AstSpmdParamClassList
  (ast-spmd-param-class-list-with-capacity 4))

(define (ast-spmd-param-class-list-len
  [items : (& items AstSpmdParamClassList)]) : i64
  items.len)

(define (ast-spmd-param-class-list-get
  [items : (& items AstSpmdParamClassList)]
  [index : i64]
  [fallback : AstSpmdParamClass]) : AstSpmdParamClass
  (if (and (>= index 0) (< index items.len))
    (array-ref items.slots index)
    fallback))

(define (ast-spmd-param-class-list-copy-range
  [dst : (&mut dst (__tl_dyn-array AstSpmdParamClass))]
  [src : (& src (__tl_dyn-array AstSpmdParamClass))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (ast-spmd-param-class-list-copy-range dst src (+ index 1) count)))

(define (ast-spmd-param-class-list-grow
  [items : (&mut items AstSpmdParamClassList)]) : unit
  (let
    [len : i64 items.len]
    [old-cap : i64 (array-length items.slots)]
    [next : (__tl_dyn-array AstSpmdParamClass)
      (__tl_make-array
        AstSpmdParamClass
        (if (< old-cap 1)
          1
          (* old-cap 2)))]
    (ast-spmd-param-class-list-copy-range (&mut next) (& items.slots) 0 len)
    (set! items.slots next)))

(define (ast-spmd-param-class-list-push
  [items : (&mut items AstSpmdParamClassList)]
  [value : AstSpmdParamClass]) : unit
  (if (< items.len (array-length items.slots))
    unit
    (ast-spmd-param-class-list-grow items))
  (let
    [index : i64 items.len]
    (set! (array-ref items.slots index) value)
    (set! items.len (+ index 1))))

(define (ast-spmd-specialization-list-with-capacity [_capacity : i64]) : AstSpmdSpecializationList
  (AstSpmdSpecializationList (__tl_make-array) 0))

(define (ast-spmd-specialization-list-new) : AstSpmdSpecializationList
  (ast-spmd-specialization-list-with-capacity 0))

(define (ast-spmd-specialization-list-len
  [items : (& items AstSpmdSpecializationList)]) : i64
  items.len)

(define (ast-spmd-specialization-list-get
  [items : (& items AstSpmdSpecializationList)]
  [index : i64]
  [fallback : AstSpmdSpecialization]) : AstSpmdSpecialization
  (if (and (>= index 0) (< index items.len))
    (owned_view.compiler-owned-element-view (& items.slots) index)
    fallback))

(define (ast-spmd-specialization-list-push
  [items : (&mut items AstSpmdSpecializationList)]
  [value : AstSpmdSpecialization]) : unit
  (__tl_array-push! items.slots value)
  (set! items.len (+ items.len 1)))

(define (ast-spmd-param-class-list-clone
  [items : (& items AstSpmdParamClassList)]) : AstSpmdParamClassList
  (let
    [count : i64 (ast-spmd-param-class-list-len items)]
    [out : AstSpmdParamClassList
      (ast-spmd-param-class-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (ast-spmd-param-class-list-push
        (&mut out)
        (ast-spmd-param-class-list-get items index Uniform)))
    out))

(define (ast-spmd-specialization-clone [item : AstSpmdSpecialization]) : AstSpmdSpecialization
  (set! item.args (box (ast-spmd-param-class-list-clone (& (deref item.args)))))
  item)

(define (ast-spmd-specialization-fallback) : AstSpmdSpecialization
  (AstSpmdSpecialization 2 (box (ast-spmd-param-class-list-new)) Unit -1))

(define (ast-spmd-specialization-list-clone
  [items : (& items AstSpmdSpecializationList)]) : AstSpmdSpecializationList
  (let
    [count : i64 (ast-spmd-specialization-list-len items)]
    [out : AstSpmdSpecializationList
      (ast-spmd-specialization-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (ast-spmd-specialization-list-push
        (&mut out)
        (ast-spmd-specialization-clone
          (ast-spmd-specialization-list-get
            items
            index
            (ast-spmd-specialization-fallback)))))
    out))

(define (ast-renderable-name-id-fallback) : ci.InternId
  (ci.intern-id-from-renderable 0))

(define (ast-imported-spmd-specialization-fallback) : AstImportedSpmdSpecialization
  (let
    [fallback : ci.InternId (ast-renderable-name-id-fallback)]
    (AstImportedSpmdSpecialization
      fallback
      fallback
      0
      fallback
      fallback
      -1
      fallback)))

(define (ast-imported-spmd-specialization-list-with-capacity [capacity : i64]) : AstImportedSpmdSpecializationList
  (AstImportedSpmdSpecializationList
    (__tl_make-array
      AstImportedSpmdSpecialization
      (if (< capacity 1)
        1
        capacity))
    0))

(define (ast-imported-spmd-specialization-list-new) : AstImportedSpmdSpecializationList
  (ast-imported-spmd-specialization-list-with-capacity 2))

(define (ast-imported-spmd-specialization-list-len
  [items : (& items AstImportedSpmdSpecializationList)]) : i64
  items.len)

(define (ast-imported-spmd-specialization-list-get
  [items : (& items AstImportedSpmdSpecializationList)]
  [index : i64]
  [fallback : AstImportedSpmdSpecialization]) : AstImportedSpmdSpecialization
  (if (and (>= index 0) (< index items.len))
    (array-ref items.slots index)
    fallback))

(define (ast-imported-spmd-specialization-list-copy-range
  [dst : (&mut dst (__tl_dyn-array AstImportedSpmdSpecialization))]
  [src : (& src (__tl_dyn-array AstImportedSpmdSpecialization))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (ast-imported-spmd-specialization-list-copy-range dst src (+ index 1) count)))

(define (ast-imported-spmd-specialization-list-grow
  [items : (&mut items AstImportedSpmdSpecializationList)]) : unit
  (let
    [len : i64 items.len]
    [old-cap : i64 (array-length items.slots)]
    [next : (__tl_dyn-array AstImportedSpmdSpecialization)
      (__tl_make-array
        AstImportedSpmdSpecialization
        (if (< old-cap 1)
          1
          (* old-cap 2)))]
    (ast-imported-spmd-specialization-list-copy-range
      (&mut next)
      (& items.slots)
      0
      len)
    (set! items.slots next)))

(define (ast-imported-spmd-specialization-list-push
  [items : (&mut items AstImportedSpmdSpecializationList)]
  [value : AstImportedSpmdSpecialization]) : unit
  (if (< items.len (array-length items.slots))
    unit
    (ast-imported-spmd-specialization-list-grow items))
  (let
    [index : i64 items.len]
    (set! (array-ref items.slots index) value)
    (set! items.len (+ index 1))))

(define (ast-imported-spmd-callable-fallback) : AstImportedSpmdCallable
  (AstImportedSpmdCallable
    (ast-renderable-name-id-fallback)
    (ast-imported-spmd-specialization-list-new)))

(define (ast-imported-spmd-callable-list-with-capacity [capacity : i64]) : AstImportedSpmdCallableList
  (AstImportedSpmdCallableList
    (__tl_make-array
      AstImportedSpmdCallable
      (if (< capacity 1)
        1
        capacity))
    0))

(define (ast-imported-spmd-callable-list-new) : AstImportedSpmdCallableList
  (ast-imported-spmd-callable-list-with-capacity 1))

(define (ast-imported-spmd-callable-list-len
  [items : (& items AstImportedSpmdCallableList)]) : i64
  items.len)

(define (ast-imported-spmd-callable-list-get
  [items : (& items AstImportedSpmdCallableList)]
  [index : i64]
  [fallback : AstImportedSpmdCallable]) : AstImportedSpmdCallable
  (if (and (>= index 0) (< index items.len))
    (owned_view.compiler-owned-element-view (& items.slots) index)
    fallback))

(define (ast-imported-spmd-callable-list-copy-range
  [dst : (&mut dst (__tl_dyn-array AstImportedSpmdCallable))]
  [src : (& src (__tl_dyn-array AstImportedSpmdCallable))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))
    (ast-imported-spmd-callable-list-copy-range dst src (+ index 1) count)))

(define (ast-imported-spmd-callable-list-grow
  [items : (&mut items AstImportedSpmdCallableList)]) : unit
  (let
    [len : i64 items.len]
    [old-cap : i64 (array-length items.slots)]
    [next : (__tl_dyn-array AstImportedSpmdCallable)
      (__tl_make-array
        AstImportedSpmdCallable
        (if (< old-cap 1)
          1
          (* old-cap 2)))]
    (ast-imported-spmd-callable-list-copy-range
      (&mut next)
      (& items.slots)
      0
      len)
    (set! items.slots next)))

(define (ast-imported-spmd-callable-list-push
  [items : (&mut items AstImportedSpmdCallableList)]
  [value : AstImportedSpmdCallable]) : unit
  (if (< items.len (array-length items.slots))
    unit
    (ast-imported-spmd-callable-list-grow items))
  (let
    [index : i64 items.len]
    (set! (array-ref items.slots index) value)
    (set! items.len (+ index 1))))

(define (ast-imported-spmd-specialization-list-clone
  [items : (& items AstImportedSpmdSpecializationList)]) : AstImportedSpmdSpecializationList
  (let
    [count : i64 (ast-imported-spmd-specialization-list-len items)]
    [out : AstImportedSpmdSpecializationList
      (ast-imported-spmd-specialization-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (ast-imported-spmd-specialization-list-push
        (&mut out)
        (ast-imported-spmd-specialization-list-get
          items
          index
          (ast-imported-spmd-specialization-fallback))))
    out))

(define (ast-imported-spmd-callable-list-clone
  [items : (& items AstImportedSpmdCallableList)]) : AstImportedSpmdCallableList
  (let
    [count : i64 (ast-imported-spmd-callable-list-len items)]
    [out : AstImportedSpmdCallableList
      (ast-imported-spmd-callable-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (let
        [item : AstImportedSpmdCallable
          (ast-imported-spmd-callable-list-get
            items
            index
            (ast-imported-spmd-callable-fallback))]
        (ast-imported-spmd-callable-list-push
          (&mut out)
          (AstImportedSpmdCallable
            item.signature
            (ast-imported-spmd-specialization-list-clone
              (& item.specializations))))))
    out))

(define (ast-imported-spmd-metadata-clone
  [metadata : (& AstImportedSpmdMetadata)]) : AstImportedSpmdMetadata
  (match metadata
    [(No) No]
    [(Package owner version name callables)
      (Package
        (string.copy owner)
        (string.copy version)
        name
        (box (ast-imported-spmd-callable-list-clone (& (deref callables)))))]
    [(Inline params ret body-id)
      (Inline (clone-ast-param-list params) ret body-id)]))

(define (ast-fn-metadata-clone [metadata : (& AstFnMetadata)]) : AstFnMetadata
  (match metadata
    [(No) No]
    [(Export symbol) (Export symbol)]
    [(SpmdCallable items)
      (SpmdCallable
        (box (ast-spmd-specialization-list-clone (& (deref items)))))]))

(define (ast-fn-metadata [export : AstFnExport]) : AstFnMetadata
  (match export
    [(No) No]
    [(Export symbol) (Export symbol)]))

(define (ast-fn-metadata-full
  [export : AstFnExport]
  [spmd-callable : AstSpmdCallable]) : AstFnMetadata
  (match spmd-callable
    [(No) (ast-fn-metadata export)]
    [(Callable items) (SpmdCallable (box items))]))

(define (ast-fn-metadata-export [metadata : (& AstFnMetadata)]) : AstFnExport
  (match metadata
    [(Export symbol) (Export symbol)]
    [_ No]))

(define (ast-fn-metadata-spmd-callable [metadata : (& AstFnMetadata)]) : AstSpmdCallable
  (match metadata
    [(SpmdCallable items)
      (Callable (ast-spmd-specialization-list-clone (& (deref items))))]
    [_ No]))

(define (ast-struct-cleanup-fn-id [name : ci.InternSyntaxId]) : AstStructCleanup
  (Fn name))

(define (ast-enum-cleanup-fn-id [name : ci.InternSyntaxId]) : AstEnumCleanup
  (Fn name))

(define (ast-variant-payload-cleanup-fn-id [name : ci.InternSyntaxId]) : AstVariantPayloadCleanup
  (Fn name))

(define (ast-variant-payload-cleanup-fallback) : AstVariantPayloadCleanup
  No)

(dense_list.compiler-dense-list-operations
  AstVariantPayloadCleanup
  AstVariantPayloadCleanupList
  ast-variant-payload-cleanup-list
  caller-provided-fallback
  shared-zero-capacity
  ast-empty-variant-payload-cleanup-slots
  len
  append-from)

(define (ast-variant-def-id
  [name : i64]
  [fields : AstTypeList]
  [cleanups : AstVariantPayloadCleanupList]) : AstVariantDef
  (Def name fields cleanups))

;; One shared fallback value instead of one per call.
;;
;; Every one of this function's call sites is the default argument of a
;; bounds-checked `ast-variant-def-list-get`, so the value is built eagerly on
;; every lookup and discarded on every hit, each construction allocating two
;; list structs plus the enum. Sharing is safe
;; for the same reason the hit path is: `ast-variant-def-list-get` hands back a
;; value callers only destructure and read (a caller that mutated it would
;; already be writing into the stored element on the hit path), and both payload
;; lists are empty with the shared zero-length backing, so even a `push` on a
;; copy grows into private storage before it stores anything.
;;
;; Declared after `ast-empty-i64-slots` and
;; `ast-empty-variant-payload-cleanup-slots`, which its initializer reads.
(define ast-variant-def-fallback-value : AstVariantDef
  (Def 0 (ast-type-list-new) (ast-variant-payload-cleanup-list-new)))

(define (ast-variant-def-fallback) : AstVariantDef
  (ast-global-shared-view ast-variant-def-fallback-value))

(dense_list.compiler-dense-list-operations
  AstVariantDef
  AstVariantDefList
  ast-variant-def-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage
  len
  empty?
  append-from)

(define (ast-variant-def-cons
  [head : (& AstVariantDef)]
  [rest : (& AstVariantDefList)]) : AstVariantDefList
  (let
    [out : AstVariantDefList
      (ast-variant-def-list-with-capacity (+ 1 rest.len))]
    (ast-variant-def-list-push
      (&mut out)
      (owned_view.compiler-owned-reference-shared-view head))
    (ast-variant-def-list-append-from (&mut out) rest 0)
    out))

(define (ast-variant-payload-cleanup-cons
  [head : AstVariantPayloadCleanup]
  [rest : (& AstVariantPayloadCleanupList)]) : AstVariantPayloadCleanupList
  (let
    [out : AstVariantPayloadCleanupList
      (ast-variant-payload-cleanup-list-with-capacity (+ 1 rest.len))]
    (ast-variant-payload-cleanup-list-push (&mut out) head)
    (ast-variant-payload-cleanup-list-append-from (&mut out) rest 0)
    out))

(define (ast-pattern-fallback) : AstPattern
  Wildcard)

(dense_list.compiler-dense-list-operations
  AstPattern
  AstPatternList
  ast-pattern-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage
  len
  empty?
  append-from)

(define (ast-pattern-list-tail [items : (& AstPatternList)]) : AstPatternList
  (let
    [out : AstPatternList (ast-pattern-list-with-capacity (- items.len 1))]
    (ast-pattern-list-append-from (&mut out) items 1)
    out))

(define (ast-pattern-cons [head : (& AstPattern)] [rest : (& AstPatternList)]) : AstPatternList
  (let
    [out : AstPatternList (ast-pattern-list-with-capacity (+ 1 rest.len))]
    (ast-pattern-list-push
      (&mut out)
      (owned_view.compiler-owned-reference-shared-view head))
    (ast-pattern-list-append-from (&mut out) rest 0)
    out))

(define (ast-pat-binding-id [name : i64]) : AstPattern
  (Binding name))

(define (ast-pat-tuple [items : AstPatternList]) : AstPattern
  (Tuple (box items)))

(define (ast-pat-array [items : AstPatternList]) : AstPattern
  (Array (box items)))

(define (ast-pat-slice [items : AstPatternList] [has-rest : bool]) : AstPattern
  (Slice (box items) has-rest))

(define (ast-pat-variant-id [name : i64] [items : AstPatternList]) : AstPattern
  (Variant name (box items)))

(define (ast-pat-or [alternatives : AstPatternList]) : AstPattern
  (AstPattern.Or (box alternatives)))

(define (ast-pat-fields [entries : AstPatternList]) : AstPattern
  (AstPattern.Fields (box entries)))

(define (ast-pat-field [name : i64] [pattern : AstPattern]) : AstPattern
  (let
    [items : AstPatternList (ast-pattern-list-with-capacity 1)]
    (ast-pattern-list-push (&mut items) pattern)
    (AstPattern.Field name (box items))))

;; The pattern a `(fields ...)` entry matches its field's value against.
(define (ast-pattern-field-sub [items : (& items AstPatternList)]) : AstPattern
  (ast-pattern-list-get items 0 (ast-pattern-fallback)))

(define (ast-let-binding-id
  [name : i64]
  [maybe-ty : AstMaybeType]
  [value : i64]) : AstLetBinding
  (Binding name maybe-ty value))

(define (ast-let-binding-fallback) : AstLetBinding
  (Binding 0 (No) 0))

(dense_list.compiler-dense-list-operations
  AstLetBinding
  AstLetBindingList
  ast-let-binding-list
  caller-provided-fallback
  shared-zero-capacity
  ast-let-binding-list-empty-storage
  len
  append-from)

(define (ast-let-binding-cons
  [head : (& AstLetBinding)]
  [rest : (& AstLetBindingList)]) : AstLetBindingList
  (let
    [out : AstLetBindingList
      (ast-let-binding-list-with-capacity (+ 1 (ast-let-binding-list-len rest)))]
    (ast-let-binding-list-push (&mut out) (deref head))
    (ast-let-binding-list-append-from (&mut out) rest 0)
    out))

(define (ast-resource-binding-id [name : i64] [init : i64] [cleanup : i64]) : AstResourceBinding
  (Binding name init cleanup false))

(define (ast-resource-binding-fallback) : AstResourceBinding
  (Binding 0 0 0 false))

(dense_list.compiler-dense-list-operations
  AstResourceBinding
  AstResourceBindingList
  ast-resource-binding-list
  caller-provided-fallback
  shared-zero-capacity
  ast-resource-binding-list-empty-storage
  len
  append-from)

(define (ast-resource-binding-cons
  [head : AstResourceBinding]
  [rest : (& AstResourceBindingList)]) : AstResourceBindingList
  (let
    [out : AstResourceBindingList
      (ast-resource-binding-list-with-capacity
        (+ 1 (ast-resource-binding-list-len rest)))]
    (ast-resource-binding-list-push (&mut out) head)
    (ast-resource-binding-list-append-from (&mut out) rest 0)
    out))

(define (ast-match-arm [pattern : AstPattern] [body : i64]) : AstMatchArm
  (Arm pattern body))

(define (ast-match-arm-fallback) : AstMatchArm
  (Arm Wildcard 0))

(dense_list.compiler-dense-list-operations
  AstMatchArm
  AstMatchArmList
  ast-match-arm-list
  caller-provided-fallback
  shared-zero-capacity
  ast-match-arm-list-empty-storage
  len
  empty?
  append-from)

(define (ast-match-arm-list-tail [items : (& AstMatchArmList)]) : AstMatchArmList
  (let
    [out : AstMatchArmList (ast-match-arm-list-with-capacity (- items.len 1))]
    (ast-match-arm-list-append-from (&mut out) items 1)
    out))

(define (ast-match-arm-cons
  [head : (& AstMatchArm)]
  [rest : (& AstMatchArmList)]) : AstMatchArmList
  (let
    [out : AstMatchArmList (ast-match-arm-list-with-capacity (+ 1 rest.len))]
    (ast-match-arm-list-push
      (&mut out)
      (owned_view.compiler-owned-reference-shared-view head))
    (ast-match-arm-list-append-from (&mut out) rest 0)
    out))

(define (ast-expr-list-with-capacity [capacity : i64]) : AstExprList
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (AstExprList (__tl_make-array i64 cap) 0)))

(define (ast-expr-list-new) : AstExprList
  (ast-expr-list-with-capacity 4))

(define (ast-expr-list-len [v : (& v AstExprList)]) : i64
  v.len)

(define (ast-expr-list-empty? [v : (& v AstExprList)]) : bool
  (= v.len 0))

(define (ast-expr-list-get
  [v : (& v AstExprList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index v.len))
    (array-ref v.slots index)
    fallback))

(define (ast-expr-list-copy-range
  [dst : (&mut dst (__tl_dyn-array i64))]
  [src : (& src (__tl_dyn-array i64))]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set! (array-ref dst index) (array-ref src index))
    (ast-expr-list-copy-range dst src (+ index 1) count)))

(define (ast-expr-list-grow [v : (&mut v AstExprList)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (array-length v.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array i64) (__tl_make-array i64 new-cap)]
    (ast-expr-list-copy-range (&mut bigger) (& v.slots) 0 n)
    (set! v.slots bigger)))

(define (ast-expr-list-push [v : (&mut v AstExprList)] [value : i64]) : unit
  (if (< v.len (array-length v.slots))
    unit
    (ast-expr-list-grow v))
  (let
    [index : i64 v.len]
    (set! (array-ref v.slots index) value)
    (set! v.len (+ index 1))))

(define (ast-expr-list-set!
  [v : (&mut v AstExprList)]
  [index : i64]
  [value : i64]) : unit
  (when
    (and (>= index 0) (< index v.len))
    (set! (array-ref v.slots index) value)))

(define (ast-expr-list-truncate! [v : (&mut v AstExprList)] [len : i64]) : unit
  (when (and (>= len 0) (< len v.len)) (set! v.len len)))

(define (ast-expr-list-append-from
  [out : (&mut out AstExprList)]
  [items : (& items AstExprList)]
  [index : i64]) : unit
  (unless
    (>= index items.len)
    (ast-expr-list-push out (ast-expr-list-get items index 0))
    (ast-expr-list-append-from out items (+ index 1))))

(define (ast-expr-list-tail [items : (& AstExprList)]) : AstExprList
  (let
    [out : AstExprList (ast-expr-list-with-capacity (- items.len 1))]
    (ast-expr-list-append-from (&mut out) items 1)
    out))

(define (ast-expr-list-tail-from-ref
  [items : (& items AstExprList)]
  [index : i64]) : AstExprList
  (let
    [out : AstExprList (ast-expr-list-with-capacity (- items.len index))]
    (ast-expr-list-append-from (&mut out) items index)
    out))

(define (ast-expr-cons [head : i64] [rest : (& AstExprList)]) : AstExprList
  (let
    [out : AstExprList (ast-expr-list-with-capacity (+ 1 rest.len))]
    (set! (array-ref out.slots 0) head)
    ;; `out` owns fresh storage that covers the tail, so the tail's initialized
    ;; slots move as bytes rather than through one checked push per element.
    (when
      (> rest.len 0)
      (unsafe
        (string.str-copy-bytes-into
          (ptr-cast (__tl_array-data rest.slots) : (Ptr u8))
          (ptr-cast (__tl_array-data out.slots) : (MutPtr u8))
          8
          (* rest.len 8))))
    (set! out.len (+ 1 rest.len))
    out))

(define (ast-expr-clause [first : i64] [second : i64]) : AstExprClause
  (AstExprClause first second))

(define (ast-expr-clause-fallback) : AstExprClause
  (AstExprClause 0 0))

(dense_list.compiler-dense-list-operations
  AstExprClause
  AstExprClauseList
  ast-expr-clause-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage)

(define (ast-expr-binding-clause-id
  [name : ci.InternSyntaxId]
  [has-type : bool]
  [ty : i64]
  [init : i64]
  [init-produced : AstType]
  [span : AstSourceSpan]) : AstExprBindingClause
  (AstExprBindingClause name has-type ty init init-produced -1 -1 span))

(define (ast-expr-binding-clause-fallback) : AstExprBindingClause
  (AstExprBindingClause
    (ci.intern-syntax-id-from-raw 0)
    false
    0
    0
    (Var -3)
    -1
    -1
    (ast-source-span 0 0 0 0)))

(dense_list.compiler-dense-list-operations
  AstExprBindingClause
  AstExprBindingClauseList
  ast-expr-binding-clause-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage)

(define (ast-expr-source-view [node : i64] [span : AstSourceSpan]) : i64
  (if ast-node-pool-compat-context-explicit?
    (ast-expr-source-view-with-pools
      (& (array-ref ast-node-pool-compat-context-cell 0))
      node
      span)
    (let
      [state : AstExprNodePoolState (ast-node-pool-state-capture)]
      [view : i64
        (ast-expr-node-pool-state-source-view-cell-ptr!
          (unsafe
            (int->ptr (ast-place-address state) : (MutPtr AstExprNodePoolState)))
          node
          span)]
      (set! ast-node-pool-count state.count)
      (set! ast-node-pool-storage-arena state.storage-arena)
      (set! ast-node-pool-segment-count state.segment-count)
      (ast-node-pool-active-context-capture-expr!)
      view)))

;; A checked boundary keeps the invocation and definition paths in their
;; original lanes. Middle lane 1 means clean, 2 means pending. Ordinary pairs
;; (including hydrated boundaries) have no checked proof.
(define (ast-syntax-origin [path : i64] [origin : i64] [proof : i64]) : i64
  (if (= proof 0)
    (ci.intern-composite-pair-id path origin)
    (ci.intern-composite-triple-id path proof origin)))

(define (ast-unchecked-syntax-origin [origin : i64]) : i64
  (if (ci.intern-composite-triple-id? origin)
    (ci.intern-composite-pair-id
      (ci.intern-composite-left-id-unchecked origin)
      (ci.intern-composite-right-id-unchecked origin))
    origin))

(define (ast-checked-syntax-origin
  [path : i64]
  [origin : i64]
  [pending? : bool]) : i64
  (ci.intern-composite-triple-id
    path
    (if pending?
      2
      1)
    origin))

(define (ast-syntax-pending-proof [origin : i64]) : i64
  (if (ci.intern-composite-triple-id? origin)
    (ci.intern-composite-middle-id-unchecked origin)
    0))

(define (ast-rebuilt-syntax-origin [origin : i64] [old : i64] [next : i64]) : i64
  (if (= old next)
    origin
    (ast-unchecked-syntax-origin origin)))

(define (ast-settled-syntax-origin [origin : i64] [pending? : bool]) : i64
  (if (or
    (ci.intern-composite-pair-id? origin)
    (ci.intern-composite-triple-id? origin))
    (ast-checked-syntax-origin
      (ci.intern-composite-left-id-unchecked origin)
      (ci.intern-composite-right-id-unchecked origin)
      pending?)
    origin))

(define (ast-expr-macro-expansion
  [inner : i64]
  [provenance-id : i64]
  [macro-name-id : i64]) : i64
  (ast-node-push (MacroExpansion inner provenance-id macro-name-id)))

(define (ast-expr-binary [op : AstBinOp] [left : i64] [right : i64]) : i64
  (ast-node-push (Binary op left right)))

(define (ast-expr-unary [op : AstUnOp] [inner : i64]) : i64
  (ast-node-push (Unary op inner)))

(define (ast-expr-call [callee : i64] [args : AstExprList]) : i64
  (ast-node-push (Call callee args)))

(define (ast-expr-bracket-clause [items : AstExprList]) : i64
  (ast-node-push (BracketClause items)))

(define (ast-expr-if [cond : i64] [then-expr : i64] [else-expr : i64]) : i64
  (ast-node-push (If cond then-expr else-expr)))

(define (ast-expr-let [bindings : AstLetBindingList] [body : i64]) : i64
  (ast-node-push (Let (box (AstLet.Let bindings body)))))

(define (ast-expr-lambda
  [params : AstParamList]
  [ret : AstMaybeType]
  [body : i64]) : i64
  (ast-node-push (Lambda (box (AstLambda.Lambda params ret body)))))

(define (ast-for-owned-state-payload
  [source-name : i64]
  [index-name : i64]
  [source : i64]
  [body : i64]) : AstExprList
  (let
    [fields : AstExprList (ast-expr-list-with-capacity 4)]
    (ast-expr-list-push (&mut fields) source-name)
    (ast-expr-list-push (&mut fields) index-name)
    (ast-expr-list-push (&mut fields) source)
    (ast-expr-list-push (&mut fields) body)
    fields))

(define (ast-for-owned-step-payload
  [source-name : i64]
  [index-name : i64]
  [binding-name : i64]
  [expected-type : i64]
  [done-name : i64]
  [body : i64]) : AstExprList
  (let
    [fields : AstExprList (ast-expr-list-with-capacity 6)]
    (ast-expr-list-push (&mut fields) source-name)
    (ast-expr-list-push (&mut fields) index-name)
    (ast-expr-list-push (&mut fields) binding-name)
    (ast-expr-list-push (&mut fields) expected-type)
    (ast-expr-list-push (&mut fields) done-name)
    (ast-expr-list-push (&mut fields) body)
    fields))

(define (ast-for-owned-payload-get
  [payload : (& payload AstExprList)]
  [index : i64]) : i64
  (ast-expr-list-get payload index -1))

(define (ast-for-owned-state-source-name [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 0))

(define (ast-for-owned-state-index-name [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 1))

(define (ast-for-owned-state-source [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 2))

(define (ast-for-owned-state-body [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 3))

(define (ast-for-owned-step-source-name [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 0))

(define (ast-for-owned-step-index-name [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 1))

(define (ast-for-owned-step-binding-name [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 2))

(define (ast-for-owned-step-expected-type [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 3))

(define (ast-for-owned-step-done-name [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 4))

(define (ast-for-owned-step-body [payload : (& payload AstExprList)]) : i64
  (ast-for-owned-payload-get payload 5))

;; --- AstExpr child schema ---
;; The one shared description of which payload fields of each AstExpr variant
;; are child syntax. The walker macros expand to a direct match over every
;; variant, with no wildcard arm, so a new variant fails to compile until it is
;; classified here. Like compiler-ir-call-args-visit they call pass-owned hooks
;; (functions or macros) with the extra context expressions first, then the
;; child. Children come in payload order, in four kinds:
;;   expr     expression node ids: operands, list items, let initializers,
;;            match-arm bodies, resource init/cleanup, and the for-owned slots
;;            (a for-owned-step without an item annotation has no slot 3)
;;   type-id  type node ids of an expression's own type annotation (>= 0)
;;   type     inline AstTypes: parameter types, let and lambda-result
;;            annotations when present, and the Foreach/SPMD index, prefix and
;;            slot types
;;   pattern  match-arm patterns
;; Names, literals, operators, spans and other scalars are not children; the
;; map macro copies them and takes hooks for the owned literal and binary-data
;; payloads. A walker that treats some variants specially (binding scopes,
;; names, fences) matches those itself and hands the rest to the schema.
;;
;; `ast-expr-fold-children` evaluates to `seed` for a node without children
;; and otherwise to `(combine (... (combine seed child0) ...) childN)`, each
;; child being the matching hook's result. `ast-expr-for-each-child` is that
;; fold with `begin`/unit; a short-circuit query folds with `ast-fold-or` and
;; false.
(defmacro (ast-fold-seq [acc : Expr] [value : Expr]) : Expr
  `(begin
    ,acc
    ,value))

(defmacro (ast-fold-or [acc : Expr] [value : Expr]) : Expr
  `(or ,acc ,value))

;; Hooks for child kinds a walker does not visit.
(defmacro (ast-child-unit [_ignored : Expr ...]) : Expr
  `unit)

(defmacro (ast-fold-1
  [combine : Expr]
  [seed : Expr]
  [hook : Expr]
  [child : Expr]
  [contexts : Expr ...]) : Expr
  `(,combine ,seed (,hook ,@contexts ,child)))

(defmacro (ast-fold-2
  [combine : Expr]
  [seed : Expr]
  [hook : Expr]
  [a : Expr]
  [b : Expr]
  [contexts : Expr ...]) : Expr
  `(,combine (,combine ,seed (,hook ,@contexts ,a)) (,hook ,@contexts ,b)))

(defmacro (ast-fold-3
  [combine : Expr]
  [seed : Expr]
  [hook : Expr]
  [a : Expr]
  [b : Expr]
  [c : Expr]
  [contexts : Expr ...]) : Expr
  `(,combine
    (,combine (,combine ,seed (,hook ,@contexts ,a)) (,hook ,@contexts ,b))
    (,hook ,@contexts ,c)))

(defmacro (ast-maybe-type-fold
  [maybe-ty : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    (match ,maybe-ty
      [(AstMaybeType.Some ty) (,combine acc (,on-type ,@contexts ty))]
      [(AstMaybeType.No) acc])))

(defmacro (ast-expr-list-fold
  [items : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-expr-list-len (& ,items)))
      (set!
        acc
        (,combine
          acc
          (,on-expr ,@contexts (ast-expr-list-get (& ,items) index 0))))
      (set! index (+ index 1)))
    acc))

;; For-owned payload slots; an absent slot is -1.
(defmacro (ast-for-owned-slots-fold
  [items : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-expr-list-len (& ,items)))
      (let
        [child : i64 (ast-expr-list-get (& ,items) index 0)]
        (if (< child 0)
          unit
          (set! acc (,combine acc (,on-expr ,@contexts child))))
        (set! index (+ index 1))))
    acc))

(defmacro (ast-let-binding-list-fold
  [bindings : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-let-binding-list-len (& ,bindings)))
      (match (ast-let-binding-list-get
        (& ,bindings)
        index
        (ast-let-binding-fallback))
        [(AstLetBinding.Binding _ maybe-ty init)
          (set!
            acc
            (,combine
              (ast-maybe-type-fold maybe-ty ,combine acc ,on-type ,@contexts)
              (,on-expr ,@contexts init)))])
      (set! index (+ index 1)))
    acc))

(defmacro (ast-param-list-fold
  [params : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-param-list-len (& ,params)))
      (match (ast-param-list-get (& ,params) index (ast-param-fallback))
        [(AstParam.Param _ ty _)
          (set! acc (,combine acc (,on-type ,@contexts ty)))])
      (set! index (+ index 1)))
    acc))

(defmacro (ast-match-arm-list-fold
  [arms : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [on-pattern : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-match-arm-list-len (& ,arms)))
      (match (ast-match-arm-list-get (& ,arms) index (ast-match-arm-fallback))
        [(AstMatchArm.Arm pattern body)
          (set!
            acc
            (,combine
              (,combine acc (,on-pattern ,@contexts pattern))
              (,on-expr ,@contexts body)))])
      (set! index (+ index 1)))
    acc))

(defmacro (ast-resource-binding-list-fold
  [bindings : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-resource-binding-list-len (& ,bindings)))
      (match (ast-resource-binding-list-get
        (& ,bindings)
        index
        (ast-resource-binding-fallback))
        [(AstResourceBinding.Binding _ init cleanup _)
          (set! acc (ast-fold-2 ,combine acc ,on-expr init cleanup ,@contexts))])
      (set! index (+ index 1)))
    acc))

(defmacro (ast-expr-fold-children
  [expr : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [on-type-id : Expr]
  [on-type : Expr]
  [on-pattern : Expr]
  [contexts : Expr ...]) : Expr
  `(ast-expr-fold-children-via
    ,expr
    __tl-box-place
    ,combine
    ,seed
    ,on-expr
    ,on-type-id
    ,on-type
    ,on-pattern
    ,@contexts))

;; `box-place` reaches a boxed payload: `__tl-box-place` for an owned `expr`,
;; `ast-child-box-ref` for an `(& AstExpr)`, which binds it as a reference.
(defmacro (ast-expr-fold-children-via
  [expr : Expr]
  [box-place : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-expr : Expr]
  [on-type-id : Expr]
  [on-type : Expr]
  [on-pattern : Expr]
  [contexts : Expr ...]) : Expr
  (let
    [c : Expr combine]
    [s : Expr seed]
    [e : Expr on-expr]
    [ti : Expr on-type-id]
    [ty : Expr on-type]
    [p : Expr on-pattern]
    [x : ExprList contexts]
    `(match ,expr
      [(or (AstExpr.Literal _) (AstExpr.Var _)) ,s]
      [(AstExpr.Binary _ a b) (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.Unary _ a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.Call a items)
        (ast-expr-list-fold items ,c (ast-fold-1 ,c ,s ,e a ,@x) ,e ,@x)]
      [(AstExpr.If a b d) (ast-fold-3 ,c ,s ,e a b d ,@x)]
      [(AstExpr.Let payload)
        (match (,box-place payload)
          [(AstLet.Let bindings body)
            (ast-fold-1
              ,c
              (ast-let-binding-list-fold bindings ,c ,s ,e ,ty ,@x)
              ,e
              body
              ,@x)])]
      [(AstExpr.Lambda payload)
        (match (,box-place payload)
          [(AstLambda.Lambda params maybe-ret body)
            (ast-fold-1
              ,c
              (ast-maybe-type-fold
                maybe-ret
                ,c
                (ast-param-list-fold params ,c ,s ,ty ,@x)
                ,ty
                ,@x)
              ,e
              body
              ,@x)])]
      [(AstExpr.Tuple items) (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(AstExpr.TupleRef a _) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(or (AstExpr.Array items) (AstExpr.DynArray items))
        (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(or (AstExpr.FixedMakeArray t a) (AstExpr.MakeArray t a))
        (ast-fold-1 ,c (ast-fold-1 ,c ,s ,ti t ,@x) ,e a ,@x)]
      [(AstExpr.ArrayRef a b) (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(or (AstExpr.ArraySet a b d) (AstExpr.ArrayTake a b d))
        (ast-fold-3 ,c ,s ,e a b d ,@x)]
      [(or (AstExpr.ArrayPush a b) (AstExpr.StringRef a b))
        (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.While a items)
        (ast-expr-list-fold items ,c (ast-fold-1 ,c ,s ,e a ,@x) ,e ,@x)]
      [(or (AstExpr.Begin items) (AstExpr.Unsafe items))
        (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(AstExpr.Set _ a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.Replace a b) (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(or (AstExpr.Ann a t) (AstExpr.Cast a t))
        (ast-fold-1 ,c (ast-fold-1 ,c ,s ,e a ,@x) ,ti t ,@x)]
      [(AstExpr.Borrow _ _ a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.Match payload)
        (match (,box-place payload)
          [(AstMatch.Match a arms)
            (ast-match-arm-list-fold
              arms
              ,c
              (ast-fold-1 ,c ,s ,e a ,@x)
              ,e
              ,p
              ,@x)])]
      [(AstExpr.Foreach payload)
        (match (,box-place payload)
          [(AstForeach.Foreach _ t a b d)
            (ast-fold-3 ,c (ast-fold-1 ,c ,s ,ty t ,@x) ,e a b d ,@x)]
          [(AstForeach.Foreach2 _ t0 a0 b0 _ t1 a1 b1 d)
            (ast-fold-1
              ,c
              (ast-fold-2
                ,c
                (ast-fold-1
                  ,c
                  (ast-fold-2 ,c (ast-fold-1 ,c ,s ,ty t0 ,@x) ,e a0 b0 ,@x)
                  ,ty
                  t1
                  ,@x)
                ,e
                a1
                b1
                ,@x)
              ,e
              d
              ,@x)])]
      [(AstExpr.SpmdReduce payload)
        (match (,box-place payload)
          [(AstSpmdReduce.Reduce _ _ t a b d f)
            (ast-fold-2
              ,c
              (ast-fold-2 ,c (ast-fold-1 ,c ,s ,ty t ,@x) ,e a b ,@x)
              ,e
              d
              f
              ,@x)])]
      [(AstExpr.SpmdScan payload)
        (match (,box-place payload)
          [(AstSpmdScan.Scan _ _ t a b _ u d f g)
            (ast-fold-3
              ,c
              (ast-fold-1
                ,c
                (ast-fold-2 ,c (ast-fold-1 ,c ,s ,ty t ,@x) ,e a b ,@x)
                ,ty
                u
                ,@x)
              ,e
              d
              f
              g
              ,@x)])]
      [(AstExpr.SpmdCompact payload)
        (match (,box-place payload)
          [(AstSpmdCompact.Compact _ t a b _ u d f g)
            (ast-fold-3
              ,c
              (ast-fold-1
                ,c
                (ast-fold-2 ,c (ast-fold-1 ,c ,s ,ty t ,@x) ,e a b ,@x)
                ,ty
                u
                ,@x)
              ,e
              d
              f
              g
              ,@x)])]
      [(or (AstExpr.SpmdBroadcast a b) (AstExpr.SpmdShuffle a b))
        (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(or (AstExpr.SpmdProgramIndex) (AstExpr.SpmdProgramCount)) ,s]
      [(AstExpr.StructGet a _) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.StructSet a _ b) (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.WithRegion _ items) (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(AstExpr.WithEscape a items)
        (ast-expr-list-fold items ,c (ast-fold-1 ,c ,s ,e a ,@x) ,e ,@x)]
      [(AstExpr.WithScratch items) (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(AstExpr.InArena a items)
        (ast-expr-list-fold items ,c (ast-fold-1 ,c ,s ,e a ,@x) ,e ,@x)]
      [(AstExpr.WithResource payload)
        (match (,box-place payload)
          [(AstWithResource.WithResource bindings items)
            (ast-expr-list-fold
              items
              ,c
              (ast-resource-binding-list-fold bindings ,c ,s ,e ,@x)
              ,e
              ,@x)])]
      [(or (AstExpr.Box a) (AstExpr.BoxGet a) (AstExpr.BoxTake a))
        (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.BoxSet a b) (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.TypeLiteral t) (ast-fold-1 ,c ,s ,ti t ,@x)]
      [(or (AstExpr.Comptime a) (AstExpr.Quote a) (AstExpr.Quasiquote a)
           (AstExpr.Unquote a) (AstExpr.UnquoteSplicing a))
        (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.BracketClause items) (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(or (AstExpr.Try a) (AstExpr.Return a)) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(or (AstExpr.Break) (AstExpr.Continue)) ,s]
      [(AstExpr.PtrNull t) (ast-fold-1 ,c ,s ,ti t ,@x)]
      [(or (AstExpr.PtrNullCheck a) (AstExpr.PtrAddrOf a) (AstExpr.PtrRead a))
        (ast-fold-1 ,c ,s ,e a ,@x)]
      [(or (AstExpr.PtrWrite a b) (AstExpr.PtrOffset a b))
        (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.PtrCast a t)
        (ast-fold-1 ,c (ast-fold-1 ,c ,s ,e a ,@x) ,ti t ,@x)]
      [(AstExpr.PtrToInt a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.IntToPtr a t)
        (ast-fold-1 ,c (ast-fold-1 ,c ,s ,e a ,@x) ,ti t ,@x)]
      [(AstExpr.StringData a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.StringFromBytes a b) (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.ArrayData a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(or (AstExpr.BinaryData _) (AstExpr.ProgramArgc) (AstExpr.ProgramArgv)
           (AstExpr.ProgramEnvp))
        ,s]
      [(or (AstExpr.CpuIdEax a b) (AstExpr.CpuIdEbx a b) (AstExpr.CpuIdEcx a b)
           (AstExpr.CpuIdEdx a b))
        (ast-fold-2 ,c ,s ,e a b ,@x)]
      [(AstExpr.Xgetbv a) (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.Syscall items) (ast-expr-list-fold items ,c ,s ,e ,@x)]
      [(or (AstExpr.ForOwnedState items) (AstExpr.ForOwnedStep items))
        (ast-for-owned-slots-fold items ,c ,s ,e ,@x)]
      [(or (AstExpr.MacroExpansion a _ _) (AstExpr.ForeachActive _ a)
           (AstExpr.LaneValue a))
        (ast-fold-1 ,c ,s ,e a ,@x)]
      [(AstExpr.CloneOut a b) (ast-fold-2 ,c ,s ,e a b ,@x)])))

(defmacro (ast-expr-for-each-child
  [expr : Expr]
  [on-expr : Expr]
  [on-type-id : Expr]
  [on-type : Expr]
  [on-pattern : Expr]
  [contexts : Expr ...]) : unit
  `(ast-expr-fold-children
    ,expr
    ast-fold-seq
    unit
    ,on-expr
    ,on-type-id
    ,on-type
    ,on-pattern
    ,@contexts))

;; `ast-expr-map-children` rebuilds the node with every child replaced by its
;; hook's result, mapping children in payload order (so side effects of the
;; hooks, such as pushing new nodes, happen in that order). Negative for-owned
;; slots stay as they are.
(defmacro (ast-maybe-type-map
  [maybe-ty : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(match ,maybe-ty
    [(AstMaybeType.No) AstMaybeType.No]
    [(AstMaybeType.Some ty) (AstMaybeType.Some (,on-type ,@contexts ty))]))

(defmacro (ast-expr-list-map
  [items : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,items]
    [out (ast-expr-list-with-capacity (ast-expr-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-expr-list-len (& list)))
      (ast-expr-list-push
        (&mut out)
        (,on-expr ,@contexts (ast-expr-list-get (& list) index 0)))
      (set! index (+ index 1)))
    out))

(defmacro (ast-for-owned-slots-map
  [items : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,items]
    [out (ast-expr-list-with-capacity (ast-expr-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-expr-list-len (& list)))
      (let
        [child : i64 (ast-expr-list-get (& list) index 0)]
        (ast-expr-list-push
          (&mut out)
          (if (< child 0)
            child
            (,on-expr ,@contexts child)))
        (set! index (+ index 1))))
    out))

(defmacro (ast-let-binding-list-map
  [bindings : Expr]
  [on-expr : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,bindings]
    [out
      (ast-let-binding-list-with-capacity (ast-let-binding-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-let-binding-list-len (& list)))
      (match (ast-let-binding-list-get
        (& list)
        index
        (ast-let-binding-fallback))
        [(AstLetBinding.Binding name maybe-ty init)
          (ast-let-binding-list-push
            (&mut out)
            (AstLetBinding.Binding
              name
              (ast-maybe-type-map maybe-ty ,on-type ,@contexts)
              (,on-expr ,@contexts init)))])
      (set! index (+ index 1)))
    out))

(defmacro (ast-param-list-map
  [params : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,params]
    [out (ast-param-list-with-capacity (ast-param-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-param-list-len (& list)))
      (match (ast-param-list-get (& list) index (ast-param-fallback))
        [(AstParam.Param name ty is-comptime)
          (ast-param-list-push
            (&mut out)
            (AstParam.Param name (,on-type ,@contexts ty) is-comptime))])
      (set! index (+ index 1)))
    out))

(defmacro (ast-match-arm-list-map
  [arms : Expr]
  [on-expr : Expr]
  [on-pattern : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,arms]
    [out (ast-match-arm-list-with-capacity (ast-match-arm-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-match-arm-list-len (& list)))
      (match (ast-match-arm-list-get (& list) index (ast-match-arm-fallback))
        [(AstMatchArm.Arm pattern body)
          (ast-match-arm-list-push
            (&mut out)
            (AstMatchArm.Arm
              (,on-pattern ,@contexts pattern)
              (,on-expr ,@contexts body)))])
      (set! index (+ index 1)))
    out))

(defmacro (ast-resource-binding-list-map
  [bindings : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,bindings]
    [out
      (ast-resource-binding-list-with-capacity
        (ast-resource-binding-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-resource-binding-list-len (& list)))
      (match (ast-resource-binding-list-get
        (& list)
        index
        (ast-resource-binding-fallback))
        [(AstResourceBinding.Binding name init cleanup move-aware?)
          (ast-resource-binding-list-push
            (&mut out)
            (AstResourceBinding.Binding
              name
              (,on-expr ,@contexts init)
              (,on-expr ,@contexts cleanup)
              move-aware?))])
      (set! index (+ index 1)))
    out))

(defmacro (ast-expr-map-children
  [expr : Expr]
  [on-expr : Expr]
  [on-type-id : Expr]
  [on-type : Expr]
  [on-pattern : Expr]
  [on-literal : Expr]
  [on-bytes : Expr]
  [contexts : Expr ...]) : AstExpr
  (let
    [e : Expr on-expr]
    [ti : Expr on-type-id]
    [ty : Expr on-type]
    [p : Expr on-pattern]
    [x : ExprList contexts]
    `(match ,expr
      [(AstExpr.Literal lit) (AstExpr.Literal (,on-literal ,@x lit))]
      [(AstExpr.Var name) (AstExpr.Var name)]
      [(AstExpr.Binary op a b) (AstExpr.Binary op (,e ,@x a) (,e ,@x b))]
      [(AstExpr.Unary op a) (AstExpr.Unary op (,e ,@x a))]
      [(AstExpr.Call a items)
        (AstExpr.Call (,e ,@x a) (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.If a b d) (AstExpr.If (,e ,@x a) (,e ,@x b) (,e ,@x d))]
      [(AstExpr.Let payload)
        (match (__tl-box-place payload)
          [(AstLet.Let bindings body)
            (AstExpr.Let
              (box
                (AstLet.Let
                  (ast-let-binding-list-map bindings ,e ,ty ,@x)
                  (,e ,@x body))))])]
      [(AstExpr.Lambda payload)
        (match (__tl-box-place payload)
          [(AstLambda.Lambda params maybe-ret body)
            (AstExpr.Lambda
              (box
                (AstLambda.Lambda
                  (ast-param-list-map params ,ty ,@x)
                  (ast-maybe-type-map maybe-ret ,ty ,@x)
                  (,e ,@x body))))])]
      [(AstExpr.Tuple items) (AstExpr.Tuple (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.TupleRef a index) (AstExpr.TupleRef (,e ,@x a) index)]
      [(AstExpr.Array items) (AstExpr.Array (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.DynArray items)
        (AstExpr.DynArray (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.FixedMakeArray t a)
        (AstExpr.FixedMakeArray (,ti ,@x t) (,e ,@x a))]
      [(AstExpr.MakeArray t a) (AstExpr.MakeArray (,ti ,@x t) (,e ,@x a))]
      [(AstExpr.ArrayRef a b) (AstExpr.ArrayRef (,e ,@x a) (,e ,@x b))]
      [(AstExpr.ArraySet a b d)
        (AstExpr.ArraySet (,e ,@x a) (,e ,@x b) (,e ,@x d))]
      [(AstExpr.ArrayTake a b d)
        (AstExpr.ArrayTake (,e ,@x a) (,e ,@x b) (,e ,@x d))]
      [(AstExpr.ArrayPush a b) (AstExpr.ArrayPush (,e ,@x a) (,e ,@x b))]
      [(AstExpr.StringRef a b) (AstExpr.StringRef (,e ,@x a) (,e ,@x b))]
      [(AstExpr.While a items)
        (AstExpr.While (,e ,@x a) (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.Begin items) (AstExpr.Begin (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.Unsafe items) (AstExpr.Unsafe (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.Set name a) (AstExpr.Set name (,e ,@x a))]
      [(AstExpr.Replace a b) (AstExpr.Replace (,e ,@x a) (,e ,@x b))]
      [(AstExpr.Ann a t) (AstExpr.Ann (,e ,@x a) (,ti ,@x t))]
      [(AstExpr.Cast a t) (AstExpr.Cast (,e ,@x a) (,ti ,@x t))]
      [(AstExpr.Borrow mutable lifetime a)
        (AstExpr.Borrow mutable lifetime (,e ,@x a))]
      [(AstExpr.Match payload)
        (match (__tl-box-place payload)
          [(AstMatch.Match a arms)
            (AstExpr.Match
              (box
                (AstMatch.Match
                  (,e ,@x a)
                  (ast-match-arm-list-map arms ,e ,p ,@x))))])]
      [(AstExpr.Foreach payload)
        (match (__tl-box-place payload)
          [(AstForeach.Foreach name t a b d)
            (AstExpr.Foreach
              (box
                (AstForeach.Foreach
                  name
                  (,ty ,@x t)
                  (,e ,@x a)
                  (,e ,@x b)
                  (,e ,@x d))))]
          [(AstForeach.Foreach2 outer t0 a0 b0 inner t1 a1 b1 d)
            (AstExpr.Foreach
              (box
                (AstForeach.Foreach2
                  outer
                  (,ty ,@x t0)
                  (,e ,@x a0)
                  (,e ,@x b0)
                  inner
                  (,ty ,@x t1)
                  (,e ,@x a1)
                  (,e ,@x b1)
                  (,e ,@x d))))])]
      [(AstExpr.SpmdReduce payload)
        (match (__tl-box-place payload)
          [(AstSpmdReduce.Reduce op index t a b d f)
            (AstExpr.SpmdReduce
              (box
                (AstSpmdReduce.Reduce
                  op
                  index
                  (,ty ,@x t)
                  (,e ,@x a)
                  (,e ,@x b)
                  (,e ,@x d)
                  (,e ,@x f))))])]
      [(AstExpr.SpmdScan payload)
        (match (__tl-box-place payload)
          [(AstSpmdScan.Scan op index t a b prefix u d f g)
            (AstExpr.SpmdScan
              (box
                (AstSpmdScan.Scan
                  op
                  index
                  (,ty ,@x t)
                  (,e ,@x a)
                  (,e ,@x b)
                  prefix
                  (,ty ,@x u)
                  (,e ,@x d)
                  (,e ,@x f)
                  (,e ,@x g))))])]
      [(AstExpr.SpmdCompact payload)
        (match (__tl-box-place payload)
          [(AstSpmdCompact.Compact index t a b slot u d f g)
            (AstExpr.SpmdCompact
              (box
                (AstSpmdCompact.Compact
                  index
                  (,ty ,@x t)
                  (,e ,@x a)
                  (,e ,@x b)
                  slot
                  (,ty ,@x u)
                  (,e ,@x d)
                  (,e ,@x f)
                  (,e ,@x g))))])]
      [(AstExpr.SpmdBroadcast a b)
        (AstExpr.SpmdBroadcast (,e ,@x a) (,e ,@x b))]
      [(AstExpr.SpmdShuffle a b) (AstExpr.SpmdShuffle (,e ,@x a) (,e ,@x b))]
      [(AstExpr.SpmdProgramIndex) AstExpr.SpmdProgramIndex]
      [(AstExpr.SpmdProgramCount) AstExpr.SpmdProgramCount]
      [(AstExpr.StructGet a field) (AstExpr.StructGet (,e ,@x a) field)]
      [(AstExpr.StructSet a field b)
        (AstExpr.StructSet (,e ,@x a) field (,e ,@x b))]
      [(AstExpr.WithRegion region items)
        (AstExpr.WithRegion region (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.WithEscape a items)
        (AstExpr.WithEscape (,e ,@x a) (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.WithScratch items)
        (AstExpr.WithScratch (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.InArena a items)
        (AstExpr.InArena (,e ,@x a) (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.WithResource payload)
        (match (__tl-box-place payload)
          [(AstWithResource.WithResource bindings items)
            (AstExpr.WithResource
              (box
                (AstWithResource.WithResource
                  (ast-resource-binding-list-map bindings ,e ,@x)
                  (ast-expr-list-map items ,e ,@x))))])]
      [(AstExpr.Box a) (AstExpr.Box (,e ,@x a))]
      [(AstExpr.BoxGet a) (AstExpr.BoxGet (,e ,@x a))]
      [(AstExpr.BoxTake a) (AstExpr.BoxTake (,e ,@x a))]
      [(AstExpr.BoxSet a b) (AstExpr.BoxSet (,e ,@x a) (,e ,@x b))]
      [(AstExpr.TypeLiteral t) (AstExpr.TypeLiteral (,ti ,@x t))]
      [(AstExpr.Comptime a) (AstExpr.Comptime (,e ,@x a))]
      [(AstExpr.Quote a) (AstExpr.Quote (,e ,@x a))]
      [(AstExpr.Quasiquote a) (AstExpr.Quasiquote (,e ,@x a))]
      [(AstExpr.Unquote a) (AstExpr.Unquote (,e ,@x a))]
      [(AstExpr.UnquoteSplicing a) (AstExpr.UnquoteSplicing (,e ,@x a))]
      [(AstExpr.BracketClause items)
        (AstExpr.BracketClause (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.Try a) (AstExpr.Try (,e ,@x a))]
      [(AstExpr.Return a) (AstExpr.Return (,e ,@x a))]
      [(AstExpr.Break) AstExpr.Break]
      [(AstExpr.Continue) AstExpr.Continue]
      [(AstExpr.PtrNull t) (AstExpr.PtrNull (,ti ,@x t))]
      [(AstExpr.PtrNullCheck a) (AstExpr.PtrNullCheck (,e ,@x a))]
      [(AstExpr.PtrAddrOf a) (AstExpr.PtrAddrOf (,e ,@x a))]
      [(AstExpr.PtrRead a) (AstExpr.PtrRead (,e ,@x a))]
      [(AstExpr.PtrWrite a b) (AstExpr.PtrWrite (,e ,@x a) (,e ,@x b))]
      [(AstExpr.PtrOffset a b) (AstExpr.PtrOffset (,e ,@x a) (,e ,@x b))]
      [(AstExpr.PtrCast a t) (AstExpr.PtrCast (,e ,@x a) (,ti ,@x t))]
      [(AstExpr.PtrToInt a) (AstExpr.PtrToInt (,e ,@x a))]
      [(AstExpr.IntToPtr a t) (AstExpr.IntToPtr (,e ,@x a) (,ti ,@x t))]
      [(AstExpr.StringData a) (AstExpr.StringData (,e ,@x a))]
      [(AstExpr.StringFromBytes a b)
        (AstExpr.StringFromBytes (,e ,@x a) (,e ,@x b))]
      [(AstExpr.ArrayData a) (AstExpr.ArrayData (,e ,@x a))]
      [(AstExpr.BinaryData bytes) (AstExpr.BinaryData (,on-bytes ,@x bytes))]
      [(AstExpr.ProgramArgc) AstExpr.ProgramArgc]
      [(AstExpr.ProgramArgv) AstExpr.ProgramArgv]
      [(AstExpr.ProgramEnvp) AstExpr.ProgramEnvp]
      [(AstExpr.CpuIdEax a b) (AstExpr.CpuIdEax (,e ,@x a) (,e ,@x b))]
      [(AstExpr.CpuIdEbx a b) (AstExpr.CpuIdEbx (,e ,@x a) (,e ,@x b))]
      [(AstExpr.CpuIdEcx a b) (AstExpr.CpuIdEcx (,e ,@x a) (,e ,@x b))]
      [(AstExpr.CpuIdEdx a b) (AstExpr.CpuIdEdx (,e ,@x a) (,e ,@x b))]
      [(AstExpr.Xgetbv a) (AstExpr.Xgetbv (,e ,@x a))]
      [(AstExpr.Syscall items)
        (AstExpr.Syscall (ast-expr-list-map items ,e ,@x))]
      [(AstExpr.ForOwnedState items)
        (AstExpr.ForOwnedState (ast-for-owned-slots-map items ,e ,@x))]
      [(AstExpr.ForOwnedStep items)
        (AstExpr.ForOwnedStep (ast-for-owned-slots-map items ,e ,@x))]
      [(AstExpr.MacroExpansion a provenance name)
        (let
          [child : i64 (,e ,@x a)]
          (AstExpr.MacroExpansion
            child
            (ast-rebuilt-syntax-origin provenance a child)
            name))]
      [(AstExpr.ForeachActive lane a) (AstExpr.ForeachActive lane (,e ,@x a))]
      [(AstExpr.LaneValue a) (AstExpr.LaneValue (,e ,@x a))]
      [(AstExpr.CloneOut a b) (AstExpr.CloneOut (,e ,@x a) (,e ,@x b))])))

;; Compiled-once expression-child accessors.
(define ast-expr-child-ids-empty-storage : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (ast-expr-child-id-push! [ids : (&mut ids AstExprList)] [child : i64]) : unit
  (when (= (array-length ids.slots) 0) (set! ids.slots (__tl_make-array i64 4)))
  (ast-expr-list-push ids child))

;; Through a shared reference a `(Box T)` payload already binds as `(& T)`.
(defmacro (ast-child-box-ref [payload : Expr]) : Expr
  payload)

(define (ast-expr-ref-child-ids-into!
  [expr : (& AstExpr)]
  [out : (&mut out AstExprList)]) : unit
  (ast-expr-fold-children-via
    expr
    ast-child-box-ref
    ast-fold-seq
    unit
    ast-expr-child-id-push!
    ast-child-unit
    ast-child-unit
    ast-child-unit
    out))

(define (ast-expr-child-ids-into!
  [expr : AstExpr]
  [out : (&mut out AstExprList)]) : unit
  (ast-expr-ref-child-ids-into! (& expr) out))

(define (ast-expr-list-empty-shared) : AstExprList
  (AstExprList
    (unsafe
      (ptr-read (ptr-addr-of ast-expr-child-ids-empty-storage)))
    0))

(define (ast-expr-ref-child-ids [expr : (& AstExpr)]) : AstExprList
  (let
    [ids : AstExprList (ast-expr-list-empty-shared)]
    (ast-expr-ref-child-ids-into! expr (&mut ids))
    ids))

(define (ast-expr-child-ids [expr : AstExpr]) : AstExprList
  (ast-expr-ref-child-ids (& expr)))

(defmacro (ast-child-keep [args : Expr ...]) : Expr
  (expr-list-nth args (- (expr-list-length args) 1)))

(define (ast-expr-with-child-ids-from
  [expr : AstExpr]
  [ids : (& ids AstExprList)]
  [start : i64]) : AstExpr
  (let
    [empty : AstExprChildList (ast-expr-child-list-with-capacity 0)]
    [cur : AstChildCursor (AstChildCursor start false)]
    (ast-expr-rebuild-from! expr ids (&mut empty) (&mut cur))))

(define (ast-expr-with-child-ids [expr : AstExpr] [ids : (& ids AstExprList)]) : AstExpr
  (ast-expr-with-child-ids-from expr ids 0))

;; Source-level spelling of every `AstExpr` variant (all 87), shared by the
;; diagnostics and reports that name an expression's kind.
(define (ast-expr-kind-name [expr : (& AstExpr)]) : String
  (match expr
    [(AstExpr.Literal _) "literal"]
    [(AstExpr.Var _) "var"]
    [(AstExpr.Binary _ _ _) "binary"]
    [(AstExpr.Unary _ _) "unary"]
    [(AstExpr.Call _ _) "call"]
    [(AstExpr.If _ _ _) "if"]
    [(AstExpr.Let _) "let"]
    [(AstExpr.Lambda _) "lambda"]
    [(AstExpr.Tuple _) "tuple"]
    [(AstExpr.TupleRef _ _) "tuple-ref"]
    [(AstExpr.Array _) "array"]
    [(AstExpr.DynArray _) "dyn-array"]
    [(AstExpr.FixedMakeArray _ _) "make-array"]
    [(AstExpr.MakeArray _ _) "__tl_make-array"]
    [(AstExpr.ArrayRef _ _) "array-ref"]
    [(AstExpr.ArraySet _ _ _) "array-set!"]
    [(AstExpr.ArrayTake _ _ _) "array-take"]
    [(AstExpr.ArrayPush _ _) "__tl_array-push!"]
    [(AstExpr.StringRef _ _) "string-ref"]
    [(AstExpr.While _ _) "while"]
    [(AstExpr.Begin _) "begin"]
    [(AstExpr.Unsafe _) "unsafe"]
    [(AstExpr.Set _ _) "set!"]
    [(AstExpr.Replace _ _) "replace"]
    [(AstExpr.Ann _ _) "ann"]
    [(AstExpr.Cast _ _) "cast"]
    [(AstExpr.Borrow _ _ _) "borrow"]
    [(AstExpr.Match _) "match"]
    [(AstExpr.Foreach _) "foreach"]
    [(AstExpr.SpmdReduce _) "spmd-reduce"]
    [(AstExpr.SpmdScan _) "spmd-scan"]
    [(AstExpr.SpmdCompact _) "spmd-compact"]
    [(AstExpr.SpmdBroadcast _ _) "spmd-broadcast"]
    [(AstExpr.SpmdShuffle _ _) "spmd-shuffle"]
    [(AstExpr.SpmdProgramIndex) "program-index"]
    [(AstExpr.SpmdProgramCount) "program-count"]
    [(AstExpr.StructGet _ _) "struct-get"]
    [(AstExpr.StructSet _ _ _) "struct-set!"]
    [(AstExpr.WithRegion _ _) "with-arena"]
    [(AstExpr.WithEscape _ _) "with-escape"]
    [(AstExpr.WithScratch _) "with-scratch"]
    [(AstExpr.InArena _ _) "in-arena"]
    [(AstExpr.WithResource _) "with"]
    [(AstExpr.Box _) "box"]
    [(AstExpr.BoxGet _) "box-get"]
    [(AstExpr.BoxTake _) "box-take"]
    [(AstExpr.BoxSet _ _) "box-set"]
    [(AstExpr.TypeLiteral _) "type-literal"]
    [(AstExpr.Comptime _) "comptime"]
    [(AstExpr.Quote _) "quote"]
    [(AstExpr.Quasiquote _) "quasiquote"]
    [(AstExpr.Unquote _) "unquote"]
    [(AstExpr.UnquoteSplicing _) "unquote-splicing"]
    [(AstExpr.BracketClause _) "bracket-clause"]
    [(AstExpr.Try _) "try"]
    [(AstExpr.Return _) "return"]
    [(AstExpr.Break) "break"]
    [(AstExpr.Continue) "continue"]
    [(AstExpr.PtrNull _) "ptr-null"]
    [(AstExpr.PtrNullCheck _) "ptr-null?"]
    [(AstExpr.PtrAddrOf _) "ptr-addr-of"]
    [(AstExpr.PtrRead _) "ptr-read"]
    [(AstExpr.PtrWrite _ _) "ptr-write!"]
    [(AstExpr.PtrOffset _ _) "ptr-offset"]
    [(AstExpr.PtrCast _ _) "ptr-cast"]
    [(AstExpr.PtrToInt _) "ptr->int"]
    [(AstExpr.IntToPtr _ _) "int->ptr"]
    [(AstExpr.StringData _) "string-data"]
    [(AstExpr.StringFromBytes _ _) "string-from-bytes"]
    [(AstExpr.ArrayData _) "__tl_array-data"]
    [(AstExpr.BinaryData _) "binary-data"]
    [(AstExpr.ProgramArgc) "program-argc"]
    [(AstExpr.ProgramArgv) "program-argv"]
    [(AstExpr.ProgramEnvp) "program-envp"]
    [(AstExpr.CpuIdEax _ _) "cpuid-eax"]
    [(AstExpr.CpuIdEbx _ _) "cpuid-ebx"]
    [(AstExpr.CpuIdEcx _ _) "cpuid-ecx"]
    [(AstExpr.CpuIdEdx _ _) "cpuid-edx"]
    [(AstExpr.Xgetbv _) "xgetbv"]
    [(AstExpr.Syscall _) "syscall"]
    [(AstExpr.ForOwnedState _) "for-owned-state"]
    [(AstExpr.ForOwnedStep _) "for-owned-step"]
    [(AstExpr.MacroExpansion _ _ _) "macro-expansion"]
    [(AstExpr.ForeachActive _ _) "foreach-active"]
    [(AstExpr.LaneValue _) "lane-value"]
    [(AstExpr.CloneOut _ _) "clone-out"]))

;; Compiled-once typed child list (`ast-expr-children-into!` /
;; `ast-expr-with-children-from!`), moving children out via `replace!`.
(defenum AstExprChild
  (Expr i64)
  (TypeId i64)
  (Type AstType)
  (Pattern AstPattern))

(defstruct AstExprChildList
  (slots (__tl_dyn-array AstExprChild))
  (len i64))

(define (ast-expr-child-fallback) : AstExprChild
  (Expr -1))

(dense_list.compiler-dense-list-operations
  AstExprChild
  AstExprChildList
  ast-expr-child-list
  caller-provided-fallback
  shared-zero-capacity
  ast-expr-child-empty-storage
  len)

(define (ast-expr-child-list-set!
  [v : (&mut v AstExprChildList)]
  [i : i64]
  [x : AstExprChild]) : unit
  (when (and (>= i 0) (< i v.len)) (set! (array-ref v.slots i) x)))

(define (ast-expr-child-list-truncate!
  [v : (&mut v AstExprChildList)]
  [n : i64]) : unit
  (when (and (>= n 0) (< n v.len)) (set! v.len n)))

(defstruct AstChildCursor
  (pos i64)
  (all? bool))

(define (ast-expr-child-take-next!
  [c : (&mut c AstExprChildList)]
  [cur : (&mut cur AstChildCursor)]) : AstExprChild
  (let
    [i : i64 cur.pos]
    (set! cur.pos (+ i 1))
    (if (and (>= i 0) (< i c.len))
      (replace! (array-ref c.slots i) (AstExprChild.Expr -1))
      (ast-expr-child-fallback))))

(define (ast-expr-rebuild-expr!
  [ids : (& ids AstExprList)]
  [c : (&mut c AstExprChildList)]
  [cur : (&mut cur AstChildCursor)]
  [fb : i64]) : i64
  (if cur.all?
    (match (ast-expr-child-take-next! c cur)
      [(AstExprChild.Expr id) id]
      [_ fb])
    (let
      [i : i64 cur.pos]
      (set! cur.pos (+ i 1))
      (ast-expr-list-get ids i -1))))

(define (ast-expr-rebuild-type-id!
  [_ids : (& ids AstExprList)]
  [c : (&mut c AstExprChildList)]
  [cur : (&mut cur AstChildCursor)]
  [fb : i64]) : i64
  (if cur.all?
    (match (ast-expr-child-take-next! c cur)
      [(AstExprChild.TypeId id) id]
      [_ fb])
    fb))

(define (ast-expr-rebuild-type!
  [_ids : (& ids AstExprList)]
  [c : (&mut c AstExprChildList)]
  [cur : (&mut cur AstChildCursor)]
  [fb : AstType]) : AstType
  (if cur.all?
    (match (ast-expr-child-take-next! c cur)
      [(AstExprChild.Type ty) ty]
      [_ fb])
    fb))

(define (ast-expr-rebuild-pattern!
  [_ids : (& ids AstExprList)]
  [c : (&mut c AstExprChildList)]
  [cur : (&mut cur AstChildCursor)]
  [fb : AstPattern]) : AstPattern
  (if cur.all?
    (match (ast-expr-child-take-next! c cur)
      [(AstExprChild.Pattern pat) pat]
      [_ fb])
    fb))

(define (ast-expr-rebuild-from!
  [expr : AstExpr]
  [ids : (& ids AstExprList)]
  [children : (&mut children AstExprChildList)]
  [cur : (&mut cur AstChildCursor)]) : AstExpr
  (ast-expr-map-children
    expr
    ast-expr-rebuild-expr!
    ast-expr-rebuild-type-id!
    ast-expr-rebuild-type!
    ast-expr-rebuild-pattern!
    ast-child-keep
    ast-child-keep
    ids
    children
    cur))

;; A copy of one node that owns its payloads: fresh child lists and boxes, and
;; clones of every type, pattern, literal and byte string, over the same child
;; ids.
(defmacro (ast-child-clone-pattern [pattern : Expr]) : Expr
  `(clone-ast-pattern (& ,pattern)))

(defmacro (ast-child-clone-literal [literal : Expr]) : Expr
  `(clone-ast-literal (& ,literal)))

(defmacro (ast-child-clone-bytes [bytes : Expr]) : Expr
  `(string.copy (& ,bytes)))

(define (ast-expr-clone-node [expr : (& AstExpr)]) : AstExpr
  (ast-expr-map-children
    (owned_view.compiler-owned-reference-shared-view expr)
    ast-child-keep
    ast-child-keep
    ast-child-keep
    ast-child-clone-pattern
    ast-child-clone-literal
    ast-child-clone-bytes))

(defmacro (ast-expr-child-push-expr! [out : Expr] [child : Expr]) : Expr
  `(ast-expr-child-list-push ,out (AstExprChild.Expr ,child)))

(defmacro (ast-expr-child-push-type-id! [out : Expr] [child : Expr]) : Expr
  `(ast-expr-child-list-push ,out (AstExprChild.TypeId ,child)))

(defmacro (ast-expr-child-push-type! [out : Expr] [child : Expr]) : Expr
  `(ast-expr-child-list-push ,out (AstExprChild.Type ,child)))

(defmacro (ast-expr-child-push-pattern! [out : Expr] [child : Expr]) : Expr
  `(ast-expr-child-list-push ,out (AstExprChild.Pattern ,child)))

(define (ast-expr-children-into!
  [expr : AstExpr]
  [out : (&mut out AstExprChildList)]) : unit
  (ast-expr-for-each-child
    expr
    ast-expr-child-push-expr!
    ast-expr-child-push-type-id!
    ast-expr-child-push-type!
    ast-expr-child-push-pattern!
    out))

(define (ast-expr-children [expr : AstExpr]) : AstExprChildList
  (let
    [children : AstExprChildList (ast-expr-child-list-with-capacity 0)]
    (ast-expr-children-into! expr (&mut children))
    children))

(define (ast-expr-with-children-from!
  [expr : AstExpr]
  [children : (&mut children AstExprChildList)]
  [start : i64]) : AstExpr
  (let
    [empty : AstExprList (ast-expr-list-empty-shared)]
    [cur : AstChildCursor (AstChildCursor start true)]
    (ast-expr-rebuild-from! expr (& empty) children (&mut cur))))

;; `ast-expr-children-eq?` is structural equality of two nodes: the same
;; variant, equal scalar payloads, and children equal pairwise by the hooks,
;; which receive both children (`on-literal` compares literals). It is pure:
;; the order of the comparisons only decides how early it answers false.
(define (ast-borrow-lifetime-id-eq? [a : i64] [b : i64]) : bool
  (if (< a 0)
    (< b 0)
    (= a b)))

(defmacro (ast-maybe-type-eq?
  [left : Expr]
  [right : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(match ,left
    [(AstMaybeType.No)
      (match ,right
        [(AstMaybeType.No) true]
        [_ false])]
    [(AstMaybeType.Some a)
      (match ,right
        [(AstMaybeType.Some b) (,on-type ,@contexts (& a) (& b))]
        [_ false])]))

(defmacro (ast-expr-list-eq?
  [left : Expr]
  [right : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [a ,left]
    [b ,right]
    [same : bool (= (ast-expr-list-len (& a)) (ast-expr-list-len (& b)))]
    [index : i64 0]
    (while (and same (< index (ast-expr-list-len (& a))))
      (set!
        same
        (,on-expr
          ,@contexts
          (ast-expr-list-get (& a) index 0)
          (ast-expr-list-get (& b) index 0)))
      (set! index (+ index 1)))
    same))

(defmacro (ast-for-owned-slots-eq?
  [left : Expr]
  [right : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [a ,left]
    [b ,right]
    [same : bool (= (ast-expr-list-len (& a)) (ast-expr-list-len (& b)))]
    [index : i64 0]
    (while (and same (< index (ast-expr-list-len (& a))))
      (let
        [a-slot : i64 (ast-expr-list-get (& a) index 0)]
        [b-slot : i64 (ast-expr-list-get (& b) index 0)]
        (set!
          same
          (if (< a-slot 0)
            (< b-slot 0)
            (and (>= b-slot 0) (,on-expr ,@contexts a-slot b-slot))))
        (set! index (+ index 1))))
    same))

(defmacro (ast-let-binding-list-eq?
  [left : Expr]
  [right : Expr]
  [on-expr : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [a ,left]
    [b ,right]
    [same : bool
      (= (ast-let-binding-list-len (& a)) (ast-let-binding-list-len (& b)))]
    [index : i64 0]
    (while (and same (< index (ast-let-binding-list-len (& a))))
      (match (ast-let-binding-list-get (& a) index (ast-let-binding-fallback))
        [(AstLetBinding.Binding a-name a-ty a-init)
          (match (ast-let-binding-list-get
            (& b)
            index
            (ast-let-binding-fallback))
            [(AstLetBinding.Binding b-name b-ty b-init)
              (set!
                same
                (and
                  (= a-name b-name)
                  (ast-maybe-type-eq? a-ty b-ty ,on-type ,@contexts)
                  (,on-expr ,@contexts a-init b-init)))])])
      (set! index (+ index 1)))
    same))

(defmacro (ast-param-list-eq?
  [left : Expr]
  [right : Expr]
  [on-type : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [a ,left]
    [b ,right]
    [same : bool (= (ast-param-list-len (& a)) (ast-param-list-len (& b)))]
    [index : i64 0]
    (while (and same (< index (ast-param-list-len (& a))))
      (match (ast-param-list-get (& a) index (ast-param-fallback))
        [(AstParam.Param a-name a-ty a-comptime)
          (match (ast-param-list-get (& b) index (ast-param-fallback))
            [(AstParam.Param b-name b-ty b-comptime)
              (set!
                same
                (and
                  (= a-name b-name)
                  (,on-type ,@contexts (& a-ty) (& b-ty))
                  (= a-comptime b-comptime)))])])
      (set! index (+ index 1)))
    same))

(defmacro (ast-match-arm-list-eq?
  [left : Expr]
  [right : Expr]
  [on-expr : Expr]
  [on-pattern : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [a ,left]
    [b ,right]
    [same : bool
      (= (ast-match-arm-list-len (& a)) (ast-match-arm-list-len (& b)))]
    [index : i64 0]
    (while (and same (< index (ast-match-arm-list-len (& a))))
      (match (ast-match-arm-list-get (& a) index (ast-match-arm-fallback))
        [(AstMatchArm.Arm a-pattern a-body)
          (match (ast-match-arm-list-get (& b) index (ast-match-arm-fallback))
            [(AstMatchArm.Arm b-pattern b-body)
              (set!
                same
                (and
                  (,on-pattern ,@contexts (& a-pattern) (& b-pattern))
                  (,on-expr ,@contexts a-body b-body)))])])
      (set! index (+ index 1)))
    same))

(defmacro (ast-resource-binding-list-eq?
  [left : Expr]
  [right : Expr]
  [on-expr : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [a ,left]
    [b ,right]
    [same : bool
      (=
        (ast-resource-binding-list-len (& a))
        (ast-resource-binding-list-len (& b)))]
    [index : i64 0]
    (while (and same (< index (ast-resource-binding-list-len (& a))))
      (match (ast-resource-binding-list-get
        (& a)
        index
        (ast-resource-binding-fallback))
        [(AstResourceBinding.Binding a-name a-init a-cleanup a-move-aware?)
          (match (ast-resource-binding-list-get
            (& b)
            index
            (ast-resource-binding-fallback))
            [(AstResourceBinding.Binding b-name b-init b-cleanup b-move-aware?)
              (set!
                same
                (and
                  (= a-name b-name)
                  (= a-move-aware? b-move-aware?)
                  (,on-expr ,@contexts a-init b-init)
                  (,on-expr ,@contexts a-cleanup b-cleanup)))])])
      (set! index (+ index 1)))
    same))

(defmacro (ast-expr-children-eq?
  [left : Expr]
  [right : Expr]
  [on-expr : Expr]
  [on-type-id : Expr]
  [on-type : Expr]
  [on-pattern : Expr]
  [on-literal : Expr]
  [contexts : Expr ...]) : bool
  (let
    [r : Expr right]
    [e : Expr on-expr]
    [ti : Expr on-type-id]
    [ty : Expr on-type]
    [x : ExprList contexts]
    `(match ,left
      [(AstExpr.Literal a0)
        (match ,r
          [(AstExpr.Literal b0) (,on-literal ,@x (& a0) (& b0))]
          [_ false])]
      [(AstExpr.Var a0)
        (match ,r
          [(AstExpr.Var b0) (= a0 b0)]
          [_ false])]
      [(AstExpr.Binary op0 a0 a1)
        (match ,r
          [(AstExpr.Binary op1 b0 b1)
            (and (= op0 op1) (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.Unary op0 a0)
        (match ,r
          [(AstExpr.Unary op1 b0) (and (= op0 op1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.Call a0 as)
        (match ,r
          [(AstExpr.Call b0 bs)
            (and (,e ,@x a0 b0) (ast-expr-list-eq? as bs ,e ,@x))]
          [_ false])]
      [(AstExpr.If a0 a1 a2)
        (match ,r
          [(AstExpr.If b0 b1 b2)
            (and (,e ,@x a0 b0) (,e ,@x a1 b1) (,e ,@x a2 b2))]
          [_ false])]
      [(AstExpr.Let a-payload)
        (match (__tl-box-place a-payload)
          [(AstLet.Let as a0)
            (match ,r
              [(AstExpr.Let b-payload)
                (match (__tl-box-place b-payload)
                  [(AstLet.Let bs b0)
                    (and
                      (ast-let-binding-list-eq? as bs ,e ,ty ,@x)
                      (,e ,@x a0 b0))])]
              [_ false])])]
      [(AstExpr.Lambda a-payload)
        (match (__tl-box-place a-payload)
          [(AstLambda.Lambda as a-ret a0)
            (match ,r
              [(AstExpr.Lambda b-payload)
                (match (__tl-box-place b-payload)
                  [(AstLambda.Lambda bs b-ret b0)
                    (and
                      (ast-param-list-eq? as bs ,ty ,@x)
                      (ast-maybe-type-eq? a-ret b-ret ,ty ,@x)
                      (,e ,@x a0 b0))])]
              [_ false])])]
      [(AstExpr.Tuple as)
        (match ,r
          [(AstExpr.Tuple bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.TupleRef a0 i0)
        (match ,r
          [(AstExpr.TupleRef b0 i1) (and (= i0 i1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.Array as)
        (match ,r
          [(AstExpr.Array bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.DynArray as)
        (match ,r
          [(AstExpr.DynArray bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.FixedMakeArray t0 a0)
        (match ,r
          [(AstExpr.FixedMakeArray t1 b0) (and (,ti ,@x t0 t1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.MakeArray t0 a0)
        (match ,r
          [(AstExpr.MakeArray t1 b0) (and (,ti ,@x t0 t1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.ArrayRef a0 a1)
        (match ,r
          [(AstExpr.ArrayRef b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.ArraySet a0 a1 a2)
        (match ,r
          [(AstExpr.ArraySet b0 b1 b2)
            (and (,e ,@x a0 b0) (,e ,@x a1 b1) (,e ,@x a2 b2))]
          [_ false])]
      [(AstExpr.ArrayTake a0 a1 a2)
        (match ,r
          [(AstExpr.ArrayTake b0 b1 b2)
            (and (,e ,@x a0 b0) (,e ,@x a1 b1) (,e ,@x a2 b2))]
          [_ false])]
      [(AstExpr.ArrayPush a0 a1)
        (match ,r
          [(AstExpr.ArrayPush b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.StringRef a0 a1)
        (match ,r
          [(AstExpr.StringRef b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.While a0 as)
        (match ,r
          [(AstExpr.While b0 bs)
            (and (,e ,@x a0 b0) (ast-expr-list-eq? as bs ,e ,@x))]
          [_ false])]
      [(AstExpr.Begin as)
        (match ,r
          [(AstExpr.Begin bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.Unsafe as)
        (match ,r
          [(AstExpr.Unsafe bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.Set n0 a0)
        (match ,r
          [(AstExpr.Set n1 b0) (and (= n0 n1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.Replace a0 a1)
        (match ,r
          [(AstExpr.Replace b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.Ann a0 t0)
        (match ,r
          [(AstExpr.Ann b0 t1) (and (,e ,@x a0 b0) (,ti ,@x t0 t1))]
          [_ false])]
      [(AstExpr.Cast a0 t0)
        (match ,r
          [(AstExpr.Cast b0 t1) (and (,e ,@x a0 b0) (,ti ,@x t0 t1))]
          [_ false])]
      [(AstExpr.Borrow m0 l0 a0)
        (match ,r
          [(AstExpr.Borrow m1 l1 b0)
            (and (= m0 m1) (ast-borrow-lifetime-id-eq? l0 l1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.Match a-payload)
        (match (__tl-box-place a-payload)
          [(AstMatch.Match a0 as)
            (match ,r
              [(AstExpr.Match b-payload)
                (match (__tl-box-place b-payload)
                  [(AstMatch.Match b0 bs)
                    (and
                      (,e ,@x a0 b0)
                      (ast-match-arm-list-eq? as bs ,e ,on-pattern ,@x))])]
              [_ false])])]
      [(AstExpr.Foreach a-payload)
        (match (__tl-box-place a-payload)
          [(AstForeach.Foreach n0 t0 a0 a1 a2)
            (match ,r
              [(AstExpr.Foreach b-payload)
                (match (__tl-box-place b-payload)
                  [(AstForeach.Foreach n1 t1 b0 b1 b2)
                    (and
                      (= n0 n1)
                      (,ty ,@x (& t0) (& t1))
                      (,e ,@x a0 b0)
                      (,e ,@x a1 b1)
                      (,e ,@x a2 b2))]
                  [_ false])]
              [_ false])]
          [(AstForeach.Foreach2 m0 u0 a0 a1 n0 v0 a2 a3 a4)
            (match ,r
              [(AstExpr.Foreach b-payload)
                (match (__tl-box-place b-payload)
                  [(AstForeach.Foreach2 m1 u1 b0 b1 n1 v1 b2 b3 b4)
                    (and
                      (= m0 m1)
                      (= n0 n1)
                      (,ty ,@x (& u0) (& u1))
                      (,ty ,@x (& v0) (& v1))
                      (,e ,@x a0 b0)
                      (,e ,@x a1 b1)
                      (,e ,@x a2 b2)
                      (,e ,@x a3 b3)
                      (,e ,@x a4 b4))]
                  [_ false])]
              [_ false])])]
      [(AstExpr.SpmdReduce a-payload)
        (match (__tl-box-place a-payload)
          [(AstSpmdReduce.Reduce op0 n0 t0 a0 a1 a2 a3)
            (match ,r
              [(AstExpr.SpmdReduce b-payload)
                (match (__tl-box-place b-payload)
                  [(AstSpmdReduce.Reduce op1 n1 t1 b0 b1 b2 b3)
                    (and
                      (= op0 op1)
                      (= n0 n1)
                      (,ty ,@x (& t0) (& t1))
                      (,e ,@x a0 b0)
                      (,e ,@x a1 b1)
                      (,e ,@x a2 b2)
                      (,e ,@x a3 b3))])]
              [_ false])])]
      [(AstExpr.SpmdScan a-payload)
        (match (__tl-box-place a-payload)
          [(AstSpmdScan.Scan op0 n0 t0 a0 a1 p0 u0 a2 a3 a4)
            (match ,r
              [(AstExpr.SpmdScan b-payload)
                (match (__tl-box-place b-payload)
                  [(AstSpmdScan.Scan op1 n1 t1 b0 b1 p1 u1 b2 b3 b4)
                    (and
                      (= op0 op1)
                      (= n0 n1)
                      (,ty ,@x (& t0) (& t1))
                      (,e ,@x a0 b0)
                      (,e ,@x a1 b1)
                      (= p0 p1)
                      (,ty ,@x (& u0) (& u1))
                      (,e ,@x a2 b2)
                      (,e ,@x a3 b3)
                      (,e ,@x a4 b4))])]
              [_ false])])]
      [(AstExpr.SpmdCompact a-payload)
        (match (__tl-box-place a-payload)
          [(AstSpmdCompact.Compact n0 t0 a0 a1 p0 u0 a2 a3 a4)
            (match ,r
              [(AstExpr.SpmdCompact b-payload)
                (match (__tl-box-place b-payload)
                  [(AstSpmdCompact.Compact n1 t1 b0 b1 p1 u1 b2 b3 b4)
                    (and
                      (= n0 n1)
                      (,ty ,@x (& t0) (& t1))
                      (,e ,@x a0 b0)
                      (,e ,@x a1 b1)
                      (= p0 p1)
                      (,ty ,@x (& u0) (& u1))
                      (,e ,@x a2 b2)
                      (,e ,@x a3 b3)
                      (,e ,@x a4 b4))])]
              [_ false])])]
      [(AstExpr.SpmdBroadcast a0 a1)
        (match ,r
          [(AstExpr.SpmdBroadcast b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.SpmdShuffle a0 a1)
        (match ,r
          [(AstExpr.SpmdShuffle b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.SpmdProgramIndex)
        (match ,r
          [(AstExpr.SpmdProgramIndex) true]
          [_ false])]
      [(AstExpr.SpmdProgramCount)
        (match ,r
          [(AstExpr.SpmdProgramCount) true]
          [_ false])]
      [(AstExpr.StructGet a0 f0)
        (match ,r
          [(AstExpr.StructGet b0 f1) (and (= f0 f1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.StructSet a0 f0 a1)
        (match ,r
          [(AstExpr.StructSet b0 f1 b1)
            (and (= f0 f1) (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.WithRegion n0 as)
        (match ,r
          [(AstExpr.WithRegion n1 bs)
            (and (= n0 n1) (ast-expr-list-eq? as bs ,e ,@x))]
          [_ false])]
      [(AstExpr.WithEscape a0 as)
        (match ,r
          [(AstExpr.WithEscape b0 bs)
            (and (,e ,@x a0 b0) (ast-expr-list-eq? as bs ,e ,@x))]
          [_ false])]
      [(AstExpr.WithScratch as)
        (match ,r
          [(AstExpr.WithScratch bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.InArena a0 as)
        (match ,r
          [(AstExpr.InArena b0 bs)
            (and (,e ,@x a0 b0) (ast-expr-list-eq? as bs ,e ,@x))]
          [_ false])]
      [(AstExpr.WithResource a-payload)
        (match (__tl-box-place a-payload)
          [(AstWithResource.WithResource a-bindings as)
            (match ,r
              [(AstExpr.WithResource b-payload)
                (match (__tl-box-place b-payload)
                  [(AstWithResource.WithResource b-bindings bs)
                    (and
                      (ast-resource-binding-list-eq?
                        a-bindings
                        b-bindings
                        ,e
                        ,@x)
                      (ast-expr-list-eq? as bs ,e ,@x))])]
              [_ false])])]
      [(AstExpr.Box a0)
        (match ,r
          [(AstExpr.Box b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.BoxGet a0)
        (match ,r
          [(AstExpr.BoxGet b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.BoxTake a0)
        (match ,r
          [(AstExpr.BoxTake b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.BoxSet a0 a1)
        (match ,r
          [(AstExpr.BoxSet b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.TypeLiteral t0)
        (match ,r
          [(AstExpr.TypeLiteral t1) (,ti ,@x t0 t1)]
          [_ false])]
      [(AstExpr.Comptime a0)
        (match ,r
          [(AstExpr.Comptime b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.Quote a0)
        (match ,r
          [(AstExpr.Quote b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.Quasiquote a0)
        (match ,r
          [(AstExpr.Quasiquote b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.Unquote a0)
        (match ,r
          [(AstExpr.Unquote b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.UnquoteSplicing a0)
        (match ,r
          [(AstExpr.UnquoteSplicing b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.BracketClause as)
        (match ,r
          [(AstExpr.BracketClause bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.Try a0)
        (match ,r
          [(AstExpr.Try b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.Return a0)
        (match ,r
          [(AstExpr.Return b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.Break)
        (match ,r
          [(AstExpr.Break) true]
          [_ false])]
      [(AstExpr.Continue)
        (match ,r
          [(AstExpr.Continue) true]
          [_ false])]
      [(AstExpr.PtrNull t0)
        (match ,r
          [(AstExpr.PtrNull t1) (,ti ,@x t0 t1)]
          [_ false])]
      [(AstExpr.PtrNullCheck a0)
        (match ,r
          [(AstExpr.PtrNullCheck b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.PtrAddrOf a0)
        (match ,r
          [(AstExpr.PtrAddrOf b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.PtrRead a0)
        (match ,r
          [(AstExpr.PtrRead b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.PtrWrite a0 a1)
        (match ,r
          [(AstExpr.PtrWrite b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.PtrOffset a0 a1)
        (match ,r
          [(AstExpr.PtrOffset b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.PtrCast a0 t0)
        (match ,r
          [(AstExpr.PtrCast b0 t1) (and (,e ,@x a0 b0) (,ti ,@x t0 t1))]
          [_ false])]
      [(AstExpr.PtrToInt a0)
        (match ,r
          [(AstExpr.PtrToInt b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.IntToPtr a0 t0)
        (match ,r
          [(AstExpr.IntToPtr b0 t1) (and (,e ,@x a0 b0) (,ti ,@x t0 t1))]
          [_ false])]
      [(AstExpr.StringData a0)
        (match ,r
          [(AstExpr.StringData b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.StringFromBytes a0 a1)
        (match ,r
          [(AstExpr.StringFromBytes b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.ArrayData a0)
        (match ,r
          [(AstExpr.ArrayData b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.BinaryData a0)
        (match ,r
          [(AstExpr.BinaryData b0) (string.eq a0 b0)]
          [_ false])]
      [(AstExpr.ProgramArgc)
        (match ,r
          [(AstExpr.ProgramArgc) true]
          [_ false])]
      [(AstExpr.ProgramArgv)
        (match ,r
          [(AstExpr.ProgramArgv) true]
          [_ false])]
      [(AstExpr.ProgramEnvp)
        (match ,r
          [(AstExpr.ProgramEnvp) true]
          [_ false])]
      [(AstExpr.CpuIdEax a0 a1)
        (match ,r
          [(AstExpr.CpuIdEax b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.CpuIdEbx a0 a1)
        (match ,r
          [(AstExpr.CpuIdEbx b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.CpuIdEcx a0 a1)
        (match ,r
          [(AstExpr.CpuIdEcx b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.CpuIdEdx a0 a1)
        (match ,r
          [(AstExpr.CpuIdEdx b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])]
      [(AstExpr.Xgetbv a0)
        (match ,r
          [(AstExpr.Xgetbv b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.Syscall as)
        (match ,r
          [(AstExpr.Syscall bs) (ast-expr-list-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.ForOwnedState as)
        (match ,r
          [(AstExpr.ForOwnedState bs) (ast-for-owned-slots-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.ForOwnedStep as)
        (match ,r
          [(AstExpr.ForOwnedStep bs) (ast-for-owned-slots-eq? as bs ,e ,@x)]
          [_ false])]
      [(AstExpr.MacroExpansion a0 p0 n0)
        (match ,r
          [(AstExpr.MacroExpansion b0 p1 n1)
            (and
              (,e ,@x a0 b0)
              (= n0 n1)
              (or
                (= p0 p1)
                (=
                  (ast-unchecked-syntax-origin p0)
                  (ast-unchecked-syntax-origin p1))))]
          [_ false])]
      [(AstExpr.ForeachActive n0 a0)
        (match ,r
          [(AstExpr.ForeachActive n1 b0) (and (= n0 n1) (,e ,@x a0 b0))]
          [_ false])]
      [(AstExpr.LaneValue a0)
        (match ,r
          [(AstExpr.LaneValue b0) (,e ,@x a0 b0)]
          [_ false])]
      [(AstExpr.CloneOut a0 a1)
        (match ,r
          [(AstExpr.CloneOut b0 b1) (and (,e ,@x a0 b0) (,e ,@x a1 b1))]
          [_ false])])))

(define (ast-expr-for-owned? [expr : (& expr AstExpr)]) : bool
  (match expr
    [(or (ForOwnedState _) (ForOwnedStep _)) true]
    [_ false]))

;; --- AstType child schema ---
;; The child type ids of each AstType variant, in payload order: Func's
;; argument ids and then its result id, Tuple's element ids, and the single
;; element, inner or signature id of the other composite variants. Nominal
;; names, lifetimes, regions, array lengths and C-function modes are not
;; children. Like the AstExpr schema, each macro expands to a direct match over
;; every variant with no wildcard arm and calls a pass-owned hook with the
;; context expressions first and the child id last. Func and Tuple children sit
;; in a list of the type pool whose segment bases `bases` names.
(defmacro (ast-type-id-list-fold
  [ids : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,ids]
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-type-list-len (& list)))
      (set!
        acc
        (,combine
          acc
          (,on-type-id
            ,@contexts
            (ast-type-list-get (& list) index (ast-type-id-fallback)))))
      (set! index (+ index 1)))
    acc))

;; `ast-type-id-list-fold` / `-map` walk a builder `AstTypeList` of type ids.
(defmacro (ast-type-id-list-map
  [ids : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list ,ids]
    [out (ast-type-list-with-capacity (ast-type-list-len (& list)))]
    [index : i64 0]
    (while (< index (ast-type-list-len (& list)))
      (ast-type-list-push
        (&mut out)
        (,on-type-id
          ,@contexts
          (ast-type-list-get (& list) index (ast-type-id-fallback))))
      (set! index (+ index 1)))
    out))

(defmacro (ast-type-store-list-fold
  [bases : Expr]
  [ids : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list-bases : i64 ,bases]
    [list : i64 ,ids]
    [acc ,seed]
    [index : i64 0]
    (while (< index (ast-type-list-store-len list-bases list))
      (set!
        acc
        (,combine
          acc
          (,on-type-id
            ,@contexts
            (ast-type-list-store-get list-bases list index))))
      (set! index (+ index 1)))
    acc))

(defmacro (ast-type-fold-children
  [ty : Expr]
  [bases : Expr]
  [combine : Expr]
  [seed : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : Expr
  (let
    [c : Expr combine]
    [s : Expr seed]
    [b : Expr bases]
    [t : Expr on-type-id]
    [x : ExprList contexts]
    `(match ,ty
      [(or (AstType.I64) (AstType.I32) (AstType.I16) (AstType.I8) (AstType.U64)
           (AstType.U32) (AstType.U16) (AstType.U8) (AstType.F64) (AstType.F32)
           (AstType.Bool) (AstType.Char) (AstType.String) (AstType.Str)
           (AstType.Bytes) (AstType.Unit) (AstType.Never) (AstType.Expr)
           (AstType.ExprList))
        ,s]
      [(AstType.Func args ret)
        (,c (ast-type-store-list-fold ,b args ,c ,s ,t ,@x) (,t ,@x ret))]
      [(AstType.Tuple elems) (ast-type-store-list-fold ,b elems ,c ,s ,t ,@x)]
      [(AstType.Array elem _) (,c ,s (,t ,@x elem))]
      [(or (AstType.DynArray elem) (AstType.Box elem)) (,c ,s (,t ,@x elem))]
      [(or (AstType.Region _ inner) (AstType.Ref _ inner)
           (AstType.MutRef _ inner))
        (,c ,s (,t ,@x inner))]
      [(or (AstType.Enum _) (AstType.EnumArgs _ _) (AstType.Struct _)
           (AstType.StructArgs _ _) (AstType.Var _) (AstType.VarArgs _ _))
        ,s]
      [(or (AstType.Ptr elem) (AstType.MutPtr elem) (AstType.Slice elem))
        (,c ,s (,t ,@x elem))]
      [(AstType.CFunc signature _) (,c ,s (,t ,@x signature))]
      [(AstType.Invalidate _ inner) (,c ,s (,t ,@x inner))])))

(defmacro (ast-type-for-each-child
  [ty : Expr]
  [bases : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : unit
  `(ast-type-fold-children ,ty ,bases ast-fold-seq unit ,on-type-id ,@contexts))

;; `ast-type-map-children` rebuilds the node with each child id replaced by its
;; hook's result, in payload order, and keeps the lifetime list ids. A Func or
;; Tuple list is read from the pool whose segment bases are `bases` and the
;; mapped list is interned into the pool of cursor `cell`, which must be the
;; pool the rebuilt node is pushed into. An unchanged list of the same pool
;; keeps its id.
(defmacro (ast-type-store-list-map
  [bases : Expr]
  [cell : Expr]
  [ids : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list-bases : i64 ,bases]
    [list-cell : u64 ,cell]
    [list : i64 ,ids]
    [len : i64 (ast-type-list-store-len list-bases list)]
    [out : (__tl_dyn-array i64) (ast-id-slots-with-capacity len)]
    [changed : bool
      (not
        (=
          (unsafe
            (deref (ast-type-pool-cursor-ptr list-cell)).segment-bases)
          list-bases))]
    [index : i64 0]
    (while (< index len)
      (let
        [item : i64 (ast-type-list-store-get list-bases list index)]
        [mapped : i64 (,on-type-id ,@contexts item)]
        (set! (array-ref out index) mapped)
        (when (not (= mapped item)) (set! changed true)))
      (set! index (+ index 1)))
    (if changed
      (ast-type-pool-list-intern! list-cell (& out) len)
      list)))

(defmacro (ast-type-map-children
  [ty : Expr]
  [bases : Expr]
  [cell : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : AstType
  (let
    [b : Expr bases]
    [k : Expr cell]
    [t : Expr on-type-id]
    [x : ExprList contexts]
    `(match ,ty
      [(AstType.I64) (AstType.I64)]
      [(AstType.I32) (AstType.I32)]
      [(AstType.I16) (AstType.I16)]
      [(AstType.I8) (AstType.I8)]
      [(AstType.U64) (AstType.U64)]
      [(AstType.U32) (AstType.U32)]
      [(AstType.U16) (AstType.U16)]
      [(AstType.U8) (AstType.U8)]
      [(AstType.F64) (AstType.F64)]
      [(AstType.F32) (AstType.F32)]
      [(AstType.Bool) (AstType.Bool)]
      [(AstType.Char) (AstType.Char)]
      [(AstType.String) (AstType.String)]
      [(AstType.Str) (AstType.Str)]
      [(AstType.Bytes) (AstType.Bytes)]
      [(AstType.Unit) (AstType.Unit)]
      [(AstType.Never) (AstType.Never)]
      [(AstType.Expr) (AstType.Expr)]
      [(AstType.ExprList) (AstType.ExprList)]
      [(AstType.Func args ret)
        (AstType.Func (ast-type-store-list-map ,b ,k args ,t ,@x) (,t ,@x ret))]
      [(AstType.Tuple elems)
        (AstType.Tuple (ast-type-store-list-map ,b ,k elems ,t ,@x))]
      [(AstType.Array elem count) (AstType.Array (,t ,@x elem) count)]
      [(AstType.DynArray elem) (AstType.DynArray (,t ,@x elem))]
      [(AstType.Box elem) (AstType.Box (,t ,@x elem))]
      [(AstType.Region name inner) (AstType.Region name (,t ,@x inner))]
      [(AstType.Ref name inner) (AstType.Ref name (,t ,@x inner))]
      [(AstType.MutRef name inner) (AstType.MutRef name (,t ,@x inner))]
      [(AstType.Enum name) (AstType.Enum name)]
      [(AstType.EnumArgs name lifetimes) (AstType.EnumArgs name lifetimes)]
      [(AstType.Struct name) (AstType.Struct name)]
      [(AstType.StructArgs name lifetimes) (AstType.StructArgs name lifetimes)]
      [(AstType.Var name) (AstType.Var name)]
      [(AstType.VarArgs name lifetimes) (AstType.VarArgs name lifetimes)]
      [(AstType.Ptr elem) (AstType.Ptr (,t ,@x elem))]
      [(AstType.MutPtr elem) (AstType.MutPtr (,t ,@x elem))]
      [(AstType.Slice elem) (AstType.Slice (,t ,@x elem))]
      [(AstType.CFunc signature mode) (AstType.CFunc (,t ,@x signature) mode)]
      [(AstType.Invalidate name inner) (AstType.Invalidate name (,t ,@x inner))])))

;; `ast-type-children-eq?` is structural equality of two nodes: the same
;; variant, equal non-child payloads, and child ids equal pairwise by the hook.
(defmacro (ast-type-store-list-eq?
  [bases : Expr]
  [left : Expr]
  [right : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : Expr
  `(let
    [list-bases : i64 ,bases]
    [a : i64 ,left]
    [b : i64 ,right]
    [len : i64 (ast-type-list-store-len list-bases a)]
    [same : bool (or (= a b) (= len (ast-type-list-store-len list-bases b)))]
    [index : i64 0]
    (while (and same (not (= a b)) (< index len))
      (set!
        same
        (,on-type-id
          ,@contexts
          (ast-type-list-store-get list-bases a index)
          (ast-type-list-store-get list-bases b index)))
      (set! index (+ index 1)))
    same))

;; Both nodes' Func and Tuple lists are read from the pool whose segment bases
;; are `bases`; equal list ids are equal lists.
(defmacro (ast-type-children-eq?
  [left : Expr]
  [right : Expr]
  [ignore-lifetimes? : Expr]
  [bases : Expr]
  [on-type-id : Expr]
  [contexts : Expr ...]) : bool
  (let
    [bb : Expr bases]
    [r : Expr right]
    [t : Expr on-type-id]
    [x : ExprList contexts]
    `(match ,left
      [(AstType.I64)
        (match ,r
          [(AstType.I64) true]
          [_ false])]
      [(AstType.I32)
        (match ,r
          [(AstType.I32) true]
          [_ false])]
      [(AstType.I16)
        (match ,r
          [(AstType.I16) true]
          [_ false])]
      [(AstType.I8)
        (match ,r
          [(AstType.I8) true]
          [_ false])]
      [(AstType.U64)
        (match ,r
          [(AstType.U64) true]
          [_ false])]
      [(AstType.U32)
        (match ,r
          [(AstType.U32) true]
          [_ false])]
      [(AstType.U16)
        (match ,r
          [(AstType.U16) true]
          [_ false])]
      [(AstType.U8)
        (match ,r
          [(AstType.U8) true]
          [_ false])]
      [(AstType.F64)
        (match ,r
          [(AstType.F64) true]
          [_ false])]
      [(AstType.F32)
        (match ,r
          [(AstType.F32) true]
          [_ false])]
      [(AstType.Bool)
        (match ,r
          [(AstType.Bool) true]
          [_ false])]
      [(AstType.Char)
        (match ,r
          [(AstType.Char) true]
          [_ false])]
      [(AstType.String)
        (match ,r
          [(AstType.String) true]
          [_ false])]
      [(AstType.Str)
        (match ,r
          [(AstType.Str) true]
          [_ false])]
      [(AstType.Bytes)
        (match ,r
          [(AstType.Bytes) true]
          [_ false])]
      [(AstType.Unit)
        (match ,r
          [(AstType.Unit) true]
          [_ false])]
      [(AstType.Never)
        (match ,r
          [(AstType.Never) true]
          [_ false])]
      [(AstType.Expr)
        (match ,r
          [(AstType.Expr) true]
          [_ false])]
      [(AstType.ExprList)
        (match ,r
          [(AstType.ExprList) true]
          [_ false])]
      [(AstType.Func a-args a-ret)
        (match ,r
          [(AstType.Func b-args b-ret)
            (and
              (ast-type-store-list-eq? ,bb a-args b-args ,t ,@x)
              (,t ,@x a-ret b-ret))]
          [_ false])]
      [(AstType.Tuple a-elems)
        (match ,r
          [(AstType.Tuple b-elems)
            (ast-type-store-list-eq? ,bb a-elems b-elems ,t ,@x)]
          [_ false])]
      [(AstType.Array a-elem a-count)
        (match ,r
          [(AstType.Array b-elem b-count)
            (and (= a-count b-count) (,t ,@x a-elem b-elem))]
          [_ false])]
      [(AstType.DynArray a-elem)
        (match ,r
          [(AstType.DynArray b-elem) (,t ,@x a-elem b-elem)]
          [_ false])]
      [(AstType.Box a-elem)
        (match ,r
          [(AstType.Box b-elem) (,t ,@x a-elem b-elem)]
          [_ false])]
      [(AstType.Region a-name a-inner)
        (match ,r
          [(AstType.Region b-name b-inner)
            (and (= a-name b-name) (,t ,@x a-inner b-inner))]
          [_ false])]
      [(AstType.Ref a-name a-inner)
        (match ,r
          [(AstType.Ref b-name b-inner)
            (and
              (or ,ignore-lifetimes? (= a-name b-name))
              (,t ,@x a-inner b-inner))]
          [_ false])]
      [(AstType.MutRef a-name a-inner)
        (match ,r
          [(AstType.MutRef b-name b-inner)
            (and
              (or ,ignore-lifetimes? (= a-name b-name))
              (,t ,@x a-inner b-inner))]
          [_ false])]
      [(AstType.Enum a-name)
        (match ,r
          [(AstType.Enum b-name) (= a-name b-name)]
          [_ false])]
      [(AstType.EnumArgs a-name a-lifetimes)
        (match ,r
          [(AstType.EnumArgs b-name b-lifetimes)
            (and (= a-name b-name) (= a-lifetimes b-lifetimes))]
          [_ false])]
      [(AstType.Struct a-name)
        (match ,r
          [(AstType.Struct b-name) (= a-name b-name)]
          [_ false])]
      [(AstType.StructArgs a-name a-lifetimes)
        (match ,r
          [(AstType.StructArgs b-name b-lifetimes)
            (and (= a-name b-name) (= a-lifetimes b-lifetimes))]
          [_ false])]
      [(AstType.Var a-name)
        (match ,r
          [(AstType.Var b-name) (= a-name b-name)]
          [_ false])]
      [(AstType.VarArgs a-name a-lifetimes)
        (match ,r
          [(AstType.VarArgs b-name b-lifetimes)
            (and (= a-name b-name) (= a-lifetimes b-lifetimes))]
          [_ false])]
      [(AstType.Ptr a-elem)
        (match ,r
          [(AstType.Ptr b-elem) (,t ,@x a-elem b-elem)]
          [_ false])]
      [(AstType.MutPtr a-elem)
        (match ,r
          [(AstType.MutPtr b-elem) (,t ,@x a-elem b-elem)]
          [_ false])]
      [(AstType.Slice a-elem)
        (match ,r
          [(AstType.Slice b-elem) (,t ,@x a-elem b-elem)]
          [_ false])]
      [(AstType.CFunc a-signature a-mode)
        (match ,r
          [(AstType.CFunc b-signature b-mode)
            (and
              (ast-c-function-mode-eq? a-mode b-mode)
              (,t ,@x a-signature b-signature))]
          [_ false])]
      [(AstType.Invalidate a-name a-inner)
        (match ,r
          [(AstType.Invalidate b-name b-inner)
            (and (= a-name b-name) (,t ,@x a-inner b-inner))]
          [_ false])])))

;; Hooks: child ids compare equal as ids (hash-consed pools), or by structure
;; through the installed reader or a hoisted segment-bases token.
(defmacro (ast-type-id-same? [a : Expr] [b : Expr]) : Expr
  `(= ,a ,b))

(defmacro (ast-type-installed-ids-eq? [a : Expr] [b : Expr]) : Expr
  `(ast-type-eq?
    (ast-node-pool-reader-type-get ,a)
    (ast-node-pool-reader-type-get ,b)))

(defmacro (ast-type-seg-ids-eq? [seg-bases : Expr] [a : Expr] [b : Expr]) : Expr
  `(or
    (= ,a ,b)
    (ast-type-eq-with-seg-bases?
      ,seg-bases
      (ast-type-segment-bases-get ,seg-bases ,a)
      (ast-type-segment-bases-get ,seg-bases ,b))))

(define (ast-expr-for-owned-state
  [source-name : i64]
  [index-name : i64]
  [source : i64]
  [body : i64]) : i64
  (ast-node-push
    (ForOwnedState
      (ast-for-owned-state-payload source-name index-name source body))))

(define (ast-expr-for-owned-step
  [source-name : i64]
  [index-name : i64]
  [binding-name : i64]
  [expected-type : i64]
  [done-name : i64]
  [body : i64]) : i64
  (ast-node-push
    (ForOwnedStep
      (ast-for-owned-step-payload
        source-name
        index-name
        binding-name
        expected-type
        done-name
        body))))

(define (ast-expr-set-id [name : i64] [value : i64]) : i64
  (ast-node-push (Set name value)))

(define (ast-expr-ann-id [expr : i64] [ty-id : i64]) : i64
  (ast-node-push (Ann expr ty-id)))

(define (ast-expr-cast [expr : i64] [ty : (& AstType)]) : i64
  (ast-node-push (Cast expr (ty-node-push ty))))

(define (ast-expr-match [scrutinee : i64] [arms : AstMatchArmList]) : i64
  (ast-node-push (Match (box (AstMatch.Match scrutinee arms)))))

(define (ast-expr-foreach-id
  [name : i64]
  [index-ty : AstType]
  [start : i64]
  [end : i64]
  [body : i64]) : i64
  (ast-node-push
    (Foreach (box (AstForeach.Foreach name index-ty start end body)))))

(define (ast-expr-foreach2-id
  [outer : i64]
  [outer-ty : AstType]
  [outer-start : i64]
  [outer-end : i64]
  [inner : i64]
  [inner-ty : AstType]
  [inner-start : i64]
  [inner-end : i64]
  [body : i64]) : i64
  (ast-node-push
    (Foreach
      (box
        (Foreach2
          outer
          outer-ty
          outer-start
          outer-end
          inner
          inner-ty
          inner-start
          inner-end
          body)))))

(define (ast-expr-struct-get-id [target : i64] [field : i64]) : i64
  (ast-node-push (StructGet target field)))

(define (ast-expr-struct-set-id [target : i64] [field : i64] [value : i64]) : i64
  (ast-node-push (StructSet target field value)))

(define (ast-expr-unquote-set-target-field-id) : i64
  cbi.compiler-builtin-id-fix-tl_unquote_set_target)

(define (ast-expr-with-escape [escape : i64] [body : AstExprList]) : i64
  (ast-node-push (WithEscape escape body)))

(define (ast-expr-with-scratch [body : AstExprList]) : i64
  (ast-node-push (WithScratch body)))

(define (ast-expr-in-arena [arena : i64] [body : AstExprList]) : i64
  (ast-node-push (InArena arena body)))

(define (ast-expr-box [value : i64]) : i64
  (ast-node-push (Box value)))

(define (ast-expr-box-get [value : i64]) : i64
  (ast-node-push (BoxGet value)))

(define (ast-expr-return [inner : i64]) : i64
  (ast-node-push (Return inner)))

;; Show SPAN as the source view of NODE in the pool at CELL and return the row
;; that carries it. NODE keeps the view when it already shows SPAN, or when it
;; is the newest row and has no provenance of its own yet (SPAN becomes its own
;; provenance). An older NODE may already be a child elsewhere, where it must
;; keep showing what it showed, so it is copied to a fresh row that owns SPAN. A
;; NODE that already shows another span of its own is copied to a fresh row
;; whose sparse ReSpan shows SPAN; NODE's own provenance still locates errors in
;; the copy (`ast-expr-located-span`).
(define (ast-expr-node-pool-state-source-view-cell-ptr!
  [cell : (MutPtr AstExprNodePoolState)]
  [node : i64]
  [span : AstSourceSpan]) : i64
  (let
    [seg-bases : i64
      (unsafe
        (deref cell).segment-bases)]
    [span-slots : i64
      (unsafe
        (deref cell).span-slot-segment-bases)]
    [canonical-records : i64
      (unsafe
        (deref cell).canonical-span-records)]
    [respan-records : i64
      (unsafe
        (deref cell).respan-records)]
    [pool-len : i64 (ast-expr-pool-cursor-count seg-bases)]
    [node-slot : i64 (ast-expr-span-slot-get-from-bases span-slots node)]
    [shown? : bool
      (match (if (= node-slot 0)
        (ast-expr-canonical-span-from-store
          seg-bases
          span-slots
          pool-len
          canonical-records
          (ast-expr-span-table-count canonical-records)
          node)
        (ast-expr-span-from-slot
          node-slot
          canonical-records
          (ast-expr-span-table-count canonical-records)
          respan-records
          (ast-expr-span-table-count respan-records)))
        [(Some shown) (ast-source-span-eq? shown span)]
        [(No) false])]
    [own? : bool
      (ast-expr-span-slot-own? node-slot node canonical-records respan-records)]
    ;; A row showing a span through a slot it does not own (an expansion
    ;; marker's copy of its child's slot) still takes the span as its own.
    (cond
      [(and shown? (or own? (= node-slot 0))) node]
      [(and (not own?) (= node (- pool-len 1)))
        (ast-expr-attach-span! cell node span false span)
        node]
      [else
        (let
          [located : AstSourceSpan
            (match (if own?
              (ast-expr-located-span-from-store
                seg-bases
                span-slots
                pool-len
                canonical-records
                respan-records
                node)
              (AstMaybeSourceSpan.No))
              [(Some found) found]
              [(No) span])]
          [row : AstExpr (ast-expr-segment-bases-get seg-bases node)]
          [copy : i64 (ast-expr-node-pool-state-push-cell-ptr! cell (& row))]
          (ast-expr-attach-span! cell copy located own? span)
          (when
            (and own? (< node-slot 0))
            (ast-expr-respan-copy-middle!
              respan-records
              respan-records
              (- (- 0 node-slot) 1)
              true))
          copy)])))

(define (ast-expr-source-view-with-pools
  [pools : (& pools AstNodePoolContext)]
  [node : i64]
  [span : AstSourceSpan]) : i64
  (let
    [view : i64
      (ast-expr-node-pool-state-source-view-cell-ptr!
        (ast-expr-pool-cell-ptr pools.expr-pool)
        node
        span)]
    (ast-node-pool-compat-context-sync-installed!)
    view))

;; Rebuilds replay every view, including nonadjacent repetitions. A fresh
;; row can take the whole sequence without pushing intermediate copies.
(define (ast-expr-copy-source-views-cell!
  [cell : (MutPtr AstExprNodePoolState)]
  [from : i64]
  [node : i64]) : i64
  (let
    [slot : i64 (ast-expr-own-slot cell from)]
    [canonical : i64
      (unsafe
        (deref cell).canonical-span-records)]
    [respans : i64
      (unsafe
        (deref cell).respan-records)]
    (cond
      [(or (= slot 0) (= from node)) node]
      [(and
          (< slot 0)
          (=
            node
            (-
              (ast-expr-pool-cursor-count
                (unsafe
                  (deref cell).segment-bases))
              1))
          (= (ast-expr-own-slot cell node) 0))
        (let
          [index : i64 (- (- 0 slot) 1)]
          [record : AstExprReSpan (ast-expr-respan-record-get respans index)]
          (ast-expr-attach-span!
            cell
            node
            (ast-expr-respan-located-span canonical (& record))
            true
            record.span)
          (ast-expr-respan-copy-middle! respans respans index false)
          node)]
      [else
        (let
          [out : i64 node]
          (for [at (iterator.range 0 (ast-expr-slot-view-count respans slot))]
            (set!
              out
              (ast-expr-node-pool-state-source-view-cell-ptr!
                cell
                out
                (ast-expr-slot-view-at canonical respans slot at))))
          out)])))

(define (ast-expr-copy-source-views-with-pools
  [pools : (& pools AstNodePoolContext)]
  [from : i64]
  [node : i64]) : i64
  (let
    [view : i64
      (ast-expr-copy-source-views-cell!
        (ast-expr-pool-cell-ptr pools.expr-pool)
        from
        node)]
    (ast-node-pool-compat-context-sync-installed!)
    view))

(define (ast-expr-copy-source-views [from : i64] [node : i64]) : i64
  (if ast-node-pool-compat-context-explicit?
    (ast-expr-copy-source-views-with-pools
      (& (array-ref ast-node-pool-compat-context-cell 0))
      from
      node)
    (let
      [state : AstExprNodePoolState (ast-node-pool-state-capture)]
      [view : i64
        (ast-expr-copy-source-views-cell!
          (unsafe
            (int->ptr (ast-place-address state) : (MutPtr AstExprNodePoolState)))
          from
          node)]
      (set! ast-node-pool-count state.count)
      (set! ast-node-pool-storage-arena state.storage-arena)
      (set! ast-node-pool-segment-count state.segment-count)
      (ast-node-pool-active-context-capture-expr!)
      view)))

(define (ast-expr-binary-with-pools
  [pools : AstNodePoolContext]
  [op : AstBinOp]
  [left : i64]
  [right : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (& (Binary op left right))))

(define (ast-expr-unary-with-pools
  [pools : AstNodePoolContext]
  [op : AstUnOp]
  [inner : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed (& pools) (& (Unary op inner))))

(define (ast-expr-call-with-pools
  [pools : AstNodePoolContext]
  [callee : i64]
  [args : AstExprList]) : i64
  (ast-node-pool-context-expr-push-borrowed (& pools) (& (Call callee args))))

(define (ast-expr-bracket-clause-with-pools
  [pools : AstNodePoolContext]
  [items : AstExprList]) : i64
  (ast-node-pool-context-expr-push pools (BracketClause items)))

(define (ast-expr-if-with-pools
  [pools : AstNodePoolContext]
  [cond : i64]
  [then-expr : i64]
  [else-expr : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (& (If cond then-expr else-expr))))

(define (ast-expr-let-with-pools
  [pools : AstNodePoolContext]
  [bindings : AstLetBindingList]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push-cells
    (ast-pool-cell-data pools.expr-pool)
    (ast-pool-cell-data pools.type-pool)
    (& (Let (box (AstLet.Let bindings body))))))

(define (ast-expr-lambda-with-pools
  [pools : AstNodePoolContext]
  [params : AstParamList]
  [ret : AstMaybeType]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (Lambda (box (AstLambda.Lambda params ret body)))))

(define (ast-expr-tuple-ref-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [index : i64]) : i64
  (ast-node-pool-context-expr-push pools (TupleRef target index)))

(define (ast-expr-make-array-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]
  [size : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (MakeArray (ast-type-pool-cell-push! pools.type-pool elem) size)))

(define (ast-expr-fixed-make-array-with-pools
  [pools : AstNodePoolContext]
  [elem : (& AstType)]
  [size : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (FixedMakeArray (ast-type-pool-cell-push! pools.type-pool elem) size)))

(define (ast-expr-make-array-with-cells
  [expr-cell-address : u64]
  [type-cell-address : u64]
  [elem : (& AstType)]
  [size : i64]) : i64
  (ast-node-pool-context-expr-push-cells
    expr-cell-address
    type-cell-address
    (& (MakeArray (ast-type-pool-cell-push! type-cell-address elem) size))))

(define (ast-expr-fixed-make-array-with-cells
  [expr-cell-address : u64]
  [type-cell-address : u64]
  [elem : (& AstType)]
  [size : i64]) : i64
  (ast-node-pool-context-expr-push-cells
    expr-cell-address
    type-cell-address
    (& (FixedMakeArray (ast-type-pool-cell-push! type-cell-address elem) size))))

(define (ast-expr-type-literal-with-pools
  [pools : AstNodePoolContext]
  [ty : (& AstType)]) : i64
  (let
    [ty-id : i64 (ast-type-pool-cell-push! pools.type-pool ty)]
    (ast-node-pool-context-expr-push pools (TypeLiteral ty-id))))

(define (ast-expr-dyn-array-with-pools
  [pools : AstNodePoolContext]
  [items : AstExprList]) : i64
  (ast-node-pool-context-expr-push pools (DynArray items)))

(define (ast-expr-array-ref-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [index : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (& (ArrayRef target index))))

(define (ast-expr-array-set-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [index : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (ArraySet target index value)))

(define (ast-expr-array-take-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [live : i64]
  [index : i64]) : i64
  (ast-node-pool-context-expr-push pools (ArrayTake target live index)))

(define (ast-expr-replace-with-pools
  [pools : AstNodePoolContext]
  [place : i64]
  [replacement : i64]) : i64
  (ast-node-pool-context-expr-push pools (Replace place replacement)))

(define (ast-expr-array-push-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (ArrayPush target value)))

(define (ast-expr-string-ref-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [index : i64]) : i64
  (ast-node-pool-context-expr-push pools (StringRef target index)))

(define (ast-expr-while-with-pools
  [pools : AstNodePoolContext]
  [cond : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (& (While cond (ast-expr-cons body (& (ast-expr-list-new)))))))

(define (ast-expr-for-owned-state-with-pools
  [pools : AstNodePoolContext]
  [source-name : i64]
  [index-name : i64]
  [source : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (&
      (ForOwnedState
        (ast-for-owned-state-payload source-name index-name source body)))))

(define (ast-expr-for-owned-step-with-pools
  [pools : AstNodePoolContext]
  [source-name : i64]
  [index-name : i64]
  [binding-name : i64]
  [expected-type : i64]
  [done-name : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (&
      (ForOwnedStep
        (ast-for-owned-step-payload
          source-name
          index-name
          binding-name
          expected-type
          done-name
          body)))))

(define (ast-expr-set-id-with-pools
  [pools : AstNodePoolContext]
  [name : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed (& pools) (& (Set name value))))

(define (ast-expr-ann-with-pools
  [pools : AstNodePoolContext]
  [expr : i64]
  [ty : (& AstType)]) : i64
  (ast-node-pool-context-expr-push
    pools
    (Ann expr (ast-type-pool-cell-push! pools.type-pool ty))))

(define (ast-expr-cast-with-pools
  [pools : AstNodePoolContext]
  [expr : i64]
  [ty : (& AstType)]) : i64
  (ast-node-pool-context-expr-push
    pools
    (Cast expr (ast-type-pool-cell-push! pools.type-pool ty))))

(define (ast-expr-borrow-with-pools
  [pools : AstNodePoolContext]
  [mutable : bool]
  [lifetime : AstBorrowLifetime]
  [expr : i64]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (& (Borrow mutable (ast-borrow-lifetime-to-id lifetime) expr))))

(define (ast-expr-match-with-pools
  [pools : AstNodePoolContext]
  [scrutinee : i64]
  [arms : AstMatchArmList]) : i64
  (ast-node-pool-context-expr-push-borrowed
    (& pools)
    (& (Match (box (AstMatch.Match scrutinee arms))))))

(define (ast-expr-foreach-id-with-pools
  [pools : AstNodePoolContext]
  [name : i64]
  [index-ty : AstType]
  [start : i64]
  [end : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (Foreach (box (AstForeach.Foreach name index-ty start end body)))))

(define (ast-expr-foreach2-id-with-pools
  [pools : AstNodePoolContext]
  [outer : i64]
  [outer-ty : AstType]
  [outer-start : i64]
  [outer-end : i64]
  [inner : i64]
  [inner-ty : AstType]
  [inner-start : i64]
  [inner-end : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (Foreach
      (box
        (Foreach2
          outer
          outer-ty
          outer-start
          outer-end
          inner
          inner-ty
          inner-start
          inner-end
          body)))))

(define (ast-expr-spmd-reduce-id-with-pools
  [pools : AstNodePoolContext]
  [op : AstReduceOp]
  [name : i64]
  [index-ty : AstType]
  [start : i64]
  [end : i64]
  [init : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (SpmdReduce (box (Reduce op name index-ty start end init value)))))

(define (ast-expr-spmd-scan-id-with-pools
  [pools : AstNodePoolContext]
  [op : AstReduceOp]
  [index : i64]
  [index-ty : AstType]
  [start : i64]
  [end : i64]
  [prefix : i64]
  [prefix-ty : AstType]
  [init : i64]
  [value : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (SpmdScan
      (box (Scan op index index-ty start end prefix prefix-ty init value body)))))

(define (ast-expr-spmd-compact-id-with-pools
  [pools : AstNodePoolContext]
  [index : i64]
  [index-ty : AstType]
  [start : i64]
  [end : i64]
  [slot : i64]
  [slot-ty : AstType]
  [init : i64]
  [keep : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push
    pools
    (SpmdCompact
      (box (Compact index index-ty start end slot slot-ty init keep body)))))

(define (ast-expr-spmd-broadcast-with-pools
  [pools : AstNodePoolContext]
  [value : i64]
  [lane : i64]) : i64
  (ast-node-pool-context-expr-push pools (SpmdBroadcast value lane)))

(define (ast-expr-spmd-shuffle-with-pools
  [pools : AstNodePoolContext]
  [value : i64]
  [lane : i64]) : i64
  (ast-node-pool-context-expr-push pools (SpmdShuffle value lane)))

(define (ast-expr-spmd-program-index-with-pools [pools : AstNodePoolContext]) : i64
  (ast-node-pool-context-expr-push pools (SpmdProgramIndex)))

(define (ast-expr-spmd-program-count-with-pools [pools : AstNodePoolContext]) : i64
  (ast-node-pool-context-expr-push pools (SpmdProgramCount)))

(define (ast-expr-foreach-active-with-pools
  [pools : AstNodePoolContext]
  [lane : i64]
  [body : i64]) : i64
  (ast-node-pool-context-expr-push pools (ForeachActive lane body)))

(define (ast-expr-lane-value-with-pools
  [pools : AstNodePoolContext]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (LaneValue value)))

(define (ast-expr-clone-out [form : i64] [step : i64]) : i64
  (ast-node-push (CloneOut form step)))

(define (ast-expr-struct-get-id-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [field : i64]) : i64
  (ast-node-pool-context-expr-push pools (StructGet target field)))

(define (ast-expr-struct-set-id-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [field : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (StructSet target field value)))

(define (ast-expr-with-escape-with-pools
  [pools : AstNodePoolContext]
  [escape : i64]
  [body : AstExprList]) : i64
  (ast-node-pool-context-expr-push pools (WithEscape escape body)))

(define (ast-expr-with-scratch-with-pools
  [pools : AstNodePoolContext]
  [body : AstExprList]) : i64
  (ast-node-pool-context-expr-push pools (WithScratch body)))

(define (ast-expr-in-arena-with-pools
  [pools : AstNodePoolContext]
  [arena : i64]
  [body : AstExprList]) : i64
  (ast-node-pool-context-expr-push pools (InArena arena body)))

(define (ast-expr-box-with-pools [pools : AstNodePoolContext] [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (Box value)))

(define (ast-expr-box-get-with-pools [pools : AstNodePoolContext] [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (BoxGet value)))

(define (ast-expr-box-take-with-pools
  [pools : AstNodePoolContext]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (BoxTake value)))

(define (ast-expr-box-set-with-pools
  [pools : AstNodePoolContext]
  [target : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (BoxSet target value)))

(define (ast-expr-comptime-with-pools
  [pools : AstNodePoolContext]
  [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (Comptime inner)))

(define (ast-expr-quote-with-pools [pools : AstNodePoolContext] [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (Quote inner)))

(define (ast-expr-quasiquote-with-pools
  [pools : AstNodePoolContext]
  [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (Quasiquote inner)))

(define (ast-expr-unquote-with-pools [pools : AstNodePoolContext] [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (Unquote inner)))

(define (ast-expr-unquote-splicing-with-pools
  [pools : AstNodePoolContext]
  [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (UnquoteSplicing inner)))

(define (ast-expr-try-with-pools [pools : AstNodePoolContext] [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (Try inner)))

(define (ast-expr-return-with-pools [pools : AstNodePoolContext] [inner : i64]) : i64
  (ast-node-pool-context-expr-push pools (Return inner)))

(define (ast-expr-break-with-pools [pools : AstNodePoolContext]) : i64
  (ast-node-pool-context-expr-push pools (Break)))

(define (ast-expr-continue-with-pools [pools : AstNodePoolContext]) : i64
  (ast-node-pool-context-expr-push pools (Continue)))

(define (ast-expr-ptr-null-check-with-pools
  [pools : AstNodePoolContext]
  [ptr : i64]) : i64
  (ast-node-pool-context-expr-push pools (PtrNullCheck ptr)))

(define (ast-expr-ptr-addr-of-id-with-pools
  [pools : AstNodePoolContext]
  [place : i64]) : i64
  (ast-node-pool-context-expr-push pools (PtrAddrOf place)))

(define (ast-expr-ptr-read-with-pools [pools : AstNodePoolContext] [ptr : i64]) : i64
  (ast-node-pool-context-expr-push pools (PtrRead ptr)))

(define (ast-expr-ptr-write-with-pools
  [pools : AstNodePoolContext]
  [ptr : i64]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (PtrWrite ptr value)))

(define (ast-expr-ptr-offset-with-pools
  [pools : AstNodePoolContext]
  [ptr : i64]
  [offset : i64]) : i64
  (ast-node-pool-context-expr-push pools (PtrOffset ptr offset)))

(define (ast-expr-ptr-cast-with-pools
  [pools : AstNodePoolContext]
  [ptr : i64]
  [ty : (& AstType)]) : i64
  (ast-node-pool-context-expr-push
    pools
    (PtrCast ptr (ast-type-pool-cell-push! pools.type-pool ty))))

(define (ast-expr-ptr-to-int-with-pools
  [pools : AstNodePoolContext]
  [ptr : i64]) : i64
  (ast-node-pool-context-expr-push pools (PtrToInt ptr)))

(define (ast-expr-int-to-ptr-with-pools
  [pools : AstNodePoolContext]
  [value : i64]
  [ty : (& AstType)]) : i64
  (ast-node-pool-context-expr-push
    pools
    (IntToPtr value (ast-type-pool-cell-push! pools.type-pool ty))))

(define (ast-expr-string-data-with-pools
  [pools : AstNodePoolContext]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (StringData value)))

(define (ast-expr-string-from-bytes-with-pools
  [pools : AstNodePoolContext]
  [data : i64]
  [len : i64]) : i64
  (ast-node-pool-context-expr-push pools (StringFromBytes data len)))

(define (ast-expr-array-data-with-pools
  [pools : AstNodePoolContext]
  [value : i64]) : i64
  (ast-node-pool-context-expr-push pools (ArrayData value)))

(define (ast-dispatch-variant-fallback) : AstDispatchVariant
  (Variant (Scalar) 0))

(dense_list.compiler-dense-list-operations
  AstDispatchVariant
  AstDispatchVariantList
  ast-dispatch-variant-list
  caller-provided-fallback
  minimum-one
  compiler-dense-list-unused-shared-zero-storage
  len
  empty?)

(define (ast-decl-fallback) : AstDecl
  (Module cbi.compiler-builtin-id-fix-lt_ast_decl_list_fallback_gt))

;; Synthetic declaration helpers may still need a neutral source-span value;
;; this does not imply storage alongside every AstDeclList element.
(define (ast-decl-span-fallback) : AstSourceSpan
  (ast-source-span 0 0 0 0))

(define (ast-decl-list-with-capacity [capacity : i64]) : AstDeclList
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (AstDeclList (__tl_make-array AstDecl cap) 0 0 true)))

(define (ast-decl-list-new) : AstDeclList
  (ast-decl-list-with-capacity 4))

(define (ast-decl-list-len [v : (& v AstDeclList)]) : i64
  v.len)

(define (ast-decl-list-get
  [v : (& v AstDeclList)]
  [index : i64]
  [fallback : AstDecl]) : AstDecl
  (if (and (>= index 0) (< index (ast-decl-list-len v)))
    (owned_view.compiler-owned-element-view (& v.slots) (+ v.offset index))
    fallback))

(define (ast-decl-list-ref [v : (& v AstDeclList)] [index : i64]) : AstDecl
  (owned_view.compiler-owned-element-view v.slots (+ v.offset index)))

(define (ast-decl-list-ref-borrowed [v : (& v AstDeclList)] [index : i64]) : (&
    v
    AstDecl)
  (& (array-ref v.slots (+ v.offset index))))

;; Field-selective declaration readers.
;;
;; `ast-decl-list-step` emulates a cons cell over what is already a flat array
;; slice: each step copies the whole 104 B `AstDecl` row AND writes a 144 B
;; `AstDeclListStep` through the SRET pointer, to deliver values whose consumers
;; read a tag plus at most one or two ids. The readers below let a scan walk
;; `(decls, index)` and touch only the tag word, re-reading the row by value
;; only on the arm that actually consumes a payload -- where the read is an
;; inline projection, so a scalar-only arm loads the field directly instead of
;; copying the row. The list layout is unchanged and `ast-decl-list-step` stays
;; for callers that genuinely need the record.
;; Module id of a module marker at `index`, or `fallback` for any other
;; declaration. The match scrutinee is an element projection, so only the tag
;; and the id word are loaded.
(define (ast-decl-list-module-id-at
  [v : (& v AstDeclList)]
  [index : i64]
  [fallback : i64]) : i64
  (match (array-ref v.slots (+ v.offset index))
    [(Module name) name]
    [_ fallback]))

(define (ast-decl-list-copy-range
  [dst : (&mut dst (__tl_dyn-array AstDecl))]
  [src : (& src (__tl_dyn-array AstDecl))]
  [src-offset : i64]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src (+ src-offset index)))
    (ast-decl-list-copy-range dst src src-offset (+ index 1) count)))

(define (ast-decl-list-copy-to
  [dst : (&mut dst (__tl_dyn-array AstDecl))]
  [src : (& src (__tl_dyn-array AstDecl))]
  [src-offset : i64]
  [dst-offset : i64]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst (+ dst-offset index))
      (owned_view.compiler-owned-element-view src (+ src-offset index)))
    (ast-decl-list-copy-to dst src src-offset dst-offset (+ index 1) count)))

(define (ast-decl-list-grow [v : (&mut v AstDeclList)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (- (array-length v.slots) v.offset)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array AstDecl) (__tl_make-array AstDecl new-cap)]
    (ast-decl-list-copy-range (&mut bigger) (& v.slots) v.offset 0 n)
    (set! v.slots bigger)
    (set! v.offset 0)
    (set! v.prependable true)))

(define (ast-decl-list-push [v : (&mut v AstDeclList)] [value : AstDecl]) : unit
  (if (< v.len (- (array-length v.slots) v.offset))
    unit
    (ast-decl-list-grow v))
  (let
    [index : i64 (+ v.offset v.len)]
    (set! (array-ref v.slots index) value)
    (+= v.len 1)))

;; Append one declaration read straight out of a source slot array.
;;
;; `ast-decl-list-get` returns `AstDecl` through an SRET pointer, so the append
;; loops copied the whole 104 B row into a stack temporary and then copied it
;; again into the destination -- two row copies and an out-of-line call per
;; declaration. This copies array-to-array, leaving one.
;;
;; A shared `AstDeclList` borrow cannot yield an element by value at all (a
;; direct aggregate read through a shared vector borrow is not an owned value),
;; but it can reborrow its `slots` field, which is the form this takes.
;;
;; The destination slot is always `offset + len`, i.e. one past the
;; destination's live range. Callers must not append a list to itself; every
;; caller in tree appends into a freshly allocated `ast-decl-list-with-capacity`
;; result.
(define (ast-decl-list-push-from
  [v : (&mut v AstDeclList)]
  [src : (& src (__tl_dyn-array AstDecl))]
  [src-index : i64]) : unit
  (if (< v.len (- (array-length v.slots) v.offset))
    unit
    (ast-decl-list-grow v))
  (let
    [index : i64 (+ v.offset v.len)]
    (set!
      (array-ref v.slots index)
      (owned_view.compiler-owned-element-view src src-index))
    (+= v.len 1)))

(define (ast-decl-list-step [items : (& items AstDeclList)]) : AstDeclListStep
  (let
    [list : AstDeclList (owned_view.compiler-owned-reference-shared-view items)]
    [len : i64 list.len]
    [offset : i64 list.offset]
    (if (<= len 0)
      (Nil)
      (Cons
        (ast-array-shared-view list.slots offset)
        (AstDeclList list.slots (+ offset 1) (- len 1) false)))))

(define (ast-decl-list-append-from
  [out : (&mut out AstDeclList)]
  [items : (& items AstDeclList)]
  [index : i64]) : unit
  (unless
    (>= index (ast-decl-list-len items))
    (ast-decl-list-push-from out (& items.slots) (+ items.offset index))
    (ast-decl-list-append-from out items (+ index 1))))

(define (ast-decl-list-prepend-builder [head : AstDecl] [rest : AstDeclList]) : AstDeclList
  (if (and (> rest.offset 0) rest.prependable)
    (let
      [new-offset : i64 (- rest.offset 1)]
      (set! (array-ref rest.slots new-offset) head)
      (AstDeclList rest.slots new-offset (+ rest.len 1) true))
    (let
      [rest-len : i64 (ast-decl-list-len (& rest))]
      [new-len : i64 (+ rest-len 1)]
      [new-cap : i64
        (if (< rest-len 4)
          4
          (* new-len 2))]
      [new-offset : i64 (- new-cap new-len)]
      [slots : (__tl_dyn-array AstDecl) (__tl_make-array AstDecl new-cap)]
      (set! (array-ref slots new-offset) head)
      (ast-decl-list-copy-to
        (&mut slots)
        (& rest.slots)
        rest.offset
        (+ new-offset 1)
        0
        rest-len)
      (AstDeclList slots new-offset new-len true))))

(define (ast-decl-cons [head : (& AstDecl)] [rest : (& AstDeclList)]) : AstDeclList
  (let
    [out : AstDeclList
      (ast-decl-list-with-capacity (+ 1 (ast-decl-list-len rest)))]
    (ast-decl-list-push
      (&mut out)
      (owned_view.compiler-owned-reference-shared-view head))
    (ast-decl-list-append-from (&mut out) rest 0)
    out))

(define (ast-decl-cons-boxed [head : (& AstDecl)] [rest : (Box AstDeclList)]) : AstDeclList
  (ast-decl-cons head (& (deref rest))))

(define (ast-decl-module-id [name : i64]) : AstDecl
  (Module name))

(define (ast-decl-module-body-id [name : i64] [body : AstDeclList]) : AstDecl
  (ModuleBody name (box body)))

(define (ast-decl-def-id [name : i64] [maybe-ty : AstMaybeType] [value : i64]) : AstDecl
  (Def (ast-decl-meta-runtime-with-aggregate-markers 0) name maybe-ty value))

(define (ast-decl-def-fn-id
  [name : i64]
  [params : AstParamList]
  [ret : AstType]
  [body : i64]) : AstDecl
  (DefFn
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    params
    ret
    body
    (ast-fn-metadata No)))

(define (ast-decl-def-fn-metadata-id
  [decl-meta : AstDeclMeta]
  [name : i64]
  [params : AstParamList]
  [ret : AstType]
  [body : i64]
  [metadata : (& AstFnMetadata)]) : AstDecl
  (DefFn decl-meta name params ret body (ast-fn-metadata-clone metadata)))

(define (ast-decl-def-macro-id
  [name : i64]
  [params : AstMacroParamList]
  [ret : AstType]
  [body : i64]) : AstDecl
  (DefMacro
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    params
    ret
    body))

(define (ast-decl-extern-id
  [name : i64]
  [kind : AstExternKind]
  [metadata : AstExternMetadata]
  [ty : AstType]) : AstDecl
  (Extern
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    kind
    (box metadata)
    ty))

(define (ast-decl-def-enum-id
  [name : i64]
  [cleanup : AstEnumCleanup]
  [variants : AstVariantDefList]) : AstDecl
  (DefEnum
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    cleanup
    variants))

(define (ast-decl-def-enum-lifetimes-id
  [name : i64]
  [lifetimes : AstLifetimeList]
  [cleanup : AstEnumCleanup]
  [variants : AstVariantDefList]) : AstDecl
  (DefEnumLifetimes
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    lifetimes
    cleanup
    variants))

(define (ast-decl-def-struct-id
  [name : i64]
  [repr : AstStructRepr]
  [cleanup : AstStructCleanup]
  [fields : AstFieldDefList]) : AstDecl
  (DefStruct
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    repr
    cleanup
    fields))

(define (ast-decl-def-struct-lifetimes-id
  [name : i64]
  [lifetimes : AstLifetimeList]
  [repr : AstStructRepr]
  [cleanup : AstStructCleanup]
  [fields : AstFieldDefList]) : AstDecl
  (DefStructLifetimes
    (ast-decl-meta-runtime-with-aggregate-markers 0)
    name
    lifetimes
    repr
    cleanup
    fields))

(define (ast-decl-def-dispatch-id
  [name : i64]
  [variants : AstDispatchVariantList]) : AstDecl
  (DefDispatch (ast-decl-meta-runtime-with-aggregate-markers 0) name variants))

(define (ast-decl-test-id [name : i64] [body : i64] [span : AstSourceSpan]) : AstDecl
  (Test name body (ast-test-metadata-none-shared-view) span))

(define (ast-decl-test-metadata-id
  [name : i64]
  [body : i64]
  [metadata : AstTestMetadata]
  [span : AstSourceSpan]) : AstDecl
  (Test name body metadata span))

(define (ast-decl-unsafe [inner : AstDecl]) : AstDecl
  (Unsafe (box inner)))

(define (ast-decl-meta [decl : (& decl AstDecl)]) : AstDeclMeta
  (match (owned_view.compiler-owned-reference-shared-view decl)
    [(or (Def decl-meta _ _ _) (DefFn decl-meta _ _ _ _ _)
         (DefMacro decl-meta _ _ _ _) (Extern decl-meta _ _ _ _)
         (DefEnum decl-meta _ _ _) (DefEnumLifetimes decl-meta _ _ _ _)
         (DefStruct decl-meta _ _ _ _) (DefStructLifetimes decl-meta _ _ _ _ _)
         (DefDispatch decl-meta _ _) (Import decl-meta _))
      decl-meta]
    [(Unsafe inner-box) (ast-decl-meta (deref inner-box))]
    [_ (ast-decl-meta-runtime-with-aggregate-markers 0)]))

(define (ast-decl-generated-meta [decl : (& decl AstDecl)]) : AstGeneratedDeclMeta
  (match (__tl-box-place (__tl-project-field (ast-decl-meta decl) value))
    [(Runtime _) No]
    [(Comptime meta _) meta]))

(define (ast-decl-comptime-only? [decl : (& decl AstDecl)]) : bool
  (match (__tl-box-place (__tl-project-field (ast-decl-meta decl) value))
    [(Runtime _) false]
    [(Comptime _ _) true]))

(define (ast-decl-meta-markers [meta : (& AstDeclMeta)]) : i64
  (match (__tl-box-place meta.value)
    [(or (Runtime markers) (Comptime _ markers)) markers]))

;; Only :must-use and :opaque are whole-aggregate markers on the public surface.
;; The parser also records qualified type literals on macros and opaque fields on structs.
(define ast-decl-cold-bit : i64
  16)

(define (ast-decl-meta-cold? [meta : (& AstDeclMeta)]) : bool
  (!= (bit-and (ast-decl-meta-markers meta) ast-decl-cold-bit) 0))

(define (ast-decl-meta-aggregate-markers [meta : (& AstDeclMeta)]) : i64
  (bit-and (ast-decl-meta-markers meta) 3))

(define (ast-decl-markers [decl : (& decl AstDecl)]) : i64
  (ast-decl-meta-markers (& (ast-decl-meta decl))))

(define (ast-decl-aggregate-markers [decl : (& decl AstDecl)]) : i64
  (ast-decl-meta-aggregate-markers (& (ast-decl-meta decl))))

(define (ast-decl-has-opaque-field? [decl : (& AstDecl)]) : bool
  (!= (bit-and (ast-decl-markers decl) ast-struct-has-opaque-field-bit) 0))

(define (ast-decl-must-use? [decl : (& decl AstDecl)]) : bool
  (not (= (bit-and (ast-decl-aggregate-markers decl) 1) 0)))

(define (ast-decl-opaque? [decl : (& decl AstDecl)]) : bool
  (not (= (bit-and (ast-decl-aggregate-markers decl) 2) 0)))

(define (ast-decl-with-meta [meta : AstDeclMeta] [inner : AstDecl]) : AstDecl
  (let
    [fallback : AstDecl (ast-global-shared-view inner)]
    (match inner
      [(Def _ name maybe-ty value) (Def meta name maybe-ty value)]
      [(DefFn _ name params ret body fn-meta)
        (DefFn meta name params ret body fn-meta)]
      [(DefMacro _ name params ret body) (DefMacro meta name params ret body)]
      [(Extern _ name kind extern-meta ty)
        (Extern meta name kind extern-meta ty)]
      [(DefEnum _ name cleanup variants) (DefEnum meta name cleanup variants)]
      [(DefEnumLifetimes _ name lifetimes cleanup variants)
        (DefEnumLifetimes meta name lifetimes cleanup variants)]
      [(DefStruct _ name repr cleanup fields)
        (DefStruct meta name repr cleanup fields)]
      [(DefStructLifetimes _ name lifetimes repr cleanup fields)
        (DefStructLifetimes meta name lifetimes repr cleanup fields)]
      [(DefDispatch _ name variants) (DefDispatch meta name variants)]
      [(Import _ spec) (Import meta spec)]
      [(Unsafe inner-box)
        (Unsafe (box (ast-decl-with-meta meta (deref inner-box))))]
      [_ fallback])))

(define (ast-decl-comptime-decl [inner : AstDecl]) : AstDecl
  (ast-decl-with-meta
    (AstDeclMeta (box (AstDeclMetaValue.Comptime No (ast-decl-markers inner))))
    inner))

(define (ast-decl-comptime-decl-with-meta
  [meta : AstGeneratedDeclMeta]
  [inner : AstDecl]) : AstDecl
  (ast-decl-with-meta
    (AstDeclMeta
      (box (AstDeclMetaValue.Comptime meta (ast-decl-markers inner))))
    inner))

(define (ast-decl-with-aggregate-markers [inner : AstDecl] [markers : i64]) : AstDecl
  (if (= markers (ast-decl-markers inner))
    inner
    (ast-decl-with-meta
      (match (__tl-box-place (__tl-project-field (ast-decl-meta inner) value))
        [(Runtime _) (ast-decl-meta-runtime-with-aggregate-markers markers)]
        [(Comptime generated _)
          (AstDeclMeta (box (AstDeclMetaValue.Comptime generated markers)))])
      inner)))

(define (ast-decl-unwrapped [decl : (& AstDecl)]) : AstDecl
  (match decl
    [(Unsafe inner) (ast-decl-unwrapped inner)]
    [_ (owned_view.compiler-owned-reference-shared-view decl)]))

;; Declaration classifiers for the index/cache builders.
;;
;; `ast-decl-unwrapped` copies a 104 B row twice -- once into the call and once
;; back out through the SRET pointer -- to answer the one-bit question "is this
;; wrapped in `unsafe`". These scans only need to know whether the peeled
;; declaration is one of the few kinds whose payload they read; every other kind
;; can be skipped without copying anything.
;;
;; The `-at?` forms read the outer tag through a borrow. The internal BoxGet
;; node requires owned `Box` storage, so a borrow cannot walk the wrapper chain itself; only
;; an `AstDecl.Unsafe` row -- the rare case -- is copied, to finish the peel
;; through the by-value form below it. Callers pair these with a by-value
;; re-read on the arm that consumes a payload, so a row copy is paid only where
;; it is used.
(define (ast-decl-unwrapped-import? [decl : (& AstDecl)]) : bool
  (match decl
    [(Import decl-meta _) true]
    [(Unsafe inner-box) (ast-decl-unwrapped-import? (& (deref inner-box)))]
    [_ false]))

(define (ast-decl-list-unwrapped-import-at?
  [v : (& v AstDeclList)]
  [index : i64]) : bool
  (match (ast-decl-list-ref-borrowed v index)
    [(Import decl-meta _) true]
    [(Unsafe _)
      (ast-decl-unwrapped-import?
        (& (ast-decl-list-get v index (ast-decl-fallback))))]
    [_ false]))

(define (ast-decl-unwrapped-module-or-import? [decl : (& AstDecl)]) : bool
  (match decl
    [(or (Module _) (Import _ _)) true]
    [(Unsafe inner-box)
      (ast-decl-unwrapped-module-or-import? (& (deref inner-box)))]
    [_ false]))

(define (ast-decl-list-unwrapped-module-or-import-at?
  [v : (& v AstDeclList)]
  [index : i64]) : bool
  (match (ast-decl-list-ref-borrowed v index)
    [(or (Module _) (Import _ _)) true]
    [(Unsafe _)
      (ast-decl-unwrapped-module-or-import?
        (& (ast-decl-list-get v index (ast-decl-fallback))))]
    [_ false]))

;; Module markers plus the two type-definition kinds the clone fixpoint reads.
(define (ast-decl-path-list-with-capacity [capacity : i64]) : AstDeclPathList
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (AstDeclPathList
      (__tl_make-array String cap)
      (__tl_make-array i64 (* cap 2))
      0
      0
      true)))

(define (ast-decl-path-list-new) : AstDeclPathList
  (ast-decl-path-list-with-capacity 4))

(define (ast-decl-path-list-len [v : (& v AstDeclPathList)]) : i64
  v.len)

(define (ast-decl-path-list-get
  [v : (& v AstDeclPathList)]
  [index : i64]
  [fallback : String]) : String
  (if (and (>= index 0) (< index (ast-decl-path-list-len v)))
    (owned_view.compiler-owned-element-view (& v.slots) (+ v.offset index))
    fallback))

(define (ast-decl-path-list-owner-id
  [v : (& v AstDeclPathList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index (ast-decl-path-list-len v)))
    (array-ref v.owner-ids (+ v.offset index))
    fallback))

(define (ast-decl-path-list-provenance-id
  [v : (& v AstDeclPathList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index (ast-decl-path-list-len v)))
    (array-ref v.owner-ids (+ (array-length v.slots) v.offset index))
    fallback))

(define (ast-decl-path-list-set-owner-and-provenance-id-at-physical-index!
  [owner-ids : (__tl_dyn-array i64)]
  [capacity : i64]
  [index : i64]
  [owner-id : i64]
  [provenance-id : i64]) : unit
  (set! (array-ref owner-ids index) owner-id)
  (set! (array-ref owner-ids (+ capacity index)) provenance-id))

(define (ast-decl-path-list-copy-range
  [dst : (&mut dst (__tl_dyn-array String))]
  [src : (& src (__tl_dyn-array String))]
  [src-offset : i64]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src (+ src-offset index)))
    (ast-decl-path-list-copy-range dst src src-offset (+ index 1) count)))

(define (ast-decl-path-list-copy-to
  [dst : (&mut dst (__tl_dyn-array String))]
  [src : (& src (__tl_dyn-array String))]
  [src-offset : i64]
  [dst-offset : i64]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst (+ dst-offset index))
      (owned_view.compiler-owned-element-view src (+ src-offset index)))
    (ast-decl-path-list-copy-to dst src src-offset dst-offset (+ index 1) count)))

(define (ast-decl-path-list-grow [v : (&mut v AstDeclPathList)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (- (array-length v.slots) v.offset)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [old-total-cap : i64 (array-length v.slots)]
    [bigger : (__tl_dyn-array String) (__tl_make-array String new-cap)]
    [bigger-owner-ids : (__tl_dyn-array i64)
      (__tl_make-array i64 (* new-cap 2))]
    (ast-decl-path-list-copy-range (&mut bigger) (& v.slots) v.offset 0 n)
    (ast-decl-module-list-copy-to
      (&mut bigger-owner-ids)
      (& v.owner-ids)
      v.offset
      0
      0
      n)
    (ast-decl-module-list-copy-to
      (&mut bigger-owner-ids)
      (& v.owner-ids)
      (+ old-total-cap v.offset)
      new-cap
      0
      n)
    (set! v.slots bigger)
    (set! v.owner-ids bigger-owner-ids)
    (set! v.offset 0)
    (set! v.prependable true)))

(define (ast-decl-path-list-push-with-owner-and-provenance-id
  [v : (&mut v AstDeclPathList)]
  [value : String]
  [owner-id : i64]
  [provenance-id : i64]) : unit
  (if (< v.len (- (array-length v.slots) v.offset))
    unit
    (ast-decl-path-list-grow v))
  (let
    [index : i64 (+ v.offset v.len)]
    (set! (array-ref v.slots index) value)
    (set! (array-ref v.owner-ids index) owner-id)
    (set!
      (array-ref v.owner-ids (+ (array-length v.slots) index))
      provenance-id)
    (+= v.len 1)))

(define (ast-decl-path-list-push-with-owner-id
  [v : (&mut v AstDeclPathList)]
  [value : String]
  [owner-id : i64]) : unit
  (ast-decl-path-list-push-with-owner-and-provenance-id
    v
    value
    owner-id
    owner-id))

(define (ast-decl-path-list-tail [items : AstDeclPathList]) : AstDeclPathList
  (if (<= (ast-decl-path-list-len (& items)) 0)
    (ast-decl-path-list-new)
    (AstDeclPathList
      items.slots
      items.owner-ids
      (+ items.offset 1)
      (- items.len 1)
      false)))

(define (ast-decl-path-list-step [items : (& items AstDeclPathList)]) : AstDeclPathListStep
  (let
    [list : AstDeclPathList
      (owned_view.compiler-owned-reference-shared-view items)]
    [len : i64 list.len]
    [offset : i64 list.offset]
    (if (<= len 0)
      (Nil)
      (Cons
        (ast-array-shared-view list.slots offset)
        (AstDeclPathList list.slots list.owner-ids (+ offset 1) (- len 1) false)))))

(define (ast-decl-path-list-append-from
  [out : (&mut out AstDeclPathList)]
  [items : (& items AstDeclPathList)]
  [index : i64]) : unit
  (unless
    (>= index (ast-decl-path-list-len items))
    (ast-decl-path-list-push-with-owner-and-provenance-id
      out
      (ast-decl-path-list-get items index "")
      (ast-decl-path-list-owner-id
        items
        index
        cbi.compiler-builtin-id-fix-empty)
      (ast-decl-path-list-provenance-id
        items
        index
        cbi.compiler-builtin-id-fix-empty))
    (ast-decl-path-list-append-from out items (+ index 1))))

(define (ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
  [head : String]
  [owner-id : i64]
  [provenance-id : i64]
  [rest : AstDeclPathList]) : AstDeclPathList
  (if (and (> rest.offset 0) rest.prependable)
    (let
      [new-offset : i64 (- rest.offset 1)]
      (set! (array-ref rest.slots new-offset) head)
      (ast-decl-path-list-set-owner-and-provenance-id-at-physical-index!
        (ast-global-shared-view rest.owner-ids)
        (array-length rest.slots)
        new-offset
        owner-id
        provenance-id)
      (AstDeclPathList rest.slots rest.owner-ids new-offset (+ rest.len 1) true))
    (let
      [rest-len : i64 (ast-decl-path-list-len (& rest))]
      [new-len : i64 (+ rest-len 1)]
      [new-cap : i64
        (if (< rest-len 4)
          4
          (* new-len 2))]
      [new-offset : i64 (- new-cap new-len)]
      [slots : (__tl_dyn-array String) (__tl_make-array String new-cap)]
      [owner-ids : (__tl_dyn-array i64) (__tl_make-array i64 (* new-cap 2))]
      [rest-cap : i64 (array-length rest.slots)]
      (set! (array-ref slots new-offset) head)
      (set! (array-ref owner-ids new-offset) owner-id)
      (set! (array-ref owner-ids (+ new-cap new-offset)) provenance-id)
      (ast-decl-path-list-copy-to
        (&mut slots)
        (& rest.slots)
        rest.offset
        (+ new-offset 1)
        0
        rest-len)
      (ast-decl-module-list-copy-to
        (&mut owner-ids)
        (& rest.owner-ids)
        rest.offset
        (+ new-offset 1)
        0
        rest-len)
      (ast-decl-module-list-copy-to
        (&mut owner-ids)
        (& rest.owner-ids)
        (+ rest-cap rest.offset)
        (+ new-cap new-offset 1)
        0
        rest-len)
      (AstDeclPathList slots owner-ids new-offset new-len true))))

(define (ast-decl-path-list-prepend-builder-with-owner-id
  [head : String]
  [owner-id : i64]
  [rest : AstDeclPathList]) : AstDeclPathList
  (ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
    head
    owner-id
    owner-id
    rest))

(define (ast-decl-path-cons-with-owner-and-provenance-id
  [head : String]
  [owner-id : i64]
  [provenance-id : i64]
  [rest : AstDeclPathList]) : AstDeclPathList
  (let
    [out : AstDeclPathList
      (ast-decl-path-list-with-capacity (+ 1 (ast-decl-path-list-len (& rest))))]
    (ast-decl-path-list-push-with-owner-and-provenance-id
      (&mut out)
      head
      owner-id
      provenance-id)
    (ast-decl-path-list-append-from (&mut out) (& rest) 0)
    out))

(define (ast-decl-path-cons-with-owner-id
  [head : String]
  [owner-id : i64]
  [rest : AstDeclPathList]) : AstDeclPathList
  (ast-decl-path-cons-with-owner-and-provenance-id head owner-id owner-id rest))

(define (ast-decl-root-path-cons [head : String] [rest : AstDeclPathList]) : AstDeclPathList
  (let
    [provenance-id : i64
      (if (= (string.string-length (& head)) 0)
        cbi.compiler-builtin-id-fix-empty
        (ci.intern (string.copy (& head))))]
    (ast-decl-path-cons-with-owner-and-provenance-id
      head
      cbi.compiler-builtin-id-fix-empty
      provenance-id
      rest)))

(define (ast-decl-module-list-with-capacity [capacity : i64]) : AstDeclModuleList
  (let
    [cap : i64
      (if (< capacity 1)
        1
        capacity)]
    (AstDeclModuleList (__tl_make-array i64 cap) 0 0 true)))

(define (ast-decl-module-list-new) : AstDeclModuleList
  (ast-decl-module-list-with-capacity 4))

(define (ast-decl-module-list-len [v : (& v AstDeclModuleList)]) : i64
  v.len)

(define (ast-decl-module-list-get-id
  [v : (& v AstDeclModuleList)]
  [index : i64]
  [fallback : i64]) : i64
  (if (and (>= index 0) (< index (ast-decl-module-list-len v)))
    (array-ref v.slots (+ v.offset index))
    fallback))

(define (ast-decl-module-list-copy-to
  [dst : (&mut dst (__tl_dyn-array i64))]
  [src : (& src (__tl_dyn-array i64))]
  [src-offset : i64]
  [dst-offset : i64]
  [index : i64]
  [count : i64]) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst (+ dst-offset index))
      (array-ref src (+ src-offset index)))
    (ast-decl-module-list-copy-to
      dst
      src
      src-offset
      dst-offset
      (+ index 1)
      count)))

(define (ast-decl-module-list-grow [v : (&mut v AstDeclModuleList)]) : unit
  (let
    [n : i64 v.len]
    [old-cap : i64 (array-length v.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array i64) (__tl_make-array i64 new-cap)]
    (ast-decl-module-list-copy-to (&mut bigger) (& v.slots) v.offset 0 0 n)
    (set! v.slots bigger)
    (set! v.offset 0)
    (set! v.prependable true)))

(define (ast-decl-module-list-push-id
  [v : (&mut v AstDeclModuleList)]
  [value : i64]) : unit
  (if (< (+ v.offset v.len) (array-length v.slots))
    unit
    (ast-decl-module-list-grow v))
  (let
    [index : i64 (+ v.offset v.len)]
    (set! (array-ref v.slots index) value)
    (+= v.len 1)))

(define (ast-decl-module-list-append-from
  [out : (&mut out AstDeclModuleList)]
  [items : (& items AstDeclModuleList)]
  [index : i64]) : unit
  (unless
    (>= index (ast-decl-module-list-len items))
    (ast-decl-module-list-push-id
      out
      (ast-decl-module-list-get-id
        items
        index
        cbi.compiler-builtin-id-fix-empty))
    (ast-decl-module-list-append-from out items (+ index 1))))

(define (ast-decl-module-list-prepend-builder-id
  [head : i64]
  [rest : AstDeclModuleList]) : AstDeclModuleList
  (if (and (> rest.offset 0) rest.prependable)
    (let
      [new-offset : i64 (- rest.offset 1)]
      (set! (array-ref rest.slots new-offset) head)
      (AstDeclModuleList rest.slots new-offset (+ rest.len 1) true))
    (let
      [rest-len : i64 (ast-decl-module-list-len (& rest))]
      [new-len : i64 (+ rest-len 1)]
      [new-cap : i64
        (if (< rest-len 4)
          4
          (* new-len 2))]
      [new-offset : i64 (- new-cap new-len)]
      [slots : (__tl_dyn-array i64) (__tl_make-array i64 new-cap)]
      (set! (array-ref slots new-offset) head)
      (ast-decl-module-list-copy-to
        (&mut slots)
        (& rest.slots)
        rest.offset
        (+ new-offset 1)
        0
        rest-len)
      (AstDeclModuleList slots new-offset new-len true))))

(define (ast-decl-module-cons-id [head : i64] [rest : (& AstDeclModuleList)]) : AstDeclModuleList
  (let
    [out : AstDeclModuleList
      (ast-decl-module-list-with-capacity (+ 1 (ast-decl-module-list-len rest)))]
    (ast-decl-module-list-push-id (&mut out) head)
    (ast-decl-module-list-append-from (&mut out) rest 0)
    out))

(define (ast-decl-path-list-with-modules
  [paths : AstDeclPathList]
  [modules : (& AstDeclModuleList)]) : AstDeclPathList
  (let
    [capacity : i64 (array-length paths.slots)]
    [owner-ids : (__tl_dyn-array i64) (__tl_make-array i64 (* capacity 2))]
    [count : i64 (ast-decl-path-list-len (& paths))]
    (for [index (iterator.range 0 count)]
      (let
        [module-id : i64
          (ast-decl-module-list-get-id
            modules
            index
            cbi.compiler-builtin-id-fix-empty)]
        [recorded-owner-id : i64
          (ast-decl-path-list-owner-id
            (& paths)
            index
            cbi.compiler-builtin-id-fix-empty)]
        [owner-id : i64
          (cond
            [(not (= module-id cbi.compiler-builtin-id-fix-empty)) module-id]
            [(not (= recorded-owner-id cbi.compiler-builtin-id-fix-empty))
              recorded-owner-id]
            [else cbi.compiler-builtin-id-fix-empty])]
        (set! (array-ref owner-ids (+ paths.offset index)) owner-id)
        (set!
          (array-ref owner-ids (+ capacity paths.offset index))
          (ast-decl-path-list-provenance-id
            (& paths)
            index
            cbi.compiler-builtin-id-fix-empty))))
    (AstDeclPathList
      paths.slots
      owner-ids
      paths.offset
      paths.len
      paths.prependable)))

(define (ast-program [decls : AstDeclList]) : AstProgram
  (Program (box decls)))

(defenum AstProgramCompaction
  (AstProgramCompaction AstProgram AstNodePoolContext))

;; `source-expr-bases` is the source pool's segment-bases pointer, resolved once
;; when the remap is built. `ast-compaction-remap-expr-id` reads a source node
;; per reachable expression; compaction does not relocate source rows, and the
;; pointer is stable across reads (see `ast-node-pool-context-expr-segment-bases`),
;; so one resolution serves the whole walk.
;; `shared-expr-base` / `shared-type-base` split the source id space in two. An
;; id below its base is ALREADY in the destination with destination-owned
;; payloads, so the walk returns it unchanged and never descends into it; only
;; ids at or above the base are copied, and the id maps are indexed relative to
;; the base so they cover `[base, len)` rather than the whole pool. Whole-pool
;; callers pass 0. The per-declaration macro
;; generation (`macro-expand-decl-with-path-generational`) passes the pool
;; lengths taken before the expansion, which bounds one copy-out to the nodes
;; that expansion actually created.
;;
;; `persist-in-place` changes what happens to an id AT OR ABOVE the expression
;; base. Normally the walk pushes a rebuilt row at the pool tail and returns the
;; new id. In persist mode it rebuilds the row's out-of-line payloads in the
;; destination arena and writes the row back to the SAME id, returning that id
;; unchanged: the pool does not grow at all. That is sound exactly because an id
;; at or above the base was created by the caller's own transient scope -- no
;; committed structure can reference it yet -- so overwriting it with an
;; equal-valued, destination-owned copy is unobservable. `expr-map` degrades to
;; a visited set (1 = already persisted), which is what stops a shared subgraph
;; from being walked, or re-entered, twice.
;;
;; LOAD-BEARING: both `ast-compaction-remap-expr` (the AstExpr child schema's
;; `ast-expr-map-children`) and `ast-compaction-remap-decl` (18 arms for 18
;; variants) are EXHAUSTIVE matches with NO catch-all arm, and persist mode
;; inherits that property because it reuses those two walks rather than
;; duplicating them. A new variant added to either enum breaks this file at
;; build time. Do not add a `[_ ...]` arm to
;; either match: a variant that fell through would silently keep a payload in
;; the caller's transient arena, and the failure mode is a use-after-free.
(defstruct AstProgramCompactionRemap
  (source-pools AstNodePoolContext)
  (dest-pools AstNodePoolContext)
  ;; These are invocation-stable scalar facts. Read them directly from the
  ;; borrowed remap in recursive probes: materializing a borrow cell and
  ;; recovering the remap address on every visit only repeats pointer traffic.
  (expr-map-address u64)
  ;; Nonzero only when this compaction consumes the source's provenance slots.
  ;; Those slots are cleared before the walk; zero means not yet forwarded.
  (expr-forwarding-slots i64)
  (type-map-address u64)
  (source-expr-bases i64)
  (shared-expr-base i64)
  (shared-type-base i64)
  (persist-in-place bool)
  ;; Two String slots owned by the compaction entry point: the last generated
  ;; identity key seen and its destination copy (ast-compaction-copy-generated-key).
  (generated-key-cache-address u64))

;; Return the backing address, not the address of the dynamic-array descriptor.
;; Compaction maps are allocated at their final length, never grow, and remain
;; owned by the caller's map/generation arena until the copy walk returns. That
;; makes this pointer stable for exactly the remap lifetime and saves a
;; descriptor load on every expression/type map probe.
(define (ast-i32-array-address-of [items : (& items (__tl_dyn-array i32))]) : u64
  (unsafe
    (ptr->int (__tl_array-data (deref items)))))

(defmacro (ast-i32-array-address [items : Expr]) : Expr
  `(ast-i32-array-address-of (& ,items)))

(define (ast-compaction-map-ref [address : u64] [index : i64]) : i32
  (unsafe
    (ptr-read (ptr-offset (int->ptr address : (Ptr i32)) index))))

(define (ast-compaction-map-set! [address : u64] [index : i64] [value : i32]) : unit
  (unsafe
    (ptr-write! (ptr-offset (int->ptr address : (MutPtr i32)) index) value)))

(define (ast-compaction-expr-map-slot
  [remap : (& remap AstProgramCompactionRemap)]
  [index : i64]) : (MutPtr i32)
  (unsafe
    (if (= remap.expr-forwarding-slots 0)
      (ptr-offset (int->ptr remap.expr-map-address : (MutPtr i32)) index)
      (let
        [base : i64
          (ptr-read
            (ptr-offset
              (int->ptr remap.expr-forwarding-slots : (Ptr i64))
              (shr index ast-expr-node-pool-segment-shift)))]
        (int->ptr (+ base (* index ast-expr-span-slot-bytes)) : (MutPtr i32))))))

;; Compile-profile-only reachability census for the per-declaration macro
;; generation copy-out.  The copy walk is the ownership authority: ids below
;; the declaration's entry bases are source/shared references, while the first
;; visit to an id at or above a base is a macro-pool survivor.  Keeping the
;; census here avoids a second graph traversal and, importantly, counts the
;; same exhaustive set of AstExpr/AstDecl variants as the copy itself.
;;
;; Type nodes are committed at push time, so the copy's operational
;; `shared-type-base` is taken after expansion.  `source-type-base` preserves
;; the entry boundary for attribution, and `survivor-type-map` deduplicates the
;; newly committed type ids that the returned declaration actually reaches.
(cfg
  compile-profile
  (define ast-compaction-profile-active : bool
    false))
(cfg
  compile-profile
  (define ast-compaction-profile-source-type-base : i64
    0))
(cfg
  compile-profile
  (define ast-compaction-profile-survivor-type-map : (__tl_dyn-array i32)
    (__tl_make-array i32 1)))
(cfg
  compile-profile
  (define ast-compaction-profile-source-shared-expr-refs : i64
    0))
(cfg
  compile-profile
  (define ast-compaction-profile-source-shared-type-refs : i64
    0))
(cfg
  compile-profile
  (define ast-compaction-profile-survivor-expr-nodes : i64
    0))
(cfg
  compile-profile
  (define ast-compaction-profile-survivor-type-nodes : i64
    0))

(cfg
  compile-profile
  (define (ast-compaction-profile-start!
    [source-type-base : i64]
    [survivor-type-map : (__tl_dyn-array i32)]) : unit
    (set! ast-compaction-profile-source-type-base source-type-base)
    (set! ast-compaction-profile-survivor-type-map survivor-type-map)
    (set! ast-compaction-profile-source-shared-expr-refs 0)
    (set! ast-compaction-profile-source-shared-type-refs 0)
    (set! ast-compaction-profile-survivor-expr-nodes 0)
    (set! ast-compaction-profile-survivor-type-nodes 0)
    (set! ast-compaction-profile-active true)))

(cfg
  compile-profile
  (define (ast-compaction-profile-finish!) : unit
    (set! ast-compaction-profile-active false)))

(cfg
  compile-profile
  (define (ast-compaction-profile-note-source-expr!) : unit
    (if ast-compaction-profile-active
      (+= ast-compaction-profile-source-shared-expr-refs 1)
      unit)))

(cfg
  compile-profile
  (define (ast-compaction-profile-note-survivor-expr!) : unit
    (if ast-compaction-profile-active
      (+= ast-compaction-profile-survivor-expr-nodes 1)
      unit)))

(cfg
  compile-profile
  (define (ast-compaction-profile-note-shared-type! [id : i64]) : unit
    (if (not ast-compaction-profile-active)
      unit
      (if (< id ast-compaction-profile-source-type-base)
        (+= ast-compaction-profile-source-shared-type-refs 1)
        (let
          [slot : i64 (- id ast-compaction-profile-source-type-base)]
          (if (or
            (< slot 0)
            (>= slot (array-length ast-compaction-profile-survivor-type-map)))
            unit
            (unless
              (> (array-ref ast-compaction-profile-survivor-type-map slot) 0)
              (set! (array-ref ast-compaction-profile-survivor-type-map slot) 1)
              (+= ast-compaction-profile-survivor-type-nodes 1))))))))

(cfg
  compile-profile
  (define (ast-compaction-profile-source-shared-expr-ref-count) : i64
    ast-compaction-profile-source-shared-expr-refs))

(cfg
  compile-profile
  (define (ast-compaction-profile-source-shared-type-ref-count) : i64
    ast-compaction-profile-source-shared-type-refs))

(cfg
  compile-profile
  (define (ast-compaction-profile-survivor-expr-node-count) : i64
    ast-compaction-profile-survivor-expr-nodes))

(cfg
  compile-profile
  (define (ast-compaction-profile-survivor-type-node-count) : i64
    ast-compaction-profile-survivor-type-nodes))

(define (ast-compaction-id-map-create [count : i64]) : (__tl_dyn-array i32)
  (let
    [cap : i64
      (if (< count 1)
        1
        count)]
    ;; Arrays are zero-initialized. Store destination ids as id+1 so zero can
    ;; remain the unseen sentinel without an O(source-pool-size) initialization
    ;; pass before each compaction.
    ;; Pool ids are bounded below i32::MAX by the 4096-segment pool ceiling.
    (__tl_make-array i32 cap)))

(define (ast-compaction-remap-source-type-get
  [remap : (& remap AstProgramCompactionRemap)]
  [id : i64]) : AstType
  (ast-type-segment-bases-get
    (__tl-project-field
      (ast-type-pool-cell-read remap.source-pools.type-pool)
      segment-bases)
    id))

(define (ast-compaction-remap-sync-dest-base-arena!
  [remap : (& remap AstProgramCompactionRemap)]
  [base-arena : i64]) : unit
  (ast-expr-pool-cell-write!
    remap.dest-pools.expr-pool
    (ast-expr-node-pool-state-with-base-arena
      (ast-expr-pool-cell-read remap.dest-pools.expr-pool)
      base-arena))
  (ast-type-pool-cell-write!
    remap.dest-pools.type-pool
    (ast-type-node-pool-state-with-base-arena
      (ast-type-pool-cell-read remap.dest-pools.type-pool)
      base-arena)))

(define (ast-compaction-remap-dest-type-push
  [remap : (& remap AstProgramCompactionRemap)]
  [node : (& AstType)]) : i64
  (ast-type-pool-cell-push! remap.dest-pools.type-pool node))

;; A forwarding-map entry is the destination id plus this tag. Below it, a
;; consumed source slot still holds that id's source provenance (an expression
;; or span-record count never reaches 2^30).
(define ast-compaction-forwarded-tag : i64
  1073741824)

;; Give the destination row NEW-ID the provenance SLOT gives the source row at
;; ID. A pushed expansion frame already took its child's.
;; The located span a ReSpan RECORD names through its canonical record.
(define (ast-expr-respan-located-span
  [canonical-records : i64]
  [record : (& AstExprReSpan)]) : AstSourceSpan
  (let
    [source : i64 (cast record.semantic-node : i64)]
    (if (and
      (< source 0)
      (<= (- 0 source) (ast-expr-span-table-count canonical-records)))
      (__tl-project-field
        (ast-expr-canonical-record-get canonical-records (- (- 0 source) 1))
        span)
      record.span)))

(define (ast-compaction-copy-provenance!
  [remap : (& remap AstProgramCompactionRemap)]
  [id : i64]
  [slot : i64]
  [new-id : i64]) : unit
  (when
    (!= slot 0)
    (let
      [cell : (MutPtr AstExprNodePoolState)
        (ast-expr-pool-cell-ptr remap.dest-pools.expr-pool)]
      [source : AstExprNodePoolState
        (ast-expr-pool-cell-read remap.source-pools.expr-pool)]
      (if (> slot 0)
        (let
          [record : AstExprCanonicalSpanRecord
            (ast-expr-canonical-record-get
              source.canonical-span-records
              (- slot 1))]
          (when
            (or
              (= (cast record.semantic-node : i64) id)
              (!=
                (ast-expr-storage-tag
                  (& (ast-expr-segment-bases-get source.segment-bases id)))
                ast-expr-macro-expansion-storage-tag))
            (ast-expr-attach-span! cell new-id record.span false record.span)))
        (let
          [record : AstExprReSpan
            (ast-expr-respan-record-get source.respan-records (- (- 0 slot) 1))]
          (when
            (= (cast record.view-node : i64) id)
            (ast-expr-attach-span!
              cell
              new-id
              (ast-expr-respan-located-span
                source.canonical-span-records
                (& record))
              true
              record.span)
            (ast-expr-respan-copy-middle!
              (unsafe
                (deref cell).respan-records)
              source.respan-records
              (- (- 0 slot) 1)
              false))))
      (ast-node-pool-compat-context-sync-installed!))))

(define (ast-compaction-remap-dest-expr-set!
  [remap : (& remap AstProgramCompactionRemap)]
  [id : i64]
  [node : AstExpr]) : unit
  ;; Persist mode retains every expression id and copies each wrapper's span
  ;; unchanged. Its out-of-line payloads acquire a stable owner, but its
  ;; provenance slots and scalar span records already describe the same node.
  ;; Re-registering them would append a duplicate ReSpan on every copy-out.
  ;; Ordinary semantic rewrites must still use the span-updating set! path.
  (let
    [cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr remap.dest-pools.expr-pool)]
    (ast-expr-node-pool-state-write-row-bases!
      (unsafe
        (deref cell).segment-bases)
      (unsafe
        (deref cell).span-slot-segment-bases)
      id
      (& node)))
  (ast-node-pool-compat-context-sync-installed!))

(define (ast-compaction-remap-dest-expr-push
  [remap : (& remap AstProgramCompactionRemap)]
  [node : AstExpr]) : i64
  (let
    [expr-cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr remap.dest-pools.expr-pool)]
    [current-base-arena : i64
      (unsafe
        (deref expr-cell).base-arena)]
    [id : i64 (ast-expr-node-pool-state-push-cell-ptr! expr-cell (& node))]
    [next-base-arena : i64
      (unsafe
        (deref expr-cell).base-arena)]
    (if (not (= current-base-arena next-base-arena))
      (ast-compaction-remap-sync-dest-base-arena! remap next-base-arena)
      unit)
    (ast-node-pool-compat-context-sync-installed!)
    id))

(define (ast-compaction-copy-string [text : String]) : String
  (string.copy (& text)))

(define (ast-lifetime-list-copy [items : (& AstLifetimeList)]) : AstLifetimeList
  (let
    [slots : (__tl_dyn-array i64)
      (__tl_make-array i64 (array-length items.slots))]
    (for [index (iterator.range 0 items.len)]
      (set! (array-ref slots index) (array-ref items.slots index)))
    (AstLifetimeList slots items.len)))

(define (ast-compaction-remap-type-list
  [remap : (& remap AstProgramCompactionRemap)]
  [types : AstTypeList]) : AstTypeList
  (let
    [out : AstTypeList (ast-type-list-with-capacity types.len)]
    (for [index (iterator.range 0 types.len)]
      (ast-type-list-push
        (&mut out)
        (ast-compaction-remap-type-id remap (array-ref types.slots index))))
    out))

(define (ast-compaction-remap-type
  [remap : (& remap AstProgramCompactionRemap)]
  [ty : AstType]) : AstType
  (match ty
    [(EnumArgs name lifetimes)
      (EnumArgs name (ast-compaction-remap-list remap lifetimes))]
    [(StructArgs name lifetimes)
      (StructArgs name (ast-compaction-remap-list remap lifetimes))]
    [(VarArgs name lifetimes)
      (VarArgs name (ast-compaction-remap-list remap lifetimes))]
    [_
      (ast-type-map-children
        ty
        (ast-node-pool-context-type-segment-bases (& remap.source-pools))
        (ast-type-pool-cell-cursor remap.dest-pools.type-pool)
        ast-compaction-remap-type-id
        remap)]))

;; A list id names an entry of the source pool's list store; re-intern its
;; items into the destination pool's store.
(define (ast-compaction-remap-list
  [remap : (& remap AstProgramCompactionRemap)]
  [list : i64]) : i64
  (let
    [source : u64 (ast-type-pool-cell-cursor remap.source-pools.type-pool)]
    [dest : u64 (ast-type-pool-cell-cursor remap.dest-pools.type-pool)]
    (if (or (= list 0) (= source dest))
      list
      (let
        [bases : i64
          (ast-node-pool-context-type-segment-bases (& remap.source-pools))]
        [len : i64 (ast-type-list-store-len bases list)]
        [items : (__tl_dyn-array i64) (__tl_make-array i64 len)]
        (for [i (iterator.range 0 len)]
          (set! (array-ref items i) (ast-type-list-store-get bases list i)))
        (ast-type-pool-list-intern! dest (& items) len)))))

(define (ast-compaction-remap-type-id
  [remap : (& remap AstProgramCompactionRemap)]
  [id : i64]) : i64
  (let
    [base : i64 remap.shared-type-base]
    (if (< id base)
      (begin
        (cfg compile-profile (ast-compaction-profile-note-shared-type! id))
        id)
      (let
        [type-map-address : u64 remap.type-map-address]
        [slot : i64 (- id base)]
        [cached : i32 (ast-compaction-map-ref type-map-address slot)]
        (if (> cached 0)
          (cast (- cached 1) : i64)
          (let
            [source-ty : AstType
              (ast-compaction-remap-source-type-get remap id)]
            [new-ty : AstType (ast-compaction-remap-type remap source-ty)]
            [new-id : i64
              (ast-compaction-remap-dest-type-push remap (& new-ty))]
            (ast-compaction-map-set!
              type-map-address
              slot
              (cast (+ new-id 1) : i32))
            new-id))))))

(define (ast-compaction-remap-maybe-type
  [remap : (& remap AstProgramCompactionRemap)]
  [maybe-ty : AstMaybeType]) : AstMaybeType
  (match maybe-ty
    [(No) No]
    [(Some ty) (Some (ast-compaction-remap-type remap ty))]))

(define (ast-compaction-remap-param-list
  [remap : (& remap AstProgramCompactionRemap)]
  [params : AstParamList]) : AstParamList
  (ast-param-list-map params ast-compaction-remap-type remap))

(define (ast-compaction-remap-macro-param
  [remap : (& remap AstProgramCompactionRemap)]
  [param : AstMacroParam]) : AstMacroParam
  (match param
    [(Param name ty variadic type-kinds)
      (Param
        name
        (ast-compaction-remap-type remap ty)
        variadic
        (ast-compaction-copy-macro-type-kind-list (& type-kinds)))]))

(define (ast-compaction-copy-macro-type-kind-list
  [kinds : (& kinds AstMacroTypeKindList)]) : AstMacroTypeKindList
  (ast-macro-type-kind-list-copy kinds))

(define (ast-compaction-remap-macro-param-list
  [remap : (& remap AstProgramCompactionRemap)]
  [params : (& AstMacroParamList)]) : AstMacroParamList
  (let
    [out : AstMacroParamList
      (ast-macro-param-list-with-capacity (ast-macro-param-list-len params))]
    (ast-compaction-remap-macro-param-list-into remap params 0 (&mut out))
    out))

(define (ast-compaction-remap-macro-param-list-into
  [remap : (& remap AstProgramCompactionRemap)]
  [params : (& params AstMacroParamList)]
  [index : i64]
  [out : (&mut out AstMacroParamList)]) : unit
  (unless
    (>= index (ast-macro-param-list-len params))
    (ast-macro-param-list-push
      out
      (ast-compaction-remap-macro-param
        remap
        (ast-macro-param-list-get params index (ast-macro-param-fallback))))
    (ast-compaction-remap-macro-param-list-into remap params (+ index 1) out)))

(define (ast-compaction-remap-field-def
  [remap : (& remap AstProgramCompactionRemap)]
  [field : AstFieldDef]) : AstFieldDef
  (match field
    [(Def name ty cleanup opaque?)
      (Def
        name
        (ast-compaction-remap-type remap ty)
        (ast-compaction-remap-field-cleanup cleanup)
        opaque?)]))

(define (ast-compaction-remap-field-cleanup [cleanup : AstFieldCleanup]) : AstFieldCleanup
  (match cleanup
    [(No) No]
    [(Fn name) (Fn name)]
    [(Owned) Owned]))

(define (ast-compaction-remap-field-def-list-into
  [remap : (& remap AstProgramCompactionRemap)]
  [fields : (& fields AstFieldDefList)]
  [index : i64]
  [out : (&mut out AstFieldDefList)]) : unit
  (unless
    (>= index (ast-field-def-list-len fields))
    (ast-field-def-list-push
      out
      (ast-compaction-remap-field-def
        remap
        (ast-field-def-list-get fields index (ast-field-def-fallback))))
    (ast-compaction-remap-field-def-list-into remap fields (+ index 1) out)))

(define (ast-compaction-remap-field-def-list
  [remap : (& remap AstProgramCompactionRemap)]
  [fields : (& AstFieldDefList)]) : AstFieldDefList
  (let
    [out : AstFieldDefList
      (ast-field-def-list-with-capacity (ast-field-def-list-len fields))]
    (ast-compaction-remap-field-def-list-into remap fields 0 (&mut out))
    out))

(define (ast-compaction-remap-extern-abi
  [remap : (& remap AstProgramCompactionRemap)]
  [abi : (& AstExternAbi)]) : AstExternAbi
  (match (deref abi)
    [(C) C]
    [(CVarargsOpen) CVarargsOpen]
    [(CVarargsTyped ty) (CVarargsTyped (ast-compaction-remap-type remap ty))]
    [(TypeLisp) TypeLisp]))

(define (ast-compaction-remap-extern-link-input
  [input : (& AstExternLinkInput)]) : AstExternLinkInput
  (match input
    [(Lib name) (Lib (string.copy name))]
    [(Search dir) (Search (string.copy dir))]
    [(Arg arg) (Arg (string.copy arg))]))

(define (ast-compaction-remap-extern-link-input-list-into
  [inputs : (& inputs AstExternLinkInputList)]
  [index : i64]
  [out : (&mut out AstExternLinkInputList)]) : unit
  (unless
    (>= index (ast-extern-link-input-list-len inputs))
    (ast-extern-link-input-list-push
      out
      (ast-compaction-remap-extern-link-input
        (&
          (ast-extern-link-input-list-get
            inputs
            index
            (ast-extern-link-input-fallback)))))
    (ast-compaction-remap-extern-link-input-list-into inputs (+ index 1) out)))

(define (ast-compaction-remap-extern-link-input-list
  [inputs : (& AstExternLinkInputList)]) : AstExternLinkInputList
  (let
    [out : AstExternLinkInputList
      (ast-extern-link-input-list-with-capacity
        (ast-extern-link-input-list-len inputs))]
    (ast-compaction-remap-extern-link-input-list-into inputs 0 (&mut out))
    out))

(define (ast-compaction-remap-imported-spmd-metadata
  [remap : (& remap AstProgramCompactionRemap)]
  [metadata : (& AstImportedSpmdMetadata)]) : AstImportedSpmdMetadata
  (match metadata
    [(No) No]
    [(Package owner version name callables)
      (Package
        (ast-compaction-copy-string (string.copy owner))
        (ast-compaction-copy-string (string.copy version))
        name
        (box (ast-imported-spmd-callable-list-clone (& (deref callables)))))]
    [(Inline params ret body-id)
      (Inline
        (ast-compaction-remap-param-list remap (clone-ast-param-list params))
        (ast-compaction-remap-type remap ret)
        (ast-compaction-remap-expr-id remap body-id))]))

(define (ast-compaction-remap-extern-metadata
  [remap : (& remap AstProgramCompactionRemap)]
  [metadata : (& AstExternMetadata)]) : AstExternMetadata
  (match metadata
    [(Metadata abi symbol links flags imported-spmd)
      (Metadata
        (ast-compaction-remap-extern-abi remap (& abi))
        symbol
        (ast-compaction-remap-extern-link-input-list (& links))
        flags
        (ast-compaction-remap-imported-spmd-metadata remap (& imported-spmd)))]))

(define (ast-compaction-remap-variant-payload-cleanup
  [cleanup : AstVariantPayloadCleanup]) : AstVariantPayloadCleanup
  (match cleanup
    [(No) No]
    [(Fn name) (Fn name)]
    [(Owned) Owned]))

(define (ast-compaction-remap-variant-payload-cleanup-list
  [cleanups : (& AstVariantPayloadCleanupList)]) : AstVariantPayloadCleanupList
  (let
    [out : AstVariantPayloadCleanupList
      (ast-variant-payload-cleanup-list-with-capacity
        (ast-variant-payload-cleanup-list-len cleanups))]
    (ast-compaction-remap-variant-payload-cleanup-list-into
      cleanups
      0
      (&mut out))
    out))

(define (ast-compaction-remap-variant-payload-cleanup-list-into
  [cleanups : (& cleanups AstVariantPayloadCleanupList)]
  [index : i64]
  [out : (&mut out AstVariantPayloadCleanupList)]) : unit
  (unless
    (>= index (ast-variant-payload-cleanup-list-len cleanups))
    (ast-variant-payload-cleanup-list-push
      out
      (ast-compaction-remap-variant-payload-cleanup
        (ast-variant-payload-cleanup-list-get
          cleanups
          index
          (ast-variant-payload-cleanup-fallback))))
    (ast-compaction-remap-variant-payload-cleanup-list-into
      cleanups
      (+ index 1)
      out)))

(define (ast-compaction-remap-variant-def
  [remap : (& remap AstProgramCompactionRemap)]
  [variant : AstVariantDef]) : AstVariantDef
  (match variant
    [(Def name fields cleanups)
      (Def
        name
        (ast-compaction-remap-type-list remap fields)
        (ast-compaction-remap-variant-payload-cleanup-list (& cleanups)))]))

(define (ast-compaction-remap-variant-def-list
  [remap : (& remap AstProgramCompactionRemap)]
  [variants : (& AstVariantDefList)]) : AstVariantDefList
  (let
    [out : AstVariantDefList
      (ast-variant-def-list-with-capacity (ast-variant-def-list-len variants))]
    (ast-compaction-remap-variant-def-list-into remap variants 0 (&mut out))
    out))

(define (ast-compaction-remap-variant-def-list-into
  [remap : (& remap AstProgramCompactionRemap)]
  [variants : (& variants AstVariantDefList)]
  [index : i64]
  [out : (&mut out AstVariantDefList)]) : unit
  (unless
    (>= index (ast-variant-def-list-len variants))
    (ast-variant-def-list-push
      out
      (ast-compaction-remap-variant-def
        remap
        (ast-variant-def-list-get variants index (ast-variant-def-fallback))))
    (ast-compaction-remap-variant-def-list-into remap variants (+ index 1) out)))

(define (ast-compaction-remap-struct-cleanup [cleanup : AstStructCleanup]) : AstStructCleanup
  (match cleanup
    [(No) No]
    [(Fn name) (Fn name)]))

(define (ast-compaction-remap-enum-cleanup [cleanup : AstEnumCleanup]) : AstEnumCleanup
  (match cleanup
    [(No) No]
    [(Fn name) (Fn name)]))

(define (ast-compaction-remap-import-kind
  [remap : (& remap AstProgramCompactionRemap)]
  [kind : AstImportKind]) : AstImportKind
  (match kind
    [(Module) Module]
    [(ModuleAll) ModuleAll]
    [(ModuleItem item) (ModuleItem item)]
    [(Macro call module-name)
      (Macro
        (ast-compaction-remap-expr-id remap call)
        (ast-compaction-remap-maybe-module-name module-name))]
    [(MacroDecls call module-name)
      (MacroDecls
        (ast-compaction-remap-expr-id remap call)
        (ast-compaction-remap-maybe-module-name module-name))]))

(define (ast-compaction-remap-maybe-module-name
  [module-name : AstMaybeModuleName]) : AstMaybeModuleName
  (match module-name
    [(No) No]
    [(Some name) (Some name)]))

(define (ast-compaction-remap-maybe-import-alias [alias : AstMaybeImportAlias]) : AstMaybeImportAlias
  (match alias
    [(No) No]
    [(Some name) (Some name)]))

(define (ast-compaction-remap-import-spec
  [remap : (& remap AstProgramCompactionRemap)]
  [spec : AstImportSpec]) : AstImportSpec
  (match spec
    [(Spec kind path module-name alias span)
      (Spec
        (ast-compaction-remap-import-kind remap kind)
        (ast-compaction-copy-string path)
        (ast-compaction-remap-maybe-module-name module-name)
        (ast-compaction-remap-maybe-import-alias alias)
        (box (__tl-box-place span)))]))

(define (ast-compaction-remap-dispatch-variant [variant : AstDispatchVariant]) : AstDispatchVariant
  (match variant
    [(Variant isa name) (Variant isa name)]))

(define (ast-compaction-remap-dispatch-variant-list-into
  [variants : (& variants AstDispatchVariantList)]
  [index : i64]
  [out : (&mut out AstDispatchVariantList)]) : unit
  (unless
    (>= index (ast-dispatch-variant-list-len variants))
    (ast-dispatch-variant-list-push
      out
      (ast-compaction-remap-dispatch-variant
        (ast-dispatch-variant-list-get
          variants
          index
          (ast-dispatch-variant-fallback))))
    (ast-compaction-remap-dispatch-variant-list-into variants (+ index 1) out)))

(define (ast-compaction-remap-dispatch-variant-list
  [variants : (& AstDispatchVariantList)]) : AstDispatchVariantList
  (let
    [out : AstDispatchVariantList
      (ast-dispatch-variant-list-with-capacity
        (ast-dispatch-variant-list-len variants))]
    (ast-compaction-remap-dispatch-variant-list-into variants 0 (&mut out))
    out))

(define (ast-compaction-remap-literal [lit : AstLiteral]) : AstLiteral
  (match lit
    [(Int value text) (Int value (ast-compaction-copy-string text))]
    [(Float text) (Float (ast-compaction-copy-string text))]
    [(Bool value) (Bool value)]
    [(Char value) (Char value)]
    [(String string-id) (String string-id)]
    [(Unit) Unit]))

;; Literal and binary-data hooks for the schema map in ast-compaction-remap-expr.
(defmacro (ast-compaction-remap-literal-hook [_remap : Expr] [lit : Expr]) : Expr
  `(ast-compaction-remap-literal ,lit))

(defmacro (ast-compaction-remap-bytes-hook [_remap : Expr] [bytes : Expr]) : Expr
  `(ast-compaction-copy-string ,bytes))

(define (ast-compaction-remap-pattern
  [remap : (& remap AstProgramCompactionRemap)]
  [pattern : AstPattern]) : AstPattern
  (match pattern
    [(Var name maybe-ty)
      (Var name (ast-compaction-remap-maybe-type remap maybe-ty))]
    [(Tuple items)
      (Tuple (box (ast-compaction-remap-pattern-list remap (& (deref items)))))]
    [(Array items)
      (Array (box (ast-compaction-remap-pattern-list remap (& (deref items)))))]
    [(Slice items has-rest)
      (Slice
        (box (ast-compaction-remap-pattern-list remap (& (deref items))))
        has-rest)]
    [(Wildcard) Wildcard]
    [(Binding name) (Binding name)]
    [(Variant name items)
      (Variant
        name
        (box (ast-compaction-remap-pattern-list remap (& (deref items)))))]
    [(Literal lit) (Literal (ast-compaction-remap-literal lit))]
    [(Or items)
      (Or (box (ast-compaction-remap-pattern-list remap (& (deref items)))))]
    [(Fields items)
      (Fields (box (ast-compaction-remap-pattern-list remap (& (deref items)))))]
    [(Field name items)
      (Field
        name
        (box (ast-compaction-remap-pattern-list remap (& (deref items)))))]))

(define (ast-compaction-remap-pattern-list-into
  [remap : (& remap AstProgramCompactionRemap)]
  [patterns : (& patterns AstPatternList)]
  [index : i64]
  [out : (&mut out AstPatternList)]) : unit
  (unless
    (>= index (ast-pattern-list-len patterns))
    (ast-pattern-list-push
      out
      (ast-compaction-remap-pattern
        remap
        (ast-pattern-list-get patterns index (ast-pattern-fallback))))
    (ast-compaction-remap-pattern-list-into remap patterns (+ index 1) out)))

(define (ast-compaction-remap-pattern-list
  [remap : (& remap AstProgramCompactionRemap)]
  [patterns : (& AstPatternList)]) : AstPatternList
  (let
    [out : AstPatternList
      (ast-pattern-list-with-capacity (ast-pattern-list-len patterns))]
    (ast-compaction-remap-pattern-list-into remap patterns 0 (&mut out))
    out))

(define (ast-compaction-remap-expr-list
  [remap : (& remap AstProgramCompactionRemap)]
  [exprs : AstExprList]) : AstExprList
  (ast-expr-list-map exprs ast-compaction-remap-expr-id remap))

(define (ast-compaction-remap-expr
  [remap : (& remap AstProgramCompactionRemap)]
  [expr : AstExpr]) : AstExpr
  (ast-expr-map-children
    expr
    ast-compaction-remap-expr-id
    ast-compaction-remap-type-id
    ast-compaction-remap-type
    ast-compaction-remap-pattern
    ast-compaction-remap-literal-hook
    ast-compaction-remap-bytes-hook
    remap))

(define (ast-compaction-remap-expr-id
  [remap : (& remap AstProgramCompactionRemap)]
  [id : i64]) : i64
  (let
    [base : i64 remap.shared-expr-base]
    (if (< id base)
      (begin
        (cfg compile-profile (ast-compaction-profile-note-source-expr!))
        id)
      (let
        ;; Both map storage and source span segments stay fixed across the
        ;; recursive walk; retain this exact slot through its eventual write.
        [slot : (MutPtr i32) (ast-compaction-expr-map-slot remap (- id base))]
        [cached : i32
          (unsafe
            (ptr-read slot))]
        [persist? : bool remap.persist-in-place]
        (if (>= (cast cached : i64) ast-compaction-forwarded-tag)
          (if persist?
            id
            (- (cast cached : i64) ast-compaction-forwarded-tag))
          (if persist?
            ;; Mark BEFORE descending: a shared subgraph reached twice must
            ;; return its id on the second visit rather than rebuild, and a
            ;; re-entrant edge must not recurse forever. The direct source-row
            ;; view remains valid while descendants rewrite other rows because
            ;; segments never relocate. A re-entrant edge observes this mark
            ;; and returns without rewriting its ancestor; only after the
            ;; exhaustive walk has produced `owned-expr` do we rewrite this
            ;; exact row and end the view.
            (let
              [_mark : unit
                (begin
                  (unsafe
                    (ptr-write! slot (cast ast-compaction-forwarded-tag : i32)))
                  (cfg
                    compile-profile
                    (ast-compaction-profile-note-survivor-expr!)))]
              [owned-expr : AstExpr
                (ast-compaction-remap-expr
                  remap
                  (ast-expr-segment-bases-shared-view
                    remap.source-expr-bases
                    id))]
              (ast-compaction-remap-dest-expr-set! remap id owned-expr)
              id)
            (let
              ;; A consuming walk reads the provenance before forwarding
              ;; overwrites this id's slot.
              [source-slot : i64
                (ast-expr-span-slot-get-from-bases
                  (__tl-project-field
                    (ast-expr-pool-cell-read remap.source-pools.expr-pool)
                    span-slot-segment-bases)
                  id)]
              [new-expr : AstExpr
                (ast-compaction-remap-expr
                  remap
                  (ast-expr-segment-bases-shared-view
                    remap.source-expr-bases
                    id))]
              [new-id : i64
                (ast-compaction-remap-dest-expr-push remap new-expr)]
              (ast-compaction-copy-provenance! remap id source-slot new-id)
              (unsafe
                (ptr-write!
                  slot
                  (cast (+ new-id ast-compaction-forwarded-tag) : i32)))
              new-id)))))))

(define (ast-string-same-storage? [left : (& left str)] [right : (& right str)]) : bool
  (and
    (= (string.string-length left) (string.string-length right))
    (unsafe
      (= (ptr->int (string-data left)) (ptr->int (string-data right))))))

;; Every declaration one macro expansion generates carries the same identity-key
;; String (macro-wrap-generated-decls shares it), and a key can run to hundreds
;; of KB. The compaction copies such a key once and hands the later declarations
;; the same copy, as the source shared it. A key with the storage of the last
;; key copied is the same immutable text, so sharing its copy is unobservable.
(define (ast-compaction-copy-generated-key
  [remap : (& remap AstProgramCompactionRemap)]
  [key : String]) : String
  (unsafe
    (let
      [slots : (MutPtr String)
        (int->ptr remap.generated-key-cache-address : (MutPtr String))]
      [cached-source : String (ptr-read slots)]
      (if (ast-string-same-storage? (& key) (& cached-source))
        (ptr-read (ptr-offset slots 1))
        (let
          [copy : String (string.copy (& key))]
          (ptr-write! slots key)
          (ptr-write! (ptr-offset slots 1) (ast-global-shared-view copy))
          copy)))))

(define (ast-compaction-remap-generated-meta
  [remap : (& remap AstProgramCompactionRemap)]
  [meta : (& AstGeneratedDeclMeta)]) : AstGeneratedDeclMeta
  (match (owned_view.compiler-owned-reference-shared-view meta)
    [(No) No]
    [(Some generator item args key)
      (Some
        (ast-compaction-copy-string generator)
        (ast-compaction-copy-string item)
        (ast-compaction-remap-expr-list remap args)
        (ast-compaction-copy-generated-key remap key))]))

(define (ast-compaction-remap-decl-meta
  [remap : (& remap AstProgramCompactionRemap)]
  [meta : (& AstDeclMeta)]) : AstDeclMeta
  (match (__tl-box-place meta.value)
    [(Runtime markers) (ast-decl-meta-runtime-with-aggregate-markers markers)]
    [(Comptime generated markers)
      (AstDeclMeta
        (box
          (AstDeclMetaValue.Comptime
            (ast-compaction-remap-generated-meta remap (& generated))
            markers)))]))

(define (ast-compaction-remap-test-metadata [metadata : AstTestMetadata]) : AstTestMetadata
  (match (__tl-box-place metadata.value)
    [(None) (ast-test-metadata-none-shared-view)]
    [(Metadata ignore-reason slow timeout-ms should-fail)
      (AstTestMetadata
        (box
          (AstTestMetadataValue.Metadata
            (match ignore-reason
              [(No) No]
              [(Some reason) (Some (ast-compaction-copy-string reason))])
            slow
            timeout-ms
            (ast-compaction-copy-string should-fail))))]))

(define (ast-compaction-remap-decl
  [remap : (& remap AstProgramCompactionRemap)]
  [decl : (& AstDecl)]) : AstDecl
  (match (owned_view.compiler-owned-reference-shared-view decl)
    [(Module name) (Module name)]
    [(ModuleBody name body)
      (ModuleBody
        name
        (box (ast-compaction-remap-decl-list remap (deref body))))]
    [(Def decl-meta name maybe-ty value)
      (Def
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-compaction-remap-maybe-type remap maybe-ty)
        (ast-compaction-remap-expr-id remap value))]
    [(DefFn decl-meta name params ret body metadata)
      (DefFn
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-compaction-remap-param-list remap params)
        (ast-compaction-remap-type remap ret)
        (ast-compaction-remap-expr-id remap body)
        (ast-fn-metadata-clone (& metadata)))]
    [(DefMacro decl-meta name params ret body)
      (DefMacro
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-compaction-remap-macro-param-list remap (& params))
        (ast-compaction-remap-type remap ret)
        (ast-compaction-remap-expr-id remap body))]
    [(Extern decl-meta name kind metadata ty)
      (Extern
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        kind
        (box (ast-compaction-remap-extern-metadata remap (& (deref metadata))))
        (ast-compaction-remap-type remap ty))]
    [(DefEnum decl-meta name cleanup variants)
      (DefEnum
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-compaction-remap-enum-cleanup cleanup)
        (ast-compaction-remap-variant-def-list remap (& variants)))]
    [(DefEnumLifetimes decl-meta name lifetimes cleanup variants)
      (DefEnumLifetimes
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-lifetime-list-copy (& lifetimes))
        (ast-compaction-remap-enum-cleanup cleanup)
        (ast-compaction-remap-variant-def-list remap (& variants)))]
    [(DefStruct decl-meta name repr cleanup fields)
      (DefStruct
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-struct-repr-copy (& repr))
        (ast-compaction-remap-struct-cleanup cleanup)
        (ast-compaction-remap-field-def-list remap (& fields)))]
    [(DefStructLifetimes decl-meta name lifetimes repr cleanup fields)
      (DefStructLifetimes
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-lifetime-list-copy (& lifetimes))
        (ast-struct-repr-copy (& repr))
        (ast-compaction-remap-struct-cleanup cleanup)
        (ast-compaction-remap-field-def-list remap (& fields)))]
    [(Import decl-meta spec)
      (Import
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        (ast-compaction-remap-import-spec remap spec))]
    [(IncludeStr name path) (IncludeStr name (ast-compaction-copy-string path))]
    [(IncludeStrComptime name path)
      (IncludeStrComptime name (ast-compaction-copy-string path))]
    [(IncludeStrLzss name path)
      (IncludeStrLzss name (ast-compaction-copy-string path))]
    [(IncludeBin name path) (IncludeBin name (ast-compaction-copy-string path))]
    [(DefDispatch decl-meta name variants)
      (DefDispatch
        (ast-compaction-remap-decl-meta remap (& decl-meta))
        name
        (ast-compaction-remap-dispatch-variant-list (& variants)))]
    [(Test name body metadata span)
      (Test
        name
        (ast-compaction-remap-expr-id remap body)
        (ast-compaction-remap-test-metadata metadata)
        span)]
    [(Unsafe inner)
      (Unsafe (box (ast-compaction-remap-decl remap (& (deref inner)))))]))

(define (ast-parsed-payload-remap
  [pools : AstNodePoolContext]
  [key-cache : u64]) : AstProgramCompactionRemap
  ;; Every child ID already belongs to this pool. Only inline payloads cross
  ;; the file-scratch boundary, so no forwarding map or ID traversal is needed.
  (AstProgramCompactionRemap
    pools
    pools
    0
    0
    0
    (ast-node-pool-context-expr-segment-bases pools)
    (ast-node-pool-context-expr-len pools)
    (ast-node-pool-context-type-len pools)
    false
    key-cache))

(define (ast-persist-parsed-decls
  [pools : AstNodePoolContext]
  [slots : (& slots (__tl_dyn-array AstDecl))]
  [count : i64]) : AstDeclList
  (let
    [out : AstDeclList (ast-decl-list-with-capacity count)]
    [key-cache : (Array String 2) (array "" "")]
    [remap : AstProgramCompactionRemap
      (ast-parsed-payload-remap
        pools
        (unsafe
          (ptr->int (__tl_array-data key-cache))))]
    (for [i (iterator.range 0 count)]
      (let
        [decl : AstDecl (owned_view.compiler-owned-element-view slots i)]
        (match decl
          ;; Inner lists commit first. Box their final list without changing the
          ;; storage key used for declaration spans and semantic occurrences.
          [(ModuleBody name body)
            (ast-decl-list-push
              (&mut out)
              (ast-decl-module-body-id name (deref body)))]
          [_
            (ast-decl-list-push
              (&mut out)
              (ast-compaction-remap-decl (& remap) (& decl)))])))
    out))

(define (ast-persist-parsed-expr-payloads!
  [pools : AstNodePoolContext]
  [start : i64]) : unit
  (let
    [remap : AstProgramCompactionRemap (ast-parsed-payload-remap pools 0)]
    [index : i64 start]
    (while (< index remap.shared-expr-base)
      (let
        [segment : i64 (shr index ast-expr-node-pool-segment-shift)]
        [boundary : i64 (* (+ segment 1) ast-expr-node-pool-segment-size)]
        [end : i64
          (if (< boundary remap.shared-expr-base)
            boundary
            remap.shared-expr-base)]
        [base : i64
          (unsafe
            (ptr-read
              (ptr-offset
                (int->ptr remap.source-expr-bases : (Ptr i64))
                segment)))]
        [address : i64 (+ base (* index (ast-expr-node-bytes)))]
        (while (< index end)
          (unsafe
            (let
              [ptr : (MutPtr AstExpr) (int->ptr address : (MutPtr AstExpr))]
              (match (ptr-read ptr)
                ;; These common rows carry only IDs or scalars. Every other
                ;; variant goes through the exhaustive AST payload copier.
                [(or (Var _) (Binary _ _ _) (Unary _ _) (If _ _ _)
                     (StructGet _ _) (BoxGet _) (Borrow _ _ _))
                  unit]
                [(Call callee args)
                  (ptr-write! ptr (Call callee (clone-ast-expr-list (& args))))]
                [_
                  (ptr-write!
                    ptr
                    (ast-compaction-remap-expr (& remap) (ptr-read ptr)))])))
          (+= address (ast-expr-node-bytes))
          (+= index 1))))))

(define (ast-compaction-remap-decl-list
  [remap : (& remap AstProgramCompactionRemap)]
  [decls : AstDeclList]) : AstDeclList
  ;; Index cursor rather than `ast-decl-list-step`: every row is handed to
  ;; `ast-compaction-remap-decl` anyway, so the step result's 144 B and its
  ;; extra row copy buy nothing.
  (let
    [count : i64 (ast-decl-list-len (& decls))]
    [decl-offset : i64 decls.offset]
    [decl-slots : (__tl_dyn-array AstDecl) decls.slots]
    [out : AstDeclList (ast-decl-list-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (ast-decl-list-push
        (&mut out)
        (ast-compaction-remap-decl
          remap
          (& (array-ref decl-slots (+ decl-offset index))))))
    out))

(define (ast-compaction-remap-program
  [remap : (& remap AstProgramCompactionRemap)]
  [program : (& AstProgram)]) : AstProgram
  (match (owned_view.compiler-owned-reference-shared-view program)
    [(Program decls)
      (Program (box (ast-compaction-remap-decl-list remap (deref decls))))]))

;: Copy `program` from `source-pools` into a reset `dest-pools`, remapping every
;: reachable expression id and recursive type id into dense destination ids.
;: `dest-pools` is expected to be distinct from `source-pools`.
;: `consume-source-spans?` permits reusing source span slots for forwarding ids.
;: Only a caller that retires the source without reading its provenance again
;: may pass true. The ordinary path leaves the source unchanged.
(define (ast-program-compact-with-pools
  [source-pools : AstNodePoolContext]
  [dest-pools : AstNodePoolContext]
  [program : (& AstProgram)]
  [consume-source-spans? : bool]) : AstProgramCompaction
  (ast-node-pool-context-reset-to! dest-pools 0 0)
  ;; A destination semantic node gets one canonical record, from the first
  ;; wrapper the traversal reaches, and copies a distinct source node that
  ;; normally owns one already, so the source's record count is the expected
  ;; size. Reserving it sizes the first record segment once instead of
  ;; doubling it through the small sizes, whose copies would stay dead in the
  ;; destination arena for the rest of the compile. It is only a hint: growth
  ;; stays checked, and the reserve never exceeds one segment or the record
  ;; count the source already holds.
  (let
    [expr-cell : (MutPtr AstExprNodePoolState)
      (ast-expr-pool-cell-ptr dest-pools.expr-pool)]
    [next : AstExprNodePoolState
      (unsafe
        (ptr-read expr-cell))]
    (ast-expr-node-pool-state-canonical-records-reserve-in-place!
      (&mut next)
      (ast-node-pool-context-expr-canonical-span-count source-pools))
    (unsafe
      (ptr-write! expr-cell next)))
  (ast-node-pool-compat-context-sync-installed!)
  (let
    [prev-arena : i64 (arena.tl_arena_current)]
    [map-arena : i64 (arena.tl_arena_make)]
    [_set-map-arena : unit
      (unsafe
        (arena.tl_arena_set map-arena))]
    [expr-map : (__tl_dyn-array i32)
      (ast-compaction-id-map-create
        (let
          [count : i64 (ast-node-pool-context-expr-len source-pools)]
          (if consume-source-spans?
            0
            count)))]
    [type-map : (__tl_dyn-array i32)
      (ast-compaction-id-map-create
        (ast-node-pool-context-type-len source-pools))]
    [key-cache : (Array String 2) (array "" "")]
    [remap : AstProgramCompactionRemap
      (AstProgramCompactionRemap
        source-pools
        dest-pools
        (ast-i32-array-address expr-map)
        (if consume-source-spans?
          (__tl-project-field
            (ast-expr-pool-cell-read source-pools.expr-pool)
            span-slot-segment-bases)
          0)
        (ast-i32-array-address type-map)
        (ast-node-pool-context-expr-segment-bases source-pools)
        0
        0
        false
        (unsafe
          (ptr->int (__tl_array-data key-cache))))]
    [dest-arena : i64 (ast-node-pool-context-base-arena dest-pools)]
    [out-program : AstProgram
      (begin
        (unsafe
          (arena.tl_arena_set dest-arena))
        (let
          [out : AstProgram (ast-compaction-remap-program remap program)]
          ;; All source views share this stable base table. Poison it in test
          ;; builds so a later provenance read fails before interpreting a
          ;; forwarding id as a span record, including through an older view.
          (cfg
            test
            (when
              consume-source-spans?
              (for [segment
                (iterator.range
                  0
                  (__tl-project-field
                    (ast-expr-pool-cell-read source-pools.expr-pool)
                    segment-count))]
                (unsafe
                  (ptr-write!
                    (ptr-offset
                      (int->ptr remap.expr-forwarding-slots : (MutPtr i64))
                      segment)
                    0)))))
          (unsafe
            (arena.tl_arena_set prev-arena))
          out))]
    (unsafe
      (arena.tl_arena_destroy map-arena))
    (AstProgramCompaction
      out-program
      (ast-node-pool-context-snapshot dest-pools))))

;: Copy `program` into the existing tail of `dest-pools`, sharing every source
;: id below the given bases and remapping the rest. Ids below a base are
;: already resident in `dest-pools` with destination-owned payloads, so they are
;: returned unchanged and never descended into; the id maps only cover
;: `[base, len)`. `ast-program-copy-append-with-pools` is this with both bases
;: at zero.
(define (ast-program-copy-append-above-with-pools
  [source-pools : AstNodePoolContext]
  [dest-pools : AstNodePoolContext]
  [program : (& AstProgram)]
  [shared-expr-base : i64]
  [shared-type-base : i64]) : AstProgramCompaction
  (let
    [prev-arena : i64 (arena.tl_arena_current)]
    [map-arena : i64 (arena.tl_arena_make)]
    [_set-map-arena : unit
      (unsafe
        (arena.tl_arena_set map-arena))]
    [expr-map : (__tl_dyn-array i32)
      (ast-compaction-id-map-create
        (- (ast-node-pool-context-expr-len source-pools) shared-expr-base))]
    [type-map : (__tl_dyn-array i32)
      (ast-compaction-id-map-create
        (- (ast-node-pool-context-type-len source-pools) shared-type-base))]
    [_restore-map-arena : unit
      (unsafe
        (arena.tl_arena_set prev-arena))]
    [out : AstProgramCompaction
      (ast-program-copy-append-above-with-maps
        source-pools
        dest-pools
        program
        shared-expr-base
        shared-type-base
        (ast-i32-array-address expr-map)
        (ast-i32-array-address type-map)
        false)]
    (unsafe
      (arena.tl_arena_destroy map-arena))
    out))

;: `ast-program-copy-append-above-with-pools` with the id maps supplied by the
;: caller. A caller that already owns a short-lived arena (the per-declaration
;: macro generation) allocates them there and saves the reserve/release syscall
;: pair a private map arena costs.
;: The maps must be zero-filled: zero is the "unseen"/"unvisited" sentinel.
;: Their addresses point directly at fixed-length backing storage and must stay
;: valid until this copy and every escape-persistence walk using the maps ends.
;:
;: With `persist-in-place`, expression rows at or above `shared-expr-base` are
;: rewritten in place instead of appended, so `dest-pools` does not grow and
;: every id in `program` survives unchanged. Only a caller that owns those ids
;: outright -- because its own transient scope created them and nothing
;: committed can reference them yet -- may pass true.
(define (ast-program-copy-append-above-with-maps
  [source-pools : AstNodePoolContext]
  [dest-pools : AstNodePoolContext]
  [program : (& AstProgram)]
  [shared-expr-base : i64]
  [shared-type-base : i64]
  [expr-map-address : u64]
  [type-map-address : u64]
  [persist-in-place : bool]) : AstProgramCompaction
  (let
    [prev-arena : i64 (arena.tl_arena_current)]
    [key-cache : (Array String 2) (array "" "")]
    [remap : AstProgramCompactionRemap
      (AstProgramCompactionRemap
        source-pools
        dest-pools
        expr-map-address
        0
        type-map-address
        (ast-node-pool-context-expr-segment-bases source-pools)
        shared-expr-base
        shared-type-base
        persist-in-place
        (unsafe
          (ptr->int (__tl_array-data key-cache))))]
    [dest-arena : i64 (ast-node-pool-context-payload-arena dest-pools)]
    [out-program : AstProgram
      (begin
        (unsafe
          (arena.tl_arena_set dest-arena))
        (let
          [out : AstProgram (ast-compaction-remap-program remap program)]
          (unsafe
            (arena.tl_arena_set prev-arena))
          out))]
    (AstProgramCompaction
      out-program
      (ast-node-pool-context-snapshot dest-pools))))

;: Copy `program` into the existing tail of `dest-pools`, remapping every
;: reachable source id without discarding declarations already copied there.
;: This is the per-file loader counterpart to whole-program compaction.
(define (ast-program-copy-append-with-pools
  [source-pools : AstNodePoolContext]
  [dest-pools : AstNodePoolContext]
  [program : (& AstProgram)]) : AstProgramCompaction
  (ast-program-copy-append-above-with-pools source-pools dest-pools program 0 0))

(define (ast-type-tag [ty : (& AstType)]) : i64
  (match ty
    [(I64) 1]
    [(I32) 2]
    [(I16) 3]
    [(I8) 4]
    [(U64) 5]
    [(U32) 6]
    [(U16) 7]
    [(U8) 8]
    [(F64) 9]
    [(F32) 10]
    [(Bool) 11]
    [(Char) 12]
    [(String) 13]
    [(Str) 30]
    [(Bytes) 35]
    [(Unit) 14]
    [(Never) 15]
    [(Expr) 16]
    [(ExprList) 29]
    [(Func _ _) 17]
    [(Tuple _) 18]
    [(Array _ _) 19]
    [(DynArray _) 20]
    [(Region _ _) 21]
    [(Ref _ _) 22]
    [(MutRef _ _) 23]
    [(Enum _) 24]
    [(Struct _) 25]
    [(Var _) 26]
    [(CFunc _ _) 38]
    [(Ptr _) 27]
    [(MutPtr _) 28]
    [(Box _) 31]
    [(EnumArgs _ _) 32]
    [(StructArgs _ _) 33]
    [(VarArgs _ _) 34]
    [(Slice _) 37]
    [(Invalidate _ _) 39]))

;; The id under the macro-expansion wrappers at ID, read in place without
;; copying wrapper rows.
(define (ast-expr-segment-bases-peel-id [segment-bases : i64] [id : i64]) : i64
  (let
    [cur : i64 id]
    (while (>= cur 0)
      (match (unsafe
        (ptr-read
          (int->ptr
            (+
              (ptr-read
                (ptr-offset
                  (int->ptr segment-bases : (Ptr i64))
                  (shr cur ast-expr-node-pool-segment-shift)))
              (* cur (ast-expr-node-bytes)))
            : (Ptr AstExpr))))
        [(MacroExpansion next _ _) (set! cur next)]
        [_ (return cur)]))
    cur))

(define (ast-expr-unspan [expr : (& AstExpr)]) : AstExpr
  (match expr
    [(MacroExpansion inner-id _ _)
      (ast-expr-unspan (& (ast-node-get inner-id)))]
    [_ (owned_view.compiler-owned-reference-shared-view expr)]))

(define (ast-expr-unspan-with-pools
  [pools : (& pools AstNodePoolContext)]
  [expr : (& AstExpr)]) : AstExpr
  (ast-expr-unspan-with-segment-bases
    (ast-node-pool-context-expr-segment-bases pools)
    expr))

(define (ast-expr-unspan-with-segment-bases
  [segment-bases : i64]
  [expr : (& AstExpr)]) : AstExpr
  ;; The walk uses constant stack space and never changes the owning pool.
  ;; Consume each stable row before selecting the next, then copy out the leaf.
  (let
    [current : AstExpr (owned_view.compiler-owned-reference-shared-view expr)]
    (while true
      ;; Only Copy wrapper IDs survive reassignment of this shallow snapshot.
      (match (& current)
        [(MacroExpansion inner-id _ _)
          (set!
            current
            (ast-expr-segment-bases-shared-view segment-bases inner-id))]
        [_ (return current)]))
    current))

(define (ast-struct-repr-c? [repr : (& repr AstStructRepr)]) : bool
  (match repr
    [(C _ _) true]
    [(Default) false]))

;; The field alignments of a struct without any.
(define ast-no-field-aligns-storage : (__tl_dyn-array i64)
  (__tl_make-array i64 0))

(define (ast-no-field-aligns) : AstFieldAligns
  (AstFieldAligns
    (unsafe
      (ptr-read (ptr-addr-of ast-no-field-aligns-storage)))))

;; The number of field alignment entries.
(define (ast-field-aligns-len [fields : (& fields AstFieldAligns)]) : i64
  (array-length fields.slots))

;; Field `index`'s declared alignment, or 0 past the last declared one.
(define (ast-field-aligns-ref
  [fields : (& fields AstFieldAligns)]
  [index : i64]) : i64
  (if (< index (array-length fields.slots))
    (array-ref fields.slots index)
    0))

;; `(:repr c)` without declared alignment.
(define (ast-struct-repr-c) : AstStructRepr
  (C 0 (ast-no-field-aligns)))

;; The struct's declared `(:align N)` value, or 0 when it has none.
(define (ast-struct-repr-declared-align [repr : (& repr AstStructRepr)]) : i64
  (match repr
    [(AstStructRepr.C align _) align]
    [(AstStructRepr.Default) 0]))

;; Field `index`'s declared `(:align N)` value, or 0 when it has none.
(define (ast-struct-repr-field-declared-align
  [repr : (& repr AstStructRepr)]
  [index : i64]) : i64
  (match repr
    [(C _ fields) (ast-field-aligns-ref fields index)]
    [(Default) 0]))

;; Whether the struct or any of its fields declares an alignment.
(define (ast-struct-repr-declares-align? [repr : (& repr AstStructRepr)]) : bool
  (match repr
    [(AstStructRepr.C align fields)
      (or (> align 0) (> (ast-field-aligns-len fields) 0))]
    [(AstStructRepr.Default) false]))

;; The first `count` field alignments of `fields` in fresh storage, padded
;; with absent entries.
(define (ast-field-aligns-copy
  [fields : (& fields AstFieldAligns)]
  [count : i64]) : AstFieldAligns
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref out index) (ast-field-aligns-ref fields index)))
    (AstFieldAligns out)))

;; `repr` with field `index` declaring `align`. The array grows only for a
;; nonzero `align`, so it never ends in an absent entry.
(define (ast-struct-repr-with-field-align
  [repr : AstStructRepr]
  [index : i64]
  [align : i64]) : AstStructRepr
  (if (= align 0)
    repr
    (match repr
      [(C struct-align fields)
        (let
          [out : AstFieldAligns (ast-field-aligns-copy (& fields) (+ index 1))]
          (set! (array-ref out.slots index) align)
          (C struct-align out))]
      [(Default) Default])))

;; A copy whose field array owns fresh storage, for moving a declaration into
;; another arena.
(define (ast-struct-repr-copy [repr : (& AstStructRepr)]) : AstStructRepr
  (match repr
    [(C align fields)
      (C
        align
        (if (= (ast-field-aligns-len (& fields)) 0)
          (ast-no-field-aligns)
          (ast-field-aligns-copy (& fields) (ast-field-aligns-len (& fields)))))]
    [(Default) Default]))

;; The shared cap on a declared `(:align N)` value: one page on both targets.
(define ast-declared-align-max : i64
  4096)

;; A literal `(:align N)` value: a power of two from 1 through the cap.
(define (ast-declared-align-valid? [align : i64]) : bool
  (and
    (> align 0)
    (<= align ast-declared-align-max)
    (= (bit-and align (- align 1)) 0)))

;; A stored declared alignment: absent (0) or a valid literal value.
(define (ast-declared-align-encodable? [align : i64]) : bool
  (or (= align 0) (ast-declared-align-valid? align)))

;; Package functions keep the internal convention of their separately compiled
;; bodies; only native externs use the platform C aggregate convention.
(define (ast-extern-abi-c? [abi : (& AstExternAbi)]) : bool
  (match abi
    [(or (C) (CVarargsOpen) (CVarargsTyped _)) true]
    [(TypeLisp) false]))

(define (ast-extern-abi-c-varargs? [abi : (& AstExternAbi)]) : bool
  (match abi
    [(or (CVarargsOpen) (CVarargsTyped _)) true]
    [(or (C) (TypeLisp)) false]))

(define (ast-extern-abi-c-varargs-open? [abi : (& AstExternAbi)]) : bool
  (match abi
    [(CVarargsOpen) true]
    [_ false]))

(define (ast-extern-abi-c-varargs-typed? [abi : (& AstExternAbi)]) : bool
  (match abi
    [(CVarargsTyped _) true]
    [_ false]))

(define (ast-extern-abi-varargs-tail-type [abi : AstExternAbi]) : AstType
  (match abi
    [(CVarargsTyped ty) ty]
    [_ (Unit)]))

(define (ast-lifetime-list-eq-at?
  [a : (& a AstLifetimeList)]
  [b : (& b AstLifetimeList)]
  [len : i64]) : bool
  (for [index (iterator.range 0 len)]
    (unless
      (= (array-ref a.slots index) (array-ref b.slots index))
      (return false))
    unit)
  true)

(define (ast-type-eq? [a : AstType] [b : AstType]) : bool
  (ast-type-children-eq?
    a
    b
    false
    (ast-node-pool-reader-type-segment-bases)
    ast-type-installed-ids-eq?))

(define (ast-extern-abi-eq? [a : (& AstExternAbi)] [b : (& AstExternAbi)]) : bool
  (match (owned_view.compiler-owned-reference-shared-view a)
    [(C)
      (match b
        [(C) true]
        [_ false])]
    [(CVarargsOpen)
      (match b
        [(CVarargsOpen) true]
        [_ false])]
    [(CVarargsTyped aty)
      (match (owned_view.compiler-owned-reference-shared-view b)
        [(CVarargsTyped bty) (ast-type-eq? aty bty)]
        [_ false])]
    [(TypeLisp)
      (match b
        [(TypeLisp) true]
        [_ false])]))

;; Read-only walk entry point: snapshot the type pool's segment-bases once, so
;; the recursive workers address nodes exactly as cheaply as `ty-node-get`.
;; Safe because these walkers never push, and pushes are what replace the cell.
(define (ast-type-eq-with-pools?
  [pools : AstNodePoolContext]
  [a : (& AstType)]
  [b : (& AstType)]) : bool
  (ast-type-eq-with-seg-bases?
    (ast-node-pool-context-type-segment-bases pools)
    (deref a)
    (deref b)))

(define (ast-type-eq-with-seg-bases?
  [seg-bases : i64]
  [a : AstType]
  [b : AstType]) : bool
  (if (not
    (=
      (unsafe
        (ptr-read (int->ptr (ast-place-address a) : (Ptr i64))))
      (unsafe
        (ptr-read (int->ptr (ast-place-address b) : (Ptr i64))))))
    false
    (ast-type-children-eq? a b false seg-bases ast-type-seg-ids-eq? seg-bases)))

(define (ast-type-erase-abi-lifetimes [bases : i64] [ty : AstType]) : AstType
  (match (& ty)
    [(or (Region _ inner) (Invalidate _ inner))
      (ast-type-erase-abi-lifetimes
        bases
        (ast-type-segment-bases-get bases inner))]
    [(EnumArgs name _) (Enum name)]
    [(StructArgs name _) (Struct name)]
    [(VarArgs name _) (Var name)]
    [_ ty]))

(defmacro (ast-type-abi-ids-eq? [bases : Expr] [a : Expr] [b : Expr]) : Expr
  `(or
    (= ,a ,b)
    (ast-type-abi-eq-with-seg-bases?
      ,bases
      (ast-type-segment-bases-get ,bases ,a)
      (ast-type-segment-bases-get ,bases ,b))))

;; Regions and lifetime arguments do not affect the physical ABI. Preserve
;; nominal identity, reference mutability, and every concrete type child.
(define (ast-type-abi-eq-with-seg-bases?
  [bases : i64]
  [a : AstType]
  [b : AstType]) : bool
  (ast-type-children-eq?
    (ast-type-erase-abi-lifetimes bases a)
    (ast-type-erase-abi-lifetimes bases b)
    true
    bases
    ast-type-abi-ids-eq?
    bases))

(define (ast-extern-link-input-eq?
  [a : (& AstExternLinkInput)]
  [b : (& AstExternLinkInput)]) : bool
  (match a
    [(Lib aname)
      (match b
        [(Lib bname) (string.eq aname bname)]
        [_ false])]
    [(Search adir)
      (match b
        [(Search bdir) (string.eq adir bdir)]
        [_ false])]
    [(Arg aarg)
      (match b
        [(Arg barg) (string.eq aarg barg)]
        [_ false])]))

(define (ast-extern-link-input-list-eq?
  [a : (& AstExternLinkInputList)]
  [b : (& AstExternLinkInputList)]) : bool
  (let
    [alen : i64 (ast-extern-link-input-list-len a)]
    [blen : i64 (ast-extern-link-input-list-len b)]
    (and (= alen blen) (ast-extern-link-input-list-eq-at? a b alen))))

(define (ast-extern-link-input-list-eq-at?
  [a : (& a AstExternLinkInputList)]
  [b : (& b AstExternLinkInputList)]
  [len : i64]) : bool
  (for [index (iterator.range 0 len)]
    (unless
      (ast-extern-link-input-eq?
        (&
          (ast-extern-link-input-list-get
            a
            index
            (ast-extern-link-input-fallback)))
        (&
          (ast-extern-link-input-list-get
            b
            index
            (ast-extern-link-input-fallback))))
      (return false))
    unit)
  true)

(define (ast-extern-metadata-symbol [metadata : (& AstExternMetadata)]) : String
  (match metadata
    [(Metadata _ symbol-id _ _ _) (ci.intern-id-str symbol-id)]))

(define (ast-extern-metadata-symbol-id [metadata : (& AstExternMetadata)]) : ci.InternId
  (match metadata
    [(Metadata _ symbol-id _ _ _) symbol-id]))

(define (ast-extern-metadata-abi [metadata : AstExternMetadata]) : AstExternAbi
  (match metadata
    [(Metadata abi _ _ _ _) abi]))

(define (ast-extern-metadata-link-inputs [metadata : AstExternMetadata]) : AstExternLinkInputList
  (match metadata
    [(Metadata _ _ link-inputs _ _) link-inputs]))

(define (ast-extern-metadata-explicit-abi? [metadata : (& AstExternMetadata)]) : bool
  (match metadata
    [(Metadata _ _ _ flags _) (ast-extern-metadata-flags-explicit-abi? flags)]))

(define (ast-extern-metadata-symbol-matches-source?
  [metadata : (& AstExternMetadata)]) : bool
  (match metadata
    [(Metadata _ _ _ flags _)
      (ast-extern-metadata-flags-symbol-matches-source? flags)]))

(define (ast-extern-metadata-runtime-cell? [metadata : (& AstExternMetadata)]) : bool
  (match metadata
    [(Metadata _ _ _ flags _) (ast-extern-metadata-flags-runtime-cell? flags)]))

(define (ast-extern-metadata-imported-spmd [metadata : AstExternMetadata]) : AstImportedSpmdMetadata
  (match metadata
    [(Metadata _ _ _ _ imported-spmd) imported-spmd]))

(define (ast-struct-cleanup? [cleanup : AstStructCleanup]) : bool
  (match cleanup
    [(Fn _) true]
    [(No) false]))

(define (ast-enum-cleanup? [cleanup : AstEnumCleanup]) : bool
  (match cleanup
    [(Fn _) true]
    [(No) false]))

(define (ast-field-cleanup? [cleanup : AstFieldCleanup]) : bool
  (match cleanup
    [(or (Fn _) (Owned)) true]
    [(No) false]))

(define (ast-variant-payload-cleanup? [cleanup : AstVariantPayloadCleanup]) : bool
  (match cleanup
    [(or (Fn _) (Owned)) true]
    [(No) false]))