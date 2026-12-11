;; compiler_x64_mir_leaf.tl - Direct IR -> MirFunction -> binary lowering for
;; eligible scalar functions (leaf, framed, spilling, Phi, Alloc/AddrOf, and
;; direct Call/TailCall on Linux ELF64 and Windows COFF64).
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
(import compiler_x64_mir_ipra as x64_ipra)
(import compiler_x64_mir_object as mo)
(import stdlib.arena)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as lmap)
(import stdlib.iterator as it)
(import stdlib.option)
(import (option.option i64) as opt64)
(import stdlib.string as str)
(import stdlib.vector)

;; Caller-saved GP bitmask (Linux SysV & Win64 Internal):
;; rax(0), rcx(1), rdx(2), rsi(6), rdi(7), r8(8), r9(9), r10(10), r11(11).
(define caller-gp-mask : i64
  0x0fc7)

;; Callee-saved GP bitmask (Linux SysV & Win64 Internal): rbx(3), r12..r15.
(define callee-gp-mask : i64
  0xf008)

;; Reg home encoding: >=0 GP reg, -1 dead, -2 Remat, -3 RematLoad, -4 Spill.
(define reg-dead : i64
  -1)
(define reg-remat : i64
  -2)
(define reg-remat-load : i64
  -3)
(define reg-spill : i64
  -4)
(define r-rax : i64
  abi.compiler-reg-id-rax)
(define r-rcx : i64
  abi.compiler-reg-id-rcx)
(define r-rsp : i64
  abi.compiler-reg-id-rsp)
(define r-rbp : i64
  abi.compiler-reg-id-rbp)
(define r-r11 : i64
  abi.compiler-reg-id-r11)
(define no-reg : i64
  mo.mir-no-reg)

(defstruct PhiTramp
  (from-lbl i64)
  (dst-bi i64)
  (mir-blk i64))

(import (vector.vector PhiTramp core) as phi_tramps)

;; Packed scalar type bitfield (`0` = invalid):
;; bits 0..3 = width (0|1|2|4|8), bit 4 = signed (16), bit 5 = unsigned-rel (32),
;; bit 6 = bool (64), bit 7 = unit/never (128).
(defstruct ScanInfo
  (ok bool)
  (var-refs (__tl_dyn-array bool))
  (var-written (__tl_dyn-array bool))
  (use-counts (__tl_dyn-array i64))
  (var-tys (__tl_dyn-array i64))
  (force-stack (__tl_dyn-array bool))
  (addr-words (__tl_dyn-array i64))
  (blk-phi-end (__tl_dyn-array i64))
  (lbl-to-blk lmap.Map)
  (b0-hit? bool)
  (var-shift? bool)
  (has-calls? bool)
  (has-alloc? bool)
  (has-phis? bool)
  (max-out-bytes i64))

(defstruct LeafCtx
  (bases i64)
  (win? bool)
  (regs (__tl_dyn-array i64))
  (slots (__tl_dyn-array i64))
  (remats (__tl_dyn-array ir.CompilerIrValue))
  (remat-loads (__tl_dyn-array i64))
  (tys (__tl_dyn-array i64))
  (uses (__tl_dyn-array i64))
  (sb (__tl_dyn-array i64))
  (blk-phi-end (__tl_dyn-array i64))
  (lbls lmap.Map)
  (ret-ty i64)
  (used i64)
  (s1 i64)
  (s2 i64)
  (boff i64)
  (sub-bytes i64)
  (saved-regs (Array i64 8))
  (saved-cnt i64)
  (in-stack-args i64)
  (has-alloc? bool)
  (ipra-ctx i64)
  (cur-scc i64))

(defstruct ClobberAcc
  (gp i64)
  (xmm i64)
  (fail-closed? bool))

(defstruct MirAddr
  (ok bool)
  (base i64)
  (idx i64)
  (scale i64)
  (disp i64))

(defstruct O2Plan
  (ok bool)
  (blocks ir.CompilerIrBlockList)
  (vars i64)
  (asgn regalloc.CompilerRegAssignmentTable))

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

(define (reg-skip? [r : i64]) : bool
  (or (= r reg-dead) (= r reg-remat) (= r reg-remat-load)))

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

(define (push-reg! [b : (&mut mo.MirFnBuilder)] [r : i64]) : unit
  (mo.mir-fn-builder-push-instr! b mo.mir-op-push-r 8 0 0 r 0 0 0 0))

(define (pop-reg! [b : (&mut mo.MirFnBuilder)] [r : i64]) : unit
  (mo.mir-fn-builder-push-instr! b mo.mir-op-pop-r 8 0 r 0 0 0 0 0))

(define (rsp-load! [b : (&mut mo.MirFnBuilder)] [d : i64] [off : i64]) : unit
  (mem! b mo.mir-op-load 8 d r-rsp no-reg 0 0 off))

(define (rsp-store-r! [b : (&mut mo.MirFnBuilder)] [r : i64] [off : i64]) : unit
  (mem! b mo.mir-op-store-r 8 no-reg r-rsp r 0 0 off))

(define (mem-imm!
  [b : (&mut mo.MirFnBuilder)]
  [op : i64]
  [w : i64]
  [base : i64]
  [idx : i64]
  [sc : i64]
  [disp : i64]
  [imm : i64]) : unit
  (let
    [d : i64 (pick (= op mo.mir-op-cmp-mi) 0 idx)]
    [s2 : i64 (pick (= op mo.mir-op-cmp-mi) idx 0)]
    (if (= disp 0)
      (mem! b op w d base s2 sc 0 imm)
      (mem! b op w d base s2 sc 1 (mo.mir-pack-disp-imm disp imm)))))

(define (rsp-store-i! [b : (&mut mo.MirFnBuilder)] [imm : i64] [off : i64]) : unit
  (mem-imm! b mo.mir-op-store-i 8 r-rsp no-reg 0 off imm))

(define (rsp-cmp-i!
  [b : (&mut mo.MirFnBuilder)]
  [w : i64]
  [disp : i64]
  [imm : i64]) : unit
  (mem-imm! b mo.mir-op-cmp-mi w r-rsp no-reg 0 disp imm))

(define (rsp-sub-i! [b : (&mut mo.MirFnBuilder)] [n : i64]) : unit
  (alu! b mo.mir-op-alu-ri 8 mo.mir-alu-sub r-rsp 0 n))

(define (rsp-touch! [b : (&mut mo.MirFnBuilder)]) : unit
  (mem! b mo.mir-op-test-mi 1 no-reg r-rsp 0 0 0 0))

(define (rsp-alu-rm!
  [b : (&mut mo.MirFnBuilder)]
  [w : i64]
  [ak : i64]
  [dr : i64]
  [disp : i64]) : unit
  (mo.mir-fn-builder-push-instr!
    b
    mo.mir-op-alu-rm
    w
    ak
    dr
    r-rsp
    no-reg
    0
    0
    disp))

(define (rsp-cmp-mr!
  [b : (&mut mo.MirFnBuilder)]
  [w : i64]
  [reg : i64]
  [disp : i64]) : unit
  (mem! b mo.mir-op-cmp-mr w reg r-rsp no-reg 0 0 disp))

(define (mk-ins
  [op : i64]
  [w : i64]
  [d : i64]
  [s1 : i64]
  [s2 : i64]
  [fl : i64]
  [imm : i64]) : mo.MirInstr
  (mo.MirInstr
    (cast op : u8)
    (cast w : u8)
    (cast 0 : u8)
    (cast d : u8)
    (cast s1 : u8)
    (cast s2 : u8)
    (cast 0 : u8)
    (cast fl : u8)
    imm))

(define (ty-of
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [ty : (& ast.AstType)]
  [allow-unit : bool]) : i64
  (match ty
    [(or (Region _ inner) (Invalidate _ inner))
      (let
        [u : ast.AstType (ast.ast-type-segment-bases-get bases inner)]
        (ty-of bases pi (& u) allow-unit))]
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
    [(or (Ptr _) (MutPtr _) (Box _) (CFunc _ _) (Func _ _)) 8]
    [(or (Ref _ inner) (MutRef _ inner))
      (pick (ast.ast-type-segment-bases-fat-referent? bases inner) 0 8)]
    [(or (Unit) (Never)) (pick allow-unit 128 0)]
    [(or (DynArray _) (Array _ _) (Tuple _) (Struct _) (StructArgs _ _) (Enum _)
         (EnumArgs _ _))
      (match (bf.compiler-backend-group-representation-kind bases pi ty)
        [(RegisterGroup _ _) 0]
        [_
          (pick
            (=
              (bf.compiler-backend-abi-memory-size
                bases
                (ast.clone-ast-type ty))
              0)
            8
            0)])]
    [_ 0]))

(define (cty
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [ty : (& ast.AstType)]) : i64
  (ty-of ctx.bases pi ty false))

(define (tok?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [ty : (& ast.AstType)]) : bool
  (!= (ty-of bases pi ty false) 0))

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

(define (mask-w [n : i64] [w : i64]) : i64
  (cond
    [(= w 1) (bit-and n 0xff)]
    [(= w 2) (bit-and n 0xffff)]
    [(= w 4) (bit-and n 0xffffffff)]
    [else n]))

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

;; A faithful copy: an unsupported value (a function reference, a string, an
;; f64) must stay unsupported so `val-ok?` rejects it rather than read as 0.
(define (copy-val [v : (& ir.CompilerIrValue)]) : ir.CompilerIrValue
  (match v
    [(Var id) (ir.CompilerIrValue.Var id)]
    [(I64 n) (ir.CompilerIrValue.I64 n)]
    [(Bool b) (ir.CompilerIrValue.Bool b)]
    [(Char c) (ir.CompilerIrValue.Char c)]
    [(GlobalAddr g) (ir.CompilerIrValue.GlobalAddr g)]
    [(Global g) (ir.CompilerIrValue.Global g)]
    [(Unit) (ir.CompilerIrValue.Unit)]
    [_ (ir.compiler-ir-clone-value v)]))

(define (call-arg-at [args : (& ir.CompilerIrCallArgs)] [i : i64]) : ir.CompilerIrValue
  (match args
    [(One v) (copy-val v)]
    [(Two p)
      (if (= i 0)
        (copy-val (& p.first))
        (copy-val (& p.second)))]
    [(Array vals) (copy-val (& (array-ref vals i)))]
    [(Sret vals _) (copy-val (& (array-ref vals i)))]
    [(Nil) (ir.CompilerIrValue.Unit)]))

