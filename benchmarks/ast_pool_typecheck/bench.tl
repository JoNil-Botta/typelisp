;# benchmarks/ast_pool_typecheck/bench.tl - Pooled-AST typecheck, unspan, and rewrite walker.
;#
;# Equivalent to benchmarks/ast_pool_typecheck/baseline.c. Models a realistic
;# compiler frontend/middle-end over a segmented 40-byte AstExpr / AstType pool
;# with span unwrapping, lexical TypeEnvView (128 B) and ResolvedBinding (64 B)
;# lookups, 48-arm AstExpr and 25-arm AstType recursive dispatchers with fast
;# zero-call leaf arms, and an algebraic/constant-folding rewriter returning
;# 224-byte RewriteOutcome values. Enforces layout, alias-acyclicity, type
;# soundness, loop-control, and post-rewrite subject-reduction invariants and
;# folds all pass outputs into a wrapping 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)

(define ast-hash-basis : u64
  0xcbf29ce484222325)
(define ast-hash-prime : u64
  1099511628211)
(define pool-seg-shift : i64
  10)
(define pool-seg-size : i64
  1024)
(define pool-seg-mask : i64
  1023)
(define pool-max-expr-segs : i64
  64)
(define pool-max-type-segs : i64
  8)
(define pool-expr-cap : i64
  65536)
(define pool-type-cap : i64
  8192)
(define pool-bind-cap : i64
  4096)
(define pool-max-funcs : i64
  256)

;; Canonical primitive type IDs (0..13)
(define ty-id-i64 : i64
  0)
(define ty-id-i32 : i64
  1)
(define ty-id-i16 : i64
  2)
(define ty-id-i8 : i64
  3)
(define ty-id-u64 : i64
  4)
(define ty-id-u32 : i64
  5)
(define ty-id-u8 : i64
  6)
(define ty-id-f64 : i64
  7)
(define ty-id-f32 : i64
  8)
(define ty-id-bool : i64
  9)
(define ty-id-char : i64
  10)
(define ty-id-unit : i64
  11)
(define ty-id-string : i64
  12)
(define ty-id-never : i64
  13)

;; Canonical composite/spanned/alias type IDs (14..39)
(define ty-id-spanned-i64 : i64
  14)
(define ty-id-spanned-bool : i64
  15)
(define ty-id-spanned-u64 : i64
  16)
(define ty-id-spanned-f64 : i64
  17)
(define ty-id-spanned-unit : i64
  18)
(define ty-id-alias-i64 : i64
  19)
(define ty-id-alias-bool : i64
  20)
(define ty-id-ref-i64 : i64
  21)
(define ty-id-ref-mut-i64 : i64
  22)
(define ty-id-ptr-i64 : i64
  23)
(define ty-id-box-i64 : i64
  24)
(define ty-id-slice-i64 : i64
  25)
(define ty-id-array-i64 : i64
  26)
(define ty-id-tuple-i64-bool : i64
  27)
(define ty-id-tuple-i64-i64 : i64
  28)
(define ty-id-fn-ii-i : i64
  29)
(define ty-id-fn-ib-i : i64
  30)
(define ty-id-struct-pair : i64
  31)
(define ty-id-struct-node : i64
  32)
(define ty-id-enum-opt : i64
  33)
(define ty-id-spanned-struct : i64
  34)
(define ty-id-spanned-tuple : i64
  35)
(define ty-id-spanned-array : i64
  36)
(define ty-id-spanned-fn : i64
  37)
(define ty-id-spanned-ref : i64
  38)
(define ty-id-double-span-i64 : i64
  39)

;; Type class codes
(define ty-class-sint : i64
  0)
(define ty-class-uint : i64
  1)
(define ty-class-float : i64
  2)
(define ty-class-bool : i64
  3)
(define ty-class-char : i64
  4)
(define ty-class-unit : i64
  5)
(define ty-class-string : i64
  6)
(define ty-class-never : i64
  7)
(define ty-class-deref : i64
  8)
(define ty-class-index : i64
  9)
(define ty-class-tuple : i64
  10)
(define ty-class-fn : i64
  11)
(define ty-class-struct : i64
  12)
(define ty-class-enum : i64
  13)

;; Binding kind codes
(define bind-kind-local : i32
  0)
(define bind-kind-param : i32
  1)
(define bind-kind-global : i32
  2)
(define bind-kind-const : i32
  3)
(define bind-kind-fn : i32
  4)

;; 40-byte AstType (8-byte tag + 32-byte max payload, 25 arms)
(defenum AstType
  (TySpanned i64 i32 i32 i32 i32 i64)
  (TyAlias i64 i64 i64 i64)
  (TyI64 i32 i32)
  (TyI32 i32 i32)
  (TyI16 i32 i32)
  (TyI8 i32 i32)
  (TyU64 i32 i32)
  (TyU32 i32 i32)
  (TyU8 i32 i32)
  (TyF64 i32 i32)
  (TyF32 i32 i32)
  (TyBool i32 i32)
  (TyChar i32 i32)
  (TyUnit i32 i32)
  (TyString i32 i32)
  (TyNever i32 i32)
  (TyRef i64 i64 i32 i32)
  (TyPtr i64 i32 i32 i64)
  (TyBox i64 i64)
  (TySlice i64 i32 i32)
  (TyArray i64 i64 i64 i64)
  (TyTuple2 i64 i64 i64 i64)
  (TyFn2 i64 i64 i64 i64)
  (TyStruct i64 i64 i64 i64)
  (TyEnum i64 i64 i64 i64))

;; 40-byte AstExpr (8-byte tag + 32-byte max payload, 48 arms)
(defenum AstExpr
  (Spanned i64 i32 i32 i32 i32 i64)
  (LitInt i64 i32 i32)
  (LitUint u64 i32 i32)
  (LitBool i32 i32)
  (LitChar u32 i32)
  (LitFloat i64 i32 i32)
  (LitUnit i32 i32)
  (LitString i64 i32 i32)
  (LitNull i64 i32)
  (LocalVar i32 i32 i64 i64)
  (ParamVar i32 i32 i64 i64)
  (GlobalVar i32 i32 i64 i64)
  (ConstRef i32 i32 i64 i64)
  (EnumUnitLit i32 i32 i64)
  (SizeOfType i64 i32 i32)
  (BreakExpr i32 i32)
  (ContinueExpr i32 i32)
  (Wildcard i64 i32)
  (Neg i64 i64)
  (BitNot i64 i64)
  (LogNot i64)
  (CastExpr i64 i64 i32 i32)
  (TypeAnn i64 i64)
  (BorrowShared i64 i64)
  (BorrowMut i64 i64)
  (DerefExpr i64 i32 i32)
  (BoxAlloc i64 i32 i32)
  (FieldGet i64 i32 i32 i64)
  (TupleGet i64 i32 i32)
  (ReturnExpr i64 i64)
  (Add i64 i64 i32 i32)
  (Sub i64 i64 i32 i32)
  (Mul i64 i64 i32 i32)
  (DivMod i64 i64 i32 i32)
  (BitOp i64 i64 i32 i32)
  (CmpOp i64 i64 i32 i32)
  (LogAnd i64 i64)
  (LogOr i64 i64)
  (IndexGet i64 i64 i32 i32)
  (AssignExpr i64 i64 i32 i32)
  (LetBind i64 i64 i64 i64)
  (IfExpr i64 i64 i64 i64)
  (Seq2 i64 i64 i32 i32)
  (WhileLoop i64 i64 i32 i32)
  (CallDirect i64 i64 i64 i64)
  (CallIndirect i64 i64 i64 i64)
  (StructInit i64 i64 i64 i64)
  (Match2 i64 i64 i64 i64))

;; 64-byte ResolvedBinding
(defstruct ResolvedBinding
  (sym-id i64)
  (type-id i64)
  (def-expr-id i64)
  (const-val i64)
  (scope-depth i32)
  (slot-idx i32)
  (binding-kind i32)
  (mut-flags i32)
  (use-count i64)
  (hash-tag u64))

;; 128-byte TypeEnvView
(defstruct TypeEnvView
  (scope-depth i64)
  (loop-depth i64)
  (expected-ret-type i64)
  (parent-frame-idx i64)
  (binding-base i64)
  (binding-count i64)
  (flags u64)
  (env-hash u64)
  (fast-syms (Array i64 4))
  (fast-types (Array i64 4)))

;; 224-byte RewriteOutcome
(defstruct RewriteOutcome
  (new-expr-id i64)
  (orig-expr-id i64)
  (result-type-id i64)
  (const-value i64)
  (changed i32)
  (is-const i32)
  (is-pure i32)
  (cost-delta i32)
  (nodes-visited i64)
  (nodes-allocated i64)
  (folds-applied i64)
  (spans-stripped i64)
  (branch-prunes i64)
  (identity-elims i64)
  (cse-hits i64)
  (checksum u64)
  (inferred-binding ResolvedBinding)
  (trace-words (Array i64 6)))

;; Heap-allocated pool metadata
(defstruct PoolState
  (expr-count i64)
  (expr-cap i64)
  (expr-seg-count i64)
  (type-count i64)
  (type-cap i64)
  (type-seg-count i64)
  (binding-count i64)
  (binding-cap i64)
  (fn-count i64)
  (rng u64)
  (checksum u64)
  (total-typechecks i64)
  (total-rewrites i64)
  (total-folds i64)
  (total-spans-stripped i64)
  (total-branch-prunes i64)
  (total-identity-elims i64)
  (round i64)
  (fn-roots (Array i64 256))
  (fn-ret-types (Array i64 256))
  (fn-p0-types (Array i64 256))
  (fn-p1-types (Array i64 256)))

(import (vector.vector i64 core) as i64vec)
(import (vector.vector AstExpr core) as exprvec)
(import (vector.vector AstType core) as typevec)
(import (vector.vector ResolvedBinding core) as bindvec)
(import (vector.vector RewriteOutcome core) as rwvec)
(import (vector.vector PoolState core) as poolvec)

(define (ast-verify-layouts) : unit
  (when
    (!= (comptime (size-of (type AstExpr))) 40)
    (io.panic "ast_pool_typecheck: AstExpr size != 40"))
  (when
    (!= (comptime (size-of (type AstType))) 40)
    (io.panic "ast_pool_typecheck: AstType size != 40"))
  (when
    (!= (comptime (size-of (type ResolvedBinding))) 64)
    (io.panic "ast_pool_typecheck: ResolvedBinding size != 64"))
  (when
    (!= (comptime (size-of (type TypeEnvView))) 128)
    (io.panic "ast_pool_typecheck: TypeEnvView size != 128"))
  (when
    (!= (comptime (size-of (type RewriteOutcome))) 224)
    (io.panic "ast_pool_typecheck: RewriteOutcome size != 224")))

(define (ast-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) ast-hash-prime))

(define (ast-next-rng [state : u64]) : u64
  (+ (* state 6364136223846793005) 1442695040888963407))

(define (ast-wrap-add [a : i64] [b : i64]) : i64
  (cast (+ (cast a : u64) (cast b : u64)) : i64))

(define (ast-wrap-sub [a : i64] [b : i64]) : i64
  (cast (- (cast a : u64) (cast b : u64)) : i64))

(define (ast-wrap-mul [a : i64] [b : i64]) : i64
  (cast (* (cast a : u64) (cast b : u64)) : i64))

(define (ast-wrap-neg [a : i64]) : i64
  (cast (- (cast 0 : u64) (cast a : u64)) : i64))

;; 1-block scalar segmented hash helper (>12 raw IR instrs, no bounds check)
(define (ast-pool-mix-key
  [seg-bases : (Ptr i64)]
  [id : i64]
  [tag : i64]
  [salt : u64]) : u64
  (let
    [seg-idx : i64 (shr id pool-seg-shift)]
    [slot : i64 (bit-and id pool-seg-mask)]
    [base : i64
      (unsafe
        (ptr-read (ptr-offset seg-bases seg-idx)))]
    [phys : u64 (cast (+ base slot) : u64)]
    [k0 : u64 (bit-xor salt (+ phys (shl (cast tag : u64) 32)))]
    [k1 : u64 (* (bit-xor k0 (shr k0 17)) ast-hash-prime)]
    [k2 : u64 (bit-xor k1 (cast (+ (* seg-idx 131) slot) : u64))]
    (* k2 ast-hash-prime)))

;; 40-byte segmented AstExpr pool getter (mirrors ast-expr-segment-bases-get)
(define (ast-expr-pool-get [seg-ptrs : (Ptr i64)] [id : i64]) : AstExpr
  (let
    [seg-idx : i64 (shr id pool-seg-shift)]
    [slot : i64 (bit-and id pool-seg-mask)]
    (unsafe
      (let
        [seg-addr : i64 (ptr-read (ptr-offset seg-ptrs seg-idx))]
        (ptr-read (int->ptr (+ seg-addr (* slot 40)) : (Ptr AstExpr)))))))

;; 40-byte segmented AstType pool getter (mirrors ast-type-segment-bases-get)
(define (ast-type-pool-get [seg-ptrs : (Ptr i64)] [id : i64]) : AstType
  (let
    [seg-idx : i64 (shr id pool-seg-shift)]
    [slot : i64 (bit-and id pool-seg-mask)]
    (unsafe
      (let
        [seg-addr : i64 (ptr-read (ptr-offset seg-ptrs seg-idx))]
        (ptr-read (int->ptr (+ seg-addr (* slot 40)) : (Ptr AstType)))))))

;; 40-byte AstExpr span unwrapper (40 B value param -> 40 B sret return)
(define (ast-expr-unspan [seg-ptrs : (Ptr i64)] [expr : AstExpr]) : AstExpr
  (let
    [cur : AstExpr expr]
    [hops : i64 0]
    (while (< hops 16)
      (match (& cur)
        [(Spanned inner _ _ _ _ _)
          (set! cur (ast-expr-pool-get seg-ptrs inner))
          (set! hops (+ hops 1))]
        [_ (return cur)]))
    (io.panic "ast_pool_typecheck: cyclic expr span")))

;; 40-byte AstType span unwrapper (40 B value param -> 40 B sret return)
(define (ast-type-unspan [seg-ptrs : (Ptr i64)] [ty : AstType]) : AstType
  (let
    [cur : AstType ty]
    [hops : i64 0]
    (while (< hops 16)
      (match (& cur)
        [(TySpanned inner _ _ _ _ _)
          (set! cur (ast-type-pool-get seg-ptrs inner))
          (set! hops (+ hops 1))]
        [_ (return cur)]))
    (io.panic "ast_pool_typecheck: cyclic type span")))

(define (ast-expr-pool-push!
  [pool : (&mut PoolState)]
  [seg-bases : (MutPtr i64)]
  [seg-ptrs : (MutPtr i64)]
  [nodes : (MutPtr AstExpr)]
  [expr : AstExpr]) : i64
  (let
    [id : i64 pool.expr-count]
    (when
      (>= id pool.expr-cap)
      (io.panic "ast_pool_typecheck: expr pool overflow"))
    (let
      [seg-idx : i64 (shr id pool-seg-shift)]
      [slot : i64 (bit-and id pool-seg-mask)]
      (when
        (= slot 0)
        (let
          [phys-seg : i64 (bit-xor seg-idx (bit-and pool.round 1))]
          [phys-off : i64 (shl phys-seg pool-seg-shift)]
          (unsafe
            (ptr-write! (ptr-offset seg-bases seg-idx) phys-off)
            (ptr-write!
              (ptr-offset seg-ptrs seg-idx)
              (cast (ptr->int (ptr-offset nodes phys-off)) : i64)))
          (set! pool.expr-seg-count (+ seg-idx 1))))
      (unsafe
        (let
          [seg-addr : i64 (ptr-read (ptr-offset seg-ptrs seg-idx))]
          (ptr-write!
            (ptr-offset (int->ptr seg-addr : (MutPtr AstExpr)) slot)
            expr)))
      (set! pool.expr-count (+ id 1))
      id)))

(define (ast-type-pool-push!
  [pool : (&mut PoolState)]
  [seg-bases : (MutPtr i64)]
  [seg-ptrs : (MutPtr i64)]
  [nodes : (MutPtr AstType)]
  [ty : AstType]) : i64
  (let
    [id : i64 pool.type-count]
    (when
      (>= id pool.type-cap)
      (io.panic "ast_pool_typecheck: type pool overflow"))
    (let
      [seg-idx : i64 (shr id pool-seg-shift)]
      [slot : i64 (bit-and id pool-seg-mask)]
      (when
        (= slot 0)
        (let
          [phys-seg : i64 (bit-xor seg-idx (bit-and pool.round 1))]
          [phys-off : i64 (shl phys-seg pool-seg-shift)]
          (unsafe
            (ptr-write! (ptr-offset seg-bases seg-idx) phys-off)
            (ptr-write!
              (ptr-offset seg-ptrs seg-idx)
              (cast (ptr->int (ptr-offset nodes phys-off)) : i64)))
          (set! pool.type-seg-count (+ seg-idx 1))))
      (unsafe
        (let
          [seg-addr : i64 (ptr-read (ptr-offset seg-ptrs seg-idx))]
          (ptr-write!
            (ptr-offset (int->ptr seg-addr : (MutPtr AstType)) slot)
            ty)))
      (set! pool.type-count (+ id 1))
      id)))

