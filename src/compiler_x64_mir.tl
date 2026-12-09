;; Compact Data-Oriented (DOD) typed x86-64 Machine IR (MIR).
;;
;; All program state lives in caller-owned `MirProgram` values (zero mutated
;; globals, zero `*-shared-view`, zero ASCII strings on `MirInstr`).
;; Hot instruction records stay compact (32 bytes, <= 48 byte budget) and spill
;; memory operands, 64-bit immediates, symbolic targets, and multi-aux forms
;; into a function-local flat `MirAuxPool`.
;;
;; Dense integer IDs (`MirSymId`, `MirLabelId`, `MirBlockId`, `MirInstrId`,
;; `MirSectionId`, `MirGroupId`) are `i32` indices with `-1` as the absent
;; sentinel, matching the compiler's DOD pool conventions without struct-borrow
;; region tagging overhead. Compact physical register slots (`MirReg`) are `u8`
;; codes with `0` as `None`.
(import stdlib.byte_buf_core as buf)
(import stdlib.hashmap)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)

;; ==========================================================================
;; Dense integer IDs (i32)
;; ==========================================================================
(define mir-sym-none : i32
  (cast -1 : i32))
(define mir-label-none : i32
  (cast -1 : i32))
(define mir-block-none : i32
  (cast -1 : i32))
(define mir-instr-none : i32
  (cast -1 : i32))
(define mir-section-none : i32
  (cast -1 : i32))
(define mir-group-none : i32
  (cast -1 : i32))

(define (mir-sym-id [n : i64]) : i32
  (cast n : i32))

(define (mir-label-id [n : i64]) : i32
  (cast n : i32))

(define (mir-block-id [n : i64]) : i32
  (cast n : i32))

(define (mir-instr-id [n : i64]) : i32
  (cast n : i32))

(define (mir-section-id [n : i64]) : i32
  (cast n : i32))

(define (mir-group-id [n : i64]) : i32
  (cast n : i32))

(define (mir-sym-valid? [s : i32]) : bool
  (>= (cast s : i64) 0))

(define (mir-label-valid? [l : i32]) : bool
  (>= (cast l : i64) 0))

(define (mir-block-valid? [b : i32]) : bool
  (>= (cast b : i64) 0))

(define (mir-instr-valid? [i : i32]) : bool
  (>= (cast i : i64) 0))

(define (mir-section-valid? [s : i32]) : bool
  (>= (cast s : i64) 0))

(define (mir-group-valid? [g : i32]) : bool
  (>= (cast g : i64) 0))

;; ==========================================================================
;; Compact 1-byte physical register slots (u8)
;; ==========================================================================
;;
;; Encoding layout (1 byte = u8):
;;   0        : None
;;   1..16    : GPR64  (%rax..%r15, hardware number = code - 1)
;;   17..32   : GPR32  (%eax..%r15d, hardware number = code - 17)
;;   33..48   : GPR16  (%ax..%r15w, hardware number = code - 33)
;;   49..64   : GPR8   (%al..%r15b low-byte, hardware number = code - 49)
;;   65..68   : GPR8H  (%ah,%ch,%dh,%bh high-byte, hardware number = 4 + (code - 65))
;;   80..111  : XMM0..XMM31 (index = code - 80)
;;   112..143 : YMM0..YMM31 (index = code - 112)
;;   144..175 : ZMM0..ZMM31 (index = code - 144)
;;   176..183 : K0..K7      (index = code - 176)
(defenum MirRegClass
  (RegNone)
  (RegGpr64)
  (RegGpr32)
  (RegGpr16)
  (RegGpr8)
  (RegGpr8High)
  (RegXmm)
  (RegYmm)
  (RegZmm)
  (RegMask))

(define mir-reg-base-gpr64 : i64
  1)
(define mir-reg-base-gpr32 : i64
  17)
(define mir-reg-base-gpr16 : i64
  33)
(define mir-reg-base-gpr8 : i64
  49)
(define mir-reg-base-gpr8-high : i64
  65)
(define mir-reg-base-xmm : i64
  80)
(define mir-reg-base-ymm : i64
  112)
(define mir-reg-base-zmm : i64
  144)
(define mir-reg-base-mask : i64
  176)
(define mir-reg-none : u8
  (cast 0 : u8))

(define (mir-gpr64 [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 16))
    (cast (+ mir-reg-base-gpr64 idx) : u8)
    mir-reg-none))

(define (mir-gpr32 [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 16))
    (cast (+ mir-reg-base-gpr32 idx) : u8)
    mir-reg-none))

(define (mir-gpr16 [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 16))
    (cast (+ mir-reg-base-gpr16 idx) : u8)
    mir-reg-none))

(define (mir-gpr8 [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 16))
    (cast (+ mir-reg-base-gpr8 idx) : u8)
    mir-reg-none))

(define (mir-gpr8-high [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 4))
    (cast (+ mir-reg-base-gpr8-high idx) : u8)
    mir-reg-none))

(define (mir-xmm [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 32))
    (cast (+ mir-reg-base-xmm idx) : u8)
    mir-reg-none))

(define (mir-ymm [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 32))
    (cast (+ mir-reg-base-ymm idx) : u8)
    mir-reg-none))

(define (mir-zmm [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 32))
    (cast (+ mir-reg-base-zmm idx) : u8)
    mir-reg-none))

(define (mir-k [idx : i64]) : u8
  (if (and (>= idx 0) (< idx 8))
    (cast (+ mir-reg-base-mask idx) : u8)
    mir-reg-none))

;; Common GPR constants (64/32/16/8-low/8-high).
(define mir-rax : u8
  (cast 1 : u8))
(define mir-rcx : u8
  (cast 2 : u8))
(define mir-rdx : u8
  (cast 3 : u8))
(define mir-rbx : u8
  (cast 4 : u8))
(define mir-rsp : u8
  (cast 5 : u8))
(define mir-rbp : u8
  (cast 6 : u8))
(define mir-rsi : u8
  (cast 7 : u8))
(define mir-rdi : u8
  (cast 8 : u8))
(define mir-r8 : u8
  (cast 9 : u8))
(define mir-r9 : u8
  (cast 10 : u8))
(define mir-r10 : u8
  (cast 11 : u8))
(define mir-r11 : u8
  (cast 12 : u8))
(define mir-r12 : u8
  (cast 13 : u8))
(define mir-r13 : u8
  (cast 14 : u8))
(define mir-r14 : u8
  (cast 15 : u8))
(define mir-r15 : u8
  (cast 16 : u8))
(define mir-eax : u8
  (cast 17 : u8))
(define mir-ecx : u8
  (cast 18 : u8))
(define mir-edx : u8
  (cast 19 : u8))
(define mir-ebx : u8
  (cast 20 : u8))
(define mir-esp : u8
  (cast 21 : u8))
(define mir-ebp : u8
  (cast 22 : u8))
(define mir-esi : u8
  (cast 23 : u8))
(define mir-edi : u8
  (cast 24 : u8))
(define mir-ax : u8
  (cast 33 : u8))
(define mir-cx : u8
  (cast 34 : u8))
(define mir-dx : u8
  (cast 35 : u8))
(define mir-bx : u8
  (cast 36 : u8))
(define mir-al : u8
  (cast 49 : u8))
(define mir-cl : u8
  (cast 50 : u8))
(define mir-dl : u8
  (cast 51 : u8))
(define mir-bl : u8
  (cast 52 : u8))
(define mir-spl : u8
  (cast 53 : u8))
(define mir-bpl : u8
  (cast 54 : u8))
(define mir-sil : u8
  (cast 55 : u8))
(define mir-dil : u8
  (cast 56 : u8))
(define mir-ah : u8
  (cast 65 : u8))
(define mir-ch : u8
  (cast 66 : u8))
(define mir-dh : u8
  (cast 67 : u8))
(define mir-bh : u8
  (cast 68 : u8))

(define (mir-reg-none? [r : u8]) : bool
  (= (cast r : i64) 0))

(define (mir-reg-class [r : u8]) : MirRegClass
  (let
    [c (cast r : i64)]
    (cond
      [(= c 0) (RegNone)]
      [(< c 17) (RegGpr64)]
      [(< c 33) (RegGpr32)]
      [(< c 49) (RegGpr16)]
      [(< c 65) (RegGpr8)]
      [(< c 69) (RegGpr8High)]
      [(and (>= c 80) (< c 112)) (RegXmm)]
      [(and (>= c 112) (< c 144)) (RegYmm)]
      [(and (>= c 144) (< c 176)) (RegZmm)]
      [(and (>= c 176) (< c 184)) (RegMask)]
      [else (RegNone)])))

;; Hardware register encoding number (0..15 GPR, 4..7 for ah/ch/dh/bh,
;; 0..31 XMM/YMM/ZMM, 0..7 K0..K7, -1 for None).
(define (mir-reg-hw-num [r : u8]) : i64
  (let
    [c (cast r : i64)]
    (cond
      [(= c 0) -1]
      [(< c 17) (- c mir-reg-base-gpr64)]
      [(< c 33) (- c mir-reg-base-gpr32)]
      [(< c 49) (- c mir-reg-base-gpr16)]
      [(< c 65) (- c mir-reg-base-gpr8)]
      [(< c 69) (+ 4 (- c mir-reg-base-gpr8-high))]
      [(and (>= c 80) (< c 112)) (- c mir-reg-base-xmm)]
      [(and (>= c 112) (< c 144)) (- c mir-reg-base-ymm)]
      [(and (>= c 144) (< c 176)) (- c mir-reg-base-zmm)]
      [(and (>= c 176) (< c 184)) (- c mir-reg-base-mask)]
      [else -1])))

(define (mir-reg-high-byte? [r : u8]) : bool
  (let
    [c (cast r : i64)]
    (and (>= c mir-reg-base-gpr8-high) (< c (+ mir-reg-base-gpr8-high 4)))))