(define (call-ok?
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [vars : i64]
  [has-spans? : bool]
  [name : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [ty : (& ast.AstType)]) : bool
  (match args
    [(Sret _ _) (return false)]
    [_ unit])
  (when (= (ty-of bases pi ty true) 0) (return false))
  (let
    [ac : i64 (ir.compiler-ir-call-args-count args)]
    (for [i (it.range 0 ac)]
      (let
        [av : ir.CompilerIrValue (call-arg-at args i)]
        (unless (val-ok? (& av) vars) (return false))))
    (when
      (or
        (bsc.compiler-backend-spmd-varying-return-function? st name)
        (bsc.compiler-backend-spmd-mask-return-function? st name)
        (bsc.compiler-backend-spmd-symbol-prefix?
          st
          name
          "__tl_spmd_ret_uniform_")
        (and
          (bc.compiler-backend-tls-current-arena-call-id? name)
          (not (bo.compiler-backend-index-function-defines? pi name)))
        (and has-spans? (bsc.compiler-backend-stdlib-io-panic-name? st name)))
      (return false))
    (let
      [csym : String (bo.compiler-backend-call-symbol-index name plan pi)]
      [raw : String (bs.compiler-backend-symbol-text-index pi name)]
      [fast-sz : i64 (bc.compiler-backend-fast-alloc-size args)]
      [conv : abi.CompilerCallConvention
        (regalloc.compiler-reg-direct-call-convention name)]
      (when
        (and
          (> fast-sz 0)
          (or
            (cbi.compiler-builtin-backend-tl-alloc-id? name)
            (match ty
              [(MutPtr _) true]
              [_ false]))
          (bo.compiler-backend-plan-provides-id?
            plan
            cbi.compiler-builtin-id-tl-alloc)
          (or
            (str.eq (& csym) "tl_alloc")
            (and
              (= name cbi.compiler-builtin-id-tl-alloc-global)
              (str.eq (& csym) "tl_alloc_global"))))
        (return false))
      (let
        [imem : String
          (if (and tp.windows (bo.compiler-backend-index-c-export? pi name))
            (bo.compiler-backend-index-extern-link-symbol pi name)
            (bc.compiler-backend-inline-memory-call-target raw (& csym)))]
        [zf : String
          (bc.compiler-backend-fixed-zero-fill-asm
            tp.windows
            (bs.compiler-backend-state-optimize-for-size? st)
            conv
            name
            args
            (& csym))]
        (when
          (or
            (bf.compiler-backend-inline-memory-call-name? (& imem))
            (> (str.string-length (& zf)) 0))
          (return false)))
      (let
        [ext-info : i64 (bo.compiler-backend-index-extern-call-info pi name)]
        [fixed-cnt : i64
          (bc.compiler-backend-extern-call-info-fixed-count ext-info)]
        [ptypes : ast.AstTypeList
          (bc.compiler-backend-call-param-types-index name pi)]
        (when
          (bf.compiler-backend-extern-call-info-aggregate-params? ext-info)
          (return false))
        (when
          (or
            (and (>= fixed-cnt 0) (< ac fixed-cnt))
            (and (< fixed-cnt 0) (> ptypes.len 0) (!= ptypes.len ac)))
          (return false))
        (let
          [lim : i64
            (if (>= fixed-cnt 0)
              (if (< fixed-cnt ptypes.len)
                fixed-cnt
                ptypes.len)
              ptypes.len)]
          (for [i (it.range 0 lim)]
            (let
              [pt : ast.AstType
                (ast.ast-type-segment-bases-get
                  bases
                  (array-ref ptypes.slots i))]
              (unless (tok? bases pi (& pt)) (return false)))))
        true))))

(define (instr-ok?
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [vars : i64]
  [ret-unit : bool]
  [has-spans? : bool]
  [last? : bool]
  [ins : (& ir.CompilerIrInstr)]) : bool
  (let
    [is-t : bool
      (match ins
        [(or (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _) (Return _)
             (TailCall _ _ _))
          true]
        [_ false])]
    (when (!= last? is-t) (return false))
    (match ins
      [(Mov d s ty) (and (var-ok? d vars) (val-ok? s vars) (tok? bases pi ty))]
      [(Alloc d _) (var-ok? d vars)]
      [(AddrOf d src sw)
        (let
          [w : i64 (pick (> sw 0) sw 1)]
          (and (var-ok? d vars) (var-ok? src vars) (>= (+ (- src w) 1) 0)))]
      [(Phi d inputs ty)
        (when
          (or (not (var-ok? d vars)) (= (ty-of bases pi ty true) 0))
          (return false))
        (for [k (it.range 0 inputs.len)]
          (unless
            (val-ok? (& (array-ref inputs.slots (+ inputs.start k)).value) vars)
            (return false)))
        true]
      [(Call d name args ty)
        (and
          (var-ok? d vars)
          (call-ok? bases tp st plan pi vars has-spans? name args ty))]
      [(TailCall name args ty)
        (call-ok? bases tp st plan pi vars has-spans? name args ty)]
      [(Store g v ty)
        (and
          (val-ok? v vars)
          (tok? bases pi ty)
          (not (bs.compiler-backend-inline-aggregate-global? st g)))]
      [(BinOp d op l r ty)
        (let
          [t : i64 (ty-of bases pi ty false)]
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
          (tok? bases pi ty)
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
          (tok? bases pi (& sp.ty)))]
      [(Load d p ty) (and (var-ok? d vars) (ptr-ok? p vars) (tok? bases pi ty))]
      [(or (StorePtr p v ty) (StoreOwned p v ty))
        (and (ptr-ok? p vars) (val-ok? v vars) (tok? bases pi ty))]
      [(Gep d base off ety)
        (let
          [esz : i64 (bo.compiler-backend-type-size bases ety)]
          (and
            (var-ok? d vars)
            (> esz 0)
            (ptr-ok? base vars)
            (match off
              [(Var oid) (and (var-ok? oid vars) (>= (scale-shift esz) 0))]
              [(I64 n) (imm32? (* n esz))]
              [_ false])))]
      [(Cast d s fty tty)
        (and
          (var-ok? d vars)
          (tok? bases pi fty)
          (tok? bases pi tty)
          (val-ok? s vars))]
      [(Bitcast d s fty tty)
        (let
          [ft : i64 (ty-of bases pi fty false)]
          [tt : i64 (ty-of bases pi tty false)]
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

;; Framed and calling functions route through MIR at -O1 only. At -O2 the MIR
;; lowering still lacks legacy patterns (rip-relative global operands, push vs
;; frame), so -O2 keeps the frameless C260 leaf scope until a parity change.
(define (framed-mir-enabled? [st : bs.CompilerBackendState]) : bool
  (not
    (or
      (bs.compiler-backend-state-scalar-registers-enabled? st)
      (bs.compiler-backend-state-unoptimized? st))))

;; A scalar, pointer or thin-reference type: the frameless leaf scope.
(define (leaf-ty? [bases : i64] [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (Region _ inner) (Invalidate _ inner))
      (let
        [u : ast.AstType (ast.ast-type-segment-bases-get bases inner)]
        (leaf-ty? bases (& u)))]
    [(or (Box _) (CFunc _ _) (Func _ _) (Never) (DynArray _) (Array _ _)
         (Tuple _) (Struct _) (StructArgs _ _) (Enum _) (EnumArgs _ _))
      false]
    [_ true]))

;; The instructions a frameless leaf lowers: no call, phi, local slot or global
;; store, and a Gep only over a scalar element within a 2^28 element offset.
(define (leaf-instr?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [ins : (& ir.CompilerIrInstr)]) : bool
  (match ins
    [(Mov _ _ ty) (leaf-ty? bases ty)]
    [(BinOp _ _ _ _ ty) (leaf-ty? bases ty)]
    [(UnOp _ _ _ ty) (leaf-ty? bases ty)]
    [(Select sp) (leaf-ty? bases (& sp.ty))]
    [(Load _ _ ty) (leaf-ty? bases ty)]
    [(StorePtr _ _ ty) (leaf-ty? bases ty)]
    [(StoreOwned _ _ ty) (leaf-ty? bases ty)]
    [(Gep _ _ off ety)
      (and
        (leaf-ty? bases ety)
        (>= (scale-shift (ty-w (ty-of bases pi ety false))) 0)
        (match off
          [(I64 n) (and (>= n (- 0 268435456)) (<= n 268435455))]
          [_ true]))]
    [(Cast _ _ fty tty) (and (leaf-ty? bases fty) (leaf-ty? bases tty))]
    [(or (Bitcast _ _ _ _) (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _)
         (Return _))
      true]
    [_ false]))

(define (precheck?
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& fn ir.CompilerIrFunction)]
  [sym : (& str)]
  [has-spans? : bool]
  [framed? : bool]) : bool
  (when
    (or (bs.compiler-backend-state-debug-info? st) tp.shared-object)
    (return false))
  (match func
    [(Function name params ret-ty vars raw-blocks fn-abi cold?)
      (when
        (or
          (< vars 0)
          (and (not framed?) (or cold? (> params.len 6)))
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
        [rt : i64 (ty-of bases pi ret-ty true)]
        [raw : String (bs.compiler-backend-symbol-text-index pi name)]
        (when
          (or
            (= rt 0)
            (str.eq (& raw) "main")
            (crypto-sym? sym (& raw))
            (and (not framed?) (not (leaf-ty? bases ret-ty))))
          (return false))
        (for [p (it.range 0 params.len)]
          (match (& (array-ref params.slots p))
            [(Param _ pty pid)
              (when
                (or
                  (not (tok? bases pi pty))
                  (not (var-ok? pid vars))
                  (and (not framed?) (not (leaf-ty? bases pty))))
                (return false))]))
        (match raw-blocks
          [(Array seq)
            (when (<= seq.len 0) (return false))
            (for [b (it.range 0 seq.len)]
              (match (& (array-ref seq.slots b))
                [(Block _ ins)
                  (when (<= ins.len 0) (return false))
                  (let
                    [seen-non-phi : bool false]
                    (for [i (it.range 0 ins.len)]
                      (match (& (array-ref ins.slots i))
                        [(Phi _ _ _) (when seen-non-phi (return false))]
                        [_ (set! seen-non-phi true)])
                      (unless
                        (and
                          (or
                            framed?
                            (leaf-instr? bases pi (& (array-ref ins.slots i))))
                          (instr-ok?
                            bases
                            tp
                            st
                            plan
                            pi
                            vars
                            (!= (bit-and rt 128) 0)
                            has-spans?
                            (= (+ i 1) ins.len)
                            (& (array-ref ins.slots i))))
                        (return false))))]))
            true]))]))

(define (direct-tail-ok?
  [fa : abi.CompilerRegTargetAbi]
  [pi : bs.CompilerBackendProgramIndex]
  [has-alloc? : bool]
  [in-stack-args : i64]
  [name : i64]
  [ac : i64]) : bool
  (let
    [conv : abi.CompilerCallConvention
      (regalloc.compiler-reg-direct-call-convention name)]
    [fixed-cnt : i64
      (bc.compiler-backend-extern-call-info-fixed-count
        (bo.compiler-backend-index-extern-call-info pi name))]
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fa conv)]
    [tstack : i64 (pick (> ac rcnt) (- ac rcnt) 0)]
    (and
      (not has-alloc?)
      (abi.compiler-abi-internal? conv)
      (< fixed-cnt 0)
      (bo.compiler-backend-index-function-defines? pi name)
      (<= tstack in-stack-args))))

(define (call-out-bytes [fa : abi.CompilerRegTargetAbi] [name : i64] [ac : i64]) : i64
  (let
    [conv : abi.CompilerCallConvention
      (regalloc.compiler-reg-direct-call-convention name)]
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fa conv)]
    [sh : i64 (abi.compiler-abi-outgoing-shadow-space fa conv)]
    [st : i64 (pick (> ac rcnt) (- ac rcnt) 0)]
    (if (or (> st 0) (> sh 0))
      (+ sh (* st 8))
      0)))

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
  [written : (&mut (__tl_dyn-array bool))]
  [tys : (&mut (__tl_dyn-array i64))]
  [id : i64]
  [t : i64]) : bool
  (when (or (not (var-ok? id (array-length tys))) (= t 0)) (return false))
  (set! (array-ref refs id) true)
  (set! (array-ref written id) true)
  (let
    [prev : i64 (array-ref tys id)]
    (if (= prev 0)
      (begin
        (set! (array-ref tys id) t)
        true)
      (= prev t))))

(define (scan-fn
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [pi : bs.CompilerBackendProgramIndex]
  [vars : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [seq : (& fn ir.CompilerIrBlockSeq)]) : ScanInfo
  (let
    [refs : (__tl_dyn-array bool) (__tl_make-array bool vars)]
    [written : (__tl_dyn-array bool) (__tl_make-array bool vars)]
    [uses : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    [tys : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    [fstack : (__tl_dyn-array bool) (__tl_make-array bool vars)]
    [awords : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    [phi-end : (__tl_dyn-array i64) (__tl_make-array i64 seq.len)]
    [lbls : lmap.Map (lmap.with-capacity seq.len)]
    [b0-lbl : i64
      (match (& (array-ref seq.slots 0))
        [(Block l _) l])]
    [b0-hit : bool false]
    [var-sh : bool false]
    [has-calls : bool false]
    [has-alloc : bool false]
    [has-phis : bool false]
    [max-out : i64 0]
    [ok : bool true]
    [in-reg-cnt : i64
      (abi.compiler-abi-gp-arg-register-count tp.abi (Internal))]
    [in-stack : i64
      (pick (> params.len in-reg-cnt) (- params.len in-reg-cnt) 0)]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ pty pid)
          (let
            [t : i64 (ty-of bases pi pty false)]
            (if (or (not (var-ok? pid vars)) (= t 0))
              (set! ok false)
              (set! (array-ref tys pid) t)))]))
    (for [bi (it.range 0 seq.len)]
      (match (& (array-ref seq.slots bi))
        [(Block _ instrs)
          (for [ii (it.range 0 instrs.len)]
            (match (& (array-ref instrs.slots ii))
              [(or (Alloc _ _) (AddrOf _ _ _)) (set! has-alloc true)]
              [_ unit]))]))
    (for [bi (it.range 0 seq.len)]
      (match (& (array-ref seq.slots bi))
        [(Block lbl instrs)
          (lmap.insert-ref! (&mut lbls) lbl bi)
          (let
            [pe : i64 0]
            (for [ii (it.range 0 instrs.len)]
              (match (& (array-ref instrs.slots ii))
                [(Phi d inputs ty)
                  (set! pe (+ ii 1))
                  (set! has-phis true)
                  (for [k (it.range 0 inputs.len)]
                    (mark-val!
                      (&mut refs)
                      (&mut uses)
                      (& (array-ref inputs.slots (+ inputs.start k)).value)))
                  (let
                    [t : i64 (ty-of bases pi ty true)]
                    (if (= (bit-and t 128) 0)
                      (unless
                        (note-def! (&mut refs) (&mut written) (&mut tys) d t)
                        (set! ok false))
                      (set! (array-ref written d) true)))]
                [(Alloc d _)
                  (set! (array-ref fstack d) true)
                  (set! (array-ref refs d) true)
                  (set! (array-ref written d) true)]
                [(AddrOf d src sw)
                  (let
                    [w : i64 (pick (> sw 0) sw 1)]
                    [lo : i64 (+ (- src w) 1)]
                    (if (< lo 0)
                      (set! ok false)
                      (begin
                        (when
                          (> w (array-ref awords src))
                          (set! (array-ref awords src) w))
                        (for [k (it.range lo (+ src 1))]
                          (set! (array-ref fstack k) true)
                          (set! (array-ref refs k) true))))
                    (unless
                      (note-def! (&mut refs) (&mut written) (&mut tys) d 8)
                      (set! ok false)))]
                [(Call d name args ty)
                  (set! has-calls true)
                  (let
                    [ac : i64 (ir.compiler-ir-call-args-count args)]
                    [ob : i64 (call-out-bytes tp.abi name ac)]
                    (when (> ob max-out) (set! max-out ob))
                    (for [k (it.range 0 ac)]
                      (let
                        [av : ir.CompilerIrValue (call-arg-at args k)]
                        (mark-val! (&mut refs) (&mut uses) (& av)))))
                  (let
                    [rt : i64 (ty-of bases pi ty true)]
                    (if (= (bit-and rt 128) 0)
                      (unless
                        (note-def! (&mut refs) (&mut written) (&mut tys) d rt)
                        (set! ok false))
                      (set! (array-ref written d) true)))]
                [(TailCall name args _)
                  (let
                    [ac : i64 (ir.compiler-ir-call-args-count args)]
                    (for [k (it.range 0 ac)]
                      (let
                        [av : ir.CompilerIrValue (call-arg-at args k)]
                        (mark-val! (&mut refs) (&mut uses) (& av))))
                    (unless
                      (direct-tail-ok? tp.abi pi has-alloc in-stack name ac)
                      (set! has-calls true)
                      (let
                        [ob : i64 (call-out-bytes tp.abi name ac)]
                        (when (> ob max-out) (set! max-out ob)))))]
                [(Store _ v _) (mark-val! (&mut refs) (&mut uses) v)]
                [(or (Mov d s ty) (UnOp d _ s ty) (Load d s ty) (Cast d s _ ty)
                     (Bitcast d s _ ty))
                  (mark-val! (&mut refs) (&mut uses) s)
                  (unless
                    (note-def!
                      (&mut refs)
                      (&mut written)
                      (&mut tys)
                      d
                      (ty-of bases pi ty false))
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
                      (&mut written)
                      (&mut tys)
                      d
                      (if (ir.compiler-ir-binop-compare? op)
                        65
                        (ty-of bases pi ty false)))
                    (set! ok false))]
                [(Select sp)
                  (mark-val! (&mut refs) (&mut uses) (& sp.mask))
                  (mark-val! (&mut refs) (&mut uses) (& sp.on-true))
                  (mark-val! (&mut refs) (&mut uses) (& sp.on-false))
                  (unless
                    (note-def!
                      (&mut refs)
                      (&mut written)
                      (&mut tys)
                      sp.dst
                      (ty-of bases pi (& sp.ty) false))
                    (set! ok false))]
                [(or (StorePtr p v _) (StoreOwned p v _))
                  (mark-val! (&mut refs) (&mut uses) p)
                  (mark-val! (&mut refs) (&mut uses) v)]
                [(Gep d base off _)
                  (mark-val! (&mut refs) (&mut uses) base)
                  (mark-val! (&mut refs) (&mut uses) off)
                  (unless
                    (note-def! (&mut refs) (&mut written) (&mut tys) d 8)
                    (set! ok false))]
                [(Jump tl) (when (= tl b0-lbl) (set! b0-hit true))]
                [(or (Branch c tl fl) (TotalEnumBranch c tl fl))
                  (mark-val! (&mut refs) (&mut uses) c)
                  (when (or (= tl b0-lbl) (= fl b0-lbl)) (set! b0-hit true))]
                [(Return (Some v)) (mark-val! (&mut refs) (&mut uses) v)]
                [_ unit]))
            (set! (array-ref phi-end bi) pe))]))
    (ScanInfo
      ok
      refs
      written
      uses
      tys
      fstack
      awords
      phi-end
      lbls
      b0-hit
      var-sh
      has-calls
      has-alloc
      has-phis
      max-out)))

