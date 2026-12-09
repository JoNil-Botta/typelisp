;; Deterministic AT&T assembly printer for typed x86-64 MIR.
;;
;; Strictly for `--dump-mir`, `-S`, and oracle equivalence testing against
;; `assemble-linux-x64` / `assemble-windows-x64`. Production object emission
;; consumes `MirProgram` directly without parsing rendered text.
(import compiler_x64_mir as mir)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)
(import stdlib.string)

;; ==========================================================================
;; Low-level byte-builder writing helpers
;; ==========================================================================
(define (push-ch! [out : (&mut buf.ByteBufBuilder)] [c : char]) : unit
  (buf.byte-buf-builder-push out (cast c : u8)))

(define (push-str! [out : (&mut buf.ByteBufBuilder)] [s : (& str)]) : unit
  (let
    [n (string.string-length s)]
    (for [i (iterator.range 0 n)]
      (buf.byte-buf-builder-push out (cast (string.string-ref s i) : u8)))))

(define (push-int! [out : (&mut buf.ByteBufBuilder)] [v : i64]) : unit
  (let
    [s (string.int->string v)]
    (push-str! out (& s))))

(define (push-quoted-str! [out : (&mut buf.ByteBufBuilder)] [s : (& str)]) : unit
  (push-ch! out '"')
  (let
    [n (string.string-length s)]
    (for [i (iterator.range 0 n)]
      (let
        [c (string.string-ref s i)]
        (cond
          [(= c '\\') (push-str! out "\\\\")]
          [(= c '"') (push-str! out "\\\"")]
          [(= c '\n') (push-str! out "\\n")]
          [(= c '\r') (push-str! out "\\r")]
          [(= c '\t') (push-str! out "\\t")]
          [else (push-ch! out c)]))))
  (push-ch! out '"'))

;; ==========================================================================
;; Register, condition, width, prefix, relocation, and memory rendering
;; ==========================================================================
(define (render-gpr64! [out : (&mut buf.ByteBufBuilder)] [hw : i64]) : unit
  (match hw
    [0 (push-str! out "%rax")]
    [1 (push-str! out "%rcx")]
    [2 (push-str! out "%rdx")]
    [3 (push-str! out "%rbx")]
    [4 (push-str! out "%rsp")]
    [5 (push-str! out "%rbp")]
    [6 (push-str! out "%rsi")]
    [7 (push-str! out "%rdi")]
    [_
      (push-str! out "%r")
      (push-int! out hw)]))

(define (render-gpr32! [out : (&mut buf.ByteBufBuilder)] [hw : i64]) : unit
  (match hw
    [0 (push-str! out "%eax")]
    [1 (push-str! out "%ecx")]
    [2 (push-str! out "%edx")]
    [3 (push-str! out "%ebx")]
    [4 (push-str! out "%esp")]
    [5 (push-str! out "%ebp")]
    [6 (push-str! out "%esi")]
    [7 (push-str! out "%edi")]
    [_
      (push-str! out "%r")
      (push-int! out hw)
      (push-ch! out 'd')]))

(define (render-gpr16! [out : (&mut buf.ByteBufBuilder)] [hw : i64]) : unit
  (match hw
    [0 (push-str! out "%ax")]
    [1 (push-str! out "%cx")]
    [2 (push-str! out "%dx")]
    [3 (push-str! out "%bx")]
    [4 (push-str! out "%sp")]
    [5 (push-str! out "%bp")]
    [6 (push-str! out "%si")]
    [7 (push-str! out "%di")]
    [_
      (push-str! out "%r")
      (push-int! out hw)
      (push-ch! out 'w')]))

(define (render-gpr8! [out : (&mut buf.ByteBufBuilder)] [hw : i64]) : unit
  (match hw
    [0 (push-str! out "%al")]
    [1 (push-str! out "%cl")]
    [2 (push-str! out "%dl")]
    [3 (push-str! out "%bl")]
    [4 (push-str! out "%spl")]
    [5 (push-str! out "%bpl")]
    [6 (push-str! out "%sil")]
    [7 (push-str! out "%dil")]
    [_
      (push-str! out "%r")
      (push-int! out hw)
      (push-ch! out 'b')]))

(define (render-gpr8-high! [out : (&mut buf.ByteBufBuilder)] [hw : i64]) : unit
  (match hw
    [4 (push-str! out "%ah")]
    [5 (push-str! out "%ch")]
    [6 (push-str! out "%dh")]
    [7 (push-str! out "%bh")]
    [_ (push-str! out "%?")]))

(define (mir-render-reg! [out : (&mut buf.ByteBufBuilder)] [r : u8]) : unit
  (let
    [hw (mir.mir-reg-hw-num r)]
    (match (mir.mir-reg-class r)
      [(RegGpr64) (render-gpr64! out hw)]
      [(RegGpr32) (render-gpr32! out hw)]
      [(RegGpr16) (render-gpr16! out hw)]
      [(RegGpr8) (render-gpr8! out hw)]
      [(RegGpr8High) (render-gpr8-high! out hw)]
      [(RegXmm)
        (push-str! out "%xmm")
        (push-int! out hw)]
      [(RegYmm)
        (push-str! out "%ymm")
        (push-int! out hw)]
      [(RegZmm)
        (push-str! out "%zmm")
        (push-int! out hw)]
      [(RegMask)
        (push-str! out "%k")
        (push-int! out hw)]
      [(RegNone) (push-str! out "%none")])))

(define (render-cond! [out : (&mut buf.ByteBufBuilder)] [cc : mir.MirCond]) : unit
  (match cc
    [(CondO) (push-str! out "o")]
    [(CondNo) (push-str! out "no")]
    [(CondB) (push-str! out "b")]
    [(CondAe) (push-str! out "ae")]
    [(CondE) (push-str! out "e")]
    [(CondNe) (push-str! out "ne")]
    [(CondBe) (push-str! out "be")]
    [(CondA) (push-str! out "a")]
    [(CondS) (push-str! out "s")]
    [(CondNs) (push-str! out "ns")]
    [(CondP) (push-str! out "p")]
    [(CondNp) (push-str! out "np")]
    [(CondL) (push-str! out "l")]
    [(CondGe) (push-str! out "ge")]
    [(CondLe) (push-str! out "le")]
    [(CondG) (push-str! out "g")]
    [(CondNone) unit]))

(define (render-width-suffix!
  [out : (&mut buf.ByteBufBuilder)]
  [w : mir.MirWidth]) : unit
  (match w
    [(W8) (push-ch! out 'b')]
    [(W16) (push-ch! out 'w')]
    [(W32) (push-ch! out 'l')]
    [(W64) (push-ch! out 'q')]
    [_ unit]))

(define (render-k-width-suffix!
  [out : (&mut buf.ByteBufBuilder)]
  [w : mir.MirWidth]) : unit
  (match w
    [(W8) (push-ch! out 'b')]
    [(W16) (push-ch! out 'w')]
    [(W32) (push-ch! out 'd')]
    [(W64) (push-ch! out 'q')]
    [_ unit]))

(define (render-byte-width-suffix!
  [out : (&mut buf.ByteBufBuilder)]
  [bytes : i64]) : unit
  (match bytes
    [1 (push-ch! out 'b')]
    [2 (push-ch! out 'w')]
    [4 (push-ch! out 'l')]
    [8 (push-ch! out 'q')]
    [_ unit]))

(define (render-prefix! [out : (&mut buf.ByteBufBuilder)] [p : mir.MirPrefix]) : unit
  (match p
    [(PrefixNone) unit]
    [(PrefixLock) (push-str! out "lock ")]
    [(PrefixRep) (push-str! out "rep ")]
    [(PrefixRepe) (push-str! out "repe ")]
    [(PrefixRepne) (push-str! out "repne ")]))

(define (render-reloc-mod!
  [out : (&mut buf.ByteBufBuilder)]
  [m : (& mir.MirRelocMod)]) : unit
  (match m
    [(RelocNone) unit]
    [(RelocPlt) (push-str! out "@PLT")]
    [(RelocGotPcRel) (push-str! out "@GOTPCREL")]
    [(RelocTpoff) (push-str! out "@tpoff")]
    [(RelocGotTpoff) (push-str! out "@gottpoff")]
    [(RelocImgRel) (push-str! out "@imgrel")]
    [(RelocSecRel) (push-str! out "@secrel")]))

