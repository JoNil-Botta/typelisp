;; compiler_x64_mir_leaf.tl - Direct IR -> MirFunction -> binary lowering for
;; eligible scalar functions (leaf, framed, spilling, Phi, Alloc/AddrOf, and
;; direct Call/TailCall on Linux ELF64 and Windows COFF64).
(import compiler_abi as abi)
(import compiler_ast_types as ast)
(import compiler_backend_calls as bc)
(import compiler_backend_div_magic as be_div)
(import compiler_backend_operands as bo)
(import compiler_backend_program_facts as bf)
(import compiler_backend_scalar as bsc)
(import compiler_backend_state as bs)
(import compiler_builtin_ids as cbi)
(import compiler_intern as ci)
(import compiler_ir_types as ir)
(import compiler_regalloc as regalloc)
(import compiler_str_cat as str_cat)
(import compiler_tli_types as tli)
(import compiler_x64_mir_debug as mir_dbg)
(import compiler_x64_mir_ipra as x64_ipra)
(import compiler_x64_mir_object as mo)
(import stdlib.arena)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as lmap)
(import (hashmap.hashmap String i64) as thunk_map)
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

;; %rax and %rdx, fixed by div/mul.
(define ar-div-mask : i64
  5)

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

;; A tail block after the body: a Phi edge (`abort?` false) or a cold abort
;; stub for instruction `dst-bi` of block `from-lbl` (`abort?` true).
(defstruct PhiTramp
  (from-lbl i64)
  (dst-bi i64)
  (mir-blk i64)
  (abort? bool)
  (aux i64))

(import (vector.vector PhiTramp core) as phi_tramps)
(import (vector.vector i64 core) as tail_ends)

;; Packed scalar type bitfield (`0` = invalid):
;; bits 0..3 = width (0|1|2|4|8), bit 4 = signed (16), bit 5 = unsigned-rel (32),
;; bit 6 = bool (64), bit 7 = unit/never (128), bit 8 = two-GP-word group (256).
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
  (max-out-bytes i64)
  (var-div? bool)
  (ppos (__tl_dyn-array i64))
  (in-words i64))

(defstruct LeafCtx
  (bases i64)
  (win? bool)
  (regs (__tl_dyn-array i64))
  (regs1 (__tl_dyn-array i64))
  (slots (__tl_dyn-array i64))
  (remats (__tl_dyn-array ir.CompilerIrValue))
  (remats1 (__tl_dyn-array ir.CompilerIrValue))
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
  (cur-scc i64)
  (sites lmap.Map)
  (fsec? bool)
  (fname i64)
  (compact? bool)
  (framed? bool)
  (daddr (__tl_dyn-array MirAddr))
  (calls? bool)
  (pad-terminal? bool)
  ;; Block layout: IR block `bi` is MIR block `pos[bi] + boff`, and `order`
  ;; is the inverse.
  (pos (__tl_dyn-array i64))
  (order (__tl_dyn-array i64))
  ;; -O2 framed lowering (parameter-copy slot coalescing).
  (o2? bool)
  ;; Linux --debug: `saved-regs[0]` is %rbp, the frame chain.
  (fp? bool))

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
  (asgn regalloc.CompilerRegAssignmentTable)
  ;; A cold function: an unused %rbp anchors its frame.
  (anchor? bool))

;; Two-word group (`String`, slice refs, 16-B all-GP register groups): word0 at
;; the home's low slot / first register, word1 at +8 / second register.
(define grp-t : i64
  264)

(define (grp? [t : i64]) : bool
  (!= (bit-and t 256) 0))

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

(define (gp-home-ok? [r : i64]) : bool
  (and (>= r 0) (< r 16) (!= r r-rsp)))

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
    (if (and (= disp 0) (!= base mo.mir-rip-reg))
      (mem! b op w d base s2 sc 0 imm)
      (mem! b op w d base s2 sc 1 (pack-addr-imm base disp imm)))))

;; A packed disp/imm operand; a rip base packs its symbol (offset 0).
(define (pack-addr-imm [base : i64] [disp : i64] [imm : i64]) : i64
  (mo.mir-pack-disp-imm
    (pick (= base mo.mir-rip-reg) (mo.mir-rip-sym disp) disp)
    imm))

;; Whether `disp` fits a packed disp/imm operand of `base`.
(define (packed-disp-ok? [base : i64] [disp : i64]) : bool
  (if (= base mo.mir-rip-reg)
    (= (mo.mir-rip-off disp) 0)
    (imm32? disp)))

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
      (pick (ast.ast-type-segment-bases-fat-referent? bases inner) grp-t 8)]
    [(String) grp-t]
    [(or (Unit) (Never)) (pick allow-unit 128 0)]
    [(or (DynArray _) (Array _ _) (Tuple _) (Struct _) (StructArgs _ _) (Enum _)
         (EnumArgs _ _))
      (match (bf.compiler-backend-group-representation-kind bases pi ty)
        [(RegisterGroup cnt mask) (pick (and (= cnt 2) (= mask 0)) grp-t 0)]
        [_
          (pick
            (= (bf.compiler-backend-abi-memory-size bases (deref ty)) 0)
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
  (let
    [t : i64 (ty-of bases pi ty false)]
    (and (!= t 0) (not (grp? t)))))

;; Scalar, or a 16-byte group (the only group size Load/StorePtr move).
(define (gtok?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [ty : (& ast.AstType)]) : bool
  (let
    [t : i64 (ty-of bases pi ty false)]
    (and
      (!= t 0)
      (or (not (grp? t)) (= (bo.compiler-backend-type-size bases ty) 16)))))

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

;; `val-ok?` plus literal and function descriptor addresses (`leaq
;; label(%rip)`), for operands that reach `load!` directly (moves, Pack words,
;; call args, stores, Phi, Return).
(define (sval-ok? [v : (& ir.CompilerIrValue)] [vars : i64]) : bool
  (match v
    [(or (StrDesc _) (String _) (Bytes _) (Function _)) true]
    [_ (val-ok? v vars)]))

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

(define (last-free [mask : i64]) : i64
  (let
    [r : i64 15]
    (while (and (>= r 0) (= (bit-and mask (shl 1 r)) 0))
      (-= r 1))
    r))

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
    [_ (deref v)]))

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

;; Place one argument of one GP word, or two for a group, at `cur` =
;; [register index, stack slot] as the legacy bank walk
;; (`compiler-backend-abi-bank-step!`) does. Returns the first word's code: code
;; c < rcnt is argument register c, c >= rcnt stack slot c - rcnt; a group's
;; second word is code + 1. SysV moves a group that does not fit wholly onto the
;; stack (later scalars still take the free registers); Win64 positions split it
;; between the last register and the first stack slot.
(define (word-step!
  [sysv? : bool]
  [rcnt : i64]
  [g : bool]
  [cur : (&mut cur (Array i64 2))]) : i64
  (let
    [r : i64 (array-ref cur 0)]
    [s : i64 (array-ref cur 1)]
    [n : i64 (pick g 2 1)]
    (cond
      [(<= (+ r n) rcnt)
        (set! (array-ref cur 0) (+ r n))
        r]
      [(and (not sysv?) (< r rcnt))
        (set! (array-ref cur 0) rcnt)
        (set! (array-ref cur 1) (+ s 1))
        r]
      [else
        (set! (array-ref cur 1) (+ s n))
        (+ rcnt s)])))

;; Word count whose excess over `rcnt` is the stack slot count.
(define (step-words [rcnt : i64] [cur : (& cur (Array i64 2))]) : i64
  (if (> (array-ref cur 1) 0)
    (+ rcnt (array-ref cur 1))
    (array-ref cur 0)))

;; Word code (see `word-step!`) of each direct-call arg into `pos` (when long
;; enough). Returns the word count (stack slots = excess over the register
;; count).
(define (call-words
  [bases : i64]
  [fa : abi.CompilerRegTargetAbi]
  [pi : bs.CompilerBackendProgramIndex]
  [name : i64]
  [ac : i64]
  [pos : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [conv : abi.CompilerCallConvention
      (regalloc.compiler-reg-direct-call-convention name)]
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fa conv)]
    [sysv? : bool (abi.compiler-abi-aggregate-eightbyte-classes? fa conv)]
    [ptypes : ast.AstTypeList
      (bc.compiler-backend-call-param-types-index name pi)]
    [cur : (Array i64 2) (array 0 0)]
    (for [i (it.range 0 ac)]
      (let
        [g : bool
          (and
            (< i ptypes.len)
            (grp?
              (ty-of
                bases
                pi
                (&
                  (ast.ast-type-segment-bases-get
                    bases
                    (array-ref ptypes.slots i)))
                false)))]
        [c : i64 (word-step! sysv? rcnt g (&mut cur))]
        (when (< i (array-length pos)) (set! (array-ref pos i) c))))
    (step-words rcnt (& cur))))

;; The byte size legacy's fast-alloc path serves for this call (the bump
;; stub, or its inline form in a loop block), or 0 for an ordinary call.
(define (fast-alloc-size
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [name : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [ty : (& ast.AstType)]) : i64
  (let
    [fast-sz : i64 (bc.compiler-backend-fast-alloc-size args)]
    (if (and
      (> fast-sz 0)
      (or
        (cbi.compiler-builtin-backend-tl-alloc-id? name)
        (match ty
          [(MutPtr _) true]
          [_ false]))
      (bo.compiler-backend-plan-provides-id?
        plan
        cbi.compiler-builtin-id-tl-alloc)
      (let
        [csym : String (bo.compiler-backend-call-symbol-index name plan pi)]
        (or
          (str.eq (& csym) "tl_alloc")
          (and
            (= name cbi.compiler-builtin-id-tl-alloc-global)
            (str.eq (& csym) "tl_alloc_global")))))
      fast-sz
      0)))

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
  [ty : (& ast.AstType)]
  [tail? : bool]) : bool
  (let
    [rt : i64 (ty-of bases pi ty true)]
    [ac : i64 (ir.compiler-ir-call-args-count args)]
    (when
      (or
        (= rt 0)
        (and
          (grp? rt)
          (not
            (abi.compiler-abi-internal?
              (regalloc.compiler-reg-direct-call-convention name)))))
      (return false))
    (for [i (it.range 0 ac)]
      (let
        [av : ir.CompilerIrValue (call-arg-at args i)]
        (unless (sval-ok? (& av) vars) (return false))))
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
    ;; A fixed-size `tl_alloc` calls its bump stub (`lower-fast-alloc!`); the
    ;; global-arena CAS and tail forms stay legacy.
    (when
      (> (fast-alloc-size plan pi name args ty) 0)
      (return
        (and (not tail?) (!= name cbi.compiler-builtin-id-tl-alloc-global))))
    (let
      [csym : String (bo.compiler-backend-call-symbol-index name plan pi)]
      [raw : String (bs.compiler-backend-symbol-text-index pi name)]
      [conv : abi.CompilerCallConvention
        (regalloc.compiler-reg-direct-call-convention name)]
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
              (when (= (ty-of bases pi (& pt) false) 0) (return false)))))
        true))))

(define (instr-ok?
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [vars : i64]
  [has-spans? : bool]
  [ins : (& ir.CompilerIrInstr)]) : bool
  ;; `instr-shape-ok?` already accepted the kind, operator and placement.
  (match ins
    [(Mov d s ty)
      (and (var-ok? d vars) (sval-ok? s vars) (!= (ty-of bases pi ty false) 0))]
    [(Pack d ws _)
      (and
        (var-ok? d vars)
        (= ws.len 2)
        (sval-ok? (& (array-ref ws.slots 0)) vars)
        (sval-ok? (& (array-ref ws.slots 1)) vars))]
    [(Word d src idx ty)
      (and
        (var-ok? d vars)
        (or (= idx 0) (= idx 1))
        (tok? bases pi ty)
        (match src
          [(Var sid) (var-ok? sid vars)]
          [_ false]))]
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
          (sval-ok? (& (array-ref inputs.slots (+ inputs.start k)).value) vars)
          (return false)))
      true]
    [(Call d name args ty)
      (and
        (var-ok? d vars)
        (call-ok? bases tp st plan pi vars has-spans? name args ty false))]
    [(TailCall name args ty)
      (call-ok? bases tp st plan pi vars has-spans? name args ty true)]
    [(Store g v ty)
      (and
        (sval-ok? v vars)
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
          (not (grp? t))
          (match op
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
      (and (var-ok? d vars) (val-ok? s vars) (tok? bases pi ty))]
    [(Select sp)
      (and
        (var-ok? sp.dst vars)
        (val-ok? (& sp.mask) vars)
        (val-ok? (& sp.on-true) vars)
        (val-ok? (& sp.on-false) vars)
        (tok? bases pi (& sp.ty)))]
    [(Load d p ty) (and (var-ok? d vars) (ptr-ok? p vars) (gtok? bases pi ty))]
    [(or (StorePtr p v ty) (StoreOwned p v ty))
      (and (ptr-ok? p vars) (sval-ok? v vars) (gtok? bases pi ty))]
    [(Gep d base off ety)
      (let
        [esz : i64 (bo.compiler-backend-type-size bases ety)]
        (and
          (var-ok? d vars)
          (> esz 0)
          (ptr-ok? base vars)
          (match off
            [(Var oid) (and (var-ok? oid vars) (gep-stride-ok? esz))]
            [(Global _) (gep-stride-ok? esz)]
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
    [(BoundsCheck i l _) (and (val-ok? i vars) (val-ok? l vars))]
    [(CopyBytes d s n) (and (ptr-ok? d vars) (ptr-ok? s vars) (<= n 1024))]
    [(or (Switch i _ _ _) (TotalEnumSwitch i _ _ _ _)) (val-ok? i vars)]
    [(Jump _) true]
    [(or (Branch c _ _) (TotalEnumBranch c _ _)) (val-ok? c vars)]
    [(Return mv)
      (match mv
        [(No) true]
        [(Some v) (sval-ok? v vars)])]
    [_ false]))

;; A variable Gep index scales by SIB (1, 2, 4, 8) or, for a wider power of
;; two (16-byte String elements), by a `shlq` of a staged index copy.
(define (gep-stride-ok? [esz : i64]) : bool
  (or
    (>= (scale-shift esz) 0)
    (match (bsc.compiler-backend-power-of-two-shift esz)
      [(Some k) (< k 32)]
      [(None) false])))

;; Size mode retains the frameless scope.
(define (framed-mir-enabled? [st : bs.CompilerBackendState]) : bool
  (not
    (or
      (bs.compiler-backend-state-optimize-for-size? st)
      (bs.compiler-backend-state-unoptimized? st))))

;; A scalar, pointer or thin-reference type: the frameless leaf scope.
(define (leaf-ty? [bases : i64] [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (Region _ inner) (Invalidate _ inner))
      (let
        [u : ast.AstType (ast.ast-type-segment-bases-get bases inner)]
        (leaf-ty? bases (& u)))]
    [(or (Box _) (CFunc _ _) (Func _ _) (Never) (DynArray _) (Array _ _)
         (Tuple _) (Struct _) (StructArgs _ _) (Enum _) (EnumArgs _ _) (String))
      false]
    ;; Two-word groups (fat refs) are framed-MIR only.
    [(or (Ref _ inner) (MutRef _ inner))
      (not (ast.ast-type-segment-bases-fat-referent? bases inner))]
    [_ true]))

;; Literal and function descriptor addresses are framed-MIR operands only.
(define (lit-val? [v : (& ir.CompilerIrValue)]) : bool
  (match v
    [(or (StrDesc _) (String _) (Bytes _) (Function _)) true]
    [_ false]))

;; The instructions a frameless leaf lowers: no call, phi, local slot or global
;; store, and a Gep only over a scalar element within a 2^28 element offset.
(define (leaf-instr?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [ins : (& ir.CompilerIrInstr)]) : bool
  (match ins
    [(Mov _ s ty) (and (leaf-ty? bases ty) (not (lit-val? s)))]
    [(BinOp _ op _ _ ty) (and (leaf-ty? bases ty) (= (divmod-kind op) 0))]
    [(UnOp _ _ _ ty) (leaf-ty? bases ty)]
    [(Select sp) (leaf-ty? bases (& sp.ty))]
    [(Load _ _ ty) (leaf-ty? bases ty)]
    [(or (StorePtr _ v ty) (StoreOwned _ v ty))
      (and (leaf-ty? bases ty) (not (lit-val? v)))]
    [(Gep _ _ off ety)
      (and
        (leaf-ty? bases ety)
        (>= (scale-shift (ty-w (ty-of bases pi ety false))) 0)
        (match off
          [(I64 n) (and (>= n (- 0 268435456)) (<= n 268435455))]
          [_ true]))]
    [(Cast _ _ fty tty) (and (leaf-ty? bases fty) (leaf-ty? bases tty))]
    [(Return (Some v)) (not (lit-val? v))]
    [(or (Bitcast _ _ _ _) (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _)
         (Return _))
      true]
    [_ false]))

;; The opcode-kind half of `instr-ok?`: terminator placement and the kinds and
;; operators MIR lowers, with no type, value or call check. Most rejected
;; functions fail here, before any `instr-ok?` work.
(define (instr-shape-ok?
  [ret-unit : bool]
  [last? : bool]
  [ins : (& ir.CompilerIrInstr)]) : bool
  (match ins
    [(or (Jump _) (Branch _ _ _) (TotalEnumBranch _ _ _) (TailCall _ _ _)
         (Switch _ _ _ _) (TotalEnumSwitch _ _ _ _ _))
      last?]
    [(Return mv)
      (and
        last?
        (match mv
          [(No) ret-unit]
          [(Some _) true]))]
    ;; A `never` call may end its block: nothing follows a noreturn callee.
    [(Call _ _ _ ty)
      (or
        (not last?)
        (match ty
          [(Never) true]
          [_ false]))]
    [(or (Mov _ _ _) (Pack _ _ _) (Word _ _ _ _) (Alloc _ _) (AddrOf _ _ _)
         (Phi _ _ _) (Store _ _ _) (Load _ _ _) (StorePtr _ _ _)
         (StoreOwned _ _ _) (Gep _ _ _ _) (Cast _ _ _ _) (Bitcast _ _ _ _)
         (BoundsCheck _ _ _) (CopyBytes _ _ _))
      (not last?)]
    [(BinOp _ op _ _ _)
      (and
        (not last?)
        (match op
          [(or (ShlOther) (ShrOther)) false]
          [_ true]))]
    [(UnOp _ op _ _)
      (and
        (not last?)
        (match op
          [(or (Neg) (Not) (BitNot)) true]
          [_ false]))]
    [(Select sp) (and (not last?) (= sp.lanes 0))]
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
    (or
      tp.shared-object
      (and (bs.compiler-backend-state-debug-info? st) (not framed?)))
    (return false))
  ;; Cheapest rejects first: id compares, then the instruction shape scan,
  ;; then per-instruction types and calls, and symbol-text scans last.
  (match func
    [(Function name params ret-ty vars raw-blocks fn-abi cold?)
      (when
        (or
          (< vars 0)
          (and (not framed?) (or cold? (> params.len 6)))
          (not (ir.compiler-ir-function-abi-ordinary? fn-abi))
          (bc.compiler-backend-tls-current-arena-call-id? name)
          (cbi.compiler-builtin-backend-tl-alloc-id? name)
          (= name cbi.compiler-builtin-id-tl-alloc-global)
          (= (ir.compiler-ir-symbol-id name) cbi.compiler-builtin-id-fix-main)
          (str.eq sym "main")
          (bo.compiler-backend-index-c-export? pi name))
        (return false))
      (let
        [rt : i64 (ty-of bases pi ret-ty true)]
        [ret-unit : bool (!= (bit-and rt 128) 0)]
        (when
          (or (= rt 0) (and (not framed?) (not (leaf-ty? bases ret-ty))))
          (return false))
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
                      (let
                        [instr : (& fn ir.CompilerIrInstr)
                          (& (array-ref ins.slots i))]
                        (match instr
                          [(Phi _ _ _) (when seen-non-phi (return false))]
                          [_ (set! seen-non-phi true)])
                        (unless
                          (and
                            (instr-shape-ok? ret-unit (= (+ i 1) ins.len) instr)
                            (or framed? (leaf-instr? bases pi instr)))
                          (return false)))))]))
            (for [p (it.range 0 params.len)]
              (match (& (array-ref params.slots p))
                [(Param _ pty pid)
                  (when
                    (or
                      (= (ty-of bases pi pty false) 0)
                      (not (var-ok? pid vars))
                      (and (not framed?) (not (leaf-ty? bases pty))))
                    (return false))]))
            (for [b (it.range 0 seq.len)]
              (match (& (array-ref seq.slots b))
                [(Block _ ins)
                  (for [i (it.range 0 ins.len)]
                    (unless
                      (instr-ok?
                        bases
                        tp
                        st
                        plan
                        pi
                        vars
                        has-spans?
                        (& (array-ref ins.slots i)))
                      (return false)))]))]))
      (let
        [raw : String (bs.compiler-backend-symbol-text-index pi name)]
        (not
          (or
            (bsc.compiler-backend-spmd-varying-return-function? st name)
            (bsc.compiler-backend-spmd-mask-return-function? st name)
            (bsc.compiler-backend-spmd-symbol-prefix?
              st
              name
              "__tl_spmd_ret_uniform_")
            (bsc.compiler-backend-optional-runtime-function? st name)
            (bf.compiler-backend-inline-memory-call-name? sym)
            (str.eq (& raw) "main")
            (crypto-sym? sym (& raw)))))]))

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

;; Group value test: only `Var`s of group type carry two words.
(define (vgrp? [tys : (& (__tl_dyn-array i64))] [v : (& ir.CompilerIrValue)]) : bool
  (match v
    [(Var id) (and (var-ok? id (array-length tys)) (grp? (array-ref tys id)))]
    [_ false]))

(define (args-grp-ok?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [tys : (& (__tl_dyn-array i64))]
  [name : i64]
  [args : (& ir.CompilerIrCallArgs)]) : bool
  (let
    [ptypes : ast.AstTypeList
      (bc.compiler-backend-call-param-types-index name pi)]
    (for [i (it.range 0 (ir.compiler-ir-call-args-count args))]
      (let
        [av : ir.CompilerIrValue (call-arg-at args i)]
        [pg : bool
          (and
            (< i ptypes.len)
            (grp?
              (ty-of
                bases
                pi
                (&
                  (ast.ast-type-segment-bases-get
                    bases
                    (array-ref ptypes.slots i)))
                false)))]
        (when (!= (vgrp? tys (& av)) pg) (return false))))
    true))

;; Fail closed unless every operand's word count matches what its instruction
;; moves: groups flow only through Mov/Phi/Pack/Word/Call/Return/Load/StorePtr,
;; and address-taken groups are their own one-var AddrOf range (16-byte slot).
(define (groups-ok?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [tys : (& (__tl_dyn-array i64))]
  [fstack : (& (__tl_dyn-array bool))]
  [awords : (& (__tl_dyn-array i64))]
  [ret-g : bool]
  [seq : (& ir.CompilerIrBlockSeq)]) : bool
  (for [u (it.range 0 (array-length tys))]
    (let
      [w : i64 (array-ref awords u)]
      (for [k (it.range (pick (> w 0) (+ (- u w) 1) u) u)]
        (when (grp? (array-ref tys k)) (return false)))
      (when
        (and (grp? (array-ref tys u)) (array-ref fstack u) (!= w 1))
        (return false))))
  (for [bi (it.range 0 seq.len)]
    (match (& (array-ref seq.slots bi))
      [(Block _ instrs)
        (for [ii (it.range 0 instrs.len)]
          (unless
            (match (& (array-ref instrs.slots ii))
              [(Mov d s _) (= (grp? (array-ref tys d)) (vgrp? tys s))]
              [(Phi d inputs _)
                (let
                  [g : bool (grp? (array-ref tys d))]
                  (for [k (it.range 0 inputs.len)]
                    (when
                      (!=
                        (vgrp?
                          tys
                          (& (array-ref inputs.slots (+ inputs.start k)).value))
                        g)
                      (return false)))
                  true)]
              [(Pack d ws _)
                (and
                  (grp? (array-ref tys d))
                  (not (vgrp? tys (& (array-ref ws.slots 0))))
                  (not (vgrp? tys (& (array-ref ws.slots 1)))))]
              [(Word d src _ _)
                (and (vgrp? tys src) (not (grp? (array-ref tys d))))]
              [(or (Call _ name args _) (TailCall name args _))
                (args-grp-ok? bases pi tys name args)]
              [(Return (Some v)) (= (vgrp? tys v) ret-g)]
              [(Load _ p _) (not (vgrp? tys p))]
              [(or (StorePtr p v ty) (StoreOwned p v ty))
                (and
                  (not (vgrp? tys p))
                  (= (vgrp? tys v) (grp? (ty-of bases pi ty false))))]
              [(Store _ v _) (not (vgrp? tys v))]
              [(or (UnOp _ _ v _) (Cast _ v _ _) (Bitcast _ v _ _)
                   (Branch v _ _) (TotalEnumBranch v _ _))
                (not (vgrp? tys v))]
              ;; A compare of a whole group reads its first word (an enum tag).
              [(BinOp _ op l r ty)
                (or
                  (and (not (vgrp? tys l)) (not (vgrp? tys r)))
                  (and
                    (ir.compiler-ir-binop-compare? op)
                    (let
                      [t : i64 (ty-of bases pi ty false)]
                      (and (= (ty-w t) 8) (not (grp? t))))))]
              [(Gep _ base off _)
                (and (not (vgrp? tys base)) (not (vgrp? tys off)))]
              [(Select sp)
                (and
                  (not (vgrp? tys (& sp.mask)))
                  (not (vgrp? tys (& sp.on-true)))
                  (not (vgrp? tys (& sp.on-false))))]
              [_ true])
            (return false)))]))
  true)

;; Incoming word code (see `word-step!`) of each Internal param into `ppos`.
;; Returns the word count (stack slots = excess over the register count).
(define (param-words
  [bases : i64]
  [fa : abi.CompilerRegTargetAbi]
  [pi : bs.CompilerBackendProgramIndex]
  [params : (& ir.CompilerIrParamSeq)]
  [rcnt : i64]
  [ppos : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [sysv? : bool (abi.compiler-abi-aggregate-eightbyte-classes? fa (Internal))]
    [cur : (Array i64 2) (array 0 0)]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ pty _)
          (set!
            (array-ref ppos p)
            (word-step! sysv? rcnt (grp? (ty-of bases pi pty false)) (&mut cur)))]))
    (step-words rcnt (& cur))))

;; Room for the MIR of `seq`: about two machine instructions per IR
;; instruction plus the prologue and epilogue.
(define (mir-capacity-hint [seq : (& ir.CompilerIrBlockSeq)]) : i64
  (let
    [n : i64 16]
    (for [b (it.range 0 seq.len)]
      (match (& (array-ref seq.slots b))
        [(Block _ ins) (+= n (* 2 ins.len))]))
    n))

(define (scan-fn
  [bases : i64]
  [tp : bs.CompilerBackendTargetPolicy]
  [pi : bs.CompilerBackendProgramIndex]
  [vars : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [ret-t : i64]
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
    [var-div : bool false]
    [ok : bool true]
    [in-reg-cnt : i64
      (abi.compiler-abi-gp-arg-register-count tp.abi (Internal))]
    [ppos : (__tl_dyn-array i64) (__tl_make-array i64 params.len)]
    [in-words : i64 (param-words bases tp.abi pi params in-reg-cnt (&mut ppos))]
    [in-stack : i64 (pick (> in-words in-reg-cnt) (- in-words in-reg-cnt) 0)]
    [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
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
                    [aw : i64 (call-words bases tp.abi pi name ac (&mut none))]
                    [ob : i64 (call-out-bytes tp.abi name aw)]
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
                    [aw : i64 (call-words bases tp.abi pi name ac (&mut none))]
                    (for [k (it.range 0 ac)]
                      (let
                        [av : ir.CompilerIrValue (call-arg-at args k)]
                        (mark-val! (&mut refs) (&mut uses) (& av))))
                    (unless
                      (direct-tail-ok? tp.abi pi has-alloc in-stack name aw)
                      (set! has-calls true)
                      (let
                        [ob : i64 (call-out-bytes tp.abi name aw)]
                        (when (> ob max-out) (set! max-out ob)))))]
                [(Store _ v _) (mark-val! (&mut refs) (&mut uses) v)]
                [(or (BoundsCheck i l _) (CopyBytes i l _))
                  (mark-val! (&mut refs) (&mut uses) i)
                  (mark-val! (&mut refs) (&mut uses) l)]
                [(Pack d ws _)
                  (mark-val! (&mut refs) (&mut uses) (& (array-ref ws.slots 0)))
                  (mark-val! (&mut refs) (&mut uses) (& (array-ref ws.slots 1)))
                  (unless
                    (note-def! (&mut refs) (&mut written) (&mut tys) d grp-t)
                    (set! ok false))]
                [(Word d src _ ty)
                  (mark-val! (&mut refs) (&mut uses) src)
                  (unless
                    (note-def!
                      (&mut refs)
                      (&mut written)
                      (&mut tys)
                      d
                      (ty-of bases pi ty false))
                    (set! ok false))]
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
                  (when (> (divmod-kind op) 0) (set! var-div true))
                  (when
                    (and
                      (ir.compiler-ir-binop-shift? op)
                      (match r
                        [(or (Var _) (Global _)) true]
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
                [(or (Switch i _ cases dl) (TotalEnumSwitch i _ cases dl _))
                  (mark-val! (&mut refs) (&mut uses) i)
                  (when (= dl b0-lbl) (set! b0-hit true))
                  (for [k (it.range 0 cases.len)]
                    (match (& (array-ref cases.slots k))
                      [(Case _ cl) (when (= cl b0-lbl) (set! b0-hit true))]))]
                [(or (Branch c tl fl) (TotalEnumBranch c tl fl))
                  (mark-val! (&mut refs) (&mut uses) c)
                  (when (or (= tl b0-lbl) (= fl b0-lbl)) (set! b0-hit true))]
                [(Return (Some v)) (mark-val! (&mut refs) (&mut uses) v)]
                [_ unit]))
            (set! (array-ref phi-end bi) pe))]))
    (when
      (and
        ok
        (not
          (groups-ok? bases pi (& tys) (& fstack) (& awords) (grp? ret-t) seq)))
      (set! ok false))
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
      max-out
      var-div
      ppos
      in-words)))