(define (resolve-val [ctx : (& c LeafCtx)] [v : (& c ir.CompilerIrValue)]) : (&
    c
    ir.CompilerIrValue)
  (match v
    [(Var id)
      (if (= (array-ref ctx.regs id) reg-remat)
        (& (array-ref ctx.remats id))
        v)]
    [_ v]))

(define (load-f!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rv : (& ir.CompilerIrValue)]
  [t : i64]
  [d : i64]
  [kfl : i64]) : bool
  (let
    [v : ir.CompilerIrValue
      (match rv
        [(Var id)
          (if (= (array-ref ctx.regs id) reg-remat)
            (copy-val (& (array-ref ctx.remats id)))
            (copy-val rv))]
        [_ (copy-val rv)])]
    (match (& v)
      [(Var id)
        (let
          [sr : i64 (array-ref ctx.regs id)]
          (cond
            [(>= sr 0)
              (when (!= sr d) (rr! b d sr))
              true]
            [(= sr reg-spill)
              (rsp-load! b d (array-ref ctx.slots id))
              true]
            [(= sr reg-remat-load)
              (let
                [sym : String
                  (bo.compiler-backend-global-symbol-index
                    pi
                    (array-ref ctx.remat-loads id))]
                (mov!
                  b
                  mo.mir-op-load-sym
                  8
                  d
                  0
                  0
                  (mo.mir-fn-builder-intern-sym! b (& sym)))
                true)]
            [else false]))]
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
        (match (const-val (& v))
          [(Some raw)
            (mov! b mo.mir-op-mov-ri 8 d 0 kfl (norm-imm raw t))
            true]
          [(None) false])])))

(define (load!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [v : (& ir.CompilerIrValue)]
  [t : i64]
  [d : i64]) : bool
  (load-f! b ctx pi v t d 0))

(define (store-var!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [dst : i64]
  [r : i64]) : bool
  (let
    [dr : i64 (array-ref ctx.regs dst)]
    (cond
      [(>= dr 0)
        (when (!= dr r) (rr! b dr r))
        true]
      [(= dr reg-spill)
        (rsp-store-r! b r (array-ref ctx.slots dst))
        true]
      [(reg-skip? dr) true]
      [else false])))

(define (load-ptr!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rp : (& c ir.CompilerIrValue)]
  [d : i64]) : i64
  (match (resolve-val ctx rp)
    [(Var pid)
      (let
        [pr : i64 (array-ref ctx.regs pid)]
        (cond
          [(>= pr 0) pr]
          [(and (>= d 0) (load! b ctx pi rp 8 d)) d]
          [else -1]))]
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

;; General parallel move emitter for GP registers (`kind=0`) and rsp-relative
;; stack slots (`kind=1`), breaking cycles with free GP scratches. No scratch
;; aliases a destination register of the move set: a completed move or a
;; dropped self-move already holds its final value there.
(define (emit-one-loc-move!
  [b : (&mut mo.MirFnBuilder)]
  [dk : i64]
  [dv : i64]
  [sk : i64]
  [sv : i64]
  [tmp : i64]) : bool
  (cond
    [(and (= dk 0) (= sk 0))
      (when (!= dv sv) (rr! b dv sv))
      true]
    [(and (= dk 0) (= sk 1))
      (rsp-load! b dv sv)
      true]
    [(and (= dk 1) (= sk 0))
      (rsp-store-r! b sv dv)
      true]
    [(and (= dk 1) (= sk 1))
      (when (= dv sv) (return true))
      (when (< tmp 0) (return false))
      (rsp-load! b tmp sv)
      (rsp-store-r! b tmp dv)
      true]
    [else false]))

(define (emit-par-loc-moves!
  [b : (&mut mo.MirFnBuilder)]
  [cnt : i64]
  [dk : (& (__tl_dyn-array i64))]
  [dv : (& (__tl_dyn-array i64))]
  [sk : (&mut (__tl_dyn-array i64))]
  [sv : (& (__tl_dyn-array i64))]
  [free-mask : i64]) : bool
  (let
    [rem : i64 0]
    [fm : i64 free-mask]
    (for [i (it.range 0 cnt)]
      (when
        (= (array-ref dk i) 0)
        (set! fm (bit-and fm (bit-not (shl 1 (array-ref dv i))))))
      (when
        (and
          (= (array-ref dk i) (array-ref sk i))
          (= (array-ref dv i) (array-ref sv i)))
        (set! (array-ref sk i) -1))
      (when (>= (array-ref sk i) 0) (+= rem 1)))
    (while (> rem 0)
      (let
        [busy : i64 0]
        [idx : i64 -1]
        (for [i (it.range 0 cnt)]
          (when
            (>= (array-ref sk i) 0)
            (when
              (= (array-ref sk i) 0)
              (set! busy (bit-or busy (shl 1 (array-ref sv i)))))
            (when
              (= (array-ref dk i) 0)
              (set! busy (bit-or busy (shl 1 (array-ref dv i)))))))
        (for [i (it.range 0 cnt)]
          (when
            (>= (array-ref sk i) 0)
            (let
              [dki : i64 (array-ref dk i)]
              [dvi : i64 (array-ref dv i)]
              [blk : bool false]
              (for [j (it.range 0 cnt)]
                (when
                  (and
                    (>= (array-ref sk j) 0)
                    (= (array-ref sk j) dki)
                    (= (array-ref sv j) dvi))
                  (set! blk true)
                  (break)))
              (unless blk (set! idx i) (break)))))
        (let
          [avail : i64 (bit-and fm (bit-not busy))]
          (if (>= idx 0)
            (begin
              (unless
                (emit-one-loc-move!
                  b
                  (array-ref dk idx)
                  (array-ref dv idx)
                  (array-ref sk idx)
                  (array-ref sv idx)
                  (first-free avail))
                (return false))
              (set! (array-ref sk idx) -1)
              (-= rem 1))
            (let
              [st : i64 -1]
              [tmp : i64 (first-free avail)]
              (for [i (it.range 0 cnt)]
                (when (>= (array-ref sk i) 0) (set! st i) (break)))
              (when (or (< tmp 0) (< st 0)) (return false))
              (let
                [tmp2 : i64 (first-free (bit-and avail (bit-not (shl 1 tmp))))]
                [sk0 : i64 (array-ref sk st)]
                [sv0 : i64 (array-ref sv st)]
                [dk0 : i64 (array-ref dk st)]
                [dv0 : i64 (array-ref dv st)]
                [hk : i64 sk0]
                [hv : i64 sv0]
                (unless (emit-one-loc-move! b 0 tmp sk0 sv0 -1) (return false))
                (while (or (!= hk dk0) (!= hv dv0))
                  (let
                    [f : i64 -1]
                    (for [j (it.range 0 cnt)]
                      (when
                        (and
                          (>= (array-ref sk j) 0)
                          (= (array-ref dk j) hk)
                          (= (array-ref dv j) hv))
                        (set! f j)
                        (break)))
                    (when (< f 0) (return false))
                    (let
                      [nsk : i64 (array-ref sk f)]
                      [nsv : i64 (array-ref sv f)]
                      (unless
                        (emit-one-loc-move! b hk hv nsk nsv tmp2)
                        (return false))
                      (set! (array-ref sk f) -1)
                      (-= rem 1)
                      (set! hk nsk)
                      (set! hv nsv))))
                (unless (emit-one-loc-move! b dk0 dv0 0 tmp -1) (return false))
                (set! (array-ref sk st) -1)
                (-= rem 1)))))))
    true))

;; Emit non-conflicting constant/global/remat values into reg (`dk=0`) or slot (`dk=1`).
(define (emit-val-to-loc!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dk : i64]
  [dv : i64]
  [t : i64]
  [val : ir.CompilerIrValue]
  [scr : i64]) : bool
  (if (= dk 0)
    (load! b ctx pi (& val) t dv)
    (begin
      (match (const-val (& val))
        [(Some raw)
          (let
            [imm : i64 (norm-imm raw t)]
            (when (imm32? imm) (rsp-store-i! b imm dv) (return true)))]
        [(None) unit])
      (when (or (< scr 0) (not (load! b ctx pi (& val) t scr))) (return false))
      (rsp-store-r! b scr dv)
      true)))

(defstruct ParMoves
  (dk (__tl_dyn-array i64))
  (dv (__tl_dyn-array i64))
  (sk (__tl_dyn-array i64))
  (sv (__tl_dyn-array i64))
  (lcnt i64)
  (cdk (__tl_dyn-array i64))
  (cdv (__tl_dyn-array i64))
  (cty (__tl_dyn-array i64))
  (cval (__tl_dyn-array ir.CompilerIrValue))
  (ccnt i64)
  (dst-rm i64))

(define (par-new [cap : i64]) : ParMoves
  (ParMoves
    (__tl_make-array i64 cap)
    (__tl_make-array i64 cap)
    (__tl_make-array i64 cap)
    (__tl_make-array i64 cap)
    0
    (__tl_make-array i64 cap)
    (__tl_make-array i64 cap)
    (__tl_make-array i64 cap)
    (__tl_make-array ir.CompilerIrValue cap)
    0
    0))

(define (par-add-loc!
  [pm : (&mut ParMoves)]
  [dki : i64]
  [dvi : i64]
  [ski : i64]
  [svi : i64]) : unit
  (let
    [n : i64 pm.lcnt]
    (set! (array-ref pm.dk n) dki)
    (set! (array-ref pm.dv n) dvi)
    (set! (array-ref pm.sk n) ski)
    (set! (array-ref pm.sv n) svi)
    (set! pm.lcnt (+ n 1))))

(define (par-add-const!
  [pm : (&mut ParMoves)]
  [dki : i64]
  [dvi : i64]
  [t : i64]
  [v : ir.CompilerIrValue]) : bool
  (let
    [n : i64 pm.ccnt]
    (set! (array-ref pm.cdk n) dki)
    (set! (array-ref pm.cdv n) dvi)
    (set! (array-ref pm.cty n) t)
    (set! (array-ref pm.cval n) v)
    (set! pm.ccnt (+ n 1))
    true))

(define (par-add-val!
  [pm : (&mut ParMoves)]
  [ctx : (& LeafCtx)]
  [dki : i64]
  [dvi : i64]
  [t : i64]
  [rv : (& ir.CompilerIrValue)]) : bool
  (when (= dki 0) (set! pm.dst-rm (bit-or pm.dst-rm (shl 1 dvi))))
  (match rv
    [(Var sid)
      (let
        [sr : i64 (array-ref ctx.regs sid)]
        (cond
          [(or (>= sr 0) (= sr reg-spill))
            (par-add-loc!
              pm
              dki
              dvi
              (pick (>= sr 0) 0 1)
              (if (>= sr 0)
                sr
                (array-ref ctx.slots sid)))
            true]
          [(= sr reg-remat-load)
            (par-add-const! pm dki dvi t (ir.CompilerIrValue.Var sid))]
          [else false]))]
    [_ (par-add-const! pm dki dvi t (copy-val rv))]))