(define (render-label-name!
  [out : (&mut buf.ByteBufBuilder)]
  [func : (& f mir.MirFunction)]
  [fn-idx : i64]
  [lbl : i32]) : unit
  (let
    [idx (cast lbl : i64)]
    [name : (& f str) (& (array-ref func.labels.slots idx).name)]
    (if (> (string.string-length name) 0)
      (push-str! out name)
      (begin
        (push-str! out ".L_mir_f")
        (push-int! out fn-idx)
        (push-str! out "_l")
        (push-int! out idx)))))

(define (render-sym-target!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]
  [func : (& mir.MirFunction)]
  [fn-idx : i64]
  [target : (& mir.MirSymTarget)]) : unit
  (cond
    [(mir.mir-sym-valid? target.sym-id)
      (push-str! out (mir.mir-sym-name prog target.sym-id))]
    [(mir.mir-label-valid? target.label-id)
      (render-label-name! out func fn-idx target.label-id)]
    [else (push-str! out "0")])
  (render-reloc-mod! out (& target.reloc-mod))
  (cond
    [(> target.addend 0)
      (push-ch! out '+')
      (push-int! out target.addend)]
    [(< target.addend 0) (push-int! out target.addend)]
    [else unit]))

(define (render-mem!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]
  [func : (& mir.MirFunction)]
  [fn-idx : i64]
  [mem : (& mir.MirMem)]) : unit
  (match mem.seg
    [(SegNone) unit]
    [(SegFs) (push-str! out "%fs:")]
    [(SegGs) (push-str! out "%gs:")])
  (let
    [has-sym (mir.mir-sym-valid? mem.sym-id)]
    [has-lbl (mir.mir-label-valid? mem.label-id)]
    [has-base (not (mir.mir-reg-none? mem.base))]
    [has-index (not (mir.mir-reg-none? mem.index))]
    (cond
      [has-sym
        (push-str! out (mir.mir-sym-name prog mem.sym-id))
        (render-reloc-mod! out (& mem.reloc-mod))
        (cond
          [(> mem.disp 0)
            (push-ch! out '+')
            (push-int! out mem.disp)]
          [(< mem.disp 0) (push-int! out mem.disp)]
          [else unit])]
      [has-lbl
        (render-label-name! out func fn-idx mem.label-id)
        (render-reloc-mod! out (& mem.reloc-mod))
        (cond
          [(> mem.disp 0)
            (push-ch! out '+')
            (push-int! out mem.disp)]
          [(< mem.disp 0) (push-int! out mem.disp)]
          [else unit])]
      [(or
          (!= mem.disp 0)
          (and (not mem.rip-rel) (not has-base) (not has-index)))
        (push-int! out mem.disp)]
      [else unit])
    (cond
      [mem.rip-rel (push-str! out "(%rip)")]
      [(or has-base has-index)
        (push-ch! out '(')
        (when has-base (mir-render-reg! out mem.base))
        (when
          has-index
          (push-ch! out ',')
          (mir-render-reg! out mem.index)
          (when
            (> (cast mem.scale : i64) 1)
            (push-ch! out ',')
            (push-int! out (cast mem.scale : i64))))
        (push-ch! out ')')]
      [else unit])))

;; ==========================================================================
;; Opcode mnemonic rendering (per-variant AT&T mnemonic semantics)
;; ==========================================================================
(define (branch-opcode? [op : (& mir.MirOpcode)]) : bool
  (match op
    [(Jmp) true]
    [(Jcc) true]
    [(Call) true]
    [_ false]))