;; Width of the register in bytes (0 for opmask or none).
(define (mir-reg-byte-width [r : u8]) : i64
  (match (mir-reg-class r)
    [(RegGpr64) 8]
    [(RegGpr32) 4]
    [(RegGpr16) 2]
    [(RegGpr8) 1]
    [(RegGpr8High) 1]
    [(RegXmm) 16]
    [(RegYmm) 32]
    [(RegZmm) 64]
    [_ 0]))

;; ==========================================================================
;; Packed instruction enums: width, condition, prefix, operand kinds
;; ==========================================================================
(defenum MirWidth
  (WNone)
  (W8)
  (W16)
  (W32)
  (W64)
  (W128)
  (W256)
  (W512))

(define (mir-width->u8 [w : MirWidth]) : u8
  (cast
    (match w
      [(WNone) 0]
      [(W8) 1]
      [(W16) 2]
      [(W32) 3]
      [(W64) 4]
      [(W128) 5]
      [(W256) 6]
      [(W512) 7])
    : u8))

(define (mir-u8->width [c : u8]) : MirWidth
  (match (cast c : i64)
    [1 (W8)]
    [2 (W16)]
    [3 (W32)]
    [4 (W64)]
    [5 (W128)]
    [6 (W256)]
    [7 (W512)]
    [_ (WNone)]))

(define (mir-width-bytes [w : MirWidth]) : i64
  (match w
    [(W8) 1]
    [(W16) 2]
    [(W32) 4]
    [(W64) 8]
    [(W128) 16]
    [(W256) 32]
    [(W512) 64]
    [(WNone) 0]))

(defenum MirCond
  (CondNone)
  (CondO)
  (CondNo)
  (CondB)
  (CondAe)
  (CondE)
  (CondNe)
  (CondBe)
  (CondA)
  (CondS)
  (CondNs)
  (CondP)
  (CondNp)
  (CondL)
  (CondGe)
  (CondLe)
  (CondG))

(define (mir-cond->u8 [cc : MirCond]) : u8
  (cast
    (match cc
      [(CondNone) 0]
      [(CondO) 1]
      [(CondNo) 2]
      [(CondB) 3]
      [(CondAe) 4]
      [(CondE) 5]
      [(CondNe) 6]
      [(CondBe) 7]
      [(CondA) 8]
      [(CondS) 9]
      [(CondNs) 10]
      [(CondP) 11]
      [(CondNp) 12]
      [(CondL) 13]
      [(CondGe) 14]
      [(CondLe) 15]
      [(CondG) 16])
    : u8))

(define (mir-u8->cond [c : u8]) : MirCond
  (match (cast c : i64)
    [1 (CondO)]
    [2 (CondNo)]
    [3 (CondB)]
    [4 (CondAe)]
    [5 (CondE)]
    [6 (CondNe)]
    [7 (CondBe)]
    [8 (CondA)]
    [9 (CondS)]
    [10 (CondNs)]
    [11 (CondP)]
    [12 (CondNp)]
    [13 (CondL)]
    [14 (CondGe)]
    [15 (CondLe)]
    [16 (CondG)]
    [_ (CondNone)]))

;; Hardware x86-64 condition-code nibble (0..15), or -1 for CondNone.
(define (mir-cond-hw-code [cc : MirCond]) : i64
  (let
    [v (cast (mir-cond->u8 cc) : i64)]
    (if (> v 0)
      (- v 1)
      -1)))

(define (mir-cond-invert [cc : MirCond]) : MirCond
  (let
    [hw (mir-cond-hw-code cc)]
    (if (< hw 0)
      (CondNone)
      (mir-u8->cond (cast (+ 1 (bit-xor hw 1)) : u8)))))

(defenum MirPrefix
  (PrefixNone)
  (PrefixLock)
  (PrefixRep)
  (PrefixRepe)
  (PrefixRepne))

(define (mir-prefix->u8 [p : MirPrefix]) : u8
  (cast
    (match p
      [(PrefixNone) 0]
      [(PrefixLock) 1]
      [(PrefixRep) 2]
      [(PrefixRepe) 3]
      [(PrefixRepne) 4])
    : u8))

(define (mir-u8->prefix [c : u8]) : MirPrefix
  (match (cast c : i64)
    [1 (PrefixLock)]
    [2 (PrefixRep)]
    [3 (PrefixRepe)]
    [4 (PrefixRepne)]
    [_ (PrefixNone)]))

(defenum MirSegReg
  (SegNone)
  (SegFs)
  (SegGs))

(defenum MirRelocMod
  (RelocNone)
  (RelocPlt)
  (RelocGotPcRel)
  (RelocTpoff)
  (RelocGotTpoff)
  (RelocImgRel)
  (RelocSecRel))

(defenum MirOpKind
  (OpNone)
  (OpReg)
  (OpImm32)
  (OpImm64)
  (OpMem)
  (OpLabel)
  (OpSym))

(define (mir-op-kind->u16 [k : MirOpKind]) : u16
  (cast
    (match k
      [(OpNone) 0]
      [(OpReg) 1]
      [(OpImm32) 2]
      [(OpImm64) 3]
      [(OpMem) 4]
      [(OpLabel) 5]
      [(OpSym) 6])
    : u16))

(define (mir-u16->op-kind [v : u16]) : MirOpKind
  (match (bit-and (cast v : i64) 15)
    [1 (OpReg)]
    [2 (OpImm32)]
    [3 (OpImm64)]
    [4 (OpMem)]
    [5 (OpLabel)]
    [6 (OpSym)]
    [_ (OpNone)]))

(define (mir-pack-op-kinds
  [k0 : MirOpKind]
  [k1 : MirOpKind]
  [k2 : MirOpKind]
  [k3 : MirOpKind]) : u16
  (let
    [b0 (cast (mir-op-kind->u16 k0) : i64)]
    [b1 (shl (cast (mir-op-kind->u16 k1) : i64) 4)]
    [b2 (shl (cast (mir-op-kind->u16 k2) : i64) 8)]
    [b3 (shl (cast (mir-op-kind->u16 k3) : i64) 12)]
    (cast (bit-or (bit-or b0 b1) (bit-or b2 b3)) : u16)))