(define (par-flush!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [pm : (&mut ParMoves)]
  [fm : i64]) : bool
  (unless
    (emit-par-loc-moves!
      b
      pm.lcnt
      (& pm.dk)
      (& pm.dv)
      (&mut pm.sk)
      (& pm.sv)
      fm)
    (return false))
  (let
    [cscr : i64 (first-free (bit-and fm (bit-not pm.dst-rm)))]
    (for [k (it.range 0 pm.ccnt)]
      (unless
        (emit-val-to-loc!
          b
          ctx
          pi
          (array-ref pm.cdk k)
          (array-ref pm.cdv k)
          (array-ref pm.cty k)
          (copy-val (& (array-ref pm.cval k)))
          cscr)
        (return false))))
  true)

(define (emit-entry-moves!
  [b : (&mut mo.MirFnBuilder)]
  [fn-abi : abi.CompilerRegTargetAbi]
  [params : (& ir.CompilerIrParamSeq)]
  [var-refs : (& (__tl_dyn-array bool))]
  [var-regs : (& (__tl_dyn-array i64))]
  [var-slots : (& (__tl_dyn-array i64))]
  [in-base : i64]
  [used-mask : i64]) : bool
  (let
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fn-abi (Internal))]
    [pm : ParMoves (par-new params.len)]
    [ldst : i64 0]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid)
          (when
            (array-ref var-refs pid)
            (let
              [dr : i64 (array-ref var-regs pid)]
              (when (reg-skip? dr) (continue))
              (when
                (>= dr 0)
                (when (!= (bit-and ldst (shl 1 dr)) 0) (return false))
                (set! ldst (bit-or ldst (shl 1 dr))))
              (let
                [dki : i64 (pick (>= dr 0) 0 1)]
                [dvi : i64
                  (if (>= dr 0)
                    dr
                    (array-ref var-slots pid))]
                [ski : i64 (pick (< p rcnt) 0 1)]
                [svi : i64
                  (if (< p rcnt)
                    (abi.compiler-abi-gp-arg-register-id fn-abi (Internal) p)
                    (+ in-base (* (- p rcnt) 8)))]
                (when (and (= ski 0) (< svi 0)) (return false))
                (unless
                  (and (= dki ski) (= dvi svi))
                  (par-add-loc! (&mut pm) dki dvi ski svi)))))]))
    (emit-par-loc-moves!
      b
      pm.lcnt
      (& pm.dk)
      (& pm.dv)
      (&mut pm.sk)
      (& pm.sv)
      (bit-and caller-gp-mask (bit-not (bit-or ldst used-mask))))))

(define (emit-epilogue! [b : (&mut mo.MirFnBuilder)] [ctx : (& LeafCtx)]) : unit
  (when
    (> ctx.sub-bytes 0)
    (alu! b mo.mir-op-alu-ri 8 mo.mir-alu-add r-rsp 0 ctx.sub-bytes))
  (let
    [i : i64 (- ctx.saved-cnt 1)]
    (while (>= i 0)
      (pop-reg! b (array-ref ctx.saved-regs i))
      (-= i 1))))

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

(define (ctx-free-mask [ctx : (& LeafCtx)]) : i64
  (bit-or
    (if (>= ctx.s1 0)
      (shl 1 ctx.s1)
      0)
    (bit-or
      (if (>= ctx.s2 0)
        (shl 1 ctx.s2)
        0)
      (bit-and caller-gp-mask (bit-not ctx.used)))))

(define (emit-phi-edge!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [from-lbl : i64]
  [dst-bi : i64]) : bool
  (let
    [pcnt : i64 (array-ref ctx.blk-phi-end dst-bi)]
    (when (<= pcnt 0) (return true))
    (match (& (array-ref seq.slots dst-bi))
      [(Block _ dinstrs)
        (let
          [pm : ParMoves (par-new pcnt)]
          (for [k (it.range 0 pcnt)]
            (match (& (array-ref dinstrs.slots k))
              [(Phi dst inputs ty)
                (let
                  [dr : i64 (array-ref ctx.regs dst)]
                  [t : i64 (ty-of ctx.bases pi ty true)]
                  (when (or (reg-skip? dr) (!= (bit-and t 128) 0)) (continue))
                  (let
                    [found : i64 -1]
                    (for [m (it.range 0 inputs.len)]
                      (when
                        (=
                          (array-ref inputs.slots (+ inputs.start m)).label
                          from-lbl)
                        (set! found m)
                        (break)))
                    (when (< found 0) (return false))
                    (unless
                      (par-add-val!
                        (&mut pm)
                        ctx
                        (pick (>= dr 0) 0 1)
                        (if (>= dr 0)
                          dr
                          (array-ref ctx.slots dst))
                        t
                        (resolve-val
                          ctx
                          (&
                            (array-ref inputs.slots (+ inputs.start found)).value)))
                      (return false))))]
              [_ unit]))
          (par-flush! b ctx pi (&mut pm) (ctx-free-mask ctx)))])))

;; Whether the edge into `dst-bi` needs any move. A coalesced edge emits
;; nothing, so its branch goes straight to the block instead of through a
;; trampoline that would only `jmp` there.
(define (phi-edge-moves?
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [from-lbl : i64]
  [dst-bi : i64]) : bool
  (when (<= (array-ref ctx.blk-phi-end dst-bi) 0) (return false))
  (let
    [probe : mo.MirFnBuilder (mo.mir-fn-builder-new)]
    (or
      (not (emit-phi-edge! (&mut probe) ctx pi seq from-lbl dst-bi))
      (> probe.instrs.len 0))))

(define (emit-phi-br!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [from-lbl : i64]
  [cc : i64]
  [tb : i64]
  [fb : i64]
  [cur : i64]) : bool
  (let
    [mtb : i64 (+ tb ctx.boff)]
    [mfb : i64 (+ fb ctx.boff)]
    [tp? : bool (phi-edge-moves? ctx pi seq from-lbl tb)]
    [fp? : bool (phi-edge-moves? ctx pi seq from-lbl fb)]
    [nxt : i64 (+ cur 1)]
    (cond
      [(and (not tp?) (not fp?))
        (emit-br! b cc mtb mfb cur)
        true]
      [(= tb fb)
        (unless (emit-phi-edge! b ctx pi seq from-lbl tb) (return false))
        (when (!= mtb nxt) (br! b mo.mir-op-jmp 0 mtb))
        true]
      [(and tp? (not fp?) (= mfb nxt))
        (let
          [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl tb tid))
          (br! b mo.mir-op-jcc cc tid)
          true)]
      [(and tp? (not fp?))
        (br! b mo.mir-op-jcc (bit-xor cc 1) mfb)
        (unless (emit-phi-edge! b ctx pi seq from-lbl tb) (return false))
        (when (!= mtb nxt) (br! b mo.mir-op-jmp 0 mtb))
        true]
      [(and (not tp?) fp? (= mtb nxt))
        (let
          [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl fb tid))
          (br! b mo.mir-op-jcc (bit-xor cc 1) tid)
          true)]
      [(and (not tp?) fp?)
        (br! b mo.mir-op-jcc cc mtb)
        (unless (emit-phi-edge! b ctx pi seq from-lbl fb) (return false))
        (when (!= mfb nxt) (br! b mo.mir-op-jmp 0 mfb))
        true]
      [(= mtb nxt)
        (let
          [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl fb tid))
          (br! b mo.mir-op-jcc (bit-xor cc 1) tid)
          (emit-phi-edge! b ctx pi seq from-lbl tb))]
      [else
        (let
          [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl tb tid))
          (br! b mo.mir-op-jcc cc tid)
          (unless (emit-phi-edge! b ctx pi seq from-lbl fb) (return false))
          (when (!= mfb nxt) (br! b mo.mir-op-jmp 0 mfb))
          true)])))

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
        (let
          [rrg : i64 (array-ref ctx.regs rid)]
          (cond
            [(>= rrg 0)
              (cmp! b orr w lr rrg 0)
              cc]
            [(and (= rrg reg-spill) (not bt?))
              (rsp-cmp-mr! b w lr (array-ref ctx.slots rid))
              (swap-cc cc)]
            [else
              (when (or (< scr 0) (not (load! b ctx pi rhs t scr))) (return -1))
              (cmp! b orr w lr scr 0)
              cc]))]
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
    [w : i64 (ty-w t)]
    (when (< cc 0) (return -1))
    (match lhs
      [(Var lid)
        (let
          [lreg : i64 (array-ref ctx.regs lid)]
          (when
            (>= lreg 0)
            (return (emit-cmp-rv! b ctx pi lreg rhs t bt? cc ctx.s1)))
          (when
            (and (= lreg reg-spill) (not bt?))
            (let
              [disp : i64 (array-ref ctx.slots lid)]
              (match rhs
                [(Var rid)
                  (let
                    [rreg : i64 (array-ref ctx.regs rid)]
                    (when (>= rreg 0) (rsp-cmp-mr! b w rreg disp) (return cc)))]
                [_
                  (match (const-val rhs)
                    [(Some raw)
                      (let
                        [imm : i64 (mask-w raw w)]
                        (when
                          (and (or (< w 8) (imm32? imm)) (imm32? disp))
                          (rsp-cmp-i! b w disp imm)
                          (return cc)))]
                    [(None) unit])])))
          (when
            (or (< ctx.s1 0) (not (load! b ctx pi lhs t ctx.s1)))
            (return -1))
          (emit-cmp-rv! b ctx pi ctx.s1 rhs t bt? cc ctx.s2))]
      [_
        (match rhs
          [(Var rid)
            (let
              [rreg : i64 (array-ref ctx.regs rid)]
              (when
                (>= rreg 0)
                (return
                  (emit-cmp-rv!
                    b
                    ctx
                    pi
                    rreg
                    lhs
                    t
                    bt?
                    (if bt?
                      cc
                      (swap-cc cc))
                    ctx.s1))))]
          [_ unit])
        (when (or (< ctx.s1 0) (not (load! b ctx pi lhs t ctx.s1))) (return -1))
        (emit-cmp-rv! b ctx pi ctx.s1 rhs t bt? cc ctx.s2)])))

(define (cmp-op-ty
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [lhs : (& ir.CompilerIrValue)]
  [rhs : (& ir.CompilerIrValue)]
  [ty : (& ast.AstType)]) : i64
  (let
    [dir : i64 (cty ctx pi ty)]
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
  [scr : i64]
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
            [(and (>= rreg 0) (!= ak mo.mir-alu-sub) (= rreg dr))
              (match lhs
                [(Var lid)
                  (let
                    [lreg : i64 (array-ref ctx.regs lid)]
                    (cond
                      [(>= lreg 0)
                        (alu! b orr w cc dr lreg 0)
                        true]
                      [(and (= lreg reg-spill) (not mul?))
                        (rsp-alu-rm! b w ak dr (array-ref ctx.slots lid))
                        true]
                      [else
                        (when
                          (or (< scr 0) (not (load! b ctx pi lhs t scr)))
                          (return false))
                        (alu! b orr w cc dr scr 0)
                        true]))]
                [_ (emit-arith! b ctx pi ak t dr scr rhs lhs)])]
            [(and (>= rreg 0) (= ak mo.mir-alu-sub) (= rreg dr))
              (match lhs
                [(Var lid)
                  (when
                    (= (array-ref ctx.regs lid) dr)
                    (alu! b mo.mir-op-alu-rr w mo.mir-alu-xor dr dr 0)
                    (return true))]
                [_ unit])
              (when (< scr 0) (return false))
              (rr! b scr rreg)
              (unless (load! b ctx pi lhs t dr) (return false))
              (alu! b orr w cc dr scr 0)
              true]
            [(>= rreg 0)
              (when
                (and (= ak mo.mir-alu-add) (= w 8) (!= rreg r-rsp))
                (match lhs
                  [(Var lid)
                    (let
                      [lreg : i64 (array-ref ctx.regs lid)]
                      (when
                        (and (>= lreg 0) (!= lreg dr))
                        (mem! b mo.mir-op-lea-idx 8 dr lreg rreg 0 0 0)
                        (return true)))]
                  [_ unit]))
              (unless (load! b ctx pi lhs t dr) (return false))
              (alu! b orr w cc dr rreg 0)
              true]
            [(and (= rreg reg-spill) (not mul?))
              (unless (load! b ctx pi lhs t dr) (return false))
              (rsp-alu-rm! b w ak dr (array-ref ctx.slots rid))
              true]
            [(and (= rreg reg-remat-load) (not mul?))
              (unless (load! b ctx pi lhs t dr) (return false))
              (let
                [sym : String
                  (bo.compiler-backend-global-symbol-index
                    pi
                    (array-ref ctx.remat-loads rid))]
                (alu!
                  b
                  mo.mir-op-alu-rm-sym
                  w
                  ak
                  dr
                  0
                  (mo.mir-fn-builder-intern-sym! b (& sym)))
                true)]
            [else
              (unless (load! b ctx pi lhs t dr) (return false))
              (when
                (or (< scr 0) (not (load! b ctx pi rhs t scr)))
                (return false))
              (alu! b orr w cc dr scr 0)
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
                          (>= lr 0)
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
                    (let
                      [lr : i64 (array-ref ctx.regs lid)]
                      (when
                        (>= lr 0)
                        (alu! b mo.mir-op-imul-ri w 0 dr lr imm)
                        (return true)))]
                  [_ unit])
                (unless (load! b ctx pi lhs t dr) (return false))
                (alu! b mo.mir-op-imul-ri w 0 dr dr imm)
                (return true))
              (unless
                mul?
                (when
                  (and (= ak mo.mir-alu-and) (= w 8))
                  (cond
                    [(= imm 0xffffffff)
                      (match lhs
                        [(Var lid)
                          (let
                            [lr : i64 (array-ref ctx.regs lid)]
                            (when
                              (>= lr 0)
                              (mov! b mo.mir-op-mov-rr 4 dr lr 0 0)
                              (return true)))]
                        [_ unit])
                      (unless (load! b ctx pi lhs t dr) (return false))
                      (mov! b mo.mir-op-mov-rr 4 dr dr 0 0)
                      (return true)]
                    [(or (= imm 0xff) (= imm 0xffff))
                      (match lhs
                        [(Var lid)
                          (let
                            [lr : i64 (array-ref ctx.regs lid)]
                            (when
                              (>= lr 0)
                              (mov!
                                b
                                mo.mir-op-mov-zx
                                (pick (= imm 0xff) 1 2)
                                dr
                                lr
                                0
                                0)
                              (return true)))]
                        [_ unit])]
                    [(and (> imm 0) (<= imm 0x7fffffff))
                      (unless (load! b ctx pi lhs t dr) (return false))
                      (alu! b mo.mir-op-alu-ri 4 ak dr 0 imm)
                      (return true)]
                    [else unit]))
                (unless (load! b ctx pi lhs t dr) (return false))
                (when (and (= imm 0) (!= ak mo.mir-alu-and)) (return true))
                (when
                  (and
                    (= imm 1)
                    (or (= ak mo.mir-alu-add) (= ak mo.mir-alu-sub)))
                  (alu!
                    b
                    (pick (= ak mo.mir-alu-add) mo.mir-op-inc mo.mir-op-dec)
                    w
                    0
                    dr
                    0
                    0)
                  (return true))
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
                      (alu!
                        b
                        mo.mir-op-alu-rm-sym
                        w
                        ak
                        dr
                        0
                        (mo.mir-fn-builder-intern-sym! b (& sym)))
                      (return true)))]
                [_ unit]))
            (unless mul? (unless (load! b ctx pi lhs t dr) (return false)))])
        (when (and mul? (not (load! b ctx pi lhs t dr))) (return false))
        (when (or (< scr 0) (not (load! b ctx pi rhs t scr))) (return false))
        (alu! b orr w cc dr scr 0)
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
          (unless (load! b ctx pi rhs 8 rcx) (return false))
          (unless (load! b ctx pi lhs t dr) (return false))
          (alu! b mo.mir-op-shift-cl w kind dr 0 0)
          true)]
      [_ false])))