;; Deferred address values: a Gep, or an `add x, c`, whose every use is an
;; address use (Gep base/offset, Load/Store pointer) later in its own block is
;; not materialized; its consumers address `base + idx<<scale + disp` through
;; the registers it was formed from, as the legacy emitter does. The scan
;; proves those registers are not written before the last use.
(define (no-addr) : MirAddr
  (MirAddr false -1 mo.mir-no-reg 0 0))

(define (scan-addr
  [regs : (& (__tl_dyn-array i64))]
  [da : (& (__tl_dyn-array MirAddr))]
  [v : (& ir.CompilerIrValue)]) : MirAddr
  (match v
    [(Var id)
      (cond
        [(array-ref da id).ok (array-ref da id)]
        [(>= (array-ref regs id) 0)
          (MirAddr true (array-ref regs id) mo.mir-no-reg 0 0)]
        [else (no-addr)])]
    [_ (no-addr)]))

(define (compose-gep
  [ba : MirAddr]
  [off : (& ir.CompilerIrValue)]
  [oa : MirAddr]
  [esz : i64]) : MirAddr
  (when (or (not ba.ok) (<= esz 0)) (return (no-addr)))
  (match off
    [(I64 n)
      (let
        [disp : i64 (+ ba.disp (* n esz))]
        (if (imm32? disp)
          (MirAddr true ba.base ba.idx ba.scale disp)
          (no-addr)))]
    [(Var _)
      (let
        [sh : i64 (scale-shift esz)]
        [disp : i64 (+ ba.disp (* oa.disp esz))]
        (if (and
          oa.ok
          (>= sh 0)
          (= ba.idx mo.mir-no-reg)
          (= oa.idx mo.mir-no-reg)
          (imm32? disp))
          (MirAddr true ba.base oa.base sh disp)
          (no-addr)))]
    [_ (no-addr)]))

;; An `i64`/`u64` type: integer arithmetic that address math may absorb.
(define (wide-int-ty? [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (I64) (U64)) true]
    [_ false]))

(define (defer-cand
  [bases : i64]
  [regs : (& (__tl_dyn-array i64))]
  [da : (& (__tl_dyn-array MirAddr))]
  [ins : (& ir.CompilerIrInstr)]) : MirAddr
  (match ins
    [(Gep _ base off ety)
      (compose-gep
        (scan-addr regs da base)
        off
        (scan-addr regs da off)
        (bo.compiler-backend-type-size bases ety))]
    [(BinOp _ op (Var x) (I64 c) aty)
      (match op
        [(Add)
          ;; A 64-bit add only: a narrower one wraps, which an address does not.
          (unless (wide-int-ty? aty) (return (no-addr)))
          (if (and
            (>= (array-ref regs x) 0)
            (not (array-ref da x).ok)
            (imm32? c))
            (MirAddr true (array-ref regs x) mo.mir-no-reg 0 c)
            (no-addr))]
        [_ (no-addr)])]
    [_ (no-addr)]))

;; Address uses of `d` in `ins`; -1 when `ins` may write a register in `r`
;; or is not a plain instruction.
(define (defer-uses
  [regs : (& (__tl_dyn-array i64))]
  [g1 : (& (__tl_dyn-array i64))]
  [da : (& (__tl_dyn-array MirAddr))]
  [ins : (& ir.CompilerIrInstr)]
  [d : i64]
  [r : i64]) : i64
  (let
    [is-d : i64 0]
    [dst : i64 -1]
    (match ins
      [(Gep g base off _)
        (set! dst g)
        (match base
          [(Var id) (when (= id d) (+= is-d 1))]
          [_ unit])
        (match off
          [(Var id) (when (= id d) (+= is-d 1))]
          [_ unit])]
      [(Load g p _)
        (set! dst g)
        (match p
          [(Var id) (when (= id d) (+= is-d 1))]
          [_ unit])]
      [(or (StorePtr p _ _) (StoreOwned p _ _))
        (match p
          [(Var id) (when (= id d) (+= is-d 1))]
          [_ unit])]
      [(or (Mov g _ _) (Cast g _ _ _) (Bitcast g _ _ _) (UnOp g _ _ _)
           (AddrOf g _ _))
        (set! dst g)]
      [(BinOp g op _ r2 _)
        (when
          (or
            (> (divmod-kind op) 0)
            (and
              (ir.compiler-ir-binop-shift? op)
              (match r2
                [(I64 _) false]
                [_ true])))
          (return -1))
        (set! dst g)]
      [(Select sp) (set! dst sp.dst)]
      [(CopyBytes cd cs _)
        (match cd
          [(Var id) (when (= id d) (+= is-d 1))]
          [_ unit])
        (match cs
          [(Var id) (when (= id d) (+= is-d 1))]
          [_ unit])]
      [(BoundsCheck _ _ _) unit]
      [_ (return -1)])
    (when
      (and
        (>= dst 0)
        (>= (array-ref regs dst) 0)
        (not (array-ref da dst).ok)
        (or
          (!= (bit-and r (shl 1 (array-ref regs dst))) 0)
          ;; A two-word def also writes its word-1 register.
          (and
            (>= (array-ref g1 dst) 0)
            (!= (bit-and r (shl 1 (array-ref g1 dst))) 0))))
      (return (- 0 (+ is-d 2))))
    is-d))

;; Defer the Gep/Add at `ii` of `instrs` when its address stays valid through
;; its last use; a deferred value's register operands are pinned (never
;; deferred later), since its address reads them.
(define (defer-try!
  [bases : i64]
  [instrs : (& ir.CompilerIrInstrSeq)]
  [ii : i64]
  [regs : (& (__tl_dyn-array i64))]
  [g1 : (& (__tl_dyn-array i64))]
  [uses : (& (__tl_dyn-array i64))]
  [da : (&mut (__tl_dyn-array MirAddr))]
  [pin : (&mut (__tl_dyn-array bool))]
  [adds-only? : bool]) : unit
  (let
    [d : i64
      (match (& (array-ref instrs.slots ii))
        [(Gep g _ _ _) (pick adds-only? -1 g)]
        [(BinOp g _ _ _ _) g]
        [_ -1])]
    (when
      (or
        (< d 0)
        (>= d (array-length regs))
        (array-ref da d).ok
        (array-ref pin d)
        (<= (array-ref uses d) 0)
        (not (or (>= (array-ref regs d) 0) (= (array-ref regs d) reg-spill))))
      (return unit))
    (let
      [cand : MirAddr
        (defer-cand bases regs da (& (array-ref instrs.slots ii)))]
      [r : i64
        (bit-or
          (if (>= cand.base 0)
            (shl 1 cand.base)
            0)
          (if (< cand.idx 16)
            (shl 1 cand.idx)
            0))]
      [need : i64 (array-ref uses d)]
      [seen : i64 0]
      [k : i64 (+ ii 1)]
      (unless cand.ok (return unit))
      (while (< k instrs.len)
        (let
          [u : i64 (defer-uses regs g1 da (& (array-ref instrs.slots k)) d r)]
          (+=
            seen
            (if (>= u 0)
              u
              (if (< u -1)
                (- (- 0 u) 2)
                0)))
          (when
            (>= seen need)
            (set! (array-ref da d) cand)
            (match (& (array-ref instrs.slots ii))
              [(Gep _ base off _)
                (defer-pin! da pin base)
                (defer-pin! da pin off)]
              [(BinOp _ _ x _ _) (defer-pin! da pin x)]
              [_ unit])
            (return unit))
          (when (< u 0) (return unit))
          (+= k 1))))))

(define (defer-pin!
  [da : (& (__tl_dyn-array MirAddr))]
  [pin : (&mut (__tl_dyn-array bool))]
  [v : (& ir.CompilerIrValue)]) : unit
  (match v
    [(Var id) (unless (array-ref da id).ok (set! (array-ref pin id) true))]
    [_ unit]))

;; Forward passes, `add x, c` forms first: a later pass may defer more now
;; that earlier deferred defs are known not to write their registers; no pass
;; revisits a decision, so every earlier proof still holds.
;; Word-1 register of each register-pair group var, else -1.
(define (word1-regs
  [tys : (& (__tl_dyn-array i64))]
  [regs : (& (__tl_dyn-array i64))]
  [regs1 : (& (__tl_dyn-array i64))]) : (__tl_dyn-array i64)
  (let
    [n : i64 (array-length regs)]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    (for [v (it.range 0 n)]
      (set!
        (array-ref out v)
        (if (and (grp? (array-ref tys v)) (>= (array-ref regs v) 0))
          (array-ref regs1 v)
          -1)))
    out))

(define (defer-scan
  [bases : i64]
  [seq : (& ir.CompilerIrBlockSeq)]
  [vars : i64]
  [on? : bool]
  [regs : (& (__tl_dyn-array i64))]
  [g1 : (& (__tl_dyn-array i64))]
  [uses : (& (__tl_dyn-array i64))]) : (__tl_dyn-array MirAddr)
  (let
    [da : (__tl_dyn-array MirAddr) (__tl_make-array MirAddr vars)]
    [pin : (__tl_dyn-array bool) (__tl_make-array bool vars)]
    (for [v (it.range 0 vars)]
      (set! (array-ref da v) (no-addr))
      (set! (array-ref pin v) false))
    (for [pass (it.range 0 (pick on? 3 0))]
      (for [bi (it.range 0 seq.len)]
        (match (& (array-ref seq.slots bi))
          [(Block _ instrs)
            (for [ii (it.range 0 instrs.len)]
              (defer-try!
                bases
                instrs
                ii
                regs
                g1
                uses
                (&mut da)
                (&mut pin)
                (= pass 0)))])))
    da))

(define (var-addr [ctx : (& LeafCtx)] [v : (& ir.CompilerIrValue)]) : MirAddr
  (scan-addr (& ctx.regs) (& ctx.daddr) v))

(define (deferred? [ctx : (& LeafCtx)] [id : i64]) : bool
  (array-ref ctx.daddr id).ok)

;; (`lea 0(r)` of a framed copy is a move the coalescer understands.)
(define (lea-addr! [b : (&mut mo.MirFnBuilder)] [d : i64] [a : MirAddr]) : unit
  (when
    (and (= a.idx no-reg) (= a.disp 0) (< a.base 16) (!= a.base r-rsp))
    (mov! b mo.mir-op-mov-rr 8 d a.base 0 0)
    (return unit))
  (mem! b mo.mir-op-lea-idx 8 d a.base a.idx a.scale 0 a.disp))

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
            [(deferred? ctx id)
              (lea-addr! b d (array-ref ctx.daddr id))
              true]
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
            (lea-w pi)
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
            (mov! b mo.mir-op-lea-sym (lea-w pi) d 0 0 sid)
            (mem!
              b
              mo.mir-op-load
              (ty-w t)
              d
              mo.mir-rip-reg
              no-reg
              0
              (ty-s t)
              (shl sid 32)))
          true)]
      [(or (StrDesc _) (String _) (Bytes _) (Function _))
        (let
          [lbl : String
            (match (& v)
              [(Function f)
                (bo.compiler-backend-closure-descriptor-label
                  (bs.compiler-backend-symbol-text-index pi f))]
              [(StrDesc id)
                (bo.compiler-backend-string-desc-label
                  (& (ir.compiler-ir-payload-text id)))]
              [(Bytes id)
                (bo.compiler-backend-bytes-fat-label
                  (& (ir.compiler-ir-payload-text id)))]
              [(String id)
                (let
                  [txt : String (ir.compiler-ir-payload-text id)]
                  (when
                    (= (str.string-length (& txt)) 0)
                    (mov! b mo.mir-op-mov-ri 8 d 0 0 0)
                    (return true))
                  (bo.compiler-backend-string-data-label (& txt)))]
              [_ (return false)])]
          (mov!
            b
            mo.mir-op-lea-sym
            (lea-w pi)
            d
            0
            0
            (mo.mir-fn-builder-intern-sym! b (& lbl)))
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
          [(deferred? ctx pid)
            (if (>= d 0)
              (begin
                (lea-addr! b d (array-ref ctx.daddr pid))
                d)
              -1)]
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
          [(deferred? ctx sid)
            (par-add-const! pm dki dvi t (ir.CompilerIrValue.Var sid))]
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

;; Move word `k` of group var `sid` (register pair or 16-byte slot) into a loc.
(define (par-add-gword!
  [pm : (&mut ParMoves)]
  [ctx : (& LeafCtx)]
  [dki : i64]
  [dvi : i64]
  [sid : i64]
  [k : i64]) : bool
  (when (= dki 0) (set! pm.dst-rm (bit-or pm.dst-rm (shl 1 dvi))))
  (let
    [sr : i64 (array-ref ctx.regs sid)]
    (cond
      [(= sr reg-remat) (par-add-const! pm dki dvi 24 (gremat-word ctx sid k))]
      [(>= sr 0)
        (par-add-loc!
          pm
          dki
          dvi
          0
          (if (= k 0)
            sr
            (array-ref ctx.regs1 sid)))
        true]
      [(= sr reg-spill)
        (par-add-loc! pm dki dvi 1 (+ (array-ref ctx.slots sid) (* k 8)))
        true]
      [else false])))

;; Word `k` of a constant-Pack group (words in `remats` / `remats1`).
(define (gremat-word [ctx : (& LeafCtx)] [id : i64] [k : i64]) : ir.CompilerIrValue
  (if (= k 0)
    (copy-val (& (array-ref ctx.remats id)))
    (copy-val (& (array-ref ctx.remats1 id)))))

(define (remat-word? [v : (& ir.CompilerIrValue)]) : bool
  (match v
    [(or (I64 _) (Bool _) (Char _) (Unit) (StrDesc _) (String _) (Bytes _)
         (GlobalAddr _) (Function _))
      true]
    [_ false]))

;; Group vars defined only by one Pack of constants / literal addresses
;; rematerialize per word.
(define (const-packs!
  [seq : (& ir.CompilerIrBlockSeq)]
  [params : (& ir.CompilerIrParamSeq)]
  [tys : (& (__tl_dyn-array i64))]
  [fstack : (& (__tl_dyn-array bool))]
  [regs : (&mut (__tl_dyn-array i64))]
  [remats : (&mut (__tl_dyn-array ir.CompilerIrValue))]
  [remats1 : (&mut (__tl_dyn-array ir.CompilerIrValue))]) : unit
  (let
    [n : i64 (array-length tys)]
    [st : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid) (set! (array-ref st pid) 2)]))
    (for [bi (it.range 0 seq.len)]
      (match (& (array-ref seq.slots bi))
        [(Block _ instrs)
          (for [ii (it.range 0 instrs.len)]
            (match (& (array-ref instrs.slots ii))
              [(Pack d ws _)
                (if (and
                  (= (array-ref st d) 0)
                  (remat-word? (& (array-ref ws.slots 0)))
                  (remat-word? (& (array-ref ws.slots 1))))
                  (begin
                    (set! (array-ref st d) 1)
                    (set!
                      (array-ref remats d)
                      (copy-val (& (array-ref ws.slots 0))))
                    (set!
                      (array-ref remats1 d)
                      (copy-val (& (array-ref ws.slots 1)))))
                  (set! (array-ref st d) 2))]
              [(or (Mov d _ _) (Phi d _ _) (Call d _ _ _) (Load d _ _))
                (set! (array-ref st d) 2)]
              [_ unit]))]))
    (for [v (it.range 0 n)]
      (when
        (and
          (= (array-ref st v) 1)
          (grp? (array-ref tys v))
          (not (array-ref fstack v))
          (not (reg-skip? (array-ref regs v))))
        (set! (array-ref regs v) reg-remat)))))

;; Home kind of group var `id`: 0 register pair, 1 slot, -1 dead.
(define (gdk [ctx : (& LeafCtx)] [id : i64]) : i64
  (let
    [r : i64 (array-ref ctx.regs id)]
    (cond [(>= r 0) 0] [(= r reg-spill) 1] [else -1])))

(define (gdv [ctx : (& LeafCtx)] [id : i64] [k : i64]) : i64
  (let
    [r : i64 (array-ref ctx.regs id)]
    (cond
      [(< r 0) (+ (array-ref ctx.slots id) (* k 8))]
      [(= k 0) r]
      [else (array-ref ctx.regs1 id)])))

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
  [var-regs1 : (& (__tl_dyn-array i64))]
  [var-tys : (& (__tl_dyn-array i64))]
  [ppos : (& (__tl_dyn-array i64))]
  [in-base : i64]
  [used-mask : i64]) : bool
  (let
    [rcnt : i64 (abi.compiler-abi-gp-arg-register-count fn-abi (Internal))]
    [pm : ParMoves (par-new (* params.len 2))]
    [ldst : i64 0]
    (for [pi (it.range 0 params.len)]
      (match (& (array-ref params.slots pi))
        [(Param _ _ pid)
          (when
            (array-ref var-refs pid)
            (let
              [dr : i64 (array-ref var-regs pid)]
              [p : i64
                (if (< pi (array-length ppos))
                  (array-ref ppos pi)
                  pi)]
              (when (reg-skip? dr) (continue))
              (when
                (and
                  (< pid (array-length var-tys))
                  (grp? (array-ref var-tys pid)))
                (for [k (it.range 0 2)]
                  (let
                    [c : i64 (+ p k)]
                    [ski : i64 (pick (< c rcnt) 0 1)]
                    [svi : i64
                      (if (< c rcnt)
                        (abi.compiler-abi-gp-arg-register-id
                          fn-abi
                          (Internal)
                          c)
                        (+ in-base (* (- c rcnt) 8)))]
                    [dki : i64 (pick (>= dr 0) 0 1)]
                    [dv : i64
                      (cond
                        [(< dr 0) (+ (array-ref var-slots pid) (* k 8))]
                        [(= k 0) dr]
                        [else (array-ref var-regs1 pid)])]
                    (when (and (= ski 0) (< svi 0)) (return false))
                    (when
                      (>= dr 0)
                      (when (!= (bit-and ldst (shl 1 dv)) 0) (return false))
                      (set! ldst (bit-or ldst (shl 1 dv))))
                    (unless
                      (and (= dki ski) (= dv svi))
                      (par-add-loc! (&mut pm) dki dv ski svi))))
                (continue))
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

;; Copy group `sid` (or registers `r0`/`r1` when `sid < 0`) into group `dst`.
(define (emit-gcopy!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dst : i64]
  [sid : i64]
  [r0 : i64]
  [r1 : i64]) : bool
  (let
    [dk : i64 (gdk ctx dst)]
    [pm : ParMoves (par-new 2)]
    (when (< dk 0) (return true))
    (for [k (it.range 0 2)]
      (let
        [dv : i64 (gdv ctx dst k)]
        (if (>= sid 0)
          (unless (par-add-gword! (&mut pm) ctx dk dv sid k) (return false))
          (begin
            (when (= dk 0) (set! pm.dst-rm (bit-or pm.dst-rm (shl 1 dv))))
            (par-add-loc! (&mut pm) dk dv 0 (pick (= k 0) r0 r1))))))
    (par-flush! b ctx pi (&mut pm) (ctx-free-mask ctx))))

;; Move group `sid` into registers `r0`/`r1` (call args, return value).
(define (par-add-gregs!
  [pm : (&mut ParMoves)]
  [ctx : (& LeafCtx)]
  [sid : i64]
  [r0 : i64]
  [r1 : i64]) : bool
  (and (par-add-gword! pm ctx 0 r0 sid 0) (par-add-gword! pm ctx 0 r1 sid 1)))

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
          [pm : ParMoves (par-new (* pcnt 2))]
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
                    (when
                      (grp? (array-ref ctx.tys dst))
                      (match (&
                        (array-ref inputs.slots (+ inputs.start found)).value)
                        [(Var sid)
                          (for [k (it.range 0 2)]
                            (unless
                              (par-add-gword!
                                (&mut pm)
                                ctx
                                (gdk ctx dst)
                                (gdv ctx dst k)
                                sid
                                k)
                              (return false)))]
                        [_ (return false)])
                      (continue))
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

(define (emit-return!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [mv : (& c ir.CompilerIrMaybeValue)]) : bool
  (when
    (grp? ctx.ret-ty)
    (let
      [pm : ParMoves (par-new 2)]
      (match mv
        [(Some (Var sid))
          (unless
            (and
              (par-add-gregs! (&mut pm) ctx sid r-rax abi.compiler-reg-id-rdx)
              (par-flush! b ctx pi (&mut pm) (ctx-free-mask ctx)))
            (return false))]
        [_ (return false)])
      (emit-epilogue! b ctx)
      (br! b mo.mir-op-ret 0 0)
      (return true)))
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
                  (unless (load! b ctx pi rv ctx.ret-ty r-rax) (return false))
                  (extend! b r-rax r-rax ctx.ret-ty))))]
          [_ (unless (load! b ctx pi rv ctx.ret-ty r-rax) (return false))])]
      [(No) (return false)]))
  (emit-epilogue! b ctx)
  ;; A unit return has no live result registers.
  (br! b mo.mir-op-ret 0 (bit-and ctx.ret-ty 128))
  true)

;; Block `bi` is a Phi-free block holding only a `Return`.
(define (ret-blk?
  [ctx : (& LeafCtx)]
  [seq : (& ir.CompilerIrBlockSeq)]
  [bi : i64]) : bool
  (and
    (= (array-ref ctx.blk-phi-end bi) 0)
    (match (& (array-ref seq.slots bi))
      [(Block _ instrs)
        (and
          (= instrs.len 1)
          (match (& (array-ref instrs.slots 0))
            [(Return _) true]
            [_ false]))])))

