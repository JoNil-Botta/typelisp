;; Unit tests for the DOD typed x86-64 MIR core and deterministic AT&T printer.
(import compiler_assemble_linux_x64 as asm_elf)
(import compiler_assemble_windows_x64 as asm_coff)
(import compiler_x64_encode as x64_enc)
(import compiler_x64_mir as mir)
(import compiler_x64_mir_text as mir_text)
(import stdlib.arena)
(import stdlib.byte_buf_core as buf)
(import stdlib.string)
(import stdlib.test)

(define (assert-contains!
  [haystack : (& str)]
  [needle : (& str)]
  [msg : String]) : unit
  (test.assert-true (string.contains haystack needle) msg))

(define (assert-encodes! [line : (& str)] [msg : String]) : unit
  (let
    [out (buf.byte-buf-builder-new)]
    [scratch (arena.make)]
    [res (x64_enc.x64-encode-instruction! (&mut out) line (Near) scratch)]
    (arena.destroy-safe! scratch)
    (match res
      [(Ok _enc) (test.assert-true (> out.len 0) msg)]
      [(Err err) (test.assert-true false err)])))

(define (render-last-instr
  [prog : (& mir.MirProgram)]
  [fn-idx : i64]
  [blk : i32]) : String
  (let
    [bi (cast blk : i64)]
    [n
      (array-ref (array-ref prog.functions.slots fn-idx).blocks.slots bi).instrs.len]
    (mir_text.mir-render-instr-string
      prog
      (& (array-ref prog.functions.slots fn-idx))
      fn-idx
      (&
        (array-ref
          (array-ref (array-ref prog.functions.slots fn-idx).blocks.slots bi).instrs.slots
          (- n 1))))))

(test
  x64-mir-instr-layout-compactness
  (let
    [sz (comptime (size-of (type mir.MirInstr)))]
    (test.assert-true (<= sz 48) "MirInstr must stay <= 48 bytes")
    (test.assert-i64-eq sz 32 "MirInstr packs cleanly into 32 bytes")
    (test.assert-i64-eq
      (mir.mir-instr-size-bytes)
      sz
      "runtime helper matches comptime size-of")))

(test
  x64-mir-register-slots-and-classes
  (test.assert-true (mir.mir-reg-none? mir.mir-reg-none) "reg none")
  (test.assert-i64-eq (mir.mir-reg-hw-num mir.mir-rax) 0 "rax hw 0")
  (test.assert-i64-eq (mir.mir-reg-hw-num mir.mir-r15) 15 "r15 hw 15")
  (test.assert-i64-eq (mir.mir-reg-byte-width mir.mir-r15) 8 "r15 width 8")
  (test.assert-i64-eq (mir.mir-reg-hw-num mir.mir-ah) 4 "ah hw 4")
  (test.assert-i64-eq (mir.mir-reg-hw-num mir.mir-bh) 7 "bh hw 7")
  (test.assert-true (mir.mir-reg-high-byte? mir.mir-ah) "ah is high byte")
  (test.assert-true (mir.mir-reg-high-byte? mir.mir-ch) "ch is high byte")
  (test.assert-true (mir.mir-reg-high-byte? mir.mir-dh) "dh is high byte")
  (test.assert-true (mir.mir-reg-high-byte? mir.mir-bh) "bh is high byte")
  (test.assert-false (mir.mir-reg-high-byte? mir.mir-spl) "spl is low byte")
  (test.assert-i64-eq (mir.mir-reg-hw-num (mir.mir-zmm 31)) 31 "zmm31 hw 31")
  (test.assert-i64-eq
    (mir.mir-reg-byte-width (mir.mir-zmm 16))
    64
    "zmm16 width 64")
  (test.assert-i64-eq (mir.mir-reg-hw-num (mir.mir-k 7)) 7 "k7 hw 7")
  (test.assert-i64-eq (mir.mir-reg-byte-width (mir.mir-k 1)) 0 "k1 width 0")
  (let
    [out (buf.byte-buf-builder-new)]
    (mir_text.mir-render-reg! (&mut out) mir.mir-ah)
    (test.assert-string-eq
      (& (buf.byte-buf-builder-finish-string (& out)))
      "%ah"
      "render %ah"))
  (let
    [out (buf.byte-buf-builder-new)]
    (mir_text.mir-render-reg! (&mut out) (mir.mir-zmm 29))
    (test.assert-string-eq
      (& (buf.byte-buf-builder-finish-string (& out)))
      "%zmm29"
      "render %zmm29"))
  (let
    [out (buf.byte-buf-builder-new)]
    (mir_text.mir-render-reg! (&mut out) (mir.mir-k 5))
    (test.assert-string-eq
      (& (buf.byte-buf-builder-finish-string (& out)))
      "%k5"
      "render %k5")))

