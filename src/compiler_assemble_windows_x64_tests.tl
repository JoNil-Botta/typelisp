(import compiler_assemble_windows_x64 as asm)
(import compiler_coff_asm_codeview as cv)
(import compiler_coff_asm_unwind as unwind)
(import compiler_linux_asm_layout as layout_asm)
(import compiler_linux_asm_symbols as sym)
(import compiler_x64_encode as x64)
(import compiler_x64_encode_operands as op)
(import compiler_object_coff as coff)
(import compiler_object_layout as layout)
(import stdlib.byte_buf_core as buf)
(import stdlib.string)
(import stdlib.test)
(import stdlib.io)
(import stdlib.iterator)

(define (assemble [text : (& str)]) : String
  (match (asm.assemble-windows-x64 text)
    [(Ok object) object]
    [(Err message) (io.panic message)]))

(define (rejected? [text : (& str)]) : bool
  (match (asm.assemble-windows-x64 text)
    [(Ok _) false]
    [(Err _) true]))

(define (header [obj : (& str)] [name : (& str)] [comdat : bool]) : i64
  (for [i (iterator.range 0 (layout.compiler-object-layout-u16-at obj 2))]
    (let
      [at (+ 20 (* i 40))]
      (when
        (and
          (string.is-string-prefix-at obj name at)
          (=
            comdat
            (!=
              0
              (bit-and
                0x1000
                (layout.compiler-object-layout-u32-at obj (+ at 36))))))
        (return at))))
  (io.panic "missing COFF section"))

(test
  windows-assembler-unwind-and-associations
  (let
    [obj
      (assemble
        ".section .text,\"xr\",one_only,entry
.globl entry
.seh_proc entry
entry:
pushq %r12
.seh_pushreg %r12
subq $655360, %rsp
.seh_stackalloc 655360
movq %rbx, 524288(%rsp)
.seh_savereg %rbx, 524288
movdqu %xmm14, 1048576(%rsp)
.seh_savexmm %xmm14, 1048576
leaq 48(%rsp), %rbp
.seh_setframe %rbp,48
.seh_endprologue
ret
.seh_endproc
.text
.seh_proc g
g:
push %rdi
.seh_pushreg %rdi
subq $136, %rsp
.seh_stackalloc 136
.seh_endprologue
ret
.seh_endproc
.seh_proc h
h:
.seh_endprologue
ret
.seh_endproc
")]
    [comdat (header (& obj) ".text" true)]
    [xdata (header (& obj) ".xdata" true)]
    [pdata (header (& obj) ".pdata" true)]
    [x (layout.compiler-object-layout-u32-at (& obj) (+ xdata 20))]
    [symtab (layout.compiler-object-layout-u32-at (& obj) 8)]
    [base-pdata (header (& obj) ".pdata" false)]
    [p (layout.compiler-object-layout-u32-at (& obj) (+ base-pdata 20))]
    ;; LLVM MC's complete UNWIND_INFO, including operand words and padding.
    [expected : (Array i64 7)
      (array
        0x350b2001
        0xe91b0320
        0x00100000
        0x00003511
        0x11090008
        0x000a0000
        0x0000c002)]
    (for [i (iterator.range 0 7)]
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at (& obj) (+ x (* 4 i)))
        (array-ref expected i)
        "unwind bytes"))
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ base-pdata 16))
      24
      "two runtime functions")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ p 12))
      9
      "second begin")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ p 16))
      10
      "second end")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ p 20))
      12
      "second unwind offset")
    (for [j (iterator.range 0 2)]
      (let
        [name : String
          (if (= j 0)
            ".xdata"
            ".pdata")]
        [number
          (+
            1
            (/
              (-
                (if (= j 0)
                  xdata
                  pdata)
                20)
              40))]
        [i : i64 0]
        [found false]
        (while (< i (layout.compiler-object-layout-u32-at (& obj) 12))
          (let
            [row (+ symtab (* 18 i))]
            [aux (layout.compiler-object-layout-u8-at (& obj) (+ row 17))]
            (when
              (and
                (= aux 1)
                (=
                  (layout.compiler-object-layout-u16-at (& obj) (+ row 12))
                  number)
                (string.is-string-prefix-at (& obj) (& name) row))
              (test.assert-i64-eq
                (layout.compiler-object-layout-u8-at (& obj) (+ row 32))
                5
                "associative")
              (test.assert-i64-eq
                (layout.compiler-object-layout-u16-at (& obj) (+ row 30))
                (+ 1 (/ (- comdat 20) 40))
                "parent code section")
              (set! found true))
            (+= i (+ aux 1))))
        (test.assert-true found "section definition")))))

