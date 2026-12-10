;; compiler_x64_mir_leaf.tl - Direct IR -> MirFunction -> binary lowering for
;; eligible leaf, frame-free, caller-saved-GP-only scalar functions.
;;
;; Routes qualifying functions directly into `MirObjectUnit` (`mo`),
;; bypassing both `compiler_backend_peephole.tl` and `compiler_linux_asm_reader.tl`,
;; and returns the exact physical GP clobber bitmask for IPRA.
(import compiler_abi as abi)
(import compiler_ast_types as ast)
(import compiler_backend_calls as bc)
(import compiler_backend_operands as bo)
(import compiler_backend_program_facts as bf)
(import compiler_backend_scalar as bsc)
(import compiler_backend_state as bs)
(import compiler_builtin_ids as cbi)
(import compiler_ir_types as ir)
(import compiler_regalloc as regalloc)
(import compiler_x64_mir_object as mo)
(import stdlib.arena)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as lmap)
(import stdlib.iterator as it)
(import stdlib.option)
(import (option.option i64) as opt64)
(import stdlib.string as str)

;; Caller-saved GP bitmask (Linux SysV & Win64 Internal):
;; rax(0), rcx(1), rdx(2), rsi(6), rdi(7), r8(8), r9(9), r10(10), r11(11).
(define caller-gp-mask : i64
  0x0fc7)

;; Packed scalar type bitfield (`0` = invalid):
;; bits 0..3 = width (0|1|2|4|8), bit 4 = signed (16), bit 5 = unsigned-rel (32),
;; bit 6 = bool (64), bit 7 = unit (128).
;; Ptr=8, I8=17, I16=18, I32=20, I64=24, U8/Char=33, U16=34, U32=36, U64=40,
;; Bool=65, Unit=128.
(defstruct ScanInfo
  (ok bool)
  (var-refs (__tl_dyn-array bool))
  (use-counts (__tl_dyn-array i64))
  (var-tys (__tl_dyn-array i64))
  (lbl-to-blk lmap.Map)
  (b0-hit? bool)
  (var-shift? bool))

(defstruct LeafCtx
  (bases i64)
  (regs (__tl_dyn-array i64))
  (remats (__tl_dyn-array ir.CompilerIrValue))
  (tys (__tl_dyn-array i64))
  (uses (__tl_dyn-array i64))
  (sb (__tl_dyn-array i64))
  (lbls lmap.Map)
  (ret-ty i64)
  (used i64)
  (s1 i64)
  (s2 i64)
  (boff i64))

(defstruct MirAddr
  (ok bool)
  (base i64)
  (idx i64)
  (scale i64)
  (disp i64))

(define (ty-w [t : i64]) : i64
  (bit-and t 15))

(define (ty-s [t : i64]) : i64
  (bit-and (shr t 4) 1))

(define (ty-u? [t : i64]) : bool
  (!= (bit-and t 32) 0))

(define (ty-b? [t : i64]) : bool
  (!= (bit-and t 64) 0))

(define (pick [c : bool] [a : i64] [b : i64]) : i64
  (if c
    a
    b))

(define (mov!
  [b : (&mut mo.MirFnBuilder)]
  [op : i64]
  [w : i64]
  [d : i64]
  [s : i64]
  [fl : i64]
  [imm : i64]) : unit
  (mo.mir-fn-builder-push-instr! b op w 0 d s 0 0 fl imm))

(define (rr! [b : (&mut mo.MirFnBuilder)] [d : i64] [s : i64]) : unit
  (mov! b mo.mir-op-mov-rr 8 d s 0 0))

(define (alu!
  [b : (&mut mo.MirFnBuilder)]
  [op : i64]
  [w : i64]
  [cc : i64]
  [d : i64]
  [s : i64]
  [imm : i64]) : unit
  (mo.mir-fn-builder-push-instr! b op w cc d s 0 0 0 imm))

(define (cmp!
  [b : (&mut mo.MirFnBuilder)]
  [op : i64]
  [w : i64]
  [s1 : i64]
  [s2 : i64]
  [imm : i64]) : unit
  (mo.mir-fn-builder-push-instr! b op w 0 0 s1 s2 0 0 imm))

(define (br! [b : (&mut mo.MirFnBuilder)] [op : i64] [cc : i64] [tgt : i64]) : unit
  (mo.mir-fn-builder-push-instr! b op 0 cc 0 0 0 0 0 tgt))

(define (mem!
  [b : (&mut mo.MirFnBuilder)]
  [op : i64]
  [w : i64]
  [d : i64]
  [s1 : i64]
  [s2 : i64]
  [sc : i64]
  [fl : i64]
  [imm : i64]) : unit
  (mo.mir-fn-builder-push-instr! b op w 0 d s1 s2 sc fl imm))

(define (ty-of [bases : i64] [ty : (& ast.AstType)] [allow-unit : bool]) : i64
  (match ty
    [(or (Region _ inner) (Invalidate _ inner))
      (let
        [u : ast.AstType (ast.ast-type-segment-bases-get bases inner)]
        (ty-of bases (& u) allow-unit))]
    [(I64) 24]
    [(U64) 40]
    [(I32) 20]
    [(U32) 36]
    [(I16) 18]
    [(U16) 34]
    [(I8) 17]
    [(U8) 33]
    [(Bool) 65]
    [(Char) 33]
    [(or (Ptr _) (MutPtr _)) 8]
    [(or (Ref _ inner) (MutRef _ inner))
      (pick (ast.ast-type-segment-bases-fat-referent? bases inner) 0 8)]
    [(Unit) (pick allow-unit 128 0)]
    [_ 0]))

(define (cty [ctx : (& LeafCtx)] [ty : (& ast.AstType)]) : i64
  (ty-of ctx.bases ty false))

(define (crypto-sym? [sym : (& str)] [raw : (& str)]) : bool
  (or
    (str.is-string-prefix-at sym "_tl_stdlib_crypto_" 0)
    (str.is-string-prefix-at sym "_tl_crypto_" 0)
    (str.is-string-prefix-at raw "stdlib.crypto." 0)
    (str.is-string-prefix-at raw "stdlib_crypto_" 0)
    (str.is-string-prefix-at raw "crypto." 0)
    (str.is-string-prefix-at raw "crypto_" 0)
    (str.is-string-prefix-at raw "_tl_stdlib_crypto_" 0)
    (str.is-string-prefix-at raw "_tl_crypto_" 0)))

(define (tok? [bases : i64] [ty : (& ast.AstType)]) : bool
  (!= (ty-of bases ty false) 0))

(define (var-ok? [id : i64] [vars : i64]) : bool
  (and (>= id 0) (< id vars)))

(define (val-ok? [v : (& ir.CompilerIrValue)] [vars : i64]) : bool
  (match v
    [(Var id) (var-ok? id vars)]
    [(or (I64 _) (Bool _) (Char _) (Unit) (GlobalAddr _) (Global _)) true]
    [_ false]))

(define (ptr-ok? [v : (& ir.CompilerIrValue)] [vars : i64]) : bool
  (match v
    [(Var id) (var-ok? id vars)]
    [(or (GlobalAddr _) (Global _)) true]
    [_ false]))

(define (imm32? [n : i64]) : bool
  (and (>= n (- 0 2147483648)) (<= n 2147483647)))

(define (norm-imm [n : i64] [t : i64]) : i64
  (let
    [w : i64 (ty-w t)]
    (cond
      [(ty-b? t) (pick (= n 0) 0 1)]
      [(= (ty-s t) 0) (mask-w n w)]
      [(= w 4) (cast (cast n : i32) : i64)]
      [(= w 2) (cast (cast n : i16) : i64)]
      [(= w 1) (cast (cast n : i8) : i64)]
      [else n])))

(define (mask-w [n : i64] [w : i64]) : i64
  (cond
    [(= w 1) (bit-and n 0xff)]
    [(= w 2) (bit-and n 0xffff)]
    [(= w 4) (bit-and n 0xffffffff)]
    [else n]))

(define (const-val [v : (& ir.CompilerIrValue)]) : opt64.Option
  (match v
    [(I64 n) (Some n)]
    [(Bool b) (Some (pick b 1 0))]
    [(Char c) (Some (bs.compiler-backend-char-code c))]
    [(Unit) (Some 0)]
    [_ (None)]))

(define (scale-shift [sc : i64]) : i64
  (cond [(= sc 1) 0] [(= sc 2) 1] [(= sc 4) 2] [(= sc 8) 3] [else -1]))

(define (first-free [mask : i64]) : i64
  (for [r (it.range 0 16)]
    (when (!= (bit-and mask (shl 1 r)) 0) (return r)))
  -1)

(define (cmp-cc [op : (& ir.CompilerIrBinOp)] [uns : bool]) : i64
  (match op
    [(or (Eq) (BitTestEq)) 4]
    [(or (Ne) (BitTestNe)) 5]
    [(Lt) (pick uns 2 12)]
    [(Le) (pick uns 6 14)]
    [(Gt) (pick uns 7 15)]
    [(Ge) (pick uns 3 13)]
    [_ -1]))

(define (swap-cc [cc : i64]) : i64
  (cond [(or (= cc 4) (= cc 5)) cc] [(< cc 8) (- 9 cc)] [else (- 27 cc)]))

(define (alu-kind [op : (& ir.CompilerIrBinOp)]) : i64
  (match op
    [(Add) mo.mir-alu-add]
    [(Sub) mo.mir-alu-sub]
    [(or (And) (BitAnd)) mo.mir-alu-and]
    [(or (Or) (BitOr)) mo.mir-alu-or]
    [(BitXor) mo.mir-alu-xor]
    [(Mul) 5]
    [_ -1]))

(define (var-w [ctx : (& LeafCtx)] [id : i64]) : i64
  (let
    [t : i64 (array-ref ctx.tys id)]
    (pick (!= t 0) (ty-w t) 1)))