(define (render-opcode!
  [out : (&mut buf.ByteBufBuilder)]
  [ins : (& mir.MirInstr)]) : unit
  (let
    [w (mir.mir-instr-width ins)]
    [cc (mir.mir-instr-cond ins)]
    [indirect? (mir.mir-instr-indirect? ins)]
    ;; Per-variant AT&T mnemonic spelling (width/condition/prefix suffixes).
    (match ins.opcode
      [(Mov)
        (push-str! out "mov")
        (render-width-suffix! out w)]
      [(MovAbs) (push-str! out "movabsq")]
      [(Movsx)
        (push-str! out "movs")
        (render-width-suffix! out w)
        (render-byte-width-suffix! out (mir.mir-reg-byte-width ins.r1))]
      [(Movzx)
        (push-str! out "movz")
        (render-width-suffix! out w)
        (render-byte-width-suffix! out (mir.mir-reg-byte-width ins.r1))]
      [(Lea)
        (push-str! out "lea")
        (render-width-suffix! out w)]
      [(Push)
        (push-str! out "push")
        (render-width-suffix! out w)]
      [(Pop)
        (push-str! out "pop")
        (render-width-suffix! out w)]
      [(Leave) (push-str! out "leave")]
      [(Xchg)
        (push-str! out "xchg")
        (render-width-suffix! out w)]
      [(Cmov)
        (push-str! out "cmov")
        (render-cond! out cc)
        (render-width-suffix! out w)]
      [(Setcc)
        (push-str! out "set")
        (render-cond! out cc)]
      [(Bswap)
        (push-str! out "bswap")
        (render-width-suffix! out w)]
      [(Add)
        (push-str! out "add")
        (render-width-suffix! out w)]
      [(Sub)
        (push-str! out "sub")
        (render-width-suffix! out w)]
      [(Adc)
        (push-str! out "adc")
        (render-width-suffix! out w)]
      [(Sbb)
        (push-str! out "sbb")
        (render-width-suffix! out w)]
      [(And)
        (push-str! out "and")
        (render-width-suffix! out w)]
      [(Or)
        (push-str! out "or")
        (render-width-suffix! out w)]
      [(Xor)
        (push-str! out "xor")
        (render-width-suffix! out w)]
      [(Cmp)
        (push-str! out "cmp")
        (render-width-suffix! out w)]
      [(Test)
        (push-str! out "test")
        (render-width-suffix! out w)]
      [(Inc)
        (push-str! out "inc")
        (render-width-suffix! out w)]
      [(Dec)
        (push-str! out "dec")
        (render-width-suffix! out w)]
      [(Neg)
        (push-str! out "neg")
        (render-width-suffix! out w)]
      [(Not)
        (push-str! out "not")
        (render-width-suffix! out w)]
      [(Mul)
        (push-str! out "mul")
        (render-width-suffix! out w)]
      [(Imul)
        (push-str! out "imul")
        (render-width-suffix! out w)]
      [(Div)
        (push-str! out "div")
        (render-width-suffix! out w)]
      [(Idiv)
        (push-str! out "idiv")
        (render-width-suffix! out w)]
      [(Cbw) (push-str! out "cbw")]
      [(Cwde) (push-str! out "cwde")]
      [(Cdqe) (push-str! out "cdqe")]
      [(Cwd) (push-str! out "cwd")]
      [(Cdq) (push-str! out "cdq")]
      [(Cqto) (push-str! out "cqto")]
      [(Shl)
        (push-str! out "shl")
        (render-width-suffix! out w)]
      [(Shr)
        (push-str! out "shr")
        (render-width-suffix! out w)]
      [(Sar)
        (push-str! out "sar")
        (render-width-suffix! out w)]
      [(Rol)
        (push-str! out "rol")
        (render-width-suffix! out w)]
      [(Ror)
        (push-str! out "ror")
        (render-width-suffix! out w)]
      [(Rcl)
        (push-str! out "rcl")
        (render-width-suffix! out w)]
      [(Rcr)
        (push-str! out "rcr")
        (render-width-suffix! out w)]
      [(Bt)
        (push-str! out "bt")
        (render-width-suffix! out w)]
      [(Bts)
        (push-str! out "bts")
        (render-width-suffix! out w)]
      [(Btr)
        (push-str! out "btr")
        (render-width-suffix! out w)]
      [(Btc)
        (push-str! out "btc")
        (render-width-suffix! out w)]
      [(Bsf)
        (push-str! out "bsf")
        (render-width-suffix! out w)]
      [(Bsr)
        (push-str! out "bsr")
        (render-width-suffix! out w)]
      [(Tzcnt)
        (push-str! out "tzcnt")
        (render-width-suffix! out w)]
      [(Lzcnt)
        (push-str! out "lzcnt")
        (render-width-suffix! out w)]
      [(Popcnt)
        (push-str! out "popcnt")
        (render-width-suffix! out w)]
      [(Cmpxchg)
        (push-str! out "cmpxchg")
        (render-width-suffix! out w)]
      [(Cmpxchg16b) (push-str! out "cmpxchg16b")]
      [(Xadd)
        (push-str! out "xadd")
        (render-width-suffix! out w)]
      [(Pause) (push-str! out "pause")]
      [(Cld) (push-str! out "cld")]
      [(Std) (push-str! out "std")]
      [(Movs)
        (push-str! out "movs")
        (render-width-suffix! out w)]
      [(Stos)
        (push-str! out "stos")
        (render-width-suffix! out w)]
      [(Cmps)
        (push-str! out "cmps")
        (render-width-suffix! out w)]
      [(Scas)
        (push-str! out "scas")
        (render-width-suffix! out w)]
      [(Lods)
        (push-str! out "lods")
        (render-width-suffix! out w)]
      [(Syscall) (push-str! out "syscall")]
      [(Cpuid) (push-str! out "cpuid")]
      [(Xgetbv) (push-str! out "xgetbv")]
      [(Rdtsc) (push-str! out "rdtsc")]
      [(Rdtscp) (push-str! out "rdtscp")]
      [(Mfence) (push-str! out "mfence")]
      [(Lfence) (push-str! out "lfence")]
      [(Sfence) (push-str! out "sfence")]
      [(Ud2) (push-str! out "ud2")]
      [(Int3) (push-str! out "int3")]
      [(Hlt) (push-str! out "hlt")]
      [(Endbr64) (push-str! out "endbr64")]
      [(Nop) (push-str! out "nop")]
      [(Jmp)
        (if indirect?
          (push-str! out "jmpq")
          (push-str! out "jmp"))]
      [(Jcc)
        (push-ch! out 'j')
        (render-cond! out cc)]
      [(Call)
        (if indirect?
          (push-str! out "callq")
          (push-str! out "call"))]
      [(Ret) (push-str! out "ret")]
      [(Align) (push-str! out ".p2align")]
      [(Label) unit]
      [(Movss) (push-str! out "movss")]
      [(Movsd) (push-str! out "movsd")]
      [(Movd) (push-str! out "movd")]
      [(Movq) (push-str! out "movq")]
      [(Addss) (push-str! out "addss")]
      [(Addsd) (push-str! out "addsd")]
      [(Subss) (push-str! out "subss")]
      [(Subsd) (push-str! out "subsd")]
      [(Mulss) (push-str! out "mulss")]
      [(Mulsd) (push-str! out "mulsd")]
      [(Divss) (push-str! out "divss")]
      [(Divsd) (push-str! out "divsd")]
      [(Sqrtss) (push-str! out "sqrtss")]
      [(Sqrtsd) (push-str! out "sqrtsd")]
      [(Minss) (push-str! out "minss")]
      [(Minsd) (push-str! out "minsd")]
      [(Maxss) (push-str! out "maxss")]
      [(Maxsd) (push-str! out "maxsd")]
      [(Cmpss) (push-str! out "cmpss")]
      [(Cmpsd) (push-str! out "cmpsd")]
      [(Comiss) (push-str! out "comiss")]
      [(Ucomiss) (push-str! out "ucomiss")]
      [(Ucomisd) (push-str! out "ucomisd")]
      [(Cvtsd2ss) (push-str! out "cvtsd2ss")]
      [(Cvtss2sd) (push-str! out "cvtss2sd")]
      [(Cvtsi2ss)
        (push-str! out "cvtsi2ss")
        (render-width-suffix! out w)]
      [(Cvtsi2sd)
        (push-str! out "cvtsi2sd")
        (render-width-suffix! out w)]
      [(Cvttss2si)
        (push-str! out "cvttss2si")
        (render-width-suffix! out w)]
      [(Cvttsd2si)
        (push-str! out "cvttsd2si")
        (render-width-suffix! out w)]
      [(Movaps) (push-str! out "movaps")]
      [(Movapd) (push-str! out "movapd")]
      [(Movups) (push-str! out "movups")]
      [(Movupd) (push-str! out "movupd")]
      [(Movmskps) (push-str! out "movmskps")]
      [(Movmskpd) (push-str! out "movmskpd")]
      [(Addps) (push-str! out "addps")]
      [(Addpd) (push-str! out "addpd")]
      [(Subps) (push-str! out "subps")]
      [(Subpd) (push-str! out "subpd")]
      [(Mulps) (push-str! out "mulps")]
      [(Mulpd) (push-str! out "mulpd")]
      [(Divps) (push-str! out "divps")]
      [(Divpd) (push-str! out "divpd")]
      [(Sqrtps) (push-str! out "sqrtps")]
      [(Sqrtpd) (push-str! out "sqrtpd")]
      [(Minps) (push-str! out "minps")]
      [(Minpd) (push-str! out "minpd")]
      [(Maxps) (push-str! out "maxps")]
      [(Maxpd) (push-str! out "maxpd")]
      [(Andps) (push-str! out "andps")]
      [(Andpd) (push-str! out "andpd")]
      [(Orps) (push-str! out "orps")]
      [(Orpd) (push-str! out "orpd")]
      [(Xorps) (push-str! out "xorps")]
      [(Xorpd) (push-str! out "xorpd")]
      [(Cmpps) (push-str! out "cmpps")]
      [(Cmppd) (push-str! out "cmppd")]
      [(Shufps) (push-str! out "shufps")]
      [(Unpcklps) (push-str! out "unpcklps")]
      [(Unpckhps) (push-str! out "unpckhps")]
      [(Unpcklpd) (push-str! out "unpcklpd")]
      [(Unpckhpd) (push-str! out "unpckhpd")]
      [(Movdqa) (push-str! out "movdqa")]
      [(Movdqu) (push-str! out "movdqu")]
      [(Paddb) (push-str! out "paddb")]
      [(Paddw) (push-str! out "paddw")]
      [(Paddd) (push-str! out "paddd")]
      [(Paddq) (push-str! out "paddq")]
      [(Psubb) (push-str! out "psubb")]
      [(Psubw) (push-str! out "psubw")]
      [(Psubd) (push-str! out "psubd")]
      [(Psubq) (push-str! out "psubq")]
      [(Pmullw) (push-str! out "pmullw")]
      [(Pmulld) (push-str! out "pmulld")]
      [(Pmuludq) (push-str! out "pmuludq")]
      [(Pand) (push-str! out "pand")]
      [(Pandn) (push-str! out "pandn")]
      [(Por) (push-str! out "por")]
      [(Pxor) (push-str! out "pxor")]
      [(Ptest) (push-str! out "ptest")]
      [(Pcmpeqb) (push-str! out "pcmpeqb")]
      [(Pcmpeqw) (push-str! out "pcmpeqw")]
      [(Pcmpeqd) (push-str! out "pcmpeqd")]
      [(Pcmpgtb) (push-str! out "pcmpgtb")]
      [(Pcmpgtw) (push-str! out "pcmpgtw")]
      [(Pcmpgtd) (push-str! out "pcmpgtd")]
      [(Pextrb) (push-str! out "pextrb")]
      [(Pextrw) (push-str! out "pextrw")]
      [(Pextrd) (push-str! out "pextrd")]
      [(Pextrq) (push-str! out "pextrq")]
      [(Pinsrb) (push-str! out "pinsrb")]
      [(Pinsrw) (push-str! out "pinsrw")]
      [(Pinsrd) (push-str! out "pinsrd")]
      [(Pinsrq) (push-str! out "pinsrq")]
      [(Pmovmskb) (push-str! out "pmovmskb")]
      [(Pmovsxbd) (push-str! out "pmovsxbd")]
      [(Pmovsxbw) (push-str! out "pmovsxbw")]
      [(Pmovzxbd) (push-str! out "pmovzxbd")]
      [(Pmovzxbw) (push-str! out "pmovzxbw")]
      [(Packuswb) (push-str! out "packuswb")]
      [(Pshufb) (push-str! out "pshufb")]
      [(Pshufd) (push-str! out "pshufd")]
      [(Psllw) (push-str! out "psllw")]
      [(Pslld) (push-str! out "pslld")]
      [(Psllq) (push-str! out "psllq")]
      [(Pslldq) (push-str! out "pslldq")]
      [(Psraw) (push-str! out "psraw")]
      [(Psrad) (push-str! out "psrad")]
      [(Psrlw) (push-str! out "psrlw")]
      [(Psrld) (push-str! out "psrld")]
      [(Psrlq) (push-str! out "psrlq")]
      [(Psrldq) (push-str! out "psrldq")]
      [(Punpcklbw) (push-str! out "punpcklbw")]
      [(Punpcklwd) (push-str! out "punpcklwd")]
      [(Punpckldq) (push-str! out "punpckldq")]
      [(Punpcklqdq) (push-str! out "punpcklqdq")]
      [(Vzeroupper) (push-str! out "vzeroupper")]
      [(Vmovss) (push-str! out "vmovss")]
      [(Vmovsd) (push-str! out "vmovsd")]
      [(Vaddss) (push-str! out "vaddss")]
      [(Vaddsd) (push-str! out "vaddsd")]
      [(Vsubss) (push-str! out "vsubss")]
      [(Vsubsd) (push-str! out "vsubsd")]
      [(Vmulss) (push-str! out "vmulss")]
      [(Vmulsd) (push-str! out "vmulsd")]
      [(Vdivss) (push-str! out "vdivss")]
      [(Vdivsd) (push-str! out "vdivsd")]
      [(Vsqrtss) (push-str! out "vsqrtss")]
      [(Vsqrtsd) (push-str! out "vsqrtsd")]
      [(Vminss) (push-str! out "vminss")]
      [(Vminsd) (push-str! out "vminsd")]
      [(Vmaxss) (push-str! out "vmaxss")]
      [(Vmaxsd) (push-str! out "vmaxsd")]
      [(Vmovd) (push-str! out "vmovd")]
      [(Vmovq) (push-str! out "vmovq")]
      [(Vmovdqa) (push-str! out "vmovdqa")]
      [(Vmovdqa64) (push-str! out "vmovdqa64")]
      [(Vmovdqu) (push-str! out "vmovdqu")]
      [(Vmovdqu8) (push-str! out "vmovdqu8")]
      [(Vmovdqu16) (push-str! out "vmovdqu16")]
      [(Vmovdqu32) (push-str! out "vmovdqu32")]
      [(Vmovdqu64) (push-str! out "vmovdqu64")]
      [(Vmovaps) (push-str! out "vmovaps")]
      [(Vmovapd) (push-str! out "vmovapd")]
      [(Vmovups) (push-str! out "vmovups")]
      [(Vmovupd) (push-str! out "vmovupd")]
      [(Vbroadcastss) (push-str! out "vbroadcastss")]
      [(Vbroadcastsd) (push-str! out "vbroadcastsd")]
      [(Vbroadcastf128) (push-str! out "vbroadcastf128")]
      [(Vbroadcasti128) (push-str! out "vbroadcasti128")]
      [(Vpbroadcastb) (push-str! out "vpbroadcastb")]
      [(Vpbroadcastw) (push-str! out "vpbroadcastw")]
      [(Vpbroadcastd) (push-str! out "vpbroadcastd")]
      [(Vpbroadcastq) (push-str! out "vpbroadcastq")]
      [(Vextractf128) (push-str! out "vextractf128")]
      [(Vextracti128) (push-str! out "vextracti128")]
      [(Vextracti32x4) (push-str! out "vextracti32x4")]
      [(Vextractf32x8) (push-str! out "vextractf32x8")]
      [(Vextractf64x4) (push-str! out "vextractf64x4")]
      [(Vextracti64x4) (push-str! out "vextracti64x4")]
      [(Vperm2i128) (push-str! out "vperm2i128")]
      [(Vpermd) (push-str! out "vpermd")]
      [(Vpermq) (push-str! out "vpermq")]
      [(Valignd) (push-str! out "valignd")]
      [(Valignq) (push-str! out "valignq")]
      [(Vshufps) (push-str! out "vshufps")]
      [(Vpshufb) (push-str! out "vpshufb")]
      [(Vpshufd) (push-str! out "vpshufd")]
      [(Vpunpckhqdq) (push-str! out "vpunpckhqdq")]
      [(Vblendvpd) (push-str! out "vblendvpd")]
      [(Vpblendd) (push-str! out "vpblendd")]
      [(Vpblendvb) (push-str! out "vpblendvb")]
      [(Vgatherqps) (push-str! out "vgatherqps")]
      [(Vgatherqpd) (push-str! out "vgatherqpd")]
      [(Vpgatherqd) (push-str! out "vpgatherqd")]
      [(Vpgatherqq) (push-str! out "vpgatherqq")]
      [(Vmaskmovps) (push-str! out "vmaskmovps")]
      [(Vmaskmovpd) (push-str! out "vmaskmovpd")]
      [(Vmaskmovdqu) (push-str! out "vmaskmovdqu")]
      [(Vpmaskmovd) (push-str! out "vpmaskmovd")]
      [(Vpmaskmovq) (push-str! out "vpmaskmovq")]
      [(Vaddps) (push-str! out "vaddps")]
      [(Vaddpd) (push-str! out "vaddpd")]
      [(Vsubps) (push-str! out "vsubps")]
      [(Vsubpd) (push-str! out "vsubpd")]
      [(Vmulps) (push-str! out "vmulps")]
      [(Vmulpd) (push-str! out "vmulpd")]
      [(Vdivps) (push-str! out "vdivps")]
      [(Vdivpd) (push-str! out "vdivpd")]
      [(Vsqrtps) (push-str! out "vsqrtps")]
      [(Vsqrtpd) (push-str! out "vsqrtpd")]
      [(Vcmpps) (push-str! out "vcmpps")]
      [(Vcmppd) (push-str! out "vcmppd")]
      [(Vunpckhpd) (push-str! out "vunpckhpd")]
      [(Vpabsb) (push-str! out "vpabsb")]
      [(Vpackuswb) (push-str! out "vpackuswb")]
      [(Vpackusdw) (push-str! out "vpackusdw")]
      [(Vpaddb) (push-str! out "vpaddb")]
      [(Vpaddw) (push-str! out "vpaddw")]
      [(Vpaddd) (push-str! out "vpaddd")]
      [(Vpaddq) (push-str! out "vpaddq")]
      [(Vpsubb) (push-str! out "vpsubb")]
      [(Vpsubw) (push-str! out "vpsubw")]
      [(Vpsubd) (push-str! out "vpsubd")]
      [(Vpsubq) (push-str! out "vpsubq")]
      [(Vpmullw) (push-str! out "vpmullw")]
      [(Vpmulld) (push-str! out "vpmulld")]
      [(Vpmullq) (push-str! out "vpmullq")]
      [(Vpmuludq) (push-str! out "vpmuludq")]
      [(Vpand) (push-str! out "vpand")]
      [(Vpandd) (push-str! out "vpandd")]
      [(Vpandq) (push-str! out "vpandq")]
      [(Vpandn) (push-str! out "vpandn")]
      [(Vpandnd) (push-str! out "vpandnd")]
      [(Vpandnq) (push-str! out "vpandnq")]
      [(Vpor) (push-str! out "vpor")]
      [(Vpord) (push-str! out "vpord")]
      [(Vporq) (push-str! out "vporq")]
      [(Vpxor) (push-str! out "vpxor")]
      [(Vpxord) (push-str! out "vpxord")]
      [(Vpxorq) (push-str! out "vpxorq")]
      [(Vpternlogd) (push-str! out "vpternlogd")]
      [(Vpcmpb) (push-str! out "vpcmpb")]
      [(Vpcmpw) (push-str! out "vpcmpw")]
      [(Vpcmpd) (push-str! out "vpcmpd")]
      [(Vpcmpq) (push-str! out "vpcmpq")]
      [(Vpcmpub) (push-str! out "vpcmpub")]
      [(Vpcmpuw) (push-str! out "vpcmpuw")]
      [(Vpcmpud) (push-str! out "vpcmpud")]
      [(Vpcmpuq) (push-str! out "vpcmpuq")]
      [(Vpcmpeqb) (push-str! out "vpcmpeqb")]
      [(Vpcmpeqw) (push-str! out "vpcmpeqw")]
      [(Vpcmpeqd) (push-str! out "vpcmpeqd")]
      [(Vpcmpeqq) (push-str! out "vpcmpeqq")]
      [(Vpcmpgtb) (push-str! out "vpcmpgtb")]
      [(Vpcmpgtw) (push-str! out "vpcmpgtw")]
      [(Vpcmpgtd) (push-str! out "vpcmpgtd")]
      [(Vpcmpgtq) (push-str! out "vpcmpgtq")]
      [(Vpextrd) (push-str! out "vpextrd")]
      [(Vpextrq) (push-str! out "vpextrq")]
      [(Vpmaxsd) (push-str! out "vpmaxsd")]
      [(Vpmaxsq) (push-str! out "vpmaxsq")]
      [(Vpminsb) (push-str! out "vpminsb")]
      [(Vpminsw) (push-str! out "vpminsw")]
      [(Vpminsd) (push-str! out "vpminsd")]
      [(Vpminsq) (push-str! out "vpminsq")]
      [(Vpminub) (push-str! out "vpminub")]
      [(Vpminuw) (push-str! out "vpminuw")]
      [(Vpmovmskb) (push-str! out "vpmovmskb")]
      [(Vpmovsxbd) (push-str! out "vpmovsxbd")]
      [(Vpmovsxwd) (push-str! out "vpmovsxwd")]
      [(Vpmovzxbd) (push-str! out "vpmovzxbd")]
      [(Vpmovzxwd) (push-str! out "vpmovzxwd")]
      [(Vpsllw) (push-str! out "vpsllw")]
      [(Vpslld) (push-str! out "vpslld")]
      [(Vpsllq) (push-str! out "vpsllq")]
      [(Vpslldq) (push-str! out "vpslldq")]
      [(Vpsllvw) (push-str! out "vpsllvw")]
      [(Vpsllvd) (push-str! out "vpsllvd")]
      [(Vpsllvq) (push-str! out "vpsllvq")]
      [(Vpsravw) (push-str! out "vpsravw")]
      [(Vpsravd) (push-str! out "vpsravd")]
      [(Vpsravq) (push-str! out "vpsravq")]
      [(Vpsrlw) (push-str! out "vpsrlw")]
      [(Vpsrld) (push-str! out "vpsrld")]
      [(Vpsrlq) (push-str! out "vpsrlq")]
      [(Vpsrldq) (push-str! out "vpsrldq")]
      [(Vpsrlvw) (push-str! out "vpsrlvw")]
      [(Vpsrlvd) (push-str! out "vpsrlvd")]
      [(Vpsrlvq) (push-str! out "vpsrlvq")]
      [(Kand)
        (push-str! out "kand")
        (render-k-width-suffix! out w)]
      [(Kandn)
        (push-str! out "kandn")
        (render-k-width-suffix! out w)]
      [(Kmov)
        (push-str! out "kmov")
        (render-k-width-suffix! out w)]
      [(Knot)
        (push-str! out "knot")
        (render-k-width-suffix! out w)]
      [(Kor)
        (push-str! out "kor")
        (render-k-width-suffix! out w)]
      [(Kortest)
        (push-str! out "kortest")
        (render-k-width-suffix! out w)]
      [(Kshiftl)
        (push-str! out "kshiftl")
        (render-k-width-suffix! out w)]
      [(Kshiftr)
        (push-str! out "kshiftr")
        (render-k-width-suffix! out w)]
      [(Ktest)
        (push-str! out "ktest")
        (render-k-width-suffix! out w)]
      [(Kxnor)
        (push-str! out "kxnor")
        (render-k-width-suffix! out w)]
      [(Kxor)
        (push-str! out "kxor")
        (render-k-width-suffix! out w)])))

