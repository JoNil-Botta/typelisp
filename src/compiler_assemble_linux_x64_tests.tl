(import compiler_assemble_linux_x64 as asm)
(import compiler_linux_asm_debug as dbg)
(import compiler_linux_asm_layout as layout_asm)
(import compiler_linux_asm_symbols as sym)
(import compiler_x64_encode as x64)
(import compiler_x64_encode_operands as op)
(import compiler_object_elf as elf_writer)
(import compiler_object_layout as layout)
(import stdlib.byte_buf_core as buf_core)
(import linker_elf_object_reader as elf)
(import stdlib.byte_buf as buf)
(import stdlib.string)
(import stdlib.io)
(import stdlib.test)

(define (assemble [input : (& str)]) : String
  (match (asm.assemble-linux-x64 input)
    [(Ok bytes) bytes]
    [(Err reason) (io.panic reason)]))

(define (rejected? [input : (& str)]) : bool
  (match (asm.assemble-linux-x64 input)
    [(Ok _) false]
    [(Err _) true]))

(test
  final-assembler-relaxes-numeric-branches
  (let
    [object (assemble ".text\n1: nop\njmp 1b\njne 1f\n.zero 128\n1: jmp 1b\n")]
    ;; The section is the first payload. The near JNE reaches the second 1:,
    ;; whose own backward reference resolves to the same address.
    (test.assert-i64-eq
      (layout.compiler-object-layout-u8-at (& object) 64)
      0x90
      "nop")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& object) 65)
      0xfdeb
      "backward")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& object) 67)
      0x850f
      "near jne")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& object) 69)
      128
      "forward displacement")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u16-at (& object) 201)
      0xfeeb
      "new numeric label")))

(test
  final-assembler-real-elf-relocations
  (let
    [object
      (assemble
        ".text\ncmpl $7, ext+8(%rip)\nmovq ext@GOTPCREL(%rip), %rax\nmovq %fs:tls@tpoff, %rax\ncall ext@PLT\n.data\n.quad .+8\n")]
    [bytes (buf.to-array (buf.from-string object))]
    [request (elf.ElfReadRequest (elf.ElfIdentity 1 2) (elf.default-limits))]
    (match (elf.read-object (& bytes) (& request))
      [(ReadFailed _)
        (test.assert-true false "ELF reader rejected assembled object")]
      [(ReadObject parsed)
        (test.assert-i64-eq
          (array-length parsed.relocations)
          5
          "five explicit relocations")
        (test.assert-i64-eq
          (array-ref parsed.relocations 0).addend
          3
          "RIP +8 minus disp32 and imm8")
        (test.assert-i64-eq
          (array-ref parsed.relocations 1).number
          42
          "relaxable REX GOT load")
        (test.assert-i64-eq
          (array-ref parsed.relocations 2).number
          23
          "thread offset")
        (test.assert-i64-eq
          (array-ref parsed.relocations 3).number
          4
          "PLT call")
        (test.assert-i64-eq
          (array-ref parsed.relocations 4).addend
          8
          "relocatable location counter")])))

(test
  final-assembler-section-group-and-link-order
  (let
    [source
      ".section .text.fun,\"axG\",@progbits,fun,comdat\n.globl fun\n.hidden fun\nfun: call ext\n.size fun,.-fun\n.pushsection rows,\"ao\",@progbits,fun\n.long fun-.\n.popsection\n.section .tbss,\"awT\",@nobits\n.zero 256\n"]
    [again (assemble (& source))]
    [object (assemble (& source))]
    [bytes (buf.to-array (buf.from-string (string.copy (& object))))]
    [request (elf.ElfReadRequest (elf.ElfIdentity 1 2) (elf.default-limits))]
    (test.assert-true (string.eq (& object) (& again)) "deterministic ELF")
    (match (elf.read-object (& bytes) (& request))
      [(ReadFailed _) (test.assert-true false "ELF reader rejected group")]
      [(ReadObject parsed)
        (test.assert-i64-eq
          (array-length parsed.groups)
          1
          "one COMDAT signature")
        (test.assert-i64-eq
          (array-ref parsed.groups 0).member-count
          2
          "code plus its relocations")])))