(define (instr-ok?
  [bases : i64]
  [vars : i64]
  [ret-unit : bool]
  [last? : bool]
  [ins : (& ir.CompilerIrInstr)]) : bool
  (let
    [is-t : bool
      (match ins
        [(or (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _) (Return _)) true]
        [_ false])]
    (when (!= last? is-t) (return false))
    (match ins
      [(Mov d s ty) (and (var-ok? d vars) (val-ok? s vars) (tok? bases ty))]
      [(BinOp d op l r ty)
        (let
          [t : i64 (ty-of bases ty false)]
          (and
            (var-ok? d vars)
            (val-ok? l vars)
            (val-ok? r vars)
            (!= t 0)
            (match op
              [(or (Div) (Mod) (SafeDiv) (SafeMod) (ShlOther) (ShrOther)) false]
              [(Rotr)
                (match r
                  [(I64 c)
                    (and
                      (or (= (ty-w t) 4) (= (ty-w t) 8))
                      (= (ty-s t) 0)
                      (> c 0)
                      (< c (* (ty-w t) 8)))]
                  [_ false])]
              [_ true])))]
      [(UnOp d op s ty)
        (and
          (var-ok? d vars)
          (val-ok? s vars)
          (tok? bases ty)
          (match op
            [(or (Neg) (Not) (BitNot)) true]
            [_ false]))]
      [(Select sp)
        (and
          (= sp.lanes 0)
          (var-ok? sp.dst vars)
          (val-ok? (& sp.mask) vars)
          (val-ok? (& sp.on-true) vars)
          (val-ok? (& sp.on-false) vars)
          (tok? bases (& sp.ty)))]
      [(Load d p ty) (and (var-ok? d vars) (ptr-ok? p vars) (tok? bases ty))]
      [(or (StorePtr p v ty) (StoreOwned p v ty))
        (and (ptr-ok? p vars) (val-ok? v vars) (tok? bases ty))]
      [(Gep d base off ety)
        (let
          [et : i64 (ty-of bases ety false)]
          (and
            (var-ok? d vars)
            (!= et 0)
            (>= (scale-shift (ty-w et)) 0)
            (ptr-ok? base vars)
            (match off
              [(Var oid) (var-ok? oid vars)]
              [(I64 n) (and (>= n (- 0 268435456)) (<= n 268435455))]
              [_ false])))]
      [(Cast d s fty tty)
        (and
          (var-ok? d vars)
          (tok? bases fty)
          (tok? bases tty)
          (val-ok? s vars))]
      [(Bitcast d s fty tty)
        (let
          [ft : i64 (ty-of bases fty false)]
          [tt : i64 (ty-of bases tty false)]
          [fw : i64 (ty-w ft)]
          (and
            (var-ok? d vars)
            (or (= fw 4) (= fw 8))
            (= fw (ty-w tt))
            (!= (bit-and ft 48) 0)
            (!= (bit-and tt 48) 0)
            (val-ok? s vars)))]
      [(Jump _) true]
      [(or (Branch c _ _) (TotalEnumBranch c _ _)) (val-ok? c vars)]
      [(Return mv)
        (match mv
          [(No) ret-unit]
          [(Some v) (val-ok? v vars)])]
      [_ false])))

(define (precheck?
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& fn ir.CompilerIrFunction)]
  [sym : (& str)]) : bool
  (when
    (or (bs.compiler-backend-state-debug-info? st) tp.shared-object)
    (return false))
  (match func
    [(Function name params ret-ty vars raw-blocks fn-abi cold?)
      (when
        (or
          cold?
          (< vars 0)
          (> params.len 6)
          (not (ir.compiler-ir-function-abi-ordinary? fn-abi))
          (bo.compiler-backend-index-c-export? pi name)
          (bsc.compiler-backend-spmd-varying-return-function? st name)
          (bsc.compiler-backend-spmd-mask-return-function? st name)
          (bsc.compiler-backend-spmd-symbol-prefix?
            st
            name
            "__tl_spmd_ret_uniform_")
          (bsc.compiler-backend-optional-runtime-function? st name)
          (bc.compiler-backend-tls-current-arena-call-id? name)
          (cbi.compiler-builtin-backend-tl-alloc-id? name)
          (= name cbi.compiler-builtin-id-tl-alloc-global)
          (= (ir.compiler-ir-symbol-id name) cbi.compiler-builtin-id-fix-main)
          (str.eq sym "main")
          (bf.compiler-backend-inline-memory-call-name? sym))
        (return false))
      (let
        [rt : i64 (ty-of bases ret-ty true)]
        [raw : String (bs.compiler-backend-symbol-text-index pi name)]
        (when
          (or (= rt 0) (str.eq (& raw) "main") (crypto-sym? sym (& raw)))
          (return false))
        (for [p (it.range 0 params.len)]
          (match (& (array-ref params.slots p))
            [(Param _ pty pid)
              (when
                (or (not (tok? bases pty)) (not (var-ok? pid vars)))
                (return false))]))
        (match raw-blocks
          [(Array seq)
            (when (<= seq.len 0) (return false))
            (for [b (it.range 0 seq.len)]
              (match (& (array-ref seq.slots b))
                [(Block _ ins)
                  (when (<= ins.len 0) (return false))
                  (for [i (it.range 0 ins.len)]
                    (unless
                      (instr-ok?
                        bases
                        vars
                        (!= (bit-and rt 128) 0)
                        (= (+ i 1) ins.len)
                        (& (array-ref ins.slots i)))
                      (return false)))]))
            true]))]))

(define (mark-val!
  [refs : (&mut (__tl_dyn-array bool))]
  [uses : (&mut (__tl_dyn-array i64))]
  [v : (& ir.CompilerIrValue)]) : unit
  (match v
    [(Var id)
      (when
        (var-ok? id (array-length refs))
        (set! (array-ref refs id) true)
        (set! (array-ref uses id) (+ (array-ref uses id) 1)))]
    [_ unit]))

(define (note-def!
  [refs : (&mut (__tl_dyn-array bool))]
  [tys : (&mut (__tl_dyn-array i64))]
  [id : i64]
  [t : i64]) : bool
  (when (or (not (var-ok? id (array-length tys))) (= t 0)) (return false))
  (set! (array-ref refs id) true)
  (let
    [prev : i64 (array-ref tys id)]
    (if (= prev 0)
      (begin
        (set! (array-ref tys id) t)
        true)
      (= prev t))))

(define (scan-fn
  [bases : i64]
  [vars : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [seq : (& fn ir.CompilerIrBlockSeq)]) : ScanInfo
  (let
    [refs : (__tl_dyn-array bool) (__tl_make-array bool vars)]
    [uses : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    [tys : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    [lbls : lmap.Map (lmap.with-capacity seq.len)]
    [b0-lbl : i64
      (match (& (array-ref seq.slots 0))
        [(Block l _) l])]
    [b0-hit : bool false]
    [var-sh : bool false]
    [ok : bool true]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ pty pid)
          (let
            [t : i64 (ty-of bases pty false)]
            (if (or (not (var-ok? pid vars)) (= t 0))
              (set! ok false)
              (set! (array-ref tys pid) t)))]))
    (for [bi (it.range 0 seq.len)]
      (match (& (array-ref seq.slots bi))
        [(Block lbl instrs)
          (lmap.insert-ref! (&mut lbls) lbl bi)
          (for [ii (it.range 0 instrs.len)]
            (match (& (array-ref instrs.slots ii))
              [(or (Mov d s ty) (UnOp d _ s ty) (Load d s ty) (Cast d s _ ty)
                   (Bitcast d s _ ty))
                (mark-val! (&mut refs) (&mut uses) s)
                (unless
                  (note-def! (&mut refs) (&mut tys) d (ty-of bases ty false))
                  (set! ok false))]
              [(BinOp d op l r ty)
                (mark-val! (&mut refs) (&mut uses) l)
                (mark-val! (&mut refs) (&mut uses) r)
                (when
                  (and
                    (ir.compiler-ir-binop-shift? op)
                    (match r
                      [(Var _) true]
                      [_ false]))
                  (set! var-sh true))
                (unless
                  (note-def!
                    (&mut refs)
                    (&mut tys)
                    d
                    (if (ir.compiler-ir-binop-compare? op)
                      65
                      (ty-of bases ty false)))
                  (set! ok false))]
              [(Select sp)
                (mark-val! (&mut refs) (&mut uses) (& sp.mask))
                (mark-val! (&mut refs) (&mut uses) (& sp.on-true))
                (mark-val! (&mut refs) (&mut uses) (& sp.on-false))
                (unless
                  (note-def!
                    (&mut refs)
                    (&mut tys)
                    sp.dst
                    (ty-of bases (& sp.ty) false))
                  (set! ok false))]
              [(or (StorePtr p v _) (StoreOwned p v _))
                (mark-val! (&mut refs) (&mut uses) p)
                (mark-val! (&mut refs) (&mut uses) v)]
              [(Gep d base off _)
                (mark-val! (&mut refs) (&mut uses) base)
                (mark-val! (&mut refs) (&mut uses) off)
                (unless (note-def! (&mut refs) (&mut tys) d 8) (set! ok false))]
              [(Jump tl) (when (= tl b0-lbl) (set! b0-hit true))]
              [(or (Branch c tl fl) (TotalEnumBranch c tl fl))
                (mark-val! (&mut refs) (&mut uses) c)
                (when (or (= tl b0-lbl) (= fl b0-lbl)) (set! b0-hit true))]
              [(Return (Some v)) (mark-val! (&mut refs) (&mut uses) v)]
              [_ unit]))]))
    (ScanInfo ok refs uses tys lbls b0-hit var-sh)))