;; ==========================================================================
;; Single instruction rendering
;; ==========================================================================
(define (render-aux-mem!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]
  [func : (& mir.MirFunction)]
  [fn-idx : i64]
  [aux-idx : i64]) : unit
  (match (& (array-ref func.aux.entries.slots aux-idx))
    [(AuxMem m) (render-mem! out prog func fn-idx m)]
    [(AuxMemImm64 m _v) (render-mem! out prog func fn-idx m)]
    [(AuxMemSym m _t) (render-mem! out prog func fn-idx m)]
    [(AuxQuad q) (render-mem! out prog func fn-idx (& q.mem))]
    [_ (push-str! out "0")]))

(define (render-aux-imm64!
  [out : (&mut buf.ByteBufBuilder)]
  [func : (& mir.MirFunction)]
  [aux-idx : i64]) : unit
  (match (& (array-ref func.aux.entries.slots aux-idx))
    [(AuxImm64 v) (push-int! out v)]
    [(AuxMemImm64 _m v) (push-int! out v)]
    [(AuxQuad q) (push-int! out q.imm64)]
    [_ (push-str! out "0")]))

(define (render-aux-sym!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]
  [func : (& mir.MirFunction)]
  [fn-idx : i64]
  [aux-idx : i64]) : unit
  (match (& (array-ref func.aux.entries.slots aux-idx))
    [(AuxSym t) (render-sym-target! out prog func fn-idx t)]
    [(AuxMemSym _m t) (render-sym-target! out prog func fn-idx t)]
    [(AuxQuad q) (render-sym-target! out prog func fn-idx (& q.sym-target))]
    [_ (push-str! out "0")]))

