;; Fixed instruction bytes verified with GNU as --64 and objdump -drw.
;; The fixup tests leave symbol resolution to the caller.
(import compiler_x64_encode as x64)
(import compiler_x64_encode_bytes as enc)
(import compiler_x64_encode_operands as op)
(import stdlib.arena)
(import stdlib.byte_buf_core)
(import stdlib.string)
(import stdlib.test)

(define (assert-bytes!
  [out : (& byte_buf_core.ByteBufBuilder)]
  [hex : (& str)]
  [message : String]) : unit
  (test.assert-i64-eq
    (* 2 out.len)
    (string.string-length hex)
    (string.copy message))
  (let
    [i : i64 0]
    (while (< i out.len)
      (let
        [at (* i 2)]
        [digits "0123456789abcdef"]
        [hi
          (string.index-of-byte
            (& digits)
            0
            (cast (string.string-ref hex at) : u8))]
        [lo
          (string.index-of-byte
            (& digits)
            0
            (cast (string.string-ref hex (+ at 1)) : u8))]
        (test.assert-i64-eq
          (cast (array-ref out.slots i) : i64)
          (+ (* hi 16) lo)
          (string.copy message)))
      (+= i 1))))

(define (encode!
  [out : (&mut byte_buf_core.ByteBufBuilder)]
  [line : (& line str)]
  [selection : enc.X64BranchWidth]) : enc.X64EncodeResult
  (let
    [scratch (arena.make)]
    [result (x64.x64-encode-instruction! out line selection scratch)]
    (arena.destroy-safe! scratch)
    result))

(define (golden! [line : String] [hex : String]) : unit
  (let
    [out (byte_buf_core.byte-buf-builder-new)]
    (match (encode! (&mut out) (& line) (Near))
      [(Err message) (test.assert-true false message)]
      [(Ok encoded)
        (test.assert-i64-eq encoded.fixup-count 0 (string.copy line))
        (assert-bytes! (& out) (& hex) line)])))

(test
  x64-final-text-register-widths-and-addressing
  (golden! "movl %r15d, %r8d" "4589f8")
  (golden! "movq %r8, %r15" "4d89c7")
  (golden! "movabsq $0x8000000000000000, %r13" "49bd0000000000000080")
  (golden! "movq $2147483648, %r13" "49bd0000008000000000")
  (golden! "movq $-2147483648, (%r12)" "49c7042400000080")
  (golden! "movzbl %ah, %eax" "0fb6c4")
  (golden! "movb %sil, %al" "4088f0")
  (golden! "movb %ah, (%rbp)" "886500")
  (golden! "movb %al, 0(%r13)" "41884500")
  (golden! "movq %fs:0x28, %r11" "644c8b1c2528000000")
  (golden! "movl 12(%r13d,%r12d,4), %r10d" "67478b54a50c")
  (golden! "leaq (,%r12,8), %r11" "4e8d1ce500000000")
  (golden! "sub $80, %rsp" "4883ec50")
  (golden! "cmpw $65535, %cx" "6683f9ff"))

(test
  x64-final-text-group-immediate-boundaries
  (golden! "cmpw $65408, %cx" "6683f980")
  (golden! "cmpw $65407, %cx" "6681f97fff")
  (golden! "cmpw $128, %cx" "6681f98000")
  (golden! "cmpw $127, %cx" "6683f97f")
  (golden! "cmpl $4294967295, %r10d" "4183faff")
  (golden! "movq $-1, 216(%rsp)" "48c78424d8000000ffffffff")
  (golden! "lock cmpxchgl %edx, (%rdi)" "f00fb117")
  (golden! "lock xaddl %eax, (%rdi)" "f00fc107")
  (golden! "lock cmpxchgq %r10, 16(%r9)" "f04d0fb15110")
  (golden! "lock xaddq %rax, (%r12)" "f0490fc10424"))