;; ==========================================================================
;; Typed x86-64 opcode enum (100% coverage of emitted backend instructions)
;; ==========================================================================
(defenum MirOpcode
  ;; Scalar movement, stack, conditional moves/sets, byte swap
  (Mov)
  (MovAbs)
  (Movsx)
  (Movzx)
  (Lea)
  (Push)
  (Pop)
  (Leave)
  (Xchg)
  (Cmov)
  (Setcc)
  (Bswap)
  ;; Scalar integer ALU, mul/div, sign extensions
  (Add)
  (Sub)
  (Adc)
  (Sbb)
  (And)
  (Or)
  (Xor)
  (Cmp)
  (Test)
  (Inc)
  (Dec)
  (Neg)
  (Not)
  (Mul)
  (Imul)
  (Div)
  (Idiv)
  (Cbw)
  (Cwde)
  (Cdqe)
  (Cwd)
  (Cdq)
  (Cqto)
  ;; Shifts, rotates, and bit operations
  (Shl)
  (Shr)
  (Sar)
  (Rol)
  (Ror)
  (Rcl)
  (Rcr)
  (Bt)
  (Bts)
  (Btr)
  (Btc)
  (Bsf)
  (Bsr)
  (Tzcnt)
  (Lzcnt)
  (Popcnt)
  ;; Atomic, string, fences, and system instructions
  (Cmpxchg)
  (Cmpxchg16b)
  (Xadd)
  (Pause)
  (Cld)
  (Std)
  (Movs)
  (Stos)
  (Cmps)
  (Scas)
  (Lods)
  (Syscall)
  (Cpuid)
  (Xgetbv)
  (Rdtsc)
  (Rdtscp)
  (Mfence)
  (Lfence)
  (Sfence)
  (Ud2)
  (Int3)
  (Hlt)
  (Endbr64)
  (Nop)
  ;; Control flow and in-block layout
  (Jmp)
  (Jcc)
  (Call)
  (Ret)
  (Align)
  (Label)
  ;; Scalar SSE2/SSE4 floating-point & moves/conversions
  (Movss)
  (Movsd)
  (Movd)
  (Movq)
  (Addss)
  (Addsd)
  (Subss)
  (Subsd)
  (Mulss)
  (Mulsd)
  (Divss)
  (Divsd)
  (Sqrtss)
  (Sqrtsd)
  (Minss)
  (Minsd)
  (Maxss)
  (Maxsd)
  (Cmpss)
  (Cmpsd)
  (Comiss)
  (Ucomiss)
  (Ucomisd)
  (Cvtsd2ss)
  (Cvtss2sd)
  (Cvtsi2ss)
  (Cvtsi2sd)
  (Cvttss2si)
  (Cvttsd2si)
  ;; Packed SSE2/SSE4 floating-point
  (Movaps)
  (Movapd)
  (Movups)
  (Movupd)
  (Movmskps)
  (Movmskpd)
  (Addps)
  (Addpd)
  (Subps)
  (Subpd)
  (Mulps)
  (Mulpd)
  (Divps)
  (Divpd)
  (Sqrtps)
  (Sqrtpd)
  (Minps)
  (Minpd)
  (Maxps)
  (Maxpd)
  (Andps)
  (Andpd)
  (Orps)
  (Orpd)
  (Xorps)
  (Xorpd)
  (Cmpps)
  (Cmppd)
  (Shufps)
  (Unpcklps)
  (Unpckhps)
  (Unpcklpd)
  (Unpckhpd)
  ;; Packed SSE2/SSE4 integer
  (Movdqa)
  (Movdqu)
  (Paddb)
  (Paddw)
  (Paddd)
  (Paddq)
  (Psubb)
  (Psubw)
  (Psubd)
  (Psubq)
  (Pmullw)
  (Pmulld)
  (Pmuludq)
  (Pand)
  (Pandn)
  (Por)
  (Pxor)
  (Ptest)
  (Pcmpeqb)
  (Pcmpeqw)
  (Pcmpeqd)
  (Pcmpgtb)
  (Pcmpgtw)
  (Pcmpgtd)
  (Pextrb)
  (Pextrw)
  (Pextrd)
  (Pextrq)
  (Pinsrb)
  (Pinsrw)
  (Pinsrd)
  (Pinsrq)
  (Pmovmskb)
  (Pmovsxbd)
  (Pmovsxbw)
  (Pmovzxbd)
  (Pmovzxbw)
  (Packuswb)
  (Pshufb)
  (Pshufd)
  (Psllw)
  (Pslld)
  (Psllq)
  (Pslldq)
  (Psraw)
  (Psrad)
  (Psrlw)
  (Psrld)
  (Psrlq)
  (Psrldq)
  (Punpcklbw)
  (Punpcklwd)
  (Punpckldq)
  (Punpcklqdq)
  ;; AVX / AVX2 / AVX-512 state and scalar VEX FP
  (Vzeroupper)
  (Vmovss)
  (Vmovsd)
  (Vaddss)
  (Vaddsd)
  (Vsubss)
  (Vsubsd)
  (Vmulss)
  (Vmulsd)
  (Vdivss)
  (Vdivsd)
  (Vsqrtss)
  (Vsqrtsd)
  (Vminss)
  (Vminsd)
  (Vmaxss)
  (Vmaxsd)
  ;; AVX / AVX2 / AVX-512 vector moves, broadcasts, extracts, permutes, gathers
  (Vmovd)
  (Vmovq)
  (Vmovdqa)
  (Vmovdqa64)
  (Vmovdqu)
  (Vmovdqu8)
  (Vmovdqu16)
  (Vmovdqu32)
  (Vmovdqu64)
  (Vmovaps)
  (Vmovapd)
  (Vmovups)
  (Vmovupd)
  (Vbroadcastss)
  (Vbroadcastsd)
  (Vbroadcastf128)
  (Vbroadcasti128)
  (Vpbroadcastb)
  (Vpbroadcastw)
  (Vpbroadcastd)
  (Vpbroadcastq)
  (Vextractf128)
  (Vextracti128)
  (Vextracti32x4)
  (Vextractf32x8)
  (Vextractf64x4)
  (Vextracti64x4)
  (Vperm2i128)
  (Vpermd)
  (Vpermq)
  (Valignd)
  (Valignq)
  (Vshufps)
  (Vpshufb)
  (Vpshufd)
  (Vpunpckhqdq)
  (Vblendvpd)
  (Vpblendd)
  (Vpblendvb)
  (Vgatherqps)
  (Vgatherqpd)
  (Vpgatherqd)
  (Vpgatherqq)
  (Vmaskmovps)
  (Vmaskmovpd)
  (Vmaskmovdqu)
  (Vpmaskmovd)
  (Vpmaskmovq)
  ;; AVX / AVX2 / AVX-512 packed FP
  (Vaddps)
  (Vaddpd)
  (Vsubps)
  (Vsubpd)
  (Vmulps)
  (Vmulpd)
  (Vdivps)
  (Vdivpd)
  (Vsqrtps)
  (Vsqrtpd)
  (Vcmpps)
  (Vcmppd)
  (Vunpckhpd)
  ;; AVX / AVX2 / AVX-512 packed integer
  (Vpabsb)
  (Vpackuswb)
  (Vpackusdw)
  (Vpaddb)
  (Vpaddw)
  (Vpaddd)
  (Vpaddq)
  (Vpsubb)
  (Vpsubw)
  (Vpsubd)
  (Vpsubq)
  (Vpmullw)
  (Vpmulld)
  (Vpmullq)
  (Vpmuludq)
  (Vpand)
  (Vpandd)
  (Vpandq)
  (Vpandn)
  (Vpandnd)
  (Vpandnq)
  (Vpor)
  (Vpord)
  (Vporq)
  (Vpxor)
  (Vpxord)
  (Vpxorq)
  (Vpternlogd)
  (Vpcmpb)
  (Vpcmpw)
  (Vpcmpd)
  (Vpcmpq)
  (Vpcmpub)
  (Vpcmpuw)
  (Vpcmpud)
  (Vpcmpuq)
  (Vpcmpeqb)
  (Vpcmpeqw)
  (Vpcmpeqd)
  (Vpcmpeqq)
  (Vpcmpgtb)
  (Vpcmpgtw)
  (Vpcmpgtd)
  (Vpcmpgtq)
  (Vpextrd)
  (Vpextrq)
  (Vpmaxsd)
  (Vpmaxsq)
  (Vpminsb)
  (Vpminsw)
  (Vpminsd)
  (Vpminsq)
  (Vpminub)
  (Vpminuw)
  (Vpmovmskb)
  (Vpmovsxbd)
  (Vpmovsxwd)
  (Vpmovzxbd)
  (Vpmovzxwd)
  (Vpsllw)
  (Vpslld)
  (Vpsllq)
  (Vpslldq)
  (Vpsllvw)
  (Vpsllvd)
  (Vpsllvq)
  (Vpsravw)
  (Vpsravd)
  (Vpsravq)
  (Vpsrlw)
  (Vpsrld)
  (Vpsrlq)
  (Vpsrldq)
  (Vpsrlvw)
  (Vpsrlvd)
  (Vpsrlvq)
  ;; AVX-512 opmask instructions (width W8/W16/W32/W64 -> b/w/d/q)
  (Kand)
  (Kandn)
  (Kmov)
  (Knot)
  (Kor)
  (Kortest)
  (Kshiftl)
  (Kshiftr)
  (Ktest)
  (Kxnor)
  (Kxor))

;; ==========================================================================
;; Instruction flags & compact 32-byte MirInstr record
;; ==========================================================================
;; Bitflags for `MirInstr.flags`
(define mir-flag-none : u16
  (cast 0 : u16))
(define mir-flag-indirect : u16
  (cast 1 : u16))
(define mir-flag-short-branch : u16
  (cast 2 : u16))
(define mir-flag-align-has-fill : u16
  (cast 4 : u16))
(define mir-flag-align-has-max : u16
  (cast 8 : u16))

;; Aux kinds stored in upper byte of `MirInstr.mask-and-aux`
(define mir-aux-none : i64
  0)
(define mir-aux-mem : i64
  1)
(define mir-aux-imm64 : i64
  2)
(define mir-aux-sym : i64
  3)
(define mir-aux-mem-imm64 : i64
  4)
(define mir-aux-mem-sym : i64
  5)
(define mir-aux-quad : i64
  6)

(define (mir-pack-mask-aux [mask-k : i64] [zeroing : bool] [aux-kind : i64]) : u16
  (let
    [mk : i64 (bit-and mask-k 7)]
    [z : i64
      (if zeroing
        8
        0)]
    [ak : i64 (shl (bit-and aux-kind 15) 8)]
    (cast (bit-or (bit-or mk z) ak) : u16)))

;; Compact 32-byte hot instruction record (comptime size-of == 32 <= 48).
;; Operands are stored in canonical AT&T order (op0 .. op(op-count - 1)).
(defstruct MirInstr
  (opcode MirOpcode)
  (flags u16)
  (op-kinds u16)
  (width-code u8)
  (cond-code u8)
  (prefix-code u8)
  (op-count u8)
  (r0 u8)
  (r1 u8)
  (r2 u8)
  (r3 u8)
  (imm32 i32)
  (aux-idx i32)
  (mask-and-aux u16)
  (imm8-extra u16))

(define (mir-instr-size-bytes) : i64
  (comptime (size-of (type MirInstr))))

(define (mir-instr-width [ins : (& MirInstr)]) : MirWidth
  (mir-u8->width ins.width-code))

(define (mir-instr-cond [ins : (& MirInstr)]) : MirCond
  (mir-u8->cond ins.cond-code))

(define (mir-instr-prefix [ins : (& MirInstr)]) : MirPrefix
  (mir-u8->prefix ins.prefix-code))

(define (mir-instr-op-kind [ins : (& MirInstr)] [slot : i64]) : MirOpKind
  (mir-u16->op-kind (cast (shr (cast ins.op-kinds : i64) (* slot 4)) : u16)))

(define (mir-instr-reg [ins : (& MirInstr)] [slot : i64]) : u8
  (match slot
    [0 ins.r0]
    [1 ins.r1]
    [2 ins.r2]
    [3 ins.r3]
    [_ mir-reg-none]))

(define (mir-instr-mask-k [ins : (& MirInstr)]) : i64
  (bit-and (cast ins.mask-and-aux : i64) 7))

(define (mir-instr-zero-mask? [ins : (& MirInstr)]) : bool
  (!= (bit-and (cast ins.mask-and-aux : i64) 8) 0))

(define (mir-instr-aux-kind [ins : (& MirInstr)]) : i64
  (bit-and (shr (cast ins.mask-and-aux : i64) 8) 15))

(define (mir-instr-indirect? [ins : (& MirInstr)]) : bool
  (!= (bit-and (cast ins.flags : i64) (cast mir-flag-indirect : i64)) 0))

(define (mir-instr-short-branch? [ins : (& MirInstr)]) : bool
  (!= (bit-and (cast ins.flags : i64) (cast mir-flag-short-branch : i64)) 0))

(define (mir-instr-has-aux? [ins : (& MirInstr)]) : bool
  (>= (cast ins.aux-idx : i64) 0))

(define (mir-fits-i32? [v : i64]) : bool
  (and (>= v -2147483648) (<= v 2147483647)))

;; ==========================================================================
;; Function-local flat MirAuxPool (memory, imm64, sym targets, 4-op forms)
;; ==========================================================================
(defstruct MirMem
  (base u8)
  (index u8)
  (scale u8)
  (rip-rel bool)
  (addr32 bool)
  (seg MirSegReg)
  (reloc-mod MirRelocMod)
  (sym-id i32)
  (label-id i32)
  (disp i64))