(test
  final-assembler-diagnostics
  (test.assert-true
    (rejected? "jmp 997b\n")
    "unresolved numeric backward reference")
  (test.assert-true (rejected? ".text\n.balign 3\n") "invalid alignment")
  (test.assert-true (rejected? ".text\na:\na:\n") "duplicate definition")
  (test.assert-true (rejected? ".set a,b\n.set b,a\n") "cyclic alias")
  (test.assert-true (rejected? ".cfi_endproc\n") "unmatched CFI")
  (test.assert-true (rejected? ".text\n.loc 1 12 3\n") "unknown file"))

(test
  final-assembler-quoted-local-entry
  (let
    [object
      (assemble
        ".text\n.local \"_entry:2\"\n.type \"_entry:2\",@function\n\"_entry:2\": ret\n.size \"_entry:2\",.-\"_entry:2\"\ncall \"_entry:2\"\n")]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& object) 66)
      4294967290
      "backward local call")))

(test
  final-assembler-debug-section-addresses
  (let
    [source
      ".file 1 \"math.tl\"\n.text\n.globl f\n.type f,@function\nf:\n.loc 1 3 7\n.cfi_startproc\npushq %rbp\n.cfi_def_cfa_offset 16\n.cfi_offset %rbp,-16\n.loc 1 4 1\nret\n.cfi_endproc\n.size f,.-f\n"]
    [object (assemble (& source))]
    [bytes (buf.to-array (buf.from-string (string.copy (& object))))]
    [request (elf.ElfReadRequest (elf.ElfIdentity 1 2) (elf.default-limits))]
    [line false]
    [info false]
    [frame false]
    (match (elf.read-object (& bytes) (& request))
      [(ReadFailed _)
        (test.assert-true false "ELF reader rejected debug object")]
      [(ReadObject parsed)
        (let
          [i : i64 0]
          (while (< i (array-length parsed.sections))
            (let
              [name (array-ref parsed.sections i).name]
              [text (string.substring (& object) name.offset name.size)]
              [body (cast (array-ref parsed.sections i).file-offset : i64)]
              (cond
                [(string.eq (& text) ".eh_frame")
                  (set! frame true)
                  (test.assert-i64-eq
                    (layout.compiler-object-layout-u32-at
                      (& object)
                      (+ body 36))
                    2
                    "FDE covers both instructions")]
                [(string.eq (& text) ".debug_line")
                  (set! line true)
                  (test.assert-i64-eq
                    (layout.compiler-object-layout-u16-at (& object) (+ body 4))
                    3
                    "DWARF line version")]
                [(string.eq (& text) ".debug_info")
                  (set! info true)
                  (test.assert-i64-eq
                    (layout.compiler-object-layout-u16-at (& object) (+ body 4))
                    4
                    "DWARF CU version")]
                [else unit]))
            (+= i 1)))])
    (test.assert-true
      (and line info frame)
      "line table, compilation unit and FDE")))

(test
  final-assembler-data-ranges-and-repeat-expansions
  (let
    [source
      ".text\nstart: .byte 0, 0xA5 , -0x2, + 7 , 3+4\n.irp v, 8, 9\n.byte \\v\n.endr\n.long .-start\n.quad 0xffffffffffffffff\n"]
    [object (assemble (& source))]
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& object) 64)
      0x07fea500
      "decimal, hex and signed fields")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& object) 68)
      0x07090807
      "expression, repeat and label difference")
    (test.assert-i64-eq
      (layout.compiler-object-layout-u32-at (& object) 75)
      0xffffffff
      "unsigned literal maximum")
    (test.assert-true (rejected? ".byte 1, \n") "missing field")
    (test.assert-true
      (rejected? ".quad 0x10000000000000000\n")
      "out-of-range integer")
    (test.assert-true
      (rejected? ".irp v, 1\n.byte \\bad\n.endr\n")
      "invalid repeat substitution")))

;; A failed render returns only its original message: there is no partial
;; object string for a caller to publish or to retry as assembly.
(define (elf-render-error [result : elf_writer.ResultCompilerObjectElf]) : String
  (match result
    [(Ok _) (io.panic "ELF render failure produced object bytes")]
    [(Err message) message]))