(test
  x64-final-text-integer-instructions-and-prefixes
  (golden! "rep movsb" "f3a4")
  (golden! "rep movsq" "f348a5")
  (golden! "rep stosq" "f348ab")
  (golden! "repne scasb" "f2ae")
  (golden! "btsq $9, %r10" "490fbaea09")
  (golden! "xchgq %r12, %rax" "4994")
  (golden! "imulq $3, 16(%rbp), %r10" "4c6b551003")
  (golden! "shrq %cl, %r10" "49d3ea")
  (golden! "callq *%r12" "41ffd4")
  (golden! "jmpq *16(%r13)" "41ff6510")
  (golden! "setae %r10b" "410f93c2")
  (golden! "cmovgq %r8, %r10" "4d0f4fd0")
  (golden! "movq %xmm0, -40(%rbp)" "660fd645d8"))

(test
  x64-final-text-sse-operand-fields
  (golden! "movq %xmm9, %r10" "664d0f7eca")
  (golden! "cvtsi2sdq (%rax), %xmm10" "f24c0f2a10")
  (golden! "movdqu (%r12), %xmm9" "f3450f6f0c24")
  (golden! "ucomisd 8(%rsp), %xmm2" "660f2e542408")
  (golden! "psrldq $3, %xmm9" "66410f73d903")
  (golden! "punpcklbw %xmm8, %xmm9" "66450f60c8")
  (golden! "vpxor %ymm8, %ymm9, %ymm10" "c44135efd0"))

(test
  x64-final-text-vex-operand-fields
  (golden! "vpsrlq $31, %ymm8, %ymm10" "c4c12d73d01f")
  (golden! "vpermq $3, %ymm10, %ymm13" "c443fd00ea03")
  (golden! "vextracti128 $1, %ymm6, %xmm2" "c4e37d39f201")
  (golden! "vblendvpd %ymm15, %ymm12, %ymm3, %ymm10" "c443654bd4f0")
  (golden! "vpgatherqd %xmm10, 32(%r13,%ymm14,4), %xmm11" "c4022d915cb520")
  (golden! "vpmaskmovq %ymm9, %ymm13, 0(%r10)" "c442958e0a")
  (golden! "kmovw %r10d, %k7" "c4c17892fa")
  (golden! "kmovq %k2, %r12" "c461fb93e2")
  (golden! "kshiftlw $8, %k7, %k6" "c4e3f932f708")
  (golden! "vpcmpuq $6, %zmm30, %zmm24, %k7" "6293bd401efe06"))

(test
  x64-final-text-evex-and-vsib-operand-fields
  (golden! "vmovdqu8 %zmm7, (%r12){%k2}" "62d17f4a7f3c24")
  (golden! "vmovdqu64 64(%r12), %zmm17{%k7}{z}" "62c1fecf6f4c2401")
  (golden! "vmovdqu64 32(%r12), %zmm17{%k7}{z}" "62c1fecf6f8c2420000000")
  (golden! "vpxord %zmm17, %zmm20, %zmm31" "62215d40eff9")
  (golden! "vgatherqps 64(%r13,%zmm22,4), %ymm11{%k1}" "62527d41935cb510")
  (golden! "vextracti64x4 $1, %zmm26, %ymm19" "6223fd483bd301")
  (golden! "vzeroupper" "c5f877"))

(define (assert-fixup!
  [fixup : (& enc.X64Fixup)]
  [field : i64]
  [width : i64]
  [end : i64]
  [expression : String]) : unit
  (test.assert-i64-eq fixup.field-offset field "fixup byte offset")
  (test.assert-i64-eq fixup.width width "fixup field width")
  (test.assert-i64-eq
    fixup.instruction-end
    end
    "offset after the entire instruction")
  (test.assert-string-eq (& fixup.expression) (& expression) "fixup expression"))