(test
  x64-mir-scalar-and-addressing-forms
  (let
    [prog (mir.mir-program-new (Elf))]
    [sec (mir.mir-section-text-default! (&mut prog))]
    [fn-sym (mir.mir-intern-sym! (&mut prog) "scalar_test")]
    [ext-sym (mir.mir-intern-sym! (&mut prog) "ext_fn")]
    [got-sym (mir.mir-intern-sym! (&mut prog) "global_slot")]
    [tls-sym (mir.mir-intern-sym! (&mut prog) "tls_slot")]
    [fn-idx (mir.mir-fn-begin! (&mut prog) fn-sym sec)]
    [blk
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ""
        false)]
    [target-lbl
      (mir.mir-label-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ".L_done"
        false)]
    ;; Inline imm32 stays out of aux pool
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Add)
      (W64)
      42
      mir.mir-rax)
    (test.assert-i64-eq
      (array-ref prog.functions.slots fn-idx).aux.entries.len
      0
      "imm32 should not spill to aux pool")
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    addq $42, %rax" "addq imm32")
      (assert-encodes! (& s) "encode addq imm32"))
    ;; 64-bit immediate spills to aux pool
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (MovAbs)
      (W64)
      9223372036854775807
      mir.mir-r13)
    (test.assert-i64-eq
      (array-ref prog.functions.slots fn-idx).aux.entries.len
      1
      "imm64 should spill once to aux pool")
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    movabsq $9223372036854775807, %r13"
        "movabsq imm64")
      (assert-encodes! (& s) "encode movabsq"))
    ;; High-8 register %ah with movzbl
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Movzx)
      (W8)
      (CondNone)
      mir.mir-ah
      mir.mir-eax)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    movzbl %ah, %eax" "movzbl %ah, %eax")
      (assert-encodes! (& s) "encode movzbl %ah"))
    ;; Sign-extending movslq from memory
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Movsx)
      (W32)
      (CondNone)
      (mir.mir-mem-base mir.mir-rdi 8)
      mir.mir-rax)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    movslq 8(%rdi), %rax" "movslq mem")
      (assert-encodes! (& s) "encode movslq"))
    ;; 32-bit addr32 SIB addressing
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mov)
      (W32)
      (CondNone)
      (mir.mir-mem-sib (mir.mir-gpr32 13) (mir.mir-gpr32 12) 4 12)
      (mir.mir-gpr32 10))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    movl 12(%r13d,%r12d,4), %r10d"
        "addr32 SIB")
      (assert-encodes! (& s) "encode addr32 SIB"))
    ;; Segment prefixes %fs: and %gs: and TLS relocs (@tpoff, @gottpoff, @GOTPCREL, @PLT)
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mov)
      (W64)
      (CondNone)
      (mir.mir-mem-seg-disp (SegFs) 40)
      mir.mir-r11)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    movq %fs:40, %r11" "fs disp load")
      (assert-encodes! (& s) "encode fs disp load"))
    (mir.mir-emit-rm!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mov)
      (W64)
      (PrefixNone)
      mir.mir-r8
      (mir.mir-mem-seg-sym (SegFs) tls-sym (RelocTpoff) 0))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    movq %r8, %fs:tls_slot@tpoff"
        "fs tpoff store")
      (assert-encodes! (& s) "encode fs tpoff"))
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mov)
      (W64)
      (CondNone)
      (mir.mir-mem-rip-sym tls-sym (RelocGotTpoff) 0)
      mir.mir-rax)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    movq tls_slot@gottpoff(%rip), %rax"
        "gottpoff load")
      (assert-encodes! (& s) "encode gottpoff"))
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mov)
      (W64)
      (CondNone)
      (mir.mir-mem-rip-sym got-sym (RelocGotPcRel) 0)
      mir.mir-rdi)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    movq global_slot@GOTPCREL(%rip), %rdi"
        "GOTPCREL load")
      (assert-encodes! (& s) "encode GOTPCREL"))
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mov)
      (W64)
      (CondNone)
      (mir.mir-mem-seg-disp (SegGs) 48)
      mir.mir-rax)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    movq %gs:48, %rax" "gs disp load")
      (assert-encodes! (& s) "encode gs disp load"))
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Lea)
      (W64)
      (CondNone)
      (mir.mir-mem-rip-sym got-sym (RelocImgRel) 0)
      mir.mir-rcx)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    leaq global_slot@imgrel(%rip), %rcx"
      "imgrel modifier")
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Lea)
      (W64)
      (CondNone)
      (mir.mir-mem-rip-sym got-sym (RelocSecRel) 0)
      mir.mir-rdx)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    leaq global_slot@secrel(%rip), %rdx"
      "secrel modifier")
    ;; PLT call, indirect call/jmp, cmov, setcc, lock atomic, rep string, bitops, align
    (mir.mir-emit-branch-sym!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Call)
      (CondNone)
      ext-sym
      (RelocPlt))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    call ext_fn@PLT" "call @PLT")
      (assert-encodes! (& s) "encode call @PLT"))
    (mir.mir-emit-indirect-branch-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Call)
      mir.mir-r12)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    callq *%r12" "indirect call reg")
      (assert-encodes! (& s) "encode callq *%r12"))
    (mir.mir-emit-indirect-branch-mem!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Jmp)
      (mir.mir-mem-base mir.mir-r13 16))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    jmpq *16(%r13)" "indirect jmp mem")
      (assert-encodes! (& s) "encode jmpq *16(%r13)"))
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cmov)
      (W64)
      (CondNe)
      mir.mir-rsi
      mir.mir-rax)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    cmovneq %rsi, %rax" "cmovneq")
      (assert-encodes! (& s) "encode cmovneq"))
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Setcc)
      (W8)
      (CondLe)
      mir.mir-al)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    setle %al" "setle")
      (assert-encodes! (& s) "encode setle"))
    (mir.mir-emit-rm!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cmpxchg)
      (W64)
      (PrefixLock)
      mir.mir-r10
      (mir.mir-mem-base mir.mir-r9 16))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    lock cmpxchgq %r10, 16(%r9)"
        "lock cmpxchgq")
      (assert-encodes! (& s) "encode lock cmpxchgq"))
    (mir.mir-emit-mem!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cmpxchg16b)
      (WNone)
      (CondNone)
      (PrefixLock)
      (mir.mir-mem-base mir.mir-rdi 0))
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    lock cmpxchg16b (%rdi)"
      "lock cmpxchg16b")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Movs)
      (W64)
      (PrefixRep))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    rep movsq" "rep movsq")
      (assert-encodes! (& s) "encode rep movsq"))
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Tzcnt)
      (W64)
      (CondNone)
      mir.mir-rdi
      mir.mir-rax)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    tzcntq %rdi, %rax"
      "tzcntq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Lzcnt)
      (W64)
      (CondNone)
      mir.mir-rdi
      mir.mir-rax)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    lzcntq %rdi, %rax"
      "lzcntq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Popcnt)
      (W64)
      (CondNone)
      mir.mir-rdi
      mir.mir-rax)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    popcntq %rdi, %rax"
      "popcntq")
    (mir.mir-emit-branch-label!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Jcc)
      (CondE)
      target-lbl
      true)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    je .L_done"
      "je label")
    (mir.mir-emit-align!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      4
      144
      7)
    (test.assert-string-eq
      (& (render-last-instr (& prog) fn-idx blk))
      "    .p2align 4, 144, 7"
      "p2align with fill and max")))