;; Branch to block `bi` (not the fall-through), duplicating it in place when
;; it is a return-only block, as the legacy layout does.
(define (emit-jump-or-ret!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [bi : i64]) : bool
  (when
    (and ctx.framed? (ret-blk? ctx seq bi))
    (match (& (array-ref seq.slots bi))
      [(Block _ instrs)
        (match (& (array-ref instrs.slots 0))
          [(Return mv) (return (emit-return! b ctx pi mv))]
          [_ unit])]))
  (br! b mo.mir-op-jmp 0 (blk-lbl ctx bi))
  true)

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
    [mtb : i64 (blk-lbl ctx tb)]
    [mfb : i64 (blk-lbl ctx fb)]
    [tp? : bool (phi-edge-moves? ctx pi seq from-lbl tb)]
    [fp? : bool (phi-edge-moves? ctx pi seq from-lbl fb)]
    [nxt : i64 (+ cur 1)]
    (cond
      [(and
          ctx.framed?
          (not tp?)
          (not fp?)
          (!= mtb nxt)
          (!= mfb nxt)
          (!= tb fb))
        (if (ret-blk? ctx seq tb)
          (begin
            (br! b mo.mir-op-jcc (bit-xor cc 1) mfb)
            (emit-jump-or-ret! b ctx pi seq tb))
          (begin
            (br! b mo.mir-op-jcc cc mtb)
            (emit-jump-or-ret! b ctx pi seq fb)))]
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
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl tb tid false 0))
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
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl fb tid false 0))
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
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl fb tid false 0))
          (br! b mo.mir-op-jcc (bit-xor cc 1) tid)
          (emit-phi-edge! b ctx pi seq from-lbl tb))]
      [else
        (let
          [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
          (phi_tramps.push-ref! tramps (PhiTramp from-lbl tb tid false 0))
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
      [(Global g)
        (if (or
          bt?
          (bs.compiler-backend-inline-aggregate-global? pi.backend-state g))
          (begin
            (when (or (< scr 0) (not (load! b ctx pi rhs t scr))) (return -1))
            (cmp! b orr w lr scr 0)
            cc)
          (let
            [sym : String (bo.compiler-backend-global-symbol-index pi g)]
            [sid : i64 (mo.mir-fn-builder-intern-sym! b (& sym))]
            (mem!
              b
              mo.mir-op-cmp-mr
              w
              lr
              mo.mir-rip-reg
              no-reg
              0
              0
              (shl sid 32))
            (swap-cc cc)))]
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
              (or (not mul?) (and ctx.framed? (>= w 2)))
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
                        (pick mul? mo.mir-op-imul-rm-sym mo.mir-op-alu-rm-sym)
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

;; A variable count shifts through %rcx. Unless `ctx.sb` proves it below the
;; operand width, one unsigned compare at the count's own width sends it to a
;; cold abort stub (a negative count is above every width), the legacy guard.
(define (emit-shift!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [cur : i64]
  [ii : i64]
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
      [(or (Var _) (Global _))
        (let
          [cid : i64
            (match rhs
              [(Var id) id]
              [_ -1])]
          [bnd : i64
            (if (and (>= cid 0) (< cid (array-length ctx.sb)))
              (array-ref ctx.sb cid)
              0)]
          [proven? : bool (and (> bnd 0) (< (- bnd 1) (* w 8)))]
          [cr : i64
            (if (>= cid 0)
              (array-ref ctx.regs cid)
              no-reg)]
          [rcx : i64 abi.compiler-reg-id-rcx]
          [cnt-ty : ast.AstType (ir.compiler-ir-binop-shift-count-type op)]
          [ct : i64 (ty-of ctx.bases pi (& cnt-ty) false)]
          (when
            (or
              (= kind mo.mir-shift-ror)
              (= ct 0)
              (not (or proven? ctx.framed?))
              (= dr rcx)
              (and (!= cr rcx) (!= (bit-and ctx.used (shl 1 rcx)) 0)))
            (return false))
          (unless (load! b ctx pi rhs ct rcx) (return false))
          (unless
            proven?
            (cmp! b mo.mir-op-cmp-ri (ty-w ct) rcx 0 (* w 8))
            (jcc-abort! b ctx seq tramps 3 cur ii 0))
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
      [(or (Var _) (Global _))
        (let
          [sh : i64 (scale-shift esz)]
          [oreg : i64
            (match off
              [(Var oid)
                (if (deferred? ctx oid)
                  -1
                  (array-ref ctx.regs oid))]
              [_ -1])]
          ;; A wider power-of-two stride shifts a staged index copy in place, then
          ;; adds it, as legacy does.
          (when
            (< sh 0)
            (when
              (or (< scr 0) (= scr dr) (not (load! b ctx pi off 24 scr)))
              (return false))
            (match (bsc.compiler-backend-power-of-two-shift esz)
              [(Some k) (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-shl scr 0 k)]
              [(None) (return false)])
            (let
              [brg : i64 (load-ptr! b ctx pi rb dr)]
              (when (< brg 0) (return false))
              (mem! b mo.mir-op-lea-idx 8 dr brg scr 0 0 0)
              (return true)))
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
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rb : (& c ir.CompilerIrValue)]
  [ro : (& c ir.CompilerIrValue)]
  [ety : (& ast.AstType)]) : MirAddr
  (let
    [off : (& c ir.CompilerIrValue) (resolve-val ctx ro)]
    (match (const-val off)
      [(Some n)
        (let
          [ga : MirAddr
            (rip-addr!
              b
              pi
              (resolve-val ctx rb)
              (* n (bo.compiler-backend-type-size ctx.bases ety)))]
          (when ga.ok (return ga)))]
      [(None) unit])
    (compose-gep
      (var-addr ctx (resolve-val ctx rb))
      off
      (var-addr ctx off)
      (bo.compiler-backend-type-size ctx.bases ety))))

;; `sym+off(%rip)` for a global's address (`GlobalAddr`, or an inline
;; aggregate `Global`), the legacy rip-relative operand; else no address.
(define (rip-addr!
  [b : (&mut mo.MirFnBuilder)]
  [pi : bs.CompilerBackendProgramIndex]
  [v : (& c ir.CompilerIrValue)]
  [off : i64]) : MirAddr
  (unless (and (imm32? off) (rip-operands? pi)) (return (no-addr)))
  (let
    [sym : String
      (match v
        [(GlobalAddr g)
          (bo.compiler-backend-function-or-global-addr-symbol pi g)]
        [(Global g)
          (if (bs.compiler-backend-inline-aggregate-global? pi.backend-state g)
            (bo.compiler-backend-global-symbol-index pi g)
            (return (no-addr)))]
        [_ (return (no-addr))])]
    (MirAddr
      true
      mo.mir-rip-reg
      no-reg
      0
      (+ (shl (mo.mir-fn-builder-intern-sym! b (& sym)) 32) off))))

;; Width of a symbol-address `lea-sym`: `movl $sym` (4) in a static image.
(define (lea-w [pi : bs.CompilerBackendProgramIndex]) : i64
  (pick (bs.compiler-backend-state-absolute-literal-ok? pi.backend-state) 4 8))

;; Rip-relative global operands are -O2 lowering (-O1 output is unchanged).
(define (rip-operands? [pi : bs.CompilerBackendProgramIndex]) : bool
  (bs.compiler-backend-state-scalar-registers-enabled? pi.backend-state))

;; Check the offset before adding to a packed address: overflow would change
;; the symbol index instead of producing an out-of-range displacement.
(define (addr-add-ok? [a : MirAddr] [delta : i64]) : bool
  (imm32?
    (+ (pick (= a.base mo.mir-rip-reg) (mo.mir-rip-off a.disp) a.disp) delta)))

;; Load a 16-byte group from `addr` into group var `dst`'s home. A register
;; pair whose first register addresses memory loads word1 first.
(define (emit-gload!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [dst : i64]
  [addr : MirAddr]) : bool
  (unless (addr-add-ok? addr 8) (return false))
  (let
    [dk : i64 (gdk ctx dst)]
    [r0 : i64 (gdv ctx dst 0)]
    [r1 : i64 (gdv ctx dst 1)]
    [scr : i64
      (pick (or (= addr.base ctx.s1) (= addr.idx ctx.s1)) ctx.s2 ctx.s1)]
    (cond
      [(< dk 0) true]
      [(= dk 0)
        (let
          [hit0 : bool (or (= r0 addr.base) (= r0 addr.idx))]
          [hit1 : bool (or (= r1 addr.base) (= r1 addr.idx))]
          (when (and hit0 hit1) (return false))
          (for [j (it.range 0 2)]
            (let
              [k : i64 (pick hit0 (- 1 j) j)]
              (mem!
                b
                mo.mir-op-load
                8
                (pick (= k 0) r0 r1)
                addr.base
                addr.idx
                addr.scale
                0
                (+ addr.disp (* k 8)))))
          true)]
      [else
        (when (< scr 0) (return false))
        (for [k (it.range 0 2)]
          (mem!
            b
            mo.mir-op-load
            8
            scr
            addr.base
            addr.idx
            addr.scale
            0
            (+ addr.disp (* k 8)))
          (rsp-store-r! b scr (gdv ctx dst k)))
        true])))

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
      (when
        (grp? t)
        (unless (addr-add-ok? addr 8) (return false))
        (return
          (match rv
            [(Var vid)
              (let
                [vr : i64 (array-ref ctx.regs vid)]
                (for [k (it.range 0 2)]
                  (let
                    [r : i64
                      (cond
                        [(< vr 0) vscr]
                        [(= k 0) vr]
                        [else (array-ref ctx.regs1 vid)])]
                    (when (< r 0) (return false))
                    (cond
                      [(= vr reg-remat)
                        (let
                          [wv : ir.CompilerIrValue (gremat-word ctx vid k)]
                          (match (const-val (& wv))
                            [(Some n)
                              (when
                                (and
                                  (imm32? n)
                                  (packed-disp-ok? addr.base (+ addr.disp 8))
                                  (packed-disp-ok? addr.base addr.disp))
                                (mem-imm!
                                  b
                                  mo.mir-op-store-i
                                  8
                                  addr.base
                                  addr.idx
                                  addr.scale
                                  (+ addr.disp (* k 8))
                                  n)
                                (continue))]
                            [(None) unit])
                          (unless (load! b ctx pi (& wv) 24 r) (return false)))]
                      [(= vr reg-spill)
                        (rsp-load! b r (+ (array-ref ctx.slots vid) (* k 8)))]
                      [(< vr 0) (return false)]
                      [else unit])
                    (mem!
                      b
                      mo.mir-op-store-r
                      8
                      addr.idx
                      addr.base
                      r
                      addr.scale
                      0
                      (+ addr.disp (* k 8)))))
                true)]
            [_ false])))
      (let
        [r : i64
          (match val
            [(Var vid) (array-ref ctx.regs vid)]
            [_ -1])]
        (when
          (< r 0)
          (match (const-val val)
            [(Some raw)
              (let
                [imm : i64 (mask-w raw w)]
                (when
                  (and
                    (or (< w 8) (imm32? imm))
                    (packed-disp-ok? addr.base addr.disp))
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
          (set! r vscr))
        (mem! b mo.mir-op-store-r w addr.idx addr.base r addr.scale 0 addr.disp)
        true))))

(define (emit-store!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [rp : (& c ir.CompilerIrValue)]
  [rv : (& c ir.CompilerIrValue)]
  [ty : (& ast.AstType)]) : bool
  (match rp
    [(Var pid)
      (when
        (deferred? ctx pid)
        (return (emit-store-addr! b ctx pi (array-ref ctx.daddr pid) rv ty)))]
    [_ unit])
  (let
    [ga : MirAddr (rip-addr! b pi (resolve-val ctx rp) 0)]
    (when ga.ok (return (emit-store-addr! b ctx pi ga rv ty))))
  (let
    [breg : i64 (load-ptr! b ctx pi rp ctx.s1)]
    (if (< breg 0)
      false
      (emit-store-addr! b ctx pi (MirAddr true breg mo.mir-no-reg 0 0) rv ty))))

(define (lbl-blk [ctx : (& LeafCtx)] [l : i64]) : i64
  (lbl-of (& ctx.lbls) l))

(define (lbl-of [lbls : (& lmap.Map)] [l : i64]) : i64
  (lmap.lookup-value-or (lmap.get-borrowed lbls l) -1))

;; The MIR block of IR block `bi`.
(define (blk-lbl [ctx : (& LeafCtx)] [bi : i64]) : i64
  (+ (array-ref ctx.pos bi) ctx.boff))

;; `t = load a; u = t op x; store a, u` with single-use t and u becomes one
;; memory-destination `op x, a`, as the legacy read-modify-write form.
(define (try-rmw!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [instrs : (& c ir.CompilerIrInstrSeq)]
  [load-ii : i64]
  [ldst : i64]
  [lt : i64]
  [addr : MirAddr]) : bool
  (when (>= (+ load-ii 2) instrs.len) (return false))
  (match (& (array-ref instrs.slots (+ load-ii 1)))
    [(BinOp bdst op lhs rhs _)
      (let
        [ak : i64 (alu-kind op)]
        [w : i64 (ty-w lt)]
        (when
          (or
            (< ak 0)
            (> ak mo.mir-alu-xor)
            (!= (array-ref ctx.uses bdst) 1)
            (match lhs
              [(Var lid) (!= lid ldst)]
              [_ true]))
          (return false))
        (match (& (array-ref instrs.slots (+ load-ii 2)))
          [(or (StorePtr sp sv sty) (StoreOwned sp sv sty))
            (let
              [sa : MirAddr (var-addr ctx sp)]
              (when
                (or
                  (not sa.ok)
                  (!= sa.base addr.base)
                  (!= sa.idx addr.idx)
                  (!= sa.scale addr.scale)
                  (!= sa.disp addr.disp)
                  (!= (ty-w (cty ctx pi sty)) w)
                  (match sv
                    [(Var vid) (!= vid bdst)]
                    [_ true]))
                (return false))
              (match (resolve-val ctx rhs)
                [(Var rid)
                  (let
                    [rr : i64 (array-ref ctx.regs rid)]
                    (when (or (< rr 0) (deferred? ctx rid)) (return false))
                    (mo.mir-fn-builder-push-instr!
                      b
                      mo.mir-op-alu-mr
                      w
                      ak
                      rr
                      addr.base
                      addr.idx
                      addr.scale
                      0
                      addr.disp)
                    true)]
                [_
                  (match (const-val (resolve-val ctx rhs))
                    [(Some raw)
                      (let
                        [imm : i64 (mask-w raw w)]
                        (when
                          (or
                            (and (= w 8) (not (imm32? imm)))
                            (not (packed-disp-ok? addr.base addr.disp)))
                          (return false))
                        (mo.mir-fn-builder-push-instr!
                          b
                          mo.mir-op-alu-mi
                          w
                          ak
                          0
                          addr.base
                          addr.idx
                          addr.scale
                          1
                          (pack-addr-imm addr.base addr.disp imm))
                        true)]
                    [(None) false])]))]
          [_ false]))]
    [_ false]))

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
    (when (grp? lt) (return (ok-next (emit-gload! b ctx ldst addr) load-ii)))
    (when
      (and
        ctx.framed?
        (= (array-ref ctx.uses ldst) 1)
        (try-rmw! b ctx pi instrs load-ii ldst lt addr))
      (return (+ load-ii 3)))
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
        [(BoundsCheck bidx blen _)
          ;; `cmpq len-mem, idx`; the stub reloads the length from `addr`.
          (match (resolve-val ctx blen)
            [(Var lid)
              (match (resolve-val ctx bidx)
                [(Var iid)
                  (let
                    [ir : i64 (array-ref ctx.regs iid)]
                    (when
                      (and
                        (= lid ldst)
                        (= (ty-w lt) 8)
                        (>= ir 0)
                        (!= addr.base mo.mir-rip-reg)
                        (imm32? addr.disp))
                      (mem!
                        b
                        mo.mir-op-cmp-mr
                        8
                        ir
                        addr.base
                        addr.idx
                        addr.scale
                        0
                        addr.disp)
                      (jcc-abort!
                        b
                        ctx
                        seq
                        tramps
                        6
                        cur
                        (+ load-ii 1)
                        (bit-or
                          (bit-or 1 (shl addr.base 8))
                          (bit-or
                            (bit-or (shl addr.idx 16) (shl addr.scale 24))
                            (shl (bit-and addr.disp 0xffffffff) 32))))
                      (return (+ load-ii 2))))]
                [_ unit])]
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
                [rl (resolve-val ctx (& lhs))]
                [rr (resolve-val ctx (& rhs))]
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
                    [other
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
                                  (packed-disp-ok? addr.base addr.disp))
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
                    [rl (resolve-val ctx (& lhs))]
                    [rr (resolve-val ctx (& rhs))]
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
          [addr : MirAddr (try-gep-addr b ctx pi base (& x) ety)]
          [disp : i64 (* c (bo.compiler-backend-type-size ctx.bases ety))]
          (when (or (not addr.ok) (not (addr-add-ok? addr disp))) (return -2))
          (set! addr.disp (+ addr.disp disp))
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
  [tail-direct? : bool]) : i64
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
    [pm : ParMoves (par-new (* ac 2))]
    [reads : i64 0]
    [pos : (__tl_dyn-array i64) (__tl_make-array i64 ac)]
    (call-words ctx.bases fa pi name ac (&mut pos))
    (for [i (it.range 0 ac)]
      (let
        [p : i64 (array-ref pos i)]
        [dki : i64 (pick (< p rcnt) 0 1)]
        [dvi : i64
          (if (< p rcnt)
            (abi.compiler-abi-gp-arg-register-id fa conv p)
            (+ stack-base (* (- p rcnt) 8)))]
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
        (when (and (= dki 0) (< dvi 0)) (return -1))
        (when (= dki 0) (set! reads (bit-or reads (rbit dvi))))
        (when
          (vgrp? (& ctx.tys) (& av))
          (match (& av)
            [(Var sid)
              (let
                [c1 : i64 (+ p 1)]
                [dk1 : i64 (pick (< c1 rcnt) 0 1)]
                [dv1 : i64
                  (if (< c1 rcnt)
                    (abi.compiler-abi-gp-arg-register-id fa conv c1)
                    (+ stack-base (* (- c1 rcnt) 8)))]
                (unless
                  (and
                    (or (= dk1 1) (>= dv1 0))
                    (par-add-gword! (&mut pm) ctx dki dvi sid 0)
                    (par-add-gword! (&mut pm) ctx dk1 dv1 sid 1))
                  (return -1))
                (when (= dk1 0) (set! reads (bit-or reads (rbit dv1)))))]
            [_ (return -1)])
          (continue))
        (unless
          (par-add-val! (&mut pm) ctx dki dvi arg-t (resolve-val ctx (& av)))
          (return -1))))
    (unless
      (par-flush! b ctx pi (&mut pm) (bit-or call-clob-gp (ctx-free-mask ctx)))
      (return -1))
    (when
      (and
        (>=
          (bc.compiler-backend-extern-call-info-fixed-count
            (bo.compiler-backend-index-extern-call-info pi name))
          0)
        (not ctx.win?))
      (mov! b mo.mir-op-mov-ri 8 r-rax 0 0 0)
      (set! reads (bit-or reads (rbit r-rax))))
    (bit-or reads (shl call-clob-gp 16))))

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
    [none : (__tl_dyn-array i64) (__tl_make-array i64 0)]
    [aw : i64
      (call-words
        ctx.bases
        fa
        pi
        name
        (ir.compiler-ir-call-args-count args)
        (&mut none))]
    [csym : String (bo.compiler-backend-call-symbol-index name plan pi)]
    [sid : i64 (mo.mir-fn-builder-intern-sym! b (& csym))]
    ;; What a callee that never returns clobbers reaches no caller.
    (match ty
      [(Never) unit]
      [_ (note-callee-ipra! ctx clob (& csym))])
    ;; Same word-count decision as `scan-fn` (groups take two positions).
    (when
      (and
        tail?
        (direct-tail-ok? fa pi ctx.has-alloc? ctx.in-stack-args name aw))
      (let
        [in-base : i64 (+ (+ 8 (* ctx.saved-cnt 8)) ctx.sub-bytes)]
        (let
          [regs : i64 (emit-call-args! b ctx fa pi name args ty in-base true)]
          (when (< regs 0) (return false))
          (emit-epilogue! b ctx)
          (call-br! b mo.mir-op-jmp-sym sid regs))
        (return true)))
    (let
      [conv : abi.CompilerCallConvention
        (regalloc.compiler-reg-direct-call-convention name)]
      [sh : i64 (abi.compiler-abi-outgoing-shadow-space fa conv)]
      [rt : i64 (ty-of ctx.bases pi ty true)]
      [c-ret? : bool
        (bo.compiler-backend-extern-call-info-c-abi?
          (bo.compiler-backend-index-extern-call-info pi name))]
      (let
        [regs : i64 (emit-call-args! b ctx fa pi name args ty sh false)]
        (when (< regs 0) (return false))
        ;; All argument reads are complete. This block ends at the call.
        (when ctx.pad-terminal? (rsp-sub-i! b 8))
        (call-br! b mo.mir-op-call-sym sid regs))
      (when (and c-ret? (ty-b? rt)) (mov! b mo.mir-op-mov-zx 1 r-rax r-rax 0 0))
      (if tail?
        (begin
          (when
            (and (!= (bit-and rt 128) 0) (= (bit-and ctx.ret-ty 128) 0))
            (mov! b mo.mir-op-mov-ri 8 r-rax 0 0 0))
          (emit-epilogue! b ctx)
          (br! b mo.mir-op-ret 0 0)
          true)
        (cond
          [(grp? rt)
            (emit-gcopy! b ctx pi dst -1 r-rax abi.compiler-reg-id-rdx)]
          [(= (bit-and rt 128) 0)
            (if (reg-skip? (array-ref ctx.regs dst))
              true
              (store-var! b ctx dst r-rax))]
          [else true])))))

;; Target the same argument-free bump stub as the textual emitter.
(define (lower-fast-alloc!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [clob : (&mut ClobberAcc)]
  [dst : i64]
  [size : i64]) : bool
  (let
    [sym : String (bc.compiler-backend-fast-alloc-symbol pi.backend-state size)]
    (note-callee-ipra! ctx clob (& sym))
    (br! b mo.mir-op-call-sym 0 (mo.mir-fn-builder-intern-sym! b (& sym)))
    (if (reg-skip? (array-ref ctx.regs dst))
      true
      (store-var! b ctx dst r-rax))))

(define (alloc-zero-count [seq : (& ir.CompilerIrBlockSeq)]) : i64
  (let
    [n : i64 0]
    (for [bi (it.range 0 seq.len)]
      (match (& (array-ref seq.slots bi))
        [(Block _ instrs)
          (for [j (it.range 1 instrs.len)]
            (when
              (bc.compiler-backend-alloc-zero-pair?
                (& (array-ref instrs.slots (- j 1)))
                (& (array-ref instrs.slots j)))
              (+= n 1)))]))
    n))

;; Located abort sites of `seq`: BoundsCheck label `l` -> key `2l`, Div/Mod or
;; variable shift dst `d` -> `2d+1`; value `path-id << 32 | row location`.
(define (abort-site-key [ins : (& ir.CompilerIrInstr)]) : i64
  (match ins
    [(BoundsCheck _ _ l) (* l 2)]
    [(BinOp d op _ r _)
      (if (or
        (match op
          [(or (Div) (Mod)) true]
          [_ false])
        (and
          (ir.compiler-ir-binop-shift? op)
          (match r
            [(I64 _) false]
            [_ true])))
        (+ (* d 2) 1)
        -1)]
    [_ -1]))

(define (abort-site-val
  [spans : (& ir.CompilerSourceSpans)]
  [ispans : (& ir.CompilerSourceSpansInstrEntryList)]
  [fname : i64]
  [ins : (& ir.CompilerIrInstr)]) : i64
  (match (if (> ispans.len 0)
    (ir.compiler-source-spans-instr-entries-lookup-location
      ispans
      (ir.compiler-ir-symbol-typed-id fname)
      ins)
    (ir.compiler-source-spans-lookup-instr-location
      spans
      (ir.compiler-ir-symbol-typed-id fname)
      ins))
    [(Some loc)
      (if (> loc.path-id 0)
        (bit-or
          (shl loc.path-id 32)
          (bsc.compiler-backend-abort-row-location
            (ast.ast-source-span-start-line loc.span)
            (ast.ast-source-span-start-col loc.span)))
        -1)]
    [(No) -1]))

(define (abort-sites
  [spans : (& ir.CompilerSourceSpans)]
  [ispans : (& ir.CompilerSourceSpansInstrEntryList)]
  [fname : i64]
  [seq : (& ir.CompilerIrBlockSeq)]) : lmap.Map
  (let
    [m : lmap.Map (lmap.with-capacity 4)]
    (when
      (> (ir.compiler-source-spans-instr-count spans) 0)
      (for [bi (it.range 0 seq.len)]
        (match (& (array-ref seq.slots bi))
          [(Block _ instrs)
            (for [ii (it.range 0 instrs.len)]
              (let
                [key : i64 (abort-site-key (& (array-ref instrs.slots ii)))]
                (when
                  (>= key 0)
                  (let
                    [v : i64
                      (abort-site-val
                        spans
                        ispans
                        fname
                        (& (array-ref instrs.slots ii)))]
                    (when (>= v 0) (lmap.insert-ref! (&mut m) key v))))))])))
    m))

;; Cold abort stub tail: a located site calls the object's
;; `.L_tl_abort_<kind>` entry (Platform args already set) and
;; records its row; an unlocated one calls the plain handler with no args.
(define (emit-abort-call!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [site : i64]
  [kind : i64]
  [args : i64]) : unit
  (let
    [handler : String
      (cond
        [(= kind 1) "tl_oob_abort_at"]
        [(= kind 2) "tl_div_abort_at"]
        [else "tl_shift_abort_at"])]
    (when ctx.win? (rsp-sub-i! b 32))
    (if (< site 0)
      (let
        [sym : String
          (bo.compiler-backend-call-symbol-index
            (cond
              [(= kind 1) cbi.compiler-builtin-id-tl-oob-abort]
              [(= kind 2) cbi.compiler-builtin-id-tl-div-abort]
              [else cbi.compiler-builtin-id-tl-shift-abort])
            plan
            pi)]
        (br! b mo.mir-op-call-sym 0 (mo.mir-fn-builder-intern-sym! b (& sym))))
      (let
        [st : bs.CompilerBackendState pi.backend-state]
        [path : String
          (bs.compiler-backend-remap-debug-path
            st
            (ci.intern-compat-state-str
              (bs.compiler-backend-state-intern st)
              (shr site 32)))]
        [entry : String (str.concat ".L_tl_abort_" (& handler))]
        (call-br!
          b
          mo.mir-op-call-sym
          (mo.mir-fn-builder-intern-sym! b (& entry))
          (bit-or args (shl caller-gp-mask 16)))
        (mo.mir-fn-builder-add-abort-row!
          b
          kind
          (bit-and site 0xffffffff)
          (&
            (str.concat
              ".L_tl_abort_path_"
              (& (bo.compiler-backend-string-label-suffix (& path)))))
          (& path))
        (mo.mir-fn-builder-intern-sym! b (& handler))
        unit))))

;; Bounds stubs pass (index, length); div stubs pass the staged dividend
;; (%rax) and divisor register (`aux & 0xff`), normalized from type `aux >> 8`;
;; shift stubs pass the count staged in %rcx, the operand width in bits and
;; whether the count is unsigned.
(define (emit-abort-stub!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [fa : abi.CompilerRegTargetAbi]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tr : PhiTramp]) : bool
  (match (& (array-ref seq.slots tr.from-lbl))
    [(Block _ instrs)
      (let
        [ins (& (array-ref instrs.slots tr.dst-bi))]
        [key : i64 (abort-site-key ins)]
        [kind : i64
          (match ins
            [(BoundsCheck _ _ _) 1]
            [(BinOp _ op _ _ _)
              (if (ir.compiler-ir-binop-shift? op)
                4
                2)]
            [_ 2])]
        [site : i64
          (lmap.lookup-value-or (lmap.get-borrowed (& ctx.sites) key) -1)]
        [r1 : i64 (abi.compiler-abi-gp-arg-register-id fa (Platform) 1)]
        [r2 : i64 (abi.compiler-abi-gp-arg-register-id fa (Platform) 2)]
        [args : i64 (bit-or (rbit r1) (rbit r2))]
        [pm : ParMoves (par-new 2)]
        (when (< key 0) (return false))
        (when
          (>= site 0)
          (when ctx.fsec? (return false))
          (match ins
            [(BinOp _ op _ _ ty)
              (when
                (= kind 4)
                (let
                  [cnt-ty : ast.AstType
                    (ir.compiler-ir-binop-shift-count-type op)]
                  [ct : i64 (ty-of ctx.bases pi (& cnt-ty) false)]
                  [r3 : i64
                    (abi.compiler-abi-gp-arg-register-id fa (Platform) 3)]
                  ;; On SysV the flag's register is %rcx: it is written last.
                  (extend! b abi.compiler-reg-id-rcx r1 ct)
                  (mov!
                    b
                    mo.mir-op-mov-ri
                    8
                    r2
                    0
                    0
                    (* (ty-w (cty ctx pi ty)) 8))
                  (mov! b mo.mir-op-mov-ri 8 r3 0 0 (pick (= (ty-s ct) 0) 1 0))
                  (emit-abort-call!
                    b
                    ctx
                    plan
                    pi
                    site
                    kind
                    (bit-or args (rbit r3)))
                  (return true)))]
            [_ unit])
          (match ins
            [(BoundsCheck idx len _)
              (if (= (bit-and tr.aux 1) 0)
                (unless
                  (par-add-val! (&mut pm) ctx 0 r2 24 (resolve-val ctx len))
                  (return false))
                ;; Fused length: reload it from the compared memory operand.
                (let
                  [base : i64 (bit-and (shr tr.aux 8) 0xff)]
                  [ix : i64 (bit-and (shr tr.aux 16) 0xff)]
                  [busy : i64
                    (bit-or
                      (bit-or (shl 1 r1) (shl 1 r2))
                      (bit-or
                        (shl 1 base)
                        (bit-or
                          (if (< ix 16)
                            (shl 1 ix)
                            0)
                          (match (resolve-val ctx idx)
                            [(Var iid)
                              (if (>= (array-ref ctx.regs iid) 0)
                                (shl 1 (array-ref ctx.regs iid))
                                0)]
                            [_ 0]))))]
                  [tmp : i64
                    (first-free (bit-and (ctx-free-mask ctx) (bit-not busy)))]
                  (when (< tmp 0) (return false))
                  (mem!
                    b
                    mo.mir-op-load
                    8
                    tmp
                    base
                    ix
                    (bit-and (shr tr.aux 24) 0xff)
                    0
                    (cast (cast (shr tr.aux 32) : i32) : i64))
                  (par-add-loc! (&mut pm) 0 r2 0 tmp)
                  (set!
                    pm.dst-rm
                    (bit-or pm.dst-rm (bit-or (shl 1 r2) (shl 1 tmp))))))
              (unless
                (par-add-val! (&mut pm) ctx 0 r1 24 (resolve-val ctx idx))
                (return false))]
            [_
              (par-add-loc! (&mut pm) 0 r1 0 r-rax)
              (par-add-loc! (&mut pm) 0 r2 0 (bit-and tr.aux 0xff))
              (set! pm.dst-rm (bit-or (shl 1 r1) (shl 1 r2)))])
          (unless
            (par-flush!
              b
              ctx
              pi
              (&mut pm)
              (bit-and (ctx-free-mask ctx) (bit-not pm.dst-rm)))
            (return false))
          (when
            (= kind 2)
            (extend! b r1 r1 (shr tr.aux 8))
            (extend! b r2 r2 (shr tr.aux 8))))
        (emit-abort-call! b ctx plan pi site kind args)
        true)]))

;; Jump to a new cold abort stub for instruction `ii` when `cc` fails.
(define (jcc-abort!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [seq : (& ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [cc : i64]
  [cur : i64]
  [ii : i64]
  [aux : i64]) : unit
  (let
    [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
    (phi_tramps.push-ref!
      tramps
      (PhiTramp (array-ref ctx.order (- cur ctx.boff)) ii tid true aux))
    (br! b mo.mir-op-jcc cc tid)))

;; Forward inline copy: 16-byte `movups` chunks through %xmm2, then an
;; 8/4/2/1-byte GP tail (legacy `emit-copy-bytes-chunks-inline`). A deferred
;; pointer is addressed in place.
(define (copy-addr!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [v : (& c ir.CompilerIrValue)]
  [scr : i64]) : MirAddr
  (match v
    [(Var id) (when (deferred? ctx id) (return (array-ref ctx.daddr id)))]
    [_ unit])
  (let
    [r : i64 (load-ptr! b ctx pi v scr)]
    (if (< r 0)
      (no-addr)
      (MirAddr true r no-reg 0 0))))

(define (addr-mask [a : MirAddr]) : i64
  (bit-or
    (if (< a.base 16)
      (shl 1 a.base)
      0)
    (if (< a.idx 16)
      (shl 1 a.idx)
      0)))

(define (blk-in-loop?
  [ctx : (& LeafCtx)]
  [seq : (& ir.CompilerIrBlockSeq)]
  [bi : i64]) : bool
  (for [k (it.range bi seq.len)]
    (match (& (array-ref seq.slots k))
      [(Block _ instrs)
        (when
          (> instrs.len 0)
          (let
            [back? : bool
              (match (& (array-ref instrs.slots (- instrs.len 1)))
                [(Jump t) (<= (lbl-blk ctx t) bi)]
                [(or (Branch _ t f) (TotalEnumBranch _ t f))
                  (or (<= (lbl-blk ctx t) bi) (<= (lbl-blk ctx f) bi))]
                [_ false])]
            (when back? (return true))))]))
  false)

;; Whether legacy would share this copy (size thresholds and program-wide site
;; census): as a `tl_copy_chunks_N` thunk, or in a closed -O2 image by the
;; outliner, which shares the runs that do repeat.
(define (copy-shared?
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [cur : i64]
  [size : i64]) : bool
  (let
    [st : bs.CompilerBackendState pi.backend-state]
    [o2? : bool (bs.compiler-backend-state-scalar-registers-enabled? st)]
    [os? : bool (bs.compiler-backend-state-optimize-for-size? st)]
    [sites : i64
      (cond [(or (>= size 64) os? o2?) 2] [(>= size 56) 8] [else 32])]
    (and
      ctx.calls?
      (= (% size 4) 0)
      (>= size 32)
      (>= (bsc.compiler-backend-copy-thunk-size-count st size) sites)
      (>=
        size
        (cond
          [os? 32]
          [(blk-in-loop? ctx seq (array-ref ctx.order (- cur ctx.boff))) 64]
          [o2? 32]
          [else 48])))))

;; Call the thunk legacy would share for this copy, registered with the legacy
;; key and canonical body; its XMM mask joins the summary. Returns 1 when
;; emitted, 0 when the copy stays inline, -1 on failure.
(define (try-copy-thunk!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [clob : (&mut ClobberAcc)]
  [dv : (& c ir.CompilerIrValue)]
  [sv : (& c ir.CompilerIrValue)]
  [size : i64]) : i64
  (let
    [st : bs.CompilerBackendState pi.backend-state]
    (when
      (>=
        (bsc.compiler-backend-state-copy-thunk-count st)
        bsc.compiler-backend-copy-thunk-capacity)
      (return 0))
    (let
      [da : MirAddr (copy-addr! b ctx pi dv ctx.s1)]
      [dr : i64
        (cond
          [(not da.ok) -1]
          [(= da.idx no-reg) da.base]
          [else
            (lea-addr! b ctx.s1 da)
            ctx.s1])]
      [bias : i64 (pick (and da.ok (= da.idx no-reg)) da.disp 0)]
      [s2 : i64 (pick (= dr ctx.s1) ctx.s2 ctx.s1)]
      [sa : MirAddr
        (if (>= dr 0)
          (copy-addr! b ctx pi sv s2)
          (no-addr))]
      [sr : i64
        (cond
          [(not sa.ok) -1]
          [(and (= sa.idx no-reg) (= sa.disp 0)) sa.base]
          [(< s2 0) -1]
          [else
            (lea-addr! b s2 sa)
            s2])]
      [xmm : String "%xmm2-5"]
      (unless (and (gp-home-ok? sr) (gp-home-ok? dr)) (return -1))
      (let
        [srcs : String (abi.compiler-abi-register-spelling sr)]
        [dsts : String (abi.compiler-abi-register-spelling dr)]
        [key : String
          (str_cat.str-cat
            (str.int->string size)
            "|"
            srcs
            "|"
            dsts
            "|"
            (str.int->string bias)
            "|"
            xmm)]
        [pend : i64 b.thunk-keys.len]
        [seen (bsc.compiler-backend-state-copy-thunks st)]
        [n : i64
          (thunk_map.lookup-value-or
            (thunk_map.get-borrowed (& seen) (& key))
            -1)]
        [mask : i64 0]
        (if (>= n 0)
          (set! mask (bs.compiler-backend-state-copy-thunk-xmm-mask st n))
          ;; A new thunk is registered at commit: until then its index is the
          ;; next free one after this function's other pending thunks.
          (begin
            (for [i (it.range 0 pend)]
              (when
                (str.eq (& (array-ref b.thunk-keys.slots i)) (& key))
                (set! n (+ (bsc.compiler-backend-state-copy-thunk-count st) i))
                (set!
                  mask
                  (bsc.compiler-backend-copy-thunk-key-xmm-mask
                    (& key)
                    (& (array-ref b.thunk-bodies.slots i))))))
            (when
              (< n 0)
              (when
                (>=
                  (+ (bsc.compiler-backend-state-copy-thunk-count st) pend)
                  bsc.compiler-backend-copy-thunk-capacity)
                (return -1))
              (let
                [body : String
                  (bsc.compiler-backend-emit-copy-bytes-chunks-canonical
                    (& dsts)
                    (& srcs)
                    (& xmm)
                    0
                    size
                    bias)]
                (set!
                  n
                  (+ (bsc.compiler-backend-state-copy-thunk-count st) pend))
                (set!
                  mask
                  (bsc.compiler-backend-copy-thunk-key-xmm-mask
                    (& key)
                    (& body)))
                (mo.mir-fn-builder-add-thunk! b (& key) (& body))))))
        (if (< mask 0)
          (set! clob.fail-closed? true)
          (set! clob.xmm (bit-or clob.xmm mask)))
        (br!
          b
          mo.mir-op-call-sym
          0
          (mo.mir-fn-builder-intern-sym!
            b
            (& (str.concat "tl_copy_chunks_" (& (str.int->string n))))))
        1))))

(define (emit-copy-bytes!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [clob : (&mut ClobberAcc)]
  [cur : i64]
  [dv : (& c ir.CompilerIrValue)]
  [sv : (& c ir.CompilerIrValue)]
  [size : i64]) : bool
  (when (<= size 0) (return true))
  (let
    [shared? : bool (copy-shared? ctx pi seq cur size)]
    [mark : i64
      (if (and
        shared?
        ctx.o2?
        (bs.compiler-backend-state-closed-executable? pi.backend-state))
        mo.mir-xmm-copy-flag
        0)]
    (when
      (and shared? (= mark 0))
      (let
        [th : i64 (try-copy-thunk! b ctx pi clob dv sv size)]
        (when (!= th 0) (return (> th 0)))))
    (or
      (and (!= mark 0) (emit-canonical-copy! b ctx pi dv sv size))
      (emit-inline-copy! b ctx pi dv sv size mark))))

;; A shared copy of three or more 16-byte moves runs from one free register to
;; another, as legacy thunks do, so copies of one size spell alike and the
;; outliner shares them. The last move overlaps the one before it when the size
;; is no multiple of 16. Returns false, emitting nothing, without two registers.
(define (emit-canonical-copy!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dv : (& c ir.CompilerIrValue)]
  [sv : (& c ir.CompilerIrValue)]
  [size : i64]) : bool
  (let
    [free : i64 (ctx-free-mask ctx)]
    [rd : i64 (last-free free)]
    [rs : i64
      (if (< rd 0)
        -1
        (last-free (bit-and free (bit-not (shl 1 rd)))))]
    [start : i64 b.instrs.len]
    (when (or (< rs 0) (< size 48)) (return false))
    (let
      [da : MirAddr (copy-addr! b ctx pi dv rd)]
      (when da.ok (lea-addr! b rd da))
      (let
        [sa : MirAddr
          (if da.ok
            (copy-addr! b ctx pi sv rs)
            (no-addr))]
        (unless
          (and sa.ok (= (bit-and (addr-mask sa) (shl 1 rd)) 0))
          (set! b.instrs.len start)
          (return false))
        (lea-addr! b rs sa)
        (copy-chunks!
          b
          (MirAddr true rd no-reg 0 0)
          (MirAddr true rs no-reg 0 0)
          -1
          size
          mo.mir-xmm-copy-flag)
        true))))

(define (emit-inline-copy!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [dv : (& c ir.CompilerIrValue)]
  [sv : (& c ir.CompilerIrValue)]
  [size : i64]
  [flags : i64]) : bool
  (let
    [da : MirAddr (copy-addr! b ctx pi dv ctx.s1)]
    [sa : MirAddr
      (if da.ok
        (copy-addr! b ctx pi sv (pick (= da.base ctx.s1) ctx.s2 ctx.s1))
        (no-addr))]
    [gp : i64
      (if sa.ok
        (first-free
          (bit-and
            (ctx-free-mask ctx)
            (bit-not (bit-or (addr-mask da) (addr-mask sa)))))
        -1)]
    (when
      (or
        (not sa.ok)
        (and (< gp 0) (< size 16))
        (not (addr-add-ok? da size))
        (not (addr-add-ok? sa size)))
      (return false))
    (copy-chunks! b da sa gp size flags)
    true))

;; With no GP scratch, load both overlapping tail vectors before either
;; store. The shared copy form uses this same order for every site.
(define (copy-chunks!
  [b : (&mut mo.MirFnBuilder)]
  [da : MirAddr]
  [sa : MirAddr]
  [gp : i64]
  [size : i64]
  [flags : i64]) : unit
  (let
    [off : i64 0]
    (while (>= (- size off) 16)
      (mem!
        b
        mo.mir-op-load-xmm
        16
        2
        sa.base
        sa.idx
        sa.scale
        flags
        (+ sa.disp off))
      (let
        [tail? : bool (and (< gp 0) (> (- size off) 16) (< (- size off) 32))]
        (when
          tail?
          (mem!
            b
            mo.mir-op-load-xmm
            16
            3
            sa.base
            sa.idx
            sa.scale
            flags
            (+ sa.disp (- size 16))))
        (mem!
          b
          mo.mir-op-store-xmm
          16
          da.idx
          da.base
          2
          da.scale
          flags
          (+ da.disp off))
        (+= off 16)
        (when
          tail?
          (mem!
            b
            mo.mir-op-store-xmm
            16
            da.idx
            da.base
            3
            da.scale
            flags
            (+ da.disp (- size 16)))
          (set! off size))))
    (while (< off size)
      (let
        [c : i64 (bsc.compiler-backend-copy-chunk-size (- size off))]
        (mem! b mo.mir-op-load c gp sa.base sa.idx sa.scale 0 (+ sa.disp off))
        (mem!
          b
          mo.mir-op-store-r
          c
          da.idx
          da.base
          gp
          da.scale
          0
          (+ da.disp off))
        (+= off c)))
    unit))

;; Eligibility rule (narrow): a switch with three or more arms that end in a
;; Jump to one small Phi join block that branches or returns, or with three or
;; more case targets that are small Phi merge blocks ending in a Jump, stays on
;; the legacy path. The legacy layout threads and duplicates those joins into
;; every arm, which MIR block layout does not do. Temporary: it only matches
;; the legacy layout until MIR block layout duplicates small joins itself.
(define (switch-join-dup?
  [ctx : (& LeafCtx)]
  [seq : (& ir.CompilerIrBlockSeq)]
  [cases : (& ir.CompilerIrSwitchCaseSeq)]) : bool
  (let
    [join : i64 -1]
    [arms : i64 0]
    [merges : i64 0]
    (for [k (it.range 0 cases.len)]
      (match (& (array-ref cases.slots k))
        [(Case _ cl)
          (let
            [tb : i64 (lbl-blk ctx cl)]
            (when (< tb 0) (return false))
            (match (& (array-ref seq.slots tb))
              [(Block _ instrs)
                (when
                  (> instrs.len 0)
                  (match (& (array-ref instrs.slots (- instrs.len 1)))
                    [(Jump jl)
                      (let
                        [jb : i64 (lbl-blk ctx jl)]
                        (when
                          (and
                            (> (array-ref ctx.blk-phi-end tb) 0)
                            (<= instrs.len 4))
                          (+= merges 1))
                        (when
                          (and (>= jb 0) (or (< join 0) (= join jb)))
                          (set! join jb)
                          (+= arms 1)))]
                    [_ unit]))]))]))
    (when (>= merges 3) (return true))
    (and
      (>= arms 3)
      (> (array-ref ctx.blk-phi-end join) 0)
      (match (& (array-ref seq.slots join))
        [(Block _ instrs)
          (and
            (<= instrs.len 4)
            (match (& (array-ref instrs.slots (- instrs.len 1)))
              [(or (Branch _ _ _) (TotalEnumBranch _ _ _) (Return _)) true]
              [_ false]))]))))

(define (total-trap?
  [ctx : (& LeafCtx)]
  [seq : (& ir.CompilerIrBlockSeq)]
  [label : i64]
  [trap : i64]
  [fuel : i64]) : bool
  (let
    [bi : i64 (lbl-blk ctx label)]
    (when
      (or (<= fuel 0) (< bi 0) (= trap (ir.compiler-ir-label-none)))
      (return false))
    (match (& (array-ref seq.slots bi))
      [(Block _ instrs)
        (if (= label trap)
          (bc.compiler-backend-total-switch-trap-instrs? instrs label)
          (and
            (= instrs.len 1)
            (match (& (array-ref instrs.slots 0))
              [(Jump t)
                (and (!= t label) (total-trap? ctx seq t trap (- fuel 1)))]
              [_ false])))])))

;; Dense-table dispatch through the legacy prefix table
;; (`compiler-backend-emit-switch-tables-functions-into`): its entries name
;; the legacy case labels, which the MIR blocks (or Phi edge blocks) take.
(define (lower-switch!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [from-lbl : i64]
  [idx : (& c ir.CompilerIrValue)]
  [base : i64]
  [cases : (& c ir.CompilerIrSwitchCaseSeq)]
  [dl : i64]
  [trap : i64]) : bool
  (let
    [n : i64 cases.len]
    [s1 : i64 ctx.s1]
    [s2 : i64 ctx.s2]
    [abs? : bool
      (bs.compiler-backend-state-absolute-switch-ok? pi.backend-state)]
    [scope : String (bf.compiler-backend-function-label-scope pi ctx.fname)]
    [rv : (& c ir.CompilerIrValue) (resolve-val ctx idx)]
    [t0 : i64
      (match rv
        [(Var id) (array-ref ctx.tys id)]
        [_ 24])]
    [t : i64 (pick (= (ty-w t0) 0) 24 t0)]
    [vr : i64
      (match rv
        [(Var id) (array-ref ctx.regs id)]
        [_ -1])]
    (when
      (or
        (= n 0)
        ctx.fsec?
        (< s1 0)
        (and (or ctx.compact? (not abs?)) (< s2 0))
        (not (imm32? base))
        (not (bf.compiler-backend-switch-cases-contiguous-from? cases base))
        (switch-join-dup? ctx seq cases))
      (return false))
    (let
      ;; A wide index whose only use is this dispatch is rebased, indexed and
      ;; jumped through in place, as the legacy dying-index form does.
      [own? : bool
        (and
          (>= vr 0)
          (= (ty-w t) 8)
          (match rv
            [(Var id) (= (array-ref ctx.uses id) 1)]
            [_ false]))]
      [ir : i64
        (pick (and (>= vr 0) (= (ty-w t) 8) (or own? (= base 0))) vr s1)]
      [tg : i64 (pick own? vr s1)]
      (when
        (= ir s1)
        (if (>= vr 0)
          (extend! b vr s1 t)
          (unless (load! b ctx pi rv t s1) (return false)))
        (when (and (< (ty-w t) 8) (< vr 0)) (extend! b s1 s1 t)))
      (cond
        [(= base 0) unit]
        [(= base 1) (alu! b mo.mir-op-dec 8 0 ir 0 0)]
        [(= base -1) (alu! b mo.mir-op-inc 8 0 ir 0 0)]
        [else (alu! b mo.mir-op-alu-ri 8 mo.mir-alu-sub ir 0 base)])
      (unless
        (and
          (= base 0)
          (> n 0)
          (bf.compiler-backend-switch-cases-contiguous-from? cases 0)
          (total-trap? ctx seq dl trap 8))
        (let
          [db : i64 (lbl-blk ctx dl)]
          (when (< db 0) (return false))
          (cmp! b mo.mir-op-cmp-ri 8 ir 0 (- n 1))
          (if (> (array-ref ctx.blk-phi-end db) 0)
            (let
              [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
              (phi_tramps.push-ref! tramps (PhiTramp from-lbl db tid false 0))
              (br! b mo.mir-op-jcc 7 tid))
            (br! b mo.mir-op-jcc 7 (blk-lbl ctx db)))))
      (let
        [tbl : i64
          (mo.mir-fn-builder-intern-sym!
            b
            (&
              (bf.compiler-backend-switch-table-label
                (str.copy (& scope))
                from-lbl)))]
        [sc : i64 (pick ctx.compact? 1 2)]
        (cond
          [(and abs? (not ctx.compact?))
            (mem! b mo.mir-op-load-sym-idx 4 tg 0 ir sc 0 tbl)]
          [abs? (mem! b mo.mir-op-load-sym-idx 2 tg 0 ir sc 0 tbl)]
          [else
            (mov! b mo.mir-op-lea-sym 8 s2 0 0 tbl)
            (mem! b mo.mir-op-load (pick ctx.compact? 2 4) tg s2 ir sc 1 0)])
        (if ctx.compact?
          (let
            [bl : i64
              (mo.mir-fn-builder-intern-sym!
                b
                (&
                  (bf.compiler-backend-switch-base-label
                    (str.copy (& scope))
                    from-lbl)))]
            (br! b mo.mir-op-label 0 bl)
            (mov! b mo.mir-op-lea-sym 8 s2 0 0 bl)
            (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-add tg s2 0))
          (unless abs? (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-add tg s2 0)))
        (mo.mir-fn-builder-push-instr! b mo.mir-op-jmp-r 8 0 0 tg 0 0 0 0))
      (for [k (it.range 0 n)]
        (match (& (array-ref cases.slots k))
          [(Case tag cl)
            (let
              [tb : i64 (lbl-blk ctx cl)]
              (when (< tb 0) (return false))
              (let
                [edge? : bool (> (array-ref ctx.blk-phi-end tb) 0)]
                [blk : i64
                  (if edge?
                    (let
                      [tid : i64 (+ (+ seq.len ctx.boff) tramps.len)]
                      (phi_tramps.push-ref!
                        tramps
                        (PhiTramp from-lbl tb tid false 0))
                      tid)
                    (blk-lbl ctx tb))]
                [nm : String
                  (bo.compiler-backend-asm-label
                    (& scope)
                    (if edge?
                      (bf.compiler-backend-switch-case-edge-label from-lbl tag)
                      cl))]
                (br!
                  b
                  mo.mir-op-blk-label
                  0
                  (bit-or (shl (mo.mir-fn-builder-intern-sym! b (& nm)) 20) blk))))]))
      true)))

;; 1 Div, 2 Mod, 3 SafeDiv, 4 SafeMod, else 0.
(define (divmod-kind [op : (& ir.CompilerIrBinOp)]) : i64
  (match op
    [(Div) 1]
    [(Mod) 2]
    [(SafeDiv) 3]
    [(SafeMod) 4]
    [_ 0]))

;; `dst <- q*|d|` subtracted from the saved dividend in `xs`, result in `out`.
(define (emit-rem-from-q!
  [b : (&mut mo.MirFnBuilder)]
  [q : i64]
  [d : i64]
  [xs : i64]
  [out : i64]
  [scr : i64]) : unit
  (if (imm32? d)
    (alu! b mo.mir-op-imul-ri 8 0 q q d)
    (begin
      (mov! b mo.mir-op-mov-ri 8 scr 0 0 d)
      (alu! b mo.mir-op-imul-rr 8 0 q scr 0)))
  (when (!= out xs) (rr! b out xs))
  (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-sub out q 0))

;; Constant divisor `d` (normalized, safe): power-of-two or multiply-high
;; magic over the 64-bit extended dividend in %rax, `xs` = s2 keeps it.
;; Returns the result register, -1 to fail the function, -2 for no shape.
(define (emit-const-divmod!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [sgn : bool]
  [rem? : bool]
  [d : i64]) : i64
  (let
    [s1 : i64 ctx.s1]
    [xs : i64 ctx.s2]
    [ad : i64 (pick (and sgn (< d 0)) (- 0 d) d)]
    [neg? : bool (and sgn (< d 0))]
    [pow2? : bool (bsc.compiler-backend-u64-power-of-two? (cast ad : u64))]
    [k : i64 (bsc.compiler-backend-u64-log2 (cast ad : u64))]
    (when (or (< s1 0) (< xs 0)) (return -1))
    (cond
      [(= ad 1)
        (when rem? (mov! b mo.mir-op-mov-ri 8 r-rax 0 0 0))
        r-rax]
      [(and pow2? (not sgn))
        (if rem?
          (if (imm32? (- ad 1))
            (alu! b mo.mir-op-alu-ri 8 mo.mir-alu-and r-rax 0 (- ad 1))
            (begin
              (mov! b mo.mir-op-mov-ri 8 s1 0 0 (- ad 1))
              (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-and r-rax s1 0)))
          (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-shr r-rax 0 k))
        r-rax]
      [pow2?
        (when rem? (rr! b xs r-rax))
        (rr! b 2 r-rax)
        (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-sar 2 0 63)
        (if (imm32? (- ad 1))
          (alu! b mo.mir-op-alu-ri 8 mo.mir-alu-and 2 0 (- ad 1))
          (begin
            (mov! b mo.mir-op-mov-ri 8 s1 0 0 (- ad 1))
            (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-and 2 s1 0)))
        (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-add r-rax 2 0)
        (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-sar r-rax 0 k)
        (cond
          [rem?
            (emit-rem-from-q! b r-rax ad xs 2 s1)
            2]
          [else
            (when neg? (alu! b mo.mir-op-neg 8 0 r-rax 0 0))
            r-rax])]
      [sgn
        (let
          [plan : be_div.CompilerBackendSignedDivMagic
            (be_div.compiler-backend-signed-divisor-magic ad)]
          (rr! b xs r-rax)
          (mov! b mo.mir-op-mov-ri 8 s1 0 0 (cast plan.magic : i64))
          (mo.mir-fn-builder-push-instr!
            b
            mo.mir-op-muldiv
            8
            1
            r-rax
            s1
            0
            0
            0
            0)
          (when
            (bsc.compiler-backend-u64-high-bit? plan.magic)
            (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-add 2 xs 0))
          (when
            (> plan.shift 0)
            (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-sar 2 0 plan.shift))
          (rr! b r-rax xs)
          (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-sar r-rax 0 63)
          (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-sub 2 r-rax 0)
          (cond
            [rem?
              (emit-rem-from-q! b 2 ad xs r-rax s1)
              r-rax]
            [else
              (when neg? (alu! b mo.mir-op-neg 8 0 2 0 0))
              2]))]
      ;; An unsigned divisor with bit 63 set has no multiply-high magic (the
      ;; legacy expansion excludes it too): use the hardware divide.
      [(bsc.compiler-backend-u64-high-bit? (cast d : u64)) -2]
      [else
        (let
          [m : i64 0]
          [sh : i64 0]
          [down? : bool false]
          (match (be_div.compiler-backend-unsigned-divisor-magic (cast d : u64))
            [(RoundUp mg s)
              (set! m (cast mg : i64))
              (set! sh s)]
            [(RoundDown mg s)
              (set! m (cast mg : i64))
              (set! sh s)
              (set! down? true)]
            [(No) (return -2)])
          (when rem? (rr! b xs r-rax))
          (mov! b mo.mir-op-mov-ri 8 s1 0 0 m)
          (mo.mir-fn-builder-push-instr!
            b
            mo.mir-op-muldiv
            8
            0
            r-rax
            s1
            0
            0
            0
            0)
          (when
            down?
            (alu! b mo.mir-op-alu-rr 8 mo.mir-alu-add r-rax s1 0)
            (alu! b mo.mir-op-alu-ri 8 mo.mir-alu-adc 2 0 0))
          (when (> sh 0) (alu! b mo.mir-op-shift-imm 8 mo.mir-shift-shr 2 0 sh))
          (if rem?
            (begin
              (emit-rem-from-q! b 2 d xs r-rax s1)
              r-rax)
            2))])))

;; Div/Mod/SafeDiv/SafeMod: dividend staged in %rax (1/2-byte operands are
;; widened to 32 bits), divisor in a non-%rax/%rdx register, the zero and
;; signed-overflow guards (Div/Mod) jump to cold `tl_div_abort[_at]` stubs.
(define (emit-divmod!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& c LeafCtx)]
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& c ir.CompilerIrBlockSeq)]
  [tramps : (&mut phi_tramps.Vec)]
  [cur : i64]
  [ii : i64]
  [dst : i64]
  [kind : i64]
  [lhs : (& c ir.CompilerIrValue)]
  [rhs : (& c ir.CompilerIrValue)]
  [t : i64]) : bool
  (let
    [w : i64 (ty-w t)]
    [sgn : bool (= (ty-s t) 1)]
    [rem? : bool (or (= kind 2) (= kind 4))]
    [dw : i64 (pick (< w 4) 4 w)]
    [rl : (& c ir.CompilerIrValue) (resolve-val ctx lhs)]
    [rr : (& c ir.CompilerIrValue) (resolve-val ctx rhs)]
    [scr : i64 (pick (>= ctx.s2 0) ctx.s2 ctx.s1)]
    (when (or (< scr 0) (= w 0)) (return false))
    (match (const-val rr)
      [(Some raw)
        (let
          [d : i64 (norm-imm raw t)]
          (when
            (and (!= d 0) (or (not sgn) (!= d -1)))
            (unless (load! b ctx pi rl t r-rax) (return false))
            (when (< w 8) (extend! b r-rax r-rax t))
            (let
              [res : i64 (emit-const-divmod! b ctx sgn rem? d)]
              (when (= res -1) (return false))
              (when (>= res 0) (return (store-var! b ctx dst res))))))]
      [(None) unit])
    (let
      [vr : i64
        (match rr
          [(Var id) (array-ref ctx.regs id)]
          [_ -1])]
      [dvr : i64
        (if (and (>= vr 0) (>= w 4) (!= vr r-rax) (!= vr 2))
          vr
          scr)]
      (when
        (= dvr scr)
        (if (>= vr 0)
          (extend! b vr scr t)
          (begin
            (unless (load! b ctx pi rr t scr) (return false))
            (when (< w 8) (extend! b scr scr t)))))
      (unless (load! b ctx pi rl t r-rax) (return false))
      (when (< w 8) (extend! b r-rax r-rax t))
      (when
        (< kind 3)
        (cmp! b mo.mir-op-test-rr dw dvr dvr 0)
        (jcc-abort! b ctx seq tramps 4 cur ii (bit-or dvr (shl t 8)))
        (when
          sgn
          (let
            [lbl : i64 (mo.mir-fn-builder-new-label! b)]
            (cmp! b mo.mir-op-cmp-ri w r-rax 0 1)
            (mo.mir-fn-builder-push-instr!
              b
              mo.mir-op-jcc-local
              0
              1
              0
              0
              0
              0
              0
              lbl)
            (cmp! b mo.mir-op-cmp-ri w dvr 0 -1)
            (jcc-abort! b ctx seq tramps 4 cur ii (bit-or dvr (shl t 8)))
            (mo.mir-fn-builder-push-instr! b mo.mir-op-local 0 0 0 0 0 0 0 lbl))))
      (if sgn
        (mo.mir-fn-builder-push-instr! b mo.mir-op-cxt dw 0 2 0 0 0 0 0)
        (mov! b mo.mir-op-mov-ri 8 2 0 0 0))
      (mo.mir-fn-builder-push-instr!
        b
        mo.mir-op-muldiv
        dw
        (pick sgn 3 2)
        r-rax
        dvr
        0
        0
        0
        0)
      (store-var! b ctx dst (pick rem? 2 r-rax)))))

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
    [(Pack dst ws _)
      (let
        [dk : i64 (gdk ctx dst)]
        [pm : ParMoves (par-new 2)]
        (when (< dk 0) (return (+ ii 1)))
        (for [k (it.range 0 2)]
          (unless
            (par-add-val!
              (&mut pm)
              ctx
              dk
              (gdv ctx dst k)
              24
              (resolve-val ctx (& (array-ref ws.slots k))))
            (return -1)))
        (ok-next (par-flush! b ctx pi (&mut pm) (ctx-free-mask ctx)) ii))]
    [(Word dst src idx _)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [pm : ParMoves (par-new 1)]
        (when (reg-skip? dr) (return (+ ii 1)))
        (match src
          [(Var sid)
            (unless
              (par-add-gword!
                (&mut pm)
                ctx
                (pick (>= dr 0) 0 1)
                (if (>= dr 0)
                  dr
                  (array-ref ctx.slots dst))
                sid
                idx)
              (return -1))]
          [_ (return -1)])
        (ok-next (par-flush! b ctx pi (&mut pm) (ctx-free-mask ctx)) ii))]
    [(or (Mov dst src ty) (Bitcast dst src _ ty))
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx pi ty)]
        (when
          (grp? (array-ref ctx.tys dst))
          (return
            (match src
              [(Var sid) (ok-next (emit-gcopy! b ctx pi dst sid 0 0) ii)]
              [_ -1])))
        (when (reg-skip? dr) (return (+ ii 1)))
        (when (= t 0) (return -1))
        (if (>= dr 0)
          (ok-next (load! b ctx pi src t dr) ii)
          (let
            [rv (resolve-val ctx src)]
            [doff : i64 (array-ref ctx.slots dst)]
            (match rv
              [(Var sid)
                (let
                  [sr : i64 (array-ref ctx.regs sid)]
                  (when (>= sr 0) (rsp-store-r! b sr doff) (return (+ ii 1)))
                  ;; A coalesced copy already sits in its source's slot.
                  (when
                    (and
                      ctx.o2?
                      (= sr reg-spill)
                      (= (array-ref ctx.slots sid) doff))
                    (return (+ ii 1))))]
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
        [sym : String (bo.compiler-backend-global-symbol-index pi g)]
        [sid : i64 (mo.mir-fn-builder-intern-sym! b (& sym))]
        [addr (MirAddr true mo.mir-rip-reg no-reg 0 (shl sid 32))]
        (ok-next (emit-store-addr! b ctx pi addr val ty) ii))]
    [(Call dst name args ty)
      (let
        [fsz : i64 (fast-alloc-size plan pi name args ty)]
        (if (> fsz 0)
          ;; Legacy bumps inline in a loop block: leave those to it.
          (if (blk-in-loop? ctx seq (- cur ctx.boff))
            -1
            (ok-next (lower-fast-alloc! b ctx pi clob dst fsz) ii))
          (ok-next
            (lower-call! b ctx fa plan pi clob dst name args ty false)
            ii)))]
    [(TailCall name args ty)
      (ok-next (lower-call! b ctx fa plan pi clob -1 name args ty true) ii)]
    [(BinOp dst op lhs rhs ty)
      (let
        [dr : i64 (array-ref ctx.regs dst)]
        [t : i64 (cty ctx pi ty)]
        (when (or (reg-skip? dr) (deferred? ctx dst)) (return (+ ii 1)))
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
          [(> (divmod-kind op) 0)
            (ok-next
              (and
                (!= t 0)
                (emit-divmod!
                  b
                  ctx
                  pi
                  seq
                  tramps
                  cur
                  ii
                  dst
                  (divmod-kind op)
                  lhs
                  rhs
                  t))
              ii)]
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
              (unless
                (emit-shift! b ctx pi seq tramps cur ii op ty t treg lhs rhs)
                (return -1))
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
            ;; Mark boolean negation for drop-bool-nots!. Integer xor by 1
            ;; need not invert a zero test.
            [(Not)
              (mo.mir-fn-builder-push-instr!
                b
                mo.mir-op-alu-ri
                4
                mo.mir-alu-xor
                treg
                0
                0
                0
                1
                1)]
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
      (let
        [ga : MirAddr (rip-addr! b pi (resolve-val ctx ptr) 0)]
        (when
          ga.ok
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
              ga))))
      (match (resolve-val ctx ptr)
        [(Var _)
          (let
            [pa : MirAddr (var-addr ctx ptr)]
            (when
              pa.ok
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
                  pa))))]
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
          (when
            (grp? t)
            (return
              (ok-next (emit-gload! b ctx dst (MirAddr true brg no-reg 0 0)) ii)))
          (mem! b mo.mir-op-load (ty-w t) treg brg no-reg 0 (ty-s t) 0)
          (ok-next (store-var! b ctx dst treg) ii)))]
    [(or (StorePtr p v ty) (StoreOwned p v ty))
      (ok-next (emit-store! b ctx pi p v ty) ii)]
    [(Gep dst base off ety)
      (when (deferred? ctx dst) (return (+ ii 1)))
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
            (try-gep-addr b ctx pi base off ety))]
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
    [(CopyBytes dv sv size)
      (ok-next (emit-copy-bytes! b ctx pi seq clob cur dv sv size) ii)]
    [(Switch idx base cases dl)
      (ok-next
        (lower-switch!
          b
          ctx
          pi
          seq
          tramps
          from-lbl
          idx
          base
          cases
          dl
          (ir.compiler-ir-label-none))
        ii)]
    [(TotalEnumSwitch idx base cases dl trap)
      (ok-next
        (lower-switch! b ctx pi seq tramps from-lbl idx base cases dl trap)
        ii)]
    [(BoundsCheck idx len _)
      (let
        [lt : ir.CompilerIrBinOp (ir.CompilerIrBinOp.Lt)]
        [cc : i64 (emit-cmp! b ctx pi (& lt) idx len 40)]
        (when (< cc 0) (return -1))
        (jcc-abort! b ctx seq tramps (bit-xor cc 1) cur ii 0)
        (+ ii 1))]
    [(Jump tl)
      (let
        [tb : i64 (lbl-blk ctx tl)]
        (when (< tb 0) (return -1))
        (unless (emit-phi-edge! b ctx pi seq from-lbl tb) (return -1))
        (if (= (blk-lbl ctx tb) (+ cur 1))
          (+ ii 1)
          (ok-next (emit-jump-or-ret! b ctx pi seq tb) ii)))]
    [(or (Branch cond tl fl) (TotalEnumBranch cond tl fl))
      (let
        [tb : i64 (lbl-blk ctx tl)]
        [fb : i64 (lbl-blk ctx fl)]
        [rc (resolve-val ctx (& cond))]
        (when (or (< tb 0) (< fb 0)) (return -1))
        (match (const-val rc)
          [(Some n)
            (let
              [ch : i64 (pick (!= n 0) tb fb)]
              (unless (emit-phi-edge! b ctx pi seq from-lbl ch) (return -1))
              (emit-br! b 0 (blk-lbl ctx ch) (blk-lbl ctx ch) cur)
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
              ;; A global flag read in place.
              [(Global _)
                (when
                  (or (< ctx.s1 0) (not (load! b ctx pi rc 65 ctx.s1)))
                  (return -1))
                (cmp! b mo.mir-op-test-rr 1 ctx.s1 ctx.s1 0)
                (ok-next
                  (emit-phi-br! b ctx pi seq tramps from-lbl 5 tb fb cur)
                  ii)]
              [_ -1])]))]
    [(Return mv) (ok-next (emit-return! b ctx pi mv) ii)]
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
                  (not (grp? (array-ref scan.var-tys pid)))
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
            (and (not scan.has-alloc?) (<= non-addr 8) (<= scan.in-words rcnt))]
          [clim : i64
            (-
              (pick small-leaf? 8 (pick scan.var-shift? 6 7))
              (pick scan.var-div? 2 0))]
          [cnt : i64 0]
          [cc : i64 0]
          (for [p (it.range 0 params.len)]
            (match (& (array-ref params.slots p))
              [(Param _ _ pid)
                (when
                  (and
                    (< cnt clim)
                    (< (array-ref scan.ppos p) rcnt)
                    (array-ref scan.var-refs pid)
                    (not (array-ref scan.force-stack pid))
                    (not (grp? (array-ref scan.var-tys pid)))
                    (= (array-ref regs pid) reg-dead))
                  (let
                    [ar : i64
                      (abi.compiler-abi-gp-arg-register-id
                        fn-abi
                        (Internal)
                        (array-ref scan.ppos p))]
                    (when
                      (and
                        (>= ar 0)
                        (!= (bit-and caller-gp-mask (shl 1 ar)) 0)
                        (= (bit-and used (shl 1 ar)) 0)
                        (or
                          (not scan.var-shift?)
                          (!= ar abi.compiler-reg-id-rcx))
                        (or
                          (not scan.var-div?)
                          (= (bit-and ar-div-mask (shl 1 ar)) 0)))
                      (set! (array-ref regs pid) ar)
                      (set! used (bit-or used (shl 1 ar)))
                      (+= cnt 1))))]))
          (for [v (it.range 0 vars)]
            (when
              (and (array-ref scan.var-refs v) (= (array-ref regs v) reg-dead))
              (cond
                [(or
                    (array-ref scan.force-stack v)
                    (grp? (array-ref scan.var-tys v)))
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
                              (!= cand abi.compiler-reg-id-rcx))
                            (or
                              (not scan.var-div?)
                              (= (bit-and ar-div-mask (shl 1 cand)) 0)))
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
  [func : (& ir.CompilerIrFunction)]
  [framed? : bool]) : O2Plan
  (let
    ;; --debug frames keep %rbp for the frame chain.
    [pool? : bool
      (and framed? (not (bs.compiler-backend-state-debug-info? st)))]
    [cold-vars : i64
      (match func
        [(Function _ _ _ vars _ _ cold?) (pick (and pool? cold?) vars -1)])]
    ;; Framed code addresses its frame off %rsp, so %rbp is one more home; but
    ;; a large cold function keeps it to anchor the frame (the legacy rule).
    [_pool : unit
      (regalloc.compiler-reg-set-rbp-pool-enabled! (and pool? (< cold-vars 32)))]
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
            (regalloc.compiler-reg-plan-assignments (& splan)))
          (>= cold-vars 0))])))