(define (mir-mem-base [base : u8] [disp : i64]) : MirMem
  (MirMem
    base
    mir-reg-none
    (cast 0 : u8)
    false
    (match (mir-reg-class base)
      [(RegGpr32) true]
      [_ false])
    (SegNone)
    (RelocNone)
    mir-sym-none
    mir-label-none
    disp))

(define (mir-mem-sib [base : u8] [index : u8] [scale : i64] [disp : i64]) : MirMem
  (let
    [a32
      (or
        (match (mir-reg-class base)
          [(RegGpr32) true]
          [_ false])
        (match (mir-reg-class index)
          [(RegGpr32) true]
          [_ false]))]
    (MirMem
      base
      index
      (cast scale : u8)
      false
      a32
      (SegNone)
      (RelocNone)
      mir-sym-none
      mir-label-none
      disp)))

(define (mir-mem-rip-sym [sym : i32] [reloc : MirRelocMod] [disp : i64]) : MirMem
  (MirMem
    mir-reg-none
    mir-reg-none
    (cast 0 : u8)
    true
    false
    (SegNone)
    reloc
    sym
    mir-label-none
    disp))

(define (mir-mem-rip-label [lbl : i32] [disp : i64]) : MirMem
  (MirMem
    mir-reg-none
    mir-reg-none
    (cast 0 : u8)
    true
    false
    (SegNone)
    (RelocNone)
    mir-sym-none
    lbl
    disp))

(define (mir-mem-seg-disp [seg : MirSegReg] [disp : i64]) : MirMem
  (MirMem
    mir-reg-none
    mir-reg-none
    (cast 0 : u8)
    false
    false
    seg
    (RelocNone)
    mir-sym-none
    mir-label-none
    disp))

(define (mir-mem-seg-sym
  [seg : MirSegReg]
  [sym : i32]
  [reloc : MirRelocMod]
  [disp : i64]) : MirMem
  (MirMem
    mir-reg-none
    mir-reg-none
    (cast 0 : u8)
    false
    false
    seg
    reloc
    sym
    mir-label-none
    disp))

(define (mir-mem-with-seg [mem : MirMem] [seg : MirSegReg]) : MirMem
  (MirMem
    mem.base
    mem.index
    mem.scale
    mem.rip-rel
    mem.addr32
    seg
    mem.reloc-mod
    mem.sym-id
    mem.label-id
    mem.disp))

(define (mir-mem-empty) : MirMem
  (MirMem
    mir-reg-none
    mir-reg-none
    (cast 0 : u8)
    false
    false
    (SegNone)
    (RelocNone)
    mir-sym-none
    mir-label-none
    0))

(defstruct MirSymTarget
  (sym-id i32)
  (label-id i32)
  (addend i64)
  (reloc-mod MirRelocMod))

(define (mir-sym-target-empty) : MirSymTarget
  (MirSymTarget mir-sym-none mir-label-none 0 (RelocNone)))

(defstruct MirQuadOp
  (mem MirMem)
  (has-mem bool)
  (imm64 i64)
  (has-imm64 bool)
  (sym-target MirSymTarget)
  (has-sym bool))

(defenum MirAuxEntry
  (AuxMem MirMem)
  (AuxImm64 i64)
  (AuxSym MirSymTarget)
  (AuxMemImm64 MirMem i64)
  (AuxMemSym MirMem MirSymTarget)
  (AuxQuad MirQuadOp))

(import (vector.vector MirAuxEntry core) as aux_entries)

(defstruct MirAuxPool
  (entries aux_entries.Vec))

(define (mir-aux-pool-new) : MirAuxPool
  (MirAuxPool (aux_entries.new)))

(define (mir-aux-push! [pool : (&mut MirAuxPool)] [entry : MirAuxEntry]) : i32
  (let
    [idx pool.entries.len]
    (aux_entries.push-ref! (&mut pool.entries) entry)
    (cast idx : i32)))

(define (mir-aux-push-mem! [pool : (&mut MirAuxPool)] [mem : MirMem]) : i32
  (mir-aux-push! pool (AuxMem mem)))

(define (mir-aux-push-imm64! [pool : (&mut MirAuxPool)] [v : i64]) : i32
  (mir-aux-push! pool (AuxImm64 v)))

(define (mir-aux-push-sym! [pool : (&mut MirAuxPool)] [target : MirSymTarget]) : i32
  (mir-aux-push! pool (AuxSym target)))

(define (mir-aux-push-mem-imm64!
  [pool : (&mut MirAuxPool)]
  [mem : MirMem]
  [v : i64]) : i32
  (mir-aux-push! pool (AuxMemImm64 mem v)))

(define (mir-aux-push-mem-sym!
  [pool : (&mut MirAuxPool)]
  [mem : MirMem]
  [target : MirSymTarget]) : i32
  (mir-aux-push! pool (AuxMemSym mem target)))

(define (mir-aux-push-quad! [pool : (&mut MirAuxPool)] [quad : MirQuadOp]) : i32
  (mir-aux-push! pool (AuxQuad quad)))

;; ==========================================================================
;; Symbol table & section specs (ELF + COFF)
;; ==========================================================================
(defenum MirObjectFormat
  (Elf)
  (Coff))

(defenum MirSymBinding
  (SymLocal)
  (SymGlobal)
  (SymWeak))

(defenum MirSymVis
  (VisDefault)
  (VisHidden)
  (VisProtected))

(defenum MirSymKind
  (SymNoType)
  (SymFunc)
  (SymObject)
  (SymTls)
  (SymSection))

(defstruct MirSymbol
  (id i32)
  (name String)
  (binding MirSymBinding)
  (visibility MirSymVis)
  (kind MirSymKind)
  (section i32)
  (defined bool)
  (is-extern bool)
  (is-common bool)
  (common-size i64)
  (common-align i64)
  (alias-of i32)
  (retain-name bool))

(import (hashmap.hashmap String i64) as sym_map)
(import (vector.vector MirSymbol core) as sym_vec)

(defstruct MirSymTable
  (name-to-id sym_map.Map)
  (symbols sym_vec.Vec))

(define (mir-sym-table-new) : MirSymTable
  (MirSymTable (sym_map.new) (sym_vec.new)))

(define (mir-sym-table-lookup [table : (& MirSymTable)] [name : (& str)]) : i32
  (let
    [idx
      (sym_map.lookup-value-or
        (sym_map.get-borrowed (& table.name-to-id) name)
        -1)]
    (if (>= idx 0)
      (mir-sym-id idx)
      mir-sym-none)))

(define (mir-sym-table-intern! [table : (&mut MirSymTable)] [name : (& str)]) : i32
  (let
    [existing (mir-sym-table-lookup table name)]
    (when (mir-sym-valid? existing) (return existing))
    (let
      [next table.symbols.len]
      [id (mir-sym-id next)]
      (sym_vec.push-ref!
        (&mut table.symbols)
        (MirSymbol
          id
          (string.copy name)
          (SymLocal)
          (VisDefault)
          (SymNoType)
          mir-section-none
          false
          false
          false
          0
          0
          mir-sym-none
          false))
      (sym_map.insert-ref! (&mut table.name-to-id) (string.copy name) next)
      id)))

;; ELF SHF_* section flag constants (matching ELF64 & compiler_linux_asm_directives).
(define mir-shf-write : u64
  (cast 1 : u64))
(define mir-shf-alloc : u64
  (cast 2 : u64))
(define mir-shf-execinstr : u64
  (cast 4 : u64))
(define mir-shf-merge : u64
  (cast 16 : u64))
(define mir-shf-strings : u64
  (cast 32 : u64))
(define mir-shf-link-order : u64
  (cast 128 : u64))
(define mir-shf-group : u64
  (cast 512 : u64))
(define mir-shf-tls : u64
  (cast 1024 : u64))

(defenum MirSectionKind
  (SecProgBits)
  (SecNoBits))

(defenum MirComdatSel
  (ComdatNone)
  (ComdatOneOnly)
  (ComdatDiscard)
  (ComdatAssociative))

(defstruct MirSectionSpec
  (id i32)
  (name String)
  (kind MirSectionKind)
  (elf-flags u64)
  (elf-entsize i64)
  (elf-link-sym i32)
  (elf-link-section i32)
  (elf-group-sym i32)
  (coff-comdat MirComdatSel)
  (coff-comdat-sym i32)
  (align i64))

(import (vector.vector MirSectionSpec core) as sec_vec)

;; ==========================================================================
;; Structured debug, unwind, CodeView, and abort metadata
;; ==========================================================================
;; DWARF program tables (.file, .tl_dwarf_unit, .tl_dwarf_type, .tl_dwarf_member,
;; .tl_dwarf_function, .tl_dwarf_parameter).
(defstruct MirDwarfType
  (tag i32)
  (size i64)
  (operand i64)
  (name String)
  (first-member i32)
  (member-count i32))

(defstruct MirDwarfMember
  (type-idx i32)
  (offset i64)
  (name String))

(defstruct MirDwarfParam
  (type-idx i32)
  (reg-or-off i64)
  (size-or-slot i64)
  (indirect i32)
  (name String))

(defstruct MirDwarfFunction
  (fn-sym-id i32)
  (file-id i32)
  (name String)
  (first-param i32)
  (param-count i32))

(import (vector.vector String core) as str_vec)
(import (vector.vector MirDwarfType core) as dwarf_type_vec)
(import (vector.vector MirDwarfMember core) as dwarf_member_vec)
(import (vector.vector MirDwarfParam core) as dwarf_param_vec)
(import (vector.vector MirDwarfFunction core) as dwarf_fn_vec)

(defstruct MirDwarfProgram
  (primary-file i32)
  (files str_vec.Vec)
  (types dwarf_type_vec.Vec)
  (members dwarf_member_vec.Vec)
  (functions dwarf_fn_vec.Vec)
  (params dwarf_param_vec.Vec))