(test
  x64-mir-vector-avx512-opmask-and-quad-ops
  (let
    [prog (mir.mir-program-new (Elf))]
    [sec (mir.mir-section-text-default! (&mut prog))]
    [fn-sym (mir.mir-intern-sym! (&mut prog) "vec_test")]
    [fn-idx (mir.mir-fn-begin! (&mut prog) fn-sym sec)]
    [blk
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ""
        false)]
    ;; Scalar SSE2 FP
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Addsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    addsd %xmm1, %xmm0" "addsd")
      (assert-encodes! (& s) "encode addsd"))
    ;; Scalar VEX FP
    (mir.mir-emit-rrr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Vaddsd)
      (WNone)
      (mir.mir-xmm 2)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0)
      0
      false)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    vaddsd %xmm2, %xmm1, %xmm0" "vaddsd")
      (assert-encodes! (& s) "encode vaddsd"))
    ;; AVX-512 zmm16..31 with {%k1}{z}
    (mir.mir-emit-rrr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Vaddps)
      (W512)
      (mir.mir-zmm 18)
      (mir.mir-zmm 17)
      (mir.mir-zmm 16)
      1
      true)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    vaddps %zmm18, %zmm17, %zmm16{%k1}{z}"
        "EVEX vaddps zmm16..18 {%k1}{z}")
      (assert-encodes! (& s) "encode EVEX vaddps"))
    ;; 4-operand vpternlogd with memory + zmm + {%k2}{z}
    (mir.mir-emit-imrr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Vpternlogd)
      (W512)
      202
      (mir.mir-mem-base mir.mir-rax 64)
      (mir.mir-zmm 20)
      (mir.mir-zmm 21)
      2
      true)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    vpternlogd $202, 64(%rax), %zmm20, %zmm21{%k2}{z}"
        "vpternlogd 4-op mem + mask")
      (assert-encodes! (& s) "encode vpternlogd"))
    ;; 4-operand vblendvpd
    (mir.mir-emit-rrrr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Vblendvpd)
      (W256)
      (mir.mir-ymm 3)
      (mir.mir-ymm 2)
      (mir.mir-ymm 1)
      (mir.mir-ymm 0))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    vblendvpd %ymm3, %ymm2, %ymm1, %ymm0"
        "vblendvpd 4-reg")
      (assert-encodes! (& s) "encode vblendvpd"))
    ;; EVEX vgatherqpd with VSIB zmm index and merge opmask {%k3}
    (mir.mir-emit-mr-masked!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Vgatherqpd)
      (W512)
      (mir.mir-mem-sib mir.mir-rdi (mir.mir-zmm 19) 8 0)
      (mir.mir-zmm 24)
      3
      false)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq
        (& s)
        "    vgatherqpd (%rdi,%zmm19,8), %zmm24{%k3}"
        "EVEX vgatherqpd VSIB")
      (assert-encodes! (& s) "encode EVEX vgatherqpd"))
    ;; Opmask instructions kmovw / kandq / kshiftlb
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Kmov)
      (W16)
      (CondNone)
      mir.mir-eax
      (mir.mir-k 1))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    kmovw %eax, %k1" "kmovw")
      (assert-encodes! (& s) "encode kmovw"))
    (mir.mir-emit-rrr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Kand)
      (W64)
      (mir.mir-k 2)
      (mir.mir-k 1)
      (mir.mir-k 3)
      0
      false)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    kandq %k2, %k1, %k3" "kandq")
      (assert-encodes! (& s) "encode kandq"))
    (mir.mir-emit-irr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Kshiftl)
      (W8)
      2
      (mir.mir-k 1)
      (mir.mir-k 2)
      0
      false)
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    kshiftlb $2, %k1, %k2" "kshiftlb")
      (assert-encodes! (& s) "encode kshiftlb"))
    ;; vzeroupper
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Vzeroupper)
      (WNone)
      (PrefixNone))
    (let
      [s (render-last-instr (& prog) fn-idx blk)]
      (test.assert-string-eq (& s) "    vzeroupper" "vzeroupper")
      (assert-encodes! (& s) "encode vzeroupper"))))