(define (emit-test-var!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [vid : i64]) : bool
  (let
    [r : i64 (array-ref ctx.regs vid)]
    [w : i64 (var-w ctx vid)]
    (cond
      [(>= r 0)
        (cmp! b mo.mir-op-test-rr w r r 0)
        true]
      [(= r reg-spill)
        (rsp-cmp-i! b w (array-ref ctx.slots vid) 0)
        true]
      [else false])))

(define (emit-sel!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dr : i64]
  [scr : i64]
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
        (load!
          b
          ctx
          pi
          (if (!= n 0)
            vt
            vf)
          t
          dr)]
      [(None)
        (match mask
          [(Var mid)
            (let
              [mhome : i64 (array-ref ctx.regs mid)]
              [tr : i64
                (match vt
                  [(Var tid)
                    (let
                      [r : i64 (array-ref ctx.regs tid)]
                      (if (>= r 0)
                        r
                        (if (and (>= scr 0) (load! b ctx pi vt t scr))
                          scr
                          -1)))]
                  [_
                    (if (and (>= scr 0) (load! b ctx pi vt t scr))
                      scr
                      -1)])]
              (when (< tr 0) (return false))
              (if (= dr tr)
                (begin
                  (when
                    (or (< scr 0) (= scr tr) (not (load! b ctx pi vf t scr)))
                    (return false))
                  (unless (emit-test-var! b ctx mid) (return false))
                  (alu! b mo.mir-op-cmovcc 8 5 scr tr 0)
                  (rr! b dr scr)
                  true)
                (begin
                  (if (and (>= mhome 0) (= dr mhome))
                    (begin
                      (unless (emit-test-var! b ctx mid) (return false))
                      (unless (load-f! b ctx pi vf t dr 1) (return false)))
                    (begin
                      (unless (load! b ctx pi vf t dr) (return false))
                      (unless (emit-test-var! b ctx mid) (return false))))
                  (alu! b mo.mir-op-cmovcc 8 5 dr tr 0)
                  true)))]
          [_ false])])))

(define (emit-gep!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dr : i64]
  [scr : i64]
  [rb : (& c ir.CompilerIrValue)]
  [ro : (& c ir.CompilerIrValue)]
  [ety : (& ast.AstType)]) : bool
  (let
    [esz : i64 (bo.compiler-backend-type-size ctx.bases ety)]
    [off : (& c ir.CompilerIrValue) (resolve-val ctx ro)]
    (when (<= esz 0) (return false))
    (match off
      [(I64 n)
        (let
          [disp : i64 (* n esz)]
          [brg : i64 (load-ptr! b ctx pi rb dr)]
          (when (or (not (imm32? disp)) (< brg 0)) (return false))
          (if (= disp 0)
            (when (!= brg dr) (rr! b dr brg))
            (mem! b mo.mir-op-lea-idx 8 dr brg mo.mir-no-reg 0 0 disp))
          true)]
      [(Var oid)
        (let
          [sh : i64 (scale-shift esz)]
          [oreg : i64 (array-ref ctx.regs oid)]
          (when (< sh 0) (return false))
          (if (>= oreg 0)
            (let
              [brg : i64 (load-ptr! b ctx pi rb (pick (= dr oreg) scr dr))]
              (when (< brg 0) (return false))
              (mem! b mo.mir-op-lea-idx 8 dr brg oreg sh 0 0)
              true)
            (let
              [brg : i64 (load-ptr! b ctx pi rb dr)]
              (when
                (or (< brg 0) (< scr 0) (not (load! b ctx pi off 8 scr)))
                (return false))
              (mem! b mo.mir-op-lea-idx 8 dr brg scr sh 0 0)
              true)))]
      [_ false])))

(define (try-gep-addr
  [ctx : (& c LeafCtx)]
  [rb : (& c ir.CompilerIrValue)]
  [ro : (& c ir.CompilerIrValue)]
  [ety : (& ast.AstType)]) : MirAddr
  (let
    [esz : i64 (bo.compiler-backend-type-size ctx.bases ety)]
    (when (<= esz 0) (return (MirAddr false -1 mo.mir-no-reg 0 0)))
    (match (resolve-val ctx rb)
      [(Var bid)
        (let
          [brg : i64 (array-ref ctx.regs bid)]
          (when (< brg 0) (return (MirAddr false -1 mo.mir-no-reg 0 0)))
          (match (resolve-val ctx ro)
            [(I64 n)
              (let
                [disp : i64 (* n esz)]
                (if (imm32? disp)
                  (MirAddr true brg mo.mir-no-reg 0 disp)
                  (MirAddr false -1 mo.mir-no-reg 0 0)))]
            [(Var oid)
              (let
                [sh : i64 (scale-shift esz)]
                [org : i64 (array-ref ctx.regs oid)]
                (if (and (>= sh 0) (>= org 0))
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
    [t : i64 (cty ctx pi ty)]
    [w : i64 (ty-w t)]
    [val : (& c ir.CompilerIrValue) (resolve-val ctx rv)]
    (when (or (= t 0) (< addr.base 0)) (return false))
    (let
      [vscr : i64
        (pick (or (= addr.base ctx.s1) (= addr.idx ctx.s1)) ctx.s2 ctx.s1)]
      (match val
        [(Var vid)
          (let
            [vr : i64 (array-ref ctx.regs vid)]
            (if (>= vr 0)
              (begin
                (mem!
                  b
                  mo.mir-op-store-r
                  w
                  addr.idx
                  addr.base
                  vr
                  addr.scale
                  0
                  addr.disp)
                true)
              (begin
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
                true)))]
        [_
          (match (const-val val)
            [(Some raw)
              (let
                [imm : i64 (mask-w raw w)]
                (when
                  (and (or (< w 8) (imm32? imm)) (imm32? addr.disp))
                  (mem-imm!
                    b
                    mo.mir-op-store-i
                    w
                    addr.base
                    addr.idx
                    addr.scale
                    addr.disp
                    imm)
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

(define (lbl-blk [ctx : (& LeafCtx)] [l : i64]) : i64
  (lmap.lookup-value-or (lmap.get-borrowed (& ctx.lbls) l) -1))

(define (lower-load-from-addr!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [from-lbl : i64]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [load-ii : i64]
  [cur : i64]
  [ldst : i64]
  [lty : (& ast.AstType)]
  [addr : MirAddr]) : i64
  (let
    [lt : i64 (cty ctx pi lty)]
    [ldr : i64 (array-ref ctx.regs ldst)]
    (when (or (= lt 0) (< addr.base 0)) (return -1))
    (when
      (and (= (array-ref ctx.uses ldst) 1) (< (+ load-ii 1) instrs.len))
      (match (& (array-ref instrs.slots (+ load-ii 1)))
        [(Cast cdst csrc fty tty)
          (match (resolve-val ctx csrc)
            [(Var cid)
              (let
                [ft : i64 (cty ctx pi fty)]
                [tt : i64 (cty ctx pi tty)]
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
                [ot : i64 (cmp-op-ty ctx pi lhs rhs bty)]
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
                                (mem-imm!
                                  b
                                  mo.mir-op-cmp-mi
                                  w
                                  addr.base
                                  addr.idx
                                  addr.scale
                                  addr.disp
                                  imm)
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
                                (unless
                                  (emit-phi-br!
                                    b
                                    ctx
                                    pi
                                    seq
                                    tramps
                                    from-lbl
                                    cc
                                    tb
                                    fb
                                    cur)
                                  (return -1))
                                (return (+ load-ii 3))))]
                          [_ unit]))
                      (let
                        [bdr : i64 (array-ref ctx.regs bdst)]
                        [treg : i64 (pick (>= bdr 0) bdr ctx.s1)]
                        (when (< treg 0) (return -1))
                        (alu! b mo.mir-op-setcc 1 cc treg 0 0)
                        (mov! b mo.mir-op-mov-zx 1 treg treg 0 0)
                        (unless (store-var! b ctx bdst treg) (return -1))
                        (return (+ load-ii 2)))))))]
            [else
              (let
                [ak : i64 (alu-kind op)]
                [bt : i64 (cty ctx pi bty)]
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
                      (match (if rhs-hit
                        rl
                        rr)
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
                        [_ unit])))))])]
        [_ unit]))
    (cond
      [(reg-skip? ldr) (+ load-ii 1)]
      [(>= ldr 0)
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
        (+ load-ii 1)]
      [(= ldr reg-spill)
        (when (< ctx.s1 0) (return -1))
        (mem!
          b
          mo.mir-op-load
          (ty-w lt)
          ctx.s1
          addr.base
          addr.idx
          addr.scale
          (ty-s lt)
          addr.disp)
        (rsp-store-r! b ctx.s1 (array-ref ctx.slots ldst))
        (+ load-ii 1)]
      [else -1])))

;; Shared single-use address fusion for `AddrOf` and `Gep` followed by `Load`/`Store`.
(define (try-fuse-addr-consumer!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [from-lbl : i64]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [ii : i64]
  [cur : i64]
  [dst : i64]
  [addr : MirAddr]) : i64
  (when
    (and addr.ok (= (array-ref ctx.uses dst) 1) (< (+ ii 1) instrs.len))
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
                  pi
                  seq
                  tramps
                  from-lbl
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
      [_ unit]))
  -2)

;; `d = add x, c` used only as the index of the next `Gep`, itself fused into
;; its `Load`/`Store`, becomes the displacement `c * size` of that access.
(define (try-fold-add-gep!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [from-lbl : i64]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [ii : i64]
  [cur : i64]
  [dst : i64]
  [op : (& ir.CompilerIrBinOp)]
  [lhs : (& c ir.CompilerIrValue)]
  [rhs : (& c ir.CompilerIrValue)]
  [t : i64]) : i64
  (when
    (or
      (!= (ty-w t) 8)
      (!= (array-ref ctx.uses dst) 1)
      (>= (+ ii 2) instrs.len))
    (return -2))
  (match op
    [(Add) unit]
    [_ (return -2)])
  (let
    [c : i64
      (match (const-val (resolve-val ctx rhs))
        [(Some n) n]
        [(None) (return -2)])]
    [x : ir.CompilerIrValue
      (match (resolve-val ctx lhs)
        [(Var xid) (ir.CompilerIrValue.Var xid)]
        [_ (return -2)])]
    (match (& (array-ref instrs.slots (+ ii 1)))
      [(Gep g base off ety)
        (match (resolve-val ctx off)
          [(Var oid) (when (!= oid dst) (return -2))]
          [_ (return -2)])
        (let
          [addr : MirAddr (try-gep-addr ctx base (& x) ety)]
          [disp : i64 (* c (bo.compiler-backend-type-size ctx.bases ety))]
          (when (or (not addr.ok) (not (imm32? disp))) (return -2))
          (set! addr.disp disp)
          (try-fuse-addr-consumer!
            b
            ctx
            pi
            seq
            tramps
            from-lbl
            instrs
            (+ ii 1)
            cur
            g
            addr))]
      [_ -2])))

(define (emit-cast!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dr : i64]
  [rs : (& c ir.CompilerIrValue)]
  [fty : (& ast.AstType)]
  [tty : (& ast.AstType)]) : bool
  (let
    [ft : i64 (cty ctx pi fty)]
    [tt : i64 (cty ctx pi tty)]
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
                  [(Var sid)
                    (let
                      [sr : i64 (array-ref ctx.regs sid)]
                      (if (>= sr 0)
                        sr
                        (begin
                          (unless (load! b ctx pi src ft dr) (return false))
                          dr)))]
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
            (let
              [sr : i64 (array-ref ctx.regs sid)]
              (if (>= sr 0)
                (begin
                  (extend! b sr dr ft)
                  true)
                (begin
                  (unless (load! b ctx pi src ft dr) (return false))
                  (extend! b dr dr ft)
                  true)))]
          [_ (load! b ctx pi src ft dr)])]
      [else (load! b ctx pi src tt dr)])))