(define (resolve-val [ctx : (& c LeafCtx)] [v : (& c ir.CompilerIrValue)]) : (&
    c
    ir.CompilerIrValue)
  (match v
    [(Var id)
      (if (= (array-ref ctx.regs id) -2)
        (& (array-ref ctx.remats id))
        v)]
    [_ v]))

(define (load-f!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rv : (& c ir.CompilerIrValue)]
  [t : i64]
  [d : i64]
  [kfl : i64]) : bool
  (let
    [v : (& c ir.CompilerIrValue) (resolve-val ctx rv)]
    (match v
      [(Var id)
        (let
          [sr : i64 (array-ref ctx.regs id)]
          (when (< sr 0) (return false))
          (when (!= sr d) (rr! b d sr))
          true)]
      [(GlobalAddr g)
        (let
          [sym : String
            (bo.compiler-backend-function-or-global-addr-symbol pi g)]
          (mov!
            b
            mo.mir-op-lea-sym
            8
            d
            0
            0
            (mo.mir-fn-builder-intern-sym! b (& sym)))
          true)]
      [(Global g)
        (let
          [sym : String (bo.compiler-backend-global-symbol-index pi g)]
          [sid : i64 (mo.mir-fn-builder-intern-sym! b (& sym))]
          (if (bs.compiler-backend-inline-aggregate-global? pi.backend-state g)
            (mov! b mo.mir-op-lea-sym 8 d 0 0 sid)
            (mov! b mo.mir-op-load-sym (ty-w t) d 0 (ty-s t) sid))
          true)]
      [_
        (match (const-val v)
          [(Some raw)
            (mov! b mo.mir-op-mov-ri 8 d 0 kfl (norm-imm raw t))
            true]
          [(None) false])])))

(define (load!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [v : (& c ir.CompilerIrValue)]
  [t : i64]
  [d : i64]) : bool
  (load-f! b ctx pi v t d 0))

(define (load-ptr!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rp : (& c ir.CompilerIrValue)]
  [d : i64]) : i64
  (match (resolve-val ctx rp)
    [(Var pid) (array-ref ctx.regs pid)]
    [(or (GlobalAddr _) (Global _))
      (if (and (>= d 0) (load! b ctx pi rp 8 d))
        d
        -1)]
    [_ -1]))

(define (extend! [b : (&mut mo.MirFnBuilder)] [sr : i64] [dr : i64] [t : i64]) : unit
  (let
    [w : i64 (ty-w t)]
    [s? : bool (!= (ty-s t) 0)]
    (cond
      [(= w 8) (when (!= sr dr) (rr! b dr sr))]
      [(= w 4) (mov! b (pick s? mo.mir-op-mov-sx mo.mir-op-mov-rr) 4 dr sr 0 0)]
      [else (mov! b (pick s? mo.mir-op-mov-sx mo.mir-op-mov-zx) w dr sr 0 0)])))

;; Emit parallel incoming argument moves at function entry, breaking cycles
;; with a free caller-saved GP temporary (`srcs[i] = -1` marks completed moves).
(define (mir-leaf-emit-entry-arg-moves!
  [b : (&mut mo.MirFnBuilder)]
  [fn-abi : abi.CompilerRegTargetAbi]
  [params : (& ir.CompilerIrParamSeq)]
  [var-refs : (& (__tl_dyn-array bool))]
  [var-regs : (& (__tl_dyn-array i64))]) : bool
  (let
    [srcs : (__tl_dyn-array i64) (__tl_make-array i64 6)]
    [dsts : (__tl_dyn-array i64) (__tl_make-array i64 6)]
    [cnt : i64 0]
    [ldst : i64 0]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid)
          (when
            (array-ref var-refs pid)
            (let
              [sr : i64
                (abi.compiler-abi-gp-arg-register-id fn-abi (Internal) p)]
              [dr : i64 (array-ref var-regs pid)]
              (when
                (or (< sr 0) (< dr 0) (!= (bit-and ldst (shl 1 dr)) 0))
                (return false))
              (set! ldst (bit-or ldst (shl 1 dr)))
              (when
                (!= sr dr)
                (set! (array-ref srcs cnt) sr)
                (set! (array-ref dsts cnt) dr)
                (+= cnt 1))))]))
    (let
      [rem : i64 cnt]
      (while (> rem 0)
        (let
          [idx : i64 -1]
          (for [i (it.range 0 cnt)]
            (when
              (>= (array-ref srcs i) 0)
              (let
                [d : i64 (array-ref dsts i)]
                [blk : bool false]
                (for [j (it.range 0 cnt)]
                  (when (= (array-ref srcs j) d) (set! blk true) (break)))
                (unless blk (set! idx i) (break)))))
          (if (>= idx 0)
            (begin
              (rr! b (array-ref dsts idx) (array-ref srcs idx))
              (set! (array-ref srcs idx) -1)
              (-= rem 1))
            (let
              [busy : i64 ldst]
              [st : i64 -1]
              (for [i (it.range 0 cnt)]
                (when
                  (>= (array-ref srcs i) 0)
                  (when (< st 0) (set! st i))
                  (set! busy (bit-or busy (shl 1 (array-ref srcs i))))))
              (let
                [tmp : i64 (first-free (bit-and caller-gp-mask (bit-not busy)))]
                (when (or (< tmp 0) (< st 0)) (return false))
                (let
                  [s0 : i64 (array-ref srcs st)]
                  [d0 : i64 (array-ref dsts st)]
                  [hole : i64 s0]
                  (rr! b tmp s0)
                  (while (!= hole d0)
                    (let
                      [f : i64 -1]
                      (for [j (it.range 0 cnt)]
                        (when
                          (and
                            (>= (array-ref srcs j) 0)
                            (= (array-ref dsts j) hole))
                          (set! f j)
                          (break)))
                      (when (< f 0) (return false))
                      (let
                        [ns : i64 (array-ref srcs f)]
                        (rr! b hole ns)
                        (set! (array-ref srcs f) -1)
                        (-= rem 1)
                        (set! hole ns))))
                  (rr! b d0 tmp)
                  (set! (array-ref srcs st) -1)
                  (-= rem 1))))))))
    true))

(define (emit-br!
  [b : (&mut mo.MirFnBuilder)]
  [cc : i64]
  [tb : i64]
  [fb : i64]
  [cur : i64]) : unit
  (let
    [nxt : i64 (+ cur 1)]
    (cond
      [(= tb fb) (when (!= tb nxt) (br! b mo.mir-op-jmp 0 tb))]
      [(= fb nxt) (br! b mo.mir-op-jcc cc tb)]
      [(= tb nxt) (br! b mo.mir-op-jcc (bit-xor cc 1) fb)]
      [else
        (br! b mo.mir-op-jcc cc tb)
        (br! b mo.mir-op-jmp 0 fb)])))

(define (emit-cmp-rv!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [lr : i64]
  [rhs : (& c ir.CompilerIrValue)]
  [t : i64]
  [bt? : bool]
  [cc : i64]
  [scr : i64]) : i64
  (let
    [w : i64 (ty-w t)]
    [orr : i64 (pick bt? mo.mir-op-test-rr mo.mir-op-cmp-rr)]
    [ori : i64 (pick bt? mo.mir-op-test-ri mo.mir-op-cmp-ri)]
    (match rhs
      [(Var rid)
        (cmp! b orr w lr (array-ref ctx.regs rid) 0)
        cc]
      [_
        (match (const-val rhs)
          [(Some raw)
            (let
              [imm : i64 (mask-w raw w)]
              (when
                (and (not bt?) (= imm 0))
                (cmp! b mo.mir-op-test-rr w lr lr 0)
                (return cc))
              (when
                (or (< w 8) (imm32? imm))
                (cmp! b ori w lr 0 imm)
                (return cc)))]
          [(None) unit])
        (when (or (< scr 0) (not (load! b ctx pi rhs t scr))) (return -1))
        (cmp! b orr w lr scr 0)
        cc])))

(define (emit-cmp!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [op : (& ir.CompilerIrBinOp)]
  [rl : (& c ir.CompilerIrValue)]
  [rr : (& c ir.CompilerIrValue)]
  [t : i64]) : i64
  (let
    [cc : i64 (cmp-cc op (ty-u? t))]
    [bt? : bool
      (match op
        [(or (BitTestEq) (BitTestNe)) true]
        [_ false])]
    [lhs : (& c ir.CompilerIrValue) (resolve-val ctx rl)]
    [rhs : (& c ir.CompilerIrValue) (resolve-val ctx rr)]
    (when (< cc 0) (return -1))
    (match lhs
      [(Var lid)
        (emit-cmp-rv! b ctx pi (array-ref ctx.regs lid) rhs t bt? cc ctx.s1)]
      [_
        (match rhs
          [(Var rid)
            (emit-cmp-rv!
              b
              ctx
              pi
              (array-ref ctx.regs rid)
              lhs
              t
              bt?
              (if bt?
                cc
                (swap-cc cc))
              ctx.s1)]
          [_
            (when
              (or (< ctx.s1 0) (not (load! b ctx pi lhs t ctx.s1)))
              (return -1))
            (emit-cmp-rv! b ctx pi ctx.s1 rhs t bt? cc ctx.s2)])])))

(define (cmp-op-ty
  [ctx : (& LeafCtx)]
  [lhs : (& ir.CompilerIrValue)]
  [rhs : (& ir.CompilerIrValue)]
  [ty : (& ast.AstType)]) : i64
  (let
    [dir : i64 (cty ctx ty)]
    (when (not (ty-b? dir)) (return dir))
    (match lhs
      [(Var id)
        (when (!= (array-ref ctx.tys id) 0) (return (array-ref ctx.tys id)))]
      [_ unit])
    (match rhs
      [(Var id)
        (when (!= (array-ref ctx.tys id) 0) (return (array-ref ctx.tys id)))]
      [_ unit])
    (let
      [lt : i64
        (match lhs
          [(Global _) 0]
          [(Bool _) 65]
          [(Char _) 33]
          [_ 24])]
      [rt : i64
        (match rhs
          [(Global _) 0]
          [(Bool _) 65]
          [(Char _) 33]
          [_ 24])]
      (cond
        [(or (= lt 0) (= rt 0)) 0]
        [(or (ty-b? lt) (ty-b? rt)) 65]
        [(or (ty-u? lt) (ty-u? rt)) 33]
        [else 24]))))