(test
  windows-assembler-inline-relocation-addends
  (let
    [obj
      (assemble
        ".text\ncmpl $1, ext(%rip)\ncmpl $257, ext+32(%rip)\ncall ext\n.data\n.long ext - .\n.long ext+6\n.rva ext+10\n.quad ext-4\n")]
    [text (header (& obj) ".text" false)]
    [data (header (& obj) ".data" false)]
    [bytes (layout.compiler-object-layout-u32-at (& obj) (+ text 20))]
    [d (layout.compiler-object-layout-u32-at (& obj) (+ data 20))]
    [r (layout.compiler-object-layout-u32-at (& obj) (+ data 24))]
    [types : (Array i64 4) (array 4 2 3 1)]
    [addends : (Array i64 4) (array 4 6 10 0xfffffffc)]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ bytes 2))
      0xffffffff
      "one trailing byte")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ bytes 9))
      28
      "four trailing bytes")
    (for [i (iterator.range 0 4)]
      (test.assert-i64-eq
        (layout.compiler-object-layout-u32-at (& obj) (+ d (* 4 i)))
        (array-ref addends i)
        "inline addend")
      (test.assert-i64-eq
        (layout.compiler-object-layout-u16-at (& obj) (+ r (+ 8 (* 10 i))))
        (array-ref types i)
        "COFF relocation type"))))

(test
  windows-assembler-malformed-directives
  (test.assert-true (rejected? ".seh_pushreg %rbp\n") "missing procedure")
  (test.assert-true (rejected? ".seh_proc a\na: ret\n") "unclosed procedure")
  (test.assert-true
    (rejected? ".seh_proc a\na: nop\n.seh_stackalloc 7\n.seh_endproc\n")
    "misaligned allocation")
  (test.assert-true
    (rejected? ".seh_proc a\na: .space 256\n.seh_endprologue\n.seh_endproc\n")
    "overlong prologue")
  (test.assert-true
    (rejected? ".section .pdata,\"dr\",associative,missing\n")
    "missing parent")
  (test.assert-true (rejected? ".data\n.rva 42\n") "RVA requires symbol")
  (test.assert-true
    (rejected? ".cv_loc 0 1 9 0\n")
    "unknown CodeView function and file")
  (test.assert-true
    (rejected?
      ".section .debug$S,\"dr\"\n.long 4\n.cv_stringtable\n.cv_file 1 \"a.tl\"\n.cv_func_id 0\n.text\nf: ret\ne:\n.pushsection .debug$S,\"dr\"\n.cv_linetable 0, f, e\n.popsection\n")
    "CodeView line table without file checksums")
  (test.assert-true
    (rejected?
      ".section .debug$S,\"dr\"\n.long 4\n.cv_file 1 \"a.tl\"\n.cv_func_id 0\n.text\nf: ret\ne:\n.pushsection .debug$S,\"dr\"\n.cv_linetable 0, f, e\n.popsection\n.section .debug$S,\"dr\"\n.cv_filechecksums\n")
    "CodeView line table without string table"))