(define (ast-bind-push!
  [pool : (&mut PoolState)]
  [bindings : (&mut (Slice ResolvedBinding))]
  [b : ResolvedBinding]) : i64
  (let
    [idx : i64 pool.binding-count]
    (when
      (>= idx pool.binding-cap)
      (io.panic "ast_pool_typecheck: binding table overflow"))
    (set! (array-ref bindings idx) b)
    (set! pool.binding-count (+ idx 1))
    idx))

(define (ast-make-empty-binding) : ResolvedBinding
  (ResolvedBinding -1 ty-id-i64 -1 0 0 0 bind-kind-local 0 0 0))

;; 128-byte TypeEnvView constructor (sret value return)
(define (ast-env-make-fn
  [ret-type : i64]
  [p0-sym : i64]
  [p0-type : i64]
  [p1-sym : i64]
  [p1-type : i64]
  [base-bindings : i64]
  [fn-idx : i64]) : TypeEnvView
  (let
    [syms : (Array i64 4) (array p0-sym p1-sym -1 -1)]
    [tys : (Array i64 4) (array p0-type p1-type ty-id-unit ty-id-unit)]
    [h0 : u64 (ast-mix ast-hash-basis (cast fn-idx : u64))]
    [h1 : u64 (ast-mix h0 (cast ret-type : u64))]
    (TypeEnvView 1 0 ret-type fn-idx 0 base-bindings 1 h1 syms tys)))

;; 128-byte TypeEnvView push local (128 B value param -> 128 B sret return)
(define (ast-env-push-local
  [env : TypeEnvView]
  [sym-id : i64]
  [type-id : i64]
  [new-bind-count : i64]) : TypeEnvView
  (let
    [syms : (Array i64 4)
      (array
        sym-id
        (array-ref env.fast-syms 0)
        (array-ref env.fast-syms 1)
        (array-ref env.fast-syms 2))]
    [tys : (Array i64 4)
      (array
        type-id
        (array-ref env.fast-types 0)
        (array-ref env.fast-types 1)
        (array-ref env.fast-types 2))]
    [h0 : u64 (ast-mix env.env-hash (cast sym-id : u64))]
    [h1 : u64 (ast-mix h0 (cast type-id : u64))]
    (TypeEnvView
      (+ env.scope-depth 1)
      env.loop-depth
      env.expected-ret-type
      env.parent-frame-idx
      env.binding-base
      new-bind-count
      (bit-or env.flags 2)
      h1
      syms
      tys)))

;; 128-byte TypeEnvView loop entry (128 B value param -> 128 B sret return)
(define (ast-env-enter-loop [env : TypeEnvView]) : TypeEnvView
  (let
    [next : TypeEnvView env]
    (set! next.scope-depth (+ env.scope-depth 1))
    (set! next.loop-depth (+ env.loop-depth 1))
    (set! next.flags (bit-or env.flags 4))
    (set!
      next.env-hash
      (ast-mix env.env-hash (cast (+ env.loop-depth 97) : u64)))
    next))

;; 64-byte ResolvedBinding lookup taking 128-byte TypeEnvView by value
(define (ast-env-lookup-binding
  [bindings : (& (Slice ResolvedBinding))]
  [env : TypeEnvView]
  [sym-id : i64]
  [fallback-type : i64]) : ResolvedBinding
  (let
    [i : i64 0]
    (while (< i 4)
      (when
        (= (array-ref env.fast-syms i) sym-id)
        (let
          [ft : i64 (array-ref env.fast-types i)]
          [ht : u64 (ast-mix env.env-hash (cast (+ (* sym-id 17) ft) : u64))]
          (return
            (ResolvedBinding
              sym-id
              ft
              -1
              0
              (cast env.scope-depth : i32)
              (cast i : i32)
              bind-kind-local
              1
              1
              ht))))
      (set! i (+ i 1)))
    (let
      [idx : i64 (- env.binding-count 1)]
      (while (>= idx 0)
        (let
          [cand : ResolvedBinding (array-ref bindings idx)]
          (when (= cand.sym-id sym-id) (return cand)))
        (set! idx (- idx 1)))
      (ResolvedBinding
        sym-id
        fallback-type
        -1
        0
        0
        -1
        bind-kind-global
        0
        0
        (ast-mix env.env-hash (cast sym-id : u64))))))

;; Resolve TySpanned and TyAlias chains to canonical type ID
(define (ast-type-resolve-id [type-seg-ptrs : (Ptr i64)] [type-id : i64]) : i64
  (let
    [cur : i64 type-id]
    [hops : i64 0]
    (while (< hops 16)
      (let
        [node : AstType (ast-type-pool-get type-seg-ptrs cur)]
        (match (& node)
          [(TySpanned inner _ _ _ _ _)
            (set! cur inner)
            (set! hops (+ hops 1))]
          [(TyAlias _ target _ _)
            (set! cur target)
            (set! hops (+ hops 1))]
          [_ (return cur)])))
    (io.panic "ast_pool_typecheck: cyclic type alias/span")))

(define (ast-pack-layout [size : i64] [align : i64] [cls : i64]) : i64
  (bit-or (shl size 16) (bit-or (shl align 8) cls)))

(define (ast-layout-size [packed : i64]) : i64
  (shr packed 16))

(define (ast-layout-align [packed : i64]) : i64
  (bit-and (shr packed 8) 255))

(define (ast-layout-class [packed : i64]) : i64
  (bit-and packed 255))

;; 25-arm AstType dispatcher: 14 primitive leaf arms return directly with zero calls
(define (ast-type-layout-node [type-seg-ptrs : (Ptr i64)] [ty : (& AstType)]) : i64
  (match ty
    [(TyI64 _ _) (bit-or (shl 8 16) (bit-or (shl 8 8) ty-class-sint))]
    [(TyI32 _ _) (bit-or (shl 4 16) (bit-or (shl 4 8) ty-class-sint))]
    [(TyI16 _ _) (bit-or (shl 2 16) (bit-or (shl 2 8) ty-class-sint))]
    [(TyI8 _ _) (bit-or (shl 1 16) (bit-or (shl 1 8) ty-class-sint))]
    [(TyU64 _ _) (bit-or (shl 8 16) (bit-or (shl 8 8) ty-class-uint))]
    [(TyU32 _ _) (bit-or (shl 4 16) (bit-or (shl 4 8) ty-class-uint))]
    [(TyU8 _ _) (bit-or (shl 1 16) (bit-or (shl 1 8) ty-class-uint))]
    [(TyF64 _ _) (bit-or (shl 8 16) (bit-or (shl 8 8) ty-class-float))]
    [(TyF32 _ _) (bit-or (shl 4 16) (bit-or (shl 4 8) ty-class-float))]
    [(TyBool _ _) (bit-or (shl 1 16) (bit-or (shl 1 8) ty-class-bool))]
    [(TyChar _ _) (bit-or (shl 4 16) (bit-or (shl 4 8) ty-class-char))]
    [(TyUnit _ _) (bit-or (shl 0 16) (bit-or (shl 1 8) ty-class-unit))]
    [(TyString _ _) (bit-or (shl 16 16) (bit-or (shl 8 8) ty-class-string))]
    [(TyNever _ _) (bit-or (shl 0 16) (bit-or (shl 1 8) ty-class-never))]
    [(TySpanned inner _ _ _ _ _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs inner)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        (ast-type-layout-node type-seg-ptrs (& un)))]
    [(TyAlias _ target _ _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs target)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        (ast-type-layout-node type-seg-ptrs (& un)))]
    [(TyRef inner _ _ _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs inner)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        [inner-l : i64 (ast-type-layout-node type-seg-ptrs (& un))]
        (if (< (ast-layout-align inner-l) 1)
          (ast-pack-layout 8 8 ty-class-deref)
          (ast-pack-layout 8 8 ty-class-deref)))]
    [(TyPtr inner _ _ _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs inner)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        [_ : i64 (ast-type-layout-node type-seg-ptrs (& un))]
        (ast-pack-layout 8 8 ty-class-deref))]
    [(TyBox inner _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs inner)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        [_ : i64 (ast-type-layout-node type-seg-ptrs (& un))]
        (ast-pack-layout 8 8 ty-class-deref))]
    [(TySlice elem _ _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs elem)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        [_ : i64 (ast-type-layout-node type-seg-ptrs (& un))]
        (ast-pack-layout 16 8 ty-class-index))]
    [(TyArray elem elem-count _ _)
      (let
        [raw : AstType (ast-type-pool-get type-seg-ptrs elem)]
        [un : AstType (ast-type-unspan type-seg-ptrs raw)]
        [el : i64 (ast-type-layout-node type-seg-ptrs (& un))]
        [es : i64 (ast-layout-size el)]
        [ea : i64 (ast-layout-align el)]
        (ast-pack-layout (* es elem-count) ea ty-class-index))]
    [(TyTuple2 fst snd _ _)
      (let
        [r0 : AstType (ast-type-pool-get type-seg-ptrs fst)]
        [u0 : AstType (ast-type-unspan type-seg-ptrs r0)]
        [l0 : i64 (ast-type-layout-node type-seg-ptrs (& u0))]
        [r1 : AstType (ast-type-pool-get type-seg-ptrs snd)]
        [u1 : AstType (ast-type-unspan type-seg-ptrs r1)]
        [l1 : i64 (ast-type-layout-node type-seg-ptrs (& u1))]
        [a0 : i64 (ast-layout-align l0)]
        [a1 : i64 (ast-layout-align l1)]
        [ma : i64
          (if (> a0 a1)
            a0
            a1)]
        [s0 : i64 (ast-layout-size l0)]
        [off1 : i64 (bit-and (+ s0 (- a1 1)) (bit-not (- a1 1)))]
        [raw-sz : i64 (+ off1 (ast-layout-size l1))]
        [tot : i64 (bit-and (+ raw-sz (- ma 1)) (bit-not (- ma 1)))]
        (ast-pack-layout tot ma ty-class-tuple))]
    [(TyFn2 a0 a1 ret _)
      (let
        [r0 : AstType (ast-type-pool-get type-seg-ptrs a0)]
        [u0 : AstType (ast-type-unspan type-seg-ptrs r0)]
        [_ : i64 (ast-type-layout-node type-seg-ptrs (& u0))]
        [r1 : AstType (ast-type-pool-get type-seg-ptrs a1)]
        [u1 : AstType (ast-type-unspan type-seg-ptrs r1)]
        [_ : i64 (ast-type-layout-node type-seg-ptrs (& u1))]
        [rr : AstType (ast-type-pool-get type-seg-ptrs ret)]
        [ur : AstType (ast-type-unspan type-seg-ptrs rr)]
        [_ : i64 (ast-type-layout-node type-seg-ptrs (& ur))]
        (ast-pack-layout 8 8 ty-class-fn))]
    [(TyStruct _ f0 f1 _)
      (let
        [r0 : AstType (ast-type-pool-get type-seg-ptrs f0)]
        [u0 : AstType (ast-type-unspan type-seg-ptrs r0)]
        [l0 : i64 (ast-type-layout-node type-seg-ptrs (& u0))]
        [r1 : AstType (ast-type-pool-get type-seg-ptrs f1)]
        [u1 : AstType (ast-type-unspan type-seg-ptrs r1)]
        [l1 : i64 (ast-type-layout-node type-seg-ptrs (& u1))]
        [a0 : i64 (ast-layout-align l0)]
        [a1 : i64 (ast-layout-align l1)]
        [ma : i64
          (if (> a0 a1)
            a0
            a1)]
        [s0 : i64 (ast-layout-size l0)]
        [off1 : i64 (bit-and (+ s0 (- a1 1)) (bit-not (- a1 1)))]
        [raw-sz : i64 (+ off1 (ast-layout-size l1))]
        [tot : i64 (bit-and (+ raw-sz (- ma 1)) (bit-not (- ma 1)))]
        (ast-pack-layout tot ma ty-class-struct))]
    [(TyEnum _ payload _ _)
      (let
        [rp : AstType (ast-type-pool-get type-seg-ptrs payload)]
        [up : AstType (ast-type-unspan type-seg-ptrs rp)]
        [lp : i64 (ast-type-layout-node type-seg-ptrs (& up))]
        [ps : i64 (ast-layout-size lp)]
        [tot : i64 (bit-and (+ (+ 8 ps) 7) (bit-not 7))]
        (ast-pack-layout tot 8 ty-class-enum))]))

(define (ast-type-layout-id [type-seg-ptrs : (Ptr i64)] [type-id : i64]) : i64
  (let
    [raw : AstType (ast-type-pool-get type-seg-ptrs type-id)]
    [un : AstType
      (match (& raw)
        [(TySpanned _ _ _ _ _ _) (ast-type-unspan type-seg-ptrs raw)]
        [_ raw])]
    (ast-type-layout-node type-seg-ptrs (& un))))

(define (ast-type-deref-elem [type-seg-ptrs : (Ptr i64)] [type-id : i64]) : i64
  (let
    [res : i64 (ast-type-resolve-id type-seg-ptrs type-id)]
    [node : AstType (ast-type-pool-get type-seg-ptrs res)]
    (match (& node)
      [(TyRef inner _ _ _) (ast-type-resolve-id type-seg-ptrs inner)]
      [(TyPtr inner _ _ _) (ast-type-resolve-id type-seg-ptrs inner)]
      [(TyBox inner _) (ast-type-resolve-id type-seg-ptrs inner)]
      [_ (io.panic "ast_pool_typecheck: deref of non-pointer type")])))

(define (ast-type-index-elem [type-seg-ptrs : (Ptr i64)] [type-id : i64]) : i64
  (let
    [res : i64 (ast-type-resolve-id type-seg-ptrs type-id)]
    [node : AstType (ast-type-pool-get type-seg-ptrs res)]
    (match (& node)
      [(TyArray elem _ _ _) (ast-type-resolve-id type-seg-ptrs elem)]
      [(TySlice elem _ _) (ast-type-resolve-id type-seg-ptrs elem)]
      [_ (io.panic "ast_pool_typecheck: index of non-array/slice type")])))

(define (ast-type-field-type
  [type-seg-ptrs : (Ptr i64)]
  [type-id : i64]
  [field-idx : i32]) : i64
  (let
    [res : i64 (ast-type-resolve-id type-seg-ptrs type-id)]
    [node : AstType (ast-type-pool-get type-seg-ptrs res)]
    (match (& node)
      [(TyStruct _ f0 f1 _)
        (if (= field-idx 0)
          (ast-type-resolve-id type-seg-ptrs f0)
          (ast-type-resolve-id type-seg-ptrs f1))]
      [_ (io.panic "ast_pool_typecheck: field-get on non-struct type")])))

(define (ast-type-tuple-elem
  [type-seg-ptrs : (Ptr i64)]
  [type-id : i64]
  [elem-idx : i32]) : i64
  (let
    [res : i64 (ast-type-resolve-id type-seg-ptrs type-id)]
    [node : AstType (ast-type-pool-get type-seg-ptrs res)]
    (match (& node)
      [(TyTuple2 f0 f1 _ _)
        (if (= elem-idx 0)
          (ast-type-resolve-id type-seg-ptrs f0)
          (ast-type-resolve-id type-seg-ptrs f1))]
      [_ (io.panic "ast_pool_typecheck: tuple-get on non-tuple type")])))

(define (ast-type-fn-part
  [type-seg-ptrs : (Ptr i64)]
  [type-id : i64]
  [which : i32]) : i64
  (let
    [res : i64 (ast-type-resolve-id type-seg-ptrs type-id)]
    [node : AstType (ast-type-pool-get type-seg-ptrs res)]
    (match (& node)
      [(TyFn2 a0 a1 ret _)
        (cond
          [(= which 0) (ast-type-resolve-id type-seg-ptrs a0)]
          [(= which 1) (ast-type-resolve-id type-seg-ptrs a1)]
          [else (ast-type-resolve-id type-seg-ptrs ret)])]
      [_ (io.panic "ast_pool_typecheck: call on non-fn type")])))

(define (ast-type-compatible?
  [type-seg-ptrs : (Ptr i64)]
  [a-id : i64]
  [b-id : i64]) : bool
  (let
    [ra : i64 (ast-type-resolve-id type-seg-ptrs a-id)]
    [rb : i64 (ast-type-resolve-id type-seg-ptrs b-id)]
    (if (or (= ra rb) (= ra ty-id-never) (= rb ty-id-never))
      true
      (=
        (ast-type-layout-id type-seg-ptrs ra)
        (ast-type-layout-id type-seg-ptrs rb)))))

;; Read-only 64-byte ResolvedBinding validator (64 B value param -> reads 2 fields)
(define (ast-binding-check-type
  [type-seg-ptrs : (Ptr i64)]
  [b : ResolvedBinding]
  [cached-type : i64]) : i64
  (unless
    (ast-type-compatible? type-seg-ptrs b.type-id cached-type)
    (io.panic "ast_pool_typecheck: variable binding type mismatch"))
  (ast-type-resolve-id type-seg-ptrs b.type-id))

(define (ast-effect-pack [pure : i64] [ctrl : i64] [cost : i64] [mix : i64]) : i64
  (let
    [c : i64
      (if (> cost 65535)
        65535
        cost)]
    (bit-or
      (bit-and pure 1)
      (bit-or
        (shl (bit-and ctrl 1) 1)
        (bit-or (shl c 8) (shl (bit-and mix 1048575) 28))))))