(define (assign-o2-from-plan!
  [vars : i64]
  [scan : (& ScanInfo)]
  [asgn : regalloc.CompilerRegAssignmentTable]
  [regs : (&mut (__tl_dyn-array i64))]
  [regs1 : (&mut (__tl_dyn-array i64))]
  [remats : (&mut (__tl_dyn-array ir.CompilerIrValue))]
  [rloads : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [used : i64 0]
    (for [v (it.range 0 vars)]
      (when
        (array-ref scan.var-refs v)
        (cond
          [(array-ref scan.force-stack v) (set! (array-ref regs v) reg-spill)]
          [(grp? (array-ref scan.var-tys v))
            (match (regalloc.compiler-reg-assignment-table-lookup asgn v)
              [(Some (RegisterPair r0 r1))
                (when
                  (or (not (gp-home-ok? r0)) (not (gp-home-ok? r1)) (= r0 r1))
                  (return -1))
                (set! (array-ref regs v) r0)
                (set! (array-ref regs1 v) r1)
                (set! used (bit-or used (bit-or (shl 1 r0) (shl 1 r1))))]
              [(or (Some (Spill _)) (Some (SpillPair _ _)) (No))
                (set! (array-ref regs v) reg-spill)]
              [_ (return -1)])]
          [else
            (match (regalloc.compiler-reg-assignment-table-lookup asgn v)
              [(Some (Register r))
                (when
                  (or (< r 0) (>= r 16) (= r abi.compiler-reg-id-rsp))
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
              [_ (return -1)])])))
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

;; When the frame outgrows the slots `[rsp + disp8]` reaches above the
;; outgoing-argument area, the most-used spilled scalars take them first
;; (one pass keeping the best `room`); returns the bytes placed.
(define (place-hot-spills!
  [vars : i64]
  [scan : (& ScanInfo)]
  [regs : (& (__tl_dyn-array i64))]
  [slots : (&mut (__tl_dyn-array i64))]
  [done : (&mut (__tl_dyn-array bool))]) : i64
  (let
    [room : i64 (/ (- 128 scan.max-out-bytes) 8)]
    [top : (Array i64 16) (array 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)]
    [ntop : i64 0]
    [bytes : i64 0]
    (when (<= room 0) (return 0))
    (when (> room 16) (set! room 16))
    (for [v (it.range 0 vars)]
      (when
        (and (= (array-ref regs v) reg-spill) (not (array-ref done v)))
        (+= bytes (pick (grp? (array-ref scan.var-tys v)) 16 8))
        (let
          [c : i64 (array-ref scan.use-counts v)]
          (when
            (and
              (> c 0)
              (or
                (< ntop room)
                (> c (array-ref scan.use-counts (array-ref top (- ntop 1)))))
              (not (array-ref scan.force-stack v))
              (not (grp? (array-ref scan.var-tys v))))
            (let
              [k : i64 (pick (< ntop room) ntop (- ntop 1))]
              (while (and
                (> k 0)
                (> c (array-ref scan.use-counts (array-ref top (- k 1)))))
                (set! (array-ref top k) (array-ref top (- k 1)))
                (-= k 1))
              (set! (array-ref top k) v)
              (when (< ntop room) (+= ntop 1)))))))
    (when (<= bytes (* room 8)) (return 0))
    (for [k (it.range 0 ntop)]
      (set! (array-ref slots (array-ref top k)) (* k 8))
      (set! (array-ref done (array-ref top k)) true))
    (* ntop 8)))

;; A spilled address of a frame object (one `AddrOf` defines it) needs no
;; slot: each use computes it off %rsp, as the legacy coloring rematerializes
;; it. Takes such variables out of `regs`; returns their objects (else -1).
(define (frame-addr-srcs
  [seq : (& ir.CompilerIrBlockSeq)]
  [scan : (& ScanInfo)]
  [regs : (&mut (__tl_dyn-array i64))]) : (__tl_dyn-array i64)
  (let
    [vars : i64 (array-length (deref regs))]
    [srcs : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    [defs : (__tl_dyn-array i64) (__tl_make-array i64 vars)]
    (for [v (it.range 0 vars)]
      (set! (array-ref srcs v) -1)
      (set! (array-ref defs v) 0))
    (for [bi (it.range 0 seq.len)]
      (match (& (array-ref seq.slots bi))
        [(Block _ ins)
          (for [i (it.range 0 ins.len)]
            (let
              [d : i64 (ir.compiler-ir-instr-dst (& (array-ref ins.slots i)))]
              (when
                (var-ok? d vars)
                (+= (array-ref defs d) 1)
                (match (& (array-ref ins.slots i))
                  [(AddrOf _ src _) (set! (array-ref srcs d) src)]
                  [_ unit]))))]))
    (for [v (it.range 0 vars)]
      (let
        [src : i64 (array-ref srcs v)]
        (if (and
          (var-ok? src vars)
          (= (array-ref defs v) 1)
          (= (array-ref regs v) reg-spill)
          (= (array-ref regs src) reg-spill)
          (array-ref scan.force-stack src)
          (not (array-ref scan.force-stack v))
          (= (array-ref scan.addr-words v) 0))
          (set! (array-ref regs v) reg-dead)
          (set! (array-ref srcs v) -1))))
    srcs))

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
    (for [p (it.range 0 params.len)]
      (match (& (array-ref params.slots p))
        [(Param _ _ pid)
          (when
            (and
              (>= (array-ref scan.ppos p) in-reg-cnt)
              (= (array-ref regs pid) reg-spill)
              (not (array-ref scan.force-stack pid))
              (not (array-ref scan.var-written pid)))
            (set! (array-ref dparam pid) (- (array-ref scan.ppos p) in-reg-cnt))
            (set! (array-ref done pid) true))]))
    (set! cur-off (place-hot-spills! vars scan regs slots (&mut done)))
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
              (while (and
                (< (+ hi 1) vars)
                (array-ref in-range (+ hi 1))
                (not (grp? (array-ref scan.var-tys hi)))
                (not (grp? (array-ref scan.var-tys (+ hi 1)))))
                (+= hi 1))
              (let
                [w : i64 (+ (- hi lo) 1)]
                (for [k (it.range 0 w)]
                  (let
                    [vid : i64 (- hi k)]
                    (set! (array-ref slots vid) (+ cur-off (* k 8)))
                    (set! (array-ref done vid) true)))
                (+=
                  cur-off
                  (* w (pick (grp? (array-ref scan.var-tys lo)) 16 8)))
                (set! i (+ hi 1))))
            (+= i 1)))))
    (for [v (it.range 0 vars)]
      (when
        (and (not (array-ref done v)) (= (array-ref regs v) reg-spill))
        (set! (array-ref slots v) cur-off)
        (+= cur-off (pick (grp? (array-ref scan.var-tys v)) 16 8))))
    cur-off))