(define (mir-render-instr!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]
  [func : (& mir.MirFunction)]
  [fn-idx : i64]
  [ins : (& mir.MirInstr)]) : unit
  (match ins.opcode
    [(Label)
      (render-label-name! out func fn-idx ins.imm32)
      (push-ch! out ':')]
    [(Align)
      (let
        [flags (cast ins.flags : i64)]
        [has-fill
          (!= (bit-and flags (cast mir.mir-flag-align-has-fill : i64)) 0)]
        [has-max (!= (bit-and flags (cast mir.mir-flag-align-has-max : i64)) 0)]
        [extra (cast ins.imm8-extra : i64)]
        [fill (bit-and extra 255)]
        [max-pad (bit-and (shr extra 8) 255)]
        (push-str! out "    .p2align ")
        (push-int! out (cast ins.imm32 : i64))
        (cond
          [(and has-fill has-max)
            (push-str! out ", ")
            (push-int! out fill)
            (push-str! out ", ")
            (push-int! out max-pad)]
          [has-fill
            (push-str! out ", ")
            (push-int! out fill)]
          [has-max
            (push-str! out ", , ")
            (push-int! out max-pad)]
          [else unit]))]
    [_
      (push-str! out "    ")
      (render-prefix! out (mir.mir-instr-prefix ins))
      (render-opcode! out ins)
      (let
        [n (cast ins.op-count : i64)]
        [aux-idx (cast ins.aux-idx : i64)]
        [indirect? (mir.mir-instr-indirect? ins)]
        [branch? (branch-opcode? (& ins.opcode))]
        [mask-k (mir.mir-instr-mask-k ins)]
        [zero? (mir.mir-instr-zero-mask? ins)]
        (for [slot (iterator.range 0 n)]
          (if (= slot 0)
            (push-ch! out ' ')
            (push-str! out ", "))
          (when (and indirect? (= slot 0)) (push-ch! out '*'))
          (match (mir.mir-instr-op-kind ins slot)
            [(OpReg) (mir-render-reg! out (mir.mir-instr-reg ins slot))]
            [(OpImm32)
              (push-ch! out '$')
              (push-int! out (cast ins.imm32 : i64))]
            [(OpImm64)
              (push-ch! out '$')
              (render-aux-imm64! out func aux-idx)]
            [(OpMem) (render-aux-mem! out prog func fn-idx aux-idx)]
            [(OpLabel) (render-label-name! out func fn-idx ins.imm32)]
            [(OpSym)
              (unless branch? (push-ch! out '$'))
              (render-aux-sym! out prog func fn-idx aux-idx)]
            [(OpNone) unit])
          (when
            (= slot (- n 1))
            (when
              (> mask-k 0)
              (push-str! out "{%k")
              (push-int! out mask-k)
              (push-ch! out '}'))
            (when zero? (push-str! out "{z}")))))]))