(define (ast-effect-combine [a : i64] [b : i64] [extra-cost : i64] [tag : i64]) : i64
  (let
    [pure : i64 (bit-and (bit-and a b) 1)]
    [ctrl : i64 (bit-and (shr (bit-or a b) 1) 1)]
    [ca : i64 (bit-and (shr a 8) 65535)]
    [cb : i64 (bit-and (shr b 8) 65535)]
    [ma : i64 (bit-and (shr a 28) 1048575)]
    [mb : i64 (bit-and (shr b 28) 1048575)]
    [m : i64 (bit-and (bit-xor (+ (* ma 3) mb) tag) 1048575)]
    (ast-effect-pack pure ctrl (+ (+ ca cb) extra-cost) m)))

;; 48-arm AstExpr purity/effect/cost walker: all 17 leaf arms execute zero calls
(define (ast-expr-effect-node [expr-seg-ptrs : (Ptr i64)] [expr : (& AstExpr)]) : i64
  (match expr
    [(LitInt val _ _)
      (bit-or 1 (bit-or (shl 1 8) (shl (bit-xor (bit-and val 1048575) 11) 28)))]
    [(LitUint val _ _)
      (bit-or
        1
        (bit-or
          (shl 1 8)
          (shl (bit-xor (cast (bit-and val 1048575) : i64) 13) 28)))]
    [(LitBool val _)
      (bit-or 1 (bit-or (shl 1 8) (shl (cast (+ (bit-and val 1) 17) : i64) 28)))]
    [(LitChar cp _)
      (bit-or 1 (bit-or (shl 1 8) (shl (cast (bit-and cp 1048575) : i64) 28)))]
    [(LitFloat bits _ _)
      (bit-or 1 (bit-or (shl 1 8) (shl (bit-and bits 1048575) 28)))]
    [(LitUnit hint _)
      (bit-or
        1
        (bit-or (shl 1 8) (shl (cast (+ (bit-and hint 255) 23) : i64) 28)))]
    [(LitString sym len _)
      (bit-or
        1
        (bit-or
          (shl 1 8)
          (shl
            (bit-and
              (+ (bit-and sym 65535) (cast (bit-and len 65535) : i64))
              1048575)
            28)))]
    [(LitNull tid _)
      (bit-or
        1
        (bit-or (shl 1 8) (shl (bit-and (+ (bit-and tid 65535) 29) 1048575) 28)))]
    [(LocalVar slot _ sym _)
      (bit-or
        1
        (bit-or
          (shl 2 8)
          (shl
            (bit-and
              (+ (bit-and sym 65535) (cast (bit-and slot 65535) : i64))
              1048575)
            28)))]
    [(ParamVar pidx _ sym _)
      (bit-or
        1
        (bit-or
          (shl 2 8)
          (shl
            (bit-and
              (+ (bit-and sym 65535) (cast (bit-and pidx 65535) : i64))
              1048575)
            28)))]
    [(GlobalVar gid _ sym _)
      (bit-or
        1
        (bit-or
          (shl 3 8)
          (shl
            (bit-and
              (+ (bit-and sym 65535) (cast (bit-and gid 65535) : i64))
              1048575)
            28)))]
    [(ConstRef cid _ val _)
      (bit-or
        1
        (bit-or
          (shl 1 8)
          (shl
            (bit-and
              (+ (bit-and val 65535) (cast (bit-and cid 65535) : i64))
              1048575)
            28)))]
    [(EnumUnitLit eid vidx _)
      (bit-or
        1
        (bit-or
          (shl 1 8)
          (shl
            (bit-and
              (cast (+ (* (bit-and eid 255) 31) (bit-and vidx 255)) : i64)
              1048575)
            28)))]
    [(SizeOfType tid _ _)
      (bit-or
        1
        (bit-or (shl 1 8) (shl (bit-and (+ (bit-and tid 65535) 37) 1048575) 28)))]
    [(BreakExpr depth _)
      (bit-or
        2
        (bit-or (shl 2 8) (shl (cast (+ (bit-and depth 255) 41) : i64) 28)))]
    [(ContinueExpr depth _)
      (bit-or
        2
        (bit-or (shl 2 8) (shl (cast (+ (bit-and depth 255) 43) : i64) 28)))]
    [(Wildcard hint _)
      (bit-or
        1
        (bit-or
          (shl 1 8)
          (shl (bit-and (+ (bit-and hint 65535) 47) 1048575) 28)))]
    [(Spanned inner _ _ _ _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs inner)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        (ast-expr-effect-node expr-seg-ptrs (& un)))]
    [(Neg op _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 18))]
    [(BitNot op _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 19))]
    [(LogNot op)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 20))]
    [(CastExpr op _ _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 21))]
    [(TypeAnn op _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 1 22))]
    [(BorrowShared op _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 23))]
    [(BorrowMut op _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 24))]
    [(DerefExpr op _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 3 25))]
    [(BoxAlloc op _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs op)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 4 26))]
    [(FieldGet base _ _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs base)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 27))]
    [(TupleGet base _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs base)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 1 2 28))]
    [(ReturnExpr val _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs val)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        [e : i64 (ast-expr-effect-node expr-seg-ptrs (& un))]
        (ast-effect-combine e 2 3 29))]
    [(Add lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 2 30))]
    [(Sub lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 2 31))]
    [(Mul lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 3 32))]
    [(DivMod lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        [comb : i64 (ast-effect-combine el er 6 33)]
        (bit-and comb (bit-not 1)))]
    [(BitOp lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 2 34))]
    [(CmpOp lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 2 35))]
    [(LogAnd lhs rhs)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 2 36))]
    [(LogOr lhs rhs)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        (ast-effect-combine el er 2 37))]
    [(IndexGet arr idx _ _)
      (let
        [ra : AstExpr (ast-expr-pool-get expr-seg-ptrs arr)]
        [ua : AstExpr (ast-expr-unspan expr-seg-ptrs ra)]
        [ea : i64 (ast-expr-effect-node expr-seg-ptrs (& ua))]
        [ri : AstExpr (ast-expr-pool-get expr-seg-ptrs idx)]
        [ui : AstExpr (ast-expr-unspan expr-seg-ptrs ri)]
        [ei : i64 (ast-expr-effect-node expr-seg-ptrs (& ui))]
        (ast-effect-combine ea ei 3 38))]
    [(AssignExpr lhs rhs _ _)
      (let
        [rl : AstExpr (ast-expr-pool-get expr-seg-ptrs lhs)]
        [ul : AstExpr (ast-expr-unspan expr-seg-ptrs rl)]
        [el : i64 (ast-expr-effect-node expr-seg-ptrs (& ul))]
        [rr : AstExpr (ast-expr-pool-get expr-seg-ptrs rhs)]
        [ur : AstExpr (ast-expr-unspan expr-seg-ptrs rr)]
        [er : i64 (ast-expr-effect-node expr-seg-ptrs (& ur))]
        [comb : i64 (ast-effect-combine el er 3 39)]
        (bit-and comb (bit-not 1)))]
    [(LetBind _ init body _)
      (let
        [ri : AstExpr (ast-expr-pool-get expr-seg-ptrs init)]
        [ui : AstExpr (ast-expr-unspan expr-seg-ptrs ri)]
        [ei : i64 (ast-expr-effect-node expr-seg-ptrs (& ui))]
        [rb : AstExpr (ast-expr-pool-get expr-seg-ptrs body)]
        [ub : AstExpr (ast-expr-unspan expr-seg-ptrs rb)]
        [eb : i64 (ast-expr-effect-node expr-seg-ptrs (& ub))]
        (ast-effect-combine ei eb 2 40))]
    [(IfExpr cond-id then-id else-id _)
      (let
        [rc : AstExpr (ast-expr-pool-get expr-seg-ptrs cond-id)]
        [uc : AstExpr (ast-expr-unspan expr-seg-ptrs rc)]
        [ec : i64 (ast-expr-effect-node expr-seg-ptrs (& uc))]
        [rt : AstExpr (ast-expr-pool-get expr-seg-ptrs then-id)]
        [ut : AstExpr (ast-expr-unspan expr-seg-ptrs rt)]
        [et : i64 (ast-expr-effect-node expr-seg-ptrs (& ut))]
        [re : AstExpr (ast-expr-pool-get expr-seg-ptrs else-id)]
        [ue : AstExpr (ast-expr-unspan expr-seg-ptrs re)]
        [ee : i64 (ast-expr-effect-node expr-seg-ptrs (& ue))]
        [eb : i64 (ast-effect-combine et ee 2 41)]
        (ast-effect-combine ec eb 2 41))]
    [(Seq2 fst snd _ _)
      (let
        [r0 : AstExpr (ast-expr-pool-get expr-seg-ptrs fst)]
        [u0 : AstExpr (ast-expr-unspan expr-seg-ptrs r0)]
        [e0 : i64 (ast-expr-effect-node expr-seg-ptrs (& u0))]
        [r1 : AstExpr (ast-expr-pool-get expr-seg-ptrs snd)]
        [u1 : AstExpr (ast-expr-unspan expr-seg-ptrs r1)]
        [e1 : i64 (ast-expr-effect-node expr-seg-ptrs (& u1))]
        (ast-effect-combine e0 e1 1 42))]
    [(WhileLoop cond-id body-id _ _)
      (let
        [rc : AstExpr (ast-expr-pool-get expr-seg-ptrs cond-id)]
        [uc : AstExpr (ast-expr-unspan expr-seg-ptrs rc)]
        [ec : i64 (ast-expr-effect-node expr-seg-ptrs (& uc))]
        [rb : AstExpr (ast-expr-pool-get expr-seg-ptrs body-id)]
        [ub : AstExpr (ast-expr-unspan expr-seg-ptrs rb)]
        [eb : i64 (ast-expr-effect-node expr-seg-ptrs (& ub))]
        [comb : i64 (ast-effect-combine ec eb 5 43)]
        (bit-and comb (bit-not 1)))]
    [(CallDirect _ a0 a1 _)
      (let
        [r0 : AstExpr (ast-expr-pool-get expr-seg-ptrs a0)]
        [u0 : AstExpr (ast-expr-unspan expr-seg-ptrs r0)]
        [e0 : i64 (ast-expr-effect-node expr-seg-ptrs (& u0))]
        [r1 : AstExpr (ast-expr-pool-get expr-seg-ptrs a1)]
        [u1 : AstExpr (ast-expr-unspan expr-seg-ptrs r1)]
        [e1 : i64 (ast-expr-effect-node expr-seg-ptrs (& u1))]
        [comb : i64 (ast-effect-combine e0 e1 8 44)]
        (bit-and comb (bit-not 1)))]
    [(CallIndirect fn-e a0 a1 _)
      (let
        [rf : AstExpr (ast-expr-pool-get expr-seg-ptrs fn-e)]
        [uf : AstExpr (ast-expr-unspan expr-seg-ptrs rf)]
        [ef : i64 (ast-expr-effect-node expr-seg-ptrs (& uf))]
        [r0 : AstExpr (ast-expr-pool-get expr-seg-ptrs a0)]
        [u0 : AstExpr (ast-expr-unspan expr-seg-ptrs r0)]
        [e0 : i64 (ast-expr-effect-node expr-seg-ptrs (& u0))]
        [r1 : AstExpr (ast-expr-pool-get expr-seg-ptrs a1)]
        [u1 : AstExpr (ast-expr-unspan expr-seg-ptrs r1)]
        [e1 : i64 (ast-expr-effect-node expr-seg-ptrs (& u1))]
        [ea : i64 (ast-effect-combine e0 e1 4 45)]
        [comb : i64 (ast-effect-combine ef ea 6 45)]
        (bit-and comb (bit-not 1)))]
    [(StructInit _ f0 f1 _)
      (let
        [r0 : AstExpr (ast-expr-pool-get expr-seg-ptrs f0)]
        [u0 : AstExpr (ast-expr-unspan expr-seg-ptrs r0)]
        [e0 : i64 (ast-expr-effect-node expr-seg-ptrs (& u0))]
        [r1 : AstExpr (ast-expr-pool-get expr-seg-ptrs f1)]
        [u1 : AstExpr (ast-expr-unspan expr-seg-ptrs r1)]
        [e1 : i64 (ast-expr-effect-node expr-seg-ptrs (& u1))]
        (ast-effect-combine e0 e1 3 46))]
    [(Match2 scr a0 a1 _)
      (let
        [rs : AstExpr (ast-expr-pool-get expr-seg-ptrs scr)]
        [us : AstExpr (ast-expr-unspan expr-seg-ptrs rs)]
        [es : i64 (ast-expr-effect-node expr-seg-ptrs (& us))]
        [r0 : AstExpr (ast-expr-pool-get expr-seg-ptrs a0)]
        [u0 : AstExpr (ast-expr-unspan expr-seg-ptrs r0)]
        [e0 : i64 (ast-expr-effect-node expr-seg-ptrs (& u0))]
        [r1 : AstExpr (ast-expr-pool-get expr-seg-ptrs a1)]
        [u1 : AstExpr (ast-expr-unspan expr-seg-ptrs r1)]
        [e1 : i64 (ast-expr-effect-node expr-seg-ptrs (& u1))]
        [ea : i64 (ast-effect-combine e0 e1 2 47)]
        (ast-effect-combine es ea 3 47))]))

(define (ast-expr-effect-id [expr-seg-ptrs : (Ptr i64)] [id : i64]) : i64
  (let
    [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs id)]
    [un : AstExpr
      (match (& raw)
        [(Spanned _ _ _ _ _ _) (ast-expr-unspan expr-seg-ptrs raw)]
        [_ raw])]
    (ast-expr-effect-node expr-seg-ptrs (& un))))

