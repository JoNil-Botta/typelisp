(import compiler_assemble_linux_x64 as linux_asm)
(import compiler_assemble_windows_x64 as win_asm)
(import compiler_backend_scalar as scalar)
(import compiler_backend_state as state)
(import linker_coff_object_reader as coff)
(import linker_elf_object_reader as reader)
(import linker_elf_static as elf)
(import linker_pe_manifest as manifest)
(import linker_pe_static as pe)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.text_buf)

;; Alternate near and far PCs and locations, then match the first of two
;; identical return addresses. A SysV red-zone leaf hasn't aligned its stack.
;; On both ABIs the shared stub must deliver an aligned call, the full
;; descriptor, and all three remaining arguments (including unsignedness).
(define (fixture [windows? : bool] [compact? : bool] [count : i64]) : String
  (let
    [target
      (if windows?
        (state.CompilerBackendTarget.Windows)
        (state.CompilerBackendTarget.Linux))]
    [rows (text_buf.empty)]
    (for [i (iterator.range 0 count)]
      (text_buf.append!
        rows
        "    .tl_abort_row f, .L_tl_abort_site_a, .L_tl_abort_path_l1_A, \"A\", 8194, tl_shift_abort_at\n    .tl_abort_row f, .L_tl_abort_site_b, .L_tl_abort_path_l1_A, \"A\", 4097, tl_shift_abort_at\n"))
    (cat.str-cat
      (scalar.compiler-backend-abort-table-prefix target false false)
      "    .text
    .globl _tl_start
_tl_start:
    jmp .Lrun
    call .L_tl_abort_tl_shift_abort_at
.L_tl_abort_site_a:
    ud2
    .zero 17000
    call .L_tl_abort_tl_shift_abort_at
.L_tl_abort_site_b:
    ud2
.Lrun:
"
      (if windows?
        "    subq $40, %rsp\n    movq $-1, %rdx\n    movl $64, %r8d\n    movl $1, %r9d\n"
        "    call .Lleaf\n    ud2\n.Lleaf:\n    movq $-1, %rsi\n    movl $64, %edx\n    movl $1, %ecx\n")
      "    call .L_tl_abort_tl_shift_abort_at
.L_tl_abort_site_hit:
    ud2
"
      (text_buf.render rows)
      "    .tl_abort_row f, .L_tl_abort_site_hit, .L_tl_abort_path_l1_A, \"A\", 4294963327, tl_shift_abort_at
    .tl_abort_row f, .L_tl_abort_site_hit, .L_tl_abort_path_l1_A, \"A\", 0, tl_shift_abort_at
tl_shift_abort_at:
    movq %rsp, %rax
    andl $15, %eax
    cmpl $8, %eax
    jne .Lbad
"
      (if windows?
        "    cmpq $-1, %rdx\n    jne .Lbad\n    cmpq $64, %r8\n    jne .Lbad\n    cmpq $1, %r9\n    jne .Lbad\n    movq %rcx, %rax\n"
        "    cmpq $-1, %rsi\n    jne .Lbad\n    cmpq $64, %rdx\n    jne .Lbad\n    cmpq $1, %rcx\n    jne .Lbad\n    movq %rdi, %rax\n")
      "    cmpq $1048575, 16(%rax)
    jne .Lbad
    cmpq $127, 24(%rax)
    jne .Lbad
    cmpq $1, 8(%rax)
    jne .Lbad
    movq (%rax), %rax
    cmpb $65, (%rax)
    jne .Lbad
    movl $42, %eax
    jmp .Lexit
.Lbad:
    movl $1, %eax
.Lexit:
"
      (if windows?
        "    movl %eax, %ecx\n    subq $40, %rsp\n    call ExitProcess\n"
        "    movl %eax, %edi\n    movl $60, %eax\n    syscall\n")
      (scalar.compiler-backend-abort-table-trailer
        target
        false
        1
        4
        false
        compact?))))

(define (object [windows? : bool] [source : (& str)]) : String
  (if windows?
    (match (win_asm.assemble-windows-x64 source)
      [(Ok bytes) bytes]
      [(Err why) (io.panic why)])
    (match (linux_asm.assemble-linux-x64 source)
      [(Ok bytes) bytes]
      [(Err why) (io.panic why)])))

;; A second object with an old lookup must not win input-order selection.
;; In this fixture only the shift stub may remain in an ELF group. A COFF
;; COMDAT key follows its section definition, which must be NODUPLICATES.
(define (owns-reader? [windows? : bool] [bytes : (& str)]) : bool
  (let
    [data (buf.to-array (buf.from-string (string.copy bytes)))]
    (if windows?
      (match (coff.read (& data) (& (coff.default-limits)))
        [(Object o)
          (any? [i (iterator.range 1 o.symbols.len)]
            (and
              (string.eq
                (& (array-ref o.symbols.slots i).name)
                "tl_abort_lookup")
              (= (coff.section-definition (& o) (- i 1)).selection 1)))]
        [_ false])
      (match (reader.read-object
        (& data)
        (&
          (reader.ElfReadRequest
            (reader.ElfIdentity 1 2)
            (reader.default-limits))))
        [(ReadObject o) (= (array-length o.groups) 1)]
        [_ false]))))