(define (mir-render-instr-string
  [prog : (& mir.MirProgram)]
  [func : (& mir.MirFunction)]
  [fn-idx : i64]
  [ins : (& mir.MirInstr)]) : String
  (let
    [out (buf.byte-buf-builder-new)]
    (mir-render-instr! (&mut out) prog func fn-idx ins)
    (buf.byte-buf-builder-finish-string (& out))))

;; ==========================================================================
;; Section, symbol, debug, unwind, data, jump-table, and program rendering
;; ==========================================================================
(define (render-section!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [sec-id : i32]) : unit
  (unless (mir.mir-section-valid? sec-id) (return unit))
  (let
    [sec : (& p mir.MirSectionSpec)
      (& (array-ref prog.sections.slots (cast sec-id : i64)))]
    (push-str! out "    .section ")
    (push-str! out (& sec.name))
    (match prog.format
      [(Elf)
        (push-str! out ",\"")
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-alloc) (cast 0 : u64))
          (push-ch! out 'a'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-write) (cast 0 : u64))
          (push-ch! out 'w'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-execinstr) (cast 0 : u64))
          (push-ch! out 'x'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-merge) (cast 0 : u64))
          (push-ch! out 'M'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-strings) (cast 0 : u64))
          (push-ch! out 'S'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-link-order) (cast 0 : u64))
          (push-ch! out 'o'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-group) (cast 0 : u64))
          (push-ch! out 'G'))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-tls) (cast 0 : u64))
          (push-ch! out 'T'))
        (push-str! out "\",")
        (match sec.kind
          [(SecProgBits) (push-str! out "@progbits")]
          [(SecNoBits) (push-str! out "@nobits")])
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-merge) (cast 0 : u64))
          (push-ch! out ',')
          (push-int! out sec.elf-entsize))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-link-order) (cast 0 : u64))
          (push-ch! out ',')
          (cond
            [(mir.mir-sym-valid? sec.elf-link-sym)
              (push-str! out (mir.mir-sym-name prog sec.elf-link-sym))]
            [(mir.mir-section-valid? sec.elf-link-section)
              (push-str!
                out
                (&
                  (array-ref
                    prog.sections.slots
                    (cast sec.elf-link-section : i64)).name))]
            [else (push-str! out ".text")]))
        (when
          (!= (bit-and sec.elf-flags mir.mir-shf-group) (cast 0 : u64))
          (push-ch! out ',')
          (when
            (mir.mir-sym-valid? sec.elf-group-sym)
            (push-str! out (mir.mir-sym-name prog sec.elf-group-sym)))
          (push-str! out ",comdat"))
        (push-ch! out '\n')]
      [(Coff)
        (push-str! out ",\"")
        (cond
          [(!= (bit-and sec.elf-flags mir.mir-shf-execinstr) (cast 0 : u64))
            (push-str! out "xr")]
          [(match sec.kind
              [(SecNoBits) true]
              [_ false])
            (push-str! out "bw")]
          [(!= (bit-and sec.elf-flags mir.mir-shf-write) (cast 0 : u64))
            (push-str! out "dw")]
          [else (push-str! out "dr")])
        (push-ch! out '"')
        (match sec.coff-comdat
          [(ComdatNone) unit]
          [(ComdatOneOnly)
            (push-str! out ",one_only,")
            (when
              (mir.mir-sym-valid? sec.coff-comdat-sym)
              (push-str! out (mir.mir-sym-name prog sec.coff-comdat-sym)))]
          [(ComdatDiscard)
            (push-str! out ",discard,")
            (when
              (mir.mir-sym-valid? sec.coff-comdat-sym)
              (push-str! out (mir.mir-sym-name prog sec.coff-comdat-sym)))]
          [(ComdatAssociative)
            (push-str! out ",associative,")
            (when
              (mir.mir-sym-valid? sec.coff-comdat-sym)
              (push-str! out (mir.mir-sym-name prog sec.coff-comdat-sym)))])
        (push-ch! out '\n')])))

(define (render-sym-directives!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [sym-id : i32]) : unit
  (let
    [sym : (& p mir.MirSymbol)
      (& (array-ref prog.syms.symbols.slots (cast sym-id : i64)))]
    [name : (& p str) (& sym.name)]
    (match sym.binding
      [(SymGlobal)
        (push-str! out "    .globl ")
        (push-str! out name)
        (push-ch! out '\n')]
      [(SymWeak)
        (push-str! out "    .weak ")
        (push-str! out name)
        (push-ch! out '\n')]
      [(SymLocal) unit])
    (match prog.format
      [(Elf)
        (match sym.visibility
          [(VisHidden)
            (push-str! out "    .hidden ")
            (push-str! out name)
            (push-ch! out '\n')]
          [(VisProtected)
            (push-str! out "    .protected ")
            (push-str! out name)
            (push-ch! out '\n')]
          [(VisDefault) unit])
        (match sym.kind
          [(SymFunc)
            (push-str! out "    .type ")
            (push-str! out name)
            (push-str! out ", @function\n")]
          [(SymObject)
            (push-str! out "    .type ")
            (push-str! out name)
            (push-str! out ", @object\n")]
          [_ unit])]
      [(Coff) unit])))

(define (render-dwarf-header!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]) : unit
  (match prog.format
    [(Coff) (return unit)]
    [(Elf) unit])
  (for [i (iterator.range 0 prog.dwarf.files.len)]
    (push-str! out "    .file ")
    (push-int! out (+ i 1))
    (push-ch! out ' ')
    (push-quoted-str! out (& (array-ref prog.dwarf.files.slots i)))
    (push-ch! out '\n'))
  (when
    (> (cast prog.dwarf.primary-file : i64) 0)
    (push-str! out "    .tl_dwarf_unit ")
    (push-int! out (cast prog.dwarf.primary-file : i64))
    (push-ch! out '\n'))
  (for [i (iterator.range 0 prog.dwarf.types.len)]
    (let
      [t : (& p mir.MirDwarfType) (& (array-ref prog.dwarf.types.slots i))]
      (push-str! out "    .tl_dwarf_type ")
      (push-int! out (cast t.tag : i64))
      (push-str! out ", ")
      (push-int! out t.size)
      (push-str! out ", ")
      (push-int! out t.operand)
      (push-str! out ", ")
      (push-quoted-str! out (& t.name))
      (push-ch! out '\n')
      (let
        [first (cast t.first-member : i64)]
        [count (cast t.member-count : i64)]
        (for [m (iterator.range first (+ first count))]
          (let
            [mem : (& p mir.MirDwarfMember)
              (& (array-ref prog.dwarf.members.slots m))]
            (push-str! out "    .tl_dwarf_member ")
            (push-int! out (cast mem.type-idx : i64))
            (push-str! out ", ")
            (push-int! out mem.offset)
            (push-str! out ", ")
            (push-quoted-str! out (& mem.name))
            (push-ch! out '\n')))))))

(define (render-cv-header!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]) : unit
  (match prog.format
    [(Elf) (return unit)]
    [(Coff) unit])
  (unless prog.cv.enabled (return unit))
  (for [i (iterator.range 0 prog.cv.files.len)]
    (push-str! out "    .cv_file ")
    (push-int! out (+ i 1))
    (push-ch! out ' ')
    (push-quoted-str! out (& (array-ref prog.cv.files.slots i)))
    (push-ch! out '\n'))
  (for [i (iterator.range 0 (cast prog.cv.func-count : i64))]
    (push-str! out "    .cv_func_id ")
    (push-int! out i)
    (push-ch! out '\n')))