(test
  x64-mir-elf-program-dwarf-cfi-data-jt-blob-oracle
  (let
    [prog (mir.mir-program-new (Elf))]
    [text-sec (mir.mir-section-text-default! (&mut prog))]
    [rodata-sec (mir.mir-section-rodata-default! (&mut prog))]
    [comdat-sym (mir.mir-intern-sym! (&mut prog) "helper_comdat")]
    [comdat-sec
      (mir.mir-section-new-full!
        (&mut prog)
        ".text.helper_comdat"
        (SecProgBits)
        (bit-or
          (bit-or mir.mir-shf-alloc mir.mir-shf-execinstr)
          mir.mir-shf-group)
        0
        mir.mir-sym-none
        mir.mir-section-none
        comdat-sym
        (ComdatNone)
        mir.mir-sym-none
        16)]
    [fn-sym (mir.mir-intern-sym! (&mut prog) "mir_add")]
    [file-id (mir.mir-dwarf-add-file! (&mut prog) "demo.tl")]
    [i64-ty (mir.mir-dwarf-add-type! (&mut prog) (cast 0x24 : i32) 8 5 "i64")]
    [pair-ty
      (mir.mir-dwarf-add-type! (&mut prog) (cast 0x13 : i32) 16 0 "Pair")]
    [dfn (mir.mir-dwarf-add-function! (&mut prog) fn-sym file-id "mir_add")]
    [fn-idx (mir.mir-fn-begin! (&mut prog) fn-sym text-sec)]
    [b0
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ""
        false)]
    [b1
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ".L_case1"
        false)]
    [data-sym (mir.mir-intern-sym! (&mut prog) "const_tbl")]
    [jt-sym (mir.mir-intern-sym! (&mut prog) ".L_jt")]
    [case1-sym (mir.mir-intern-sym! (&mut prog) ".L_case1")]
    [blob-def (mir.mir-intern-sym! (&mut prog) "helper_comdat")]
    (mir.mir-dwarf-set-unit! (&mut prog) file-id)
    (mir.mir-dwarf-add-member! (&mut prog) pair-ty i64-ty 0 "x")
    (mir.mir-dwarf-add-member! (&mut prog) pair-ty i64-ty 8 "y")
    (mir.mir-dwarf-add-param! (&mut prog) dfn i64-ty 5 0 (cast 0 : i32) "a")
    (mir.mir-set-sym-binding! (&mut prog) fn-sym (SymGlobal))
    (mir.mir-set-sym-visibility! (&mut prog) fn-sym (VisHidden))
    ;; Populate Wave 2 function metadata fields
    (set!
      (array-ref prog.functions.slots fn-idx).optional-group-id
      (mir.mir-group-id 7))
    (set! (array-ref prog.functions.slots fn-idx).is-cold false)
    (set! (array-ref prog.functions.slots fn-idx).is-crypto true)
    (set! (array-ref prog.functions.slots fn-idx).is-exported true)
    (set! (array-ref prog.functions.slots fn-idx).is-addr-taken true)
    (set! (array-ref prog.functions.slots fn-idx).red-zone-guard true)
    (set! (array-ref prog.functions.slots fn-idx).frame-size 32)
    (set! (array-ref prog.functions.slots fn-idx).outgoing-space 16)
    (set! (array-ref prog.functions.slots fn-idx).var-slot-lo -32)
    (set! (array-ref prog.functions.slots fn-idx).var-slot-hi -8)
    (set!
      (array-ref prog.functions.slots fn-idx).ipra-gp-clobber
      (cast 0x00c1 : u16))
    (set!
      (array-ref prog.functions.slots fn-idx).ipra-xmm-clobber
      (cast 0x0003 : u32))
    (set! (array-ref prog.functions.slots fn-idx).ipra-fail-closed false)
    ;; CFI + DWARF home + source loc + body
    (mir.mir-fn-add-cfi!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 0 : i32)
      (CfiStartProc)
      mir.mir-reg-none
      0)
    (mir.mir-fn-add-source-loc!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 0 : i32)
      file-id
      (cast 10 : i32)
      (cast 3 : i32))
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Push)
      (W64)
      (CondNone)
      mir.mir-rbp)
    (mir.mir-fn-add-cfi!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 1 : i32)
      (CfiDefCfaOffset)
      mir.mir-reg-none
      16)
    (mir.mir-fn-add-cfi!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 1 : i32)
      (CfiOffset)
      mir.mir-rbp
      -16)
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Mov)
      (W64)
      (CondNone)
      mir.mir-rsp
      mir.mir-rbp)
    (mir.mir-fn-add-cfi!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 2 : i32)
      (CfiDefCfaRegister)
      mir.mir-rbp
      0)
    (mir.mir-fn-add-dwarf-home!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 2 : i32))
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Add)
      (W64)
      (CondNone)
      mir.mir-rsi
      mir.mir-rdi)
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      b1
      (Mov)
      (W64)
      (CondNone)
      mir.mir-rdi
      mir.mir-rax)
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      b1
      (Leave)
      (WNone)
      (PrefixNone))
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      b1
      (Ret)
      (WNone)
      (PrefixNone))
    (mir.mir-fn-add-cfi!
      (&mut (array-ref prog.functions.slots fn-idx))
      b1
      (cast 3 : i32)
      (CfiEndProc)
      mir.mir-reg-none
      0)
    ;; Static data object (raw bytes, zero, align, sym-addr, sym-diff)
    (let
      [didx
        (mir.mir-data-new! (&mut prog) data-sym rodata-sec 8 mir.mir-group-none)]
      (mir.mir-data-push-string! (&mut prog) didx "hi" true)
      (mir.mir-data-push-zero! (&mut prog) didx 5)
      (mir.mir-data-push-align! (&mut prog) didx 8)
      (mir.mir-data-push-sym-addr! (&mut prog) didx fn-sym 0 8)
      (mir.mir-data-push-sym-diff! (&mut prog) didx case1-sym fn-sym 0 4))
    ;; Jump table (Rel32)
    (let
      [jidx
        (mir.mir-jump-table-new!
          (&mut prog)
          jt-sym
          jt-sym
          rodata-sec
          (JtRel32)
          4
          mir.mir-group-none)]
      (mir.mir-jump-table-push-target! (&mut prog) jidx case1-sym))
    ;; Raw asm blob in ELF COMDAT group
    (let
      [bidx
        (mir.mir-raw-blob-new!
          (&mut prog)
          "comdat_helper"
          comdat-sec
          (mir.mir-group-id 2)
          (cast 0x0001 : u16)
          (cast 0 : u32)
          false
          "    .globl helper_comdat\nhelper_comdat:\n    xorl %eax, %eax\n    ret\n")]
      (mir.mir-raw-blob-add-def! (&mut prog) bidx blob-def))
    ;; Render and verify text + full ELF assembly oracle!
    (let
      [rendered (mir_text.mir-render-program (& prog))]
      (assert-contains! (& rendered) ".file 1 \"demo.tl\"" "dwarf .file")
      (assert-contains! (& rendered) ".tl_dwarf_unit 1" "dwarf unit")
      (assert-contains!
        (& rendered)
        ".tl_dwarf_type 19, 16, 0, \"Pair\""
        "dwarf struct")
      (assert-contains!
        (& rendered)
        ".tl_dwarf_member 0, 8, \"y\""
        "dwarf member")
      (assert-contains!
        (& rendered)
        ".tl_dwarf_function 1, \"mir_add\""
        "dwarf fn")
      (assert-contains!
        (& rendered)
        ".tl_dwarf_parameter 0, 5, 0, 0, \"a\""
        "dwarf param")
      (assert-contains! (& rendered) ".tl_dwarf_home" "dwarf home")
      (assert-contains! (& rendered) ".cfi_def_cfa_register %rbp" "cfi reg")
      (assert-contains! (& rendered) ".long .L_case1 - .L_jt" "jt rel32")
      (assert-contains!
        (& rendered)
        ".section .text.helper_comdat,\"axG\",@progbits,helper_comdat,comdat"
        "ELF COMDAT group section")
      (match (asm_elf.assemble-linux-x64 (& rendered))
        [(Ok obj)
          (test.assert-true
            (> (string.string-length (& obj)) 64)
            "ELF assembled")]
        [(Err err) (test.assert-true false err)]))))