(define (note-callee-ipra!
  [ctx : (& LeafCtx)]
  [clob : (&mut ClobberAcc)]
  [csym : (& str)]) : unit
  (when (str.eq csym "__chkstk") (return unit))
  (let
    [res : i64
      (x64_ipra.mir-ipra-lookup-callee-clobber ctx.ipra-ctx csym ctx.cur-scc)]
    (if (< res 0)
      (set! clob.fail-closed? true)
      (begin
        (set! clob.gp (bit-or clob.gp (bit-and res 65535)))
        (set! clob.xmm (bit-or clob.xmm (bit-and (shr res 16) 65535)))))))

(define (emit-call-args!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [fa : abi.CompilerRegTargetAbi]
  [pi : bs.CompilerBackendProgramIndex]
  [name : i64]
  [args : (& c ir.CompilerIrCallArgs)]
  [ret-ty : (& ast.AstType)]
  [stack-base : i64]
  [tail-direct? : bool]) : bool
  (let
    [conv : abi.CompilerCallConvention
      (regalloc.compiler-reg-direct-call-convention name)]
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fa conv)]
    [ac : i64 (ir.compiler-ir-call-args-count args)]
    [ptypes : ast.AstTypeList
      (bc.compiler-backend-call-param-types-index name pi)]
    [call-clob-gp : i64
      (if tail-direct?
        caller-gp-mask
        (bit-and
          (regalloc.compiler-reg-ipra-call-clobber-packed fa name args ret-ty)
          caller-gp-mask))]
    [pm : ParMoves (par-new ac)]
    (for [i (it.range 0 ac)]
      (let
        [dki : i64 (pick (< i rcnt) 0 1)]
        [dvi : i64
          (if (< i rcnt)
            (abi.compiler-abi-gp-arg-register-id fa conv i)
            (+ stack-base (* (- i rcnt) 8)))]
        [arg-t : i64
          (if (< i ptypes.len)
            (let
              [pt : ast.AstType
                (ast.ast-type-segment-bases-get
                  ctx.bases
                  (array-ref ptypes.slots i))]
              [tt : i64 (ty-of ctx.bases pi (& pt) false)]
              (pick (!= tt 0) tt 24))
            24)]
        [av : ir.CompilerIrValue (call-arg-at args i)]
        (when (and (= dki 0) (< dvi 0)) (return false))
        (unless
          (par-add-val! (&mut pm) ctx dki dvi arg-t (resolve-val ctx (& av)))
          (return false))))
    (unless
      (par-flush! b ctx pi (&mut pm) (bit-or call-clob-gp (ctx-free-mask ctx)))
      (return false))
    (when
      (and
        (>=
          (bc.compiler-backend-extern-call-info-fixed-count
            (bo.compiler-backend-index-extern-call-info pi name))
          0)
        (not ctx.win?))
      (mov! b mo.mir-op-mov-ri 8 r-rax 0 0 0))
    true))

(define (lower-call!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [fa : abi.CompilerRegTargetAbi]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [clob : (&mut ClobberAcc)]
  [dst : i64]
  [name : i64]
  [args : (& c ir.CompilerIrCallArgs)]
  [ty : (& ast.AstType)]
  [tail? : bool]) : bool
  (let
    [ac : i64 (ir.compiler-ir-call-args-count args)]
    [csym : String (bo.compiler-backend-call-symbol-index name plan pi)]
    [sid : i64 (mo.mir-fn-builder-intern-sym! b (& csym))]
    (note-callee-ipra! ctx clob (& csym))
    (when
      (and
        tail?
        (direct-tail-ok? fa pi ctx.has-alloc? ctx.in-stack-args name ac))
      (let
        [in-base : i64 (+ (+ 8 (* ctx.saved-cnt 8)) ctx.sub-bytes)]
        (unless
          (emit-call-args! b ctx fa pi name args ty in-base true)
          (return false))
        (emit-epilogue! b ctx)
        (br! b mo.mir-op-jmp-sym 0 sid)
        (return true)))
    (let
      [conv : abi.CompilerCallConvention
        (regalloc.compiler-reg-direct-call-convention name)]
      [sh : i64 (abi.compiler-abi-outgoing-shadow-space fa conv)]
      [rt : i64 (ty-of ctx.bases pi ty true)]
      [c-ret? : bool
        (bo.compiler-backend-extern-call-info-c-abi?
          (bo.compiler-backend-index-extern-call-info pi name))]
      (unless
        (emit-call-args! b ctx fa pi name args ty sh false)
        (return false))
      (br! b mo.mir-op-call-sym 0 sid)
      (when (and c-ret? (ty-b? rt)) (mov! b mo.mir-op-mov-zx 1 r-rax r-rax 0 0))
      (if tail?
        (begin
          (when
            (and (!= (bit-and rt 128) 0) (= (bit-and ctx.ret-ty 128) 0))
            (mov! b mo.mir-op-mov-ri 8 r-rax 0 0 0))
          (emit-epilogue! b ctx)
          (br! b mo.mir-op-ret 0 0)
          true)
        (if (= (bit-and rt 128) 0)
          (if (reg-skip? (array-ref ctx.regs dst))
            true
            (store-var! b ctx dst r-rax))
          true)))))

(define (ok-next [ok : bool] [ii : i64]) : i64
  (pick ok (+ ii 1) -1))

(define (lower-ins!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [fa : abi.CompilerRegTargetAbi]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [clob : (&mut ClobberAcc)]
  [from-lbl : i64]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [ii : i64]
  [cur : i64]) : i64
  (match (& (array-ref instrs.slots ii))
    [(or (Alloc _ _) (Phi _ _ _)) (+ ii 1)]
    [(AddrOf dst src _)
      (let
        [soff : i64 (array-ref ctx.slots src)]
        [fused : i64
          (try-fuse-addr-consumer!
            b
            ctx
            pi
            seq
            tramps
            from-lbl
            instrs
            ii
            cur
            dst
            (MirAddr true r-rsp no-reg 0 soff))]
        (when (!= fused -2) (return fused))
        (let
          [dr : i64 (array-ref ctx.regs dst)]
          (when (reg-skip? dr) (return (+ ii 1)))
          (let
            [treg : i64 (pick (>= dr 0) dr ctx.s1)]
            (when (< treg 0) (return -1))
            (mem! b mo.mir-op-lea-idx 8 treg r-rsp no-reg 0 0 soff)
            (ok-next (store-var! b ctx dst treg) ii))))]
    [(or (Mov dst src ty) (Bitcast dst src _ ty))
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx pi ty)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (when (= t 0) (return -1))
        (if (>= dr 0)
          (ok-next (load! b ctx pi src t dr) ii)
          (let
            [rv : (& c ir.CompilerIrValue) (resolve-val ctx src)]
            [doff : i64 (array-ref ctx.slots dst)]
            (match rv
              [(Var sid)
                (let
                  [sr : i64 (array-ref ctx.regs sid)]
                  (when (>= sr 0) (rsp-store-r! b sr doff) (return (+ ii 1))))]
              [_
                (match (const-val rv)
                  [(Some raw)
                    (let
                      [imm : i64 (norm-imm raw t)]
                      (when
                        (imm32? imm)
                        (rsp-store-i! b imm doff)
                        (return (+ ii 1))))]
                  [(None) unit])])
            (when
              (or (< ctx.s1 0) (not (load! b ctx pi src t ctx.s1)))
              (return -1))
            (rsp-store-r! b ctx.s1 doff)
            (+ ii 1))))]
    [(Store g val ty)
      (let
        [t : i64 (cty ctx pi ty)]
        [sym : String (bo.compiler-backend-global-symbol-index pi g)]
        [sid : i64 (mo.mir-fn-builder-intern-sym! b (& sym))]
        (when (= t 0) (return -1))
        (let
          [vr : i64
            (match (resolve-val ctx val)
              [(Var vid)
                (let
                  [r : i64 (array-ref ctx.regs vid)]
                  (if (>= r 0)
                    r
                    (if (and (>= ctx.s1 0) (load! b ctx pi val t ctx.s1))
                      ctx.s1
                      -1)))]
              [_
                (if (and (>= ctx.s1 0) (load! b ctx pi val t ctx.s1))
                  ctx.s1
                  -1)])]
          (when (< vr 0) (return -1))
          (mem! b mo.mir-op-store-sym (ty-w t) 0 0 vr 0 0 sid)
          (+ ii 1)))]
    [(Call dst name args ty)
      (ok-next (lower-call! b ctx fa plan pi clob dst name args ty false) ii)]
    [(TailCall name args ty)
      (ok-next (lower-call! b ctx fa plan pi clob -1 name args ty true) ii)]
    [(BinOp dst op lhs rhs ty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx pi ty)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (let
          [fused : i64
            (try-fold-add-gep!
              b
              ctx
              pi
              seq
              tramps
              from-lbl
              instrs
              ii
              cur
              dst
              op
              lhs
              rhs
              t)]
          (when (!= fused -2) (return fused)))
        (cond
          [(ir.compiler-ir-binop-compare? op)
            (let
              [ot : i64 (cmp-op-ty ctx pi lhs rhs ty)]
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
                        (unless
                          (emit-phi-br!
                            b
                            ctx
                            pi
                            seq
                            tramps
                            from-lbl
                            cc
                            tb
                            fb
                            cur)
                          (return -1))
                        (return (+ ii 2))))]
                  [_ unit]))
              (let
                [treg : i64 (pick (>= dr 0) dr ctx.s1)]
                (when (< treg 0) (return -1))
                (alu! b mo.mir-op-setcc 1 cc treg 0 0)
                (mov! b mo.mir-op-mov-zx 1 treg treg 0 0)
                (ok-next (store-var! b ctx dst treg) ii)))]
          [(or
              (ir.compiler-ir-binop-shift? op)
              (match op
                [(Rotr) true]
                [_ false]))
            (let
              [treg : i64
                (if (>= dr 0)
                  dr
                  (if (!= ctx.s1 abi.compiler-reg-id-rcx)
                    ctx.s1
                    ctx.s2))]
              (when (or (< treg 0) (= t 0)) (return -1))
              (unless (emit-shift! b ctx pi op ty t treg lhs rhs) (return -1))
              (ok-next (store-var! b ctx dst treg) ii))]
          [else
            (let
              [ak : i64 (alu-kind op)]
              [treg : i64 (pick (>= dr 0) dr ctx.s1)]
              [iscr : i64 (pick (>= dr 0) ctx.s1 ctx.s2)]
              (when (or (< ak 0) (= t 0) (< treg 0)) (return -1))
              (unless (emit-arith! b ctx pi ak t treg iscr lhs rhs) (return -1))
              (ok-next (store-var! b ctx dst treg) ii))]))]
    [(UnOp dst op src ty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx pi ty)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (let
          [treg : i64 (pick (>= dr 0) dr ctx.s1)]
          (when
            (or (< treg 0) (= t 0) (not (load! b ctx pi src t treg)))
            (return -1))
          (match op
            [(Neg) (alu! b mo.mir-op-neg 8 0 treg 0 0)]
            [(BitNot) (alu! b mo.mir-op-not 8 0 treg 0 0)]
            [(Not) (alu! b mo.mir-op-alu-ri 4 mo.mir-alu-xor treg 0 1)]
            [_ (return -1)])
          (ok-next (store-var! b ctx dst treg) ii)))]
    [(Select sp)
      (let
        [dr : i64 (array-ref ctx.regs sp.dst)]
        [t : i64 (cty ctx pi (& sp.ty))]
        (when (reg-skip? dr) (return (+ ii 1)))
        (let
          [treg : i64 (pick (>= dr 0) dr ctx.s1)]
          [iscr : i64 (pick (>= dr 0) ctx.s1 ctx.s2)]
          (when (or (< treg 0) (= t 0)) (return -1))
          (unless
            (emit-sel!
              b
              ctx
              pi
              treg
              iscr
              t
              (& sp.mask)
              (& sp.on-true)
              (& sp.on-false))
            (return -1))
          (ok-next (store-var! b ctx sp.dst treg) ii)))]
    [(Load dst ptr ty)
      (match (resolve-val ctx ptr)
        [(Var pid)
          (let
            [pr : i64 (array-ref ctx.regs pid)]
            (when
              (>= pr 0)
              (return
                (lower-load-from-addr!
                  b
                  ctx
                  pi
                  seq
                  tramps
                  from-lbl
                  instrs
                  ii
                  cur
                  dst
                  ty
                  (MirAddr true pr no-reg 0 0)))))]
        [_ unit])
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx pi ty)]
        [treg : i64 (pick (>= dr 0) dr ctx.s1)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (let
          [brg : i64
            (if (>= treg 0)
              (load-ptr! b ctx pi ptr treg)
              -1)]
          (when (or (< treg 0) (= t 0) (< brg 0)) (return -1))
          (mem! b mo.mir-op-load (ty-w t) treg brg no-reg 0 (ty-s t) 0)
          (ok-next (store-var! b ctx dst treg) ii)))]
    [(or (StorePtr p v ty) (StoreOwned p v ty))
      (ok-next (emit-store! b ctx pi p v ty) ii)]
    [(Gep dst base off ety)
      (let
        [fused : i64
          (try-fuse-addr-consumer!
            b
            ctx
            pi
            seq
            tramps
            from-lbl
            instrs
            ii
            cur
            dst
            (try-gep-addr ctx base off ety))]
        (when (!= fused -2) (return fused)))
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (let
          [treg : i64 (pick (>= dr 0) dr ctx.s1)]
          [iscr : i64 (pick (>= dr 0) ctx.s1 ctx.s2)]
          (when (< treg 0) (return -1))
          (unless (emit-gep! b ctx pi treg iscr base off ety) (return -1))
          (ok-next (store-var! b ctx dst treg) ii)))]
    [(Cast dst src fty tty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (let
          [treg : i64 (pick (>= dr 0) dr ctx.s1)]
          (when (< treg 0) (return -1))
          (unless (emit-cast! b ctx pi treg src fty tty) (return -1))
          (ok-next (store-var! b ctx dst treg) ii)))]
    [(Jump tl)
      (let
        [tb : i64 (lbl-blk ctx tl)]
        (when (< tb 0) (return -1))
        (unless (emit-phi-edge! b ctx pi seq from-lbl tb) (return -1))
        (emit-br! b 0 (+ tb ctx.boff) (+ tb ctx.boff) cur)
        (+ ii 1))]
    [(or (Branch cond tl fl) (TotalEnumBranch cond tl fl))
      (let
        [tb : i64 (lbl-blk ctx tl)]
        [fb : i64 (lbl-blk ctx fl)]
        [rc : (& c ir.CompilerIrValue) (resolve-val ctx cond)]
        (when (or (< tb 0) (< fb 0)) (return -1))
        (match (const-val rc)
          [(Some n)
            (let
              [ch : i64 (pick (!= n 0) tb fb)]
              (unless (emit-phi-edge! b ctx pi seq from-lbl ch) (return -1))
              (emit-br! b 0 (+ ch ctx.boff) (+ ch ctx.boff) cur)
              (+ ii 1))]
          [(None)
            (match rc
              [(Var cid)
                (unless
                  (emit-test-var! b ctx cid)
                  (when
                    (or (< ctx.s1 0) (not (load! b ctx pi rc 24 ctx.s1)))
                    (return -1))
                  (cmp! b mo.mir-op-test-rr (var-w ctx cid) ctx.s1 ctx.s1 0))
                (ok-next
                  (emit-phi-br! b ctx pi seq tramps from-lbl 5 tb fb cur)
                  ii)]
              [_ -1])]))]
    [(Return mv)
      (when
        (= (bit-and ctx.ret-ty 128) 0)
        (match mv
          [(Some rv)
            (match (resolve-val ctx rv)
              [(Var sid)
                (let
                  [sr : i64 (array-ref ctx.regs sid)]
                  (if (>= sr 0)
                    (extend! b sr r-rax ctx.ret-ty)
                    (begin
                      (unless (load! b ctx pi rv ctx.ret-ty r-rax) (return -1))
                      (extend! b r-rax r-rax ctx.ret-ty))))]
              [_ (unless (load! b ctx pi rv ctx.ret-ty r-rax) (return -1))])]
          [(No) (return -1)]))
      (emit-epilogue! b ctx)
      (br! b mo.mir-op-ret 0 0)
      (+ ii 1)]
    [_ -1]))