(test
  windows-assembler-codeview-subsections
  (let
    [obj
      (assemble
        ".section .debug$S,\"dr\"
.long 4
.cv_stringtable
.cv_file 1 \"a.tl\"
.cv_func_id 0
.cv_func_id 1
.text
nop
.Lline_start:
.cv_loc 0 1 100 2
jmp 1f
.space 128
1:
.cv_loc 0 1 101 8
ret
e:
g: ret
h:
.section .debug$S,\"dr\"
.cv_filechecksums
.cv_linetable 0, .Lline_start, e
.cv_linetable 1, g, h
")]
    [section (header (& obj) ".debug$S" false)]
    [start (layout.compiler-object-layout-u32-at (& obj) (+ section 20))]
    [relocs (layout.compiler-object-layout-u32-at (& obj) (+ section 24))]
    [lines (+ start 36)]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ start 4))
      0xf3
      "string table")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ start 20))
      0xf4
      "file checksums")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) lines)
      0xf2
      "lines")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 8))
      1
      "SECREL addend for temporary label")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ lines 12))
      0
      "SECTION addend for temporary label")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 16))
      134
      "code size after branch relaxation")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 40))
      133
      "second instruction offset")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 52))
      8
      "second column")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 60))
      12
      "empty function line table")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ section 32))
      4
      "two relocations per function")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ relocs 8))
      11
      "SECREL")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ relocs 18))
      10
      "SECTION")))

(test
  windows-assembler-codeview-linetable-before-checksums
  (let
    [obj
      (assemble
        ".section .debug$S,\"dr\"
.long 4
.cv_stringtable
.cv_file 1 \"a.tl\"
.cv_func_id 0
.cv_func_id 1
.cv_func_id 2
.text
f0:
.cv_loc 0 1 10 2
jmp 1f
.space 128
1:
.cv_loc 0 1 11 4
ret
.Lcv_func_end_0:
.pushsection .debug$S,\"dr\"
.cv_linetable 0, f0, .Lcv_func_end_0
.popsection
.section .text,\"xr\",one_only,f2
.globl f2
f2:
.cv_loc 2 1 20 1
ret
.Lcv_func_end_2:
.pushsection .debug$S,\"dr\"
.cv_linetable 2, f2, .Lcv_func_end_2
.popsection
.section .debug$S,\"dr\"
.cv_filechecksums
.text
")]
    [section (header (& obj) ".debug$S" false)]
    [start (layout.compiler-object-layout-u32-at (& obj) (+ section 20))]
    [relocs (layout.compiler-object-layout-u32-at (& obj) (+ section 24))]
    [lines (+ start 36)]
    [lines2 (+ lines 56)]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ start 4))
      0xf3
      "string table")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ start 20))
      0xf4
      "file checksums")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) lines)
      0xf2
      "first function lines")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 16))
      134
      "relaxed code size")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 40))
      133
      "second location offset")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines 52))
      4
      "second column")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) lines2)
      0xf2
      "second function lines after pruned id")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines2 16))
      1
      "comdat function code size")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines2 36))
      20
      "comdat function line")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& obj) (+ lines2 40))
      1
      "comdat function column")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ section 32))
      4
      "two relocations per emitted function")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ relocs 8))
      11
      "first SECREL")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ relocs 18))
      10
      "first SECTION")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ relocs 28))
      11
      "second SECREL")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& obj) (+ relocs 38))
      10
      "second SECTION")))

;; A failed render returns only its original message: there is no partial
;; object string for a caller to publish or to retry as assembly.
(define (coff-render-error [result : coff.ResultCompilerObjectCoff]) : String
  (match result
    [(Ok _) (io.panic "COFF render failure produced object bytes")]
    [(Err message) message]))

(define (empty-coff-assembly) : coff.CoffAssembly
  (coff.CoffAssembly
    (__tl_make-array String 0)
    (__tl_make-array buf.ByteBufBuilder 0)
    (buf.byte-buf-builder-new)
    (buf.byte-buf-builder-new)
    (buf.byte-buf-builder-new)))