;; 48-arm AstExpr typechecker: 13 leaf arms execute zero calls before returning;
;; passes 128-byte TypeEnvView by value to expose read-only aggregate copy elision.
(define (ast-tc-infer-node
  [expr-seg-ptrs : (Ptr i64)]
  [type-seg-ptrs : (Ptr i64)]
  [bindings : (& (Slice ResolvedBinding))]
  [env : TypeEnvView]
  [expr : (& AstExpr)]) : i64
  (match expr
    [(LitInt _ width _)
      (if (= width 32)
        ty-id-i32
        ty-id-i64)]
    [(LitUint _ width _)
      (if (= width 32)
        ty-id-u32
        ty-id-u64)]
    [(LitBool _ _) ty-id-bool]
    [(LitChar _ _) ty-id-char]
    [(LitFloat _ is-f64 _)
      (if (!= is-f64 0)
        ty-id-f64
        ty-id-f32)]
    [(LitUnit _ _) ty-id-unit]
    [(LitString _ _ _) ty-id-string]
    [(LitNull tid _) tid]
    [(ConstRef _ _ _ tid) tid]
    [(EnumUnitLit _ _ tid) tid]
    [(BreakExpr _ _)
      (if (> env.loop-depth 0)
        ty-id-never
        -1)]
    [(ContinueExpr _ _)
      (if (> env.loop-depth 0)
        ty-id-never
        -1)]
    [(Wildcard hint _) hint]
    [(LocalVar _ _ sym cached)
      (let
        [b : ResolvedBinding (ast-env-lookup-binding bindings env sym cached)]
        (ast-binding-check-type type-seg-ptrs b cached))]
    [(ParamVar _ _ sym cached)
      (let
        [b : ResolvedBinding (ast-env-lookup-binding bindings env sym cached)]
        (ast-binding-check-type type-seg-ptrs b cached))]
    [(GlobalVar _ _ sym cached)
      (let
        [b : ResolvedBinding (ast-env-lookup-binding bindings env sym cached)]
        (ast-binding-check-type type-seg-ptrs b cached))]
    [(SizeOfType tid _ _)
      (let
        [lay : i64 (ast-type-layout-id type-seg-ptrs tid)]
        (when
          (< (ast-layout-align lay) 1)
          (io.panic "ast_pool_typecheck: invalid SizeOfType layout"))
        ty-id-i64)]
    [(Spanned inner _ _ _ _ _)
      (let
        [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs inner)]
        [un : AstExpr (ast-expr-unspan expr-seg-ptrs raw)]
        (ast-tc-infer-node expr-seg-ptrs type-seg-ptrs bindings env (& un)))]
    [(Neg op _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        [cls : i64 (ast-layout-class (ast-type-layout-id type-seg-ptrs ot))]
        (unless
          (or
            (= cls ty-class-sint)
            (= cls ty-class-float)
            (= cls ty-class-never))
          (io.panic "ast_pool_typecheck: Neg requires signed or float operand"))
        ot)]
    [(BitNot op _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        [cls : i64 (ast-layout-class (ast-type-layout-id type-seg-ptrs ot))]
        (unless
          (or
            (= cls ty-class-sint)
            (= cls ty-class-uint)
            (= cls ty-class-never))
          (io.panic "ast_pool_typecheck: BitNot requires integer operand"))
        ot)]
    [(LogNot op)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        (unless
          (ast-type-compatible? type-seg-ptrs ot ty-id-bool)
          (io.panic "ast_pool_typecheck: LogNot requires bool"))
        ty-id-bool)]
    [(CastExpr op target _ _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        [_ : i64 (ast-type-layout-id type-seg-ptrs ot)]
        [rt : i64 (ast-type-resolve-id type-seg-ptrs target)]
        [_ : i64 (ast-type-layout-id type-seg-ptrs rt)]
        rt)]
    [(TypeAnn op ann)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        [rt : i64 (ast-type-resolve-id type-seg-ptrs ann)]
        (unless
          (ast-type-compatible? type-seg-ptrs ot rt)
          (io.panic "ast_pool_typecheck: TypeAnn mismatch"))
        rt)]
    [(BorrowShared op _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        (unless
          (ast-type-compatible? type-seg-ptrs ot ty-id-i64)
          (io.panic "ast_pool_typecheck: BorrowShared operand mismatch"))
        ty-id-ref-i64)]
    [(BorrowMut op _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        (unless
          (ast-type-compatible? type-seg-ptrs ot ty-id-i64)
          (io.panic "ast_pool_typecheck: BorrowMut operand mismatch"))
        ty-id-ref-mut-i64)]
    [(DerefExpr op _ _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        (ast-type-deref-elem type-seg-ptrs ot))]
    [(BoxAlloc op _ _)
      (let
        [ot : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env op)]
        (unless
          (ast-type-compatible? type-seg-ptrs ot ty-id-i64)
          (io.panic "ast_pool_typecheck: BoxAlloc operand mismatch"))
        ty-id-box-i64)]
    [(FieldGet base fidx _ cached)
      (let
        [bt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env base)]
        [ft : i64 (ast-type-field-type type-seg-ptrs bt fidx)]
        (unless
          (ast-type-compatible? type-seg-ptrs ft cached)
          (io.panic "ast_pool_typecheck: FieldGet cached mismatch"))
        ft)]
    [(TupleGet base eidx _)
      (let
        [bt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env base)]
        (ast-type-tuple-elem type-seg-ptrs bt eidx))]
    [(ReturnExpr val _)
      (let
        [vt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env val)]
        (unless
          (ast-type-compatible? type-seg-ptrs vt env.expected-ret-type)
          (io.panic "ast_pool_typecheck: ReturnExpr type mismatch"))
        ty-id-never)]
    [(Add lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: Add operand mismatch"))
        (if (= lt ty-id-never)
          rt
          lt))]
    [(Sub lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: Sub operand mismatch"))
        (if (= lt ty-id-never)
          rt
          lt))]
    [(Mul lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: Mul operand mismatch"))
        (if (= lt ty-id-never)
          rt
          lt))]
    [(DivMod lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: DivMod operand mismatch"))
        (if (= lt ty-id-never)
          rt
          lt))]
    [(BitOp lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: BitOp operand mismatch"))
        (if (= lt ty-id-never)
          rt
          lt))]
    [(CmpOp lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: CmpOp operand mismatch"))
        ty-id-bool)]
    [(LogAnd lhs rhs)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (and
            (ast-type-compatible? type-seg-ptrs lt ty-id-bool)
            (ast-type-compatible? type-seg-ptrs rt ty-id-bool))
          (io.panic "ast_pool_typecheck: LogAnd requires bool"))
        ty-id-bool)]
    [(LogOr lhs rhs)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (and
            (ast-type-compatible? type-seg-ptrs lt ty-id-bool)
            (ast-type-compatible? type-seg-ptrs rt ty-id-bool))
          (io.panic "ast_pool_typecheck: LogOr requires bool"))
        ty-id-bool)]
    [(IndexGet arr idx _ _)
      (let
        [at : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env arr)]
        [it : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env idx)]
        (unless
          (ast-type-compatible? type-seg-ptrs it ty-id-i64)
          (io.panic "ast_pool_typecheck: IndexGet index requires i64"))
        (ast-type-index-elem type-seg-ptrs at))]
    [(AssignExpr lhs rhs _ _)
      (let
        [lt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env lhs)]
        [rt : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env rhs)]
        (unless
          (ast-type-compatible? type-seg-ptrs lt rt)
          (io.panic "ast_pool_typecheck: AssignExpr mismatch"))
        ty-id-unit)]
    [(LetBind sym init body ann)
      (let
        [it : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env init)]
        [ra : i64 (ast-type-resolve-id type-seg-ptrs ann)]
        (unless
          (ast-type-compatible? type-seg-ptrs it ra)
          (io.panic "ast_pool_typecheck: LetBind init mismatch"))
        (let
          [child-env : TypeEnvView
            (ast-env-push-local env sym ra env.binding-count)]
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings child-env body)))]
    [(IfExpr cond-id then-id else-id merge-ty)
      (let
        [ct : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env cond-id)]
        (unless
          (ast-type-compatible? type-seg-ptrs ct ty-id-bool)
          (io.panic "ast_pool_typecheck: IfExpr condition requires bool"))
        (let
          [tt : i64
            (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env then-id)]
          [et : i64
            (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env else-id)]
          [rm : i64 (ast-type-resolve-id type-seg-ptrs merge-ty)]
          (unless
            (and
              (ast-type-compatible? type-seg-ptrs tt rm)
              (ast-type-compatible? type-seg-ptrs et rm))
            (io.panic "ast_pool_typecheck: IfExpr branch mismatch"))
          rm))]
    [(Seq2 fst snd _ _)
      (let
        [_ : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env fst)]
        (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env snd))]
    [(WhileLoop cond-id body-id _ _)
      (let
        [ct : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env cond-id)]
        (unless
          (ast-type-compatible? type-seg-ptrs ct ty-id-bool)
          (io.panic "ast_pool_typecheck: WhileLoop condition requires bool"))
        (let
          [loop-env : TypeEnvView (ast-env-enter-loop env)]
          [_ : i64
            (ast-tc-infer-id
              expr-seg-ptrs
              type-seg-ptrs
              bindings
              loop-env
              body-id)]
          ty-id-unit))]
    [(CallDirect callee-id a0 a1 ret-hint)
      (let
        [cb : ResolvedBinding
          (ast-env-lookup-binding bindings env callee-id ty-id-fn-ii-i)]
        [p0t : i64 (ast-type-fn-part type-seg-ptrs cb.type-id 0)]
        [p1t : i64 (ast-type-fn-part type-seg-ptrs cb.type-id 1)]
        [rt : i64 (ast-type-fn-part type-seg-ptrs cb.type-id 2)]
        [t0 : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env a0)]
        [t1 : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env a1)]
        (unless
          (and
            (ast-type-compatible? type-seg-ptrs t0 p0t)
            (ast-type-compatible? type-seg-ptrs t1 p1t)
            (ast-type-compatible? type-seg-ptrs rt ret-hint))
          (io.panic "ast_pool_typecheck: CallDirect signature mismatch"))
        rt)]
    [(CallIndirect fn-e a0 a1 sig-type)
      (let
        [ft : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env fn-e)]
        (unless
          (ast-type-compatible? type-seg-ptrs ft sig-type)
          (io.panic "ast_pool_typecheck: CallIndirect fn type mismatch"))
        (let
          [p0t : i64 (ast-type-fn-part type-seg-ptrs ft 0)]
          [p1t : i64 (ast-type-fn-part type-seg-ptrs ft 1)]
          [rt : i64 (ast-type-fn-part type-seg-ptrs ft 2)]
          [t0 : i64
            (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env a0)]
          [t1 : i64
            (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env a1)]
          (unless
            (and
              (ast-type-compatible? type-seg-ptrs t0 p0t)
              (ast-type-compatible? type-seg-ptrs t1 p1t))
            (io.panic "ast_pool_typecheck: CallIndirect arg mismatch"))
          rt))]
    [(StructInit _ f0 f1 tid)
      (let
        [rt : i64 (ast-type-resolve-id type-seg-ptrs tid)]
        [ef0 : i64 (ast-type-field-type type-seg-ptrs rt 0)]
        [ef1 : i64 (ast-type-field-type type-seg-ptrs rt 1)]
        [t0 : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env f0)]
        [t1 : i64 (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env f1)]
        (unless
          (and
            (ast-type-compatible? type-seg-ptrs t0 ef0)
            (ast-type-compatible? type-seg-ptrs t1 ef1))
          (io.panic "ast_pool_typecheck: StructInit field mismatch"))
        rt)]
    [(Match2 scr a0 a1 arm-meta)
      (let
        [st : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings env scr)]
        [_ : i64 (ast-type-layout-id type-seg-ptrs st)]
        [arm-env : TypeEnvView
          (ast-env-push-local env (+ 900 arm-meta) ty-id-i64 env.binding-count)]
        [t0 : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings arm-env a0)]
        [t1 : i64
          (ast-tc-infer-id expr-seg-ptrs type-seg-ptrs bindings arm-env a1)]
        (unless
          (ast-type-compatible? type-seg-ptrs t0 t1)
          (io.panic "ast_pool_typecheck: Match2 arm mismatch"))
        (if (= t0 ty-id-never)
          t1
          t0))]))

(define (ast-tc-infer-id
  [expr-seg-ptrs : (Ptr i64)]
  [type-seg-ptrs : (Ptr i64)]
  [bindings : (& (Slice ResolvedBinding))]
  [env : TypeEnvView]
  [expr-id : i64]) : i64
  (let
    [raw : AstExpr (ast-expr-pool-get expr-seg-ptrs expr-id)]
    [un : AstExpr
      (match (& raw)
        [(Spanned _ _ _ _ _ _) (ast-expr-unspan expr-seg-ptrs raw)]
        [_ raw])]
    [res : i64
      (ast-tc-infer-node expr-seg-ptrs type-seg-ptrs bindings env (& un))]
    (when
      (< res 0)
      (io.panic "ast_pool_typecheck: break/continue outside loop"))
    res))

;; 224-byte RewriteOutcome constructors & combiners taking/returning 224 B by value
(define (ast-rw-make-leaf
  [new-id : i64]
  [orig-id : i64]
  [tid : i64]
  [const-val : i64]
  [changed : i32]
  [is-const : i32]
  [is-pure : i32]
  [cost-delta : i32]
  [allocated : i64]
  [folds : i64]
  [spans : i64]
  [binding : ResolvedBinding]
  [hash-key : u64]) : RewriteOutcome
  (let
    [tw : (Array i64 6)
      (array new-id orig-id tid const-val (+ folds spans) (cast changed : i64))]
    (RewriteOutcome
      new-id
      orig-id
      tid
      const-val
      changed
      is-const
      is-pure
      cost-delta
      1
      allocated
      folds
      spans
      0
      0
      0
      hash-key
      binding
      tw)))

(define (ast-rw-combine2
  [new-id : i64]
  [orig-id : i64]
  [tid : i64]
  [const-val : i64]
  [changed : i32]
  [is-const : i32]
  [is-pure : i32]
  [cost-delta : i32]
  [extra-alloc : i64]
  [extra-folds : i64]
  [spans : i64]
  [extra-prunes : i64]
  [extra-idents : i64]
  [a : RewriteOutcome]
  [b : RewriteOutcome]
  [hash-key : u64]) : RewriteOutcome
  (let
    [chk : u64 (ast-mix (ast-mix a.checksum b.checksum) hash-key)]
    [tw : (Array i64 6)
      (array
        new-id
        orig-id
        tid
        (array-ref a.trace-words 0)
        (array-ref b.trace-words 0)
        (+ (+ a.folds-applied b.folds-applied) extra-folds))]
    (RewriteOutcome
      new-id
      orig-id
      tid
      const-val
      changed
      is-const
      is-pure
      cost-delta
      (+ (+ a.nodes-visited b.nodes-visited) 1)
      (+ (+ a.nodes-allocated b.nodes-allocated) extra-alloc)
      (+ (+ a.folds-applied b.folds-applied) extra-folds)
      (+ (+ a.spans-stripped b.spans-stripped) spans)
      (+ (+ a.branch-prunes b.branch-prunes) extra-prunes)
      (+ (+ a.identity-elims b.identity-elims) extra-idents)
      (+ a.cse-hits b.cse-hits)
      chk
      a.inferred-binding
      tw)))

(define (ast-rw-from-child
  [new-id : i64]
  [orig-id : i64]
  [tid : i64]
  [const-val : i64]
  [changed : i32]
  [is-const : i32]
  [is-pure : i32]
  [cost-delta : i32]
  [extra-alloc : i64]
  [extra-folds : i64]
  [spans : i64]
  [extra-prunes : i64]
  [extra-idents : i64]
  [child : RewriteOutcome]
  [hash-key : u64]) : RewriteOutcome
  (let
    [chk : u64 (ast-mix child.checksum hash-key)]
    [tw : (Array i64 6)
      (array
        new-id
        orig-id
        tid
        (array-ref child.trace-words 0)
        (array-ref child.trace-words 2)
        (+ child.folds-applied extra-folds))]
    (RewriteOutcome
      new-id
      orig-id
      tid
      const-val
      changed
      is-const
      is-pure
      cost-delta
      (+ child.nodes-visited 1)
      (+ child.nodes-allocated extra-alloc)
      (+ child.folds-applied extra-folds)
      (+ child.spans-stripped spans)
      (+ child.branch-prunes extra-prunes)
      (+ child.identity-elims extra-idents)
      child.cse-hits
      chk
      child.inferred-binding
      tw)))

(define (ast-rw-fold-bitop [op-code : i32] [a : i64] [b : i64]) : i64
  (let
    [ua : u64 (cast a : u64)]
    [ub : u64 (cast b : u64)]
    [sh : u64 (bit-and ub 63)]
    (cond
      [(= op-code 0) (cast (bit-and ua ub) : i64)]
      [(= op-code 1) (cast (bit-or ua ub) : i64)]
      [(= op-code 2) (cast (bit-xor ua ub) : i64)]
      [(= op-code 3) (cast (shl ua sh) : i64)]
      [else (cast (shr ua sh) : i64)])))

(define (ast-rw-fold-cmp [cmp-code : i32] [a : i64] [b : i64]) : i32
  (cond
    [(= cmp-code 0)
      (if (= a b)
        1
        0)]
    [(= cmp-code 1)
      (if (!= a b)
        1
        0)]
    [(= cmp-code 2)
      (if (< a b)
        1
        0)]
    [(= cmp-code 3)
      (if (<= a b)
        1
        0)]
    [(= cmp-code 4)
      (if (> a b)
        1
        0)]
    [else
      (if (>= a b)
        1
        0)]))

;; Read-only 224-byte RewriteOutcome checksum folder
(define (ast-rw-fold-checksum
  [acc : u64]
  [out : RewriteOutcome]
  [expr-seg-bases : (Ptr i64)]
  [inferred : i64]
  [post-ty : i64]
  [eff : i64]
  [post-eff : i64]) : u64
  (let
    [a0 : u64 (ast-mix acc (cast inferred : u64))]
    [a1 : u64 (ast-mix a0 (cast post-ty : u64))]
    [a2 : u64 (ast-mix a1 (cast eff : u64))]
    [a3 : u64 (ast-mix a2 (cast post-eff : u64))]
    [a4 : u64 (ast-mix a3 out.checksum)]
    [a5 : u64 (ast-mix a4 out.inferred-binding.hash-tag)]
    [a6 : u64
      (ast-mix
        a5
        (cast
          (+
            (+ out.new-expr-id out.nodes-visited)
            (+ (+ out.folds-applied out.spans-stripped) out.cse-hits))
          : u64))]
    [a7 : u64
      (ast-mix
        a6
        (cast
          (+ (array-ref out.trace-words 0) (array-ref out.trace-words 5))
          : u64))]
    (ast-pool-mix-key expr-seg-bases out.new-expr-id post-ty a7)))

(define (ast-rw-identity-from2
  [kept : RewriteOutcome]
  [dropped : RewriteOutcome]
  [orig-id : i64]
  [res-ty : i64]
  [spans : i64]
  [extra-prunes : i64]
  [extra-idents : i64]
  [hash-key : u64]) : RewriteOutcome
  (let
    [out : RewriteOutcome kept]
    (set! out.orig-expr-id orig-id)
    (set! out.result-type-id res-ty)
    (set! out.changed 1)
    (set! out.cost-delta (- out.cost-delta 2))
    (set! out.nodes-visited (+ (+ kept.nodes-visited dropped.nodes-visited) 1))
    (set! out.nodes-allocated (+ kept.nodes-allocated dropped.nodes-allocated))
    (set! out.folds-applied (+ kept.folds-applied dropped.folds-applied))
    (set!
      out.spans-stripped
      (+ (+ kept.spans-stripped dropped.spans-stripped) spans))
    (set!
      out.branch-prunes
      (+ (+ kept.branch-prunes dropped.branch-prunes) extra-prunes))
    (set!
      out.identity-elims
      (+ (+ kept.identity-elims dropped.identity-elims) extra-idents))
    (set! out.cse-hits (+ kept.cse-hits dropped.cse-hits))
    (set!
      out.checksum
      (ast-mix (ast-mix kept.checksum dropped.checksum) hash-key))
    out))

(define (ast-rw-identity-from1
  [kept : RewriteOutcome]
  [orig-id : i64]
  [res-ty : i64]
  [spans : i64]
  [hash-key : u64]) : RewriteOutcome
  (let
    [out : RewriteOutcome kept]
    (set! out.orig-expr-id orig-id)
    (set! out.result-type-id res-ty)
    (set! out.changed 1)
    (set! out.cost-delta (- out.cost-delta 1))
    (set! out.nodes-visited (+ kept.nodes-visited 1))
    (set! out.spans-stripped (+ kept.spans-stripped spans))
    (set! out.identity-elims (+ kept.identity-elims 1))
    (set! out.checksum (ast-mix kept.checksum hash-key))
    out))