(define (emit-prologue!
  [b : (&mut mo.MirFnBuilder)]
  [win? : bool]
  [saved-regs : (& (Array i64 8))]
  [saved-cnt : i64]
  [fp? : bool]
  [sub-bytes : i64]
  [has-calls? : bool]) : unit
  (for [ci (it.range 0 saved-cnt)]
    (push-reg! b (array-ref saved-regs ci))
    (when (and fp? (= ci 0)) (rr! b r-rbp r-rsp)))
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
    (!= (cast ins.src1 : i64) mo.mir-rip-reg)
    (if (!= (cast ins.flags : i64) 0)
      (= (mo.mir-unpack-imm ins.imm (cast ins.width : i64)) 0)
      (= ins.imm 0))))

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
  [rem : i64]
  [xmm? : bool]) : i64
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
          (if (and xmm? (= w 8))
            (mk-ins mo.mir-op-store-xmm 8 no-reg base 4 0 cur)
            (mk-ins
              mo.mir-op-store-i
              w
              no-reg
              base
              0
              (pick (= cur 0) 0 1)
              (if (= cur 0)
                0
                (mo.mir-pack-disp-imm cur 0)))))
        (+= p 1)
        (+= cur w)
        (-= left w)))
    p))

(define (spill-reload? [st : mo.MirInstr] [ld : mo.MirInstr]) : bool
  (and
    (= (cast st.op : i64) mo.mir-op-store-r)
    (= (cast ld.op : i64) mo.mir-op-load)
    (= (cast st.width : i64) 8)
    (= (cast ld.width : i64) 8)
    (= (cast st.src1 : i64) r-rsp)
    (= (cast ld.src1 : i64) r-rsp)
    (= (cast st.dst : i64) no-reg)
    (= (cast ld.src2 : i64) no-reg)
    (= st.imm ld.imm)))

(define (compact-block!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [start : i64]
  [tails : (&mut TailEnds)]) : unit
  ;; A reload of the spill slot just stored is the stored register: a copy,
  ;; or nothing when it lands back in that register (dropped below).
  (for [i (it.range (+ start 1) (pick ctx.framed? b.instrs.len 0))]
    (let
      [st : mo.MirInstr (array-ref b.instrs.slots (- i 1))]
      (when
        (spill-reload? st (array-ref b.instrs.slots i))
        (set!
          (array-ref b.instrs.slots i)
          (mk-ins
            mo.mir-op-mov-rr
            8
            (cast (array-ref b.instrs.slots i).dst : i64)
            (cast st.src2 : i64)
            0
            0
            0)))))
  (let
    [end : i64 b.instrs.len]
    [wp : i64 start]
    [z32 : i64 0]
    [s32 : i64 0]
    [lc : i64 (mo.mir-fn-builder-loc-cursor b start)]
    [remap? : bool (< lc b.locs.len)]
    (for [i (it.range start end)]
      (when remap? (set! lc (mo.mir-fn-builder-remap-locs! b lc i wp)))
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        [w : i64 (cast ins.width : i64)]
        [d : i64 (cast ins.dst : i64)]
        [s1 : i64 (cast ins.src1 : i64)]
        [drop : bool
          (or
            (and ctx.framed? (= op mo.mir-op-mov-rr) (= w 8) (= d s1))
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
          (if (or (= op mo.mir-op-call-sym) (= op mo.mir-op-muldiv))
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
    (when remap? (set! lc (mo.mir-fn-builder-remap-locs! b lc end wp)))
    (set! b.instrs.len wp))
  (let
    [end : i64 b.instrs.len]
    [wp : i64 start]
    [i : i64 start]
    [xmm-zero? : bool false]
    [lc : i64 (mo.mir-fn-builder-loc-cursor b start)]
    [remap? : bool (< lc b.locs.len)]
    (while (< i end)
      (when remap? (set! lc (mo.mir-fn-builder-remap-locs! b lc i wp)))
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        (if (zero-store-ok? ins)
          (let
            [base : i64 (cast ins.src1 : i64)]
            [sdisp : i64 (mo.mir-instr-disp ins)]
            [edisp : i64 (+ sdisp (cast ins.width : i64))]
            [j : i64 (+ i 1)]
            (while (< j end)
              (let
                [nxt : mo.MirInstr (array-ref b.instrs.slots j)]
                (if (and
                  (zero-store-ok? nxt)
                  (= (cast nxt.src1 : i64) base)
                  (= (mo.mir-instr-disp nxt) edisp))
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
                [(and (>= n16 1) (<= xmm-cost orig) (<= xmm-cost gp-cost))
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
                        (mk-ins mo.mir-op-store-xmm 16 no-reg base 4 0 cur))
                      (+= wp 1)
                      (+= cur 16))
                    (set!
                      wp
                      (emit-zero-tail!
                        (&mut b.instrs.slots)
                        wp
                        base
                        cur
                        (% bytes 16)
                        true)))]
                [(or (< gp-cost orig) (and xmm-zero? (= bytes (* orig 8))))
                  (set!
                    wp
                    (emit-zero-tail!
                      (&mut b.instrs.slots)
                      wp
                      base
                      sdisp
                      bytes
                      xmm-zero?))]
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
            (when
              (and
                ctx.framed?
                (or
                  (= (cast ins.op : i64) mo.mir-op-ret)
                  (= (cast ins.op : i64) mo.mir-op-jmp-sym)
                  (and ctx.o2? (= (cast ins.op : i64) mo.mir-op-jmp))))
              (tail_ends.push-ref! (&mut tails.at) wp)
              (tail_ends.push-ref! (&mut tails.lo) start))
            (when (!= wp i) (set! (array-ref b.instrs.slots wp) ins))
            (+= wp 1)
            (+= i 1)))))
    (when remap? (set! lc (mo.mir-fn-builder-remap-locs! b lc end wp)))
    (set! b.instrs.len wp)))

;; Linux: a callee-saved register the body never names (an unused scratch)
;; needs no push/pop; its 8 bytes fold into the existing rsp adjustment, so
;; slot and incoming-argument offsets and call alignment are unchanged.
;; The rewrite below only touches the prologue (pushes then `sub $n, %rsp`)
;; and epilogues (`add $n, %rsp` then pops); any other push/pop of a dropped
;; register or rsp adjustment by `n` keeps the frame as built.
(define (idle-spans-ok? [b : (& mo.MirFnBuilder)] [n : i64] [drop : i64]) : bool
  (let
    [pro : bool true]
    [epi : bool false]
    (for [i (it.range 0 b.instrs.len)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        [rsp-n? : bool
          (and
            (= op mo.mir-op-alu-ri)
            (= (cast ins.dst : i64) r-rsp)
            (= ins.imm n))]
        [sub? : bool (= (cast ins.cc : i64) mo.mir-alu-sub)]
        (cond
          [(and pro (= op mo.mir-op-push-r)) unit]
          [(and pro rsp-n? sub?) (set! pro false)]
          [else
            (set! pro false)
            (cond
              [rsp-n?
                (when sub? (return false))
                (set! epi true)]
              [(= op mo.mir-op-pop-r)
                (when
                  (and
                    (not epi)
                    (!= (bit-and drop (shl 1 (cast ins.dst : i64))) 0))
                  (return false))]
              [else
                (when
                  (and
                    (= op mo.mir-op-push-r)
                    (!= (bit-and drop (shl 1 (cast ins.src1 : i64))) 0))
                  (return false))
                (set! epi false)])])))
    true))

;; %rbp = %rsp + `frame-anchor` after the prologue of an anchored frame: its
;; operands need no SIB byte, and disp8 reaches [%rsp - 16, %rsp + 240).
(define frame-anchor : i64
  112)

(define (anchor-lea? [ins : (& mo.MirInstr)]) : bool
  (and
    (= (cast ins.op : i64) mo.mir-op-lea-idx)
    (= (cast ins.dst : i64) r-rbp)
    (= (cast ins.src1 : i64) r-rsp)))

;; Address an anchored frame off %rbp after the instruction that sets it (the
;; prologue before may probe a large frame off %rsp). Last: the other passes
;; know the frame by its %rsp operands.
(define (anchor-frame! [b : (&mut mo.MirFnBuilder)]) : unit
  (let
    [set? : bool false]
    (for [i (it.range 0 b.instrs.len)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        (cond
          [(anchor-lea? (& ins)) (set! set? true)]
          [(and
              set?
              (= (cast ins.src1 : i64) r-rsp)
              (mo.mir-op-mem? (cast ins.op : i64)))
            (set!
              (array-ref b.instrs.slots i)
              (mo.mir-instr-rebase ins r-rbp (- 0 frame-anchor)))]
          [else unit])))))

;; Jump threading, as the legacy layout's branch chaining: a jmp/jcc to a block
;; that starts with a jump continues to its target. An unconditional jump
;; to a return or tail call becomes that instruction.
(define (thread-jumps! [b : (&mut mo.MirFnBuilder)]) : unit
  (for [i (it.range 0 b.instrs.len)]
    (let
      [ins : mo.MirInstr (array-ref b.instrs.slots i)]
      [jmp? : bool (= (cast ins.op : i64) mo.mir-op-jmp)]
      (when
        (or jmp? (= (cast ins.op : i64) mo.mir-op-jcc))
        (for [_hop (it.range 0 8)]
          (let
            [j : i64 (array-ref b.block-starts.slots ins.imm)]
            ;; Labels emit no code.
            (while (and
              (< j b.instrs.len)
              (op-in? label-ops (cast (array-ref b.instrs.slots j).op : i64)))
              (+= j 1))
            (when (= j b.instrs.len) (break))
            (let
              [to : mo.MirInstr (array-ref b.instrs.slots j)]
              [op : i64 (cast to.op : i64)]
              (when (= op mo.mir-op-jmp) (set! ins.imm to.imm) (continue))
              (when
                (and jmp? (or (= op mo.mir-op-ret) (= op mo.mir-op-jmp-sym)))
                (set! ins to))
              (when
                (= op mo.mir-op-jmp-local)
                (set!
                  ins
                  (mo.mir-branch
                    (pick jmp? op mo.mir-op-jcc-local)
                    (cast ins.cc : i64)
                    to.imm)))
              (break))))
        (set! (array-ref b.instrs.slots i) ins)))))

;; A frame no instruction addresses (its slots were all forwarded away) is
;; not allocated, as the legacy frame layout drops it; a calling function
;; keeps only the pad that aligns its calls.
(define (drop-idle-frame!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [tails : (&mut TailEnds)]) : unit
  (when (or ctx.win? ctx.fp? (<= ctx.sub-bytes 0)) (return unit))
  (let
    [pad : i64
      (if (and ctx.calls? (= (% ctx.saved-cnt 2) 0))
        8
        0)]
    (when (>= pad ctx.sub-bytes) (return unit))
    (for [i (it.range 0 b.instrs.len)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        (unless
          (rsp-adjust? ins ctx.sub-bytes)
          (when
            (or
              (and (not ctx.calls?) (= op mo.mir-op-call-sym))
              (= op mo.mir-op-leave)
              (= (cast ins.dst : i64) r-rsp)
              (= (cast ins.src1 : i64) r-rsp)
              (= (cast ins.src2 : i64) r-rsp))
            (return unit)))))
    (let
      [gone : (__tl_dyn-array bool) (dead-flags b.instrs.len)]
      (for [i (it.range 0 b.instrs.len)]
        (when
          (rsp-adjust? (array-ref b.instrs.slots i) ctx.sub-bytes)
          (if (> pad 0)
            (set! (array-ref b.instrs.slots i).imm pad)
            (set! (array-ref gone i) true))))
      (when (= pad 0) (drop-dead-instrs! b (& gone) tails)))))

;; The prologue `sub $n, %rsp` or an epilogue `add $n, %rsp`.
(define (rsp-adjust? [ins : mo.MirInstr] [n : i64]) : bool
  (and
    (= (cast ins.op : i64) mo.mir-op-alu-ri)
    (= (cast ins.dst : i64) r-rsp)
    (= ins.imm n)))

(define (drop-idle-saves!
  [b : (&mut mo.MirFnBuilder)]
  [ctx : (& LeafCtx)]
  [tails : (&mut TailEnds)]) : unit
  (when
    (or ctx.win? ctx.fp? (<= ctx.sub-bytes 0) (> (+ ctx.sub-bytes 64) 4096))
    (return unit))
  (let
    [n : i64 b.instrs.len]
    [drop : i64 0]
    [extra : i64 0]
    (for [ci (it.range 0 ctx.saved-cnt)]
      (let
        [r : i64 (array-ref ctx.saved-regs ci)]
        [hit : bool false]
        (for [i (it.range 0 n)]
          (let
            [ins : mo.MirInstr (array-ref b.instrs.slots i)]
            [op : i64 (cast ins.op : i64)]
            (when
              (and
                (!= op mo.mir-op-push-r)
                (!= op mo.mir-op-pop-r)
                (or
                  (= (cast ins.dst : i64) r)
                  (= (cast ins.src1 : i64) r)
                  (= (cast ins.src2 : i64) r)))
              (set! hit true)
              (break))))
        (unless hit (set! drop (bit-or drop (shl 1 r))) (+= extra 8))))
    (when
      (or (= drop 0) (not (idle-spans-ok? b ctx.sub-bytes drop)))
      (return unit))
    (let
      [gone : (__tl_dyn-array bool) (dead-flags n)]
      (for [i (it.range 0 n)]
        (let
          [ins : mo.MirInstr (array-ref b.instrs.slots i)]
          [op : i64 (cast ins.op : i64)]
          (when
            (rsp-adjust? ins ctx.sub-bytes)
            (set! (array-ref b.instrs.slots i).imm (+ ins.imm extra)))
          (set!
            (array-ref gone i)
            (or
              (and
                (= op mo.mir-op-push-r)
                (!= (bit-and drop (rbit (cast ins.src1 : i64))) 0))
              (and
                (= op mo.mir-op-pop-r)
                (!= (bit-and drop (rbit (cast ins.dst : i64))) 0))))))
      (drop-dead-instrs! b (& gone) tails))))

;; ---------------------------------------------------------------------------
;; Copy coalescing on a function's final MIR. Lowering routes values through
;; fixed homes (Phi and call-result parallel moves, Word and Mov copies,
;; argument set-up), so a value often sits in a register only until the next
;; copy. Two passes over the instruction stream:
;; 1. Copy propagation (no liveness): a 64-bit `mov d, t` whose `t` still
;;    holds a copy of `s` reads `s` instead, and is dropped when `d` already
;;    holds that value; read-only register operands read `s` the same way.
;; 2. With register liveness: a register-only definition (copy, constant,
;;    `lea`, extension) nobody reads is dropped, and a pure definition of `r`
;;    whose only reader is a later `mov d, r` that kills `r` defines `d`
;;    directly when nothing between touches `d` or `r`.
;; Only straight-line code is rewritten; an opcode the pass does not model
;; reads every register and ends the run. Opcode properties are bitsets over
;; opcode numbers (all below 64).
(define all-gp : i64
  0xffff)

(define (rbit [r : i64]) : i64
  (if (< r 16)
    (shl 1 r)
    0))

(define (op-in? [set : i64] [op : i64]) : bool
  (!= (bit-and (shr set op) 1) 0))

;; Registers live after `ret`: results (%rax, %rdx), callee-saved, and the
;; frame (%rsp, %rbp).
(define ret-live : i64
  (bit-or callee-gp-mask 0x0035))

;; Opcodes whose `dst`, `src1` or `src2` field names a GP register read.
(define reads-dst-ops : i64
  (bit-or
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-store-i) (shl 1 mo.mir-op-test-mi))
        (bit-or (shl 1 mo.mir-op-store-xmm) (shl 1 mo.mir-op-alu-ri)))
      (bit-or
        (bit-or (shl 1 mo.mir-op-alu-rm-sym) (shl 1 mo.mir-op-imul-rm-sym))
        (bit-or (shl 1 mo.mir-op-shift-imm) (shl 1 mo.mir-op-neg))))
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-not) (shl 1 mo.mir-op-inc))
        (bit-or (shl 1 mo.mir-op-dec) (shl 1 mo.mir-op-setcc)))
      (bit-or
        (bit-or
          (bit-or (shl 1 mo.mir-op-alu-rr) (shl 1 mo.mir-op-imul-rr))
          (bit-or (shl 1 mo.mir-op-cmovcc) (shl 1 mo.mir-op-shift-cl)))
        (bit-or
          (bit-or (shl 1 mo.mir-op-alu-rm) (shl 1 mo.mir-op-alu-mr))
          (bit-or (shl 1 mo.mir-op-cmp-mr) (shl 1 mo.mir-op-store-r)))))))
(define reads-src2-ops : i64
  (bit-or
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-store-sym) (shl 1 mo.mir-op-load-sym-idx))
        (bit-or (shl 1 mo.mir-op-load) (shl 1 mo.mir-op-lea-idx)))
      (bit-or
        (bit-or (shl 1 mo.mir-op-cmp-rr) (shl 1 mo.mir-op-test-rr))
        (bit-or (shl 1 mo.mir-op-cmp-mi) (shl 1 mo.mir-op-alu-mi))))
    (bit-or
      (bit-or (shl 1 mo.mir-op-load-xmm) (shl 1 mo.mir-op-alu-rm))
      (bit-or
        (bit-or (shl 1 mo.mir-op-alu-mr) (shl 1 mo.mir-op-cmp-mr))
        (shl 1 mo.mir-op-store-r)))))
(define reads-src1-ops : i64
  (bit-or
    (bit-and
      (bit-or reads-src2-ops reads-dst-ops)
      (bit-not
        (bit-or
          (bit-or (shl 1 mo.mir-op-store-sym) (shl 1 mo.mir-op-load-sym-idx))
          (bit-or
            (bit-or (shl 1 mo.mir-op-alu-ri) (shl 1 mo.mir-op-alu-rm-sym))
            (bit-or
              (bit-or (shl 1 mo.mir-op-imul-rm-sym) (shl 1 mo.mir-op-shift-imm))
              (bit-or
                (bit-or (shl 1 mo.mir-op-neg) (shl 1 mo.mir-op-not))
                (bit-or
                  (bit-or (shl 1 mo.mir-op-inc) (shl 1 mo.mir-op-dec))
                  (bit-or (shl 1 mo.mir-op-setcc) (shl 1 mo.mir-op-shift-cl)))))))))
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-mov-rr) (shl 1 mo.mir-op-mov-zx))
        (bit-or (shl 1 mo.mir-op-mov-sx) (shl 1 mo.mir-op-imul-ri)))
      (bit-or
        (bit-or (shl 1 mo.mir-op-cmp-ri) (shl 1 mo.mir-op-test-ri))
        (bit-or
          (bit-or (shl 1 mo.mir-op-jmp-r) (shl 1 mo.mir-op-push-r))
          (shl 1 mo.mir-op-muldiv))))))

;; Opcodes that also read or write fixed registers, or record them.
(define implicit-ops : i64
  (bit-or
    (bit-or
      (bit-or (shl 1 mo.mir-op-shift-cl) (shl 1 mo.mir-op-push-r))
      (bit-or (shl 1 mo.mir-op-muldiv) (shl 1 mo.mir-op-cxt)))
    (bit-or (shl 1 mo.mir-op-call-sym) (shl 1 mo.mir-op-jmp-sym))))

;; Opcodes that read no register at all.
(define reads-none-ops : i64
  (bit-or
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-mov-ri) (shl 1 mo.mir-op-load-sym))
        (bit-or (shl 1 mo.mir-op-lea-sym) (shl 1 mo.mir-op-xorps-zero)))
      (bit-or
        (bit-or (shl 1 mo.mir-op-pop-r) (shl 1 mo.mir-op-ret))
        (bit-or (shl 1 mo.mir-op-jmp) (shl 1 mo.mir-op-jcc))))
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-jmp-local) (shl 1 mo.mir-op-jcc-local))
        (bit-or (shl 1 mo.mir-op-local) (shl 1 mo.mir-op-label)))
      (shl 1 mo.mir-op-blk-label))))
(define modelled-ops : i64
  (bit-or
    (bit-or reads-none-ops implicit-ops)
    (bit-or reads-dst-ops (bit-or reads-src1-ops reads-src2-ops))))

;; Opcodes that write their `dst` register (fully, or read-modify-write).
(define writes-dst-ops : i64
  (bit-or
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-mov-rr) (shl 1 mo.mir-op-mov-ri))
        (bit-or (shl 1 mo.mir-op-mov-zx) (shl 1 mo.mir-op-mov-sx)))
      (bit-or
        (bit-or (shl 1 mo.mir-op-load) (shl 1 mo.mir-op-load-sym))
        (bit-or (shl 1 mo.mir-op-lea-sym) (shl 1 mo.mir-op-lea-idx))))
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-load-sym-idx) (shl 1 mo.mir-op-imul-ri))
        (shl 1 mo.mir-op-pop-r))
      (bit-and
        reads-dst-ops
        (bit-not
          (bit-or
            (bit-or
              (bit-or (shl 1 mo.mir-op-store-i) (shl 1 mo.mir-op-test-mi))
              (bit-or (shl 1 mo.mir-op-store-xmm) (shl 1 mo.mir-op-alu-mr)))
            (bit-or (shl 1 mo.mir-op-cmp-mr) (shl 1 mo.mir-op-store-r))))))))