(test
  windows-coff-serializer-projection-mismatch-is-fatal
  (let
    [rows (__tl_make-array coff.CoffSectionHeader 0)]
    [assembled (empty-coff-assembly)]
    ;; The empty object is exactly its 20-byte file header.
    (match (coff.serialize (& rows) 20 20 0 (& assembled))
      [(Ok bytes)
        (test.assert-i64-eq
          (string.string-length (& bytes))
          20
          "header-only COFF")]
      [(Err message) (io.panic message)])
    (test.assert-owned-string-eq
      (coff-render-error (coff.serialize (& rows) 21 20 0 (& assembled)))
      "COFF serialized size differs from projection"
      "projection mismatch keeps its message")))

(test
  windows-assembler-output-size-limit-is-fatal
  ;; Each section is below the per-section limit; together they exceed the
  ;; object limit, which the assembler checks before the COFF serializer runs.
  (test.assert-owned-string-eq
    (coff-render-error
      (asm.assemble-windows-x64
        ".data\n.zero 600000000\n.section .rdata,\"dr\"\n.zero 600000000\n"))
    "COFF object exceeds size limit"
    "size limit keeps its message"))

(define (must-ok! [st : layout_asm.Status]) : unit
  (match st
    [(Ok _) unit]
    [(Err msg) (io.panic msg)]))

(define (emit-op!
  [image : (&mut layout_asm.Image)]
  [mnemonic : (& str)]
  [count : i64]
  [ops : (& (Array op.Operand 4))]) : unit
  (let
    [enc (x64.x64-encode-operands! 0 mnemonic (Near) count ops)]
    (must-ok!
      (layout_asm.emit-encoded! (layout_asm.current-section-mut image) (& enc)))))