(define (assign-o1!
  [fn-abi : abi.CompilerRegTargetAbi]
  [params : (& ir.CompilerIrParamSeq)]
  [vars : i64]
  [scan : (& ScanInfo)]
  [regs : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [used : i64 0]
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fn-abi (Internal))]
    [callee-order : (Array i64 5) (array 3 12 13 14 15)]
    (if scan.has-calls?
      (let
        [cc : i64 0]
        (for [p (it.range 0 params.len)]
          (match (& (array-ref params.slots p))
            [(Param _ _ pid)
              (when
                (and
                  (< cc 5)
                  (array-ref scan.var-refs pid)
                  (not (array-ref scan.force-stack pid))
                  (= (array-ref regs pid) reg-dead))
                (let
                  [r : i64 (array-ref callee-order cc)]
                  (set! (array-ref regs pid) r)
                  (set! used (bit-or used (shl 1 r)))
                  (+= cc 1)))]))
        (for [v (it.range 0 vars)]
          (when
            (and (array-ref scan.var-refs v) (= (array-ref regs v) reg-dead))
            (set! (array-ref regs v) reg-spill)))
        used)
      (let
        [caller-order : (Array i64 9) (array 0 2 10 11 8 9 6 7 1)]
        [non-addr : i64 0]
        (for [v (it.range 0 vars)]
          (when
            (and
              (array-ref scan.var-refs v)
              (not (array-ref scan.force-stack v)))
            (+= non-addr 1)))
        (let
          [small-leaf? : bool
            (and (not scan.has-alloc?) (<= non-addr 8) (<= params.len rcnt))]
          [clim : i64 (pick small-leaf? 8 (pick scan.var-shift? 6 7))]
          [cnt : i64 0]
          [cc : i64 0]
          (for [p (it.range 0 (pick (< params.len rcnt) params.len rcnt))]
            (match (& (array-ref params.slots p))
              [(Param _ _ pid)
                (when
                  (and
                    (< cnt clim)
                    (array-ref scan.var-refs pid)
                    (not (array-ref scan.force-stack pid))
                    (= (array-ref regs pid) reg-dead))
                  (let
                    [ar : i64
                      (abi.compiler-abi-gp-arg-register-id fn-abi (Internal) p)]
                    (when
                      (and
                        (>= ar 0)
                        (!= (bit-and caller-gp-mask (shl 1 ar)) 0)
                        (= (bit-and used (shl 1 ar)) 0)
                        (or
                          (not scan.var-shift?)
                          (!= ar abi.compiler-reg-id-rcx)))
                      (set! (array-ref regs pid) ar)
                      (set! used (bit-or used (shl 1 ar)))
                      (+= cnt 1))))]))
          (for [v (it.range 0 vars)]
            (when
              (and (array-ref scan.var-refs v) (= (array-ref regs v) reg-dead))
              (cond
                [(array-ref scan.force-stack v)
                  (set! (array-ref regs v) reg-spill)]
                [(< cnt clim)
                  (let
                    [r : i64 -1]
                    (for [i (it.range 0 9)]
                      (let
                        [cand : i64 (array-ref caller-order i)]
                        (when
                          (and
                            (= (bit-and used (shl 1 cand)) 0)
                            (or
                              (not scan.var-shift?)
                              (!= cand abi.compiler-reg-id-rcx)))
                          (set! r cand)
                          (break))))
                    (if (>= r 0)
                      (begin
                        (set! (array-ref regs v) r)
                        (set! used (bit-or used (shl 1 r)))
                        (+= cnt 1))
                      (set! (array-ref regs v) reg-spill)))]
                [(and (not small-leaf?) (< cc 5))
                  (let
                    [r : i64 (array-ref callee-order cc)]
                    (set! (array-ref regs v) r)
                    (set! used (bit-or used (shl 1 r)))
                    (+= cc 1))]
                [else (set! (array-ref regs v) reg-spill)])))
          used)))))

(define (plan-o2
  [bases : i64]
  [fn-abi : abi.CompilerRegTargetAbi]
  [st : bs.CompilerBackendState]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& ir.CompilerIrFunction)]) : O2Plan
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
    [sblks : ir.CompilerIrBlockList
      (regalloc.compiler-reg-call-hole-split-blocks (& split))]
    [svars : i64 (regalloc.compiler-reg-call-hole-split-vars (& split))]
    [stys : regalloc.CompilerRegVarTypes
      (regalloc.compiler-reg-call-hole-split-types (& split))]
    [splan : regalloc.CompilerRegPlan
      (regalloc.compiler-reg-call-hole-split-plan split)]
    [cs : regalloc.CompilerRegCallSaveRewrite
      (regalloc.compiler-reg-caller-save-rewrite-blocks
        sblks
        svars
        stys
        (& splan))]
    (match cs
      [(Rewrite out-blks _ out-vars extra-asgn _)
        (O2Plan
          true
          out-blks
          out-vars
          (regalloc.compiler-reg-assignment-table-merge
            extra-asgn
            (regalloc.compiler-reg-plan-assignments (& splan))))])))

(define (assign-o2-from-plan!
  [vars : i64]
  [scan : (& ScanInfo)]
  [asgn : regalloc.CompilerRegAssignmentTable]
  [regs : (&mut (__tl_dyn-array i64))]
  [remats : (&mut (__tl_dyn-array ir.CompilerIrValue))]
  [rloads : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [used : i64 0]
    (for [v (it.range 0 vars)]
      (when
        (array-ref scan.var-refs v)
        (if (array-ref scan.force-stack v)
          (set! (array-ref regs v) reg-spill)
          (match (regalloc.compiler-reg-assignment-table-lookup asgn v)
            [(Some (Register r))
              (when
                (or
                  (< r 0)
                  (>= r 16)
                  (= r abi.compiler-reg-id-rsp)
                  (= r abi.compiler-reg-id-rbp))
                (return -1))
              (set! (array-ref regs v) r)
              (set! used (bit-or used (shl 1 r)))]
            [(Some (Spill _)) (set! (array-ref regs v) reg-spill)]
            [(Some (Remat inner))
              (unless
                (match (& inner)
                  [(or (I64 _) (Bool _) (Char _) (Unit) (GlobalAddr _)
                       (Global _))
                    true]
                  [_ false])
                (return -1))
              (set! (array-ref regs v) reg-remat)
              (set! (array-ref remats v) inner)]
            [(Some (RematLoad gname))
              (set! (array-ref regs v) reg-remat-load)
              (set! (array-ref rloads v) gname)]
            [(No) (set! (array-ref regs v) reg-spill)]
            [_ (return -1)]))))
    used))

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

(define (assign-local-slots!
  [vars : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [in-reg-cnt : i64]
  [scan : (& ScanInfo)]
  [regs : (& (__tl_dyn-array i64))]
  [slots : (&mut (__tl_dyn-array i64))]
  [dparam : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [done : (__tl_dyn-array bool) (__tl_make-array bool vars)]
    [cur-off : i64 0]
    (for [v (it.range 0 vars)]
      (set! (array-ref slots v) -1)
      (set! (array-ref dparam v) -1))
    (for [p (it.range in-reg-cnt params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid)
          (when
            (and
              (= (array-ref regs pid) reg-spill)
              (not (array-ref scan.force-stack pid))
              (not (array-ref scan.var-written pid)))
            (set! (array-ref dparam pid) (- p in-reg-cnt))
            (set! (array-ref done pid) true))]))
    (let
      [in-range : (__tl_dyn-array bool) (__tl_make-array bool vars)]
      (for [v (it.range 0 vars)]
        (let
          [w : i64 (array-ref scan.addr-words v)]
          (when
            (> w 0)
            (for [k (it.range (+ (- v w) 1) (+ v 1))]
              (set! (array-ref in-range k) true)))))
      (let
        [i : i64 0]
        (while (< i vars)
          (if (array-ref in-range i)
            (let
              [lo : i64 i]
              [hi : i64 i]
              (while (and (< (+ hi 1) vars) (array-ref in-range (+ hi 1)))
                (+= hi 1))
              (let
                [w : i64 (+ (- hi lo) 1)]
                (for [k (it.range 0 w)]
                  (let
                    [vid : i64 (- hi k)]
                    (set! (array-ref slots vid) (+ cur-off (* k 8)))
                    (set! (array-ref done vid) true)))
                (+= cur-off (* w 8))
                (set! i (+ hi 1))))
            (+= i 1)))))
    (for [v (it.range 0 vars)]
      (when
        (and (not (array-ref done v)) (= (array-ref regs v) reg-spill))
        (set! (array-ref slots v) cur-off)
        (+= cur-off 8)))
    cur-off))

(define (emit-prologue!
  [b : (&mut mo.MirFnBuilder)]
  [win? : bool]
  [saved-regs : (& (Array i64 8))]
  [saved-cnt : i64]
  [sub-bytes : i64]
  [has-calls? : bool]) : unit
  (for [ci (it.range 0 saved-cnt)]
    (push-reg! b (array-ref saved-regs ci)))
  (cond
    [(<= sub-bytes 0) unit]
    [(and win? (>= sub-bytes 4096))
      (let
        [chk : i64 (mo.mir-fn-builder-intern-sym! b "__chkstk")]
        (mov! b mo.mir-op-mov-ri 8 r-rax 0 0 sub-bytes)
        (br! b mo.mir-op-call-sym 0 chk)
        (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-sub r-rsp r-rax 0))]
    [(and (not win?) (> sub-bytes 4096))
      (let
        [tail : i64 (% sub-bytes 4096)]
        [pages : i64 (- sub-bytes tail)]
        [lblk : i64 b.block-starts.len]
        (mem! b mo.mir-op-lea-idx 8 r-r11 r-rsp no-reg 0 0 (- 0 pages))
        (mo.mir-fn-builder-begin-block! b)
        (rsp-sub-i! b 4096)
        (rsp-touch! b)
        (cmp! b mo.mir-op-cmp-rr 8 r-rsp r-r11 0)
        (br! b mo.mir-op-jcc 5 lblk)
        (mo.mir-fn-builder-begin-block! b)
        (when (> tail 0) (rsp-sub-i! b tail) (rsp-touch! b)))]
    [else (rsp-sub-i! b sub-bytes)])
  (when
    (and win? (or (> saved-cnt 0) (> sub-bytes 0) has-calls?))
    (mo.mir-fn-builder-set-seh! b saved-cnt sub-bytes b.instrs.len)))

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
    (+ n8 (+ n4 (+ (/ r4 2) (% r4 2))))))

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
          (mk-ins
            mo.mir-op-store-i
            w
            no-reg
            base
            0
            (pick (= cur 0) 0 1)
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
          (if (= op mo.mir-op-call-sym)
            (begin
              (set! z32 0)
              (set! s32 0))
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
                            (= op mo.mir-op-shift-cl)
                            (= op mo.mir-op-inc)
                            (= op mo.mir-op-dec))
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
                    [else unit]))))))))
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
                      (mk-ins mo.mir-op-xorps-zero 16 4 0 0 0 0))
                    (+= wp 1)
                    (set! xmm-zero? true))
                  (let
                    [cur : i64 sdisp]
                    (for [_ (it.range 0 n16)]
                      (set!
                        (array-ref b.instrs.slots wp)
                        (mk-ins mo.mir-op-store-xmm 16 0 base 4 0 cur))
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
            (when
              (= (cast ins.op : i64) mo.mir-op-call-sym)
              (set! xmm-zero? false))
            (when (!= wp i) (set! (array-ref b.instrs.slots wp) ins))
            (+= wp 1)
            (+= i 1)))))
    (set! b.instrs.len wp)))