(test
  x64-mir-coff-seh-codeview-abort-and-comdat-oracle
  (let
    [prog (mir.mir-program-new (Coff))]
    [text-sec (mir.mir-section-text-default! (&mut prog))]
    [rdata-sec (mir.mir-section-rodata-default! (&mut prog))]
    [comdat-sym (mir.mir-intern-sym! (&mut prog) "coff_fn")]
    [comdat-sec
      (mir.mir-section-new-full!
        (&mut prog)
        ".text$mn"
        (SecProgBits)
        (bit-or mir.mir-shf-alloc mir.mir-shf-execinstr)
        0
        mir.mir-sym-none
        mir.mir-section-none
        mir.mir-sym-none
        (ComdatOneOnly)
        comdat-sym
        16)]
    [fn-sym (mir.mir-intern-sym! (&mut prog) "coff_entry")]
    [end-sym (mir.mir-intern-sym! (&mut prog) ".L_coff_end")]
    [rva-obj-sym (mir.mir-intern-sym! (&mut prog) "rva_tbl")]
    [cv-file (mir.mir-cv-add-file! (&mut prog) "win.tl")]
    [cv-fn (mir.mir-cv-add-func! (&mut prog))]
    [fn-idx (mir.mir-fn-begin! (&mut prog) fn-sym text-sec)]
    [b0
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ""
        false)]
    [end-lbl
      (mir.mir-label-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ".L_coff_end"
        false)]
    (mir.mir-set-sym-binding! (&mut prog) fn-sym (SymGlobal))
    (set! (array-ref prog.functions.slots fn-idx).cv-func-id cv-fn)
    ;; SEH unwind sequence + CodeView locations
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 0 : i32)
      (SehProc)
      fn-sym
      mir.mir-reg-none
      0)
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Push)
      (W64)
      (CondNone)
      mir.mir-rbp)
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 1 : i32)
      (SehPushReg)
      mir.mir-sym-none
      mir.mir-rbp
      0)
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Sub)
      (W64)
      48
      mir.mir-rsp)
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 2 : i32)
      (SehStackAlloc)
      mir.mir-sym-none
      mir.mir-reg-none
      48)
    (mir.mir-emit-rm!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Movaps)
      (W128)
      (PrefixNone)
      (mir.mir-xmm 6)
      (mir.mir-mem-base mir.mir-rsp 16))
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 3 : i32)
      (SehSaveXmm)
      mir.mir-sym-none
      (mir.mir-xmm 6)
      16)
    (mir.mir-emit-mr!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Lea)
      (W64)
      (CondNone)
      (mir.mir-mem-base mir.mir-rsp 32)
      mir.mir-rbp)
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 4 : i32)
      (SehSetFrame)
      mir.mir-sym-none
      mir.mir-rbp
      32)
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 4 : i32)
      (SehEndPrologue)
      mir.mir-sym-none
      mir.mir-reg-none
      0)
    (mir.mir-cv-add-loc!
      (&mut prog)
      cv-fn
      b0
      (cast 4 : i32)
      cv-file
      (cast 12 : i32)
      (cast 4 : i32))
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Add)
      (W64)
      48
      mir.mir-rsp)
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Pop)
      (W64)
      (CondNone)
      mir.mir-rbp)
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Ret)
      (WNone)
      (PrefixNone))
    (mir.mir-emit-label!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      end-lbl)
    (mir.mir-fn-add-seh!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 8 : i32)
      (SehEndProc)
      mir.mir-sym-none
      mir.mir-reg-none
      0)
    (mir.mir-cv-add-linetable! (&mut prog) cv-fn fn-sym end-sym)
    ;; Data object with COFF .rva
    (let
      [didx
        (mir.mir-data-new!
          (&mut prog)
          rva-obj-sym
          rdata-sec
          4
          mir.mir-group-none)]
      (mir.mir-data-push-rva! (&mut prog) didx fn-sym 0))
    ;; Second function in COFF COMDAT one_only section
    (let
      [fn2 (mir.mir-fn-begin! (&mut prog) comdat-sym comdat-sec)]
      [b2
        (mir.mir-block-new!
          (&mut (array-ref prog.functions.slots fn2))
          ""
          false)]
      (mir.mir-emit-nullary!
        (&mut (array-ref prog.functions.slots fn2))
        b2
        (Ret)
        (WNone)
        (PrefixNone)))
    (let
      [rendered (mir_text.mir-render-program (& prog))]
      (assert-contains! (& rendered) ".seh_proc coff_entry" "seh proc")
      (assert-contains! (& rendered) ".seh_savexmm %xmm6, 16" "seh savexmm")
      (assert-contains! (& rendered) ".seh_setframe %rbp, 32" "seh setframe")
      (assert-contains! (& rendered) ".seh_endprologue" "seh endprologue")
      (assert-contains! (& rendered) ".cv_file 1 \"win.tl\"" "cv file")
      (assert-contains! (& rendered) ".cv_loc 0 1 12 4" "cv loc")
      (assert-contains!
        (& rendered)
        ".cv_linetable 0, coff_entry, .L_coff_end"
        "cv linetable")
      (assert-contains! (& rendered) ".rva coff_entry" "coff rva")
      (assert-contains!
        (& rendered)
        ".section .text$mn,\"xr\",one_only,coff_fn"
        "coff comdat")
      (match (asm_coff.assemble-windows-x64 (& rendered))
        [(Ok obj)
          (test.assert-true
            (> (string.string-length (& obj)) 64)
            "COFF assembled")]
        [(Err err) (test.assert-true false err)]))))