(define (emit-arith!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [ak : i64]
  [t : i64]
  [dr : i64]
  [rl : (& c ir.CompilerIrValue)]
  [rr : (& c ir.CompilerIrValue)]) : bool
  (let
    [mul? : bool (= ak 5)]
    [w : i64 (pick (and mul? (= (ty-w t) 1)) 4 (ty-w t))]
    [orr : i64 (pick mul? mo.mir-op-imul-rr mo.mir-op-alu-rr)]
    [cc : i64 (pick mul? 0 ak)]
    [lhs : (& c ir.CompilerIrValue) (resolve-val ctx rl)]
    [rhs : (& c ir.CompilerIrValue) (resolve-val ctx rr)]
    (match rhs
      [(Var rid)
        (let
          [rreg : i64 (array-ref ctx.regs rid)]
          (cond
            [(and (!= ak mo.mir-alu-sub) (= rreg dr))
              (match lhs
                [(Var lid)
                  (alu! b orr w cc dr (array-ref ctx.regs lid) 0)
                  true]
                [_ (emit-arith! b ctx pi ak t dr rhs lhs)])]
            [(and (= ak mo.mir-alu-sub) (= rreg dr))
              (match lhs
                [(Var lid)
                  (when
                    (= (array-ref ctx.regs lid) dr)
                    (alu! b mo.mir-op-alu-rr w mo.mir-alu-xor dr dr 0)
                    (return true))]
                [_ unit])
              (when (< ctx.s1 0) (return false))
              (rr! b ctx.s1 rreg)
              (unless (load! b ctx pi lhs t dr) (return false))
              (alu! b orr w cc dr ctx.s1 0)
              true]
            [else
              (unless (load! b ctx pi lhs t dr) (return false))
              (alu! b orr w cc dr rreg 0)
              true]))]
      [_
        (match (const-val rhs)
          [(Some raw)
            (let
              [imm : i64 (mask-w raw w)]
              (when
                (and
                  (not mul?)
                  (= w 8)
                  (or (= ak mo.mir-alu-add) (= ak mo.mir-alu-sub)))
                (match lhs
                  [(Var lid)
                    (let
                      [lr : i64 (array-ref ctx.regs lid)]
                      [disp : i64
                        (if (= ak mo.mir-alu-add)
                          imm
                          (- 0 imm))]
                      (when
                        (and
                          (!= lr dr)
                          (!= imm 0)
                          (or (= ak mo.mir-alu-add) (!= imm (- 0 2147483648)))
                          (imm32? disp))
                        (mem!
                          b
                          mo.mir-op-lea-idx
                          8
                          dr
                          lr
                          mo.mir-no-reg
                          0
                          0
                          disp)
                        (return true)))]
                  [_ unit]))
              (when
                (and mul? (or (< w 8) (imm32? imm)))
                (match lhs
                  [(Var lid)
                    (alu!
                      b
                      mo.mir-op-imul-ri
                      w
                      0
                      dr
                      (array-ref ctx.regs lid)
                      imm)
                    (return true)]
                  [_
                    (unless (load! b ctx pi lhs t dr) (return false))
                    (alu! b mo.mir-op-imul-ri w 0 dr dr imm)
                    (return true)]))
              (unless
                mul?
                (when
                  (and (= ak mo.mir-alu-and) (= w 8))
                  (cond
                    [(= imm 0xffffffff)
                      (match lhs
                        [(Var lid)
                          (mov!
                            b
                            mo.mir-op-mov-rr
                            4
                            dr
                            (array-ref ctx.regs lid)
                            0
                            0)
                          (return true)]
                        [_
                          (unless (load! b ctx pi lhs t dr) (return false))
                          (mov! b mo.mir-op-mov-rr 4 dr dr 0 0)
                          (return true)])]
                    [(and
                        (= imm 0xff)
                        (match lhs
                          [(Var _) true]
                          [_ false]))
                      (match lhs
                        [(Var lid)
                          (mov!
                            b
                            mo.mir-op-mov-zx
                            1
                            dr
                            (array-ref ctx.regs lid)
                            0
                            0)
                          (return true)]
                        [_ unit])]
                    [(and
                        (= imm 0xffff)
                        (match lhs
                          [(Var _) true]
                          [_ false]))
                      (match lhs
                        [(Var lid)
                          (mov!
                            b
                            mo.mir-op-mov-zx
                            2
                            dr
                            (array-ref ctx.regs lid)
                            0
                            0)
                          (return true)]
                        [_ unit])]
                    [(and (> imm 0) (<= imm 0x7fffffff))
                      (unless (load! b ctx pi lhs t dr) (return false))
                      (alu! b mo.mir-op-alu-ri 4 ak dr 0 imm)
                      (return true)]
                    [else unit]))
                (unless (load! b ctx pi lhs t dr) (return false))
                (when (and (= imm 0) (!= ak mo.mir-alu-and)) (return true))
                (when
                  (or (< w 8) (imm32? imm))
                  (alu! b mo.mir-op-alu-ri w ak dr 0 imm)
                  (return true))))]
          [(None)
            (when
              (not mul?)
              (match rhs
                [(Global g)
                  (when
                    (not
                      (bs.compiler-backend-inline-aggregate-global?
                        pi.backend-state
                        g))
                    (unless (load! b ctx pi lhs t dr) (return false))
                    (let
                      [sym : String
                        (bo.compiler-backend-global-symbol-index pi g)]
                      [sid : i64 (mo.mir-fn-builder-intern-sym! b (& sym))]
                      (alu! b mo.mir-op-alu-rm-sym w ak dr 0 sid)
                      (return true)))]
                [_ unit]))
            (unless mul? (unless (load! b ctx pi lhs t dr) (return false)))])
        (when (and mul? (not (load! b ctx pi lhs t dr))) (return false))
        (when
          (or (< ctx.s1 0) (not (load! b ctx pi rhs t ctx.s1)))
          (return false))
        (alu! b orr w cc dr ctx.s1 0)
        true])))

(define (emit-shift!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [op : (& ir.CompilerIrBinOp)]
  [ty : (& ast.AstType)]
  [t : i64]
  [dr : i64]
  [rl : (& c ir.CompilerIrValue)]
  [rr : (& c ir.CompilerIrValue)]) : bool
  (let
    [kind : i64
      (cond
        [(ir.compiler-ir-binop-shl? op) mo.mir-shift-shl]
        [(ir.compiler-ir-binop-shr? op)
          (pick (!= (ty-s t) 0) mo.mir-shift-sar mo.mir-shift-shr)]
        [else mo.mir-shift-ror])]
    [w : i64 (ty-w t)]
    [lhs : (& c ir.CompilerIrValue) (resolve-val ctx rl)]
    [rhs : (& c ir.CompilerIrValue) (resolve-val ctx rr)]
    (match rhs
      [(I64 c)
        (when
          (and
            (!= kind mo.mir-shift-ror)
            (not
              (bsc.compiler-backend-shift-count-valid-typed?
                ctx.bases
                c
                (ir.compiler-ir-binop-shift-count-type op)
                ty)))
          (return false))
        (unless (load! b ctx pi lhs t dr) (return false))
        (when (or (!= c 0) (= w 4)) (alu! b mo.mir-op-shift-imm w kind dr 0 c))
        true]
      [(Var cid)
        (let
          [bnd : i64
            (if (< cid (array-length ctx.sb))
              (array-ref ctx.sb cid)
              0)]
          [cr : i64 (array-ref ctx.regs cid)]
          [rcx : i64 abi.compiler-reg-id-rcx]
          (when
            (or
              (= kind mo.mir-shift-ror)
              (<= bnd 0)
              (>= (- bnd 1) (* w 8))
              (= dr rcx)
              (and (!= cr rcx) (!= (bit-and ctx.used (shl 1 rcx)) 0)))
            (return false))
          (when (!= cr rcx) (rr! b rcx cr))
          (unless (load! b ctx pi lhs t dr) (return false))
          (alu! b mo.mir-op-shift-cl w kind dr 0 0)
          true)]
      [_ false])))

(define (emit-sel!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dr : i64]
  [t : i64]
  [rm : (& c ir.CompilerIrValue)]
  [rt : (& c ir.CompilerIrValue)]
  [rf : (& c ir.CompilerIrValue)]) : bool
  (let
    [mask : (& c ir.CompilerIrValue) (resolve-val ctx rm)]
    [vt : (& c ir.CompilerIrValue) (resolve-val ctx rt)]
    [vf : (& c ir.CompilerIrValue) (resolve-val ctx rf)]
    (match (const-val mask)
      [(Some n)
        (let
          [arm : (& c ir.CompilerIrValue)
            (if (!= n 0)
              vt
              vf)]
          (load! b ctx pi arm t dr))]
      [(None)
        (match mask
          [(Var mid)
            (let
              [mr : i64 (array-ref ctx.regs mid)]
              [mw : i64 (var-w ctx mid)]
              [tr : i64
                (match vt
                  [(Var tid) (array-ref ctx.regs tid)]
                  [_
                    (if (and (>= ctx.s1 0) (load! b ctx pi vt t ctx.s1))
                      ctx.s1
                      -1)])]
              (when (< tr 0) (return false))
              (if (= dr tr)
                (begin
                  (when
                    (or (< ctx.s1 0) (not (load! b ctx pi vf t ctx.s1)))
                    (return false))
                  (cmp! b mo.mir-op-test-rr mw mr mr 0)
                  (alu! b mo.mir-op-cmovcc 8 5 ctx.s1 tr 0)
                  (rr! b dr ctx.s1)
                  true)
                (begin
                  (if (= dr mr)
                    (begin
                      (cmp! b mo.mir-op-test-rr mw mr mr 0)
                      (unless (load-f! b ctx pi vf t dr 1) (return false)))
                    (begin
                      (unless (load! b ctx pi vf t dr) (return false))
                      (cmp! b mo.mir-op-test-rr mw mr mr 0)))
                  (alu! b mo.mir-op-cmovcc 8 5 dr tr 0)
                  true)))]
          [_ false])])))