(define (link-run [windows? : bool] [bytes : (& str)]) : unit
  (let
    [_dir (fs.mkdir-status "target/exp")]
    [_suite (fs.mkdir-status "target/exp/c299")]
    [obj "target/exp/c299/abort-rows.obj"]
    [bin
      (if windows?
        "target/exp/c299/abort-rows.exe"
        "target/exp/c299/abort-rows.bin")]
    [_prior (fs.remove-file-status (& bin))]
    (match (io.try-write-file obj (buf.str-as-bytes bytes))
      [(OkIoUnit) unit]
      [(ErrIoUnit e) (io.panic (io.error-message e))])
    (if windows?
      (match (pe.link
        obj
        (& (process.args-empty))
        (& (manifest.default))
        0
        false
        "abort-rows.exe").result
        [(Failed e) (io.panic e.message)]
        [(NeedsHost reason) (io.panic reason)]
        [(Linked image)
          (match (io.try-write-file (& bin) (buf.as-bytes (& image.bytes)))
            [(OkIoUnit) unit]
            [(ErrIoUnit e) (io.panic (io.error-message e))])])
      (match (elf.link obj "" (& bin) (elf.compiler-link-origins) false)
        [(Linked) unit]
        [(Failed f) (io.panic f.message)]))
    (when
      (= windows? (cfg windows true false))
      (match (process.run
        (process.command (string.copy (& bin)) (process.args-empty)))
        [(OkProcessOutput out)
          (test.assert-i64-eq out.status 42 "packed abort arguments")]
        [(ErrProcessOutput err) (io.panic (process.error-message err))]))
    (let
      [_r1 (fs.remove-file-status (& bin))]
      [_r2 (fs.remove-file-status obj)]
      unit)))

(define (fallback
  [win : bool]
  [src : (& str)]
  [plain : (& str)]
  [from : (& str)]
  [to : (& str)]) : unit
  (let
    [a (string.replace (string.copy src) (string.copy from) (string.copy to))]
    [b (string.replace (string.copy plain) (string.copy from) (string.copy to))]
    (test.assert-true
      (string.eq (& (object win (& a))) (& (object win (& b))))
      "ineligible table must leave original object intact")))

;; On a miss skip the packed group's final padding and decode an ordinary
;; group with an explicit zero and a tag-2 row carrying its own path.
(define (mixed [win : bool] [src : (& str)]) : String
  (cat.str-cat
    (string.replace
      (string.replace
        (string.copy src)
        "f, .L_tl_abort_site_hit,"
        "f, .L_tl_abort_site_b,")
      "f, .L_tl_abort_site_hit,"
      "f, .L_tl_abort_site_b,")
    "    .tl_abort_row f, .L_tl_abort_site_a, .L_tl_abort_path_l1_B, \"B\", 8320, tl_shift_abort_at\n"
    (if win
      "    .pushsection .rdata$TLAS.L_tl_abort_path_l1_B,\"dr\"\n"
      "    .pushsection tl_abort_sites,\"ao\",@progbits,.L_tl_abort_key.L_tl_abort_path_l1_B\n")
    "    .long 0, 2, .L_tl_abort_path_l1_A - ., .L_tl_abort_site_hit - ., 4294963327\n    .popsection\n"))

(test
  compact-abort-lookup
  (for [os (iterator.range 0 2)]
    (let
      [win (= os 1)]
      [n : i64
        (if win
          144
          704)]
      [src (fixture win true n)]
      [plain (fixture win false n)]
      [packed (object win (& src))]
      (test.assert-true
        (<
          (string.string-length (& packed))
          (string.string-length (& (object win (& plain)))))
        "must actually pack rows")
      (test.assert-true
        (owns-reader? win (& packed))
        "packed rows require their own reader")
      (link-run win (& packed))
      (unless
        win
        (test.assert-true
          (string.eq
            (& (object win (& (fixture win true 144))))
            (& (object win (& (fixture win false 144)))))
          "sub-page savings must not grow ELF text"))
      (test.assert-true
        (string.eq
          (& (object win (& (fixture win true 1))))
          (& (object win (& (fixture win false 1)))))
        "tiny table elides reader")
      (link-run win (& (object win (& (mixed win (& src))))))
      (fallback win (& src) (& plain) "8194" "8320")
      (fallback win (& src) (& plain) "8194" "12287")
      (fallback win (& src) (& plain) "\\pc - ." "\\pc - . + 1")
      (fallback win (& src) (& plain) "\\path - ." "\\path - . + 1")
      (fallback
        win
        (& src)
        (& plain)
        ".long 1, \\path - ."
        ".long 1, \\path - .\n.Linterior:")
      (fallback
        win
        (& src)
        (& plain)
        ".Lrun:"
        ".Lrun:\n    .set .Lalias, .L_tl_abort_table + 4")
      (fallback
        win
        (& src)
        (& plain)
        ".Lrun:"
        ".Lrun:\n    .quad .L_tl_abort_table + 4")
      (fallback win (& src) (& plain) ".Lrun:" ".Lrun:\n    .quad other_input"))))