;; 48-arm algebraic/constant-folding rewriter returning 224-byte RewriteOutcome
(define (ast-rw-expr-node
  [pool : (&mut PoolState)]
  [expr-seg-bases : (MutPtr i64)]
  [expr-seg-ptrs : (MutPtr i64)]
  [expr-nodes : (MutPtr AstExpr)]
  [type-seg-ptrs : (Ptr i64)]
  [bindings : (&mut (Slice ResolvedBinding))]
  [rw-cache : (&mut (Slice RewriteOutcome))]
  [env : TypeEnvView]
  [cur-id : i64]
  [orig-id : i64]
  [spans : i64]
  [expr : (& AstExpr)]) : RewriteOutcome
  (let
    [e-bases-ro : (Ptr i64)
      (unsafe
        (ptr-cast expr-seg-bases : (Ptr i64)))]
    [e-ptrs-ro : (Ptr i64)
      (unsafe
        (ptr-cast expr-seg-ptrs : (Ptr i64)))]
    [hkey : u64 (ast-pool-mix-key e-bases-ro cur-id spans env.env-hash)]
    [span-ch : i32
      (if (> spans 0)
        1
        0)]
    (match expr
      [(LitInt val width _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          (if (= width 32)
            ty-id-i32
            ty-id-i64)
          val
          span-ch
          1
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitUint val width _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          (if (= width 32)
            ty-id-u32
            ty-id-u64)
          (cast val : i64)
          span-ch
          1
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitBool val _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          ty-id-bool
          (cast val : i64)
          span-ch
          1
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitChar cp _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          ty-id-char
          (cast cp : i64)
          span-ch
          1
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitFloat bits is-f64 _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          (if (!= is-f64 0)
            ty-id-f64
            ty-id-f32)
          bits
          span-ch
          0
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitUnit _ _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          ty-id-unit
          0
          span-ch
          1
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitString sym _ _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          ty-id-string
          sym
          span-ch
          0
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LitNull tid _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          (ast-type-resolve-id type-seg-ptrs tid)
          0
          span-ch
          0
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(LocalVar _ _ sym cached)
        (let
          [b : ResolvedBinding
            (ast-env-lookup-binding
              (slice-view bindings 0 (length bindings))
              env
              sym
              cached)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs b.type-id)]
          (if (and (= b.binding-kind bind-kind-const) (= rt ty-id-i64))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitInt b.const-val 64 1))]
              (ast-rw-make-leaf
                nid
                orig-id
                ty-id-i64
                b.const-val
                1
                1
                1
                -1
                1
                1
                spans
                b
                hkey))
            (ast-rw-make-leaf
              cur-id
              orig-id
              rt
              0
              span-ch
              0
              1
              0
              0
              0
              spans
              b
              hkey)))]
      [(ParamVar _ _ sym cached)
        (let
          [b : ResolvedBinding
            (ast-env-lookup-binding
              (slice-view bindings 0 (length bindings))
              env
              sym
              cached)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs b.type-id)]
          (ast-rw-make-leaf cur-id orig-id rt 0 span-ch 0 1 0 0 0 spans b hkey))]
      [(GlobalVar _ _ sym cached)
        (let
          [b : ResolvedBinding
            (ast-env-lookup-binding
              (slice-view bindings 0 (length bindings))
              env
              sym
              cached)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs b.type-id)]
          (if (and (= b.binding-kind bind-kind-const) (= rt ty-id-i64))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitInt b.const-val 64 1))]
              (ast-rw-make-leaf
                nid
                orig-id
                ty-id-i64
                b.const-val
                1
                1
                1
                -1
                1
                1
                spans
                b
                hkey))
            (ast-rw-make-leaf
              cur-id
              orig-id
              rt
              0
              span-ch
              0
              1
              0
              0
              0
              spans
              b
              hkey)))]
      [(ConstRef _ _ val tid)
        (let
          [rt : i64 (ast-type-resolve-id type-seg-ptrs tid)]
          (if (= rt ty-id-i64)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitInt val 64 1))]
              (ast-rw-make-leaf
                nid
                orig-id
                ty-id-i64
                val
                1
                1
                1
                -1
                1
                1
                spans
                (ast-make-empty-binding)
                hkey))
            (ast-rw-make-leaf
              cur-id
              orig-id
              rt
              val
              span-ch
              0
              1
              0
              0
              0
              spans
              (ast-make-empty-binding)
              hkey)))]
      [(EnumUnitLit _ vidx tid)
        (ast-rw-make-leaf
          cur-id
          orig-id
          (ast-type-resolve-id type-seg-ptrs tid)
          (cast vidx : i64)
          span-ch
          0
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(SizeOfType tid align-mode _)
        (let
          [lay : i64 (ast-type-layout-id type-seg-ptrs tid)]
          [val : i64
            (if (= align-mode 0)
              (ast-layout-size lay)
              (ast-layout-align lay))]
          [nid : i64
            (ast-expr-pool-push!
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              (LitInt val 64 1))]
          (ast-rw-make-leaf
            nid
            orig-id
            ty-id-i64
            val
            1
            1
            1
            -1
            1
            1
            spans
            (ast-make-empty-binding)
            hkey))]
      [(BreakExpr _ _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          ty-id-never
          0
          span-ch
          0
          0
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(ContinueExpr _ _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          ty-id-never
          0
          span-ch
          0
          0
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(Wildcard hint _)
        (ast-rw-make-leaf
          cur-id
          orig-id
          (ast-type-resolve-id type-seg-ptrs hint)
          0
          span-ch
          0
          1
          0
          0
          0
          spans
          (ast-make-empty-binding)
          hkey)]
      [(Spanned inner _ _ _ _ _)
        (ast-rw-expr-id
          pool
          expr-seg-bases
          expr-seg-ptrs
          expr-nodes
          type-seg-ptrs
          bindings
          rw-cache
          env
          inner)]
      [(Neg op hint)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          (if (and (!= co.is-const 0) (= co.result-type-id ty-id-i64))
            (let
              [nv : i64 (ast-wrap-neg co.const-value)]
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitInt nv 64 1))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-i64
                nv
                1
                1
                1
                -2
                1
                1
                spans
                0
                0
                co
                hkey))
            (let
              [inner-node : AstExpr
                (ast-expr-pool-get e-ptrs-ro co.new-expr-id)]
              (match (& inner-node)
                [(Neg inner-op _)
                  (ast-rw-from-child
                    inner-op
                    orig-id
                    co.result-type-id
                    0
                    1
                    0
                    co.is-pure
                    -2
                    0
                    0
                    spans
                    0
                    1
                    co
                    hkey)]
                [_
                  (if (!= co.changed 0)
                    (let
                      [nid : i64
                        (ast-expr-pool-push!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          (Neg co.new-expr-id hint))]
                      (ast-rw-from-child
                        nid
                        orig-id
                        co.result-type-id
                        0
                        1
                        0
                        co.is-pure
                        0
                        1
                        0
                        spans
                        0
                        0
                        co
                        hkey))
                    (ast-rw-from-child
                      cur-id
                      orig-id
                      co.result-type-id
                      0
                      span-ch
                      0
                      co.is-pure
                      0
                      0
                      0
                      spans
                      0
                      0
                      co
                      hkey))]))))]
      [(BitNot op hint)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          (if (and (!= co.is-const 0) (= co.result-type-id ty-id-i64))
            (let
              [nv : i64 (bit-not co.const-value)]
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitInt nv 64 1))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-i64
                nv
                1
                1
                1
                -2
                1
                1
                spans
                0
                0
                co
                hkey))
            (let
              [inner-node : AstExpr
                (ast-expr-pool-get e-ptrs-ro co.new-expr-id)]
              (match (& inner-node)
                [(BitNot inner-op _)
                  (ast-rw-from-child
                    inner-op
                    orig-id
                    co.result-type-id
                    0
                    1
                    0
                    co.is-pure
                    -2
                    0
                    0
                    spans
                    0
                    1
                    co
                    hkey)]
                [_
                  (if (!= co.changed 0)
                    (let
                      [nid : i64
                        (ast-expr-pool-push!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          (BitNot co.new-expr-id hint))]
                      (ast-rw-from-child
                        nid
                        orig-id
                        co.result-type-id
                        0
                        1
                        0
                        co.is-pure
                        0
                        1
                        0
                        spans
                        0
                        0
                        co
                        hkey))
                    (ast-rw-from-child
                      cur-id
                      orig-id
                      co.result-type-id
                      0
                      span-ch
                      0
                      co.is-pure
                      0
                      0
                      0
                      spans
                      0
                      0
                      co
                      hkey))]))))]
      [(LogNot op)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          (if (and (!= co.is-const 0) (= co.result-type-id ty-id-bool))
            (let
              [nv : i32
                (if (= co.const-value 0)
                  1
                  0)]
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitBool nv 0))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-bool
                (cast nv : i64)
                1
                1
                1
                -2
                1
                1
                spans
                0
                0
                co
                hkey))
            (let
              [inner-node : AstExpr
                (ast-expr-pool-get e-ptrs-ro co.new-expr-id)]
              (match (& inner-node)
                [(LogNot inner-op)
                  (ast-rw-from-child
                    inner-op
                    orig-id
                    ty-id-bool
                    0
                    1
                    0
                    co.is-pure
                    -2
                    0
                    0
                    spans
                    0
                    1
                    co
                    hkey)]
                [_
                  (if (!= co.changed 0)
                    (let
                      [nid : i64
                        (ast-expr-pool-push!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          (LogNot co.new-expr-id))]
                      (ast-rw-from-child
                        nid
                        orig-id
                        ty-id-bool
                        0
                        1
                        0
                        co.is-pure
                        0
                        1
                        0
                        spans
                        0
                        0
                        co
                        hkey))
                    (ast-rw-from-child
                      cur-id
                      orig-id
                      ty-id-bool
                      0
                      span-ch
                      0
                      co.is-pure
                      0
                      0
                      0
                      spans
                      0
                      0
                      co
                      hkey))]))))]
      [(CastExpr op target ckind cflags)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs target)]
          (if (= co.result-type-id rt)
            (ast-rw-identity-from1 co orig-id rt spans hkey)
            (if (!= co.changed 0)
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (CastExpr co.new-expr-id rt ckind cflags))]
                (ast-rw-from-child
                  nid
                  orig-id
                  rt
                  0
                  1
                  0
                  co.is-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  co
                  hkey))
              (ast-rw-from-child
                cur-id
                orig-id
                rt
                0
                span-ch
                0
                co.is-pure
                0
                0
                0
                spans
                0
                0
                co
                hkey))))]
      [(TypeAnn op ann)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs ann)]
          (if (= co.result-type-id rt)
            (ast-rw-identity-from1 co orig-id rt spans hkey)
            (if (!= co.changed 0)
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (TypeAnn co.new-expr-id rt))]
                (ast-rw-from-child
                  nid
                  orig-id
                  rt
                  0
                  1
                  0
                  co.is-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  co
                  hkey))
              (ast-rw-from-child
                cur-id
                orig-id
                rt
                0
                span-ch
                0
                co.is-pure
                0
                0
                0
                spans
                0
                0
                co
                hkey))))]
      [(BorrowShared op lt)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (BorrowShared co.new-expr-id lt))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-ref-i64
                0
                1
                0
                co.is-pure
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              ty-id-ref-i64
              0
              span-ch
              0
              co.is-pure
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(BorrowMut op lt)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (BorrowMut co.new-expr-id lt))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-ref-mut-i64
                0
                1
                0
                co.is-pure
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              ty-id-ref-mut-i64
              0
              span-ch
              0
              co.is-pure
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(DerefExpr op checked dflags)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          [elem-ty : i64 (ast-type-deref-elem type-seg-ptrs co.result-type-id)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (DerefExpr co.new-expr-id checked dflags))]
              (ast-rw-from-child
                nid
                orig-id
                elem-ty
                0
                1
                0
                co.is-pure
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              elem-ty
              0
              span-ch
              0
              co.is-pure
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(BoxAlloc op arena-id bflags)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              op)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (BoxAlloc co.new-expr-id arena-id bflags))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-box-i64
                0
                1
                0
                co.is-pure
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              ty-id-box-i64
              0
              span-ch
              0
              co.is-pure
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(FieldGet base fidx fhash cached)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              base)]
          [ft : i64 (ast-type-field-type type-seg-ptrs co.result-type-id fidx)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (FieldGet co.new-expr-id fidx fhash cached))]
              (ast-rw-from-child
                nid
                orig-id
                ft
                0
                1
                0
                co.is-pure
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              ft
              0
              span-ch
              0
              co.is-pure
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(TupleGet base eidx ecnt)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              base)]
          [et : i64 (ast-type-tuple-elem type-seg-ptrs co.result-type-id eidx)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (TupleGet co.new-expr-id eidx ecnt))]
              (ast-rw-from-child
                nid
                orig-id
                et
                0
                1
                0
                co.is-pure
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              et
              0
              span-ch
              0
              co.is-pure
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(ReturnExpr val fn-ret)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              val)]
          (if (!= co.changed 0)
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (ReturnExpr co.new-expr-id fn-ret))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-never
                0
                1
                0
                0
                0
                1
                0
                spans
                0
                0
                co
                hkey))
            (ast-rw-from-child
              cur-id
              orig-id
              ty-id-never
              0
              span-ch
              0
              0
              0
              0
              0
              spans
              0
              0
              co
              hkey)))]
      [(Add lhs rhs wmode aflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          [res-ty : i64
            (if (= lo.result-type-id ty-id-never)
              ro.result-type-id
              lo.result-type-id)]
          [both-pure : i32
            (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
              1
              0)]
          (cond
            [(and (= res-ty ty-id-i64) (!= lo.is-const 0) (!= ro.is-const 0))
              (let
                [nv : i64 (ast-wrap-add lo.const-value ro.const-value)]
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt nv 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  nv
                  1
                  1
                  1
                  -3
                  1
                  1
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [(and (= res-ty ty-id-i64) (!= ro.is-const 0) (= ro.const-value 0))
              (ast-rw-identity-from2 lo ro orig-id res-ty spans 0 1 hkey)]
            [(and (= res-ty ty-id-i64) (!= lo.is-const 0) (= lo.const-value 0))
              (ast-rw-identity-from2 ro lo orig-id res-ty spans 0 1 hkey)]
            [(or (!= lo.changed 0) (!= ro.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Add lo.new-expr-id ro.new-expr-id wmode aflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  res-ty
                  0
                  1
                  0
                  both-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [else
              (ast-rw-combine2
                cur-id
                orig-id
                res-ty
                0
                span-ch
                0
                both-pure
                0
                0
                0
                spans
                0
                0
                lo
                ro
                hkey)]))]
      [(Sub lhs rhs wmode sflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          [res-ty : i64
            (if (= lo.result-type-id ty-id-never)
              ro.result-type-id
              lo.result-type-id)]
          [both-pure : i32
            (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
              1
              0)]
          (cond
            [(and (= res-ty ty-id-i64) (!= lo.is-const 0) (!= ro.is-const 0))
              (let
                [nv : i64 (ast-wrap-sub lo.const-value ro.const-value)]
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt nv 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  nv
                  1
                  1
                  1
                  -3
                  1
                  1
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [(and (= res-ty ty-id-i64) (!= ro.is-const 0) (= ro.const-value 0))
              (ast-rw-identity-from2 lo ro orig-id res-ty spans 0 1 hkey)]
            [(and
                (= res-ty ty-id-i64)
                (= lo.new-expr-id ro.new-expr-id)
                (!= both-pure 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt 0 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  0
                  1
                  1
                  1
                  -3
                  1
                  0
                  spans
                  0
                  1
                  lo
                  ro
                  hkey))]
            [(or (!= lo.changed 0) (!= ro.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Sub lo.new-expr-id ro.new-expr-id wmode sflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  res-ty
                  0
                  1
                  0
                  both-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [else
              (ast-rw-combine2
                cur-id
                orig-id
                res-ty
                0
                span-ch
                0
                both-pure
                0
                0
                0
                spans
                0
                0
                lo
                ro
                hkey)]))]
      [(Mul lhs rhs wmode mflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          [res-ty : i64
            (if (= lo.result-type-id ty-id-never)
              ro.result-type-id
              lo.result-type-id)]
          [both-pure : i32
            (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
              1
              0)]
          (cond
            [(and (= res-ty ty-id-i64) (!= lo.is-const 0) (!= ro.is-const 0))
              (let
                [nv : i64 (ast-wrap-mul lo.const-value ro.const-value)]
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt nv 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  nv
                  1
                  1
                  1
                  -4
                  1
                  1
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [(and (= res-ty ty-id-i64) (!= ro.is-const 0) (= ro.const-value 1))
              (ast-rw-identity-from2 lo ro orig-id res-ty spans 0 1 hkey)]
            [(and (= res-ty ty-id-i64) (!= lo.is-const 0) (= lo.const-value 1))
              (ast-rw-identity-from2 ro lo orig-id res-ty spans 0 1 hkey)]
            [(and
                (= res-ty ty-id-i64)
                (!= ro.is-const 0)
                (= ro.const-value 0)
                (!= (bit-and (ast-expr-effect-id e-ptrs-ro lo.new-expr-id) 1) 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt 0 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  0
                  1
                  1
                  1
                  -4
                  1
                  0
                  spans
                  0
                  1
                  lo
                  ro
                  hkey))]
            [(and
                (= res-ty ty-id-i64)
                (!= lo.is-const 0)
                (= lo.const-value 0)
                (!= (bit-and (ast-expr-effect-id e-ptrs-ro ro.new-expr-id) 1) 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt 0 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  0
                  1
                  1
                  1
                  -4
                  1
                  0
                  spans
                  0
                  1
                  lo
                  ro
                  hkey))]
            [(or (!= lo.changed 0) (!= ro.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Mul lo.new-expr-id ro.new-expr-id wmode mflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  res-ty
                  0
                  1
                  0
                  both-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [else
              (ast-rw-combine2
                cur-id
                orig-id
                res-ty
                0
                span-ch
                0
                both-pure
                0
                0
                0
                spans
                0
                0
                lo
                ro
                hkey)]))]
      [(DivMod lhs rhs is-mod dflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          [res-ty : i64
            (if (= lo.result-type-id ty-id-never)
              ro.result-type-id
              lo.result-type-id)]
          [safe-div : bool
            (and
              (!= ro.const-value 0)
              (or
                (!= lo.const-value (- -9223372036854775807 1))
                (!= ro.const-value -1)))]
          (cond
            [(and
                (= res-ty ty-id-i64)
                (!= lo.is-const 0)
                (!= ro.is-const 0)
                safe-div)
              (let
                [nv : i64
                  (if (= is-mod 0)
                    (/ lo.const-value ro.const-value)
                    (% lo.const-value ro.const-value))]
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt nv 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  nv
                  1
                  1
                  1
                  -5
                  1
                  1
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [(and
                (= res-ty ty-id-i64)
                (= is-mod 0)
                (!= ro.is-const 0)
                (= ro.const-value 1))
              (ast-rw-identity-from2 lo ro orig-id res-ty spans 0 1 hkey)]
            [(or (!= lo.changed 0) (!= ro.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (DivMod lo.new-expr-id ro.new-expr-id is-mod dflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  res-ty
                  0
                  1
                  0
                  0
                  0
                  1
                  0
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [else
              (ast-rw-combine2
                cur-id
                orig-id
                res-ty
                0
                span-ch
                0
                0
                0
                0
                0
                spans
                0
                0
                lo
                ro
                hkey)]))]
      [(BitOp lhs rhs op-code bflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          [res-ty : i64
            (if (= lo.result-type-id ty-id-never)
              ro.result-type-id
              lo.result-type-id)]
          [both-pure : i32
            (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
              1
              0)]
          (cond
            [(and (= res-ty ty-id-i64) (!= lo.is-const 0) (!= ro.is-const 0))
              (let
                [nv : i64
                  (ast-rw-fold-bitop op-code lo.const-value ro.const-value)]
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt nv 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  nv
                  1
                  1
                  1
                  -3
                  1
                  1
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [(and
                (= res-ty ty-id-i64)
                (!= ro.is-const 0)
                (= ro.const-value 0)
                (or (= op-code 1) (= op-code 2) (= op-code 3) (= op-code 4)))
              (ast-rw-identity-from2 lo ro orig-id res-ty spans 0 1 hkey)]
            [(and
                (= res-ty ty-id-i64)
                (= op-code 0)
                (!= ro.is-const 0)
                (= ro.const-value 0)
                (!= lo.is-pure 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitInt 0 64 1))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-i64
                  0
                  1
                  1
                  1
                  -3
                  1
                  0
                  spans
                  0
                  1
                  lo
                  ro
                  hkey))]
            [(or (!= lo.changed 0) (!= ro.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (BitOp lo.new-expr-id ro.new-expr-id op-code bflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  res-ty
                  0
                  1
                  0
                  both-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [else
              (ast-rw-combine2
                cur-id
                orig-id
                res-ty
                0
                span-ch
                0
                both-pure
                0
                0
                0
                spans
                0
                0
                lo
                ro
                hkey)]))]
      [(CmpOp lhs rhs cmp-code cflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          [both-pure : i32
            (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
              1
              0)]
          (cond
            [(and
                (= lo.result-type-id ty-id-i64)
                (!= lo.is-const 0)
                (!= ro.is-const 0))
              (let
                [bv : i32
                  (ast-rw-fold-cmp cmp-code lo.const-value ro.const-value)]
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LitBool bv 0))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-bool
                  (cast bv : i64)
                  1
                  1
                  1
                  -3
                  1
                  1
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [(or (!= lo.changed 0) (!= ro.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (CmpOp lo.new-expr-id ro.new-expr-id cmp-code cflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  ty-id-bool
                  0
                  1
                  0
                  both-pure
                  0
                  1
                  0
                  spans
                  0
                  0
                  lo
                  ro
                  hkey))]
            [else
              (ast-rw-combine2
                cur-id
                orig-id
                ty-id-bool
                0
                span-ch
                0
                both-pure
                0
                0
                0
                spans
                0
                0
                lo
                ro
                hkey)]))]
      [(LogAnd lhs rhs)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          (if (and (!= lo.is-const 0) (= lo.const-value 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitBool 0 0))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-bool
                0
                1
                1
                1
                -3
                1
                1
                spans
                1
                0
                lo
                hkey))
            (let
              [ro : RewriteOutcome
                (ast-rw-expr-id
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  type-seg-ptrs
                  bindings
                  rw-cache
                  env
                  rhs)]
              [both-pure : i32
                (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
                  1
                  0)]
              (cond
                [(and (!= lo.is-const 0) (!= lo.const-value 0))
                  (ast-rw-identity-from2
                    ro
                    lo
                    orig-id
                    ty-id-bool
                    spans
                    0
                    1
                    hkey)]
                [(or (!= lo.changed 0) (!= ro.changed 0))
                  (let
                    [nid : i64
                      (ast-expr-pool-push!
                        pool
                        expr-seg-bases
                        expr-seg-ptrs
                        expr-nodes
                        (LogAnd lo.new-expr-id ro.new-expr-id))]
                    (ast-rw-combine2
                      nid
                      orig-id
                      ty-id-bool
                      0
                      1
                      0
                      both-pure
                      0
                      1
                      0
                      spans
                      0
                      0
                      lo
                      ro
                      hkey))]
                [else
                  (ast-rw-combine2
                    cur-id
                    orig-id
                    ty-id-bool
                    0
                    span-ch
                    0
                    both-pure
                    0
                    0
                    0
                    spans
                    0
                    0
                    lo
                    ro
                    hkey)]))))]
      [(LogOr lhs rhs)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          (if (and (!= lo.is-const 0) (!= lo.const-value 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitBool 1 0))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-bool
                1
                1
                1
                1
                -3
                1
                1
                spans
                1
                0
                lo
                hkey))
            (let
              [ro : RewriteOutcome
                (ast-rw-expr-id
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  type-seg-ptrs
                  bindings
                  rw-cache
                  env
                  rhs)]
              [both-pure : i32
                (if (and (!= lo.is-pure 0) (!= ro.is-pure 0))
                  1
                  0)]
              (cond
                [(and (!= lo.is-const 0) (= lo.const-value 0))
                  (ast-rw-identity-from2
                    ro
                    lo
                    orig-id
                    ty-id-bool
                    spans
                    0
                    1
                    hkey)]
                [(or (!= lo.changed 0) (!= ro.changed 0))
                  (let
                    [nid : i64
                      (ast-expr-pool-push!
                        pool
                        expr-seg-bases
                        expr-seg-ptrs
                        expr-nodes
                        (LogOr lo.new-expr-id ro.new-expr-id))]
                    (ast-rw-combine2
                      nid
                      orig-id
                      ty-id-bool
                      0
                      1
                      0
                      both-pure
                      0
                      1
                      0
                      spans
                      0
                      0
                      lo
                      ro
                      hkey))]
                [else
                  (ast-rw-combine2
                    cur-id
                    orig-id
                    ty-id-bool
                    0
                    span-ch
                    0
                    both-pure
                    0
                    0
                    0
                    spans
                    0
                    0
                    lo
                    ro
                    hkey)]))))]
      [(IndexGet arr idx checked iflags)
        (let
          [ao : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              arr)]
          [io-res : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              idx)]
          [elem-ty : i64 (ast-type-index-elem type-seg-ptrs ao.result-type-id)]
          [both-pure : i32
            (if (and (!= ao.is-pure 0) (!= io-res.is-pure 0))
              1
              0)]
          (if (or (!= ao.changed 0) (!= io-res.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (IndexGet ao.new-expr-id io-res.new-expr-id checked iflags))]
              (ast-rw-combine2
                nid
                orig-id
                elem-ty
                0
                1
                0
                both-pure
                0
                1
                0
                spans
                0
                0
                ao
                io-res
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              elem-ty
              0
              span-ch
              0
              both-pure
              0
              0
              0
              spans
              0
              0
              ao
              io-res
              hkey)))]
      [(AssignExpr lhs rhs op-code aflags)
        (let
          [lo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              lhs)]
          [ro : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              rhs)]
          (if (or (!= lo.changed 0) (!= ro.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (AssignExpr lo.new-expr-id ro.new-expr-id op-code aflags))]
              (ast-rw-combine2
                nid
                orig-id
                ty-id-unit
                0
                1
                0
                0
                0
                1
                0
                spans
                0
                0
                lo
                ro
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              ty-id-unit
              0
              span-ch
              0
              0
              0
              0
              0
              spans
              0
              0
              lo
              ro
              hkey)))]
      [(LetBind sym init body ann)
        (let
          [io-res : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              init)]
          [ra : i64 (ast-type-resolve-id type-seg-ptrs ann)]
          [saved-bind-count : i64 pool.binding-count]
          [bkind : i32
            (if (and (!= io-res.is-const 0) (= ra ty-id-i64))
              bind-kind-const
              bind-kind-local)]
          [nb : ResolvedBinding
            (ResolvedBinding
              sym
              ra
              io-res.new-expr-id
              io-res.const-value
              (cast (+ env.scope-depth 1) : i32)
              (cast saved-bind-count : i32)
              bkind
              0
              0
              hkey)]
          [new-cnt : i64
            (if (< pool.binding-count pool.binding-cap)
              (+ (ast-bind-push! pool bindings nb) 1)
              pool.binding-count)]
          [child-env : TypeEnvView
            (if (= bkind bind-kind-const)
              (let
                [next : TypeEnvView env]
                (set! next.scope-depth (+ env.scope-depth 1))
                (set! next.binding-count new-cnt)
                (set! next.flags (bit-or env.flags 8))
                (set! next.env-hash (ast-mix env.env-hash (cast sym : u64)))
                (when
                  (= (array-ref next.fast-syms 0) sym)
                  (set! (array-ref next.fast-syms 0) -1))
                (when
                  (= (array-ref next.fast-syms 1) sym)
                  (set! (array-ref next.fast-syms 1) -1))
                (when
                  (= (array-ref next.fast-syms 2) sym)
                  (set! (array-ref next.fast-syms 2) -1))
                (when
                  (= (array-ref next.fast-syms 3) sym)
                  (set! (array-ref next.fast-syms 3) -1))
                next)
              (ast-env-push-local env sym ra new-cnt))]
          [bo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              child-env
              body)]
          [both-pure : i32
            (if (and (!= io-res.is-pure 0) (!= bo.is-pure 0))
              1
              0)]
          (set! pool.binding-count saved-bind-count)
          (if (or (!= io-res.changed 0) (!= bo.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LetBind sym io-res.new-expr-id bo.new-expr-id ra))]
              (ast-rw-combine2
                nid
                orig-id
                bo.result-type-id
                bo.const-value
                1
                0
                both-pure
                0
                1
                0
                spans
                0
                0
                io-res
                bo
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              bo.result-type-id
              0
              span-ch
              0
              both-pure
              0
              0
              0
              spans
              0
              0
              io-res
              bo
              hkey)))]
      [(IfExpr cond-id then-id else-id merge-ty)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              cond-id)]
          [rm : i64 (ast-type-resolve-id type-seg-ptrs merge-ty)]
          (if (!= co.is-const 0)
            (let
              [taken-id : i64
                (if (!= co.const-value 0)
                  then-id
                  else-id)]
              [to : RewriteOutcome
                (ast-rw-expr-id
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  type-seg-ptrs
                  bindings
                  rw-cache
                  env
                  taken-id)]
              (ast-rw-identity-from2
                to
                co
                orig-id
                (if (= to.result-type-id ty-id-never)
                  rm
                  to.result-type-id)
                spans
                1
                0
                hkey))
            (let
              [to : RewriteOutcome
                (ast-rw-expr-id
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  type-seg-ptrs
                  bindings
                  rw-cache
                  env
                  then-id)]
              [eo : RewriteOutcome
                (ast-rw-expr-id
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  type-seg-ptrs
                  bindings
                  rw-cache
                  env
                  else-id)]
              [br-pure : i32
                (if (and (!= to.is-pure 0) (!= eo.is-pure 0))
                  1
                  0)]
              [all-pure : i32
                (if (and (!= co.is-pure 0) (!= br-pure 0))
                  1
                  0)]
              [bcomb : RewriteOutcome
                (ast-rw-combine2
                  to.new-expr-id
                  orig-id
                  rm
                  0
                  (if (or (!= to.changed 0) (!= eo.changed 0))
                    1
                    0)
                  0
                  br-pure
                  0
                  0
                  0
                  0
                  0
                  0
                  to
                  eo
                  hkey)]
              (if (or (!= co.changed 0) (!= bcomb.changed 0))
                (let
                  [nid : i64
                    (ast-expr-pool-push!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      (IfExpr co.new-expr-id to.new-expr-id eo.new-expr-id rm))]
                  (ast-rw-combine2
                    nid
                    orig-id
                    rm
                    0
                    1
                    0
                    all-pure
                    0
                    1
                    0
                    spans
                    0
                    0
                    co
                    bcomb
                    hkey))
                (ast-rw-combine2
                  cur-id
                  orig-id
                  rm
                  0
                  span-ch
                  0
                  all-pure
                  0
                  0
                  0
                  spans
                  0
                  0
                  co
                  bcomb
                  hkey)))))]
      [(Seq2 fst snd sid sflags)
        (let
          [fo : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              fst)]
          [so : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              snd)]
          [fst-eff : i64 (ast-expr-effect-id e-ptrs-ro fo.new-expr-id)]
          (if (!= (bit-and fst-eff 1) 0)
            (ast-rw-identity-from2
              so
              fo
              orig-id
              so.result-type-id
              spans
              0
              1
              hkey)
            (if (or (!= fo.changed 0) (!= so.changed 0))
              (let
                [nid : i64
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Seq2 fo.new-expr-id so.new-expr-id sid sflags))]
                (ast-rw-combine2
                  nid
                  orig-id
                  so.result-type-id
                  0
                  1
                  0
                  0
                  0
                  1
                  0
                  spans
                  0
                  0
                  fo
                  so
                  hkey))
              (ast-rw-combine2
                cur-id
                orig-id
                so.result-type-id
                0
                span-ch
                0
                0
                0
                0
                0
                spans
                0
                0
                fo
                so
                hkey))))]
      [(WhileLoop cond-id body-id lid wflags)
        (let
          [co : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              cond-id)]
          (if (and (!= co.is-const 0) (= co.const-value 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (LitUnit 0 0))]
              (ast-rw-from-child
                nid
                orig-id
                ty-id-unit
                0
                1
                1
                1
                -5
                1
                0
                spans
                1
                0
                co
                hkey))
            (let
              [loop-env : TypeEnvView (ast-env-enter-loop env)]
              [bo : RewriteOutcome
                (ast-rw-expr-id
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  type-seg-ptrs
                  bindings
                  rw-cache
                  loop-env
                  body-id)]
              (if (or (!= co.changed 0) (!= bo.changed 0))
                (let
                  [nid : i64
                    (ast-expr-pool-push!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      (WhileLoop co.new-expr-id bo.new-expr-id lid wflags))]
                  (ast-rw-combine2
                    nid
                    orig-id
                    ty-id-unit
                    0
                    1
                    0
                    0
                    0
                    1
                    0
                    spans
                    0
                    0
                    co
                    bo
                    hkey))
                (ast-rw-combine2
                  cur-id
                  orig-id
                  ty-id-unit
                  0
                  span-ch
                  0
                  0
                  0
                  0
                  0
                  spans
                  0
                  0
                  co
                  bo
                  hkey)))))]
      [(CallDirect callee-id a0 a1 ret-hint)
        (let
          [o0 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              a0)]
          [o1 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              a1)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs ret-hint)]
          (if (or (!= o0.changed 0) (!= o1.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (CallDirect callee-id o0.new-expr-id o1.new-expr-id rt))]
              (ast-rw-combine2
                nid
                orig-id
                rt
                0
                1
                0
                0
                0
                1
                0
                spans
                0
                0
                o0
                o1
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              rt
              0
              span-ch
              0
              0
              0
              0
              0
              spans
              0
              0
              o0
              o1
              hkey)))]
      [(CallIndirect fn-e a0 a1 sig-type)
        (let
          [of : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              fn-e)]
          [o0 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              a0)]
          [o1 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              a1)]
          [rt : i64 (ast-type-fn-part type-seg-ptrs of.result-type-id 2)]
          [acomb : RewriteOutcome
            (ast-rw-combine2
              o0.new-expr-id
              orig-id
              rt
              0
              (if (or (!= o0.changed 0) (!= o1.changed 0))
                1
                0)
              0
              0
              0
              0
              0
              0
              0
              0
              o0
              o1
              hkey)]
          (if (or (!= of.changed 0) (!= acomb.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (CallIndirect
                    of.new-expr-id
                    o0.new-expr-id
                    o1.new-expr-id
                    sig-type))]
              (ast-rw-combine2
                nid
                orig-id
                rt
                0
                1
                0
                0
                0
                1
                0
                spans
                0
                0
                of
                acomb
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              rt
              0
              span-ch
              0
              0
              0
              0
              0
              spans
              0
              0
              of
              acomb
              hkey)))]
      [(StructInit sid f0 f1 tid)
        (let
          [o0 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              f0)]
          [o1 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              f1)]
          [rt : i64 (ast-type-resolve-id type-seg-ptrs tid)]
          [both-pure : i32
            (if (and (!= o0.is-pure 0) (!= o1.is-pure 0))
              1
              0)]
          (if (or (!= o0.changed 0) (!= o1.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (StructInit sid o0.new-expr-id o1.new-expr-id rt))]
              (ast-rw-combine2
                nid
                orig-id
                rt
                0
                1
                0
                both-pure
                0
                1
                0
                spans
                0
                0
                o0
                o1
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              rt
              0
              span-ch
              0
              both-pure
              0
              0
              0
              spans
              0
              0
              o0
              o1
              hkey)))]
      [(Match2 scr a0 a1 arm-meta)
        (let
          [os : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              env
              scr)]
          [arm-env : TypeEnvView
            (ast-env-push-local
              env
              (+ 900 arm-meta)
              ty-id-i64
              env.binding-count)]
          [o0 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              arm-env
              a0)]
          [o1 : RewriteOutcome
            (ast-rw-expr-id
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              type-seg-ptrs
              bindings
              rw-cache
              arm-env
              a1)]
          [rt : i64
            (if (= o0.result-type-id ty-id-never)
              o1.result-type-id
              o0.result-type-id)]
          [arms-pure : i32
            (if (and (!= o0.is-pure 0) (!= o1.is-pure 0))
              1
              0)]
          [all-pure : i32
            (if (and (!= os.is-pure 0) (!= arms-pure 0))
              1
              0)]
          [acomb : RewriteOutcome
            (ast-rw-combine2
              o0.new-expr-id
              orig-id
              rt
              0
              (if (or (!= o0.changed 0) (!= o1.changed 0))
                1
                0)
              0
              arms-pure
              0
              0
              0
              0
              0
              0
              o0
              o1
              hkey)]
          (if (or (!= os.changed 0) (!= acomb.changed 0))
            (let
              [nid : i64
                (ast-expr-pool-push!
                  pool
                  expr-seg-bases
                  expr-seg-ptrs
                  expr-nodes
                  (Match2 os.new-expr-id o0.new-expr-id o1.new-expr-id arm-meta))]
              (ast-rw-combine2
                nid
                orig-id
                rt
                0
                1
                0
                all-pure
                0
                1
                0
                spans
                0
                0
                os
                acomb
                hkey))
            (ast-rw-combine2
              cur-id
              orig-id
              rt
              0
              span-ch
              0
              all-pure
              0
              0
              0
              spans
              0
              0
              os
              acomb
              hkey)))])))