(test
  x64-final-text-two-relocations-and-caller-relative-offsets
  (let
    [out (byte_buf_core.byte-buf-builder-new)]
    (byte_buf_core.byte-buf-builder-push (&mut out) 0x90)
    (match (encode! (&mut out) "movq $item-4, table+8(%rip)" (Near))
      [(Err message) (test.assert-true false message)]
      [(Ok encoded)
        (test.assert-i64-eq
          encoded.fixup-count
          2
          "RIP displacement followed by immediate")
        (assert-bytes! (& out) "9048c7050000000000000000" "appended bytes")
        (assert-fixup! (& (array-ref encoded.fixups 0)) 4 4 12 "table+8")
        (assert-fixup! (& (array-ref encoded.fixups 1)) 8 4 12 "item-4")
        (test.assert-true
          (match (array-ref encoded.fixups 0).intent
            [(PcRelative) true]
            [_ false])
          "RIP displacement relocation")
        (test.assert-true
          (match (array-ref encoded.fixups 1).intent
            [(SignedAbsolute) true]
            [_ false])
          "sign-extended immediate relocation")])))

(test
  x64-final-text-tls-displacement-and-full-width-absolute-fixups
  (let
    [out (byte_buf_core.byte-buf-builder-new)]
    (match (encode! (&mut out) "movq %fs:slot@TPOFF, %r9" (Near))
      [(Err message) (test.assert-true false message)]
      [(Ok encoded)
        (test.assert-i64-eq encoded.fixup-count 1 "TLS displacement")
        (assert-fixup! (& (array-ref encoded.fixups 0)) 5 4 9 "slot@TPOFF")])
    (match (encode! (&mut out) "movabsq $pointer, %r15" (Near))
      [(Err message) (test.assert-true false message)]
      [(Ok encoded)
        (test.assert-i64-eq encoded.fixup-count 1 "symbol address")
        (assert-fixup! (& (array-ref encoded.fixups 0)) 11 8 19 "pointer")
        (test.assert-true
          (match (array-ref encoded.fixups 0).intent
            [(Absolute) true]
            [_ false])
          "full-width immediate relocation")])
    (assert-bytes!
      (& out)
      "644c8b0c250000000049bf0000000000000000"
      "TLS and movabs bytes")))

(define (branch-golden!
  [line : String]
  [selection : enc.X64BranchWidth]
  [hex : String]
  [offset : i64]
  [width : i64]
  [end : i64]
  [expression : String]) : unit
  (let
    [out (byte_buf_core.byte-buf-builder-new)]
    (match (encode! (&mut out) (& line) selection)
      [(Err message) (test.assert-true false message)]
      [(Ok encoded)
        (assert-bytes! (& out) (& hex) line)
        (test.assert-i64-eq encoded.fixup-count 1 "one branch target")
        (assert-fixup!
          (& (array-ref encoded.fixups 0))
          offset
          width
          end
          expression)
        (test.assert-true
          (match (array-ref encoded.fixups 0).intent
            [(BranchRelative) true]
            [_ false])
          "direct branch relocation")])))

(test
  x64-final-text-short-near-and-plt-branches
  (branch-golden! "jne .Lnext" (Short) "7500" 1 1 2 ".Lnext")
  (branch-golden! "jne .Lnext" (Near) "0f8500000000" 2 4 6 ".Lnext")
  (branch-golden! "jmp 1b" (Short) "eb00" 1 1 2 "1b")
  (branch-golden! "jmp 1f" (Near) "e900000000" 1 4 5 "1f")
  (branch-golden! "call memcpy@PLT" (Short) "e800000000" 1 4 5 "memcpy@PLT"))

(define (reject! [line : String]) : unit
  (let
    [out (byte_buf_core.byte-buf-builder-new)]
    (byte_buf_core.byte-buf-builder-push (&mut out) 0x90)
    (match (encode! (&mut out) (& line) (Near))
      [(Ok _) (test.assert-true false line)]
      [(Err _) (assert-bytes! (& out) "90" line)])))