(test
  x64-mir-abort-row-and-jump-table-variants
  (let
    [prog (mir.mir-program-new (Elf))]
    [text-sec (mir.mir-section-text-default! (&mut prog))]
    [ro-sec (mir.mir-section-rodata-default! (&mut prog))]
    [fn-sym (mir.mir-intern-sym! (&mut prog) "checked_fn")]
    [pc-sym (mir.mir-intern-sym! (&mut prog) ".L_oob_pc")]
    [path-sym (mir.mir-intern-sym! (&mut prog) ".L_path_0")]
    [kind-sym (mir.mir-intern-sym! (&mut prog) "tl_oob_abort_at")]
    [fn-idx (mir.mir-fn-begin! (&mut prog) fn-sym text-sec)]
    [b0
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ""
        false)]
    [jt16-sym (mir.mir-intern-sym! (&mut prog) ".L_jt16")]
    [jt32-abs-sym (mir.mir-intern-sym! (&mut prog) ".L_jt_abs")]
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (Ud2)
      (WNone)
      (PrefixNone))
    (mir.mir-fn-add-abort-row!
      (&mut (array-ref prog.functions.slots fn-idx))
      b0
      (cast 1 : i32)
      fn-sym
      pc-sym
      path-sym
      "src/app.tl"
      4097
      kind-sym)
    (let
      [j16
        (mir.mir-jump-table-new!
          (&mut prog)
          jt16-sym
          jt16-sym
          ro-sec
          (JtRel16)
          2
          mir.mir-group-none)]
      [jabs
        (mir.mir-jump-table-new!
          (&mut prog)
          jt32-abs-sym
          mir.mir-sym-none
          ro-sec
          (JtAbs32)
          4
          mir.mir-group-none)]
      (mir.mir-jump-table-push-target! (&mut prog) j16 fn-sym)
      (mir.mir-jump-table-push-target! (&mut prog) jabs fn-sym))
    (let
      [rendered (mir_text.mir-render-program (& prog))]
      (assert-contains!
        (& rendered)
        "    .tl_abort_row checked_fn, .L_oob_pc, .L_path_0, \"src/app.tl\", 4097, tl_oob_abort_at"
        "abort row rendered")
      (assert-contains!
        (& rendered)
        "    .short checked_fn - .L_jt16"
        "jt rel16")
      (assert-contains! (& rendered) "    .long checked_fn" "jt abs32"))))