(define (ast-rw-expr-id
  [pool : (&mut PoolState)]
  [expr-seg-bases : (MutPtr i64)]
  [expr-seg-ptrs : (MutPtr i64)]
  [expr-nodes : (MutPtr AstExpr)]
  [type-seg-ptrs : (Ptr i64)]
  [bindings : (&mut (Slice ResolvedBinding))]
  [rw-cache : (&mut (Slice RewriteOutcome))]
  [env : TypeEnvView]
  [expr-id : i64]) : RewriteOutcome
  (let
    [slot : i64 (bit-and expr-id 63)]
    [cached : RewriteOutcome (array-ref rw-cache slot)]
    (when
      (and (= cached.orig-expr-id expr-id) (!= cached.is-pure 0))
      (set! cached.cse-hits (+ cached.cse-hits 1))
      (return cached))
    (let
      [e-ptrs-ro : (Ptr i64)
        (unsafe
          (ptr-cast expr-seg-ptrs : (Ptr i64)))]
      [cur-id : i64 expr-id]
      [cur-expr : AstExpr (ast-expr-pool-get e-ptrs-ro cur-id)]
      [spans : i64 0]
      (while (< spans 16)
        (match (& cur-expr)
          [(Spanned inner _ _ _ _ _)
            (set! cur-id inner)
            (set! cur-expr (ast-expr-pool-get e-ptrs-ro cur-id))
            (set! spans (+ spans 1))]
          [_ (break)]))
      (when
        (>= spans 16)
        (io.panic "ast_pool_typecheck: cyclic span during rewrite"))
      (let
        [res : RewriteOutcome
          (ast-rw-expr-node
            pool
            expr-seg-bases
            expr-seg-ptrs
            expr-nodes
            type-seg-ptrs
            bindings
            rw-cache
            env
            cur-id
            expr-id
            spans
            (& cur-expr))]
        (when (!= res.is-pure 0) (set! (array-ref rw-cache slot) res))
        res))))