(define (emit-op1-fx!
  [image : (&mut layout_asm.Image)]
  [mnemonic : (& str)]
  [count : i64]
  [ops : (& (Array op.Operand 4))]
  [fx : sym.Expression]) : unit
  (let
    [enc (x64.x64-encode-operands! 0 mnemonic (Near) count ops)]
    [arr : (Array sym.Expression 1) (array fx)]
    (must-ok!
      (layout_asm.emit-encoded-bytes!
        (layout_asm.current-section-mut image)
        (& enc)
        (& arr)))))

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
  windows-direct-structured-seam-matches-text-assembler-byte-for-byte
  (let
    [source
      ".section .debug$S,\"dr\"
.long 4
.cv_stringtable
.cv_file 1 \"win_seam.tl\"
.cv_func_id 0
.section .text,\"xr\",one_only,entry
.globl entry
.seh_proc entry
entry:
.cv_loc 0 1 10 2
pushq %r12
.seh_pushreg %r12
subq $64, %rsp
.seh_stackalloc 64
movq %rbx, 32(%rsp)
.seh_savereg %rbx, 32
movdqu %xmm6, 16(%rsp)
.seh_savexmm %xmm6, 16
leaq 16(%rsp), %rbp
.seh_setframe %rbp, 16
.seh_endprologue
.cv_loc 0 1 12 4
tzcntq %rcx, %rax
vaddss %xmm1, %xmm0, %xmm0
vpxor %ymm8, %ymm9, %ymm10
vmovdqu64 64(%r12), %zmm17{%k7}{z}
cmpl $257, ext+32(%rip)
call ext
jne .Lfar
jmp .Lend
.balign 16
.zero 128
.Lfar:
addq $1, %rax
.Lend:
.cv_loc 0 1 15 1
ret
.Lentry_end:
.seh_endproc
.section .debug$S,\"dr\"
.cv_filechecksums
.cv_linetable 0, entry, .Lentry_end
.section .rdata,\"dr\",discard,const_key
const_key:
.quad 0x1122334455667788
.section .rdata$a,\"dr\",associative,const_key
.long 7
.data
.balign 8
.ascii \"XY\"
.word 0x4321
.long ext-.
.rva ext+10
.quad ext-4
.zero 4
"]
    [expected (assemble (& source))]
    [image (layout_asm.new-coff-image)]
    [unwind-state (unwind.new)]
    [codeview (cv.new)]
    (must-ok!
      (layout_asm.select-coff-section!
        (&mut image)
        ".debug$S"
        layout_asm.sht-progbits
        layout_asm.coff-flag-ro
        layout_asm.coff-comdat-none
        -1))
    (must-ok!
      (layout_asm.emit-data-expr!
        (layout_asm.current-section-mut (&mut image))
        (sym.constant 4)
        4
        false))
    (must-ok! (cv.push-stringtable! (&mut codeview) (&mut image)))
    (must-ok! (cv.push-file! (&mut codeview) 1 "win_seam.tl"))
    (must-ok! (cv.push-func-id! (&mut codeview) 0))
    (let
      [entry-id (sym.intern! (&mut image.table) "entry")]
      (must-ok!
        (layout_asm.select-coff-section!
          (&mut image)
          ".text"
          layout_asm.sht-progbits
          layout_asm.coff-flag-exec
          layout_asm.coff-comdat-one-only
          entry-id))
      (sym.set-binding! (&mut image.table) entry-id sym.binding-global)
      (must-ok! (unwind.push-proc! (&mut unwind-state) (& image) entry-id))
      (must-ok! (layout_asm.define-label-id! (&mut image) entry-id))
      (must-ok! (cv.push-loc! (&mut codeview) (& image) 0 1 10 2))
      (emit-op! (&mut image) "pushq" 1 (& (ops1 (op.reg 12 8))))
      (must-ok! (unwind.push-pushreg! (&mut unwind-state) (& image) 12))
      (emit-op! (&mut image) "subq" 2 (& (ops2 (op.imm 64) (op.reg 4 8))))
      (must-ok! (unwind.push-stackalloc! (&mut unwind-state) (& image) 64))
      (emit-op! (&mut image) "movq" 2 (& (ops2 (op.reg 3 8) (op.mem 4 32))))
      (must-ok! (unwind.push-savereg! (&mut unwind-state) (& image) 3 32))
      (emit-op! (&mut image) "movdqu" 2 (& (ops2 (op.reg 6 16) (op.mem 4 16))))
      (must-ok! (unwind.push-savexmm! (&mut unwind-state) (& image) 6 16))
      (emit-op! (&mut image) "leaq" 2 (& (ops2 (op.mem 4 16) (op.reg 5 8))))
      (must-ok! (unwind.push-setframe! (&mut unwind-state) (& image) 5 16))
      (must-ok! (unwind.push-endprologue! (&mut unwind-state) (& image)))
      (must-ok! (cv.push-loc! (&mut codeview) (& image) 0 1 12 4))
      (emit-op! (&mut image) "tzcntq" 2 (& (ops2 (op.reg 1 8) (op.reg 0 8))))
      (emit-op!
        (&mut image)
        "vaddss"
        3
        (& (ops3 (op.reg 1 16) (op.reg 0 16) (op.reg 0 16))))
      (emit-op!
        (&mut image)
        "vpxor"
        3
        (& (ops3 (op.reg 8 32) (op.reg 9 32) (op.reg 10 32))))
      (emit-op!
        (&mut image)
        "vmovdqu64"
        2
        (& (ops2 (op.mem 12 64) (op.evex-mask (op.reg 17 64) 7 true))))
      (let
        [ext-id (sym.intern! (&mut image.table) "ext")]
        [far-id (sym.intern! (&mut image.table) ".Lfar")]
        [end-id (sym.intern! (&mut image.table) ".Lend")]
        [entry-end-id (sym.intern! (&mut image.table) ".Lentry_end")]
        (emit-op1-fx!
          (&mut image)
          "cmpl"
          2
          (& (ops2 (op.imm 257) (op.rip-mem 0 true)))
          (sym.symbol-expr ext-id 32))
        (emit-op1-fx!
          (&mut image)
          "call"
          1
          (& (ops1 (op.sym-target)))
          (sym.symbol-expr ext-id 0))
        (must-ok!
          (layout_asm.emit-branch-direct!
            (layout_asm.current-section-mut (&mut image))
            (layout_asm.branch-jcc-short 5)
            far-id
            0))
        (must-ok!
          (layout_asm.emit-branch-direct!
            (layout_asm.current-section-mut (&mut image))
            layout_asm.branch-jmp-short
            end-id
            0))
        (must-ok!
          (layout_asm.emit-align!
            (layout_asm.current-section-mut (&mut image))
            16))
        (must-ok!
          (layout_asm.emit-zero!
            (layout_asm.current-section-mut (&mut image))
            128))
        (must-ok! (layout_asm.define-label-id! (&mut image) far-id))
        (emit-op! (&mut image) "addq" 2 (& (ops2 (op.imm 1) (op.reg 0 8))))
        (must-ok! (layout_asm.define-label-id! (&mut image) end-id))
        (must-ok! (cv.push-loc! (&mut codeview) (& image) 0 1 15 1))
        (emit-op! (&mut image) "ret" 0 (& (ops0)))
        (must-ok! (layout_asm.define-label-id! (&mut image) entry-end-id))
        (must-ok! (unwind.push-endproc! (&mut unwind-state) (&mut image)))
        (must-ok!
          (layout_asm.select-coff-section!
            (&mut image)
            ".debug$S"
            layout_asm.sht-progbits
            layout_asm.coff-flag-ro
            layout_asm.coff-comdat-none
            -1))
        (must-ok! (cv.push-filechecksums! (&mut codeview) (& image)))
        (must-ok!
          (cv.push-linetable! (&mut codeview) (& image) 0 entry-id entry-end-id))
        (let
          [const-id (sym.intern! (&mut image.table) "const_key")]
          (must-ok!
            (layout_asm.select-coff-section!
              (&mut image)
              ".rdata"
              layout_asm.sht-progbits
              layout_asm.coff-flag-ro
              layout_asm.coff-comdat-discard
              const-id))
          (must-ok! (layout_asm.define-label-id! (&mut image) const-id))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.constant 0x1122334455667788)
              8
              false))
          (must-ok!
            (layout_asm.select-coff-section!
              (&mut image)
              ".rdata$a"
              layout_asm.sht-progbits
              layout_asm.coff-flag-ro
              layout_asm.coff-comdat-associative
              const-id))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.constant 7)
              4
              false)))
        (must-ok!
          (layout_asm.select-coff-section!
            (&mut image)
            ".data"
            layout_asm.sht-progbits
            layout_asm.coff-flag-rw
            layout_asm.coff-comdat-none
            -1))
        (must-ok!
          (layout_asm.emit-align!
            (layout_asm.current-section-mut (&mut image))
            8))
        (let
          [raw-xy : (Array u8 2) (array (cast 88 : u8) (cast 89 : u8))]
          (must-ok!
            (layout_asm.emit-data-bytes!
              (layout_asm.current-section-mut (&mut image))
              (& raw-xy)))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.constant 0x4321)
              2
              false))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.symbol-minus-dot-expr ext-id 0)
              4
              false))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.symbol-expr ext-id 10)
              4
              true))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.symbol-expr ext-id -4)
              8
              false))
          (must-ok!
            (layout_asm.emit-zero!
              (layout_asm.current-section-mut (&mut image))
              4)))
        (match (asm.assemble-windows-image
          (&mut image)
          (&mut unwind-state)
          (&mut codeview)
          false)
          [(Err msg) (io.panic msg)]
          [(Ok direct)
            (test.assert-i64-eq
              (string.string-length (& direct.bytes))
              (string.string-length (& expected))
              "COFF64 direct vs text object size")
            (test.assert-true
              (string.eq (& direct.bytes) (& expected))
              "COFF64 direct structured seam == text assembler byte-for-byte")])))))