(test
  x64-mir-independent-multi-arena-construction
  ;; Build two programs in independent arenas with no shared global state.
  ;; Destroying arena-a must never perturb arena-b or its rendered text.
  (let
    [arena-a (arena.make)]
    [arena-b (arena.make)]
    [out-a
      (with-escape
        arena-a
        (let
          [p (mir.mir-program-new (Elf))]
          [s (mir.mir-section-text-default! (&mut p))]
          [sym (mir.mir-intern-sym! (&mut p) "fn_alpha")]
          [fi (mir.mir-fn-begin! (&mut p) sym s)]
          [b
            (mir.mir-block-new!
              (&mut (array-ref p.functions.slots fi))
              ""
              false)]
          (mir.mir-emit-ir!
            (&mut (array-ref p.functions.slots fi))
            b
            (Mov)
            (W32)
            7
            mir.mir-eax)
          (mir.mir-emit-nullary!
            (&mut (array-ref p.functions.slots fi))
            b
            (Ret)
            (WNone)
            (PrefixNone))
          (mir_text.mir-render-program (& p))))]
    (arena.destroy-safe! arena-a)
    (let
      [out-b
        (with-escape
          arena-b
          (let
            [p (mir.mir-program-new (Elf))]
            [s (mir.mir-section-text-default! (&mut p))]
            [sym (mir.mir-intern-sym! (&mut p) "fn_beta")]
            [fi (mir.mir-fn-begin! (&mut p) sym s)]
            [b
              (mir.mir-block-new!
                (&mut (array-ref p.functions.slots fi))
                ""
                false)]
            (mir.mir-emit-ir!
              (&mut (array-ref p.functions.slots fi))
              b
              (Mov)
              (W32)
              9
              mir.mir-eax)
            (mir.mir-emit-nullary!
              (&mut (array-ref p.functions.slots fi))
              b
              (Ret)
              (WNone)
              (PrefixNone))
            (mir_text.mir-render-program (& p))))]
      (arena.destroy-safe! arena-b)
      (assert-contains! (& out-a) "fn_alpha:" "arena A function")
      (assert-contains! (& out-a) "movl $7, %eax" "arena A body")
      (test.assert-false
        (string.contains (& out-a) "fn_beta")
        "arena A isolated")
      (assert-contains! (& out-b) "fn_beta:" "arena B function")
      (assert-contains! (& out-b) "movl $9, %eax" "arena B body")
      (test.assert-false
        (string.contains (& out-b) "fn_alpha")
        "arena B isolated"))))