(define (emit-gep!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dr : i64]
  [rb : (& c ir.CompilerIrValue)]
  [ro : (& c ir.CompilerIrValue)]
  [ety : (& ast.AstType)]) : bool
  (let
    [et : i64 (cty ctx ety)]
    [sh : i64 (scale-shift (ty-w et))]
    [off : (& c ir.CompilerIrValue) (resolve-val ctx ro)]
    (when (or (= et 0) (< sh 0)) (return false))
    (match off
      [(I64 n)
        (let
          [disp : i64 (* n (ty-w et))]
          [brg : i64 (load-ptr! b ctx pi rb dr)]
          (when (or (not (imm32? disp)) (< brg 0)) (return false))
          (if (= disp 0)
            (when (!= brg dr) (rr! b dr brg))
            (mem! b mo.mir-op-lea-idx 8 dr brg mo.mir-no-reg 0 0 disp))
          true)]
      [(Var oid)
        (let
          [brg : i64 (load-ptr! b ctx pi rb ctx.s1)]
          (when (< brg 0) (return false))
          (mem! b mo.mir-op-lea-idx 8 dr brg (array-ref ctx.regs oid) sh 0 0)
          true)]
      [_ false])))

(define (try-gep-addr
  [ctx : (& c LeafCtx)]
  [rb : (& c ir.CompilerIrValue)]
  [ro : (& c ir.CompilerIrValue)]
  [ety : (& ast.AstType)]) : MirAddr
  (let
    [et : i64 (cty ctx ety)]
    [sh : i64 (scale-shift (ty-w et))]
    (when (or (= et 0) (< sh 0)) (return (MirAddr false -1 mo.mir-no-reg 0 0)))
    (match (resolve-val ctx rb)
      [(Var bid)
        (let
          [brg : i64 (array-ref ctx.regs bid)]
          (when (< brg 0) (return (MirAddr false -1 mo.mir-no-reg 0 0)))
          (match (resolve-val ctx ro)
            [(I64 n)
              (let
                [disp : i64 (* n (ty-w et))]
                (if (imm32? disp)
                  (MirAddr true brg mo.mir-no-reg 0 disp)
                  (MirAddr false -1 mo.mir-no-reg 0 0)))]
            [(Var oid)
              (let
                [org : i64 (array-ref ctx.regs oid)]
                (if (>= org 0)
                  (MirAddr true brg org sh 0)
                  (MirAddr false -1 mo.mir-no-reg 0 0)))]
            [_ (MirAddr false -1 mo.mir-no-reg 0 0)]))]
      [_ (MirAddr false -1 mo.mir-no-reg 0 0)])))

(define (emit-store-addr!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [addr : MirAddr]
  [rv : (& c ir.CompilerIrValue)]
  [ty : (& ast.AstType)]) : bool
  (let
    [t : i64 (cty ctx ty)]
    [w : i64 (ty-w t)]
    [val : (& c ir.CompilerIrValue) (resolve-val ctx rv)]
    (when (or (= t 0) (< addr.base 0)) (return false))
    (let
      [vscr : i64 (pick (= addr.base ctx.s1) ctx.s2 ctx.s1)]
      (match val
        [(Var vid)
          (mem!
            b
            mo.mir-op-store-r
            w
            addr.idx
            addr.base
            (array-ref ctx.regs vid)
            addr.scale
            0
            addr.disp)
          true]
        [_
          (match (const-val val)
            [(Some raw)
              (let
                [imm : i64 (mask-w raw w)]
                (when
                  (and (or (< w 8) (imm32? imm)) (imm32? addr.disp))
                  (if (= addr.disp 0)
                    (mem!
                      b
                      mo.mir-op-store-i
                      w
                      addr.idx
                      addr.base
                      0
                      addr.scale
                      0
                      imm)
                    (mem!
                      b
                      mo.mir-op-store-i
                      w
                      addr.idx
                      addr.base
                      0
                      addr.scale
                      1
                      (mo.mir-pack-disp-imm addr.disp imm)))
                  (return true)))]
            [(None) unit])
          (when
            (or (< vscr 0) (not (load! b ctx pi val t vscr)))
            (return false))
          (mem!
            b
            mo.mir-op-store-r
            w
            addr.idx
            addr.base
            vscr
            addr.scale
            0
            addr.disp)
          true]))))

(define (emit-store!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rp : (& c ir.CompilerIrValue)]
  [rv : (& c ir.CompilerIrValue)]
  [ty : (& ast.AstType)]) : bool
  (let
    [breg : i64 (load-ptr! b ctx pi rp ctx.s1)]
    (if (< breg 0)
      false
      (emit-store-addr! b ctx pi (MirAddr true breg mo.mir-no-reg 0 0) rv ty))))

(define (lower-load-from-addr!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [load-ii : i64]
  [cur : i64]
  [ldst : i64]
  [lty : (& ast.AstType)]
  [addr : MirAddr]) : i64
  (let
    [lt : i64 (cty ctx lty)]
    [ldr : i64 (array-ref ctx.regs ldst)]
    (when (or (< ldr 0) (= lt 0) (< addr.base 0)) (return -1))
    (when
      (and (= (array-ref ctx.uses ldst) 1) (< (+ load-ii 1) instrs.len))
      (match (& (array-ref instrs.slots (+ load-ii 1)))
        [(Cast cdst csrc fty tty)
          (match (resolve-val ctx csrc)
            [(Var cid)
              (let
                [ft : i64 (cty ctx fty)]
                [tt : i64 (cty ctx tty)]
                [cdr : i64 (array-ref ctx.regs cdst)]
                (when
                  (and
                    (= cid ldst)
                    (= ft lt)
                    (not (ty-b? tt))
                    (< (ty-w ft) (ty-w tt))
                    (>= cdr 0))
                  (mem!
                    b
                    mo.mir-op-load
                    (ty-w lt)
                    cdr
                    addr.base
                    addr.idx
                    addr.scale
                    (ty-s lt)
                    addr.disp)
                  (return (+ load-ii 2))))]
            [_ unit])]
        [(BinOp bdst op lhs rhs bty)
          (cond
            [(and
                (ir.compiler-ir-binop-compare? op)
                (match op
                  [(or (BitTestEq) (BitTestNe)) false]
                  [_ true]))
              (let
                [ot : i64 (cmp-op-ty ctx lhs rhs bty)]
                [w : i64 (ty-w ot)]
                [cc0 : i64 (cmp-cc op (ty-u? ot))]
                [rl : (& c ir.CompilerIrValue) (resolve-val ctx lhs)]
                [rr : (& c ir.CompilerIrValue) (resolve-val ctx rhs)]
                [lhs-hit : bool
                  (match rl
                    [(Var id) (= id ldst)]
                    [_ false])]
                [rhs-hit : bool
                  (match rr
                    [(Var id) (= id ldst)]
                    [_ false])]
                (when
                  (and
                    (!= ot 0)
                    (= w (ty-w lt))
                    (>= cc0 0)
                    (or lhs-hit rhs-hit)
                    (not (and lhs-hit rhs-hit)))
                  (let
                    [cc : i64
                      (if lhs-hit
                        cc0
                        (swap-cc cc0))]
                    [other : (& c ir.CompilerIrValue)
                      (if lhs-hit
                        rr
                        rl)]
                    [emitted : bool false]
                    (match other
                      [(Var oid)
                        (let
                          [oreg : i64 (array-ref ctx.regs oid)]
                          (when
                            (>= oreg 0)
                            (mem!
                              b
                              mo.mir-op-cmp-mr
                              w
                              oreg
                              addr.base
                              addr.idx
                              addr.scale
                              0
                              addr.disp)
                            (set! emitted true)))]
                      [_
                        (match (const-val other)
                          [(Some raw)
                            (let
                              [imm : i64 (mask-w raw w)]
                              (when
                                (and
                                  (or (< w 8) (imm32? imm))
                                  (imm32? addr.disp))
                                (if (= addr.disp 0)
                                  (mem!
                                    b
                                    mo.mir-op-cmp-mi
                                    w
                                    0
                                    addr.base
                                    addr.idx
                                    addr.scale
                                    0
                                    imm)
                                  (mem!
                                    b
                                    mo.mir-op-cmp-mi
                                    w
                                    0
                                    addr.base
                                    addr.idx
                                    addr.scale
                                    1
                                    (mo.mir-pack-disp-imm addr.disp imm)))
                                (set! emitted true)))]
                          [(None) unit])])
                    (when
                      emitted
                      (when
                        (and
                          (= (array-ref ctx.uses bdst) 1)
                          (< (+ load-ii 2) instrs.len))
                        (match (& (array-ref instrs.slots (+ load-ii 2)))
                          [(or (Branch (Var cid) tl fl)
                               (TotalEnumBranch (Var cid) tl fl))
                            (when
                              (= cid bdst)
                              (let
                                [tb : i64 (lbl-blk ctx tl)]
                                [fb : i64 (lbl-blk ctx fl)]
                                (when (or (< tb 0) (< fb 0)) (return -1))
                                (emit-br!
                                  b
                                  cc
                                  (+ tb ctx.boff)
                                  (+ fb ctx.boff)
                                  cur)
                                (return (+ load-ii 3))))]
                          [_ unit]))
                      (let
                        [bdr : i64 (array-ref ctx.regs bdst)]
                        (when (< bdr 0) (return -1))
                        (alu! b mo.mir-op-setcc 1 cc bdr 0 0)
                        (mov! b mo.mir-op-mov-zx 1 bdr bdr 0 0)
                        (return (+ load-ii 2)))))))]
            [else
              (let
                [ak : i64 (alu-kind op)]
                [bt : i64 (cty ctx bty)]
                [bdr : i64 (array-ref ctx.regs bdst)]
                (when
                  (and
                    (>= ak 0)
                    (!= ak 5)
                    (!= bt 0)
                    (= (ty-w bt) (ty-w lt))
                    (>= bdr 0))
                  (let
                    [rl : (& c ir.CompilerIrValue) (resolve-val ctx lhs)]
                    [rr : (& c ir.CompilerIrValue) (resolve-val ctx rhs)]
                    [rhs-hit : bool
                      (match rr
                        [(Var id) (= id ldst)]
                        [_ false])]
                    [lhs-hit : bool
                      (and
                        (!= ak mo.mir-alu-sub)
                        (match rl
                          [(Var id) (= id ldst)]
                          [_ false]))]
                    (when
                      (and (or rhs-hit lhs-hit) (not (and rhs-hit lhs-hit)))
                      (let
                        [other : (& c ir.CompilerIrValue)
                          (if rhs-hit
                            rl
                            rr)]
                        (match other
                          [(Var oid)
                            (let
                              [oreg : i64 (array-ref ctx.regs oid)]
                              (when
                                (and
                                  (>= oreg 0)
                                  (or
                                    (= oreg bdr)
                                    (and
                                      (!= bdr addr.base)
                                      (or
                                        (= addr.idx mo.mir-no-reg)
                                        (!= bdr addr.idx)))))
                                (when (!= oreg bdr) (rr! b bdr oreg))
                                (mo.mir-fn-builder-push-instr!
                                  b
                                  mo.mir-op-alu-rm
                                  (ty-w bt)
                                  ak
                                  bdr
                                  addr.base
                                  addr.idx
                                  addr.scale
                                  0
                                  addr.disp)
                                (return (+ load-ii 2))))]
                          [_ unit]))))))])]
        [_ unit]))
    (mem!
      b
      mo.mir-op-load
      (ty-w lt)
      ldr
      addr.base
      addr.idx
      addr.scale
      (ty-s lt)
      addr.disp)
    (+ load-ii 1)))