;; Read-only register operand fields (a copy's source may stand in).
(define ro-dst-ops : i64
  (bit-or
    (bit-or
      (bit-or (shl 1 mo.mir-op-store-r) (shl 1 mo.mir-op-cmp-mr))
      (bit-or (shl 1 mo.mir-op-alu-mr) (shl 1 mo.mir-op-store-i)))
    (shl 1 mo.mir-op-test-mi)))
(define ro-src1-ops : i64
  (bit-and
    reads-src1-ops
    (bit-not
      (bit-or
        (bit-or
          (bit-or (shl 1 mo.mir-op-load-xmm) (shl 1 mo.mir-op-store-xmm))
          (bit-or (shl 1 mo.mir-op-jmp-r) (shl 1 mo.mir-op-push-r)))
        (shl 1 mo.mir-op-muldiv)))))
(define ro-src2-ops : i64
  (bit-and reads-src2-ops (bit-not (shl 1 mo.mir-op-load-xmm))))

;; Pure definitions of `dst`: from registers or constants only, or (memory)
;; by a load as well.
(define pure-reg-ops : i64
  (bit-or
    (bit-or
      (bit-or (shl 1 mo.mir-op-mov-rr) (shl 1 mo.mir-op-mov-ri))
      (bit-or (shl 1 mo.mir-op-mov-zx) (shl 1 mo.mir-op-mov-sx)))
    (bit-or (shl 1 mo.mir-op-lea-sym) (shl 1 mo.mir-op-lea-idx))))
(define pure-mem-ops : i64
  (bit-or
    (bit-or (shl 1 mo.mir-op-load) (shl 1 mo.mir-op-load-sym))
    (shl 1 mo.mir-op-load-sym-idx)))

;; Labels: control may arrive other than by falling through.
(define label-ops : i64
  (bit-or
    (bit-or (shl 1 mo.mir-op-local) (shl 1 mo.mir-op-label))
    (shl 1 mo.mir-op-blk-label)))
(define branch-ops : i64
  (bit-or
    (bit-or
      (bit-or (shl 1 mo.mir-op-jmp) (shl 1 mo.mir-op-jcc))
      (bit-or (shl 1 mo.mir-op-jmp-local) (shl 1 mo.mir-op-jcc-local)))
    (bit-or
      (bit-or (shl 1 mo.mir-op-ret) (shl 1 mo.mir-op-jmp-sym))
      (shl 1 mo.mir-op-jmp-r))))

;; A direct call or tail jump recording, for the coalescer, the GP registers
;; `regs` it reads (its register arguments, bits 0-15) and clobbers (its IPRA
;; clobber set, bits 16-31) above bit 32 of the symbol operand; commit strips
;; them. Any other call reads every register and clobbers the caller-saved ones.
(define (call-br!
  [b : (&mut mo.MirFnBuilder)]
  [op : i64]
  [sid : i64]
  [regs : i64]) : unit
  (br! b op 0 (bit-or sid (shl regs 32))))

(define (call-reads [ins : (& mo.MirInstr)]) : i64
  (if (= (shr ins.imm 32) 0)
    all-gp
    (bit-and (shr ins.imm 32) all-gp)))

(define (call-clobbers [ins : (& mo.MirInstr)]) : i64
  (if (= (shr ins.imm 32) 0)
    caller-gp-mask
    (bit-and (shr ins.imm 48) all-gp)))

;; GP registers `ins` reads (all of them for an opcode not modelled here).
(define (ins-reads [ins : (& mo.MirInstr)]) : i64
  (let
    [op : i64 (cast ins.op : i64)]
    (cond
      [(not (op-in? modelled-ops op)) all-gp]
      [(op-in? reads-none-ops op) 0]
      [(and
          (op-in? implicit-ops op)
          (or (= op mo.mir-op-call-sym) (= op mo.mir-op-jmp-sym)))
        (call-reads ins)]
      [else
        (let
          [r : i64
            (bit-or
              (bit-or
                (if (op-in? reads-dst-ops op)
                  (rbit (cast ins.dst : i64))
                  0)
                (if (op-in? reads-src1-ops op)
                  (rbit (cast ins.src1 : i64))
                  0))
              (if (op-in? reads-src2-ops op)
                (rbit (cast ins.src2 : i64))
                0))]
          (cond
            [(not (op-in? implicit-ops op)) r]
            [(= op mo.mir-op-shift-cl)
              (bit-or r (rbit abi.compiler-reg-id-rcx))]
            [(= op mo.mir-op-push-r) (bit-or r (rbit r-rsp))]
            [(= op mo.mir-op-muldiv) (bit-or r ar-div-mask)]
            [else (rbit r-rax)]))])))

;; GP registers `ins` overwrites, ending any value they held (an unmodelled
;; opcode: none, as far as liveness is concerned).
(define (ins-writes [ins : (& mo.MirInstr)]) : i64
  (let
    [op : i64 (cast ins.op : i64)]
    (cond
      [(and (= op mo.mir-op-alu-rm) (= (cast ins.cc : i64) mo.mir-alu-cmp)) 0]
      [(op-in? writes-dst-ops op) (rbit (cast ins.dst : i64))]
      [(not (op-in? implicit-ops op)) 0]
      [(= op mo.mir-op-muldiv) ar-div-mask]
      [(= op mo.mir-op-cxt) (rbit abi.compiler-reg-id-rdx)]
      ;; Nothing outlives a call in a register it clobbers.
      [(= op mo.mir-op-call-sym) (call-clobbers ins)]
      [else 0])))

;; Registers `ins` may change, for copy facts: a call its clobber set and
;; result registers, an unmodelled opcode anything.
(define (ins-clobbers [ins : (& mo.MirInstr)]) : i64
  (let
    [op : i64 (cast ins.op : i64)]
    (cond
      [(= op mo.mir-op-call-sym) (bit-or (call-clobbers ins) ar-div-mask)]
      [(not (op-in? modelled-ops op)) all-gp]
      [else (ins-writes ins)])))

;; Writes exactly its `dst` with nothing else observable: the definitions
;; pass 2 may drop (`reg-only?`) or retarget (memory loads too).
(define (pure-def? [ins : (& mo.MirInstr)] [reg-only? : bool]) : bool
  (let
    [op : i64 (cast ins.op : i64)]
    (or
      (op-in? pure-reg-ops op)
      (and
        (not reg-only?)
        (or
          (op-in? pure-mem-ops op)
          (and (= op mo.mir-op-imul-ri) (>= (cast ins.width : i64) 4)))))))

;; Whether the registers `r` are dead after instruction `m` (skipping those
;; flagged in `dead`): along every path, within `budget` instructions, each
;; is overwritten before any read, or the function returns without it. A
;; `jmp` is followed and a `jcc` checks its target too; anything else that
;; leaves the straight line counts as a read.
(define (dead-after?
  [b : (& mo.MirFnBuilder)]
  [dead : (& (__tl_dyn-array bool))]
  [m : i64]
  [r : i64]
  [budget : i64]) : bool
  (let
    [k : i64 (+ m 1)]
    [left : i64 r]
    [steps : i64 budget]
    (while (and (< k b.instrs.len) (> steps 0))
      (-= steps 1)
      (if (array-ref dead k)
        (+= k 1)
        (let
          [ins (& (array-ref b.instrs.slots k))]
          [op : i64 (cast ins.op : i64)]
          (when (!= (bit-and (ins-reads ins) left) 0) (return false))
          (if (op-in? branch-ops op)
            (let
              [blk? : bool
                (and
                  (or (= op mo.mir-op-jmp) (= op mo.mir-op-jcc))
                  (>= ins.imm 0)
                  (< ins.imm b.block-starts.len))]
              (cond
                [(or (= op mo.mir-op-jmp-sym) (= op mo.mir-op-ret))
                  ;; Tail arguments have already been checked by ins-reads.
                  (return
                    (=
                      (bit-and
                        left
                        (if (and (= op mo.mir-op-ret) (= ins.imm 0))
                          ret-live
                          (bit-not caller-gp-mask)))
                      0))]
                [(not blk?) (return false)]
                [(= op mo.mir-op-jmp)
                  (set! k (array-ref b.block-starts.slots ins.imm))]
                [else
                  (unless
                    (dead-after?
                      b
                      dead
                      (- (array-ref b.block-starts.slots ins.imm) 1)
                      left
                      steps)
                    (return false))
                  (+= k 1)]))
            (begin
              (set! left (bit-and left (bit-not (ins-writes ins))))
              (when (= left 0) (return true))
              (+= k 1))))))
    false))

;; Forward-scan budget of `dead-after?`.
(define dead-scan-budget : i64
  24)

(define (ins-with [ins : (& mo.MirInstr)] [d : i64] [s1 : i64] [s2 : i64]) : mo.MirInstr
  (mo.MirInstr
    ins.op
    ins.width
    ins.cc
    (cast d : u8)
    (cast s1 : u8)
    (cast s2 : u8)
    ins.scale
    ins.flags
    ins.imm))

;; Instruction indexes some block starts at (index n included).
(define (block-start-flags [b : (& mo.MirFnBuilder)]) : (__tl_dyn-array bool)
  (let
    [n : i64 b.instrs.len]
    [bstart : (__tl_dyn-array bool) (__tl_make-array bool (+ n 1))]
    (for [i (it.range 0 (+ n 1))]
      (set! (array-ref bstart i) false))
    (for [i (it.range 0 b.block-starts.len)]
      (set! (array-ref bstart (array-ref b.block-starts.slots i)) true))
    bstart))

(define (dead-flags [n : i64]) : (__tl_dyn-array bool)
  (let
    [dead : (__tl_dyn-array bool) (__tl_make-array bool n)]
    (for [i (it.range 0 n)]
      (set! (array-ref dead i) false))
    dead))

;; Register field `r` (when `set` has `op`), read from the register it is a
;; copy of.
(define (fwd-reg [src-of : (& (Array i64 16))] [set : i64] [op : i64] [r : i64]) : i64
  (if (and (op-in? set op) (< r 16) (>= (array-ref src-of r) 0))
    (array-ref src-of r)
    r))

;; Pass 1: copy propagation within straight-line runs. `src-of[r]` is the
;; register `r` holds a copy of (-1: none); `held` has every `r` with a
;; fact, `srcs` (a superset of) their sources.
(define (propagate-copies!
  [b : (&mut mo.MirFnBuilder)]
  [ds : (& DseSlots)]
  [floor : i64]
  [tails : (&mut TailEnds)]) : unit
  (let
    ;; Spill words (`ds` candidates: only plain %rsp accesses reach them) whose
    ;; value a register still holds.
    [slot-d : (Array i64 8) (array 0 0 0 0 0 0 0 0)]
    [slot-r : (Array i64 8) (array -1 -1 -1 -1 -1 -1 -1 -1)]
    [next : i64 0]
    [n : i64 b.instrs.len]
    [bstart : (__tl_dyn-array bool) (block-start-flags b)]
    [dead : (__tl_dyn-array bool) (dead-flags n)]
    [src-of : (Array i64 16)
      (array -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1 -1)]
    [held : i64 0]
    [srcs : i64 0]
    [ndead : i64 0]
    (for [i (it.range floor n)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        (when
          (or (array-ref bstart i) (op-in? label-ops op))
          (for [r (it.range 0 16)]
            (set! (array-ref src-of r) -1))
          (set! held 0)
          (set! srcs 0)
          (forget-slots! (&mut slot-r) (& slot-d) all-gp -1))
        ;; A reload of a word some register holds is a copy of it.
        (let
          [d : i64 (slot-word-load ds ins)]
          [r : i64
            (if (>= d 0)
              (slot-holder (& slot-r) (& slot-d) d)
              -1)]
          (when
            (>= r 0)
            (set! ins (mk-ins mo.mir-op-mov-rr 8 (cast ins.dst : i64) r 0 0 0))
            (set! op mo.mir-op-mov-rr)
            (set! (array-ref b.instrs.slots i) ins)))
        (if (and
          (= op mo.mir-op-mov-rr)
          (= (cast ins.width : i64) 8)
          (< (cast ins.dst : i64) 16)
          (< (cast ins.src1 : i64) 16))
          (let
            [d : i64 (cast ins.dst : i64)]
            [s : i64 (cast ins.src1 : i64)]
            [s0 : i64
              (if (>= (array-ref src-of s) 0)
                (array-ref src-of s)
                s)]
            (if (or (= d s0) (= (array-ref src-of d) s0))
              (begin
                (set! (array-ref dead i) true)
                (+= ndead 1))
              (begin
                (when
                  (!= s0 s)
                  (set!
                    (array-ref b.instrs.slots i)
                    (ins-with (& ins) d s0 (cast ins.src2 : i64))))
                (when
                  (!= (bit-and srcs (shl 1 d)) 0)
                  (for [r (it.range 0 16)]
                    (when
                      (= (array-ref src-of r) d)
                      (set! (array-ref src-of r) -1)
                      (set! held (bit-and held (bit-not (shl 1 r)))))))
                (if (or (= d r-rsp) (= s0 r-rsp))
                  (begin
                    (set! (array-ref src-of d) -1)
                    (set! held (bit-and held (bit-not (shl 1 d)))))
                  (begin
                    (set! (array-ref src-of d) s0)
                    (set! held (bit-or held (shl 1 d)))
                    (set! srcs (bit-or srcs (shl 1 s0))))))))
          (when
            (!= held 0)
            (let
              [d : i64 (fwd-reg (& src-of) ro-dst-ops op (cast ins.dst : i64))]
              [s1 : i64
                (fwd-reg (& src-of) ro-src1-ops op (cast ins.src1 : i64))]
              [s2 : i64
                (fwd-reg (& src-of) ro-src2-ops op (cast ins.src2 : i64))]
              [clob : i64 (ins-clobbers (& ins))]
              (when
                (or
                  (!= d (cast ins.dst : i64))
                  (!= s1 (cast ins.src1 : i64))
                  (!= s2 (cast ins.src2 : i64)))
                (set! (array-ref b.instrs.slots i) (ins-with (& ins) d s1 s2)))
              (when
                (!= (bit-and clob (bit-or held srcs)) 0)
                (for [r (it.range 0 16)]
                  (when
                    (and
                      (>= (array-ref src-of r) 0)
                      (or
                        (!= (bit-and clob (shl 1 r)) 0)
                        (!= (bit-and clob (shl 1 (array-ref src-of r))) 0)))
                    (set! (array-ref src-of r) -1)
                    (set! held (bit-and held (bit-not (shl 1 r))))))
                (when (= held 0) (set! srcs 0))))))
        (unless
          (array-ref dead i)
          (let
            [now : mo.MirInstr (array-ref b.instrs.slots i)]
            [st : i64 (dse-store-word ds now)]
            [ld : i64 (slot-word-load ds now)]
            (if (and (< st 0) (writes-rsp-mem? now))
              (forget-slots! (&mut slot-r) (& slot-d) all-gp -1)
              (forget-slots! (&mut slot-r) (& slot-d) (ins-clobbers (& now)) st))
            (let
              [w : i64
                (if (and
                  (>= st 0)
                  (= (cast now.op : i64) mo.mir-op-store-r)
                  (= (cast now.width : i64) 8))
                  st
                  ld)]
              (when
                (>= w 0)
                (set! (array-ref slot-d next) w)
                (set!
                  (array-ref slot-r next)
                  (pick (= w ld) (cast now.dst : i64) (cast now.src2 : i64)))
                (set! next (bit-and (+ next 1) 7))))))))
    (when (> ndead 0) (drop-dead-instrs! b (& dead) tails))))

;; The candidate word a full 8-byte reload reads, or -1.
(define (slot-word-load [ds : (& DseSlots)] [ins : mo.MirInstr]) : i64
  (if (and
    (= (cast ins.op : i64) mo.mir-op-load)
    (= (cast ins.width : i64) 8)
    (= (cast ins.src1 : i64) r-rsp)
    (= (cast ins.src2 : i64) no-reg))
    (dse-word ds ins.imm 8)
    -1))

(define (slot-holder
  [slot-r : (& (Array i64 8))]
  [slot-d : (& (Array i64 8))]
  [d : i64]) : i64
  (for [k (it.range 0 8)]
    (when
      (and (>= (array-ref slot-r k) 0) (= (array-ref slot-d k) d))
      (return (array-ref slot-r k))))
  -1)

;; Drop the facts whose register is in `regs`, or whose word is `d`.
(define (forget-slots!
  [slot-r : (&mut (Array i64 8))]
  [slot-d : (& (Array i64 8))]
  [regs : i64]
  [d : i64]) : unit
  (for [k (it.range 0 8)]
    (when
      (and
        (>= (array-ref slot-r k) 0)
        (or
          (= (array-ref slot-d k) d)
          (!= (bit-and regs (shl 1 (array-ref slot-r k))) 0)))
      (set! (array-ref slot-r k) -1))))

;; Whether `ins` writes %rsp-based memory or moves %rsp.
(define (writes-rsp-mem? [ins : mo.MirInstr]) : bool
  (let
    [op : i64 (cast ins.op : i64)]
    (or
      (and
        (= (cast ins.src1 : i64) r-rsp)
        (not
          (or
            (= op mo.mir-op-load)
            (= op mo.mir-op-lea-idx)
            (= op mo.mir-op-alu-rm))))
      (= (cast ins.dst : i64) r-rsp)
      (= op mo.mir-op-push-r)
      (= op mo.mir-op-pop-r))))

;; `ins` with operation `op` on immediate `imm` at its memory operand, or
;; `no-fold`. `idx` holds the operand's index.
(define no-fold : i64
  255)

(define (mem-imm-ins
  [ins : (& mo.MirInstr)]
  [op : i64]
  [cc : i64]
  [idx : i64]
  [imm : i64]) : mo.MirInstr
  (let
    [out : mo.MirInstr (deref ins)]
    [dst? : bool (= op mo.mir-op-store-i)]
    (set!
      out.op
      (cast
        (if (and
          (packed-disp-ok? (cast ins.src1 : i64) ins.imm)
          (or (< (cast ins.width : i64) 8) (imm32? imm)))
          op
          no-fold)
        : u8))
    (set! out.cc (cast cc : u8))
    (set! out.dst (cast (pick dst? idx 0) : u8))
    (set! out.src2 (cast (pick dst? 0 idx) : u8))
    (set! out.flags (cast 1 : u8))
    (set!
      out.imm
      (pack-addr-imm
        (cast ins.src1 : i64)
        ins.imm
        (mask-w imm (cast ins.width : i64))))
    out))

;; `ins`'s memory operand combined with register `r`.
(define (mem-reg-ins [ins : (& mo.MirInstr)] [op : i64] [cc : i64] [r : i64]) : mo.MirInstr
  (let
    [out : mo.MirInstr (deref ins)]
    (set! out.op (cast op : u8))
    (set! out.cc (cast cc : u8))
    (set! out.dst (cast r : u8))
    (set! out.flags (cast 0 : u8))
    out))

;; `y` (and the store `z` after it) reading memory itself instead of the
;; register `x` sets for it, when nothing else reads that register:
;; `lea a, t; op (t)`, `mov $k, t; mov t, m`, `mov m, t; cmp x, t` and
;; `mov m, t; op x, t; mov t, m`.
(define (fold-mem
  [b : (& mo.MirFnBuilder)]
  [x : (& mo.MirInstr)]
  [y : (& mo.MirInstr)]
  [z : (& mo.MirInstr)]) : mo.MirInstr
  (let
    [xop : i64 (cast x.op : i64)]
    [op : i64 (cast y.op : i64)]
    [t : i64 (cast x.dst : i64)]
    [w : i64 (cast x.width : i64)]
    [idx : i64 (cast x.src2 : i64)]
    [same? : bool (= x.width y.width)]
    [k : i64 (pick (= op mo.mir-op-test-rr) 0 y.imm)]
    [none : mo.MirInstr (mk-ins no-fold 0 0 0 0 0 0)]
    (cond
      [(and (= xop mo.mir-op-lea-idx) (= idx no-reg)) (fold-lea x y none)]
      [(= xop mo.mir-op-mov-ri)
        (if (and
          (= op mo.mir-op-store-r)
          (= y.src2 x.dst)
          (!= y.src1 x.dst)
          (!= y.dst x.dst))
          (mem-imm-ins y mo.mir-op-store-i 0 (cast y.dst : i64) x.imm)
          none)]
      [(!= xop mo.mir-op-load) none]
      [(or
          (and (= op mo.mir-op-cmp-ri) (= y.src1 x.dst))
          (and (= op mo.mir-op-test-rr) (= y.src1 x.dst) (= y.src2 x.dst)))
        ;; A zero-extended narrow value tests equal at its own width.
        (if (or
          same?
          (and
            (< w (cast y.width : i64))
            (< w 4)
            (= (cast x.flags : i64) 0)
            (>= k 0)
            (< k (shl 1 (* 8 w)))
            (or
              (= (cast z.op : i64) mo.mir-op-jcc)
              (= (cast z.op : i64) mo.mir-op-setcc))
            (= (shr (cast z.cc : i64) 1) 2)))
          (mem-imm-ins x mo.mir-op-cmp-mi 0 idx k)
          none)]
      [(not same?) none]
      [(= op mo.mir-op-cmp-rr)
        (cond
          [(= y.src1 y.src2) none]
          [(= y.src1 x.dst)
            (mem-reg-ins x mo.mir-op-cmp-mr 0 (cast y.src2 : i64))]
          [(= y.src2 x.dst)
            (mem-reg-ins x mo.mir-op-alu-rm mo.mir-alu-cmp (cast y.src1 : i64))]
          [else none])]
      [(or
          (!= y.dst x.dst)
          (!= (cast z.op : i64) mo.mir-op-store-r)
          (!= z.src2 x.dst)
          (!= z.width x.width)
          (!= z.src1 x.src1)
          (!= z.dst x.src2)
          (!= z.scale x.scale)
          (= x.src1 x.dst)
          (= idx t)
          (not (same-disp? b x z)))
        none]
      [(= op mo.mir-op-alu-ri)
        (mem-imm-ins x mo.mir-op-alu-mi (cast y.cc : i64) idx y.imm)]
      [(= op mo.mir-op-inc)
        (mem-imm-ins x mo.mir-op-alu-mi mo.mir-alu-add idx 1)]
      [(= op mo.mir-op-dec)
        (mem-imm-ins x mo.mir-op-alu-mi mo.mir-alu-sub idx 1)]
      [(and (= op mo.mir-op-alu-rr) (!= y.src1 x.dst))
        (mem-reg-ins x mo.mir-op-alu-mr (cast y.cc : i64) (cast y.src1 : i64))]
      [else none])))

;; `lea d(r), t` right before the one access through `t`: the access addresses
;; `d(r)` itself. A spilled base pointer's `Gep` is lowered apart from its load
;; or store.
(define (fold-lea
  [x : (& mo.MirInstr)]
  [y : (& mo.MirInstr)]
  [none : mo.MirInstr]) : mo.MirInstr
  (let
    [op : i64 (cast y.op : i64)]
    [ld? : bool (or (= op mo.mir-op-load) (= op mo.mir-op-load-xmm))]
    (if (and
      (or
        ld?
        (and (= op mo.mir-op-store-r) (!= y.src2 x.dst))
        (= op mo.mir-op-cmp-mi)
        (= op mo.mir-op-store-i)
        (= op mo.mir-op-test-mi))
      (= y.src1 x.dst)
      (!= (cast x.src1 : i64) mo.mir-rip-reg)
      (=
        (pick
          (or ld? (= op mo.mir-op-cmp-mi))
          (cast y.src2 : i64)
          (cast y.dst : i64))
        no-reg)
      (imm32? (+ x.imm (mo.mir-instr-disp (deref y)))))
      (mo.mir-instr-rebase (deref y) (cast x.src1 : i64) x.imm)
      none)))

(define (fold-mem-ops!
  [b : (&mut mo.MirFnBuilder)]
  [floor : i64]
  [tails : (&mut TailEnds)]) : unit
  (let
    [n : i64 b.instrs.len]
    [bstart : (__tl_dyn-array bool) (block-start-flags b)]
    [dead : (__tl_dyn-array bool) (dead-flags n)]
    [any? : bool false]
    (for [i (it.range floor (- n 1))]
      (unless
        (or (array-ref dead i) (array-ref bstart (+ i 1)))
        (let
          [x : mo.MirInstr (array-ref b.instrs.slots i)]
          [y : mo.MirInstr (array-ref b.instrs.slots (+ i 1))]
          [k : i64
            (if (and (< (+ i 2) n) (not (array-ref bstart (+ i 2))))
              (+ i 2)
              (+ i 1))]
          [out : mo.MirInstr
            (fold-mem b (& x) (& y) (& (array-ref b.instrs.slots k)))]
          [op : i64 (cast out.op : i64)]
          [last : i64
            (pick
              (or (= op mo.mir-op-alu-mi) (= op mo.mir-op-alu-mr))
              (+ i 2)
              (+ i 1))]
          (when
            (and
              (!= op no-fold)
              (or
                (and (= op mo.mir-op-load) (= out.dst x.dst))
                (dead-after?
                  b
                  (& dead)
                  last
                  (rbit (cast x.dst : i64))
                  dead-scan-budget)))
            (set! (array-ref b.instrs.slots last) out)
            (set! (array-ref dead i) true)
            (set! (array-ref dead (- last 1)) true)
            (set! any? true)))))
    (when any? (drop-dead-instrs! b (& dead) tails))))

;; Pass 2: drop dead register-only definitions; define a copy's destination
;; at the copied value's definition.
(define (retarget-copies!
  [b : (&mut mo.MirFnBuilder)]
  [floor : i64]
  [tails : (&mut TailEnds)]) : unit
  (let
    [n : i64 b.instrs.len]
    [bstart : (__tl_dyn-array bool) (block-start-flags b)]
    [dead : (__tl_dyn-array bool) (dead-flags n)]
    [ndead : i64 0]
    (for [m (it.range floor n)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots m)]
        [op : i64 (cast ins.op : i64)]
        (when
          (op-in? pure-reg-ops op)
          (let
            [w : i64 (rbit (cast ins.dst : i64))]
            [r : i64
              (if (and (= op mo.mir-op-mov-rr) (= (cast ins.width : i64) 8))
                (rbit (cast ins.src1 : i64))
                0)]
            (cond
              [(or (= w 0) (= w (rbit r-rsp)) (anchor-lea? (& ins))) unit]
              [(dead-after? b (& dead) m w dead-scan-budget)
                (set! (array-ref dead m) true)
                (+= ndead 1)]
              [(and
                  (!= r 0)
                  (!= r w)
                  (dead-after? b (& dead) m r dead-scan-budget))
                (let
                  [dr : i64 (bit-or w r)]
                  [k : i64 (- m 1)]
                  [def : i64 -1]
                  (while (and (>= k floor) (not (array-ref bstart (+ k 1))))
                    (unless
                      (array-ref dead k)
                      (let
                        [kop : i64 (cast (array-ref b.instrs.slots k).op : i64)]
                        [kw : i64 (ins-writes (& (array-ref b.instrs.slots k)))]
                        [kc : i64
                          (ins-clobbers (& (array-ref b.instrs.slots k)))]
                        (when
                          (op-in? (bit-or label-ops branch-ops) kop)
                          (break))
                        (when
                          (= kw r)
                          (when
                            (and
                              (pure-def? (& (array-ref b.instrs.slots k)) false)
                              (= (bit-and kc w) 0))
                            (set! def k))
                          (break))
                        (when
                          (!=
                            (bit-and
                              (bit-or
                                (bit-or
                                  (ins-reads (& (array-ref b.instrs.slots k)))
                                  kw)
                                kc)
                              dr)
                            0)
                          (break))))
                    (-= k 1))
                  (when
                    (>= def 0)
                    (let
                      [di : mo.MirInstr (array-ref b.instrs.slots def)]
                      (set!
                        (array-ref b.instrs.slots def)
                        (ins-with
                          (& di)
                          (cast ins.dst : i64)
                          (cast di.src1 : i64)
                          (cast di.src2 : i64))))
                    (set! (array-ref dead m) true)
                    (+= ndead 1)))]
              [else unit])))))
    (when (> ndead 0) (drop-dead-instrs! b (& dead) tails))))

;; `xor $1, r; test r8, r8; je/jne` with `r` (a bool) dead after branches on
;; the opposite condition instead.
(define (drop-bool-nots! [b : (&mut mo.MirFnBuilder)] [tails : (&mut TailEnds)]) : unit
  (let
    [n : i64 b.instrs.len]
    [bstart : (__tl_dyn-array bool) (block-start-flags b)]
    [dead : (__tl_dyn-array bool) (dead-flags n)]
    [any? : bool false]
    (for [i (it.range 0 (- n 2))]
      (let
        [x (& (array-ref b.instrs.slots i))]
        [t (& (array-ref b.instrs.slots (+ i 1)))]
        [j : mo.MirInstr (array-ref b.instrs.slots (+ i 2))]
        (when
          (and
            (= (cast x.op : i64) mo.mir-op-alu-ri)
            (= (cast x.cc : i64) mo.mir-alu-xor)
            (= x.imm 1)
            (= (cast x.flags : i64) 1)
            (not (array-ref bstart (+ i 1)))
            (not (array-ref bstart (+ i 2)))
            (= (cast t.op : i64) mo.mir-op-test-rr)
            (= (cast t.width : i64) 1)
            (= t.src1 x.dst)
            (= t.src2 x.dst)
            (= (cast j.op : i64) mo.mir-op-jcc)
            (= (shr (cast j.cc : i64) 1) 2)
            (dead-after?
              b
              (& dead)
              (+ i 1)
              (rbit (cast x.dst : i64))
              dead-scan-budget))
          (set! (array-ref dead i) true)
          (set! any? true)
          (set!
            (array-ref b.instrs.slots (+ i 2)).cc
            (cast (bit-xor (cast j.cc : i64) 1) : u8)))))
    (when any? (drop-dead-instrs! b (& dead) tails))))