(test
  x64-final-text-diagnoses-unsupported-forms-without-modifying-the-sink
  (reject! "madeup %rax")
  (reject! "movq 4(%r10, %r12, 3), %rax")
  (reject! "movq 4(%r10, %r12, 4, 8), %rax")
  (reject! "movq (%r10),")
  (reject! "movq %rax, (%rax")
  (reject! "movb %ah, %sil")
  (reject! "movzbq %ah, %rax")
  (reject! "cmpw $65536, %cx")
  (reject! "cmpq $4294967295, %r10")
  (reject! "lock cmpq $0, (%rax)")
  (reject! "lock cmpxchgq %r10, %r11")
  (reject! "vpxor %ymm8, %xmm9, %ymm10")
  (reject! "vpxor %ymm8, %ymm9, %ymm10{%k7}")
  (reject! "vmovdqu8 %zmm7, (%r12){%k2}{z}")
  (reject! "vgatherqps (%r13,%zmm22,4), %ymm11")
  (reject! "tzcntb %bl, %al")
  (reject! "lock tzcntq (%rdi), %rax"))

(test
  x64-final-text-bitcount-and-unsuffixed-rotates
  (golden! "tzcntw %bx, %ax" "66f30fbcc3")
  (golden! "tzcntw %fs:(%edi), %ax" "646766f30fbc07")
  (golden! "tzcntl (%r12), %r9d" "f3450fbc0c24")
  (golden! "tzcntq 16(%r13), %r14" "f34d0fbc7510")
  (golden! "lzcntw (%rdi), %r8w" "66f3440fbd07")
  (golden! "lzcntl %ebx, %eax" "f30fbdc3")
  (golden! "lzcntq %rbx, %rax" "f3480fbdc3")
  (golden! "popcntw %bx, %ax" "66f30fb8c3")
  (golden! "popcntl (%r12), %r9d" "f3450fb80c24")
  (golden! "popcntq 16(%r13), %r14" "f34d0fb87510")
  (golden! "rol $3, %rax" "48c1c003")
  (golden! "rol %cl, %r9" "49d3c1")
  (golden! "rcl $2, %rbx" "48c1d302")
  (golden! "ror $5, %r10" "49c1ca05")
  (golden! "vaddss %xmm1, %xmm2, %xmm0" "c5ea58c1")
  (golden! "vaddsd (%rdi), %xmm2, %xmm0" "c5eb5807")
  (golden! "movq %gs:0x28, %rax" "65488b042528000000")
  (golden! "endbr64" "f30f1efa")
  (golden! "rdtscp" "0f01f9")
  (golden! "pause" "f390")
  (golden! "mfence" "0faef0")
  (golden! "lfence" "0faee8")
  (golden! "sfence" "0faef8"))

(define (assert-operands-match-text!
  [line : String]
  [prefix : i64]
  [mnemonic : (& str)]
  [branch-width : enc.X64BranchWidth]
  [count : i64]
  [ops : (& (Array op.Operand 4))]) : unit
  (let
    [text-out (byte_buf_core.byte-buf-builder-new)]
    [direct (x64.x64-encode-operands! prefix mnemonic branch-width count ops)]
    (test.assert-true direct.valid (string.copy (& line)))
    (match (encode! (&mut text-out) (& line) branch-width)
      [(Err msg) (test.assert-true false msg)]
      [(Ok text-enc)
        (test.assert-i64-eq direct.length text-out.len (string.copy (& line)))
        (let
          [i : i64 0]
          (while (< i direct.length)
            (test.assert-i64-eq
              (cast (array-ref direct.bytes i) : i64)
              (cast (array-ref text-out.slots i) : i64)
              (string.copy (& line)))
            (+= i 1)))
        (test.assert-i64-eq
          direct.fixup-count
          text-enc.fixup-count
          (string.copy (& line)))
        (let
          [i : i64 0]
          (while (< i direct.fixup-count)
            (let
              [df (& (array-ref direct.fixups i))]
              [tf (& (array-ref text-enc.fixups i))]
              (test.assert-i64-eq
                df.field-offset
                tf.field-offset
                "fixup offset")
              (test.assert-i64-eq df.width tf.width "fixup width")
              (test.assert-i64-eq
                df.instruction-end
                tf.instruction-end
                "fixup instruction-end"))
            (+= i 1)))])))