;; One PROGBITS section projected at offset 64 with eight bytes; `payload`
;; supplies its rendered contents.
(define (render-one-section [payload : i64]) : elf_writer.ResultCompilerObjectElf
  (let
    [rows (__tl_make-array elf_writer.ElfSectionHeader 2)]
    [contents (__tl_make-array buf_core.ByteBufBuilder 2)]
    [section (buf_core.byte-buf-builder-new)]
    (set! (array-ref rows 0) (elf_writer.ElfSectionHeader 0 0 0 0 0 0 0 0 0))
    (set! (array-ref rows 1) (elf_writer.ElfSectionHeader 0 1 2 64 8 0 0 1 0))
    (set! (array-ref contents 0) (buf_core.byte-buf-builder-new))
    (layout.compiler-object-layout-push-zeroes! (&mut section) payload)
    (set! (array-ref contents 1) section)
    ;; No string-table row: the symtab index lies past the two rows.
    (elf_writer.serialize
      (& (elf_writer.ElfProjection rows "" 72 8))
      (& contents))))

(test
  linux-elf-serializer-projection-mismatch-is-fatal
  (match (render-one-section 8)
    ;; ELF header, the section, then two 64-byte section headers.
    [(Ok bytes)
      (test.assert-i64-eq (string.string-length (& bytes)) 200 "consistent ELF")]
    [(Err message) (io.panic message)])
  (test.assert-owned-string-eq
    (elf-render-error (render-one-section 4))
    "elf: section size differs from projection"
    "projection mismatch keeps its message"))

(test
  linux-assembler-section-size-limit-is-fatal
  ;; The assembler's layout rejects the section before the ELF serializer runs.
  (test.assert-owned-string-eq
    (elf-render-error (asm.assemble-linux-x64 ".data\n.zero 1073741825\n"))
    "section exceeds size limit"
    "size limit keeps its message"))

(define (must-ok! [st : layout_asm.Status]) : unit
  (match st
    [(Ok _) unit]
    [(Err msg) (io.panic msg)]))

(define (emit-op!
  [image : (&mut layout_asm.Image)]
  [prefix : i64]
  [mnemonic : (& str)]
  [count : i64]
  [ops : (& (Array op.Operand 4))]) : unit
  (let
    [enc (x64.x64-encode-operands! prefix mnemonic (Near) count ops)]
    (must-ok!
      (layout_asm.emit-encoded! (layout_asm.current-section-mut image) (& enc)))))