(define (emit-cast!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dr : i64]
  [rs : (& c ir.CompilerIrValue)]
  [fty : (& ast.AstType)]
  [tty : (& ast.AstType)]) : bool
  (let
    [ft : i64 (cty ctx fty)]
    [tt : i64 (cty ctx tty)]
    [src : (& c ir.CompilerIrValue) (resolve-val ctx rs)]
    (cond
      [(and (ty-b? tt) (not (ty-b? ft)))
        (match (const-val src)
          [(Some raw)
            (mov!
              b
              mo.mir-op-mov-ri
              8
              dr
              0
              0
              (pick (= (mask-w raw (ty-w ft)) 0) 0 1))
            true]
          [(None)
            (let
              [tr : i64
                (match src
                  [(Var sid) (array-ref ctx.regs sid)]
                  [_
                    (unless (load! b ctx pi src ft dr) (return false))
                    dr])]
              (cmp! b mo.mir-op-test-rr (ty-w ft) tr tr 0)
              (alu! b mo.mir-op-setcc 1 5 dr 0 0)
              (mov! b mo.mir-op-mov-zx 1 dr dr 0 0)
              true)])]
      [(< (ty-w ft) (ty-w tt))
        (match src
          [(Var sid)
            (extend! b (array-ref ctx.regs sid) dr ft)
            true]
          [_ (load! b ctx pi src ft dr)])]
      [else (load! b ctx pi src tt dr)])))

(define (lbl-blk [ctx : (& LeafCtx)] [l : i64]) : i64
  (lmap.lookup-value-or (lmap.get-borrowed (& ctx.lbls) l) -1))

(define (ok-next [ok : bool] [ii : i64]) : i64
  (pick ok (+ ii 1) -1))

;; Lower one instruction at `ii` in `instrs`. Returns next index (`ii + 1`, or
;; `ii + 2` on fused compare+branch), or `-1` to fail closed.
(define (lower-ins!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [ii : i64]
  [cur : i64]) : i64
  (match (& (array-ref instrs.slots ii))
    [(or (Mov dst src ty) (Bitcast dst src _ ty))
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx ty)]
        (ok-next
          (or (= dr -2) (and (>= dr 0) (!= t 0) (load! b ctx pi src t dr)))
          ii))]
    [(BinOp dst op lhs rhs ty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx ty)]
        (when (< dr 0) (return -1))
        (cond
          [(ir.compiler-ir-binop-compare? op)
            (let
              [ot : i64 (cmp-op-ty ctx lhs rhs ty)]
              [cc : i64
                (if (!= ot 0)
                  (emit-cmp! b ctx pi op lhs rhs ot)
                  -1)]
              (when (< cc 0) (return -1))
              (when
                (and (= (array-ref ctx.uses dst) 1) (< (+ ii 1) instrs.len))
                (match (& (array-ref instrs.slots (+ ii 1)))
                  [(or (Branch (Var cid) tl fl)
                       (TotalEnumBranch (Var cid) tl fl))
                    (when
                      (= cid dst)
                      (let
                        [tb : i64 (lbl-blk ctx tl)]
                        [fb : i64 (lbl-blk ctx fl)]
                        (when (or (< tb 0) (< fb 0)) (return -1))
                        (emit-br! b cc (+ tb ctx.boff) (+ fb ctx.boff) cur)
                        (return (+ ii 2))))]
                  [_ unit]))
              (alu! b mo.mir-op-setcc 1 cc dr 0 0)
              (mov! b mo.mir-op-mov-zx 1 dr dr 0 0)
              (+ ii 1))]
          [(or
              (ir.compiler-ir-binop-shift? op)
              (match op
                [(Rotr) true]
                [_ false]))
            (ok-next
              (and (!= t 0) (emit-shift! b ctx pi op ty t dr lhs rhs))
              ii)]
          [else
            (let
              [ak : i64 (alu-kind op)]
              (ok-next
                (and (>= ak 0) (!= t 0) (emit-arith! b ctx pi ak t dr lhs rhs))
                ii))]))]
    [(UnOp dst op src ty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx ty)]
        (when (or (< dr 0) (= t 0) (not (load! b ctx pi src t dr))) (return -1))
        (match op
          [(Neg) (alu! b mo.mir-op-neg 8 0 dr 0 0)]
          [(BitNot) (alu! b mo.mir-op-not 8 0 dr 0 0)]
          [(Not) (alu! b mo.mir-op-alu-ri 4 mo.mir-alu-xor dr 0 1)]
          [_ (return -1)])
        (+ ii 1))]
    [(Select sp)
      (let
        [dr : i64 (array-ref ctx.regs sp.dst)]
        [t : i64 (cty ctx (& sp.ty))]
        (ok-next
          (and
            (>= dr 0)
            (!= t 0)
            (emit-sel! b ctx pi dr t (& sp.mask) (& sp.on-true) (& sp.on-false)))
          ii))]
    [(Load dst ptr ty)
      (match (resolve-val ctx ptr)
        [(Var pid)
          (lower-load-from-addr!
            b
            ctx
            instrs
            ii
            cur
            dst
            ty
            (MirAddr true (array-ref ctx.regs pid) mo.mir-no-reg 0 0))]
        [_
          (let
            [dr : i64 (array-ref ctx.regs dst)]
            [t : i64 (cty ctx ty)]
            [brg : i64
              (if (>= dr 0)
                (load-ptr! b ctx pi ptr dr)
                -1)]
            (when (or (< dr 0) (= t 0) (< brg 0)) (return -1))
            (mem! b mo.mir-op-load (ty-w t) dr brg mo.mir-no-reg 0 (ty-s t) 0)
            (+ ii 1))])]
    [(or (StorePtr p v ty) (StoreOwned p v ty))
      (ok-next (emit-store! b ctx pi p v ty) ii)]
    [(Gep dst base off ety)
      (when
        (and (= (array-ref ctx.uses dst) 1) (< (+ ii 1) instrs.len))
        (let
          [addr : MirAddr (try-gep-addr ctx base off ety)]
          (when
            addr.ok
            (match (& (array-ref instrs.slots (+ ii 1)))
              [(Load ldst lptr lty)
                (match (resolve-val ctx lptr)
                  [(Var lid)
                    (when
                      (= lid dst)
                      (return
                        (lower-load-from-addr!
                          b
                          ctx
                          instrs
                          (+ ii 1)
                          cur
                          ldst
                          lty
                          addr)))]
                  [_ unit])]
              [(or (StorePtr sptr sval sty) (StoreOwned sptr sval sty))
                (match (resolve-val ctx sptr)
                  [(Var sid)
                    (when
                      (= sid dst)
                      (return
                        (if (emit-store-addr! b ctx pi addr sval sty)
                          (+ ii 2)
                          -1)))]
                  [_ unit])]
              [_ unit]))))
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        (ok-next (and (>= dr 0) (emit-gep! b ctx pi dr base off ety)) ii))]
    [(Cast dst src fty tty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        (ok-next (and (>= dr 0) (emit-cast! b ctx pi dr src fty tty)) ii))]
    [(Jump tl)
      (let
        [tb : i64 (lbl-blk ctx tl)]
        (when (< tb 0) (return -1))
        (emit-br! b 0 (+ tb ctx.boff) (+ tb ctx.boff) cur)
        (+ ii 1))]
    [(or (Branch cond tl fl) (TotalEnumBranch cond tl fl))
      (let
        [tb : i64 (lbl-blk ctx tl)]
        [fb : i64 (lbl-blk ctx fl)]
        [rc : (& c ir.CompilerIrValue) (resolve-val ctx cond)]
        (when (or (< tb 0) (< fb 0)) (return -1))
        (let
          [mtb : i64 (+ tb ctx.boff)]
          [mfb : i64 (+ fb ctx.boff)]
          (match (const-val rc)
            [(Some n)
              (let
                [ch : i64 (pick (!= n 0) mtb mfb)]
                (emit-br! b 0 ch ch cur)
                (+ ii 1))]
            [(None)
              (match rc
                [(Var cid)
                  (let
                    [cr : i64 (array-ref ctx.regs cid)]
                    (cmp! b mo.mir-op-test-rr (var-w ctx cid) cr cr 0)
                    (emit-br! b 5 mtb mfb cur)
                    (+ ii 1))]
                [_ -1])])))]
    [(Return mv)
      (when
        (= (bit-and ctx.ret-ty 128) 0)
        (match mv
          [(Some rv)
            (match (resolve-val ctx rv)
              [(Var sid)
                (extend!
                  b
                  (array-ref ctx.regs sid)
                  abi.compiler-reg-id-rax
                  ctx.ret-ty)]
              [_
                (unless
                  (load! b ctx pi rv ctx.ret-ty abi.compiler-reg-id-rax)
                  (return -1))])]
          [(No) (return -1)]))
      (br! b mo.mir-op-ret 0 0)
      (+ ii 1)]
    [_ -1]))