(define (render-dwarf-fn-header!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [fn-sym : i32]) : unit
  (match prog.format
    [(Coff) (return unit)]
    [(Elf) unit])
  (for [i (iterator.range 0 prog.dwarf.functions.len)]
    (let
      [df : (& p mir.MirDwarfFunction)
        (& (array-ref prog.dwarf.functions.slots i))]
      (when
        (= df.fn-sym-id fn-sym)
        (push-str! out "    .tl_dwarf_function ")
        (push-int! out (cast df.file-id : i64))
        (push-str! out ", ")
        (push-quoted-str! out (& df.name))
        (push-ch! out '\n')
        (let
          [first (cast df.first-param : i64)]
          [count (cast df.param-count : i64)]
          (for [pi (iterator.range first (+ first count))]
            (let
              [pm : (& p mir.MirDwarfParam)
                (& (array-ref prog.dwarf.params.slots pi))]
              (push-str! out "    .tl_dwarf_parameter ")
              (push-int! out (cast pm.type-idx : i64))
              (push-str! out ", ")
              (push-int! out pm.reg-or-off)
              (push-str! out ", ")
              (push-int! out pm.size-or-slot)
              (push-str! out ", ")
              (push-int! out (cast pm.indirect : i64))
              (push-str! out ", ")
              (push-quoted-str! out (& pm.name))
              (push-ch! out '\n'))))))))

(define (render-cfi-event!
  [out : (&mut buf.ByteBufBuilder)]
  [ev : (& mir.MirCfiEvent)]) : unit
  (match ev.kind
    [(CfiStartProc) (push-str! out "    .cfi_startproc\n")]
    [(CfiEndProc) (push-str! out "    .cfi_endproc\n")]
    [(CfiDefCfaOffset)
      (push-str! out "    .cfi_def_cfa_offset ")
      (push-int! out ev.offset)
      (push-ch! out '\n')]
    [(CfiDefCfaRegister)
      (push-str! out "    .cfi_def_cfa_register ")
      (mir-render-reg! out ev.reg)
      (push-ch! out '\n')]
    [(CfiOffset)
      (push-str! out "    .cfi_offset ")
      (mir-render-reg! out ev.reg)
      (push-str! out ", ")
      (push-int! out ev.offset)
      (push-ch! out '\n')]))

(define (render-seh-event!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]
  [ev : (& mir.MirSehEvent)]) : unit
  (match ev.kind
    [(SehProc)
      (push-str! out "    .seh_proc ")
      (push-str! out (mir.mir-sym-name prog ev.sym-id))
      (push-ch! out '\n')]
    [(SehPushReg)
      (push-str! out "    .seh_pushreg ")
      (mir-render-reg! out ev.reg)
      (push-ch! out '\n')]
    [(SehStackAlloc)
      (push-str! out "    .seh_stackalloc ")
      (push-int! out ev.offset)
      (push-ch! out '\n')]
    [(SehSetFrame)
      (push-str! out "    .seh_setframe ")
      (mir-render-reg! out ev.reg)
      (push-str! out ", ")
      (push-int! out ev.offset)
      (push-ch! out '\n')]
    [(SehSaveReg)
      (push-str! out "    .seh_savereg ")
      (mir-render-reg! out ev.reg)
      (push-str! out ", ")
      (push-int! out ev.offset)
      (push-ch! out '\n')]
    [(SehSaveXmm)
      (push-str! out "    .seh_savexmm ")
      (mir-render-reg! out ev.reg)
      (push-str! out ", ")
      (push-int! out ev.offset)
      (push-ch! out '\n')]
    [(SehEndPrologue) (push-str! out "    .seh_endprologue\n")]
    [(SehEndProc) (push-str! out "    .seh_endproc\n")]))

(define (render-point-events!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [func : (& f mir.MirFunction)]
  [blk : i32]
  [pos : i64]) : unit
  (let
    [elf?
      (match prog.format
        [(Elf) true]
        [(Coff) false])]
    (when
      elf?
      (for [i (iterator.range 0 func.cfi-events.len)]
        (let
          [ev : (& f mir.MirCfiEvent) (& (array-ref func.cfi-events.slots i))]
          (when
            (and (= ev.block-id blk) (= (cast ev.instr-idx : i64) pos))
            (render-cfi-event! out ev))))
      (for [i (iterator.range 0 func.dwarf-homes.len)]
        (let
          [hm : (& f mir.MirDwarfHome) (& (array-ref func.dwarf-homes.slots i))]
          (when
            (and (= hm.block-id blk) (= (cast hm.instr-idx : i64) pos))
            (push-str! out "    .tl_dwarf_home\n"))))
      (for [i (iterator.range 0 func.source-locs.len)]
        (let
          [lc : (& f mir.MirSourceLoc) (& (array-ref func.source-locs.slots i))]
          (when
            (and (= lc.block-id blk) (= (cast lc.instr-idx : i64) pos))
            (push-str! out "    .loc ")
            (push-int! out (cast lc.file-id : i64))
            (push-ch! out ' ')
            (push-int! out (cast lc.line : i64))
            (when
              (> (cast lc.col : i64) 0)
              (push-ch! out ' ')
              (push-int! out (cast lc.col : i64)))
            (push-ch! out '\n')))))
    (unless
      elf?
      (for [i (iterator.range 0 func.seh-events.len)]
        (let
          [ev : (& f mir.MirSehEvent) (& (array-ref func.seh-events.slots i))]
          (when
            (and (= ev.block-id blk) (= (cast ev.instr-idx : i64) pos))
            (render-seh-event! out prog ev))))
      (when
        (>= (cast func.cv-func-id : i64) 0)
        (for [i (iterator.range 0 prog.cv.lines.len)]
          (let
            [cl : (& p mir.MirCvLine) (& (array-ref prog.cv.lines.slots i))]
            (when
              (and
                (= cl.func-id func.cv-func-id)
                (= cl.block-id blk)
                (= (cast cl.instr-idx : i64) pos))
              (push-str! out "    .cv_loc ")
              (push-int! out (cast cl.func-id : i64))
              (push-ch! out ' ')
              (push-int! out (cast cl.file-id : i64))
              (push-ch! out ' ')
              (push-int! out (cast cl.line : i64))
              (push-ch! out ' ')
              (push-int! out (cast cl.col : i64))
              (push-ch! out '\n'))))))
    (for [i (iterator.range 0 func.abort-rows.len)]
      (let
        [ar : (& f mir.MirAbortRow) (& (array-ref func.abort-rows.slots i))]
        (when
          (and (= ar.block-id blk) (= (cast ar.instr-idx : i64) pos))
          (push-str! out "    .tl_abort_row ")
          (push-str! out (mir.mir-sym-name prog ar.fn-sym))
          (push-str! out ", ")
          (push-str! out (mir.mir-sym-name prog ar.pc-label))
          (push-str! out ", ")
          (push-str! out (mir.mir-sym-name prog ar.path-sym))
          (push-str! out ", ")
          (push-quoted-str! out (& ar.text))
          (push-str! out ", ")
          (push-int! out ar.location)
          (push-str! out ", ")
          (push-str! out (mir.mir-sym-name prog ar.kind-sym))
          (push-ch! out '\n'))))))