(define (coalesce-copies!
  [b : (&mut mo.MirFnBuilder)]
  [ds : (& DseSlots)]
  [tails : (&mut TailEnds)]) : unit
  (when
    (>= b.instrs.len 2)
    (let
      [floor : i64 (pick (> b.seh-prolog-end 0) b.seh-prolog-end 0)]
      (propagate-copies! b ds floor tails)
      (fold-mem-ops! b floor tails)
      (retarget-copies! b floor tails)
      (drop-bool-nots! b tails))))

;; ---------------------------------------------------------------------------
;; Tail merging (cross-jumping): straight-line runs that end alike in `ret`
;; or a tail `jmp sym` keep one copy of their common suffix, the last one.
;; Returns are lowered in place (each `Return`, and each return-only block at
;; a branch, gets its own epilogue), so an earlier copy usually sits right
;; behind the `jcc` that skips it: `jcc X; <copy>; X:` becomes `j!cc` to the
;; kept copy, which drops the copy and adds no instruction on either path.
;; At -O2 we also share epilogues by jumping, but keep global accesses in
;; place: their long disp32 encodings overstate the benefit of an extra jump.
;; Control flow and labels: a run of straight-line code ends there.
(define run-stop-ops : i64
  (bit-or
    (bit-or
      (bit-or
        (bit-or (shl 1 mo.mir-op-jmp) (shl 1 mo.mir-op-jcc))
        (shl 1 mo.mir-op-jcc-local))
      (bit-or
        (bit-or (shl 1 mo.mir-op-ret) (shl 1 mo.mir-op-jmp-sym))
        (shl 1 mo.mir-op-jmp-r)))
    (bit-or
      (bit-or (shl 1 mo.mir-op-local) (shl 1 mo.mir-op-label))
      (shl 1 mo.mir-op-blk-label))))

;; Every `ret` and tail `jmp sym` of a framed function, by position (`at`)
;; and the start of its block (`lo`), as `compact-block!` leaves them.
(defstruct TailEnds
  (at tail_ends.Vec)
  (lo tail_ends.Vec))

(define (tail-ends-new) : TailEnds
  (TailEnds (tail_ends.new) (tail_ends.new)))

(define tail-merge-min-bytes : i64
  6)

;; Each run is compared with at most this many later runs.
(define tail-merge-window : i64
  8)

;; Suffixes are shared up to this many instructions deep.
(define tail-merge-max-depth : i64
  64)

;; Straight-line, position-free code: no control flow, no label, and no abort
;; call (its row follows call order).
(define (tail-body? [ins : (& mo.MirInstr)]) : bool
  (let
    [op : i64 (cast ins.op : i64)]
    (not
      (or
        (!= (bit-and run-stop-ops (shl 1 op)) 0)
        (and (= op mo.mir-op-call-sym) (!= (cast ins.flags : i64) 0))))))

;; A symbol's hash: its length and last bytes.
(define (sym-key [name : (& str)]) : i64
  (let
    [len : i64 (str.string-length name)]
    [key : i64 len]
    (for [k (it.range (pick (> len 8) (- len 8) 0) len)]
      (set! key (+ (* key 31) (cast (str.string-ref name k) : i64))))
    key))

;; Each use of a symbol interns its own `imm` index, so symbols are hashed and
;; compared by name.
(define (ins-key [b : (& mo.MirFnBuilder)] [i : i64]) : i64
  (let
    [ins : mo.MirInstr (array-ref b.instrs.slots i)]
    (bit-xor
      (bit-or
        (bit-or (cast ins.op : i64) (shl (cast ins.dst : i64) 8))
        (shl (cast ins.src1 : i64) 16))
      (shl
        (if (>= (mo.mir-instr-sym ins) 0)
          (bit-xor
            (sym-key (& (array-ref b.syms.slots (mo.mir-instr-sym ins))))
            (mo.mir-instr-rest ins))
          ins.imm)
        24))))

;; Whether instructions `i` and `j` encode alike.
(define (ins=? [b : (& mo.MirFnBuilder)] [i : i64] [j : i64]) : bool
  (let
    [x (& (array-ref b.instrs.slots i))]
    [y (& (array-ref b.instrs.slots j))]
    (and
      (= x.op y.op)
      (= x.width y.width)
      (= x.cc y.cc)
      (= x.dst y.dst)
      (= x.src1 y.src1)
      (= x.src2 y.src2)
      (= x.scale y.scale)
      (= x.flags y.flags)
      (same-disp? b x y))))

;; Whether the immediates of two like instructions are equal, with symbols
;; compared by name.
(define (same-disp?
  [b : (& mo.MirFnBuilder)]
  [x : (& mo.MirInstr)]
  [y : (& mo.MirInstr)]) : bool
  (or
    (= x.imm y.imm)
    (and
      (>= (mo.mir-instr-sym (deref x)) 0)
      (= (mo.mir-instr-rest (deref x)) (mo.mir-instr-rest (deref y)))
      (str.string=?
        (& (array-ref b.syms.slots (mo.mir-instr-sym (deref x))))
        (& (array-ref b.syms.slots (mo.mir-instr-sym (deref y))))))))

;; Open-addressed table slot for `key` in a table of `mask + 1` slots.
(define (hash-slot [key : i64] [mask : i64]) : i64
  (bit-and (bit-xor key (shr key 17)) mask))

;; Merge the runs that end at `tails` (positions still current).
(define (merge-tails!
  [b : (&mut mo.MirFnBuilder)]
  [tails : (& TailEnds)]
  [jump? : bool]) : unit
  (when (< tails.at.len 2) (return unit))
  (let
    [n : i64 b.instrs.len]
    [ends : i64 tails.at.len]
    ;; Run t is instructions [lo, hi] ending at hi. A merged run drops its
    ;; [cut, hi] (cut >= 0): the `jcc` before it, inverted, goes to label
    ;; `tlbl`; a kept run has a label at depth d (position hi - d) for each
    ;; bit d of `lmask`.
    [lo : (__tl_dyn-array i64) (__tl_make-array i64 ends)]
    [hi : (__tl_dyn-array i64) (__tl_make-array i64 ends)]
    [cut : (__tl_dyn-array i64) (__tl_make-array i64 ends)]
    [tlbl : (__tl_dyn-array i64) (__tl_make-array i64 ends)]
    [lmask : (__tl_dyn-array i64) (__tl_make-array i64 ends)]
    [jmp : (__tl_dyn-array bool) (__tl_make-array bool ends)]
    [cnt : i64 0]
    (for [j (it.range 0 ends)]
      (let
        [i : i64 (array-ref tails.at.slots j)]
        [l0 : i64 (array-ref tails.lo.slots j)]
        ;; Runs of one instruction never pay for a jump: leave them out.
        (when
          (and (> i l0) (tail-body? (& (array-ref b.instrs.slots (- i 1)))))
          (set! (array-ref lo cnt) l0)
          (set! (array-ref hi cnt) i)
          (set! (array-ref cut cnt) -1)
          (set! (array-ref lmask cnt) 0)
          (+= cnt 1))))
    (when (< cnt 2) (return unit))
    (let
      [tmask : i64
        (let
          [m : i64 4]
          (while (< m (* 2 cnt))
            (set! m (* m 2)))
          (- m 1))]
      ;; Runs by their last two instructions: `head` has the latest run
      ;; seen (each run links to the one seen before it); labels by position.
      [head : (__tl_dyn-array i64) (__tl_make-array i64 (+ tmask 1))]
      [link : (__tl_dyn-array i64) (__tl_make-array i64 cnt)]
      [via : (__tl_dyn-array i64) (__tl_make-array i64 cnt)]
      [lpos : (__tl_dyn-array i64) (__tl_make-array i64 (+ tmask 1))]
      [lid : (__tl_dyn-array i64) (__tl_make-array i64 (+ tmask 1))]
      [low : i64 n]
      [hit : (__tl_dyn-array bool) (__tl_make-array bool 0)]
      [t : i64 (- cnt 1)]
      (for [s (it.range 0 (+ tmask 1))]
        (set! (array-ref head s) -1)
        (set! (array-ref lpos s) -1))
      ;; Later runs first: each is compared with the nearest later runs that
      ;; end the same way and jumps into the longest common suffix.
      (while (>= t 0)
        (let
          [th : i64 (array-ref hi t)]
          [s : i64
            (hash-slot
              (bit-xor (ins-key b th) (* (ins-key b (- th 1)) 31))
              tmask)]
          (while (and
            (>= (array-ref head s) 0)
            (not
              (and
                (ins=? b (array-ref hi (array-ref head s)) th)
                (ins=? b (- (array-ref hi (array-ref head s)) 1) (- th 1)))))
            (set! s (bit-and (+ s 1) tmask)))
          (let
            [v : i64 (array-ref head s)]
            [tries : i64 tail-merge-window]
            [best : i64 0]
            [u : i64 -1]
            (while (and (>= v 0) (> tries 0))
              (let
                [vh : i64 (array-ref hi v)]
                [l : i64 2]
                (while (and
                  (< l tail-merge-max-depth)
                  (>= (- th l) (array-ref lo t))
                  (>= (- vh l) (array-ref lo v))
                  (tail-body? (& (array-ref b.instrs.slots (- th l))))
                  (ins=? b (- th l) (- vh l)))
                  (+= l 1))
                (when (> l best) (set! best l) (set! u v)))
              (set! v (array-ref link v))
              (-= tries 1))
            (let
              [c : i64 (+ (- th best) 1)]
              [fold? : bool (and (>= u 0) (fold-ok? b c th (&mut hit)))]
              [jmp? : bool
                (= (cast (array-ref b.instrs.slots th).op : i64) mo.mir-op-jmp)]
              [bytes : i64 0]
              (when
                (or
                  fold?
                  (and
                    jump?
                    (>= u 0)
                    (not
                      (any? [i (it.range c th)]
                        (=
                          (cast (array-ref b.instrs.slots i).src1 : i64)
                          mo.mir-rip-reg)))))
                (for [i (it.range c (+ th 1))]
                  (+=
                    bytes
                    (mo.mir-instr-bytes (& (array-ref b.instrs.slots i)))))
                (when
                  (or jmp? (>= bytes tail-merge-min-bytes))
                  ;; A suffix that run u itself jumps away to lives on in u's
                  ;; target.
                  (while (and
                    (>= (array-ref cut u) 0)
                    (>= (+ (- (array-ref hi u) best) 1) (array-ref cut u)))
                    (set! u (array-ref via u)))
                  (let
                    [p : i64 (+ (- (array-ref hi u) best) 1)]
                    [ps : i64 (hash-slot p tmask)]
                    (while (and
                      (>= (array-ref lpos ps) 0)
                      (!= (array-ref lpos ps) p))
                      (set! ps (bit-and (+ ps 1) tmask)))
                    (when
                      (< (array-ref lpos ps) 0)
                      (set! (array-ref lpos ps) p)
                      (set! (array-ref lid ps) (mo.mir-fn-builder-new-label! b))
                      (set!
                        (array-ref lmask u)
                        (bit-or (array-ref lmask u) (shl 1 (- best 1)))))
                    (set! (array-ref cut t) c)
                    (set! (array-ref via t) u)
                    (set! (array-ref jmp t) (not fold?))
                    (set! (array-ref tlbl t) (array-ref lid ps))
                    (set! low c))))))
          (set! (array-ref link t) (array-ref head s))
          (set! (array-ref head s) t))
        (-= t 1))
      (when (= low n) (return unit))
      ;; Rewrite [low, n) in place, front to back, moving the stretches
      ;; between edits: each label's first merge lies before it and drops at
      ;; least two instructions, so writes never overtake reads. Block starts
      ;; and --debug line rows move with their instruction, or onto the label
      ;; now in front of it. Rows of a dropped run land on what follows it.
      (let
        [wp : i64 low]
        [i : i64 low]
        [bj : i64 (shift-down! (&mut b.block-starts) 0 1 (- low 1) 0)]
        [lc0 : i64 (mo.mir-fn-builder-loc-cursor b low)]
        [lc : i64 lc0]
        (for [r (it.range 0 cnt)]
          (let
            [m : i64 (array-ref lmask r)]
            [d : i64 (- tail-merge-max-depth 1)]
            (while (and (!= m 0) (>= d 0))
              (when
                (!= (bit-and m (shl 1 d)) 0)
                (let
                  [p : i64 (- (array-ref hi r) d)]
                  [ps : i64 (hash-slot p tmask)]
                  (while (!= (array-ref lpos ps) p)
                    (set! ps (bit-and (+ ps 1) tmask)))
                  (set! bj (shift-down! (&mut b.block-starts) bj 1 p (- i wp)))
                  (set! lc (shift-down! (&mut b.locs) lc 2 p (- i wp)))
                  (set! wp (move-span! b i p wp))
                  (set! i p)
                  (set!
                    (array-ref b.instrs.slots wp)
                    (mk-ins mo.mir-op-local 0 0 0 0 0 (array-ref lid ps)))
                  (+= wp 1)
                  (set! m (bit-and m (bit-not (shl 1 d))))))
              (-= d 1))
            (when
              (>= (array-ref cut r) 0)
              (let
                [c : i64 (array-ref cut r)]
                [h : i64 (array-ref hi r)]
                ;; A block of its own starts at `c`, none later in the run.
                (set! bj (shift-down! (&mut b.block-starts) bj 1 c (- i wp)))
                (set! lc (shift-down! (&mut b.locs) lc 2 c (- i wp)))
                (set! wp (move-span! b i c wp))
                (set! lc (mo.mir-fn-builder-remap-locs! b lc h wp))
                (if (array-ref jmp r)
                  (begin
                    (set!
                      (array-ref b.instrs.slots wp)
                      (mo.mir-branch mo.mir-op-jmp-local 0 (array-ref tlbl r)))
                    (+= wp 1))
                  ;; `jcc X; <run>; X:` -> `j!cc <kept copy>`.
                  (let
                    [jc : mo.MirInstr (array-ref b.instrs.slots (- wp 1))]
                    (set!
                      (array-ref b.instrs.slots (- wp 1))
                      (mo.mir-branch
                        mo.mir-op-jcc-local
                        (bit-xor (cast jc.cc : i64) 1)
                        (array-ref tlbl r)))))
                (set! i (+ h 1))))))
        (shift-down! (&mut b.block-starts) bj 1 n (- i wp))
        (shift-down! (&mut b.locs) lc 2 n (- i wp))
        (set! b.instrs.len (move-span! b i n wp))
        (mo.mir-fn-builder-unique-locs! b lc0)))))

;; Whether the run [c, h] can fold into the `jcc` right before it: that
;; `jcc` skips exactly the run, and nothing else enters it (when it is a
;; block of its own, no branch names that block; `hit` caches the targets).
(define (fold-ok?
  [b : (& mo.MirFnBuilder)]
  [c : i64]
  [h : i64]
  [hit : (&mut (__tl_dyn-array bool))]) : bool
  (when (< c 1) (return false))
  (let
    [nb : i64 b.block-starts.len]
    [jc : mo.MirInstr (array-ref b.instrs.slots (- c 1))]
    [lo : i64 0]
    [hi : i64 nb]
    (unless
      (and
        (= (cast jc.op : i64) mo.mir-op-jcc)
        (>= jc.imm 0)
        (< jc.imm nb)
        (= (array-ref b.block-starts.slots jc.imm) (+ h 1)))
      (return false))
    ;; The first block starting at or after `c`.
    (while (< lo hi)
      (let
        [mid : i64 (/ (+ lo hi) 2)]
        (if (< (array-ref b.block-starts.slots mid) c)
          (set! lo (+ mid 1))
          (set! hi mid))))
    (cond
      [(or (>= lo nb) (> (array-ref b.block-starts.slots lo) c)) true]
      [(and (< (+ lo 1) nb) (<= (array-ref b.block-starts.slots (+ lo 1)) c))
        false]
      [else
        (when
          (= (array-length (deref hit)) 0)
          (set! (deref hit) (blk-targets b nb)))
        (not (array-ref (deref hit) lo))])))

;; Move instructions [from, to) down to `wp`; returns the index after them.
(define (move-span!
  [b : (&mut mo.MirFnBuilder)]
  [from : i64]
  [to : i64]
  [wp : i64]) : i64
  (when
    (!= wp from)
    (for [k (it.range from to)]
      (set!
        (array-ref b.instrs.slots (+ wp (- k from)))
        (array-ref b.instrs.slots k))))
  (+ wp (- to from)))

;; ---------------------------------------------------------------------------
;; Block layout: the order MIR emits a function's IR blocks in. The entry
;; stays first (the prologue, its SEH description and the block-0 split
;; anchor there). A block that leaves the function from inside a loop's IR
;; span sinks, in order, to the end, out of the loop's way. Then every loop
;; laid out as one run, header first, whose bottom block jumps back to the
;; header, is rotated to end at an exiting block X whose other arm stays in
;; the loop at X's layout successor (the last one that exits to the block
;; after the run, else the last one): the latch falls into the header and
;; the back edge is X's `jcc`, for one `jmp` per loop entry instead of one
;; per iteration (LLVM `rotateLoop`; the legacy
;; `compiler-backend-placement-rotate!`). Phi
;; edges, trampolines and branch inversion all follow from MIR block ids, so
;; they need nothing here. A block without a terminator falls into its IR
;; successor: such a function keeps IR order. A block ending in a `never`
;; call leaves the function too, so it sinks as cold.
;; -1 falls through (no terminator), 1 leaves the function, else 0.
(define (layout-class [instrs : (& ir.CompilerIrInstrSeq)]) : i64
  (when (= instrs.len 0) (return -1))
  (let
    [last (& (array-ref instrs.slots (- instrs.len 1)))]
    (cond
      [(match last
          [(or (Return _) (TailCall _ _ _) (Call _ _ _ (Never))) true]
          [_ false])
        1]
      [(not (ir.compiler-ir-instr-terminator? last)) -1]
      [else 0])))

;; Whether the terminator of block `bi` (`instrs`) has a backward edge; mark
;; in `span` (a difference array, `n + 1` long) the blocks strictly between
;; its lowest target and `bi`.
(define (mark-back-span!
  [lbls : (& lmap.Map)]
  [instrs : (& ir.CompilerIrInstrSeq)]
  [bi : i64]
  [span : (&mut (__tl_dyn-array i64))]) : bool
  (let
    [t1 : i64 -1]
    [t2 : i64 -1]
    (match (& (array-ref instrs.slots (- instrs.len 1)))
      [(Jump t) (set! t1 (lbl-of lbls t))]
      [(or (Branch _ t f) (TotalEnumBranch _ t f))
        (set! t1 (lbl-of lbls t))
        (set! t2 (lbl-of lbls f))]
      [_ unit])
    (let
      [t : i64 (pick (and (>= t2 0) (or (< t1 0) (< t2 t1))) t2 t1)]
      [back? : bool (and (>= t 0) (<= t bi))]
      (when
        (and back? (< t bi))
        (set! (array-ref span (+ t 1)) (+ (array-ref span (+ t 1)) 1))
        (set! (array-ref span bi) (- (array-ref span bi) 1)))
      back?)))

;; The block the two-arm terminator of `instrs` leaves the loop stamped `gen`
;; for, when its other arm continues the loop at layout successor `nb`; else
;; -1.
(define (loop-exit
  [nest : (& regalloc.CompilerRegLoopNest)]
  [lbls : (& lmap.Map)]
  [instrs : (& ir.CompilerIrInstrSeq)]
  [nb : i64]
  [gen : i64]) : i64
  (match (& (array-ref instrs.slots (- instrs.len 1)))
    [(or (Branch _ tl fl) (TotalEnumBranch _ tl fl))
      (let
        [tb : i64 (lbl-of lbls tl)]
        [fb : i64 (lbl-of lbls fl)]
        [tin : bool (regalloc.compiler-reg-loop-nest-member? nest tb gen)]
        [fin : bool (regalloc.compiler-reg-loop-nest-member? nest fb gen)]
        (cond
          [(and tin (not fin) (= tb nb)) fb]
          [(and fin (not tin) (= fb nb)) tb]
          [else -1]))]
    [_ -1]))

(define (blk-instrs [seq : (& s ir.CompilerIrBlockSeq)] [bi : i64]) : (&
    s
    ir.CompilerIrInstrSeq)
  (match (& (array-ref seq.slots bi))
    [(Block _ instrs) instrs]))

;; Rotate the loop headed by `h` (see the block layout note).
(define (rotate-loop!
  [nest : (& regalloc.CompilerRegLoopNest)]
  [seq : (& ir.CompilerIrBlockSeq)]
  [lbls : (& lmap.Map)]
  [order : (&mut (__tl_dyn-array i64))]
  [pos : (&mut (__tl_dyn-array i64))]
  [h : i64]
  [gen : i64]) : unit
  (let
    [total : i64 (regalloc.compiler-reg-loop-nest-header-members! nest h gen)]
    [lo : i64 (array-ref pos h)]
    [hi : i64 lo]
    [x : i64 (- lo 1)]
    [ex : i64 -1]
    [after : i64 -1]
    (for [k (it.range 0 total)]
      (let
        [p : i64 (array-ref pos (array-ref nest.members k))]
        (when (< p lo) (return unit))
        (when (> p hi) (set! hi p))))
    (when (or (= lo 0) (!= (- hi lo) total)) (return unit))
    (when (< (+ hi 1) seq.len) (set! after (array-ref order (+ hi 1))))
    (let
      [bot (blk-instrs seq (array-ref order hi))]
      (match (& (array-ref bot.slots (- bot.len 1)))
        [(Jump t) (when (!= (lbl-of lbls t) h) (return unit))]
        [_ (return unit)]))
    (for [p (it.range lo hi)]
      (let
        [e : i64
          (loop-exit
            nest
            lbls
            (blk-instrs seq (array-ref order p))
            (array-ref order (+ p 1))
            gen)]
        (when
          (and (>= e 0) (or (< x lo) (!= ex after) (= e after)))
          (set! x p)
          (set! ex e))))
    (when (< x lo) (return unit))
    (let
      [run : (__tl_dyn-array i64) (__tl_make-array i64 (+ (- hi lo) 1))]
      [w : i64 0]
      (for [p (it.range (+ x 1) (+ hi 1))]
        (set! (array-ref run w) (array-ref order p))
        (+= w 1))
      (for [p (it.range lo (+ x 1))]
        (set! (array-ref run w) (array-ref order p))
        (+= w 1))
      (for [k (it.range 0 w)]
        (set! (array-ref order (+ lo k)) (array-ref run k))
        (set! (array-ref pos (array-ref run k)) (+ lo k))))))

;; The first layout position from which every block sinks: those blocks
;; branch nowhere, so once it is reached every branch into them is emitted.
(define (sunk-tail [ctx : (& LeafCtx)] [seq : (& ir.CompilerIrBlockSeq)]) : i64
  (let
    [p : i64 seq.len]
    (while (and
      (> p 1)
      (> (layout-class (blk-instrs seq (array-ref ctx.order (- p 1)))) 0))
      (-= p 1))
    p))

;; Per MIR block below `n`: some emitted `jmp`, `jcc` or switch entry names it.
(define (blk-targets [b : (& mo.MirFnBuilder)] [n : i64]) : (__tl_dyn-array
    bool)
  (let
    [hit : (__tl_dyn-array bool) (__tl_make-array bool n)]
    (for [k (it.range 0 n)]
      (set! (array-ref hit k) false))
    (for [i (it.range 0 b.instrs.len)]
      (let
        [ins : mo.MirInstr (array-ref b.instrs.slots i)]
        [op : i64 (cast ins.op : i64)]
        [t : i64
          (cond
            [(or (= op mo.mir-op-jmp) (= op mo.mir-op-jcc)) ins.imm]
            [(= op mo.mir-op-blk-label) (bit-and ins.imm 0xfffff)]
            [else -1])]
        (when (and (>= t 0) (< t n)) (set! (array-ref hit t) true))))
    hit))

;; The last instruction emitted may run on into the next block.
(define (falls-in? [b : (& mo.MirFnBuilder)]) : bool
  (or
    (= b.instrs.len 0)
    (let
      [op : i64 (cast (array-ref b.instrs.slots (- b.instrs.len 1)).op : i64)]
      (not
        (or
          (= op mo.mir-op-jmp)
          (= op mo.mir-op-jmp-local)
          (= op mo.mir-op-ret)
          (= op mo.mir-op-jmp-sym)
          (= op mo.mir-op-jmp-r))))))

;; Fill `order` (and its inverse `pos`) with the layout of `seq`.
(define (layout-blocks!
  [seq : (& ir.CompilerIrBlockSeq)]
  [lbls : (& lmap.Map)]
  [order : (&mut (__tl_dyn-array i64))]
  [pos : (&mut (__tl_dyn-array i64))]) : unit
  (let
    [n : i64 seq.len]
    [w : i64 0]
    [back? : bool false]
    [span : (__tl_dyn-array i64) (__tl_make-array i64 (+ n 1))]
    (for [bi (it.range 0 (+ n 1))]
      (set! (array-ref span bi) 0))
    ;; IR order first: a block without a terminator keeps it whole.
    (for [bi (it.range 0 n)]
      (set! (array-ref order bi) bi)
      (set! (array-ref pos bi) bi))
    (for [bi (it.range 0 n)]
      (let
        [instrs (blk-instrs seq bi)]
        (when (< (layout-class instrs) 0) (return unit))
        (when (mark-back-span! lbls instrs bi (&mut span)) (set! back? true))))
    (for [bi (it.range 1 n)]
      (set!
        (array-ref span bi)
        (+ (array-ref span bi) (array-ref span (- bi 1)))))
    (for [pass (it.range 0 2)]
      (for [bi (it.range 0 n)]
        (let
          [c : i64 (layout-class (blk-instrs seq bi))]
          [sink? : bool (and (> bi 0) (= c 1) (> (array-ref span bi) 0))]
          (when
            (= (pick sink? 1 0) pass)
            (set! (array-ref order w) bi)
            (set! (array-ref pos bi) w)
            (+= w 1)))))
    (when
      back?
      (let
        [nest : regalloc.CompilerRegLoopNest
          (regalloc.compiler-reg-loop-nest-build-seq seq)]
        (for [k (it.range 0 nest.header-count)]
          (rotate-loop!
            (& nest)
            seq
            lbls
            order
            pos
            (array-ref nest.headers k)
            (+ k 1)))))))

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
  [anchor? : bool]
  [sym : (& str)]
  [dse : (& DseSlots)]
  [ispans : (& ir.CompilerSourceSpansInstrEntryList)]
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]
  [floc : i64]
  [drec : (& mir_dbg.MirDebugFn)]) : opt64.Option
  (let
    [tramps : phi_tramps.Vec (phi_tramps.new)]
    [tails : TailEnds (tail-ends-new)]
    [clob : ClobberAcc (ClobberAcc 0 0 false)]
    [ret-gp : i64 0]
    [dbg? : bool (bs.compiler-backend-state-debug-info? st)]
    [o2? : bool (bs.compiler-backend-state-scalar-registers-enabled? st)]
    [tail : i64 (sunk-tail ctx seq)]
    [hit : (__tl_dyn-array bool) (__tl_make-array bool 0)]
    [open? : bool true]
    (for [p (it.range 0 seq.len)]
      (when (> p 0) (mo.mir-fn-builder-begin-block! b))
      (when (= p tail) (set! hit (blk-targets b (+ seq.len ctx.boff))))
      (match (& (array-ref seq.slots (array-ref ctx.order p)))
        [(Block blbl instrs)
          (let
            [bi : i64 (array-ref ctx.order p)]
            [blk-start : i64 b.instrs.len]
            [cur : i64 (+ p ctx.boff)]
            [skip? : bool
              (or
                (bc.compiler-backend-dead-total-switch-trap-block?
                  seq
                  bi
                  blbl
                  instrs)
                (and
                  (>= p tail)
                  ctx.framed?
                  (ret-blk? ctx seq bi)
                  (not (array-ref hit cur))
                  (not open?)))]
            [ii : i64 (pick skip? instrs.len 0)]
            (while (< ii instrs.len)
              (when
                dbg?
                (mo.mir-fn-builder-note-loc!
                  b
                  (dbg-instr-loc
                    span-index
                    ispans
                    ctx.fname
                    floc
                    (& (array-ref instrs.slots ii)))))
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
            (compact-block! b ctx blk-start (&mut tails))
            (unless
              skip?
              (set! open? (or (= b.instrs.len blk-start) (falls-in? b)))))]))
    ;; Writes on a cold abort path never reach a caller: summarize the body
    ;; and the Phi edges only, as the legacy IPRA skips noreturn aborts.
    (set! ret-gp (mo.mir-fn-builder-clobber-gp b))
    (for [ti (it.range 0 tramps.len)]
      (let
        [tr : PhiTramp (array-ref tramps.slots ti)]
        [t0 : i64 b.instrs.len]
        (mo.mir-fn-builder-begin-block! b)
        (let
          [tstart : i64 b.instrs.len]
          (if tr.abort?
            (unless (emit-abort-stub! b ctx fa plan pi seq tr) (return (None)))
            (begin
              (unless
                (emit-phi-edge! b ctx pi seq tr.from-lbl tr.dst-bi)
                (return (None)))
              (br! b mo.mir-op-jmp 0 (blk-lbl ctx tr.dst-bi))))
          (compact-block! b ctx tstart (&mut tails))
          (unless
            tr.abort?
            (set!
              ret-gp
              (bit-or
                ret-gp
                (mo.mir-fn-builder-clobber-gp-in b t0 b.instrs.len)))))))
    ;; Keep `.word` case offsets of a compact table within 16 bits.
    (when (and ctx.compact? (> b.instrs.len 2000)) (return (None)))
    ;; The function is final: register its new copy thunks, in the order
    ;; their indices were predicted.
    (for [i (it.range 0 b.thunk-keys.len)]
      (in-arena
        (bsc.compiler-backend-copy-thunk-arena-ensure! st)
        (bsc.compiler-backend-copy-thunk-register
          (str.copy (& (array-ref b.thunk-keys.slots i)))
          (str.copy (& (array-ref b.thunk-bodies.slots i)))
          st)))
    ;; Unwinding needs the frame pointer even when the body never reads it.
    (when (and o2? (not dbg?)) (coalesce-copies! b dse (&mut tails)))
    ;; Dead stores go before merging: copies of one return may store to slots
    ;; of their own.
    (drop-dead-spill-stores! b dse (&mut tails))
    ;; The legacy -O2 layout shares returns by a `jmp` too.
    (when ctx.framed? (merge-tails! b (& tails) ctx.o2?))
    (when ctx.framed? (drop-idle-saves! b ctx (&mut tails)))
    (when
      (and ctx.framed? o2?)
      (drop-idle-frame! b ctx (&mut tails))
      (thread-jumps! b))
    (when anchor? (anchor-frame! b))
    ;; Legacy Win64 lowering closes a body that ends in a (noreturn) call with
    ;; `ud2`, keeping the return address inside the function's unwind range.
    (when
      (and
        ctx.win?
        (> b.instrs.len 0)
        (=
          (cast (array-ref b.instrs.slots (- b.instrs.len 1)).op : i64)
          mo.mir-op-call-sym))
      (br! b mo.mir-op-ud2 0 0))
    (when
      dbg?
      (set!
        b.debug-fn
        (mir_dbg.mir-debug-sink-push-fn!
          (mo.mir-data-sink-debug
            (mo.mir-data-sink-from-address
              (bs.compiler-backend-state-mir-data-sink-address st)))
          drec)))
    (mo.mir-fn-builder-commit!
      (mo.mir-data-sink-from-address
        (bs.compiler-backend-state-mir-data-sink-address st))
      sym
      (bs.compiler-backend-state-function-sections? st target)
      cold?
      (if (and (not cold?) (bs.compiler-backend-state-loop-align-enabled? st))
        16
        1)
      b)
    (let
      [tot-gp : i64 (bit-and (bit-or ret-gp clob.gp) caller-gp-mask)]
      [tot-xmm : i64
        (bit-and (bit-or (mo.mir-fn-builder-clobber-xmm b) clob.xmm) 0xffff)]
      (Some
        (bit-or
          (bit-or tot-gp (shl tot-xmm 16))
          (pick clob.fail-closed? (shl 1 32) 0))))))