;; Direct caller-saved GP assignment for `-O1`: assigns each referenced var a
;; distinct caller-saved GP reg when `<= 8` vars are referenced, preserving
;; incoming ABI arg regs and leaving >= 1 scratch reg.
(define (assign-o1!
  [fn-abi : abi.CompilerRegTargetAbi]
  [params : (& ir.CompilerIrParamSeq)]
  [vars : i64]
  [refs : (& (__tl_dyn-array bool))]
  [regs : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [order : (Array i64 9) (array 0 2 10 11 8 9 6 7 1)]
    [used : i64 0]
    [cnt : i64 0]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid)
          (when
            (and (array-ref refs pid) (< (array-ref regs pid) 0))
            (let
              [ar : i64
                (abi.compiler-abi-gp-arg-register-id fn-abi (Internal) p)]
              (when
                (and
                  (>= ar 0)
                  (!= (bit-and caller-gp-mask (shl 1 ar)) 0)
                  (= (bit-and used (shl 1 ar)) 0))
                (set! (array-ref regs pid) ar)
                (set! used (bit-or used (shl 1 ar)))
                (+= cnt 1))))]))
    (for [v (it.range 0 vars)]
      (when
        (and (array-ref refs v) (< (array-ref regs v) 0))
        (when (>= cnt 8) (return -1))
        (let
          [r : i64 -1]
          (for [i (it.range 0 9)]
            (let
              [cand : i64 (array-ref order i)]
              (when (= (bit-and used (shl 1 cand)) 0) (set! r cand) (break))))
          (when (< r 0) (return -1))
          (set! (array-ref regs v) r)
          (set! used (bit-or used (shl 1 r)))
          (+= cnt 1))))
    used))

(define (assign-o2!
  [bases : i64]
  [fn-abi : abi.CompilerRegTargetAbi]
  [st : bs.CompilerBackendState]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& ir.CompilerIrFunction)]
  [vars : i64]
  [refs : (& (__tl_dyn-array bool))]
  [regs : (&mut (__tl_dyn-array i64))]
  [remats : (&mut (__tl_dyn-array ir.CompilerIrValue))]) : i64
  (regalloc.compiler-reg-set-rbp-pool-enabled! false)
  (let
    [wt : regalloc.CompilerRegVarTypes
      (regalloc.compiler-reg-function-var-types-with-representations-and-metrics
        func
        (& (bs.compiler-backend-program-index-representations pi))
        (bs.compiler-backend-state-metrics st))]
    [split : regalloc.CompilerRegCallHoleSplit
      (regalloc.compiler-reg-plan-and-split-scalar
        bases
        fn-abi
        func
        -1
        wt
        (bs.compiler-backend-state-advisory-sink st))]
    (when
      (!= (regalloc.compiler-reg-call-hole-split-vars (& split)) vars)
      (return -1))
    (let
      [plan : regalloc.CompilerRegPlan
        (regalloc.compiler-reg-call-hole-split-plan split)]
      [asgn : regalloc.CompilerRegAssignmentTable
        (regalloc.compiler-reg-plan-assignments (& plan))]
      [used : i64 0]
      (for [v (it.range 0 vars)]
        (when
          (array-ref refs v)
          (match (regalloc.compiler-reg-assignment-table-lookup asgn v)
            [(Some (Register r))
              (when
                (or (< r 0) (>= r 16) (= (bit-and caller-gp-mask (shl 1 r)) 0))
                (return -1))
              (set! (array-ref regs v) r)
              (set! used (bit-or used (shl 1 r)))]
            [(Some (Remat inner))
              (unless
                (match (& inner)
                  [(or (I64 _) (Bool _) (Char _) (Unit) (GlobalAddr _)
                       (Global _))
                    true]
                  [_ false])
                (return -1))
              (set! (array-ref regs v) -2)
              (set! (array-ref remats v) inner)]
            [_ (return -1)])))
      used)))

(define (shift-bounds-for
  [vars : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [raw-blocks : (& ir.CompilerIrBlockList)]) : (__tl_dyn-array i64)
  (let
    [pb : ir.CompilerIrParamBuilder
      (ir.compiler-ir-param-builder-with-capacity params.len)]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid)
          (ir.compiler-ir-param-builder-push!
            (&mut pb)
            (ir.CompilerIrParam.Param "" (ast.AstType.I64) pid))]))
    (bsc.compiler-backend-shift-count-bounds
      vars
      (ir.compiler-ir-param-builder-to-seq pb)
      raw-blocks)))

;; Per-block MIR compaction:
;; 1. Drop redundant self `movl %r, %r` / `movslq %r, %r` when the register is
;;    already zero-extended or sign-extended from 32 bits.
;; 2. Coalesce contiguous ascending zero-stores to the same base register into
;;    16-byte SSE `movups %xmm4` (with one `xorps %xmm4, %xmm4`) or 8-byte
;;    `movq $0` stores when strictly fewer instructions are emitted.
(define (zero-store-ok? [ins : mo.MirInstr]) : bool
  (and
    (= (cast ins.op : i64) mo.mir-op-store-i)
    (= (cast ins.dst : i64) mo.mir-no-reg)
    (if (!= (cast ins.flags : i64) 0)
      (= (mo.mir-unpack-imm ins.imm (cast ins.width : i64)) 0)
      (= ins.imm 0))))

(define (zero-store-disp [ins : mo.MirInstr]) : i64
  (if (!= (cast ins.flags : i64) 0)
    (mo.mir-unpack-disp ins.imm)
    0))

(define (zero-tail-count [bytes : i64]) : i64
  (let
    [n8 : i64 (/ bytes 8)]
    [r8 : i64 (% bytes 8)]
    [n4 : i64 (/ r8 4)]
    [r4 : i64 (% r8 4)]
    [n2 : i64 (/ r4 2)]
    [n1 : i64 (% r4 2)]
    (+ n8 (+ n4 (+ n2 n1)))))

(define (emit-zero-tail!
  [slots : (&mut (__tl_dyn-array mo.MirInstr))]
  [wp : i64]
  [base : i64]
  [off : i64]
  [rem : i64]) : i64
  (let
    [p : i64 wp]
    [cur : i64 off]
    [left : i64 rem]
    (while (> left 0)
      (let
        [w : i64
          (cond [(>= left 8) 8] [(>= left 4) 4] [(>= left 2) 2] [else 1])]
        (set!
          (array-ref slots p)
          (mo.MirInstr
            (cast mo.mir-op-store-i : u8)
            (cast w : u8)
            (cast 0 : u8)
            (cast mo.mir-no-reg : u8)
            (cast base : u8)
            (cast 0 : u8)
            (cast 0 : u8)
            (cast (pick (= cur 0) 0 1) : u8)
            (if (= cur 0)
              0
              (mo.mir-pack-disp-imm cur 0))))
        (+= p 1)
        (+= cur w)
        (-= left w)))
    p))