;; Deterministic PRNG helper on PoolState
(define (ast-pool-rand! [pool : (&mut PoolState)]) : u64
  (let
    [r : u64 (ast-next-rng pool.rng)]
    (set! pool.rng r)
    r))

(define (ast-maybe-wrap-span!
  [pool : (&mut PoolState)]
  [expr-seg-bases : (MutPtr i64)]
  [expr-seg-ptrs : (MutPtr i64)]
  [expr-nodes : (MutPtr AstExpr)]
  [id : i64]
  [aux-ty : i64]) : i64
  (let
    [r : u64 (ast-pool-rand! pool)]
    [roll : u64 (bit-and (shr r 16) 15)]
    (cond
      [(< roll 4)
        (let
          [lo : i32 (cast (bit-and (shr r 24) 65535) : i32)]
          [s1 : i64
            (ast-expr-pool-push!
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              (Spanned id lo (+ lo 12) 1 0 aux-ty))]
          (if (= roll 0)
            (ast-expr-pool-push!
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              (Spanned s1 lo (+ lo 24) 1 1 aux-ty))
            s1))]
      [else id])))

;; Populate canonical AstType pool (40 types exercising all 25 AstType arms)
(define (ast-init-types!
  [pool : (&mut PoolState)]
  [type-seg-bases : (MutPtr i64)]
  [type-seg-ptrs : (MutPtr i64)]
  [type-nodes : (MutPtr AstType)]) : unit
  (let
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyI64 0 8))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyI32 0 4))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyI16 0 2))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyI8 0 1))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyU64 0 8))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyU32 0 4))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyU8 0 1))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyF64 0 8))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyF32 0 4))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyBool 0 1))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyChar 0 4))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyUnit 0 1))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyString 0 1))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyNever 0 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-i64 10 13 1 0 ty-id-i64))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-bool 20 24 1 0 ty-id-bool))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-u64 30 33 1 0 ty-id-u64))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-f64 40 43 1 0 ty-id-f64))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-unit 50 54 1 0 ty-id-unit))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyAlias 1 ty-id-spanned-i64 0 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyAlias 2 ty-id-spanned-bool 0 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyRef ty-id-i64 1 0 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyRef ty-id-i64 1 1 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyPtr ty-id-i64 0 1 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyBox ty-id-i64 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySlice ty-id-i64 0 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyArray ty-id-i64 16 8 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyTuple2 ty-id-i64 ty-id-bool 16 8))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyTuple2 ty-id-i64 ty-id-i64 16 8))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyFn2 ty-id-i64 ty-id-i64 ty-id-i64 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyFn2 ty-id-i64 ty-id-bool ty-id-i64 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyStruct 1 ty-id-i64 ty-id-u64 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyStruct 2 ty-id-i64 ty-id-bool 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TyEnum 1 ty-id-i64 2 0))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-struct-pair 60 70 1 0 ty-id-struct-pair))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-tuple-i64-i64 70 80 1 0 ty-id-tuple-i64-i64))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-array-i64 80 90 1 0 ty-id-array-i64))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-fn-ii-i 90 100 1 0 ty-id-fn-ii-i))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-ref-i64 100 110 1 0 ty-id-ref-i64))]
    [_ : i64
      (ast-type-pool-push!
        pool
        type-seg-bases
        type-seg-ptrs
        type-nodes
        (TySpanned ty-id-spanned-i64 110 120 1 1 ty-id-i64))]
    unit))

(define (ast-init-globals!
  [pool : (&mut PoolState)]
  [bindings : (&mut (Slice ResolvedBinding))]) : unit
  (let
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 10 ty-id-i64 -1 0 0 0 bind-kind-global 1 0 101))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 11 ty-id-i64 -1 7 0 1 bind-kind-const 0 0 102))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 12 ty-id-u64 -1 19 0 2 bind-kind-global 0 0 103))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 13 ty-id-bool -1 1 0 3 bind-kind-global 0 0 104))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 14 ty-id-f64 -1 0 0 4 bind-kind-global 0 0 105))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 15 ty-id-array-i64 -1 0 0 5 bind-kind-global 0 0 106))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 16 ty-id-slice-i64 -1 0 0 6 bind-kind-global 0 0 107))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding
          17
          ty-id-tuple-i64-i64
          -1
          0
          0
          7
          bind-kind-global
          0
          0
          108))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 18 ty-id-struct-pair -1 0 0 8 bind-kind-global 0 0 109))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 19 ty-id-fn-ii-i -1 0 0 9 bind-kind-fn 0 0 110))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 20 ty-id-fn-ib-i -1 0 0 10 bind-kind-fn 0 0 111))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 21 ty-id-i64 -1 0 0 11 bind-kind-const 0 0 112))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 22 ty-id-i64 -1 1 0 12 bind-kind-const 0 0 113))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 23 ty-id-enum-opt -1 0 0 13 bind-kind-global 0 0 114))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 24 ty-id-ref-i64 -1 0 0 14 bind-kind-global 0 0 115))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding 25 ty-id-box-i64 -1 0 0 15 bind-kind-global 0 0 116))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding
          26
          ty-id-struct-node
          -1
          0
          0
          16
          bind-kind-global
          0
          0
          117))]
    [_ : i64
      (ast-bind-push!
        pool
        bindings
        (ResolvedBinding
          27
          ty-id-tuple-i64-bool
          -1
          0
          0
          17
          bind-kind-global
          0
          0
          118))]
    unit))

;; Deterministic well-typed leaf generator for target-ty
(define (ast-gen-leaf!
  [pool : (&mut PoolState)]
  [expr-seg-bases : (MutPtr i64)]
  [expr-seg-ptrs : (MutPtr i64)]
  [expr-nodes : (MutPtr AstExpr)]
  [target-ty : i64]
  [loop-depth : i64]
  [p0-sym : i64]
  [p1-sym : i64]
  [p1-ty : i64]
  [local-sym : i64]) : i64
  (let
    [r : u64 (ast-pool-rand! pool)]
    [pick : i64 (cast (bit-and (shr r 8) 15) : i64)]
    [node : AstExpr
      (cond
        [(= target-ty ty-id-i64)
          (cond
            [(= pick 0) (LitInt 0 64 1)]
            [(= pick 1) (LitInt 1 64 1)]
            [(< pick 6)
              (LitInt (cast (- (bit-and (shr r 16) 63) 16) : i64) 64 1)]
            [(< pick 8) (ParamVar 0 0 p0-sym ty-id-i64)]
            [(and (< pick 10) (> local-sym 0))
              (LocalVar 0 2 local-sym ty-id-i64)]
            [(= pick 10) (GlobalVar 0 0 10 ty-id-i64)]
            [(= pick 11) (GlobalVar 1 1 11 ty-id-i64)]
            [(= pick 12)
              (ConstRef 1 0 (cast (bit-and (shr r 24) 31) : i64) ty-id-i64)]
            [(= pick 13)
              (SizeOfType
                (cast (% (shr r 20) 40) : i64)
                (cast (bit-and r 1) : i32)
                0)]
            [(= pick 14) (Wildcard ty-id-i64 0)]
            [else (GlobalVar 11 1 21 ty-id-i64)])]
        [(= target-ty ty-id-bool)
          (cond
            [(< pick 4) (LitBool 1 0)]
            [(< pick 8) (LitBool 0 0)]
            [(and (< pick 11) (= p1-ty ty-id-bool))
              (ParamVar 1 0 p1-sym ty-id-bool)]
            [(< pick 14) (GlobalVar 3 0 13 ty-id-bool)]
            [else (Wildcard ty-id-bool 0)])]
        [(= target-ty ty-id-u64)
          (cond
            [(< pick 8) (LitUint (bit-and (shr r 16) 255) 64 0)]
            [(< pick 13) (GlobalVar 2 0 12 ty-id-u64)]
            [else (Wildcard ty-id-u64 0)])]
        [(= target-ty ty-id-f64)
          (cond
            [(< pick 10) (LitFloat (cast (bit-and (shr r 16) 4095) : i64) 1 0)]
            [else (GlobalVar 4 0 14 ty-id-f64)])]
        [(= target-ty ty-id-char)
          (LitChar (cast (+ 65 (bit-and (shr r 16) 31)) : u32) 0)]
        [(= target-ty ty-id-string)
          (LitString (cast (bit-and (shr r 16) 1023) : i64) 12 0)]
        [(= target-ty ty-id-unit)
          (cond
            [(and (> loop-depth 0) (= pick 0))
              (BreakExpr (cast loop-depth : i32) 0)]
            [(and (> loop-depth 0) (= pick 1))
              (ContinueExpr (cast loop-depth : i32) 0)]
            [else (LitUnit (cast (bit-and pick 7) : i32) 0)])]
        [(= target-ty ty-id-ptr-i64) (LitNull ty-id-ptr-i64 0)]
        [(= target-ty ty-id-enum-opt)
          (if (< pick 10)
            (EnumUnitLit 1 (cast (bit-and pick 1) : i32) ty-id-enum-opt)
            (GlobalVar 13 0 23 ty-id-enum-opt))]
        [(= target-ty ty-id-array-i64) (GlobalVar 5 0 15 ty-id-array-i64)]
        [(= target-ty ty-id-slice-i64) (GlobalVar 6 0 16 ty-id-slice-i64)]
        [(= target-ty ty-id-tuple-i64-i64)
          (GlobalVar 7 0 17 ty-id-tuple-i64-i64)]
        [(= target-ty ty-id-struct-pair) (GlobalVar 8 0 18 ty-id-struct-pair)]
        [(= target-ty ty-id-fn-ii-i) (GlobalVar 9 0 19 ty-id-fn-ii-i)]
        [(= target-ty ty-id-ref-i64) (GlobalVar 14 0 24 ty-id-ref-i64)]
        [(= target-ty ty-id-box-i64) (GlobalVar 15 0 25 ty-id-box-i64)]
        [else (LitInt 1 64 1)])]
    [id : i64
      (ast-expr-pool-push! pool expr-seg-bases expr-seg-ptrs expr-nodes node)]
    (ast-maybe-wrap-span!
      pool
      expr-seg-bases
      expr-seg-ptrs
      expr-nodes
      id
      target-ty)))