(define (mir-dwarf-program-new) : MirDwarfProgram
  (MirDwarfProgram
    (cast 0 : i32)
    (str_vec.new)
    (dwarf_type_vec.new)
    (dwarf_member_vec.new)
    (dwarf_fn_vec.new)
    (dwarf_param_vec.new)))

;; Per-function source locations (.loc) and DWARF parameter home marker (.tl_dwarf_home).
(defstruct MirSourceLoc
  (block-id i32)
  (instr-idx i32)
  (file-id i32)
  (line i32)
  (col i32))

(defstruct MirDwarfHome
  (block-id i32)
  (instr-idx i32))

;; Per-function ELF CFI events (.cfi_*).
(defenum MirCfiKind
  (CfiStartProc)
  (CfiEndProc)
  (CfiDefCfaOffset)
  (CfiDefCfaRegister)
  (CfiOffset))

(defstruct MirCfiEvent
  (block-id i32)
  (instr-idx i32)
  (kind MirCfiKind)
  (reg u8)
  (offset i64))

;; Per-function COFF SEH unwind events (.seh_*).
(defenum MirSehKind
  (SehProc)
  (SehPushReg)
  (SehStackAlloc)
  (SehSetFrame)
  (SehSaveReg)
  (SehSaveXmm)
  (SehEndPrologue)
  (SehEndProc))

(defstruct MirSehEvent
  (block-id i32)
  (instr-idx i32)
  (kind MirSehKind)
  (sym-id i32)
  (reg u8)
  (offset i64))

;; COFF CodeView program metadata (.cv_file, .cv_func_id, .cv_loc, .cv_linetable).
(defstruct MirCvLine
  (func-id i32)
  (block-id i32)
  (instr-idx i32)
  (file-id i32)
  (line i32)
  (col i32))

(defstruct MirCvTable
  (func-id i32)
  (begin-sym i32)
  (end-sym i32))

(import (vector.vector MirCvLine core) as cv_line_vec)
(import (vector.vector MirCvTable core) as cv_table_vec)

(defstruct MirCvProgram
  (enabled bool)
  (files str_vec.Vec)
  (func-count i32)
  (lines cv_line_vec.Vec)
  (tables cv_table_vec.Vec))

(define (mir-cv-program-new) : MirCvProgram
  (MirCvProgram
    false
    (str_vec.new)
    (cast 0 : i32)
    (cv_line_vec.new)
    (cv_table_vec.new)))

;; Structured abort site table row (.tl_abort_row).
(defstruct MirAbortRow
  (block-id i32)
  (instr-idx i32)
  (fn-sym i32)
  (pc-label i32)
  (path-sym i32)
  (text String)
  (location i64)
  (kind-sym i32))

(import (vector.vector MirSourceLoc core) as loc_vec)
(import (vector.vector MirDwarfHome core) as home_vec)
(import (vector.vector MirCfiEvent core) as cfi_vec)
(import (vector.vector MirSehEvent core) as seh_vec)
(import (vector.vector MirAbortRow core) as abort_vec)

;; ==========================================================================
;; Blocks, labels, functions, data objects, jump tables, raw blobs, program
;; ==========================================================================
(import (vector.vector MirInstr core) as instr_vec)
(import (vector.vector i32 core) as sym_id_vec)

(defstruct MirLabel
  (id i32)
  (name String)
  (block-id i32)
  (is-cold bool))

(defstruct MirBlock
  (id i32)
  (label i32)
  (instrs instr_vec.Vec)
  (is-cold bool)
  (align i32))

(import (vector.vector MirLabel core) as label_vec)
(import (vector.vector MirBlock core) as block_vec)

(defstruct MirFunction
  (sym-id i32)
  (section-id i32)
  (blocks block_vec.Vec)
  (labels label_vec.Vec)
  (aux MirAuxPool)
  ;; Per-function debug, unwind, and abort metadata
  (source-locs loc_vec.Vec)
  (dwarf-homes home_vec.Vec)
  (cfi-events cfi_vec.Vec)
  (seh-events seh_vec.Vec)
  (abort-rows abort_vec.Vec)
  (cv-func-id i32)
  ;; Wave 2 optimization/layout/IPRA metadata
  (optional-group-id i32)
  (is-cold bool)
  (is-crypto bool)
  (is-exported bool)
  (is-addr-taken bool)
  (red-zone-guard bool)
  (frame-size i64)
  (outgoing-space i64)
  (var-slot-lo i64)
  (var-slot-hi i64)
  (ipra-gp-clobber u16)
  (ipra-xmm-clobber u32)
  (ipra-fail-closed bool)
  (align i32))

(import (vector.vector MirFunction core) as fn_vec)

(defenum MirDataItem
  (DataRawSlice i64 i64)
  (DataZero i64)
  (DataAlign i64)
  (DataSymAddr i32 i64 i32)
  (DataSymDiff i32 i32 i64 i32)
  (DataRva i32 i64))

(import (vector.vector MirDataItem core) as data_item_vec)

(defstruct MirDataObject
  (sym-id i32)
  (section-id i32)
  (align i64)
  (optional-group-id i32)
  (items data_item_vec.Vec))

(import (vector.vector MirDataObject core) as data_obj_vec)

(defenum MirJumpTableKind
  (JtRel16)
  (JtRel32)
  (JtAbs32))

(defstruct MirJumpTable
  (sym-id i32)
  (base-sym-id i32)
  (section-id i32)
  (kind MirJumpTableKind)
  (align i64)
  (optional-group-id i32)
  (targets sym_id_vec.Vec))

(import (vector.vector MirJumpTable core) as jt_vec)

(defstruct MirRawAsmBlob
  (name String)
  (section-id i32)
  (optional-group-id i32)
  (def-syms sym_id_vec.Vec)
  (ref-syms sym_id_vec.Vec)
  (ipra-gp-clobber u16)
  (ipra-xmm-clobber u32)
  (ipra-fail-closed bool)
  (text String))

(import (vector.vector MirRawAsmBlob core) as blob_vec)

(defstruct MirProgram
  (format MirObjectFormat)
  (syms MirSymTable)
  (sections sec_vec.Vec)
  (functions fn_vec.Vec)
  (data-objects data_obj_vec.Vec)
  (data-bytes buf.ByteBufBuilder)
  (jump-tables jt_vec.Vec)
  (raw-blobs blob_vec.Vec)
  (dwarf MirDwarfProgram)
  (cv MirCvProgram))

;; ==========================================================================
;; Program, symbol, and section builder API
;; ==========================================================================
(define (mir-program-new [format : MirObjectFormat]) : MirProgram
  (MirProgram
    format
    (mir-sym-table-new)
    (sec_vec.new)
    (fn_vec.new)
    (data_obj_vec.new)
    (buf.byte-buf-builder-new)
    (jt_vec.new)
    (blob_vec.new)
    (mir-dwarf-program-new)
    (mir-cv-program-new)))

(define (mir-intern-sym! [prog : (&mut MirProgram)] [name : (& str)]) : i32
  (mir-sym-table-intern! (&mut prog.syms) name))

(define (mir-lookup-sym [prog : (& MirProgram)] [name : (& str)]) : i32
  (mir-sym-table-lookup (& prog.syms) name))

(define (mir-sym-name [prog : (& p MirProgram)] [id : i32]) : (& p str)
  (& (array-ref prog.syms.symbols.slots (cast id : i64)).name))

(define (mir-set-sym-binding!
  [prog : (&mut MirProgram)]
  [id : i32]
  [binding : MirSymBinding]) : unit
  (set! (array-ref prog.syms.symbols.slots (cast id : i64)).binding binding))

(define (mir-set-sym-visibility!
  [prog : (&mut MirProgram)]
  [id : i32]
  [vis : MirSymVis]) : unit
  (set! (array-ref prog.syms.symbols.slots (cast id : i64)).visibility vis))

(define (mir-set-sym-kind!
  [prog : (&mut MirProgram)]
  [id : i32]
  [kind : MirSymKind]) : unit
  (set! (array-ref prog.syms.symbols.slots (cast id : i64)).kind kind))

(define (mir-define-sym!
  [prog : (&mut MirProgram)]
  [id : i32]
  [sec : i32]
  [binding : MirSymBinding]
  [vis : MirSymVis]
  [kind : MirSymKind]) : unit
  (let
    [idx (cast id : i64)]
    (set! (array-ref prog.syms.symbols.slots idx).section sec)
    (set! (array-ref prog.syms.symbols.slots idx).binding binding)
    (set! (array-ref prog.syms.symbols.slots idx).visibility vis)
    (set! (array-ref prog.syms.symbols.slots idx).kind kind)
    (set! (array-ref prog.syms.symbols.slots idx).defined true)))

(define (mir-section-new!
  [prog : (&mut MirProgram)]
  [name : (& str)]
  [kind : MirSectionKind]
  [elf-flags : u64]
  [align : i64]) : i32
  (let
    [idx prog.sections.len]
    [id (mir-section-id idx)]
    (sec_vec.push-ref!
      (&mut prog.sections)
      (MirSectionSpec
        id
        (string.copy name)
        kind
        elf-flags
        0
        mir-sym-none
        mir-section-none
        mir-sym-none
        (ComdatNone)
        mir-sym-none
        align))
    id))

(define (mir-section-new-full!
  [prog : (&mut MirProgram)]
  [name : (& str)]
  [kind : MirSectionKind]
  [elf-flags : u64]
  [elf-entsize : i64]
  [elf-link-sym : i32]
  [elf-link-section : i32]
  [elf-group-sym : i32]
  [coff-comdat : MirComdatSel]
  [coff-comdat-sym : i32]
  [align : i64]) : i32
  (let
    [idx prog.sections.len]
    [id (mir-section-id idx)]
    (sec_vec.push-ref!
      (&mut prog.sections)
      (MirSectionSpec
        id
        (string.copy name)
        kind
        elf-flags
        elf-entsize
        elf-link-sym
        elf-link-section
        elf-group-sym
        coff-comdat
        coff-comdat-sym
        align))
    id))