(define (emit-op1-fx!
  [image : (&mut layout_asm.Image)]
  [prefix : i64]
  [mnemonic : (& str)]
  [count : i64]
  [ops : (& (Array op.Operand 4))]
  [fx : sym.Expression]) : unit
  (let
    [enc (x64.x64-encode-operands! prefix mnemonic (Near) count ops)]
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
  linux-direct-structured-seam-matches-text-assembler-byte-for-byte
  (let
    [source
      ".file 1 \"seam.tl\"
.tl_dwarf_unit 1
.tl_dwarf_type 36, 8, 5, \"i64\"
.section .text.fun,\"axG\",@progbits,fun,comdat
.globl fun
.hidden fun
.type fun,@function
.tl_dwarf_function 1, \"fun\"
.tl_dwarf_parameter 0, -8, 0, 0, \"x\"
.cfi_startproc
fun:
.loc 1 10 2
pushq %rbp
.cfi_def_cfa_offset 16
.cfi_offset %rbp, -16
movq %rsp, %rbp
.cfi_def_cfa_register %rbp
subq $16, %rsp
movq %rdi, -8(%rbp)
.tl_dwarf_home
tzcntq %rdi, %rax
vaddsd %xmm1, %xmm0, %xmm0
vpxor %ymm8, %ymm9, %ymm10
vmovdqu64 64(%r12), %zmm17{%k7}{z}
movq ext@GOTPCREL(%rip), %rcx
movq %fs:tls_slot@TPOFF, %rdx
call ext@PLT
jne .Lfar
jmp .Ldone
.p2align 4
.zero 128
.Lfar:
addq $1, %rax
.Ldone:
.loc 1 12 4
leave
ret
.cfi_endproc
.size fun, .-fun
.section rows,\"ao\",@progbits,fun
.long fun-.
.data
.balign 8
tbl:
.ascii \"AB\"
.word 0x1234
.long fun - tbl
.quad .+8
.zero 4
.section .tbss,\"awT\",@nobits
.zero 16
"]
    [expected (assemble (& source))]
    [image (layout_asm.new-image)]
    [debug (dbg.new)]
    (must-ok! (dbg.push-file! (&mut debug) 1 "seam.tl"))
    (must-ok! (dbg.push-dwarf-unit! (&mut debug) 1))
    (must-ok! (dbg.push-dwarf-type! (&mut debug) 36 8 5 "i64"))
    (let
      [fun-id (sym.intern! (&mut image.table) "fun")]
      (must-ok!
        (layout_asm.select-elf-section!
          (&mut image)
          ".text.fun"
          layout_asm.sht-progbits
          (bit-or
            layout_asm.shf-alloc
            (bit-or layout_asm.shf-execinstr layout_asm.shf-group))
          0
          fun-id
          ""))
      (sym.set-binding! (&mut image.table) fun-id sym.binding-global)
      (sym.set-visibility! (&mut image.table) fun-id sym.visibility-hidden)
      (sym.set-kind! (&mut image.table) fun-id sym.kind-function)
      (must-ok! (dbg.push-dwarf-function! (&mut debug) (& image) 1 "fun"))
      (must-ok! (dbg.push-dwarf-parameter! (&mut debug) (& image) 0 -8 0 0 "x"))
      (dbg.push-cfi-startproc! (&mut debug) (& image))
      (must-ok! (layout_asm.define-label-id! (&mut image) fun-id))
      (must-ok! (dbg.push-loc! (&mut debug) (& image) 1 10 2))
      (emit-op! (&mut image) 0 "pushq" 1 (& (ops1 (op.reg 5 8))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (dbg.push-cfi-def-cfa-offset! (&mut debug) (& image) 16)
      (must-ok!
        (dbg.push-cfi-offset!
          (&mut debug)
          (& image)
          (dbg.dwarf-reg-from-x64 5)
          -16))
      (emit-op! (&mut image) 0 "movq" 2 (& (ops2 (op.reg 4 8) (op.reg 5 8))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (must-ok!
        (dbg.push-cfi-def-cfa-register!
          (&mut debug)
          (& image)
          (dbg.dwarf-reg-from-x64 5)))
      (emit-op! (&mut image) 0 "subq" 2 (& (ops2 (op.imm 16) (op.reg 4 8))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (emit-op! (&mut image) 0 "movq" 2 (& (ops2 (op.reg 7 8) (op.mem 5 -8))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (must-ok! (dbg.push-dwarf-home! (&mut debug) (& image)))
      (emit-op! (&mut image) 0 "tzcntq" 2 (& (ops2 (op.reg 7 8) (op.reg 0 8))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (emit-op!
        (&mut image)
        0
        "vaddsd"
        3
        (& (ops3 (op.reg 1 16) (op.reg 0 16) (op.reg 0 16))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (emit-op!
        (&mut image)
        0
        "vpxor"
        3
        (& (ops3 (op.reg 8 32) (op.reg 9 32) (op.reg 10 32))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (emit-op!
        (&mut image)
        0
        "vmovdqu64"
        2
        (& (ops2 (op.mem 12 64) (op.evex-mask (op.reg 17 64) 7 true))))
      (dbg.instruction-boundary! (&mut debug) (& image) false)
      (let
        [ext-id (sym.intern! (&mut image.table) "ext")]
        [got-expr (sym.symbol-expr-mod! (&mut image.table) ext-id 0 "GOTPCREL")]
        [tls-id (sym.intern! (&mut image.table) "tls_slot")]
        [tpoff-expr (sym.symbol-expr-mod! (&mut image.table) tls-id 0 "TPOFF")]
        [plt-expr (sym.symbol-expr-mod! (&mut image.table) ext-id 0 "PLT")]
        [far-id (sym.intern! (&mut image.table) ".Lfar")]
        [done-id (sym.intern! (&mut image.table) ".Ldone")]
        (emit-op1-fx!
          (&mut image)
          0
          "movq"
          2
          (& (ops2 (op.rip-mem 0 true) (op.reg 1 8)))
          got-expr)
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (emit-op1-fx!
          (&mut image)
          0
          "movq"
          2
          (&
            (ops2 (op.with-segment (op.sym-target) op.segment-fs) (op.reg 2 8)))
          tpoff-expr)
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (emit-op1-fx!
          (&mut image)
          0
          "call"
          1
          (& (ops1 (op.sym-target)))
          plt-expr)
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (must-ok!
          (layout_asm.emit-branch-direct!
            (layout_asm.current-section-mut (&mut image))
            (layout_asm.branch-jcc-short 5)
            far-id
            0))
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (must-ok!
          (layout_asm.emit-branch-direct!
            (layout_asm.current-section-mut (&mut image))
            layout_asm.branch-jmp-short
            done-id
            0))
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (must-ok!
          (layout_asm.emit-align!
            (layout_asm.current-section-mut (&mut image))
            16))
        (must-ok!
          (layout_asm.emit-zero!
            (layout_asm.current-section-mut (&mut image))
            128))
        (must-ok! (layout_asm.define-label-id! (&mut image) far-id))
        (emit-op! (&mut image) 0 "addq" 2 (& (ops2 (op.imm 1) (op.reg 0 8))))
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (must-ok! (layout_asm.define-label-id! (&mut image) done-id))
        (must-ok! (dbg.push-loc! (&mut debug) (& image) 1 12 4))
        (emit-op! (&mut image) 0 "leave" 0 (& (ops0)))
        (dbg.instruction-boundary! (&mut debug) (& image) true)
        (emit-op! (&mut image) 0 "ret" 0 (& (ops0)))
        (dbg.instruction-boundary! (&mut debug) (& image) false)
        (dbg.push-cfi-endproc! (&mut debug) (& image))
        (layout_asm.set-symbol-size-here!
          (&mut image)
          fun-id
          (sym.dot-minus-expr fun-id 0))
        (must-ok!
          (layout_asm.select-elf-section!
            (&mut image)
            "rows"
            layout_asm.sht-progbits
            (bit-or layout_asm.shf-alloc layout_asm.shf-link-order)
            0
            -1
            "fun"))
        (must-ok!
          (layout_asm.emit-data-expr!
            (layout_asm.current-section-mut (&mut image))
            (sym.symbol-minus-dot-expr fun-id 0)
            4
            false))
        (must-ok!
          (layout_asm.select-elf-section! (&mut image) ".data" 0 0 0 -1 ""))
        (must-ok!
          (layout_asm.emit-align!
            (layout_asm.current-section-mut (&mut image))
            8))
        (let
          [tbl-id (sym.intern! (&mut image.table) "tbl")]
          [raw-ab : (Array u8 2) (array (cast 65 : u8) (cast 66 : u8))]
          (must-ok! (layout_asm.define-label-id! (&mut image) tbl-id))
          (must-ok!
            (layout_asm.emit-data-bytes!
              (layout_asm.current-section-mut (&mut image))
              (& raw-ab)))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.constant 0x1234)
              2
              false))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.diff-expr fun-id tbl-id 0)
              4
              false))
          (must-ok!
            (layout_asm.emit-data-expr!
              (layout_asm.current-section-mut (&mut image))
              (sym.dot-expr 8)
              8
              false))
          (must-ok!
            (layout_asm.emit-zero!
              (layout_asm.current-section-mut (&mut image))
              4)))
        (must-ok!
          (layout_asm.select-elf-section!
            (&mut image)
            ".tbss"
            layout_asm.sht-nobits
            (bit-or
              layout_asm.shf-alloc
              (bit-or layout_asm.shf-write layout_asm.shf-tls))
            0
            -1
            ""))
        (must-ok!
          (layout_asm.emit-zero!
            (layout_asm.current-section-mut (&mut image))
            16))
        (must-ok!
          (layout_asm.select-elf-section!
            (&mut image)
            ".note.GNU-stack"
            0
            0
            0
            -1
            ""))
        (match (asm.assemble-image (&mut image) (& debug) false)
          [(Err msg) (io.panic msg)]
          [(Ok direct)
            (test.assert-i64-eq
              (string.string-length (& direct.bytes))
              (string.string-length (& expected))
              "ELF64 direct vs text object size")
            (test.assert-true
              (string.eq (& direct.bytes) (& expected))
              "ELF64 direct structured seam == text assembler byte-for-byte")])))))