(define (emit-fn-body!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [target : bs.CompilerBackendTarget]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [fa : abi.CompilerRegTargetAbi]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [cold? : bool]
  [sym : (& str)]) : opt64.Option
  (let
    [tramps : phi_tramps.Vec (phi_tramps.new)]
    [clob : ClobberAcc (ClobberAcc 0 0 false)]
    (for [bi (it.range 0 seq.len)]
      (when (> bi 0) (mo.mir-fn-builder-begin-block! b))
      (match (& (array-ref seq.slots bi))
        [(Block blbl instrs)
          (let
            [blk-start : i64 b.instrs.len]
            [cur : i64 (+ bi ctx.boff)]
            [ii : i64 0]
            (while (< ii instrs.len)
              (let
                [nxt : i64
                  (lower-ins!
                    b
                    ctx
                    fa
                    plan
                    pi
                    seq
                    (&mut tramps)
                    (&mut clob)
                    blbl
                    instrs
                    ii
                    cur)]
                (when (< nxt 0) (return (None)))
                (set! ii nxt)))
            (compact-block! b blk-start))]))
    (for [ti (it.range 0 tramps.len)]
      (let
        [tr : PhiTramp (array-ref tramps.slots ti)]
        (mo.mir-fn-builder-begin-block! b)
        (let
          [tstart : i64 b.instrs.len]
          (unless
            (emit-phi-edge! b ctx pi seq tr.from-lbl tr.dst-bi)
            (return (None)))
          (br! b mo.mir-op-jmp 0 (+ tr.dst-bi ctx.boff))
          (compact-block! b tstart))))
    (mo.mir-fn-builder-commit!
      (mo.mir-data-sink-from-address
        (bs.compiler-backend-state-mir-data-sink-address st))
      sym
      (bs.compiler-backend-state-function-sections? st target)
      (if (and (not cold?) (bs.compiler-backend-state-loop-align-enabled? st))
        16
        1)
      b)
    (let
      [tot-gp : i64
        (bit-and
          (bit-or (mo.mir-fn-builder-clobber-gp b) clob.gp)
          caller-gp-mask)]
      [tot-xmm : i64
        (bit-and (bit-or (mo.mir-fn-builder-clobber-xmm b) clob.xmm) 0xffff)]
      (Some
        (bit-or
          (bit-or tot-gp (shl tot-xmm 16))
          (pick clob.fail-closed? (shl 1 32) 0))))))

(define (lower-blocks-and-commit!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [params : (& ir.CompilerIrParamSeq)]
  [ret-ty : (& ast.AstType)]
  [cold? : bool]
  [o2? : bool]
  [o2-asgn : regalloc.CompilerRegAssignmentTable]
  [use-vars : i64]
  [use-blocks : (& blk ir.CompilerIrBlockList)]
  [sym : (& str)]
  [ipra-ctx : i64]
  [cur-scc : i64]
  [framed? : bool]) : opt64.Option
  (match use-blocks
    [(Array seq)
      (when (<= seq.len 0) (return (None)))
      (let
        [scan : ScanInfo (scan-fn bases tp pi use-vars params seq)]
        [regs : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [slots : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [dparam : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [remats : (__tl_dyn-array ir.CompilerIrValue)
          (__tl_make-array ir.CompilerIrValue use-vars)]
        [rloads : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        (unless scan.ok (return (None)))
        (for [v (it.range 0 use-vars)]
          (set! (array-ref regs v) reg-dead)
          (set! (array-ref remats v) (ir.CompilerIrValue.Unit))
          (set! (array-ref rloads v) -1))
        (let
          [used : i64
            (if o2?
              (assign-o2-from-plan!
                use-vars
                (& scan)
                o2-asgn
                (&mut regs)
                (&mut remats)
                (&mut rloads))
              (assign-o1! tp.abi params use-vars (& scan) (&mut regs)))]
          (when (< used 0) (return (None)))
          (let
            [in-reg-cnt : i64
              (abi.compiler-abi-gp-arg-register-count tp.abi (Internal))]
            [in-stack-args : i64
              (pick (> params.len in-reg-cnt) (- params.len in-reg-cnt) 0)]
            [local-bytes : i64
              (assign-local-slots!
                use-vars
                params
                in-reg-cnt
                (& scan)
                (& regs)
                (&mut slots)
                (&mut dparam))]
            [need-scr? : bool
              (or
                (> local-bytes 0)
                scan.has-calls?
                scan.has-phis?
                (> in-stack-args 0))]
            [free-caller : i64 (bit-and caller-gp-mask (bit-not used))]
            [free-callee : i64 (bit-and callee-gp-mask (bit-not used))]
            [s1 : i64 (first-free free-caller)]
            [s2 : i64
              (if (>= s1 0)
                (first-free (bit-and free-caller (bit-not (shl 1 s1))))
                -1)]
            [saved-mask : i64 (bit-and used callee-gp-mask)]
            [saved-regs : (Array i64 8) (array 0 0 0 0 0 0 0 0)]
            [saved-cnt : i64 0]
            (when
              (and (< s1 0) need-scr?)
              (let
                [c1 : i64 (first-free free-callee)]
                (when
                  (>= c1 0)
                  (set! s1 c1)
                  (set! saved-mask (bit-or saved-mask (shl 1 c1)))
                  (set! free-callee (bit-and free-callee (bit-not (shl 1 c1)))))))
            (when
              (and (< s2 0) need-scr?)
              (let
                [c2 : i64 (first-free free-callee)]
                (when
                  (>= c2 0)
                  (set! s2 c2)
                  (set! saved-mask (bit-or saved-mask (shl 1 c2))))))
            (for [ci
              (it.range
                0
                (abi.compiler-abi-callee-saved-gp-register-count
                  tp.abi
                  (Internal)))]
              (let
                [cr : i64
                  (abi.compiler-abi-callee-saved-gp-register-id
                    tp.abi
                    (Internal)
                    ci)]
                (when
                  (!= (bit-and saved-mask (shl 1 cr)) 0)
                  (set! (array-ref saved-regs saved-cnt) cr)
                  (+= saved-cnt 1))))
            (unless
              (or
                framed?
                (frameless?
                  params
                  in-reg-cnt
                  local-bytes
                  saved-cnt
                  (& scan)
                  (& dparam)
                  (& rloads)))
              (return (None)))
            (let
              [red-zone? : bool
                (and
                  (not tp.windows)
                  (not scan.has-calls?)
                  (> local-bytes 0)
                  (<= local-bytes 128))]
              [raw-sub : i64 (+ scan.max-out-bytes local-bytes)]
              [sub-bytes : i64
                (if (and (not scan.has-calls?) (or (= local-bytes 0) red-zone?))
                  0
                  (let
                    [need-mod : i64 (pick (= (% saved-cnt 2) 0) 8 0)]
                    [rem : i64 (% raw-sub 16)]
                    (if (= rem need-mod)
                      raw-sub
                      (+ raw-sub (% (- (+ need-mod 16) rem) 16)))))]
              [in-base : i64 (+ (+ 8 (* saved-cnt 8)) sub-bytes)]
              [loc-bias : i64
                (if red-zone?
                  (- 0 local-bytes)
                  scan.max-out-bytes)]
              [sb : (__tl_dyn-array i64)
                (if scan.var-shift?
                  (shift-bounds-for use-vars params use-blocks)
                  (__tl_make-array i64 0))]
              [b : mo.MirFnBuilder (mo.mir-fn-builder-new)]
              (when (> sub-bytes 2147483640) (return (None)))
              (for [v (it.range 0 use-vars)]
                (if (>= (array-ref dparam v) 0)
                  (set!
                    (array-ref slots v)
                    (+ in-base (* (array-ref dparam v) 8)))
                  (when
                    (>= (array-ref slots v) 0)
                    (set! (array-ref slots v) (+ (array-ref slots v) loc-bias)))))
              (mo.mir-fn-builder-begin-block! (&mut b))
              (emit-prologue!
                (&mut b)
                tp.windows
                (& saved-regs)
                saved-cnt
                sub-bytes
                scan.has-calls?)
              (unless
                (emit-entry-moves!
                  (&mut b)
                  tp.abi
                  params
                  (& scan.var-refs)
                  (& regs)
                  (& slots)
                  in-base
                  used)
                (return (None)))
              (when
                (and
                  scan.b0-hit?
                  (>
                    b.instrs.len
                    (array-ref b.block-starts.slots (- b.block-starts.len 1))))
                (mo.mir-fn-builder-begin-block! (&mut b)))
              (let
                [ctx : LeafCtx
                  (LeafCtx
                    bases
                    tp.windows
                    regs
                    slots
                    remats
                    rloads
                    scan.var-tys
                    scan.use-counts
                    sb
                    scan.blk-phi-end
                    scan.lbl-to-blk
                    (ty-of bases pi ret-ty true)
                    used
                    s1
                    s2
                    (- b.block-starts.len 1)
                    sub-bytes
                    saved-regs
                    saved-cnt
                    in-stack-args
                    scan.has-alloc?
                    ipra-ctx
                    cur-scc)]
                (emit-fn-body!
                  (&mut b)
                  (& ctx)
                  target
                  st
                  plan
                  pi
                  tp.abi
                  seq
                  cold?
                  sym))))))]))

;; The function needs no frame: no call, phi, stack slot, saved register,
;; remat load or referenced stack parameter.
(define (frameless?
  [params : (& ir.CompilerIrParamSeq)]
  [in-reg-cnt : i64]
  [local-bytes : i64]
  [saved-cnt : i64]
  [scan : (& ScanInfo)]
  [dparam : (& (__tl_dyn-array i64))]
  [rloads : (& (__tl_dyn-array i64))]) : bool
  (when
    (or
      (> local-bytes 0)
      (> saved-cnt 0)
      scan.has-calls?
      scan.has-phis?
      scan.has-alloc?)
    (return false))
  (for [v (it.range 0 (array-length dparam))]
    (when
      (or (>= (array-ref dparam v) 0) (>= (array-ref rloads v) 0))
      (return false)))
  (for [p (it.range in-reg-cnt params.len)]
    (match (& (array-ref params.slots p))
      [(Param _ _ pid) (when (array-ref scan.var-refs pid) (return false))]))
  true)

(define (lower-and-commit!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& fn ir.CompilerIrFunction)]
  [sym : (& str)]
  [ipra-ctx : i64]
  [cur-scc : i64]) : opt64.Option
  (match func
    [(Function _ params ret-ty orig-vars orig-blocks _ cold?)
      (if (bs.compiler-backend-state-scalar-registers-enabled? st)
        (let
          [o2p : O2Plan (plan-o2 bases tp.abi st pi func)]
          [framed? : bool (framed-mir-enabled? st)]
          ;; A frameless leaf keeps its own blocks: the plan only splits calls.
          (when (and (not framed?) (!= o2p.vars orig-vars)) (return (None)))
          (lower-blocks-and-commit!
            bases
            target
            tp
            st
            plan
            pi
            params
            ret-ty
            cold?
            true
            o2p.asgn
            o2p.vars
            (if framed?
              (& o2p.blocks)
              orig-blocks)
            sym
            ipra-ctx
            cur-scc
            framed?))
        (lower-blocks-and-commit!
          bases
          target
          tp
          st
          plan
          pi
          params
          ret-ty
          cold?
          false
          (regalloc.compiler-reg-assignment-table-empty)
          orig-vars
          orig-blocks
          sym
          ipra-ctx
          cur-scc
          (framed-mir-enabled? st)))]))

(define (mir-leaf-active? [st : bs.CompilerBackendState]) : bool
  (!= (bs.compiler-backend-state-mir-data-sink-address st) 0))

;; Attempt to emit `func` directly into the active `MirObjectUnit` sink.
;; Returns `(Some packed-clobber)` (bits 0..15 GP, 16..31 XMM, 32 fail-closed),
;; or `(None)` to fall back to the legacy pipeline.
(define (mir-try-emit-leaf-function!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& ir.CompilerIrFunction)]
  [scratch-handle : i64]
  [ipra-ctx : i64]
  [cur-scc : i64]
  [has-spans? : bool]) : opt64.Option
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
      (unless
        (precheck?
          bases
          tp
          st
          plan
          pi
          func
          (& sym)
          has-spans?
          (framed-mir-enabled? st))
        (return (None)))
      (let
        [scratch : arena.Arena
          (unsafe
            (arena.from-raw-handle scratch-handle))]
        (with-escape
          scratch
          (unsafe
            (lower-and-commit!
              bases
              target
              tp
              st
              plan
              pi
              func
              (& sym)
              ipra-ctx
              cur-scc)))))))