(define (compact-block! [b : (&mut mo.MirFnBuilder)] [start : i64]) : unit
  (let
    [end : i64 b.instrs.len]
    [wp : i64 start]
    [z32 : i64 0]
    [s32 : i64 0]
    (for [i (it.range start end)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        [w : i64 (cast ins.width : i64)]
        [d : i64 (cast ins.dst : i64)]
        [s1 : i64 (cast ins.src1 : i64)]
        [drop : bool
          (or
            (and
              (= op mo.mir-op-mov-rr)
              (= w 4)
              (= d s1)
              (!= (bit-and z32 (shl 1 d)) 0))
            (and
              (= op mo.mir-op-mov-sx)
              (= w 4)
              (= d s1)
              (!= (bit-and s32 (shl 1 d)) 0)))]
        (unless
          drop
          (when (!= wp i) (set! (array-ref b.instrs.slots wp) ins))
          (+= wp 1)
          (let
            [wr : i64 (mo.mir-instr-written-reg ins)]
            (when
              (and (>= wr 0) (< wr 16))
              (let
                [bit : i64 (shl 1 wr)]
                [nb : i64 (bit-not bit)]
                (set! z32 (bit-and z32 nb))
                (set! s32 (bit-and s32 nb))
                (cond
                  [(and (= op mo.mir-op-mov-rr) (= w 8))
                    (when
                      (!= (bit-and z32 (shl 1 s1)) 0)
                      (set! z32 (bit-or z32 bit)))
                    (when
                      (!= (bit-and s32 (shl 1 s1)) 0)
                      (set! s32 (bit-or s32 bit)))]
                  [(or
                      (and (= op mo.mir-op-mov-rr) (= w 4))
                      (= op mo.mir-op-mov-zx)
                      (and
                        (or (= op mo.mir-op-load) (= op mo.mir-op-load-sym))
                        (= (cast ins.flags : i64) 0)
                        (<= w 4))
                      (and
                        (or
                          (= op mo.mir-op-alu-rr)
                          (= op mo.mir-op-alu-ri)
                          (= op mo.mir-op-alu-rm)
                          (= op mo.mir-op-alu-rm-sym)
                          (= op mo.mir-op-imul-rr)
                          (= op mo.mir-op-imul-ri)
                          (= op mo.mir-op-shift-imm)
                          (= op mo.mir-op-shift-cl))
                        (= w 4)))
                    (set! z32 (bit-or z32 bit))]
                  [(or
                      (= op mo.mir-op-mov-sx)
                      (and
                        (or (= op mo.mir-op-load) (= op mo.mir-op-load-sym))
                        (!= (cast ins.flags : i64) 0)
                        (<= w 4)))
                    (set! s32 (bit-or s32 bit))]
                  [(= op mo.mir-op-mov-ri)
                    (when
                      (and (>= ins.imm 0) (<= ins.imm 0xffffffff))
                      (set! z32 (bit-or z32 bit)))
                    (when (imm32? ins.imm) (set! s32 (bit-or s32 bit)))]
                  [else unit])))))))
    (set! b.instrs.len wp))
  (let
    [end : i64 b.instrs.len]
    [wp : i64 start]
    [i : i64 start]
    [xmm-zero? : bool false]
    (while (< i end)
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        (if (zero-store-ok? ins)
          (let
            [base : i64 (cast ins.src1 : i64)]
            [sdisp : i64 (zero-store-disp ins)]
            [edisp : i64 (+ sdisp (cast ins.width : i64))]
            [j : i64 (+ i 1)]
            (while (< j end)
              (let
                [nxt : mo.MirInstr (array-ref b.instrs.slots j)]
                (if (and
                  (zero-store-ok? nxt)
                  (= (cast nxt.src1 : i64) base)
                  (= (zero-store-disp nxt) edisp))
                  (begin
                    (+= edisp (cast nxt.width : i64))
                    (+= j 1))
                  (break))))
            (let
              [orig : i64 (- j i)]
              [bytes : i64 (- edisp sdisp)]
              [gp-cost : i64 (zero-tail-count bytes)]
              [n16 : i64 (/ bytes 16)]
              [xmm-cost : i64
                (if (>= n16 1)
                  (+
                    (pick xmm-zero? 0 1)
                    (+ n16 (zero-tail-count (% bytes 16))))
                  orig)]
              (cond
                [(and (< xmm-cost orig) (< xmm-cost gp-cost))
                  (unless
                    xmm-zero?
                    (set!
                      (array-ref b.instrs.slots wp)
                      (mo.MirInstr
                        (cast mo.mir-op-xorps-zero : u8)
                        (cast 16 : u8)
                        (cast 0 : u8)
                        (cast 4 : u8)
                        (cast 0 : u8)
                        (cast 0 : u8)
                        (cast 0 : u8)
                        (cast 0 : u8)
                        0))
                    (+= wp 1)
                    (set! xmm-zero? true))
                  (let
                    [cur : i64 sdisp]
                    (for [_ (it.range 0 n16)]
                      (set!
                        (array-ref b.instrs.slots wp)
                        (mo.MirInstr
                          (cast mo.mir-op-store-xmm : u8)
                          (cast 16 : u8)
                          (cast 0 : u8)
                          (cast 0 : u8)
                          (cast base : u8)
                          (cast 4 : u8)
                          (cast 0 : u8)
                          (cast 0 : u8)
                          cur))
                      (+= wp 1)
                      (+= cur 16))
                    (set!
                      wp
                      (emit-zero-tail!
                        (&mut b.instrs.slots)
                        wp
                        base
                        cur
                        (% bytes 16))))]
                [(< gp-cost orig)
                  (set!
                    wp
                    (emit-zero-tail! (&mut b.instrs.slots) wp base sdisp bytes))]
                [else
                  (for [k (it.range i j)]
                    (when
                      (!= wp k)
                      (set!
                        (array-ref b.instrs.slots wp)
                        (array-ref b.instrs.slots k)))
                    (+= wp 1))])
              (set! i j)))
          (begin
            (when (!= wp i) (set! (array-ref b.instrs.slots wp) ins))
            (+= wp 1)
            (+= i 1)))))
    (set! b.instrs.len wp)))

(define (lower-and-commit!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& fn ir.CompilerIrFunction)]
  [sym : (& str)]) : opt64.Option
  (match func
    [(Function _ params ret-ty vars raw-blocks _ _)
      (match raw-blocks
        [(Array seq)
          (let
            [scan : ScanInfo (scan-fn bases vars params seq)]
            [regs : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
            [remats : (__tl_dyn-array ir.CompilerIrValue)
              (__tl_make-array ir.CompilerIrValue vars)]
            (unless scan.ok (return (None)))
            (for [v (it.range 0 vars)]
              (set! (array-ref regs v) -1)
              (set! (array-ref remats v) (ir.CompilerIrValue.Unit)))
            (let
              [used : i64
                (if (bs.compiler-backend-state-scalar-registers-enabled? st)
                  (assign-o2!
                    bases
                    tp.abi
                    st
                    pi
                    func
                    vars
                    (& scan.var-refs)
                    (&mut regs)
                    (&mut remats))
                  (assign-o1! tp.abi params vars (& scan.var-refs) (&mut regs)))]
              (when (< used 0) (return (None)))
              (let
                [free : i64 (bit-and caller-gp-mask (bit-not used))]
                [s1 : i64 (first-free free)]
                [s2 : i64
                  (if (>= s1 0)
                    (first-free (bit-and free (bit-not (shl 1 s1))))
                    -1)]
                [sb : (__tl_dyn-array i64)
                  (if scan.var-shift?
                    (shift-bounds-for vars params raw-blocks)
                    (__tl_make-array i64 0))]
                [b : mo.MirFnBuilder (mo.mir-fn-builder-new)]
                (mo.mir-fn-builder-begin-block! (&mut b))
                (unless
                  (mir-leaf-emit-entry-arg-moves!
                    (&mut b)
                    tp.abi
                    params
                    (& scan.var-refs)
                    (& regs))
                  (return (None)))
                (let
                  [ctx : LeafCtx
                    (LeafCtx
                      bases
                      regs
                      remats
                      scan.var-tys
                      scan.use-counts
                      sb
                      scan.lbl-to-blk
                      (ty-of bases ret-ty true)
                      used
                      s1
                      s2
                      (if (and (> b.instrs.len 0) scan.b0-hit?)
                        1
                        0))]
                  (for [bi (it.range 0 seq.len)]
                    (when
                      (or (> bi 0) (= ctx.boff 1))
                      (mo.mir-fn-builder-begin-block! (&mut b)))
                    (match (& (array-ref seq.slots bi))
                      [(Block _ instrs)
                        (let
                          [blk-start : i64 b.instrs.len]
                          [cur : i64 (+ bi ctx.boff)]
                          [ii : i64 0]
                          (while (< ii instrs.len)
                            (let
                              [nxt : i64
                                (lower-ins! (&mut b) (& ctx) pi instrs ii cur)]
                              (when (< nxt 0) (return (None)))
                              (set! ii nxt)))
                          (compact-block! (&mut b) blk-start))]))
                  (mo.mir-fn-builder-commit!
                    (mo.mir-data-sink-from-address
                      (bs.compiler-backend-state-mir-data-sink-address st))
                    sym
                    (bs.compiler-backend-state-function-sections? st target)
                    (if (bs.compiler-backend-state-loop-align-enabled? st)
                      16
                      1)
                    (& b))
                  (Some
                    (bit-or
                      (bit-and
                        (mo.mir-fn-builder-clobber-gp (& b))
                        caller-gp-mask)
                      (shl
                        (bit-and (mo.mir-fn-builder-clobber-xmm (& b)) 0xffff)
                        16)))))))])]))

(define (mir-leaf-active? [st : bs.CompilerBackendState]) : bool
  (!= (bs.compiler-backend-state-mir-data-sink-address st) 0))

;; Attempt to emit `func` directly into the active `MirObjectUnit` sink.
;; Returns `(Some clobber-gp)` when emitted via typed MIR (bypassing text asm,
;; peephole, and asm reader), or `(None)` to fall back to the legacy pipeline.
(define (mir-try-emit-leaf-function!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& ir.CompilerIrFunction)]
  [scratch-handle : i64]) : opt64.Option
  (let
    [st : bs.CompilerBackendState pi.backend-state]
    (when
      (= (bs.compiler-backend-state-mir-data-sink-address st) 0)
      (return (None)))
    (let
      [tp : bs.CompilerBackendTargetPolicy
        (bs.compiler-backend-state-emission-target-policy st)]
      [name : i64
        (match func
          [(Function n _ _ _ _ _ _) n])]
      [sym : String (bo.compiler-backend-function-symbol-index pi name)]
      (unless (precheck? bases tp st pi func (& sym)) (return (None)))
      (let
        [scratch : arena.Arena
          (unsafe
            (arena.from-raw-handle scratch-handle))]
        (with-escape
          scratch
          (unsafe
            (lower-and-commit! bases target tp st pi func (& sym))))))))