(define (mir-section-text-default! [prog : (&mut MirProgram)]) : i32
  (mir-section-new!
    prog
    ".text"
    (SecProgBits)
    (bit-or mir-shf-alloc mir-shf-execinstr)
    16))

(define (mir-section-rodata-default! [prog : (&mut MirProgram)]) : i32
  (match prog.format
    [(Elf) (mir-section-new! prog ".rodata" (SecProgBits) mir-shf-alloc 8)]
    [(Coff) (mir-section-new! prog ".rdata" (SecProgBits) mir-shf-alloc 8)]))

(define (mir-section-data-default! [prog : (&mut MirProgram)]) : i32
  (mir-section-new!
    prog
    ".data"
    (SecProgBits)
    (bit-or mir-shf-alloc mir-shf-write)
    8))

(define (mir-section-bss-default! [prog : (&mut MirProgram)]) : i32
  (mir-section-new!
    prog
    ".bss"
    (SecNoBits)
    (bit-or mir-shf-alloc mir-shf-write)
    8))

;; ==========================================================================
;; Function, block, and label builder API
;; ==========================================================================
(define (mir-fn-begin!
  [prog : (&mut MirProgram)]
  [sym-id : i32]
  [section-id : i32]) : i64
  (let
    [fn-idx prog.functions.len]
    (set!
      (array-ref prog.syms.symbols.slots (cast sym-id : i64)).section
      section-id)
    (set!
      (array-ref prog.syms.symbols.slots (cast sym-id : i64)).kind
      (SymFunc))
    (set! (array-ref prog.syms.symbols.slots (cast sym-id : i64)).defined true)
    (fn_vec.push-ref!
      (&mut prog.functions)
      (MirFunction
        sym-id
        section-id
        (block_vec.new)
        (label_vec.new)
        (mir-aux-pool-new)
        (loc_vec.new)
        (home_vec.new)
        (cfi_vec.new)
        (seh_vec.new)
        (abort_vec.new)
        (cast -1 : i32)
        mir-group-none
        false
        false
        false
        false
        false
        0
        0
        0
        0
        (cast 0 : u16)
        (cast 0 : u32)
        true
        (cast 16 : i32)))
    fn-idx))

(define (mir-label-new!
  [func : (&mut MirFunction)]
  [name : (& str)]
  [is-cold : bool]) : i32
  (let
    [idx func.labels.len]
    [id (mir-label-id idx)]
    (label_vec.push-ref!
      (&mut func.labels)
      (MirLabel id (string.copy name) mir-block-none is-cold))
    id))

(define (mir-block-new!
  [func : (&mut MirFunction)]
  [label-name : (& str)]
  [is-cold : bool]) : i32
  (let
    [blk-idx func.blocks.len]
    [blk-id (mir-block-id blk-idx)]
    [lbl-id (mir-label-new! func label-name is-cold)]
    (set! (array-ref func.labels.slots (cast lbl-id : i64)).block-id blk-id)
    (block_vec.push-ref!
      (&mut func.blocks)
      (MirBlock blk-id lbl-id (instr_vec.new) is-cold (cast 0 : i32)))
    blk-id))

(define (mir-block-label [func : (& MirFunction)] [blk-id : i32]) : i32
  (array-ref func.blocks.slots (cast blk-id : i64)).label)

;; ==========================================================================
;; Low-level instruction construction & ergonomic mir-emit-*! helpers
;; ==========================================================================
(define (mir-make-instr
  [opcode : MirOpcode]
  [width : MirWidth]
  [cond : MirCond]
  [prefix : MirPrefix]
  [flags : u16]
  [op-count : i64]
  [op-kinds : u16]
  [r0 : u8]
  [r1 : u8]
  [r2 : u8]
  [r3 : u8]
  [imm32 : i32]
  [aux-idx : i32]
  [mask-k : i64]
  [zeroing : bool]
  [aux-kind : i64]
  [imm8-extra : u16]) : MirInstr
  (MirInstr
    opcode
    flags
    op-kinds
    (mir-width->u8 width)
    (mir-cond->u8 cond)
    (mir-prefix->u8 prefix)
    (cast op-count : u8)
    r0
    r1
    r2
    r3
    imm32
    aux-idx
    (mir-pack-mask-aux mask-k zeroing aux-kind)
    imm8-extra))

(define (mir-emit-instr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [ins : MirInstr]) : i32
  (let
    [bi (cast blk : i64)]
    [idx (array-ref func.blocks.slots bi).instrs.len]
    (instr_vec.push-ref! (&mut (array-ref func.blocks.slots bi).instrs) ins)
    (mir-instr-id idx)))