;; Preserve legacy layout for self-recursion and backward edges. Adding the
;; current label before testing the terminator includes a self-loop.
(define (legacy-shape? [blocks : (& ir.CompilerIrBlockList)] [fname : i64]) : bool
  (match blocks
    [(Array seq)
      (let
        [seen : lmap.Map (lmap.with-capacity seq.len)]
        (for [bi (it.range 0 seq.len)]
          (let
            [blk (& (array-ref seq.slots bi))]
            (when (regalloc.reg-ch-blk-self-call? fname blk) (return true))
            (match blk
              [(Block label ins)
                (lmap.insert-ref! (&mut seen) label bi)
                (match (& (array-ref ins.slots (- ins.len 1)))
                  [(Jump l) (when (>= (lbl-of (& seen) l) 0) (return true))]
                  [(or (Branch _ tl fl) (TotalEnumBranch _ tl fl))
                    (when
                      (or
                        (>= (lbl-of (& seen) tl) 0)
                        (>= (lbl-of (& seen) fl) 0))
                      (return true))]
                  [(or (Switch _ _ cases dl) (TotalEnumSwitch _ _ cases dl _))
                    (when (>= (lbl-of (& seen) dl) 0) (return true))
                    (for [k (it.range 0 cases.len)]
                      (match (& (array-ref cases.slots k))
                        [(Case _ cl)
                          (when (>= (lbl-of (& seen) cl) 0) (return true))]))]
                  [_ unit])])))
        false)]))

;; Only terminal Never calls may need a pad. Exclude tail calls, copy
;; helpers, checked operations with abort stubs and unknown instructions.
(define (terminal-calls-only? [seq : (& ir.CompilerIrBlockSeq)]) : bool
  (for [bi (it.range 0 seq.len)]
    (let
      [ins (blk-instrs seq bi)]
      (for [i (it.range 0 ins.len)]
        (match (& (array-ref ins.slots i))
          [(Call _ _ _ (Never)) (unless (= (+ i 1) ins.len) (return false))]
          [(BinOp _ op _ _ _)
            (when
              (or (> (divmod-kind op) 0) (ir.compiler-ir-binop-shift? op))
              (return false))]
          [(or (Mov _ _ _) (Pack _ _ _) (Word _ _ _ _) (Load _ _ _)
               (Gep _ _ _ _) (Cast _ _ _ _) (Bitcast _ _ _ _) (UnOp _ _ _ _)
               (Select _) (Phi _ _ _) (Branch _ _ _) (Jump _) (Return _))
            unit]
          [_ (return false)]))))
  true)

(define (blk-calls? [ins : (& ir.CompilerIrInstrSeq)]) : bool
  (any? [i (it.range 0 (- ins.len 1))]
    (match (& (array-ref ins.slots i))
      [(Call _ _ _ _) true]
      [_ false])))

;; Push the unseen block of label `l`; the new stack depth.
(define (cfe-push!
  [lbls : (& lmap.Map)]
  [seen : (&mut (__tl_dyn-array bool))]
  [stack : (&mut (__tl_dyn-array i64))]
  [sp : i64]
  [l : i64]) : i64
  (let
    [t : i64 (lbl-of lbls l)]
    (if (or (< t 0) (array-ref seen t))
      sp
      (begin
        (set! (array-ref seen t) true)
        (set! (array-ref stack sp) t)
        (+ sp 1)))))

;; Whether a call-free path leads from the entry to a return or tail call: a
;; path the legacy shrink-wrap keeps frameless (the prologue moves to the
;; blocks that need it).
(define (call-free-exit?
  [seq : (& ir.CompilerIrBlockSeq)]
  [lbls : (& lmap.Map)]) : bool
  (let
    [seen : (__tl_dyn-array bool) (__tl_make-array bool seq.len)]
    [stack : (__tl_dyn-array i64) (__tl_make-array i64 seq.len)]
    [sp : i64 1]
    (for [k (it.range 0 seq.len)]
      (set! (array-ref seen k) false))
    (set! (array-ref stack 0) 0)
    (set! (array-ref seen 0) true)
    (while (> sp 0)
      (-= sp 1)
      (match (& (array-ref seq.slots (array-ref stack sp)))
        [(Block _ ins)
          (when (blk-calls? ins) (continue))
          (match (& (array-ref ins.slots (- ins.len 1)))
            [(or (Return _) (TailCall _ _ _)) (return true)]
            [(Jump l) (set! sp (cfe-push! lbls (&mut seen) (&mut stack) sp l))]
            [(or (Branch _ tl fl) (TotalEnumBranch _ tl fl))
              (set! sp (cfe-push! lbls (&mut seen) (&mut stack) sp tl))
              (set! sp (cfe-push! lbls (&mut seen) (&mut stack) sp fl))]
            [(or (Switch _ _ cases dl) (TotalEnumSwitch _ _ cases dl _))
              (set! sp (cfe-push! lbls (&mut seen) (&mut stack) sp dl))
              (for [k (it.range 0 cases.len)]
                (match (& (array-ref cases.slots k))
                  [(Case _ cl)
                    (set! sp (cfe-push! lbls (&mut seen) (&mut stack) sp cl))]))]
            [_ unit])]))
    false))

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
  [anchor-ok? : bool]
  [use-vars : i64]
  [use-blocks : (& blk ir.CompilerIrBlockList)]
  [sym : (& str)]
  [spans : (& ir.CompilerSourceSpans)]
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]
  [fname : i64]
  [compact? : bool]
  [ipra-ctx : i64]
  [cur-scc : i64]
  [framed? : bool]) : opt64.Option
  (match use-blocks
    [(Array seq)
      (when (<= seq.len 0) (return (None)))
      (let
        [scan : ScanInfo
          (scan-fn bases tp pi use-vars params (ty-of bases pi ret-ty true) seq)]
        [regs : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [regs1 : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [slots : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [dparam : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        [remats : (__tl_dyn-array ir.CompilerIrValue)
          (__tl_make-array ir.CompilerIrValue use-vars)]
        [remats1 : (__tl_dyn-array ir.CompilerIrValue)
          (__tl_make-array ir.CompilerIrValue use-vars)]
        [rloads : (__tl_dyn-array i64) (__tl_make-array i64 use-vars)]
        (unless scan.ok (return (None)))
        (for [v (it.range 0 use-vars)]
          (set! (array-ref regs v) reg-dead)
          (set! (array-ref remats v) (ir.CompilerIrValue.Unit))
          (set! (array-ref remats1 v) (ir.CompilerIrValue.Unit))
          (set! (array-ref rloads v) -1))
        (let
          [used : i64
            (if o2?
              (assign-o2-from-plan!
                use-vars
                (& scan)
                o2-asgn
                (&mut regs)
                (&mut regs1)
                (&mut remats)
                (&mut rloads))
              (assign-o1! tp.abi params use-vars (& scan) (&mut regs)))]
          (when (< used 0) (return (None)))
          (const-packs!
            seq
            params
            (& scan.var-tys)
            (& scan.force-stack)
            (&mut regs)
            (&mut remats)
            (&mut remats1))
          (let
            [in-reg-cnt : i64
              (abi.compiler-abi-gp-arg-register-count tp.abi (Internal))]
            [addr-srcs : (__tl_dyn-array i64)
              (if (and o2? framed?)
                (frame-addr-srcs seq (& scan) (&mut regs))
                (__tl_make-array i64 0))]
            [in-stack-args : i64
              (pick (> scan.in-words in-reg-cnt) (- scan.in-words in-reg-cnt) 0)]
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
                scan.var-div?
                (> in-stack-args 0))]
            [free-caller : i64
              (bit-and
                (bit-and caller-gp-mask (bit-not used))
                (bit-not (pick scan.var-div? ar-div-mask 0)))]
            [free-callee : i64 (bit-and callee-gp-mask (bit-not used))]
            [s1 : i64 (first-free free-caller)]
            [s2 : i64
              (if (>= s1 0)
                (first-free (bit-and free-caller (bit-not (shl 1 s1))))
                -1)]
            [anchor? : bool
              (and
                anchor-ok?
                scan.has-calls?
                (>= local-bytes 64)
                (= (bit-and used (shl 1 r-rbp)) 0))]
            [saved-mask : i64 (bit-and used callee-gp-mask)]
            ;; A Linux debug build keeps the %rbp frame chain (saved first).
            [fp : bool
              (and (bs.compiler-backend-state-debug-info? st) (not tp.windows))]
            [saved-regs : (Array i64 8) (array (pick fp r-rbp 0) 0 0 0 0 0 0 0)]
            [saved-cnt : i64 (pick fp 1 0)]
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
            (when
              (or anchor? (!= (bit-and used (shl 1 r-rbp)) 0))
              (set! (array-ref saved-regs saved-cnt) r-rbp)
              (+= saved-cnt 1))
            (when
              (and
                o2?
                framed?
                (or (> saved-cnt 0) (> local-bytes 0))
                (call-free-exit? seq (& scan.lbl-to-blk)))
              (return (None)))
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
                  (= scan.max-out-bytes 0)
                  (> local-bytes 0)
                  (<= local-bytes 128))]
              [raw-sub : i64 (+ scan.max-out-bytes local-bytes)]
              ;; With no frame to shrink or restore, align only the call
              ;; block. Ordinary returns keep the incoming stack pointer.
              [pad-terminal? : bool
                (and
                  tp.linux
                  (not tp.seh-unwind)
                  (not fp)
                  scan.has-calls?
                  (= saved-cnt 0)
                  (= raw-sub 0)
                  (= in-stack-args 0)
                  (terminal-calls-only? seq))]
              [sub-bytes : i64
                (if (or
                  pad-terminal?
                  (and (not scan.has-calls?) (or (= local-bytes 0) red-zone?)))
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
              [b : mo.MirFnBuilder
                (mo.mir-fn-builder-with-capacity (mir-capacity-hint seq))]
              [dbg? : bool (bs.compiler-backend-state-debug-info? st)]
              [fsrc : ir.CompilerMaybeSourceLocation
                (if dbg?
                  (bs.compiler-backend-source-span-index-lookup-location
                    spans
                    span-index
                    (ir.compiler-ir-symbol-typed-id fname))
                  (ir.CompilerMaybeSourceLocation.No))]
              [floc : i64 (dbg-loc span-index (& fsrc))]
              [ispans : ir.CompilerSourceSpansInstrEntryList
                (if dbg?
                  (bs.compiler-backend-function-instr-spans
                    spans
                    span-index
                    fname)
                  (ir.compiler-source-spans-instr-entry-list-empty false))]
              [drec : mir_dbg.MirDebugFn
                (dbg-record st pi fname (& fsrc) (and dbg? fp))]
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
              (mo.mir-fn-builder-note-loc! (&mut b) floc)
              (emit-prologue!
                (&mut b)
                tp.windows
                (& saved-regs)
                saved-cnt
                fp
                sub-bytes
                scan.has-calls?)
              (when
                anchor?
                (mem!
                  (&mut b)
                  mo.mir-op-lea-idx
                  8
                  r-rbp
                  r-rsp
                  no-reg
                  0
                  0
                  frame-anchor))
              (unless
                (emit-entry-moves!
                  (&mut b)
                  tp.abi
                  params
                  (& scan.var-refs)
                  (& regs)
                  (& slots)
                  (& regs1)
                  (& scan.var-tys)
                  (& scan.ppos)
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
                [order : (__tl_dyn-array i64) (__tl_make-array i64 seq.len)]
                [pos : (__tl_dyn-array i64) (__tl_make-array i64 seq.len)]
                (layout-blocks! seq (& scan.lbl-to-blk) (&mut order) (&mut pos))
                (let
                  [da0 : (__tl_dyn-array MirAddr)
                    (defer-scan
                      bases
                      seq
                      use-vars
                      framed?
                      (& regs)
                      (& (word1-regs (& scan.var-tys) (& regs) (& regs1)))
                      (& scan.use-counts))]
                  [_addrs : unit
                    (for [v (it.range 0 (array-length addr-srcs))]
                      (when
                        (>= (array-ref addr-srcs v) 0)
                        (set!
                          (array-ref da0 v)
                          (MirAddr
                            true
                            r-rsp
                            no-reg
                            0
                            (array-ref slots (array-ref addr-srcs v))))))]
                  [dse : DseSlots
                    (dse-slots
                      use-vars
                      (& regs)
                      (& slots)
                      (& dparam)
                      (& scan)
                      loc-bias
                      local-bytes)]
                  [ctx : LeafCtx
                    (LeafCtx
                      bases
                      tp.windows
                      regs
                      regs1
                      slots
                      remats
                      remats1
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
                      cur-scc
                      (abort-sites spans (& ispans) fname seq)
                      (bs.compiler-backend-state-function-sections? st target)
                      fname
                      compact?
                      framed?
                      da0
                      scan.has-calls?
                      pad-terminal?
                      pos
                      order
                      (and o2? framed?)
                      fp)]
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
                    anchor?
                    sym
                    (& dse)
                    (& ispans)
                    span-index
                    floc
                    (& drec))))))))]))

;; Spill words relative to `bias` (the rsp displacement of local byte 0):
;; `cand` marks each 8-byte spill slot no address is taken of, so only rsp-based
;; loads and stores in the function's own stream reach it.
(defstruct DseSlots
  (bias i64)
  (cand (__tl_dyn-array bool)))

(define (dse-slots
  [vars : i64]
  [regs : (& (__tl_dyn-array i64))]
  [slots : (& (__tl_dyn-array i64))]
  [dparam : (& (__tl_dyn-array i64))]
  [scan : (& ScanInfo)]
  [bias : i64]
  [local-bytes : i64]) : DseSlots
  (let
    [cand : (__tl_dyn-array bool) (__tl_make-array bool (shr local-bytes 3))]
    (for [v (it.range 0 vars)]
      (when
        (and
          (= (array-ref regs v) reg-spill)
          (< (array-ref dparam v) 0)
          (not (array-ref scan.force-stack v))
          (not (grp? (array-ref scan.var-tys v))))
        (set! (array-ref cand (shr (- (array-ref slots v) bias) 3)) true)))
    (DseSlots bias cand)))

;; The candidate spill word holding all of [d, d + w), or -1.
(define (dse-word [ds : (& DseSlots)] [d : i64] [w : i64]) : i64
  (let
    [off : i64 (- d ds.bias)]
    [k : i64 (shr off 3)]
    (if (and
      (>= off 0)
      (< k (array-length ds.cand))
      (array-ref ds.cand k)
      (<= (+ off w) (+ (* k 8) 8)))
      k
      -1)))

;; The rsp store `ins` to a candidate spill word, as that word, or -1.
(define (dse-store-word [ds : (& DseSlots)] [ins : mo.MirInstr]) : i64
  (let
    [op : i64 (cast ins.op : i64)]
    (if (and
      (or (= op mo.mir-op-store-r) (= op mo.mir-op-store-i))
      (= (cast ins.src1 : i64) r-rsp)
      (= (cast ins.dst : i64) no-reg))
      (dse-word ds (mo.mir-instr-disp ins) (cast ins.width : i64))
      -1)))

;; Subtract `by` from the ascending positions `v[from]`, `v[from + step]`, ...
;; that are <= `last`; returns the index after them.
(define (shift-down!
  [v : (&mut tail_ends.Vec)]
  [from : i64]
  [step : i64]
  [last : i64]
  [by : i64]) : i64
  (let
    [j : i64 from]
    (while (and (< j v.len) (<= (array-ref v.slots j) last))
      (-= (array-ref v.slots j) by)
      (+= j step))
    j))

;; Drop spill stores to a candidate word nothing reads back: their reload became
;; a register copy in `compact-block!`, or the value was used only in place.
;; Any rsp/rbp use this does not model as a plain access keeps every store (so
;; a Linux --debug %rbp frame skips this); --debug line rows move with the code.
(define (drop-dead-spill-stores!
  [b : (&mut mo.MirFnBuilder)]
  [ds : (& DseSlots)]
  [tails : (&mut TailEnds)]) : unit
  (let
    [words : i64 (array-length ds.cand)]
    (when (= words 0) (return unit))
    (let
      [read : (__tl_dyn-array bool) (__tl_make-array bool words)]
      [n : i64 b.instrs.len]
      [dead : i64 0]
      (for [i (it.range 0 n)]
        (let
          [ins : mo.MirInstr (array-ref b.instrs.slots i)]
          [op : i64 (cast ins.op : i64)]
          [d : i64 (cast ins.dst : i64)]
          [s1 : i64 (cast ins.src1 : i64)]
          [s2 : i64 (cast ins.src2 : i64)]
          (when
            (or
              (= op mo.mir-op-leave)
              (= s2 r-rsp)
              (and (= d r-rsp) (!= op mo.mir-op-alu-ri)))
            (return unit))
          (when
            (= s1 r-rsp)
            (cond
              [(or (= op mo.mir-op-store-r) (= op mo.mir-op-store-i))
                (when
                  (and (= d no-reg) (>= (dse-store-word ds ins) 0))
                  (+= dead 1))]
              [(mo.mir-op-mem? op)
                ;; A read (or a partial or wide write: kept, and its word too).
                (let
                  [d0 : i64 (- (mo.mir-instr-disp ins) ds.bias)]
                  [d1 : i64
                    (+
                      d0
                      (pick
                        (or
                          (= op mo.mir-op-load-xmm)
                          (= op mo.mir-op-store-xmm))
                        16
                        8))]
                  [lo : i64 (pick (< d0 0) 0 d0)]
                  [hi : i64 (pick (> d1 (* words 8)) (* words 8) d1)]
                  (when
                    (< lo hi)
                    (for [k (it.range (shr lo 3) (+ (shr (- hi 1) 3) 1))]
                      (set! (array-ref read k) true))))]
              ;; The prologue's page-probe loop bound.
              [(= op mo.mir-op-cmp-rr) unit]
              [else (return unit)]))))
      (when (= dead 0) (return unit))
      (let
        [gone : (__tl_dyn-array bool) (dead-flags n)]
        (for [i (it.range 0 n)]
          (let
            [k : i64 (dse-store-word ds (array-ref b.instrs.slots i))]
            (set! (array-ref gone i) (and (>= k 0) (not (array-ref read k))))))
        (drop-dead-instrs! b (& gone) tails)))))

;; Remove the instructions flagged in `gone`. Positions up to each of them
;; (block starts, tails, --debug line rows) move by the drops before it.
(define (drop-dead-instrs!
  [b : (&mut mo.MirFnBuilder)]
  [gone : (& (__tl_dyn-array bool))]
  [tails : (&mut TailEnds)]) : unit
  (let
    [n : i64 b.instrs.len]
    [wp : i64 0]
    [bi : i64 0]
    [ai : i64 0]
    [li : i64 0]
    [lc : i64 0]
    (for [i (it.range 0 (+ n 1))]
      (if (and (< i n) (not (array-ref gone i)))
        (begin
          (when
            (!= wp i)
            (set! (array-ref b.instrs.slots wp) (array-ref b.instrs.slots i)))
          (+= wp 1))
        (begin
          (set! bi (shift-down! (&mut b.block-starts) bi 1 i (- i wp)))
          (set! ai (shift-down! (&mut tails.at) ai 1 i (- i wp)))
          (set! li (shift-down! (&mut tails.lo) li 1 i (- i wp)))
          (set! lc (shift-down! (&mut b.locs) lc 2 i (- i wp))))))
    (set! b.instrs.len wp)))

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
  (for [p (it.range 0 params.len)]
    (match (& (array-ref params.slots p))
      [(Param _ _ pid)
        (when
          (and
            (>= (array-ref scan.ppos p) in-reg-cnt)
            (array-ref scan.var-refs pid))
          (return false))]))
  true)

(define (lower-planned!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& fn ir.CompilerIrFunction)]
  [sym : (& str)]
  [spans : (& ir.CompilerSourceSpans)]
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]
  [ipra-ctx : i64]
  [cur-scc : i64]
  [framed? : bool]) : opt64.Option
  (match func
    [(Function fname params ret-ty orig-vars orig-blocks _ cold?)
      (let
        [compact? : bool
          (match (& orig-blocks)
            [(Array oseq)
              (bf.compiler-backend-compact-switch-blocks?
                bases
                pi
                fname
                oseq
                cold?)])]
        ;; Before the allocation the legacy path would have to repeat.
        (when
          (and
            framed?
            (bs.compiler-backend-state-scalar-registers-enabled? st)
            (legacy-shape? orig-blocks fname))
          (return (None)))
        (if (bs.compiler-backend-state-scalar-registers-enabled? st)
          (let
            [o2p : O2Plan (plan-o2 bases tp.abi st pi func framed?)]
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
              o2p.anchor?
              o2p.vars
              (if framed?
                (& o2p.blocks)
                orig-blocks)
              sym
              spans
              span-index
              fname
              compact?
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
            false
            orig-vars
            orig-blocks
            sym
            spans
            span-index
            fname
            compact?
            ipra-ctx
            cur-scc
            framed?)))]))

;; Framed MIR lowers the legacy emitter's pre-plan alloc/zero fusion and, at
;; -O2, its hidden-result reuse and entry-word projection of register-pair
;; parameters (all shared with it): the function is borrowed, so a rewritten
;; one works on a clone.
(define (lower-and-commit!
  [bases : i64]
  [target : bs.CompilerBackendTarget]
  [tp : bs.CompilerBackendTargetPolicy]
  [st : bs.CompilerBackendState]
  [plan : bs.CompilerBackendRuntimePlan]
  [pi : bs.CompilerBackendProgramIndex]
  [func : (& fn ir.CompilerIrFunction)]
  [sym : (& str)]
  [spans : (& ir.CompilerSourceSpans)]
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]
  [ipra-ctx : i64]
  [cur-scc : i64]
  [framed? : bool]) : opt64.Option
  (let
    [fuse? : bool
      (and
        framed?
        (match func
          [(Function _ _ _ _ (Array seq) _ _) (> (alloc-zero-count seq) 0)]))]
    [o2? : bool
      (and framed? (bs.compiler-backend-state-scalar-registers-enabled? st))]
    [project? : bool
      (and
        o2?
        (match func
          [(Function _ params _ _ _ _ _) (pair-param? bases pi params)]))]
    [reuse? : bool
      (and
        o2?
        (match func
          [(Function _ _ _ _ (Array seq) _ _) (sret-reuse-call? pi seq)]))]
    (if (or fuse? project? reuse?)
      (let
        [pf : ir.CompilerIrFunction
          (match (ir.clone-compiler-ir-function func)
            [(Function n ps r v blocks fabi c?)
              (let
                [fb : ir.CompilerIrBlockList
                  (if fuse?
                    (bc.compiler-backend-fuse-alloc-zero-blocks blocks)
                    blocks)]
                [rb : ir.CompilerIrBlockList
                  (if reuse?
                    (bc.compiler-backend-sret-reuse-blocks pi (& ps) v fb)
                    fb)]
                (ir.CompilerIrFunction.Function n ps r v rb fabi c?))])]
        [pf2 : ir.CompilerIrFunction
          (if project?
            (bc.compiler-backend-project-entry-words bases target pi pf)
            pf)]
        (lower-planned!
          bases
          target
          tp
          st
          plan
          pi
          (& pf2)
          sym
          spans
          span-index
          ipra-ctx
          cur-scc
          framed?))
      (lower-planned!
        bases
        target
        tp
        st
        plan
        pi
        func
        sym
        spans
        span-index
        ipra-ctx
        cur-scc
        framed?))))

;; Whether a call's result can stand for the hidden-result slot it fills.
(define (sret-reuse-call?
  [pi : bs.CompilerBackendProgramIndex]
  [seq : (& ir.CompilerIrBlockSeq)]) : bool
  (for [bi (it.range 0 seq.len)]
    (match (& (array-ref seq.slots bi))
      [(Block _ ins)
        (for [i (it.range 0 ins.len)]
          (when
            (>=
              (bc.compiler-backend-sret-reuse-call-slot
                pi
                (& (array-ref ins.slots i)))
              0)
            (return true)))]))
  false)

;; Whether a parameter is a two-word group (a register pair candidate).
(define (pair-param?
  [bases : i64]
  [pi : bs.CompilerBackendProgramIndex]
  [params : (& ir.CompilerIrParamSeq)]) : bool
  (for [p (it.range 0 params.len)]
    (match (& (array-ref params.slots p))
      [(Param _ pty _) (when (grp? (ty-of bases pi pty false)) (return true))]))
  false)

;; --debug (as in the legacy optimized emitter): `.loc`/`.cv_loc` rows per
;; IR instruction, the Linux %rbp frame chain (saved first, described by CFI
;; and walked by the runtime backtrace) and the backtrace-map row. A packed
;; location is `file << 40 | line << 16 | column`, 0 for none.
(define (dbg-loc
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]
  [location : (& ir.CompilerMaybeSourceLocation)]) : i64
  (match location
    [(No) 0]
    [(Some loc)
      (let
        [file : i64
          (bs.compiler-backend-debug-file-number span-index loc.path-id)]
        [line : i64 (ast.ast-source-span-start-line loc.span)]
        [col : i64 (ast.ast-source-span-start-col loc.span)]
        (if (or (<= file 0) (> file 0x7fffff) (<= line 0) (> line 0xffffff))
          0
          (bit-or
            (shl file 40)
            (bit-or (shl line 16) (pick (or (< col 0) (> col 0xffff)) 0 col)))))]))

;; An instruction without its own location takes its function's.
(define (dbg-instr-loc
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]
  [ispans : (& ir.CompilerSourceSpansInstrEntryList)]
  [fname : i64]
  [floc : i64]
  [ins : (& ir.CompilerIrInstr)]) : i64
  (let
    [loc : i64
      (dbg-loc
        span-index
        (&
          (ir.compiler-source-spans-instr-entries-lookup-location
            ispans
            (ir.compiler-ir-symbol-typed-id fname)
            ins)))]
    (pick (= loc 0) floc loc)))

;; The function's debug record (`compiler-backend-backtrace-function-entry`).
(define (dbg-record
  [st : bs.CompilerBackendState]
  [pi : bs.CompilerBackendProgramIndex]
  [fname : i64]
  [fsrc : (& ir.CompilerMaybeSourceLocation)]
  [frame? : bool]) : mir_dbg.MirDebugFn
  (unless
    (bs.compiler-backend-state-debug-info? st)
    (return (mir_dbg.MirDebugFn -1 "" "" 0 0 false 0 0)))
  (mir_dbg.MirDebugFn
    (match (bo.compiler-backend-index-function-slot pi fname)
      [(LookupFound id) id]
      [(LookupMissing) -1])
    (tli.tli-package-display-name
      (bs.compiler-backend-symbol-text-index pi fname))
    (match fsrc
      [(No) ""]
      [(Some loc)
        (bs.compiler-backend-remap-debug-path
          st
          (ci.intern-compat-state-str
            (bs.compiler-backend-state-intern st)
            loc.path-id))])
    (match fsrc
      [(No) 0]
      [(Some loc) (ast.ast-source-span-start-line loc.span)])
    (match fsrc
      [(No) 0]
      [(Some loc) (ast.ast-source-span-start-col loc.span)])
    frame?
    0
    0))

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
  [spans : (& ir.CompilerSourceSpans)]
  [span-index : (& bs.CompilerBackendSourceSpanIndex)]) : opt64.Option
  (let
    [st : bs.CompilerBackendState pi.backend-state]
    [has-spans? : bool (> (ir.compiler-source-spans-instr-count spans) 0)]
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
      ;; At -O2 a function in the frameless C260 leaf scope keeps that exact
      ;; lowering; only the rest takes the framed path.
      [framed? : bool
        (and
          (framed-mir-enabled? st)
          (not
            (and
              (bs.compiler-backend-state-scalar-registers-enabled? st)
              (precheck? bases tp st plan pi func (& sym) has-spans? false))))]
      (unless
        (precheck? bases tp st plan pi func (& sym) has-spans? framed?)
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
              spans
              span-index
              ipra-ctx
              cur-scc
              framed?)))))))