(test
  x64-mir-full-opcode-families-and-section-attributes
  (let
    [prog (mir.mir-program-new (Elf))]
    [text-sec (mir.mir-section-text-default! (&mut prog))]
    [fn-sym (mir.mir-intern-sym! (&mut prog) "families_fn")]
    [str-sec
      (mir.mir-section-new-full!
        (&mut prog)
        ".rodata.str1.1"
        (SecProgBits)
        (bit-or
          (bit-or mir.mir-shf-alloc mir.mir-shf-merge)
          mir.mir-shf-strings)
        1
        mir.mir-sym-none
        mir.mir-section-none
        mir.mir-sym-none
        (ComdatNone)
        mir.mir-sym-none
        1)]
    [link-sec
      (mir.mir-section-new-full!
        (&mut prog)
        "tl_abort_sites"
        (SecProgBits)
        (bit-or mir.mir-shf-alloc mir.mir-shf-link-order)
        0
        fn-sym
        mir.mir-section-none
        mir.mir-sym-none
        (ComdatNone)
        mir.mir-sym-none
        4)]
    [tls-sec
      (mir.mir-section-new!
        (&mut prog)
        ".tbss"
        (SecNoBits)
        (bit-or (bit-or mir.mir-shf-alloc mir.mir-shf-write) mir.mir-shf-tls)
        8)]
    [fn-idx (mir.mir-fn-begin! (&mut prog) fn-sym text-sec)]
    [blk
      (mir.mir-block-new!
        (&mut (array-ref prog.functions.slots fn-idx))
        ""
        false)]
    [raw-sym (mir.mir-intern-sym! (&mut prog) "raw_bytes_obj")]
    [link-sym (mir.mir-intern-sym! (&mut prog) "link_order_obj")]
    [tls-obj-sym (mir.mir-intern-sym! (&mut prog) "tls_zero_obj")]
    ;; Mul/Imul(1,2,3-op)/Div/Idiv/Cbw..Cqto/Xchg/Xadd/Shift/Rotate/Bitops/System/FP
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mul)
      (W64)
      (CondNone)
      mir.mir-rcx)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "mulq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Imul)
      (W64)
      (CondNone)
      mir.mir-rsi
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "imulq 2-op")
    (mir.mir-emit-imr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Imul)
      (W64)
      3
      (mir.mir-mem-base mir.mir-rbp 16)
      mir.mir-r10
      0
      false)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "imulq 3-op")
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Div)
      (W64)
      (CondNone)
      mir.mir-rcx)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "divq")
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Idiv)
      (W64)
      (CondNone)
      mir.mir-rcx)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "idivq")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cbw)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cbw")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cwde)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cwde")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cdqe)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cdqe")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cwd)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cwd")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cdq)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cdq")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cqto)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cqto")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Xchg)
      (W64)
      (CondNone)
      mir.mir-r12
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "xchgq")
    (mir.mir-emit-rm!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Xadd)
      (W64)
      (PrefixLock)
      mir.mir-rax
      (mir.mir-mem-base mir.mir-r12 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "lock xaddq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Shr)
      (W64)
      (CondNone)
      mir.mir-cl
      mir.mir-r10)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "shrq %cl")
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Rol)
      (W64)
      5
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "rolq")
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Ror)
      (W64)
      5
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "rorq")
    (mir.mir-emit-ir!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Bts)
      (W64)
      9
      mir.mir-r10)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "btsq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Bsf)
      (W64)
      (CondNone)
      mir.mir-rdi
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "bsfq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Bsr)
      (W64)
      (CondNone)
      mir.mir-rdi
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "bsrq")
    (mir.mir-emit-reg!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Bswap)
      (W64)
      (CondNone)
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "bswapq")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Pause)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "pause")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cld)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cld")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Std)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "std")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Stos)
      (W64)
      (PrefixRep))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "rep stosq")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Scas)
      (W8)
      (PrefixRepne))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "repne scasb")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Syscall)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "syscall")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cpuid)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cpuid")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Xgetbv)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "xgetbv")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Rdtsc)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "rdtsc")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Rdtscp)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "rdtscp")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mfence)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "mfence")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Lfence)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "lfence")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Sfence)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "sfence")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Int3)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "int3")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Hlt)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "hlt")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Endbr64)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "endbr64")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Nop)
      (WNone)
      (PrefixNone))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "nop")
    ;; Scalar SSE2 FP + converts
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Movss)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "movss")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Subsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "subsd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Mulsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "mulsd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Divsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "divsd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Sqrtsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "sqrtsd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Minsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "minsd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Maxsd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "maxsd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Ucomisd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "ucomisd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Xorpd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 0)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "xorpd")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cvtsi2sd)
      (W64)
      (CondNone)
      mir.mir-rax
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cvtsi2sdq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cvttsd2si)
      (W64)
      (CondNone)
      (mir.mir-xmm 0)
      mir.mir-rax)
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cvttsd2siq")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cvtsd2ss)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cvtsd2ss")
    (mir.mir-emit-rr!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Cvtss2sd)
      (WNone)
      (CondNone)
      (mir.mir-xmm 1)
      (mir.mir-xmm 0))
    (assert-encodes! (& (render-last-instr (& prog) fn-idx blk)) "cvtss2sd")
    (mir.mir-emit-nullary!
      (&mut (array-ref prog.functions.slots fn-idx))
      blk
      (Ret)
      (WNone)
      (PrefixNone))
    ;; Raw byte slice + ELF section attributes (merge/strings/entsize, link-order, TLS nobits)
    (let
      [payload : (Array u8 4)
        (array (cast 65 : u8) (cast 66 : u8) (cast 67 : u8) (cast 0 : u8))]
      [d0 (mir.mir-data-new! (&mut prog) raw-sym str-sec 1 mir.mir-group-none)]
      [d1
        (mir.mir-data-new! (&mut prog) link-sym link-sec 4 mir.mir-group-none)]
      [d2
        (mir.mir-data-new! (&mut prog) tls-obj-sym tls-sec 8 mir.mir-group-none)]
      (mir.mir-data-push-bytes! (&mut prog) d0 (& payload))
      (mir.mir-data-push-zero! (&mut prog) d1 4)
      (mir.mir-data-push-zero! (&mut prog) d2 16))
    (let
      [rendered (mir_text.mir-render-program (& prog))]
      (assert-contains!
        (& rendered)
        ".section .rodata.str1.1,\"aMS\",@progbits,1"
        "ELF merge strings entsize")
      (assert-contains!
        (& rendered)
        ".section tl_abort_sites,\"ao\",@progbits,families_fn"
        "ELF link-order")
      (assert-contains!
        (& rendered)
        ".section .tbss,\"awT\",@nobits"
        "ELF TLS nobits")
      (assert-contains! (& rendered) "    .byte 65, 66, 67, 0" "raw byte slice")
      (match (asm_elf.assemble-linux-x64 (& rendered))
        [(Ok obj)
          (test.assert-true
            (> (string.string-length (& obj)) 64)
            "full family ELF assembled")]
        [(Err err) (test.assert-true false err)]))))