(define (render-function!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [fn-idx : i64]) : unit
  (let
    [func : (& p mir.MirFunction) (& (array-ref prog.functions.slots fn-idx))]
    [fn-name : (& p str) (mir.mir-sym-name prog func.sym-id)]
    (render-section! out prog func.section-id)
    (render-sym-directives! out prog func.sym-id)
    (when
      (> (cast func.align : i64) 1)
      (push-str! out "    .balign ")
      (push-int! out (cast func.align : i64))
      (push-ch! out '\n'))
    (push-str! out fn-name)
    (push-str! out ":\n")
    (render-dwarf-fn-header! out prog func.sym-id)
    (for [bi (iterator.range 0 func.blocks.len)]
      (let
        [blk : (& p mir.MirBlock) (& (array-ref func.blocks.slots bi))]
        [blk-id blk.id]
        (when
          (> (cast blk.align : i64) 1)
          (push-str! out "    .balign ")
          (push-int! out (cast blk.align : i64))
          (push-ch! out '\n'))
        (let
          [lbl-name : (& p str)
            (& (array-ref func.labels.slots (cast blk.label : i64)).name)]
          (when
            (or
              (> bi 0)
              (and
                (> (string.string-length lbl-name) 0)
                (not (string.eq lbl-name fn-name))))
            (render-label-name! out func fn-idx blk.label)
            (push-str! out ":\n")))
        (for [ii (iterator.range 0 blk.instrs.len)]
          (render-point-events! out prog func blk-id ii)
          (mir-render-instr!
            out
            prog
            func
            fn-idx
            (& (array-ref blk.instrs.slots ii)))
          (push-ch! out '\n'))
        (render-point-events! out prog func blk-id blk.instrs.len)))
    (match prog.format
      [(Elf)
        (push-str! out "    .size ")
        (push-str! out fn-name)
        (push-str! out ", .-")
        (push-str! out fn-name)
        (push-ch! out '\n')]
      [(Coff) unit])))

(define (render-data-width-dir!
  [out : (&mut buf.ByteBufBuilder)]
  [width-bytes : i64]) : unit
  (match width-bytes
    [1 (push-str! out "    .byte ")]
    [2 (push-str! out "    .short ")]
    [4 (push-str! out "    .long ")]
    [_ (push-str! out "    .quad ")]))

(define (render-data-object!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [obj-idx : i64]) : unit
  (let
    [obj : (& p mir.MirDataObject)
      (& (array-ref prog.data-objects.slots obj-idx))]
    [name : (& p str) (mir.mir-sym-name prog obj.sym-id)]
    (render-section! out prog obj.section-id)
    (render-sym-directives! out prog obj.sym-id)
    (when
      (> obj.align 1)
      (push-str! out "    .balign ")
      (push-int! out obj.align)
      (push-ch! out '\n'))
    (push-str! out name)
    (push-str! out ":\n")
    (for [i (iterator.range 0 obj.items.len)]
      (match (& (array-ref obj.items.slots i))
        [(DataRawSlice offset count)
          (when
            (> count 0)
            (push-str! out "    .byte ")
            (for [j (iterator.range 0 count)]
              (when (> j 0) (push-str! out ", "))
              (push-int!
                out
                (cast (array-ref prog.data-bytes.slots (+ offset j)) : i64)))
            (push-ch! out '\n'))]
        [(DataZero count)
          (push-str! out "    .zero ")
          (push-int! out count)
          (push-ch! out '\n')]
        [(DataAlign align)
          (push-str! out "    .balign ")
          (push-int! out align)
          (push-ch! out '\n')]
        [(DataSymAddr sym addend w)
          (render-data-width-dir! out (cast w : i64))
          (push-str! out (mir.mir-sym-name prog sym))
          (cond
            [(> addend 0)
              (push-str! out " + ")
              (push-int! out addend)]
            [(< addend 0)
              (push-str! out " - ")
              (push-int! out (neg addend))]
            [else unit])
          (push-ch! out '\n')]
        [(DataSymDiff pos-sym neg-sym addend w)
          (render-data-width-dir! out (cast w : i64))
          (push-str! out (mir.mir-sym-name prog pos-sym))
          (push-str! out " - ")
          (push-str! out (mir.mir-sym-name prog neg-sym))
          (cond
            [(> addend 0)
              (push-str! out " + ")
              (push-int! out addend)]
            [(< addend 0)
              (push-str! out " - ")
              (push-int! out (neg addend))]
            [else unit])
          (push-ch! out '\n')]
        [(DataRva sym addend)
          (push-str! out "    .rva ")
          (push-str! out (mir.mir-sym-name prog sym))
          (cond
            [(> addend 0)
              (push-str! out " + ")
              (push-int! out addend)]
            [(< addend 0)
              (push-str! out " - ")
              (push-int! out (neg addend))]
            [else unit])
          (push-ch! out '\n')]))
    (match prog.format
      [(Elf)
        (push-str! out "    .size ")
        (push-str! out name)
        (push-str! out ", .-")
        (push-str! out name)
        (push-ch! out '\n')]
      [(Coff) unit])))

(define (render-jump-table!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [jt-idx : i64]) : unit
  (let
    [jt : (& p mir.MirJumpTable) (& (array-ref prog.jump-tables.slots jt-idx))]
    [name : (& p str) (mir.mir-sym-name prog jt.sym-id)]
    [base-name : (& p str)
      (if (mir.mir-sym-valid? jt.base-sym-id)
        (mir.mir-sym-name prog jt.base-sym-id)
        name)]
    (render-section! out prog jt.section-id)
    (when
      (> jt.align 1)
      (push-str! out "    .balign ")
      (push-int! out jt.align)
      (push-ch! out '\n'))
    (push-str! out name)
    (push-str! out ":\n")
    (for [i (iterator.range 0 jt.targets.len)]
      (let
        [target (mir.mir-sym-name prog (array-ref jt.targets.slots i))]
        (match jt.kind
          [(JtRel16)
            (push-str! out "    .short ")
            (push-str! out target)
            (push-str! out " - ")
            (push-str! out base-name)
            (push-ch! out '\n')]
          [(JtRel32)
            (push-str! out "    .long ")
            (push-str! out target)
            (push-str! out " - ")
            (push-str! out base-name)
            (push-ch! out '\n')]
          [(JtAbs32)
            (push-str! out "    .long ")
            (push-str! out target)
            (push-ch! out '\n')])))))

(define (render-raw-blob!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]
  [blob-idx : i64]) : unit
  (let
    [blob : (& p mir.MirRawAsmBlob)
      (& (array-ref prog.raw-blobs.slots blob-idx))]
    (when
      (mir.mir-section-valid? blob.section-id)
      (render-section! out prog blob.section-id))
    (let
      [text : (& p str) (& blob.text)]
      [n (string.string-length text)]
      (push-str! out text)
      (when
        (and (> n 0) (!= (string.string-ref text (- n 1)) '\n'))
        (push-ch! out '\n')))))

(define (render-cv-tables!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& p mir.MirProgram)]) : unit
  (match prog.format
    [(Elf) (return unit)]
    [(Coff) unit])
  (unless (and prog.cv.enabled (> prog.cv.tables.len 0)) (return unit))
  (push-str! out "    .section .debug$S,\"dr\"\n")
  (push-str! out "    .long 4\n")
  (push-str! out "    .cv_stringtable\n")
  (push-str! out "    .cv_filechecksums\n")
  (for [i (iterator.range 0 prog.cv.tables.len)]
    (let
      [tb : (& p mir.MirCvTable) (& (array-ref prog.cv.tables.slots i))]
      (push-str! out "    .cv_linetable ")
      (push-int! out (cast tb.func-id : i64))
      (push-str! out ", ")
      (push-str! out (mir.mir-sym-name prog tb.begin-sym))
      (push-str! out ", ")
      (push-str! out (mir.mir-sym-name prog tb.end-sym))
      (push-ch! out '\n'))))

(define (mir-render-program!
  [out : (&mut buf.ByteBufBuilder)]
  [prog : (& mir.MirProgram)]) : unit
  (render-dwarf-header! out prog)
  (render-cv-header! out prog)
  (for [i (iterator.range 0 prog.functions.len)]
    (render-function! out prog i))
  (for [i (iterator.range 0 prog.data-objects.len)]
    (render-data-object! out prog i))
  (for [i (iterator.range 0 prog.jump-tables.len)]
    (render-jump-table! out prog i))
  (for [i (iterator.range 0 prog.raw-blobs.len)]
    (render-raw-blob! out prog i))
  (render-cv-tables! out prog))

(define (mir-render-program [prog : (& mir.MirProgram)]) : String
  (let
    [out (buf.byte-buf-builder-new)]
    (mir-render-program! (&mut out) prog)
    (buf.byte-buf-builder-finish-string (& out))))