(define (mir-emit-nullary!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [prefix : MirPrefix]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      (CondNone)
      prefix
      mir-flag-none
      0
      (mir-pack-op-kinds (OpNone) (OpNone) (OpNone) (OpNone))
      mir-reg-none
      mir-reg-none
      mir-reg-none
      mir-reg-none
      (cast 0 : i32)
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-reg!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [cond : MirCond]
  [reg : u8]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      cond
      (PrefixNone)
      mir-flag-none
      1
      (mir-pack-op-kinds (OpReg) (OpNone) (OpNone) (OpNone))
      reg
      mir-reg-none
      mir-reg-none
      mir-reg-none
      (cast 0 : i32)
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-mem!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [cond : MirCond]
  [prefix : MirPrefix]
  [mem : MirMem]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        cond
        prefix
        mir-flag-none
        1
        (mir-pack-op-kinds (OpMem) (OpNone) (OpNone) (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-imm!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm : i64]) : i32
  (let
    [fits (mir-fits-i32? imm)]
    [aux
      (if fits
        (cast -1 : i32)
        (mir-aux-push-imm64! (&mut func.aux) imm))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        1
        (mir-pack-op-kinds
          (if fits
            (OpImm32)
            (OpImm64))
          (OpNone)
          (OpNone)
          (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (if fits
          (cast imm : i32)
          (cast 0 : i32))
        aux
        0
        false
        (if fits
          mir-aux-none
          mir-aux-imm64)
        (cast 0 : u16)))))

(define (mir-emit-rr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [cond : MirCond]
  [src : u8]
  [dst : u8]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      cond
      (PrefixNone)
      mir-flag-none
      2
      (mir-pack-op-kinds (OpReg) (OpReg) (OpNone) (OpNone))
      src
      dst
      mir-reg-none
      mir-reg-none
      (cast 0 : i32)
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-rr-masked!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [src : u8]
  [dst : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      (CondNone)
      (PrefixNone)
      mir-flag-none
      2
      (mir-pack-op-kinds (OpReg) (OpReg) (OpNone) (OpNone))
      src
      dst
      mir-reg-none
      mir-reg-none
      (cast 0 : i32)
      (cast -1 : i32)
      mask-k
      zeroing
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-ir!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm : i64]
  [dst : u8]) : i32
  (let
    [fits (mir-fits-i32? imm)]
    [aux
      (if fits
        (cast -1 : i32)
        (mir-aux-push-imm64! (&mut func.aux) imm))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        2
        (mir-pack-op-kinds
          (if fits
            (OpImm32)
            (OpImm64))
          (OpReg)
          (OpNone)
          (OpNone))
        mir-reg-none
        dst
        mir-reg-none
        mir-reg-none
        (if fits
          (cast imm : i32)
          (cast 0 : i32))
        aux
        0
        false
        (if fits
          mir-aux-none
          mir-aux-imm64)
        (cast 0 : u16)))))

(define (mir-emit-mr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [cond : MirCond]
  [mem : MirMem]
  [dst : u8]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        cond
        (PrefixNone)
        mir-flag-none
        2
        (mir-pack-op-kinds (OpMem) (OpReg) (OpNone) (OpNone))
        mir-reg-none
        dst
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-mr-masked!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [mem : MirMem]
  [dst : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        2
        (mir-pack-op-kinds (OpMem) (OpReg) (OpNone) (OpNone))
        mir-reg-none
        dst
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        mask-k
        zeroing
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-rm!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [prefix : MirPrefix]
  [src : u8]
  [mem : MirMem]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        prefix
        mir-flag-none
        2
        (mir-pack-op-kinds (OpReg) (OpMem) (OpNone) (OpNone))
        src
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-rm-masked!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [src : u8]
  [mem : MirMem]
  [mask-k : i64]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        2
        (mir-pack-op-kinds (OpReg) (OpMem) (OpNone) (OpNone))
        src
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        mask-k
        false
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-im!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [prefix : MirPrefix]
  [imm : i64]
  [mem : MirMem]) : i32
  (let
    [fits (mir-fits-i32? imm)]
    [aux
      (if fits
        (mir-aux-push-mem! (&mut func.aux) mem)
        (mir-aux-push-mem-imm64! (&mut func.aux) mem imm))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        prefix
        mir-flag-none
        2
        (mir-pack-op-kinds
          (if fits
            (OpImm32)
            (OpImm64))
          (OpMem)
          (OpNone)
          (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (if fits
          (cast imm : i32)
          (cast 0 : i32))
        aux
        0
        false
        (if fits
          mir-aux-mem
          mir-aux-mem-imm64)
        (cast 0 : u16)))))

(define (mir-emit-sym-reg!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [sym : i32]
  [addend : i64]
  [reloc : MirRelocMod]
  [dst : u8]) : i32
  (let
    [aux
      (mir-aux-push-sym!
        (&mut func.aux)
        (MirSymTarget sym mir-label-none addend reloc))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        2
        (mir-pack-op-kinds (OpSym) (OpReg) (OpNone) (OpNone))
        mir-reg-none
        dst
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-sym
        (cast 0 : u16)))))

(define (mir-emit-sym-mem!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [sym : i32]
  [addend : i64]
  [reloc : MirRelocMod]
  [mem : MirMem]) : i32
  (let
    [aux
      (mir-aux-push-mem-sym!
        (&mut func.aux)
        mem
        (MirSymTarget sym mir-label-none addend reloc))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        2
        (mir-pack-op-kinds (OpSym) (OpMem) (OpNone) (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-mem-sym
        (cast 0 : u16)))))

(define (mir-emit-rrr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [op0 : u8]
  [op1 : u8]
  [op2 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      (CondNone)
      (PrefixNone)
      mir-flag-none
      3
      (mir-pack-op-kinds (OpReg) (OpReg) (OpReg) (OpNone))
      op0
      op1
      op2
      mir-reg-none
      (cast 0 : i32)
      (cast -1 : i32)
      mask-k
      zeroing
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-mrr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [mem : MirMem]
  [op1 : u8]
  [op2 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        3
        (mir-pack-op-kinds (OpMem) (OpReg) (OpReg) (OpNone))
        mir-reg-none
        op1
        op2
        mir-reg-none
        (cast 0 : i32)
        aux
        mask-k
        zeroing
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-rmr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [op0 : u8]
  [mem : MirMem]
  [op2 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        3
        (mir-pack-op-kinds (OpReg) (OpMem) (OpReg) (OpNone))
        op0
        mir-reg-none
        op2
        mir-reg-none
        (cast 0 : i32)
        aux
        mask-k
        zeroing
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-rrm!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [op0 : u8]
  [op1 : u8]
  [mem : MirMem]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        3
        (mir-pack-op-kinds (OpReg) (OpReg) (OpMem) (OpNone))
        op0
        op1
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-irr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm : i64]
  [op1 : u8]
  [op2 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      (CondNone)
      (PrefixNone)
      mir-flag-none
      3
      (mir-pack-op-kinds (OpImm32) (OpReg) (OpReg) (OpNone))
      mir-reg-none
      op1
      op2
      mir-reg-none
      (cast imm : i32)
      (cast -1 : i32)
      mask-k
      zeroing
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-imr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm : i64]
  [mem : MirMem]
  [op2 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        3
        (mir-pack-op-kinds (OpImm32) (OpMem) (OpReg) (OpNone))
        mir-reg-none
        mir-reg-none
        op2
        mir-reg-none
        (cast imm : i32)
        aux
        mask-k
        zeroing
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-irm!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm : i64]
  [op1 : u8]
  [mem : MirMem]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        3
        (mir-pack-op-kinds (OpImm32) (OpReg) (OpMem) (OpNone))
        mir-reg-none
        op1
        mir-reg-none
        mir-reg-none
        (cast imm : i32)
        aux
        0
        false
        mir-aux-mem
        (cast 0 : u16)))))

(define (mir-emit-irrr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm8 : i64]
  [op1 : u8]
  [op2 : u8]
  [op3 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      (CondNone)
      (PrefixNone)
      mir-flag-none
      4
      (mir-pack-op-kinds (OpImm32) (OpReg) (OpReg) (OpReg))
      mir-reg-none
      op1
      op2
      op3
      (cast imm8 : i32)
      (cast -1 : i32)
      mask-k
      zeroing
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-imrr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [imm8 : i64]
  [mem : MirMem]
  [op2 : u8]
  [op3 : u8]
  [mask-k : i64]
  [zeroing : bool]) : i32
  (let
    [aux
      (mir-aux-push-quad!
        (&mut func.aux)
        (MirQuadOp mem true imm8 false (mir-sym-target-empty) false))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        4
        (mir-pack-op-kinds (OpImm32) (OpMem) (OpReg) (OpReg))
        mir-reg-none
        mir-reg-none
        op2
        op3
        (cast imm8 : i32)
        aux
        mask-k
        zeroing
        mir-aux-quad
        (cast 0 : u16)))))

(define (mir-emit-rrrr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [op0 : u8]
  [op1 : u8]
  [op2 : u8]
  [op3 : u8]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      width
      (CondNone)
      (PrefixNone)
      mir-flag-none
      4
      (mir-pack-op-kinds (OpReg) (OpReg) (OpReg) (OpReg))
      op0
      op1
      op2
      op3
      (cast 0 : i32)
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-rmrr!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [width : MirWidth]
  [op0 : u8]
  [mem : MirMem]
  [op2 : u8]
  [op3 : u8]) : i32
  (let
    [aux
      (mir-aux-push-quad!
        (&mut func.aux)
        (MirQuadOp mem true 0 false (mir-sym-target-empty) false))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        width
        (CondNone)
        (PrefixNone)
        mir-flag-none
        4
        (mir-pack-op-kinds (OpReg) (OpMem) (OpReg) (OpReg))
        op0
        mir-reg-none
        op2
        op3
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-quad
        (cast 0 : u16)))))

(define (mir-emit-branch-label!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [cond : MirCond]
  [target : i32]
  [short? : bool]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      (WNone)
      cond
      (PrefixNone)
      (if short?
        mir-flag-short-branch
        mir-flag-none)
      1
      (mir-pack-op-kinds (OpLabel) (OpNone) (OpNone) (OpNone))
      mir-reg-none
      mir-reg-none
      mir-reg-none
      mir-reg-none
      target
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-branch-sym!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [cond : MirCond]
  [sym : i32]
  [reloc : MirRelocMod]) : i32
  (let
    [aux
      (mir-aux-push-sym!
        (&mut func.aux)
        (MirSymTarget sym mir-label-none 0 reloc))]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        (WNone)
        cond
        (PrefixNone)
        mir-flag-none
        1
        (mir-pack-op-kinds (OpSym) (OpNone) (OpNone) (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-sym
        (cast 0 : u16)))))

(define (mir-emit-indirect-branch-reg!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [reg : u8]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      opcode
      (W64)
      (CondNone)
      (PrefixNone)
      mir-flag-indirect
      1
      (mir-pack-op-kinds (OpReg) (OpNone) (OpNone) (OpNone))
      reg
      mir-reg-none
      mir-reg-none
      mir-reg-none
      (cast 0 : i32)
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

(define (mir-emit-indirect-branch-mem!
  [func : (&mut MirFunction)]
  [blk : i32]
  [opcode : MirOpcode]
  [mem : MirMem]) : i32
  (let
    [aux (mir-aux-push-mem! (&mut func.aux) mem)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        opcode
        (W64)
        (CondNone)
        (PrefixNone)
        mir-flag-indirect
        1
        (mir-pack-op-kinds (OpMem) (OpNone) (OpNone) (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast 0 : i32)
        aux
        0
        false
        mir-aux-mem
        (cast 0 : u16)))))

;; Emit `.p2align pow2[, fill[, max-pad]]` in-stream.
;; `fill < 0` omits fill; `max-pad <= 0` omits max-pad.
(define (mir-emit-align!
  [func : (&mut MirFunction)]
  [blk : i32]
  [pow2 : i64]
  [fill : i64]
  [max-pad : i64]) : i32
  (let
    [has-fill (>= fill 0)]
    [has-max (> max-pad 0)]
    [fl : i64
      (bit-or
        (if has-fill
          (cast mir-flag-align-has-fill : i64)
          0)
        (if has-max
          (cast mir-flag-align-has-max : i64)
          0))]
    [packed-extra : u16
      (cast
        (bit-or
          (if has-fill
            (bit-and fill 255)
            0)
          (if has-max
            (shl (bit-and max-pad 255) 8)
            0))
        : u16)]
    (mir-emit-instr!
      func
      blk
      (mir-make-instr
        (Align)
        (WNone)
        (CondNone)
        (PrefixNone)
        (cast fl : u16)
        0
        (mir-pack-op-kinds (OpNone) (OpNone) (OpNone) (OpNone))
        mir-reg-none
        mir-reg-none
        mir-reg-none
        mir-reg-none
        (cast pow2 : i32)
        (cast -1 : i32)
        0
        false
        mir-aux-none
        packed-extra))))

(define (mir-emit-label! [func : (&mut MirFunction)] [blk : i32] [lbl : i32]) : i32
  (mir-emit-instr!
    func
    blk
    (mir-make-instr
      (Label)
      (WNone)
      (CondNone)
      (PrefixNone)
      mir-flag-none
      1
      (mir-pack-op-kinds (OpLabel) (OpNone) (OpNone) (OpNone))
      mir-reg-none
      mir-reg-none
      mir-reg-none
      mir-reg-none
      lbl
      (cast -1 : i32)
      0
      false
      mir-aux-none
      (cast 0 : u16))))

;; ==========================================================================
;; Static data, jump tables, and raw asm blob builders
;; ==========================================================================
(define (mir-data-new!
  [prog : (&mut MirProgram)]
  [sym-id : i32]
  [section-id : i32]
  [align : i64]
  [group : i32]) : i64
  (let
    [idx prog.data-objects.len]
    (set!
      (array-ref prog.syms.symbols.slots (cast sym-id : i64)).section
      section-id)
    (set!
      (array-ref prog.syms.symbols.slots (cast sym-id : i64)).kind
      (SymObject))
    (set! (array-ref prog.syms.symbols.slots (cast sym-id : i64)).defined true)
    (data_obj_vec.push-ref!
      (&mut prog.data-objects)
      (MirDataObject sym-id section-id align group (data_item_vec.new)))
    idx))

(define (mir-data-push-bytes!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [bytes : (& (Slice u8))]) : unit
  (let
    [start (buf.byte-buf-builder-len (& prog.data-bytes))]
    [n (length bytes)]
    (for [i (iterator.range 0 n)]
      (buf.byte-buf-builder-push (&mut prog.data-bytes) (array-ref bytes i)))
    (data_item_vec.push-ref!
      (&mut (array-ref prog.data-objects.slots obj-idx).items)
      (DataRawSlice start n))))

(define (mir-data-push-string!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [text : (& str)]
  [nul-terminate? : bool]) : unit
  (let
    [start (buf.byte-buf-builder-len (& prog.data-bytes))]
    [n (string.string-length text)]
    (for [i (iterator.range 0 n)]
      (buf.byte-buf-builder-push
        (&mut prog.data-bytes)
        (cast (string.string-ref text i) : u8)))
    (when
      nul-terminate?
      (buf.byte-buf-builder-push (&mut prog.data-bytes) (cast 0 : u8)))
    (data_item_vec.push-ref!
      (&mut (array-ref prog.data-objects.slots obj-idx).items)
      (DataRawSlice
        start
        (if nul-terminate?
          (+ n 1)
          n)))))

(define (mir-data-push-zero!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [count : i64]) : unit
  (data_item_vec.push-ref!
    (&mut (array-ref prog.data-objects.slots obj-idx).items)
    (DataZero count)))

(define (mir-data-push-align!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [align : i64]) : unit
  (data_item_vec.push-ref!
    (&mut (array-ref prog.data-objects.slots obj-idx).items)
    (DataAlign align)))

(define (mir-data-push-sym-addr!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [sym-id : i32]
  [addend : i64]
  [width-bytes : i64]) : unit
  (data_item_vec.push-ref!
    (&mut (array-ref prog.data-objects.slots obj-idx).items)
    (DataSymAddr sym-id addend (cast width-bytes : i32))))

(define (mir-data-push-sym-diff!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [pos-sym : i32]
  [neg-sym : i32]
  [addend : i64]
  [width-bytes : i64]) : unit
  (data_item_vec.push-ref!
    (&mut (array-ref prog.data-objects.slots obj-idx).items)
    (DataSymDiff pos-sym neg-sym addend (cast width-bytes : i32))))

(define (mir-data-push-rva!
  [prog : (&mut MirProgram)]
  [obj-idx : i64]
  [sym-id : i32]
  [addend : i64]) : unit
  (data_item_vec.push-ref!
    (&mut (array-ref prog.data-objects.slots obj-idx).items)
    (DataRva sym-id addend)))

(define (mir-jump-table-new!
  [prog : (&mut MirProgram)]
  [sym-id : i32]
  [base-sym-id : i32]
  [section-id : i32]
  [kind : MirJumpTableKind]
  [align : i64]
  [group : i32]) : i64
  (let
    [idx prog.jump-tables.len]
    (set!
      (array-ref prog.syms.symbols.slots (cast sym-id : i64)).section
      section-id)
    (set! (array-ref prog.syms.symbols.slots (cast sym-id : i64)).defined true)
    (jt_vec.push-ref!
      (&mut prog.jump-tables)
      (MirJumpTable
        sym-id
        base-sym-id
        section-id
        kind
        align
        group
        (sym_id_vec.new)))
    idx))

(define (mir-jump-table-push-target!
  [prog : (&mut MirProgram)]
  [jt-idx : i64]
  [target-sym : i32]) : unit
  (sym_id_vec.push-ref!
    (&mut (array-ref prog.jump-tables.slots jt-idx).targets)
    target-sym))

(define (mir-raw-blob-new!
  [prog : (&mut MirProgram)]
  [name : (& str)]
  [section-id : i32]
  [group : i32]
  [ipra-gp-clobber : u16]
  [ipra-xmm-clobber : u32]
  [ipra-fail-closed : bool]
  [text : (& str)]) : i64
  (let
    [idx prog.raw-blobs.len]
    (blob_vec.push-ref!
      (&mut prog.raw-blobs)
      (MirRawAsmBlob
        (string.copy name)
        section-id
        group
        (sym_id_vec.new)
        (sym_id_vec.new)
        ipra-gp-clobber
        ipra-xmm-clobber
        ipra-fail-closed
        (string.copy text)))
    idx))

(define (mir-raw-blob-add-def!
  [prog : (&mut MirProgram)]
  [blob-idx : i64]
  [sym : i32]) : unit
  (sym_id_vec.push-ref!
    (&mut (array-ref prog.raw-blobs.slots blob-idx).def-syms)
    sym))

(define (mir-raw-blob-add-ref!
  [prog : (&mut MirProgram)]
  [blob-idx : i64]
  [sym : i32]) : unit
  (sym_id_vec.push-ref!
    (&mut (array-ref prog.raw-blobs.slots blob-idx).ref-syms)
    sym))

;; ==========================================================================
;; Debug, unwind, CodeView, and abort metadata builders
;; ==========================================================================
(define (mir-dwarf-add-file! [prog : (&mut MirProgram)] [path : (& str)]) : i32
  (str_vec.push-ref! (&mut prog.dwarf.files) (string.copy path))
  (cast prog.dwarf.files.len : i32))

(define (mir-dwarf-set-unit! [prog : (&mut MirProgram)] [file-id : i32]) : unit
  (set! prog.dwarf.primary-file file-id))

(define (mir-dwarf-add-type!
  [prog : (&mut MirProgram)]
  [tag : i32]
  [size : i64]
  [operand : i64]
  [name : (& str)]) : i32
  (let
    [idx prog.dwarf.types.len]
    (dwarf_type_vec.push-ref!
      (&mut prog.dwarf.types)
      (MirDwarfType
        tag
        size
        operand
        (string.copy name)
        (cast prog.dwarf.members.len : i32)
        (cast 0 : i32)))
    (cast idx : i32)))

(define (mir-dwarf-add-member!
  [prog : (&mut MirProgram)]
  [owner-type-idx : i32]
  [member-type-idx : i32]
  [offset : i64]
  [name : (& str)]) : unit
  (let
    [oi (cast owner-type-idx : i64)]
    [cur (cast (array-ref prog.dwarf.types.slots oi).member-count : i64)]
    (set!
      (array-ref prog.dwarf.types.slots oi).member-count
      (cast (+ cur 1) : i32))
    (dwarf_member_vec.push-ref!
      (&mut prog.dwarf.members)
      (MirDwarfMember member-type-idx offset (string.copy name)))))

(define (mir-dwarf-add-function!
  [prog : (&mut MirProgram)]
  [fn-sym-id : i32]
  [file-id : i32]
  [name : (& str)]) : i32
  (let
    [idx prog.dwarf.functions.len]
    (dwarf_fn_vec.push-ref!
      (&mut prog.dwarf.functions)
      (MirDwarfFunction
        fn-sym-id
        file-id
        (string.copy name)
        (cast prog.dwarf.params.len : i32)
        (cast 0 : i32)))
    (cast idx : i32)))

(define (mir-dwarf-add-param!
  [prog : (&mut MirProgram)]
  [dwarf-fn-idx : i32]
  [type-idx : i32]
  [reg-or-off : i64]
  [size-or-slot : i64]
  [indirect : i32]
  [name : (& str)]) : unit
  (let
    [fi (cast dwarf-fn-idx : i64)]
    [cur (cast (array-ref prog.dwarf.functions.slots fi).param-count : i64)]
    (set!
      (array-ref prog.dwarf.functions.slots fi).param-count
      (cast (+ cur 1) : i32))
    (dwarf_param_vec.push-ref!
      (&mut prog.dwarf.params)
      (MirDwarfParam
        type-idx
        reg-or-off
        size-or-slot
        indirect
        (string.copy name)))))

(define (mir-fn-add-source-loc!
  [func : (&mut MirFunction)]
  [blk : i32]
  [instr-idx : i32]
  [file-id : i32]
  [line : i32]
  [col : i32]) : unit
  (loc_vec.push-ref!
    (&mut func.source-locs)
    (MirSourceLoc blk instr-idx file-id line col)))

(define (mir-fn-add-dwarf-home!
  [func : (&mut MirFunction)]
  [blk : i32]
  [instr-idx : i32]) : unit
  (home_vec.push-ref! (&mut func.dwarf-homes) (MirDwarfHome blk instr-idx)))

(define (mir-fn-add-cfi!
  [func : (&mut MirFunction)]
  [blk : i32]
  [instr-idx : i32]
  [kind : MirCfiKind]
  [reg : u8]
  [offset : i64]) : unit
  (cfi_vec.push-ref!
    (&mut func.cfi-events)
    (MirCfiEvent blk instr-idx kind reg offset)))

(define (mir-fn-add-seh!
  [func : (&mut MirFunction)]
  [blk : i32]
  [instr-idx : i32]
  [kind : MirSehKind]
  [sym-id : i32]
  [reg : u8]
  [offset : i64]) : unit
  (seh_vec.push-ref!
    (&mut func.seh-events)
    (MirSehEvent blk instr-idx kind sym-id reg offset)))

(define (mir-fn-add-abort-row!
  [func : (&mut MirFunction)]
  [blk : i32]
  [instr-idx : i32]
  [fn-sym : i32]
  [pc-label : i32]
  [path-sym : i32]
  [text : (& str)]
  [location : i64]
  [kind-sym : i32]) : unit
  (abort_vec.push-ref!
    (&mut func.abort-rows)
    (MirAbortRow
      blk
      instr-idx
      fn-sym
      pc-label
      path-sym
      (string.copy text)
      location
      kind-sym)))

(define (mir-cv-add-file! [prog : (&mut MirProgram)] [path : (& str)]) : i32
  (set! prog.cv.enabled true)
  (str_vec.push-ref! (&mut prog.cv.files) (string.copy path))
  (cast prog.cv.files.len : i32))

(define (mir-cv-add-func! [prog : (&mut MirProgram)]) : i32
  (set! prog.cv.enabled true)
  (let
    [id prog.cv.func-count]
    (set! prog.cv.func-count (cast (+ (cast id : i64) 1) : i32))
    id))

(define (mir-cv-add-loc!
  [prog : (&mut MirProgram)]
  [func-id : i32]
  [blk : i32]
  [instr-idx : i32]
  [file-id : i32]
  [line : i32]
  [col : i32]) : unit
  (set! prog.cv.enabled true)
  (cv_line_vec.push-ref!
    (&mut prog.cv.lines)
    (MirCvLine func-id blk instr-idx file-id line col)))

(define (mir-cv-add-linetable!
  [prog : (&mut MirProgram)]
  [func-id : i32]
  [begin-sym : i32]
  [end-sym : i32]) : unit
  (set! prog.cv.enabled true)
  (cv_table_vec.push-ref!
    (&mut prog.cv.tables)
    (MirCvTable func-id begin-sym end-sym)))