;; Deterministic well-typed recursive AST expression generator exercising all 48 arms
(define (ast-gen-expr!
  [pool : (&mut PoolState)]
  [expr-seg-bases : (MutPtr i64)]
  [expr-seg-ptrs : (MutPtr i64)]
  [expr-nodes : (MutPtr AstExpr)]
  [target-ty : i64]
  [depth : i64]
  [loop-depth : i64]
  [fn-ret-ty : i64]
  [p0-sym : i64]
  [p1-sym : i64]
  [p1-ty : i64]
  [local-sym : i64]) : i64
  (let
    [r : u64 (ast-pool-rand! pool)]
    [leaf-roll : u64 (bit-and (shr r 4) 15)]
    (when
      (or (<= depth 0) (< leaf-roll 4))
      (return
        (ast-gen-leaf!
          pool
          expr-seg-bases
          expr-seg-ptrs
          expr-nodes
          target-ty
          loop-depth
          p0-sym
          p1-sym
          p1-ty
          local-sym)))
    (let
      [d1 : i64 (- depth 1)]
      [pick : i64 (cast (bit-and (shr r 12) 31) : i64)]
      [id : i64
        (cond
          [(= target-ty ty-id-i64)
            (cond
              [(< pick 3)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (if (= (bit-and r 7) 0)
                      lhs
                      (ast-gen-expr!
                        pool
                        expr-seg-bases
                        expr-seg-ptrs
                        expr-nodes
                        ty-id-i64
                        d1
                        loop-depth
                        fn-ret-ty
                        p0-sym
                        p1-sym
                        p1-ty
                        local-sym))]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Add lhs rhs 0 0)))]
              [(< pick 5)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (if (= (bit-and r 7) 0)
                      lhs
                      (ast-gen-expr!
                        pool
                        expr-seg-bases
                        expr-seg-ptrs
                        expr-nodes
                        ty-id-i64
                        d1
                        loop-depth
                        fn-ret-ty
                        p0-sym
                        p1-sym
                        p1-ty
                        local-sym))]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Sub lhs rhs 0 0)))]
              [(< pick 7)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Mul lhs rhs 0 0)))]
              [(= pick 7)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (DivMod lhs rhs (cast (bit-and r 1) : i32) 0)))]
              [(< pick 10)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (BitOp lhs rhs (cast (% (shr r 20) 5) : i32) 0)))]
              [(= pick 10)
                (let
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Neg op ty-id-i64)))]
              [(= pick 11)
                (let
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (BitNot op ty-id-i64)))]
              [(= pick 12)
                (let
                  [src-ty : i64
                    (if (= (bit-and r 1) 0)
                      ty-id-i64
                      ty-id-u64)]
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      src-ty
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (CastExpr op ty-id-alias-i64 1 0)))]
              [(= pick 13)
                (let
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (TypeAnn op ty-id-double-span-i64)))]
              [(< pick 16)
                (let
                  [ce : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [te : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [ee : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (IfExpr ce te ee ty-id-spanned-i64)))]
              [(< pick 19)
                (let
                  [nsym : i64 (+ 200 (cast (bit-and (shr r 20) 63) : i64))]
                  [init : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [body : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      nsym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LetBind nsym init body ty-id-alias-i64)))]
              [(< pick 21)
                (let
                  [fst : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-unit
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [snd : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Seq2 fst snd (cast depth : i32) 0)))]
              [(= pick 21)
                (let
                  [a0 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [a1 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (CallDirect 19 a0 a1 ty-id-spanned-i64)))]
              [(= pick 22)
                (let
                  [fe : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-fn-ii-i
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [a0 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [a1 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (CallIndirect fe a0 a1 ty-id-spanned-fn)))]
              [(= pick 23)
                (let
                  [f0 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [f1 : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-u64
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [st : i64
                    (ast-expr-pool-push!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      (StructInit 1 f0 f1 ty-id-spanned-struct))]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (FieldGet st 0 17 ty-id-i64)))]
              [(= pick 24)
                (let
                  [tb : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-tuple-i64-i64
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (TupleGet tb (cast (bit-and r 1) : i32) 2)))]
              [(= pick 25)
                (let
                  [arr-ty : i64
                    (if (= (bit-and r 1) 0)
                      ty-id-array-i64
                      ty-id-slice-i64)]
                  [arr : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      arr-ty
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [idx : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (IndexGet arr idx 1 0)))]
              [(= pick 26)
                (let
                  [inner : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [ptr-kind : u64 (bit-and (shr r 20) 3)]
                  [ref-id : i64
                    (cond
                      [(= ptr-kind 0)
                        (ast-expr-pool-push!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          (BorrowShared inner 1))]
                      [(= ptr-kind 1)
                        (ast-expr-pool-push!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          (BorrowMut inner 1))]
                      [(= ptr-kind 2)
                        (ast-expr-pool-push!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          (BoxAlloc inner 0 0))]
                      [else
                        (ast-gen-leaf!
                          pool
                          expr-seg-bases
                          expr-seg-ptrs
                          expr-nodes
                          ty-id-ptr-i64
                          loop-depth
                          p0-sym
                          p1-sym
                          p1-ty
                          local-sym)])]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (DerefExpr ref-id 1 0)))]
              [(< pick 29)
                (let
                  [scr : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-enum-opt
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [a0 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [a1 : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Match2 scr a0 a1 (cast (bit-and r 15) : i64))))]
              [(= pick 29)
                (let
                  [val : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      fn-ret-ty
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (ReturnExpr val fn-ret-ty)))]
              [else
                (let
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [n1 : i64
                    (ast-expr-pool-push!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      (Neg op ty-id-i64))]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Neg n1 ty-id-i64)))])]
          [(= target-ty ty-id-bool)
            (cond
              [(< pick 10)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (CmpOp lhs rhs (cast (% (shr r 20) 6) : i32) 0)))]
              [(< pick 16)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LogAnd lhs rhs)))]
              [(< pick 22)
                (let
                  [lhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LogOr lhs rhs)))]
              [(< pick 27)
                (let
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (LogNot op)))]
              [else
                (let
                  [op : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (TypeAnn op ty-id-alias-bool)))])]
          [(= target-ty ty-id-unit)
            (cond
              [(< pick 10)
                (let
                  [ce : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [be : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-unit
                      d1
                      (+ loop-depth 1)
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (WhileLoop ce be (cast (+ loop-depth 1) : i32) 0)))]
              [(< pick 20)
                (let
                  [lhs : i64
                    (ast-expr-pool-push!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      (GlobalVar 0 0 10 ty-id-i64))]
                  [rhs : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-i64
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (AssignExpr lhs rhs 0 0)))]
              [(< pick 26)
                (let
                  [ce : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-bool
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [te : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-unit
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [ee : i64
                    (ast-gen-expr!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-unit
                      d1
                      loop-depth
                      fn-ret-ty
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (IfExpr ce te ee ty-id-spanned-unit)))]
              [else
                (let
                  [fst : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-char
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  [snd : i64
                    (ast-gen-leaf!
                      pool
                      expr-seg-bases
                      expr-seg-ptrs
                      expr-nodes
                      ty-id-unit
                      loop-depth
                      p0-sym
                      p1-sym
                      p1-ty
                      local-sym)]
                  (ast-expr-pool-push!
                    pool
                    expr-seg-bases
                    expr-seg-ptrs
                    expr-nodes
                    (Seq2 fst snd 0 0)))])]
          [else
            (ast-gen-leaf!
              pool
              expr-seg-bases
              expr-seg-ptrs
              expr-nodes
              target-ty
              loop-depth
              p0-sym
              p1-sym
              p1-ty
              local-sym)])]
      (ast-maybe-wrap-span!
        pool
        expr-seg-bases
        expr-seg-ptrs
        expr-nodes
        id
        target-ty))))

(define (ast-run-round
  [pool : (&mut PoolState)]
  [expr-seg-bases : (MutPtr i64)]
  [expr-seg-ptrs : (MutPtr i64)]
  [expr-nodes : (MutPtr AstExpr)]
  [type-seg-bases : (MutPtr i64)]
  [type-seg-ptrs : (MutPtr i64)]
  [type-nodes : (MutPtr AstType)]
  [bindings : (&mut bs (Slice ResolvedBinding))]
  [rw-cache : (&mut (Slice RewriteOutcome))]
  [num-funcs : i64]
  [max-depth : i64]
  [round-idx : i64]) : u64
  (set! pool.expr-count 0)
  (set! pool.expr-seg-count 0)
  (set! pool.type-count 0)
  (set! pool.type-seg-count 0)
  (set! pool.binding-count 0)
  (set! pool.fn-count num-funcs)
  (set! pool.round round-idx)
  (set!
    pool.rng
    (bit-xor
      0x243f6a8885a308d3
      (* (cast (+ round-idx 1) : u64) 0x9e3779b97f4a7c15)))
  (let
    [ci : i64 0]
    (while (< ci 64)
      (set! (array-ref rw-cache ci).orig-expr-id -1)
      (set! ci (+ ci 1))))
  (ast-init-types! pool type-seg-bases type-seg-ptrs type-nodes)
  (ast-init-globals! pool bindings)
  (let
    [f : i64 0]
    (while (< f num-funcs)
      (let
        [ret-ty : i64
          (cond
            [(= (% f 7) 0) ty-id-bool]
            [(= (% f 11) 0) ty-id-unit]
            [else ty-id-i64])]
        [p0-ty : i64 ty-id-i64]
        [p1-ty : i64
          (if (= (bit-and f 1) 0)
            ty-id-i64
            ty-id-bool)]
        [root : i64
          (ast-gen-expr!
            pool
            expr-seg-bases
            expr-seg-ptrs
            expr-nodes
            ret-ty
            max-depth
            0
            ret-ty
            100
            101
            p1-ty
            -1)]
        (set! (array-ref pool.fn-roots f) root)
        (set! (array-ref pool.fn-ret-types f) ret-ty)
        (set! (array-ref pool.fn-p0-types f) p0-ty)
        (set! (array-ref pool.fn-p1-types f) p1-ty))
      (set! f (+ f 1))))
  ;; Pass 1: Type resolution, unspan & layout verification over AstType pool
  (let
    [e-bases-ro : (Ptr i64)
      (unsafe
        (ptr-cast expr-seg-bases : (Ptr i64)))]
    [e-ptrs-ro : (Ptr i64)
      (unsafe
        (ptr-cast expr-seg-ptrs : (Ptr i64)))]
    [t-bases-ro : (Ptr i64)
      (unsafe
        (ptr-cast type-seg-bases : (Ptr i64)))]
    [t-ptrs-ro : (Ptr i64)
      (unsafe
        (ptr-cast type-seg-ptrs : (Ptr i64)))]
    [t : i64 0]
    [acc : u64 pool.checksum]
    (while (< t pool.type-count)
      (let
        [resolved : i64 (ast-type-resolve-id t-ptrs-ro t)]
        [lay : i64 (ast-type-layout-id t-ptrs-ro t)]
        [sz : i64 (ast-layout-size lay)]
        [al : i64 (ast-layout-align lay)]
        (when
          (or (< sz 0) (< al 1) (> al 8))
          (io.panic "ast_pool_typecheck: invalid type layout"))
        (when
          (!= (bit-and al (- al 1)) 0)
          (io.panic "ast_pool_typecheck: non-power-of-two type align"))
        (set! acc (ast-pool-mix-key t-bases-ro t (+ (* resolved 31) lay) acc)))
      (set! t (+ t 1)))
    ;; Pass 2 & Pass 3: Typecheck, effect scan, algebraic rewrite, and subject reduction
    (let
      [f : i64 0]
      [base-binds : i64 pool.binding-count]
      (while (< f num-funcs)
        (let
          [root : i64 (array-ref pool.fn-roots f)]
          [ret-ty : i64 (array-ref pool.fn-ret-types f)]
          [p0-ty : i64 (array-ref pool.fn-p0-types f)]
          [p1-ty : i64 (array-ref pool.fn-p1-types f)]
          [env : TypeEnvView
            (ast-env-make-fn ret-ty 100 p0-ty 101 p1-ty base-binds f)]
          [b-ro : (& bs (Slice ResolvedBinding))
            (slice-view bindings 0 (length bindings))]
          [inferred : i64 (ast-tc-infer-id e-ptrs-ro t-ptrs-ro b-ro env root)]
          [eff : i64 (ast-expr-effect-id e-ptrs-ro root)]
          (unless
            (ast-type-compatible? t-ptrs-ro inferred ret-ty)
            (io.panic "ast_pool_typecheck: Pass 2 root type mismatch"))
          (set! pool.total-typechecks (+ pool.total-typechecks 1))
          (let
            [out : RewriteOutcome
              (ast-rw-expr-id
                pool
                expr-seg-bases
                expr-seg-ptrs
                expr-nodes
                t-ptrs-ro
                bindings
                rw-cache
                env
                root)]
            (when
              (or (< out.new-expr-id 0) (>= out.new-expr-id pool.expr-count))
              (io.panic "ast_pool_typecheck: rewritten expr id out of bounds"))
            (when
              (<= out.nodes-visited 0)
              (io.panic "ast_pool_typecheck: zero nodes visited"))
            (let
              [b-post : (& bs (Slice ResolvedBinding))
                (slice-view bindings 0 (length bindings))]
              [post-ty : i64
                (ast-tc-infer-id e-ptrs-ro t-ptrs-ro b-post env out.new-expr-id)]
              [post-eff : i64 (ast-expr-effect-id e-ptrs-ro out.new-expr-id)]
              (unless
                (ast-type-compatible? t-ptrs-ro post-ty inferred)
                (io.panic "ast_pool_typecheck: subject reduction violated"))
              (set! pool.total-rewrites (+ pool.total-rewrites 1))
              (set! pool.total-folds (+ pool.total-folds out.folds-applied))
              (set!
                pool.total-spans-stripped
                (+ pool.total-spans-stripped out.spans-stripped))
              (set!
                pool.total-branch-prunes
                (+ pool.total-branch-prunes out.branch-prunes))
              (set!
                pool.total-identity-elims
                (+ pool.total-identity-elims out.identity-elims))
              (set!
                acc
                (ast-rw-fold-checksum
                  acc
                  out
                  e-bases-ro
                  inferred
                  post-ty
                  eff
                  post-eff)))))
        (set! f (+ f 1))))
    (set! acc (ast-mix acc (cast pool.expr-count : u64)))
    (set! acc (ast-mix acc (cast pool.total-folds : u64)))
    (set! acc (ast-mix acc (cast pool.total-spans-stripped : u64)))
    (set! acc (ast-mix acc (cast pool.total-branch-prunes : u64)))
    (set! acc (ast-mix acc (cast pool.total-identity-elims : u64)))
    (set! pool.checksum acc)
    acc))

(define (ast-make-empty-pool) : PoolState
  (PoolState
    0
    pool-expr-cap
    0
    0
    pool-type-cap
    0
    0
    pool-bind-cap
    0
    0
    ast-hash-basis
    0
    0
    0
    0
    0
    0
    0
    (make-array i64 256)
    (make-array i64 256)
    (make-array i64 256)
    (make-array i64 256)))

(define (ast-alloc-i64s [n : i64]) : i64vec.Vec
  (let
    [v : i64vec.Vec (i64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (ast-alloc-exprs [n : i64]) : exprvec.Vec
  (let
    [v : exprvec.Vec (exprvec.with-capacity n)]
    [i : i64 0]
    [empty : AstExpr (LitUnit 0 0)]
    (while (< i n)
      (exprvec.push! v empty)
      (set! i (+ i 1)))
    v))

(define (ast-alloc-types [n : i64]) : typevec.Vec
  (let
    [v : typevec.Vec (typevec.with-capacity n)]
    [i : i64 0]
    [empty : AstType (TyUnit 0 1)]
    (while (< i n)
      (typevec.push! v empty)
      (set! i (+ i 1)))
    v))

(define (ast-alloc-binds [n : i64]) : bindvec.Vec
  (let
    [v : bindvec.Vec (bindvec.with-capacity n)]
    [i : i64 0]
    [empty : ResolvedBinding (ast-make-empty-binding)]
    (while (< i n)
      (bindvec.push! v empty)
      (set! i (+ i 1)))
    v))

(define (ast-alloc-rwcache [n : i64]) : rwvec.Vec
  (let
    [v : rwvec.Vec (rwvec.with-capacity n)]
    [i : i64 0]
    [empty : RewriteOutcome
      (ast-rw-make-leaf
        -1
        -1
        ty-id-unit
        0
        0
        0
        0
        0
        0
        0
        0
        (ast-make-empty-binding)
        0)]
    (while (< i n)
      (rwvec.push! v empty)
      (set! i (+ i 1)))
    v))

(define (ast-bench [num-funcs : i64] [max-depth : i64] [rounds : i64]) : u64
  (ast-verify-layouts)
  (when
    (or
      (< num-funcs 1)
      (> num-funcs pool-max-funcs)
      (< max-depth 2)
      (> max-depth 8)
      (< rounds 1))
    (io.panic "ast_pool_typecheck: invalid arguments"))
  (let
    [pool-box : poolvec.Vec (poolvec.with-capacity 1)]
    [expr-seg-bases : i64vec.Vec (ast-alloc-i64s pool-max-expr-segs)]
    [expr-seg-ptrs : i64vec.Vec (ast-alloc-i64s pool-max-expr-segs)]
    [expr-nodes : exprvec.Vec (ast-alloc-exprs pool-expr-cap)]
    [type-seg-bases : i64vec.Vec (ast-alloc-i64s pool-max-type-segs)]
    [type-seg-ptrs : i64vec.Vec (ast-alloc-i64s pool-max-type-segs)]
    [type-nodes : typevec.Vec (ast-alloc-types pool-type-cap)]
    [bindings : bindvec.Vec (ast-alloc-binds pool-bind-cap)]
    [rw-cache : rwvec.Vec (ast-alloc-rwcache 64)]
    [r : i64 0]
    (poolvec.push! pool-box (ast-make-empty-pool))
    (let
      [pv : (&mut pool-box (Slice PoolState))
        (poolvec.view-mut (&mut pool-box))]
      [eb-ptr : (MutPtr i64)
        (unsafe
          (ptr-cast (__tl_array-data expr-seg-bases.slots) : (MutPtr i64)))]
      [ep-ptr : (MutPtr i64)
        (unsafe
          (ptr-cast (__tl_array-data expr-seg-ptrs.slots) : (MutPtr i64)))]
      [en-ptr : (MutPtr AstExpr)
        (unsafe
          (ptr-cast (__tl_array-data expr-nodes.slots) : (MutPtr AstExpr)))]
      [tb-ptr : (MutPtr i64)
        (unsafe
          (ptr-cast (__tl_array-data type-seg-bases.slots) : (MutPtr i64)))]
      [tp-ptr : (MutPtr i64)
        (unsafe
          (ptr-cast (__tl_array-data type-seg-ptrs.slots) : (MutPtr i64)))]
      [tn-ptr : (MutPtr AstType)
        (unsafe
          (ptr-cast (__tl_array-data type-nodes.slots) : (MutPtr AstType)))]
      [bv : (&mut bindings (Slice ResolvedBinding))
        (bindvec.view-mut (&mut bindings))]
      [cv : (&mut rw-cache (Slice RewriteOutcome))
        (rwvec.view-mut (&mut rw-cache))]
      (while (< r rounds)
        (let
          [_ : u64
            (ast-run-round
              (&mut (array-ref pv 0))
              eb-ptr
              ep-ptr
              en-ptr
              tb-ptr
              tp-ptr
              tn-ptr
              bv
              cv
              num-funcs
              max-depth
              r)]
          unit)
        (set! r (+ r 1)))
      (when
        (or
          (<= (array-ref pv 0).total-folds 0)
          (<= (array-ref pv 0).total-spans-stripped 0)
          (<= (array-ref pv 0).total-branch-prunes 0)
          (<= (array-ref pv 0).total-identity-elims 0))
        (io.panic "ast_pool_typecheck: expected rewrites did not fire"))
      (array-ref pv 0).checksum)))

(define (main) : i64
  (let
    [num-funcs : i64 (string.>int (io.arg 1))]
    [max-depth : i64 (string.>int (io.arg 2))]
    [rounds : i64 (string.>int (io.arg 3))]
    (io.println "{}" (ast-bench num-funcs max-depth rounds))
    0))