(define (ops0) : (Array op.Operand 4)
  (array
    (op.empty-operand)
    (op.empty-operand)
    (op.empty-operand)
    (op.empty-operand)))

(define (ops1 [a : op.Operand]) : (Array op.Operand 4)
  (array a (op.empty-operand) (op.empty-operand) (op.empty-operand)))

(define (ops2 [a : op.Operand] [b : op.Operand]) : (Array op.Operand 4)
  (array a b (op.empty-operand) (op.empty-operand)))

(define (ops3 [a : op.Operand] [b : op.Operand] [c : op.Operand]) : (Array
    op.Operand
    4)
  (array a b c (op.empty-operand)))

(test
  x64-structured-operands-match-text-encoder
  (assert-operands-match-text!
    "rep movsq"
    x64.prefix-rep
    "movsq"
    (Near)
    0
    (& (ops0)))
  (assert-operands-match-text!
    "lock cmpxchgq %r10, 16(%r9)"
    x64.prefix-lock
    "cmpxchgq"
    (Near)
    2
    (& (ops2 (op.reg 10 8) (op.mem 9 16))))
  (assert-operands-match-text!
    "movzbl %ah, %eax"
    x64.prefix-none
    "movzbl"
    (Near)
    2
    (& (ops2 (op.reg-high8 4) (op.reg 0 4))))
  (assert-operands-match-text!
    "tzcntq 16(%r13), %r14"
    x64.prefix-none
    "tzcntq"
    (Near)
    2
    (& (ops2 (op.mem 13 16) (op.reg 14 8))))
  (assert-operands-match-text!
    "callq *%r12"
    x64.prefix-none
    "callq"
    (Near)
    1
    (& (ops1 (op.indirect (op.reg 12 8)))))
  (assert-operands-match-text!
    "jmpq *16(%r13)"
    x64.prefix-none
    "jmpq"
    (Near)
    1
    (& (ops1 (op.indirect (op.mem 13 16)))))
  (assert-operands-match-text!
    "movl 12(%r13d,%r12d,4), %r10d"
    x64.prefix-none
    "movl"
    (Near)
    2
    (&
      (ops2
        (op.mem-sib
          13
          (op.RegisterInfo 12 4 false)
          op.scale-4
          12
          op.segment-none
          true
          false)
        (op.reg 10 4))))
  (assert-operands-match-text!
    "movq %fs:slot@TPOFF, %r9"
    x64.prefix-none
    "movq"
    (Near)
    2
    (& (ops2 (op.with-segment (op.sym-target) op.segment-fs) (op.reg 9 8))))
  (assert-operands-match-text!
    "movq $item-4, table+8(%rip)"
    x64.prefix-none
    "movq"
    (Near)
    2
    (& (ops2 (op.imm-sym) (op.rip-mem 0 true))))
  (assert-operands-match-text!
    "call memcpy@PLT"
    x64.prefix-none
    "call"
    (Short)
    1
    (& (ops1 (op.sym-target))))
  (assert-operands-match-text!
    "vpxor %ymm8, %ymm9, %ymm10"
    x64.prefix-none
    "vpxor"
    (Near)
    3
    (& (ops3 (op.reg 8 32) (op.reg 9 32) (op.reg 10 32))))
  (assert-operands-match-text!
    "vmovdqu64 64(%r12), %zmm17{%k7}{z}"
    x64.prefix-none
    "vmovdqu64"
    (Near)
    2
    (& (ops2 (op.mem 12 64) (op.evex-mask (op.reg 17 64) 7 true))))
  (assert-operands-match-text!
    "vgatherqps 64(%r13,%zmm22,4), %ymm11{%k1}"
    x64.prefix-none
    "vgatherqps"
    (Near)
    2
    (&
      (ops2
        (op.mem-sib
          13
          (op.RegisterInfo 22 64 false)
          op.scale-4
          64
          op.segment-none
          false
          false)
        (op.evex-mask (op.reg 11 32) 1 false)))))