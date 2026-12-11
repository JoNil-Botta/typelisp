;; compiler_backend_runtime_windows.tl - Windows backend runtime leaf emitter.
(import compiler_backend_runtime_common as runtime_common)
(import compiler_backend_runtime_prune as runtime_prune)
(import compiler_backend_runtime_sanitize as sanitize)
(import compiler_x64_executable_template as x64_template)
(import compiler_x64_executable_template_catalog as x64_catalog)
(import stdlib.str_cat_runtime as str_cat)

(define (compiler-backend-current-arena-load [dst : String]) : String
  (str_cat.str-cat "    movq %gs:0x28, " dst "\n"))

(define (compiler-backend-current-arena-store [src : String]) : String
  (str_cat.str-cat "    movq " src ", %gs:0x28\n"))

;; Offset in an arena segment header of the bound an inline bump allocation
;; must stay below: the end of the committed part of the segment.
(define (compiler-backend-runtime-usable-end-offset) : String
  "64")

(define (compiler-backend-runtime-fast-alloc-functions
  [size-reg : String]
  [next-reg : String]
  [profile : bool]) : String
  (runtime_common.compiler-backend-runtime-fast-alloc-functions
    (& (compiler-backend-current-arena-load "%r8"))
    (& (compiler-backend-runtime-usable-end-offset))
    (& size-reg)
    (& next-reg)
    profile))

(define (compiler-backend-runtime-region-mark-functions) : String
  (runtime_common.compiler-backend-runtime-region-mark-functions
    (compiler-backend-current-arena-load "%rax")))

(define (compiler-backend-runtime-data
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]
  [freestanding : bool]) : String
  (let
    [data : String
      (str_cat.str-cat
        (runtime_common.compiler-backend-runtime-common-data
          features
          (runtime_common.compiler-backend-runtime-arena-poison-data
            (runtime_common.compiler-backend-runtime-arena-debug-text?
              features.arena-debug)))
        (runtime_common.compiler-backend-runtime-null-arena-data
          (and freestanding (not features.arena-debug)))
        "    .section .rodata
.L_tl_main_stack_reservation_msg:
    .ascii \"typelisp runtime: 1 GiB main-stack reservation failed\\n\"
    .set .L_tl_main_stack_reservation_msg_len, . - .L_tl_main_stack_reservation_msg
.L_tl_stack_overflow_msg:
    .ascii \"typelisp runtime: stack overflow\\n\"
    .set .L_tl_stack_overflow_msg_len, . - .L_tl_stack_overflow_msg

    .section .bss
    .balign 8
.L_tl_main_stack_written:
    .zero 8

")]
    (if (runtime_common.compiler-backend-runtime-features-leaf? features 64)
      (sanitize.runtime-sanitize-data data)
      data)))

(define (compiler-backend-runtime-windows-stack-probe) : String
  ;; Two saved registers and the return address separate us from the caller's RSP.
  "    .globl __chkstk
__chkstk:
    pushq %rcx
    pushq %rax
    movq %rax, %rcx
    leaq 24(%rsp), %rax
.L_tl_ck_loop:
    cmpq $4096, %rcx
    jb .L_tl_ck_done
    subq $4096, %rax
    movb $0, (%rax)
    subq $4096, %rcx
    jmp .L_tl_ck_loop
.L_tl_ck_done:
    subq %rcx, %rax
    movb $0, (%rax)
    popq %rax
    popq %rcx
    ret

")

;; The OS command line has at most 32767 UTF-16 code units. Its narrow UTF-8
;; copy plus 32768 pointers fits the 524288-byte boot pool. Decoding compacts
;; bytes with write<=read and retains argv[0] pathname quoting separately.
(define (compiler-backend-runtime-windows-libc-shim-functions
  [startup-profile : bool]
  [init-null-arena : bool]) : String
  (str_cat.str-cat
    (compiler-backend-runtime-windows-stack-probe)
    "    .globl tl_setup_argv
tl_setup_argv:
    pushq %rbp
    movq %rsp, %rbp
    pushq %rbx
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    subq $40, %rsp
    call GetCommandLineA
    movq %rax, %rbx
    xorq %r12, %r12
.L_tl_argv_cmdlen:
    cmpb $0, (%rbx,%r12)
    je .L_tl_argv_cmdlen_done
    incq %r12
    jmp .L_tl_argv_cmdlen
.L_tl_argv_cmdlen_done:
    leaq 1(%r12), %rcx
    subq $32, %rsp
    call .L_tl_boot_alloc
    addq $32, %rsp
    movq %rax, %r13
    xorq %rcx, %rcx
.L_tl_argv_cp:
    cmpq %r12, %rcx
    jge .L_tl_argv_cpd
    movb (%rbx,%rcx), %al
    movb %al, (%r13,%rcx)
    incq %rcx
    jmp .L_tl_argv_cp
.L_tl_argv_cpd:
    movb $0, (%r13,%r12)
    movq $262144, %rcx
    subq $32, %rsp
    call .L_tl_boot_alloc
    addq $32, %rsp
    movq %rax, %r14
    xorq %r15, %r15
    movq %r13, %rbx
.L_tl_argv_scan:
    movb (%rbx), %al
    testb %al, %al
    je .L_tl_argv_done
    cmpb $32, %al
    je .L_tl_argv_skip
    cmpb $9, %al
    jne .L_tl_argv_tokstart
.L_tl_argv_skip:
    incq %rbx
    jmp .L_tl_argv_scan
.L_tl_argv_tokstart:
    movq %r13, (%r14,%r15,8)
    incq %r15
    xorl %r9d, %r9d
.L_tl_argv_tok:
    movb (%rbx), %al
    testb %al, %al
    je .L_tl_argv_final
    cmpb $32, %al
    je .L_tl_argv_space
    cmpb $9, %al
    jne .L_tl_argv_notspace
.L_tl_argv_space:
    testl %r9d, %r9d
    jnz .L_tl_argv_notspace
    incq %rbx
    movb $0, (%r13)
    incq %r13
    jmp .L_tl_argv_scan
.L_tl_argv_notspace:
    cmpq $1, %r15
    je .L_tl_argv_program
    cmpb $92, %al
    jne .L_tl_argv_quote
    xorq %r12, %r12
.L_tl_argv_slashes:
    incq %r12
    incq %rbx
    cmpb $92, (%rbx)
    je .L_tl_argv_slashes
    movq %r12, %r10
    cmpb $34, (%rbx)
    jne .L_tl_argv_copy_slashes
    shrq $1, %r10
.L_tl_argv_copy_slashes:
    testq %r10, %r10
    jz .L_tl_argv_slashes_done
    movb $92, (%r13)
    incq %r13
    decq %r10
    jmp .L_tl_argv_copy_slashes
.L_tl_argv_slashes_done:
    movb (%rbx), %al
    cmpb $34, %al
    jne .L_tl_argv_tok
    testb $1, %r12b
    jnz .L_tl_argv_copy
.L_tl_argv_quote:
    cmpb $34, %al
    jne .L_tl_argv_copy
    testl %r9d, %r9d
    jz .L_tl_argv_toggle
    cmpb $34, 1(%rbx)
    jne .L_tl_argv_toggle
    incq %rbx
    jmp .L_tl_argv_copy
.L_tl_argv_program:
    cmpb $34, %al
    jne .L_tl_argv_copy
.L_tl_argv_toggle:
    xorl $1, %r9d
    incq %rbx
    jmp .L_tl_argv_tok
.L_tl_argv_copy:
    movb %al, (%r13)
    incq %r13
    incq %rbx
    jmp .L_tl_argv_tok
.L_tl_argv_final:
    movb $0, (%r13)
.L_tl_argv_done:
    movq $0, (%r14,%r15,8)
    movq %r15, .L_tl_argc(%rip)
    movq %r14, .L_tl_argv(%rip)
    addq $40, %rsp
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbx
    popq %rbp
    ret

.L_tl_boot_alloc:
    movq tl_boot_off(%rip), %rax
    leaq tl_boot_pool(%rip), %rdx
    addq %rdx, %rax
    addq %rcx, tl_boot_off(%rip)
    ret

    .globl _tl_start
    .seh_proc _tl_start
_tl_start:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
"
    (if startup-profile
      "    leaq .L_tl_startup_profile_process_entry_tick(%rip), %rcx
    call QueryPerformanceCounter
"
      "")
    "    call tl_setup_argv
"
    (if init-null-arena
      "    movb $17, .L_tl_null_arena+48(%rip)
"
      "")
    "    leaq .L_tl_null_arena(%rip), %rax
    movq %rax, %gs:0x28
    leaq .L_tl_stack_overflow_filter(%rip), %rcx
    call SetUnhandledExceptionFilter
    xorl %ecx, %ecx
    call ConvertThreadToFiber
    testq %rax, %rax
    jz .L_tl_main_stack_reservation_failed
    movl $0x10000, %ecx
    movl $0x40000000, %edx
    movl $1, %r8d
    leaq .L_tl_main_fiber(%rip), %r9
    movq $0, 32(%rsp)
    call CreateFiberEx
    testq %rax, %rax
    jz .L_tl_main_stack_reservation_failed
    movq %rax, %rcx
    call SwitchToFiber
    jmp .L_tl_main_stack_reservation_failed

.L_tl_main_stack_reservation_failed:
    movl $-12, %ecx
    call GetStdHandle
    movq %rax, %rcx
    leaq .L_tl_main_stack_reservation_msg(%rip), %rdx
    movl $.L_tl_main_stack_reservation_msg_len, %r8d
    leaq .L_tl_main_stack_written(%rip), %r9
    movq $0, 32(%rsp)
    call WriteFile
    movl $134, %ecx
    call ExitProcess
    .seh_endproc

    .seh_proc .L_tl_main_fiber
.L_tl_main_fiber:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    movl $0x10000, 32(%rsp)
    leaq 32(%rsp), %rcx
    call SetThreadStackGuarantee
    movq .L_tl_argc(%rip), %rcx
    movq .L_tl_argv(%rip), %rdx
    call main
    movq %rax, %rcx
    call ExitProcess
    .seh_endproc

    .seh_proc .L_tl_stack_overflow_filter
.L_tl_stack_overflow_filter:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    movq (%rcx), %rax
    cmpl $0xc00000fd, (%rax)
    jne .L_tl_stack_overflow_continue_search
    movl $-12, %ecx
    call GetStdHandle
    movq %rax, %rcx
    leaq .L_tl_stack_overflow_msg(%rip), %rdx
    movl $.L_tl_stack_overflow_msg_len, %r8d
    leaq .L_tl_main_stack_written(%rip), %r9
    movq $0, 32(%rsp)
    call WriteFile
    movl $134, %ecx
    call ExitProcess
.L_tl_stack_overflow_continue_search:
    xorl %eax, %eax
    addq $40, %rsp
    ret
    .seh_endproc

    .bss
    .balign 8
tl_boot_off:
    .quad 0
tl_boot_pool:
    .space 524288
    .text

    .section .rsrc,\"dr\"
.L_tl_rsrc_base:
    .long 0
    .long 0
    .short 0
    .short 0
    .short 0
    .short 1
    .long 24
    .long 0x80000000 + (.L_tl_rsrc_type - .L_tl_rsrc_base)
.L_tl_rsrc_type:
    .long 0
    .long 0
    .short 0
    .short 0
    .short 0
    .short 1
    .long 1
    .long 0x80000000 + (.L_tl_rsrc_lang - .L_tl_rsrc_base)
.L_tl_rsrc_lang:
    .long 0
    .long 0
    .short 0
    .short 0
    .short 0
    .short 1
    .long 1033
    .long .L_tl_rsrc_data - .L_tl_rsrc_base
.L_tl_rsrc_data:
    .rva .L_tl_manifest
    .long .L_tl_manifest_end - .L_tl_manifest
    .long 0
    .long 0
    .balign 4
.L_tl_manifest:
    .byte 60,63,120,109,108,32,118,101,114,115,105,111,110,61,34,49
    .byte 46,48,34,32,101,110,99,111,100,105,110,103,61,34,85,84
    .byte 70,45,56,34,32,115,116,97,110,100,97,108,111,110,101,61
    .byte 34,121,101,115,34,63,62,13,10,60,97,115,115,101,109,98
    .byte 108,121,32,120,109,108,110,115,61,34,117,114,110,58,115,99
    .byte 104,101,109,97,115,45,109,105,99,114,111,115,111,102,116,45
    .byte 99,111,109,58,97,115,109,46,118,49,34,32,109,97,110,105
    .byte 102,101,115,116,86,101,114,115,105,111,110,61,34,49,46,48
    .byte 34,62,13,10,32,32,60,97,112,112,108,105,99,97,116,105
    .byte 111,110,32,120,109,108,110,115,61,34,117,114,110,58,115,99
    .byte 104,101,109,97,115,45,109,105,99,114,111,115,111,102,116,45
    .byte 99,111,109,58,97,115,109,46,118,51,34,62,13,10,32,32
    .byte 32,32,60,119,105,110,100,111,119,115,83,101,116,116,105,110
    .byte 103,115,62,13,10,32,32,32,32,32,32,60,97,99,116,105
    .byte 118,101,67,111,100,101,80,97,103,101,32,120,109,108,110,115
    .byte 61,34,104,116,116,112,58,47,47,115,99,104,101,109,97,115
    .byte 46,109,105,99,114,111,115,111,102,116,46,99,111,109,47,83
    .byte 77,73,47,50,48,49,57,47,87,105,110,100,111,119,115,83
    .byte 101,116,116,105,110,103,115,34,62,85,84,70,45,56,60,47
    .byte 97,99,116,105,118,101,67,111,100,101,80,97,103,101,62,13
    .byte 10,32,32,32,32,60,47,119,105,110,100,111,119,115,83,101
    .byte 116,116,105,110,103,115,62,13,10,32,32,60,47,97,112,112
    .byte 108,105,99,97,116,105,111,110,62,13,10,60,47,97,115,115
    .byte 101,109,98,108,121,62,13,10
.L_tl_manifest_end:
    .text

"))

(define (compiler-backend-runtime-windows-arena-make-body
  [atomic? : bool]
  [arena-debug : bool]) : String
  (runtime_common.compiler-backend-runtime-sub2
    (str_cat.str-cat
      (if atomic?
        ""
        "    movq %rsi, 40(%rsp)\n")
      "    xorq %rcx, %rcx
    movq RSIZE, %rdx
    movq $0x2000, %r8
    movq $0x4, %r9
    call VirtualAlloc
    testq %rax, %rax
    jz PREFIX_reserve_os_fail
    movq %rax, %rbx
    movq %rbx, %rcx
    movq $0x400000, %rdx
    movq $0x1000, %r8
    movq $0x4, %r9
    call VirtualAlloc
    testq %rax, %rax
    jz PREFIX_initial_commit_os_fail
    movq $0, 0(%rbx)
    movq $0, 32(%rbx)
    movq %rbx, 40(%rbx)
"
      (if atomic?
        "    movq $1, 48(%rbx)\n"
        "    movq $0, 48(%rbx)\n")
      "    movq %rbx, 56(%rbx)
    leaq 72(%rbx), %rcx
    movq %rcx, 8(%rbx)
    movq %rcx, 16(%rbx)
    movq %rbx, %rsi
    addq $0x400000, %rsi
    movq %rsi, 64(%rbx)
    movq %rbx, %rcx
"
      (if atomic?
        "    addq $0x4000000, %rcx\n"
        "    addq 40(%rsp), %rcx\n")
      "    movq %rcx, 24(%rbx)\n"
      (if arena-debug
        "    movq %rbx, %rcx
    call .L_tl_arena_debug_register_root
"
        "    movq %rbx, %rax\n")
      "    add $48, %rsp
    popq %rsi
    popq %rbx
    popq %rbp
    ret
PREFIX_reserve_os_fail:
    call GetLastError
    movl %eax, %eax
    movq %rax, 40(%rsp)
    movq $0, 32(%rsp)
"
      (if atomic?
        "    movq $1, %rcx\n"
        "    xorq %rcx, %rcx\n")
      "    xorq %rdx, %rdx
    movq RSIZE, %r8
    xorq %r9, %r9
    call tl_windows_allocation_abort
    call tl_oom_abort
PREFIX_initial_commit_os_fail:
    call GetLastError
"
      (if atomic?
        "    movl %eax, %esi
    movq %rbx, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    call VirtualFree
    movq %rsi, 40(%rsp)
"
        "    movl %eax, %eax
    movq %rax, 40(%rsp)
    movq %rbx, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    call VirtualFree
")
      "    movq $0, 32(%rsp)\n"
      (if atomic?
        "    movq $1, %rcx\n"
        "    xorq %rcx, %rcx\n")
      "    movq $1, %rdx
    movq $0x400000, %r8
    movq RSIZE, %r9
    call tl_windows_allocation_abort
    call tl_oom_abort

")
    "PREFIX"
    (if atomic?
      ".L_tl_arena_make_atomic_win"
      ".L_tl_arena_make_win")
    "RSIZE"
    (if atomic?
      "$0x4000000"
      "%rsi")))

(define (compiler-backend-runtime-windows-arena-functions-base
  [profile : bool]
  [arena-debug : bool]) : String
  (str_cat.str-cat
    (runtime_common.compiler-backend-runtime-arena-basic-functions
      "%rcx"
      (& (compiler-backend-current-arena-load "%rax"))
      (& (compiler-backend-current-arena-store "%rcx"))
      false)
    "    .globl tl_arena_make
tl_arena_make:
    push %rbp
    mov %rsp, %rbp
    push %rbx
    push %rsi
    sub $48, %rsp
    movq $0x4000000, %rsi
    jmp .L_tl_arena_make_win_sized

    .globl tl_arena_make_small
tl_arena_make_small:
    push %rbp
    mov %rsp, %rbp
    push %rbx
    push %rsi
    sub $48, %rsp
    movq $0x1000000, %rsi
.L_tl_arena_make_win_sized:
"
    (compiler-backend-runtime-windows-arena-make-body false arena-debug)
    "    .globl tl_arena_make_atomic
tl_arena_make_atomic:
    push %rbp
    mov %rsp, %rbp
    push %rbx
    push %rsi
    sub $48, %rsp
"
    (compiler-backend-runtime-windows-arena-make-body true arena-debug)
    "    .globl tl_arena_destroy
tl_arena_destroy:
    push %rbp
    mov %rsp, %rbp
    push %rbx
    push %rsi
    push %r12
    sub $40, %rsp
    movq %rcx, %rsi
    xorq %r12, %r12
    testq %rsi, %rsi
    jz .L_tl_arena_destroy_win_active_done
    movq 40(%rsi), %r12
    testq %r12, %r12
    jz .L_tl_arena_destroy_win_loop
"
    (if arena-debug
      "    testq $8, 48(%r12)
    jz .L_tl_arena_destroy_win_debug_guard_done
    call tl_arena_debug_destroy_abort
.L_tl_arena_destroy_win_debug_guard_done:
    movq %r12, %rcx
    call .L_tl_arena_debug_unregister_root
"
      "")
    "    movq 56(%r12), %rsi
    testq %rsi, %rsi
    jnz .L_tl_arena_destroy_win_head_ready
    movq %r12, %rsi
.L_tl_arena_destroy_win_head_ready:
.L_tl_arena_destroy_win_retired_ready:
    movq 32(%r12), %r12
.L_tl_arena_destroy_win_loop:
    testq %rsi, %rsi
    jz .L_tl_arena_destroy_win_active_done
    movq 0(%rsi), %rbx
"
    (runtime_common.compiler-backend-runtime-profile-live-sub
      "%rsi"
      "%r10"
      profile)
    "    movq %rsi, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    call VirtualFree
    movq %rbx, %rsi
    jmp .L_tl_arena_destroy_win_loop
.L_tl_arena_destroy_win_active_done:
    movq %r12, %rsi
.L_tl_arena_destroy_win_retired_loop:
    testq %rsi, %rsi
    jz .L_tl_arena_destroy_win_done
    movq 32(%rsi), %rbx
    movq %rsi, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    call VirtualFree
    movq %rbx, %rsi
    jmp .L_tl_arena_destroy_win_retired_loop
.L_tl_arena_destroy_win_done:
    add $40, %rsp
    popq %r12
    popq %rsi
    popq %rbx
    popq %rbp
    ret

"))

(define (compiler-backend-runtime-windows-arena-functions
  [profile : bool]
  [arena-debug : bool]) : String
  (str_cat.str-cat
    (if arena-debug
      (runtime_common.compiler-backend-runtime-arena-debug-functions
        "%rcx"
        "%rdx"
        "_win"
        false)
      "")
    (compiler-backend-runtime-windows-arena-functions-base profile arena-debug)))

(define (win-alloc-pfx [aligned? : bool] [atomic? : bool]) : String
  (if aligned?
    (if atomic?
      ".L_tl_alloc_aligned_win_atomic"
      ".L_tl_alloc_aligned_win")
    (if atomic?
      ".L_tl_alloc_atomic"
      ".L_tl_alloc")))

(define (win-alloc-reserve-commit [aligned? : bool] [atomic? : bool]) : String
  (let
    [pfx : String (win-alloc-pfx aligned? atomic?)]
    [covf : String
      (if aligned?
        (str_cat.str-cat (win-alloc-pfx aligned? atomic?) "_initial_fail")
        (if atomic?
          ".L_tl_alloc_atomic_commit_failed"
          ".L_tl_alloc_abort"))]
    (runtime_common.compiler-backend-runtime-sub2
      (runtime_common.compiler-backend-runtime-sub3
        (runtime_common.compiler-backend-runtime-sub2
          (str_cat.str-cat
            (if aligned?
              "    movq -8(%rbp), %r10
    addq -16(%rbp), %r10
    jc ABORT
    addq $72, %r10
    jc ABORT
    movq $0x4000000, %rdx
    cmpq %rdx, %r10
    ja PREFIX_len_ready
    movq %rdx, %r10
"
              "    movq %r11, -8(%rbp)
    movq $0x4000000, %rdx
    movq %r11, %rax
    addq $72, %rax
    jc ABORT
    cmpq %rdx, %rax
    jbe PREFIX_len_ready
    movq %rax, %rdx
")
            "PREFIX_len_ready:
    movq LREG, RSLOT
    xorq %rcx, %rcx
"
            (if aligned?
              "    movq %r10, %rdx\n"
              "")
            "    movq $0x2000, %r8
    movq $4, %r9
    call VirtualAlloc
    testq %rax, %rax
    jz PREFIX"
            (if aligned?
              "_reserve_fail\n"
              "_reserve_os_fail\n")
            "    movq %rax, BSLOT\n"
            (if aligned?
              "    movq -8(%rbp), %r10
    addq -16(%rbp), %r10
    jc COVF
    addq $72, %r10
    jc COVF
"
              "    movq -8(%rbp), %r11
    movq %r11, %rdx
    addq $72, %rdx
    jc COVF
")
            "    cmpq $0x400000, LREG
    jae PREFIX_commit_len_ready
    movq $0x400000, LREG
PREFIX_commit_len_ready:
    cmpq RSLOT, LREG
    jbe PREFIX_commit_len_capped
    movq RSLOT, LREG
PREFIX_commit_len_capped:
    movq LREG, CSLOT
    movq BSLOT, %rcx
"
            (if aligned?
              "    movq %r10, %rdx\n"
              "")
            "    movq $0x1000, %r8
    movq $4, %r9
    call VirtualAlloc
    testq %rax, %rax
    jz PREFIX"
            (if aligned?
              "_initial_fail\n"
              "_initial_commit_os_fail\n"))
          "ABORT"
          (if aligned?
            (if atomic?
              ".L_tl_alloc_aligned_win_abort_locked"
              ".L_tl_alloc_aligned_win_abort")
            (if atomic?
              ".L_tl_alloc_atomic_abort_locked"
              ".L_tl_alloc_abort"))
          "COVF"
          (& covf))
        "PREFIX"
        (& pfx)
        "LREG"
        (if aligned?
          "%r10"
          "%rdx")
        "RSLOT"
        (if aligned?
          "-32(%rbp)"
          "-16(%rbp)"))
      "BSLOT"
      (if aligned?
        "-40(%rbp)"
        "-32(%rbp)")
      "CSLOT"
      (if aligned?
        "-48(%rbp)"
        "-40(%rbp)"))))

(define (win-alloc-os-fails [aligned? : bool] [atomic? : bool]) : String
  (let
    [unlock : String
      (if atomic?
        (if aligned?
          "    movq -24(%rbp), %r10
    movq $1, 48(%r10)
    movq $1, %rcx
"
          "    movq -24(%rbp), %rax
    movq $1, 48(%rax)
    movq $1, %rcx
")
        "    xorq %rcx, %rcx\n")]
    (runtime_common.compiler-backend-runtime-sub3
      (runtime_common.compiler-backend-runtime-sub3
        (str_cat.str-cat
          "PREFIX"
          (if aligned?
            "_reserve_fail:\n"
            "_reserve_os_fail:\n")
          "    call GetLastError
    movl %eax, %eax
    movq %rax, 40(%rsp)
    movq $0, 32(%rsp)
UNLOCK    xorq %rdx, %rdx
    movq RSLOT, %r8
    xorq %r9, %r9
    call tl_windows_allocation_abort
    jmp ABORT
PREFIX"
          (if aligned?
            "_initial_fail:\n"
            "_initial_commit_os_fail:\n")
          "    call GetLastError
    movl %eax, %eax
    movq %rax, ESLOT
    movq BSLOT, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    call VirtualFree
    movq ESLOT, %rax
"
          (if aligned?
            ""
            "    movq -40(%rbp), %r8\n")
          "    movq %rax, 40(%rsp)
    movq $0, 32(%rsp)
UNLOCK    movq $1, %rdx
"
          (if aligned?
            "    movq -48(%rbp), %r8\n"
            "")
          "    movq RSLOT, %r9
    call tl_windows_allocation_abort
"
          (if (and aligned? (not atomic?))
            ""
            "    jmp ABORT\n"))
        "PREFIX"
        (& (win-alloc-pfx aligned? atomic?))
        "ABORT"
        (if aligned?
          ".L_tl_alloc_aligned_win_abort"
          ".L_tl_alloc_abort")
        "UNLOCK"
        (& unlock))
      "RSLOT"
      (if aligned?
        "-32(%rbp)"
        "-16(%rbp)")
      "BSLOT"
      (if aligned?
        "-40(%rbp)"
        "-32(%rbp)")
      "ESLOT"
      (if aligned?
        "-64(%rbp)"
        "-48(%rbp)"))))

(define (win-aligned-round [src : (& str)] [dst : (& str)] [locked? : bool]) : String
  (runtime_common.compiler-backend-runtime-sub3
    "    movq SRC, DST
    addq -16(%rbp), DST
    jc ABORT
    movq -16(%rbp), %r10
    notq %r10
    andq %r10, DST
    movq DST, -56(%rbp)
    movq DST, %r10
    addq -8(%rbp), %r10
    jc ABORT
"
    "SRC"
    src
    "DST"
    dst
    "ABORT"
    (if locked?
      ".L_tl_alloc_aligned_win_abort_locked"
      ".L_tl_alloc_aligned_win_abort")))

(define (compiler-backend-runtime-windows-alloc-functions-base
  [profile : bool]
  [arena-debug : bool]) : String
  (let
    [fast-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%r11"
        ".L_tl_alloc_profile_win_fast_done"
        profile)]
    [atomic-fast-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%r11"
        ".L_tl_alloc_profile_win_atomic_fast_done"
        profile)]
    [atomic-locked-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%r11"
        ".L_tl_alloc_profile_win_atomic_locked_done"
        profile)]
    [atomic-new-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%r11"
        ".L_tl_alloc_profile_win_atomic_new_done"
        profile)]
    [new-profile : String
      (runtime_common.compiler-backend-runtime-profile-alloc-account
        "%r11"
        ".L_tl_alloc_profile_win_new_done"
        profile)]
    (str_cat.str-cat
      (compiler-backend-runtime-fast-alloc-functions "%rcx" "%r10" profile)
      "# Commit through REQUIRED-END inside ARENA in 4 MiB increments.
# rcx=arena, rdx=required-end, rax=1 success / 0 failure.
.L_tl_alloc_win_commit_to:
    push %rbp
    mov %rsp, %rbp
    push %rbx
    push %rsi
    sub $48, %rsp
    movq %rcx, %rbx
    movq %rdx, %rsi
    subq %rbx, %rsi
    addq $0x3fffff, %rsi
    jc .L_tl_alloc_win_commit_fail
    andq $-0x400000, %rsi
    addq %rbx, %rsi
    jc .L_tl_alloc_win_commit_fail
    cmpq 24(%rbx), %rsi
    jbe .L_tl_alloc_win_commit_end_ready
    movq 24(%rbx), %rsi
.L_tl_alloc_win_commit_end_ready:
    movq 64(%rbx), %rcx
    cmpq %rcx, %rsi
    jbe .L_tl_alloc_win_commit_done
    movq %rsi, %rdx
    subq %rcx, %rdx
    movq $0x1000, %r8
    movq $0x4, %r9
    call VirtualAlloc
    testq %rax, %rax
    jz .L_tl_alloc_win_commit_os_fail
    movq %rsi, 64(%rbx)
.L_tl_alloc_win_commit_done:
    movq $1, %rax
    jmp .L_tl_alloc_win_commit_return
.L_tl_alloc_win_commit_os_fail:
    call GetLastError
    movl %eax, %eax
    movq %rax, 40(%rsp)
    movq 64(%rbx), %rax
    subq %rbx, %rax
    movq %rax, 32(%rsp)
    movq %rsi, %r8
    subq 64(%rbx), %r8
    movq 24(%rbx), %r9
    subq %rbx, %r9
    movq 48(%rbx), %rcx
    andq $1, %rcx
    movq $2, %rdx
    call tl_windows_allocation_abort
.L_tl_alloc_win_commit_fail:
    xorq %rax, %rax
.L_tl_alloc_win_commit_return:
    add $48, %rsp
    popq %rsi
    popq %rbx
    popq %rbp
    ret

    .globl tl_alloc
tl_alloc:
    testq %rcx, %rcx
    jnz .L_tl_alloc_win_size_ready
    movq $1, %rcx
.L_tl_alloc_win_size_ready:
    addq $7, %rcx
    jc .L_tl_alloc_enter_abort
    andq $-8, %rcx
    movq %rcx, %r11
    movq %gs:0x28, %r8
    movq 56(%r8), %r9
    testq $1, 48(%r8)
    jnz .L_tl_alloc_win_atomic
.L_tl_alloc_win_ordinary_retry:
    movq 16(%r9), %r10
    movq %r10, %rax
    addq %r11, %r10
    jc .L_tl_alloc_enter_abort
    cmpq 24(%r9), %r10
    ja .L_tl_alloc_new_arena_entry
    cmpq 64(%r9), %r10
    ja .L_tl_alloc_commit_arena_entry
    movq %r10, 16(%r9)
"
      fast-profile
      "    ret
.L_tl_alloc_win_atomic:
    testb $16, 48(%r8)
    jnz .L_tl_alloc_new_arena_entry
    movq %r8, %r9
    movq 56(%r9), %r8
    movq 16(%r8), %rax
.L_tl_alloc_win_atomic_cas:
    movq %rax, %r10
    addq %r11, %r10
    jc .L_tl_alloc_enter_abort
    cmpq 24(%r8), %r10
    ja .L_tl_alloc_atomic_new_arena_entry
    cmpq 64(%r8), %r10
    ja .L_tl_alloc_atomic_new_arena_entry
    lock cmpxchgq %r10, 16(%r8)
    jne .L_tl_alloc_win_atomic_cas
"
      atomic-fast-profile
      "    ret
.L_tl_alloc_commit_arena_entry:
    push %rbp
    mov %rsp, %rbp
    sub $80, %rsp
    movq %r11, -8(%rbp)
    movq %r9, -16(%rbp)
    movq %r9, %rcx
    movq %r10, %rdx
    call .L_tl_alloc_win_commit_to
    testq %rax, %rax
    jz .L_tl_alloc_abort
    movq -8(%rbp), %r11
    movq -16(%rbp), %r9
    mov %rbp, %rsp
    pop %rbp
    jmp .L_tl_alloc_win_ordinary_retry
.L_tl_alloc_atomic_new_arena_entry:
    push %rbp
    mov %rsp, %rbp
    sub $80, %rsp
    jmp .L_tl_alloc_atomic_new_arena
.L_tl_alloc_new_arena_entry:
    push %rbp
    mov %rsp, %rbp
    sub $80, %rsp
    jmp .L_tl_alloc_new_arena
.L_tl_alloc_enter_abort:
    push %rbp
    mov %rsp, %rbp
    sub $80, %rsp
    jmp .L_tl_alloc_abort
.L_tl_alloc_atomic_new_arena:
    movq %r9, -24(%rbp)
"
      (runtime_common.rt-atomic-spinlock ".L_tl_alloc_atomic" true)
      "    movq %rax, %r10
    addq %r11, %r10
    jc .L_tl_alloc_atomic_abort_locked
    cmpq 24(%r8), %r10
    ja .L_tl_alloc_atomic_map
    cmpq 64(%r8), %r10
    ja .L_tl_alloc_atomic_commit
    lock cmpxchgq %r10, 16(%r8)
    jne .L_tl_alloc_atomic_locked_cas
    movq $1, 48(%r9)
"
      atomic-locked-profile
      "    mov %rbp, %rsp
    pop %rbp
    ret
.L_tl_alloc_atomic_commit:
    movq %r11, -8(%rbp)
    movq %r8, -16(%rbp)
    movq %r8, %rcx
    movq %r10, %rdx
    call .L_tl_alloc_win_commit_to
    testq %rax, %rax
    jz .L_tl_alloc_atomic_commit_failed
    movq -24(%rbp), %r9
    movq -16(%rbp), %r8
    movq -8(%rbp), %r11
    movq 16(%r8), %rax
    jmp .L_tl_alloc_atomic_locked_cas
.L_tl_alloc_atomic_commit_failed:
    movq -24(%rbp), %r9
.L_tl_alloc_atomic_abort_locked:
    movq $1, 48(%r9)
    jmp .L_tl_alloc_abort
.L_tl_alloc_atomic_map:
"
      (win-alloc-reserve-commit false true)
      "    movq -24(%rbp), %r9
    movq -32(%rbp), %rax
    movq -16(%rbp), %rdx
    movq -8(%rbp), %r11
    movq %rax, %rcx
    addq %rdx, %rcx
    jc .L_tl_alloc_atomic_commit_failed
    movq 56(%r9), %r8
    movq %r8, 0(%rax)
    leaq 72(%rax), %r8
    movq %r8, 8(%rax)
    movq %r8, 16(%rax)
    movq %rcx, 24(%rax)
    movq $0, 32(%rax)
    movq %r9, 40(%rax)
    movq $1, 48(%rax)
    movq $0, 56(%rax)
    movq -40(%rbp), %rdx
    addq %rax, %rdx
    movq %rdx, 64(%rax)
    movq %r8, %r10
    addq %r11, %r10
    jc .L_tl_alloc_atomic_commit_failed
    movq %r10, 16(%rax)
    movq %rax, 56(%r9)
    movq $1, 48(%r9)
    movq %r8, %rax
"
      atomic-new-profile
      "    mov %rbp, %rsp
    pop %rbp
    ret
"
      (win-alloc-os-fails false true)
      ".L_tl_alloc_new_arena:\n"
      (win-alloc-reserve-commit false false)
      "    movq -32(%rbp), %rax
    movq -16(%rbp), %rdx
    movq -8(%rbp), %r11
    movq %rax, %rcx
    addq %rdx, %rcx
    jc .L_tl_alloc_abort
    movq %gs:0x28, %r8
    movq %r8, -48(%rbp)
    leaq 72(%rax), %r8
    movq %r8, 8(%rax)
    movq %r8, 16(%rax)
    movq %rcx, 24(%rax)
    movq $0, 32(%rax)
    movq -48(%rbp), %r8
    testb $16, 48(%r8)
    jnz .L_tl_alloc_win_root_self
    movq 56(%r8), %r10
    jmp .L_tl_alloc_win_root_ready
.L_tl_alloc_win_root_self:
"
      (compiler-backend-runtime-windows-register-root-hook arena-debug)
      "    xorq %r10, %r10
    movq %rax, %r8
.L_tl_alloc_win_root_ready:
    movq %r10, 0(%rax)
    movq %r8, 40(%rax)
    movq $0, 48(%rax)
    movq %rax, 56(%r8)
    movq %r8, %gs:0x28
    movq -40(%rbp), %rdx
    addq %rax, %rdx
    movq %rdx, 64(%rax)
    movq 8(%rax), %r8
    movq %r8, %r10
    addq %r11, %r10
    jc .L_tl_alloc_abort
    movq %r10, 16(%rax)
    movq %r8, %rax
"
      new-profile
      "
    mov %rbp, %rsp
    pop %rbp
    ret
"
      (win-alloc-os-fails false false)
      ".L_tl_alloc_abort:
    sub $32, %rsp
    call tl_oom_abort

")))

(define (compiler-backend-runtime-windows-aligned-alloc-functions-base
  [profile : bool]
  [arena-debug : bool]) : String
  (let
    [ordinary-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_win_fast_done"
        profile
        "%r11")]
    [atomic-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_win_atomic_done"
        profile
        "%r11")]
    [atomic-locked-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_win_atomic_locked_done"
        profile
        "%r11")]
    [atomic-new-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_win_atomic_new_done"
        profile
        "%r11")]
    [new-profile : String
      (runtime_common.compiler-backend-runtime-profile-aligned-alloc-account
        "%rdx"
        "%r10"
        ".L_tl_alloc_aligned_profile_win_new_done"
        profile
        "%r11")]
    (str_cat.str-cat
      "    .globl tl_alloc_aligned
tl_alloc_aligned:
    pushq %rbp
    movq %rsp, %rbp
    subq $112, %rsp
    testq %rcx, %rcx
    js .L_tl_alloc_aligned_win_abort
    jnz .L_tl_alloc_aligned_win_size_ready
    movq $1, %rcx
.L_tl_alloc_aligned_win_size_ready:
    addq $7, %rcx
    jc .L_tl_alloc_aligned_win_abort
    jo .L_tl_alloc_aligned_win_abort
    andq $-8, %rcx
    movq %rcx, -8(%rbp)
    testq %rdx, %rdx
    jz .L_tl_alloc_aligned_win_abort
    cmpq $4096, %rdx
    ja .L_tl_alloc_aligned_win_abort
    movq %rdx, %r11
    decq %r11
    testq %rdx, %r11
    jnz .L_tl_alloc_aligned_win_abort
    movq %r11, -16(%rbp)
    movq %gs:0x28, %r8
    movq 56(%r8), %r9
    testq $1, 48(%r8)
    jnz .L_tl_alloc_aligned_win_atomic
.L_tl_alloc_aligned_win_ordinary_retry:
    movq 16(%r9), %r11
"
      (win-aligned-round "%r11" "%rax" false)
      "    cmpq 24(%r9), %r10
    ja .L_tl_alloc_aligned_win_new_arena
    cmpq 64(%r9), %r10
    ja .L_tl_alloc_aligned_win_commit
    movq %r10, 16(%r9)
    subq %r11, %r10
    movq -8(%rbp), %rdx
"
      ordinary-profile
      "    movq -56(%rbp), %rax
    movq %rbp, %rsp
    popq %rbp
    ret
.L_tl_alloc_aligned_win_commit:
    movq %r9, -24(%rbp)
    movq %r9, %rcx
    movq %r10, %rdx
    call .L_tl_alloc_win_commit_to
    testq %rax, %rax
    jz .L_tl_alloc_aligned_win_abort
    movq -24(%rbp), %r9
    jmp .L_tl_alloc_aligned_win_ordinary_retry
.L_tl_alloc_aligned_win_atomic:
    testb $16, 48(%r8)
    jnz .L_tl_alloc_aligned_win_new_arena
    movq %r8, -24(%rbp)
    movq 56(%r8), %r8
    movq 16(%r8), %rax
.L_tl_alloc_aligned_win_atomic_cas:
"
      (win-aligned-round "%rax" "%r11" false)
      "    cmpq 24(%r8), %r10
    ja .L_tl_alloc_aligned_win_atomic_slow
    cmpq 64(%r8), %r10
    ja .L_tl_alloc_aligned_win_atomic_slow
    lock cmpxchgq %r10, 16(%r8)
    jne .L_tl_alloc_aligned_win_atomic_cas
    subq %rax, %r10
    movq -8(%rbp), %rdx
"
      (str_cat.str-cat
        atomic-profile
        "    movq -56(%rbp), %rax
    movq %rbp, %rsp
    popq %rbp
    ret
.L_tl_alloc_aligned_win_atomic_slow:
"
        (runtime_common.rt-atomic-spinlock
          ".L_tl_alloc_aligned_win_atomic"
          true)
        (win-aligned-round "%rax" "%r11" true)
        "    cmpq 24(%r8), %r10
    ja .L_tl_alloc_aligned_win_atomic_map
    cmpq 64(%r8), %r10
    ja .L_tl_alloc_aligned_win_atomic_commit
    lock cmpxchgq %r10, 16(%r8)
    jne .L_tl_alloc_aligned_win_atomic_locked_cas
    movq $1, 48(%r9)
    subq %rax, %r10
    movq -8(%rbp), %rdx
"
        atomic-locked-profile
        "    movq -56(%rbp), %rax
    movq %rbp, %rsp
    popq %rbp
    ret
.L_tl_alloc_aligned_win_atomic_commit:
    movq %r8, -32(%rbp)
    movq %r8, %rcx
    movq %r10, %rdx
    call .L_tl_alloc_win_commit_to
    testq %rax, %rax
    jz .L_tl_alloc_aligned_win_abort_locked_reload
    movq -24(%rbp), %r9
    movq -32(%rbp), %r8
    movq 16(%r8), %rax
    jmp .L_tl_alloc_aligned_win_atomic_locked_cas
.L_tl_alloc_aligned_win_abort_locked_reload:
    movq -24(%rbp), %r9
.L_tl_alloc_aligned_win_abort_locked:
    movq $1, 48(%r9)
    jmp .L_tl_alloc_aligned_win_abort
.L_tl_alloc_aligned_win_atomic_map:
"
        (win-alloc-reserve-commit true true)
        "    movq -40(%rbp), %rax
    movq -24(%rbp), %r9
    movq %rax, %r11
    addq -32(%rbp), %r11
    jc .L_tl_alloc_aligned_win_abort_locked
    movq %r11, -64(%rbp)
    movq 56(%r9), %r8
    movq %r8, 0(%rax)
    movq %r9, 40(%rax)
    movq $1, 48(%rax)
    movq $0, 32(%rax)
    movq $0, 56(%rax)
    leaq 72(%rax), %rcx
    movq %rcx, 8(%rax)
    movq -64(%rbp), %r10
    movq %r10, 24(%rax)
    movq -48(%rbp), %r10
    addq %rax, %r10
    movq %r10, 64(%rax)
"
        (win-aligned-round "%rcx" "%r11" true)
        "    movq %r10, 16(%rax)
    movq %rax, 56(%r9)
    movq $1, 48(%r9)
    subq %rcx, %r10
    movq -8(%rbp), %rdx
"
        (str_cat.str-cat
          atomic-new-profile
          "    movq -56(%rbp), %rax
    movq %rbp, %rsp
    popq %rbp
    ret
"
          (win-alloc-os-fails true true)
          ".L_tl_alloc_aligned_win_new_arena:\n"
          (win-alloc-reserve-commit true false)
          "    movq -40(%rbp), %rax
    movq %rax, %r11
    addq -32(%rbp), %r11
    jc .L_tl_alloc_aligned_win_abort
    movq %r11, -64(%rbp)
    movq %gs:0x28, %r8
    testb $16, 48(%r8)
    jnz .L_tl_alloc_aligned_win_root_self
    movq 56(%r8), %r9
    jmp .L_tl_alloc_aligned_win_root_ready
.L_tl_alloc_aligned_win_root_self:
"
          (compiler-backend-runtime-windows-register-root-hook arena-debug)
          "    xorq %r9, %r9
    movq %rax, %r8
.L_tl_alloc_aligned_win_root_ready:
    movq %r9, 0(%rax)
    movq %r8, 40(%rax)
    movq $0, 48(%rax)
    movq $0, 32(%rax)
    movq %rax, 56(%r8)
    leaq 72(%rax), %rcx
    movq %rcx, 8(%rax)
    movq -64(%rbp), %r10
    movq %r10, 24(%rax)
    movq -48(%rbp), %r10
    addq %rax, %r10
    movq %r10, 64(%rax)
"
          (win-aligned-round "%rcx" "%r11" false)
          "    movq %r10, 16(%rax)
    movq %r8, %gs:0x28
    subq %rcx, %r10
    movq -8(%rbp), %rdx
"
          new-profile
          "    movq -56(%rbp), %rax
    movq %rbp, %rsp
    popq %rbp
    ret
"
          (win-alloc-os-fails true false)
          ".L_tl_alloc_aligned_win_abort:
    call tl_oom_abort

")))))

;; The arena-debug root registration after a fresh arena is reserved (%rax).
(define (compiler-backend-runtime-windows-register-root-hook
  [arena-debug : bool]) : String
  (if arena-debug
    "    movq %rax, %rcx
    call .L_tl_arena_debug_register_root
"
    ""))

;; Rewinding a non-atomic arena marks it as reused with flags bit 2 (bit 0 is
;; the atomic flag, which runs a 1/3 lock protocol and is left untouched);
;; tl_array_zero consults that bit to skip its fill only for virgin arenas.
(define (compiler-backend-runtime-windows-region-reset-functions
  [profile : bool]
  [arena-debug : bool]) : String
  (str_cat.str-cat
    "    .globl tl_region_reset
tl_region_reset:
    push %rbp
    mov %rsp, %rbp
    push %rbx
    push %r12
    push %r13
    push %r14
    movq %rcx, %r12
    testq %r12, %r12
    jz .L_tl_region_reset_win_all
    movq %gs:0x28, %r13
    testb $16, 48(%r13)
    jnz .L_tl_region_reset_win_invalid
"
    (if arena-debug
      "    testq $8, 48(%r13)
    jz .L_tl_region_reset_win_mark_debug_guard_done
    subq $32, %rsp
    call tl_arena_debug_reset_abort
.L_tl_region_reset_win_mark_debug_guard_done:
"
      "")
    "    movq %r13, %r11
    movq 56(%r11), %r13
.L_tl_region_reset_win_find:
    movq 8(%r13), %rax
    cmpq %rax, %r12
    jb .L_tl_region_reset_win_next
    movq 24(%r13), %rax
    cmpq %rax, %r12
    jbe .L_tl_region_reset_win_found
.L_tl_region_reset_win_next:
    movq 0(%r13), %r13
    testq %r13, %r13
    jnz .L_tl_region_reset_win_find
    jmp .L_tl_region_reset_win_invalid
.L_tl_region_reset_win_invalid:
    sub $32, %rsp
    call tl_region_abort
.L_tl_region_reset_win_found:
    movq %r11, %r14
    movq 56(%r14), %r14
.L_tl_region_reset_win_drop:
    cmpq %r13, %r14
    je .L_tl_region_reset_win_restore
    movq 0(%r14), %rbx
"
    (runtime_common.compiler-backend-runtime-profile-live-sub
      "%r14"
      "%rax"
      profile)
    "    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    jne .L_tl_region_reset_win_retire
    movq %r14, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    sub $32, %rsp
    call VirtualFree
    add $32, %rsp
    testq %rax, %rax
    jnz .L_tl_region_reset_win_drop_next
.L_tl_region_reset_win_retire:
    movq 40(%r13), %r11
    movq 32(%r11), %rax
    movq %rax, 32(%r14)
    movq $0, 0(%r14)
    movq %r14, 32(%r11)
.L_tl_region_reset_win_drop_next:
    movq %rbx, %r14
    jmp .L_tl_region_reset_win_drop
.L_tl_region_reset_win_restore:
    movq 40(%r13), %r11
"
    (runtime_common.compiler-backend-runtime-profile-live-rewind
      "%r13"
      "%r12"
      "%rax"
      profile)
    "    cmpq $0, .L_tl_arena_poison_enabled(%rip)
    jne .L_tl_region_reset_win_decommit_done
    movq %r12, %rbx
    subq %r13, %rbx
    addq $0x3fffff, %rbx
    andq $-0x400000, %rbx
    cmpq $0x400000, %rbx
    jae .L_tl_region_reset_win_retain_ready
    movq $0x400000, %rbx
.L_tl_region_reset_win_retain_ready:
    addq %r13, %rbx
    cmpq 64(%r13), %rbx
    jae .L_tl_region_reset_win_decommit_done
    movq %rbx, %rcx
    movq 64(%r13), %rdx
    subq %rcx, %rdx
    movq $0x4000, %r8
    sub $32, %rsp
    call VirtualFree
    add $32, %rsp
    testq %rax, %rax
    jz .L_tl_region_reset_win_decommit_done
    movq %rbx, 64(%r13)
.L_tl_region_reset_win_decommit_done:
    movq 40(%r13), %r11
    testq $1, 48(%r13)
    jnz .L_tl_region_reset_win_reused_ready
    orq $4, 48(%r13)
.L_tl_region_reset_win_reused_ready:
    movq %r12, 16(%r13)
    movq %r13, 56(%r11)
    jmp .L_tl_region_reset_win_done
.L_tl_region_reset_win_all:
    movq %gs:0x28, %r14
    testb $16, 48(%r14)
    cmovnzq .L_tl_null_arena(%rip), %r14
"
    (if arena-debug
      "    testq %r14, %r14
    jz .L_tl_region_reset_win_all_debug_guard_done
    movq 40(%r14), %r11
    testq $8, 48(%r11)
    jz .L_tl_region_reset_win_all_debug_guard_done
    subq $32, %rsp
    call tl_arena_debug_reset_abort
.L_tl_region_reset_win_all_debug_guard_done:
    testq %r14, %r14
    jz .L_tl_region_reset_win_all_debug_unregister_done
    movq %r11, %rcx
    subq $32, %rsp
    call .L_tl_arena_debug_unregister_root
    addq $32, %rsp
.L_tl_region_reset_win_all_debug_unregister_done:
"
      "")
    "    leaq .L_tl_null_arena(%rip), %r12
    movq %r12, %gs:0x28
    xorq %r12, %r12
    testq %r14, %r14
    jz .L_tl_region_reset_win_done
    movq 40(%r14), %r12
    testq %r12, %r12
    jz .L_tl_region_reset_win_all_drop
    movq 56(%r12), %r14
    testq %r14, %r14
    jnz .L_tl_region_reset_win_all_head_ready
    movq %r12, %r14
.L_tl_region_reset_win_all_head_ready:
.L_tl_region_reset_win_all_retired_ready:
    movq 32(%r12), %r12
.L_tl_region_reset_win_all_drop:
    testq %r14, %r14
    jz .L_tl_region_reset_win_all_retired
    movq 0(%r14), %rbx
"
    (runtime_common.compiler-backend-runtime-profile-live-sub
      "%r14"
      "%rax"
      profile)
    "    movq %r14, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    sub $32, %rsp
    call VirtualFree
    add $32, %rsp
    movq %rbx, %r14
    jmp .L_tl_region_reset_win_all_drop
.L_tl_region_reset_win_all_retired:
    movq %r12, %r14
.L_tl_region_reset_win_all_retired_drop:
    testq %r14, %r14
    jz .L_tl_region_reset_win_done
    movq 32(%r14), %rbx
    movq %r14, %rcx
    xorq %rdx, %rdx
    movq $0x8000, %r8
    sub $32, %rsp
    call VirtualFree
    add $32, %rsp
    movq %rbx, %r14
    jmp .L_tl_region_reset_win_all_retired_drop
.L_tl_region_reset_win_done:
    pop %r14
    pop %r13
    pop %r12
    pop %rbx
    pop %rbp
    ret

"))

(define (compiler-backend-runtime-windows-thread-functions) : String
  "    .data
    .globl tl_thread_entry_ptr
    .balign 8
tl_thread_entry_ptr:
    .quad .L_tl_thread_entry

    .text
    .seh_proc .L_tl_thread_entry
.L_tl_thread_entry:
    pushq %rsi
    .seh_pushreg %rsi
    pushq %rdi
    .seh_pushreg %rdi
    pushq %r12
    .seh_pushreg %r12
    pushq %r13
    .seh_pushreg %r13
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    leaq .L_tl_null_arena(%rip), %rax
    movq %rax, %gs:0x28
    movq (%rcx), %r11
    movq 8(%rcx), %rdx
    movq 16(%rcx), %r12
    movq 24(%rcx), %r13
    movl $1, (%r13)
    movq 8(%r11), %rcx
    call *(%r11)
    movq %rax, (%r12)
    addq $40, %rsp
    popq %r13
    popq %r12
    popq %rdi
    popq %rsi
    ret
    .seh_endproc

")

(define (compiler-backend-runtime-windows-backtrace-functions) : String
  "    .globl tl_backtrace_map_begin
tl_backtrace_map_begin:
    leaq tl_backtrace_map_data_begin(%rip), %rax
    ret

    .globl tl_backtrace_map_end
tl_backtrace_map_end:
    leaq tl_backtrace_map_data_end(%rip), %rax
    ret

    .globl tl_backtrace_string_begin
tl_backtrace_string_begin:
    leaq tl_backtrace_string_data_begin(%rip), %rax
    ret

    .globl tl_backtrace_string_end
tl_backtrace_string_end:
    leaq tl_backtrace_string_data_end(%rip), %rax
    ret

")

;; This is a standalone private runtime function body with its own Win64-local
;; volatile-register plan. Its XMM0-XMM3 uses cannot overlap allocator-assigned
;; homes in a compiler-emitted user function: the only boundary is the call,
;; whose ABI regmask already clobbers all four registers.
;;
;; `tl_mem_copy_fwd` is emitted alongside and is deliberately NOT memmove: it is
;; the machine equivalent of the source-level forward byte loop
;; `for (i = 0; i < n; i += 1) dst[i] = src[i]` for EVERY argument triple,
;; including the propagating `src < dst < src + n` overlap that neither a wide
;; copy nor memmove reproduces (there `rep movsb`, forward and byte-granular, is
;; that propagation exactly). That total equivalence is what licenses the
;; copy_call rewrite in compiler_optimize.tl to replace such a loop with a call
;; without proving the ranges disjoint; see the Linux runtime for the full case
;; analysis. Win64 passes %rcx = dst, %rdx = src, %r8 = count, and %rdi/%rsi are
;; callee-saved, so they are shuttled through %rax/%r10 exactly as tl_memcpy does.
;;
;; `tl_mem_copy8_fwd` is the same helper for EIGHT-BYTE elements, with the count
;; in SLOTS: wide `rep movsq` when `dst <= src` or the ranges are disjoint, and
;; a scalar eight-byte forward loop for the propagating overlap, which a
;; byte-granular copy does not reproduce unless `dst - src` is a multiple of
;; eight. See the Linux runtime for the full case analysis.
(define (compiler-backend-runtime-memcpy-functions) : String
  "    .globl tl_memcpy
tl_memcpy:
    cmpq $64, %r8
    jbe .Ltl_memcpy_small
.Ltl_memcpy_setup:
    movq %rdi, %rax
    movq %rsi, %r10
    movq %rcx, %rdi
    movq %rdx, %rsi
    movq %r8, %rcx
    cmpq %rsi, %rdi
    jbe .Ltl_memcpy_fwd
    movq %rsi, %r9
    addq %rcx, %r9
    cmpq %r9, %rdi
    jae .Ltl_memcpy_fwd
.Ltl_memcpy_bwd_64:
    cmpq $64, %rcx
    jb .Ltl_memcpy_bwd_32
    subq $64, %rcx
    movups (%rsi,%rcx), %xmm0
    movups 16(%rsi,%rcx), %xmm1
    movups 32(%rsi,%rcx), %xmm2
    movups 48(%rsi,%rcx), %xmm3
    movups %xmm0, (%rdi,%rcx)
    movups %xmm1, 16(%rdi,%rcx)
    movups %xmm2, 32(%rdi,%rcx)
    movups %xmm3, 48(%rdi,%rcx)
    jmp .Ltl_memcpy_bwd_64
.Ltl_memcpy_bwd_32:
    cmpq $32, %rcx
    jb .Ltl_memcpy_bwd_16
    subq $32, %rcx
    movups (%rsi,%rcx), %xmm0
    movups 16(%rsi,%rcx), %xmm1
    movups %xmm0, (%rdi,%rcx)
    movups %xmm1, 16(%rdi,%rcx)
.Ltl_memcpy_bwd_16:
    cmpq $16, %rcx
    jb .Ltl_memcpy_bwd_tail
    subq $16, %rcx
    movups (%rsi,%rcx), %xmm0
    movups %xmm0, (%rdi,%rcx)
.Ltl_memcpy_bwd_tail:
    testq %rcx, %rcx
    je .Ltl_memcpy_done
    leaq -1(%rdi,%rcx), %rdi
    leaq -1(%rsi,%rcx), %rsi
    std
    rep movsb
    cld
.Ltl_memcpy_done:
    movq %rax, %rdi
    movq %r10, %rsi
    ret
.Ltl_memcpy_fwd:
.Ltl_memcpy_fwd_64:
    cmpq $64, %rcx
    jb .Ltl_memcpy_fwd_32
    movups (%rsi), %xmm0
    movups 16(%rsi), %xmm1
    movups 32(%rsi), %xmm2
    movups 48(%rsi), %xmm3
    movups %xmm0, (%rdi)
    movups %xmm1, 16(%rdi)
    movups %xmm2, 32(%rdi)
    movups %xmm3, 48(%rdi)
    addq $64, %rsi
    addq $64, %rdi
    subq $64, %rcx
    jmp .Ltl_memcpy_fwd_64
.Ltl_memcpy_fwd_32:
    cmpq $32, %rcx
    jb .Ltl_memcpy_fwd_16
    movups (%rsi), %xmm0
    movups 16(%rsi), %xmm1
    movups %xmm0, (%rdi)
    movups %xmm1, 16(%rdi)
    addq $32, %rsi
    addq $32, %rdi
    subq $32, %rcx
.Ltl_memcpy_fwd_16:
    cmpq $16, %rcx
    jb .Ltl_memcpy_fwd_tail
    movups (%rsi), %xmm0
    movups %xmm0, (%rdi)
    addq $16, %rsi
    addq $16, %rdi
    subq $16, %rcx
.Ltl_memcpy_fwd_tail:
    rep movsb
    movq %rax, %rdi
    movq %r10, %rsi
    ret
.Ltl_memcpy_small:
    cmpq $1, %r8
    je .Ltl_memcpy_one
    cmpq $16, %r8
    ja .Ltl_memcpy_above_16
    cmpq $8, %r8
    jae .Ltl_memcpy_small_16
    cmpq $4, %r8
    jae .Ltl_memcpy_small_8
    cmpq $2, %r8
    jb .Ltl_memcpy_small_done
.Ltl_memcpy_small_4:
    movzwl (%rdx), %eax
    movzwl -2(%rdx,%r8), %r9d
    movw %ax, (%rcx)
    movw %r9w, -2(%rcx,%r8)
    ret
.Ltl_memcpy_one:
    movzbl (%rdx), %eax
    movb %al, (%rcx)
.Ltl_memcpy_small_done:
    ret
.Ltl_memcpy_small_8:
    movl (%rdx), %eax
    movl -4(%rdx,%r8), %r9d
    movl %eax, (%rcx)
    movl %r9d, -4(%rcx,%r8)
    ret
.Ltl_memcpy_small_16:
    movq (%rdx), %rax
    movq -8(%rdx,%r8), %r9
    movq %rax, (%rcx)
    movq %r9, -8(%rcx,%r8)
    ret
.Ltl_memcpy_small_32:
    movups (%rdx), %xmm0
    movups -16(%rdx,%r8), %xmm1
    movups %xmm0, (%rcx)
    movups %xmm1, -16(%rcx,%r8)
    ret
.Ltl_memcpy_above_16:
    cmpq $32, %r8
    jbe .Ltl_memcpy_small_32
    movups (%rdx), %xmm0
    movups 16(%rdx), %xmm1
    movups -32(%rdx,%r8), %xmm2
    movups -16(%rdx,%r8), %xmm3
    movups %xmm0, (%rcx)
    movups %xmm1, 16(%rcx)
    movups %xmm2, -32(%rcx,%r8)
    movups %xmm3, -16(%rcx,%r8)
    ret
    .globl tl_memcpy_fresh
tl_memcpy_fresh:
    cmpq $64, %r8
    jbe .Ltl_memcpy_small
.Ltl_memcpy_fresh_setup:
    movq %rdi, %rax
    movq %rsi, %r10
    movq %rcx, %rdi
    movq %rdx, %rsi
    movq %r8, %rcx
    jmp .Ltl_memcpy_fwd
    .globl tl_mem_copy_fwd
tl_mem_copy_fwd:
    testq %r8, %r8
    jle .Ltl_mem_copy_fwd_done
    movq %rdi, %rax
    movq %rsi, %r10
    movq %rcx, %rdi
    movq %rdx, %rsi
    movq %r8, %rcx
    cmpq %rsi, %rdi
    jbe .Ltl_memcpy_fwd
    movq %rsi, %rdx
    addq %r8, %rdx
    cmpq %rdx, %rdi
    jae .Ltl_memcpy_fwd
    rep movsb
    movq %rax, %rdi
    movq %r10, %rsi
.Ltl_mem_copy_fwd_done:
    ret
    .globl tl_mem_copy8_fwd
tl_mem_copy8_fwd:
    testq %r8, %r8
    jle .Ltl_mem_copy8_fwd_done
    movq %rdi, %rax
    movq %rsi, %r10
    movq %rcx, %rdi
    movq %rdx, %rsi
    movq %r8, %rcx
    cmpq %rsi, %rdi
    jbe .Ltl_mem_copy8_fwd_wide
    leaq (%rsi,%r8,8), %rdx
    cmpq %rdx, %rdi
    jae .Ltl_mem_copy8_fwd_wide
.Ltl_mem_copy8_fwd_loop:
    movq (%rsi), %r9
    movq %r9, (%rdi)
    addq $8, %rsi
    addq $8, %rdi
    subq $1, %rcx
    jne .Ltl_mem_copy8_fwd_loop
    jmp .Ltl_mem_copy8_fwd_restore
.Ltl_mem_copy8_fwd_wide:
    rep movsq
.Ltl_mem_copy8_fwd_restore:
    movq %rax, %rdi
    movq %r10, %rsi
.Ltl_mem_copy8_fwd_done:
    ret
")

(define (compiler-backend-runtime-memchr-functions) : String
  (str_cat.str-cat
    "    .globl tl_memchr
"
    (runtime_common.compiler-backend-runtime-memchr-body "%rcx" "%rdx" "%r8b")))

(define (compiler-backend-runtime-mem-fill8-functions) : String
  (runtime_common.compiler-backend-runtime-mem-fill8-body false))

(define (compiler-backend-runtime-array-zero-functions) : String
  (runtime_common.compiler-backend-runtime-array-zero-body
    false
    "    movq %gs:0x28, %r8\n"))

(define (compiler-backend-runtime-tlci-entry-functions) : String
  "    .globl tl_tlci_call_image_entry
    .seh_proc tl_tlci_call_image_entry
tl_tlci_call_image_entry:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    movq %rcx, %rax
    movq %rdx, %rcx
    movq %r8, %rdx
    call *%rax
    addq $40, %rsp
    ret
    .seh_endproc

")

(define (compiler-backend-runtime-tlci-macro-entry-functions) : String
  "    .globl tl_tlci_call_macro_entry
    .seh_proc tl_tlci_call_macro_entry
tl_tlci_call_macro_entry:
    subq $56, %rsp
    .seh_stackalloc 56
    .seh_endprologue
    movq %rcx, %rax
    movq %rdx, %rcx
    movq %r8, %rdx
    movq %r9, %r8
    movq 96(%rsp), %r9
    movq 104(%rsp), %r10
    movq 112(%rsp), %r11
    movq %r10, 32(%rsp)
    movq %r11, 40(%rsp)
    call *%rax
    addq $56, %rsp
    ret
    .seh_endproc

")

;; `tl_alloc_tail(end, delta)` (see runtime_common). An ordinary arena claim
;; past the committed end but within the reserved one is exactly the bump
;; `tl_alloc(delta)` makes from this cursor, so it tail-calls `tl_alloc`, which
;; commits and returns `end`. A shared arena fails there instead, leaving the
;; commit to its caller's fresh allocation.
(define (compiler-backend-runtime-windows-alloc-tail-functions [profile : bool]) : String
  (runtime_common.compiler-backend-runtime-alloc-tail-function
    (& (compiler-backend-current-arena-load "%r8"))
    (& (compiler-backend-runtime-usable-end-offset))
    (& "%rcx")
    (& "%rdx")
    false
    profile
    (& ".L_tl_alloc_tail_commit")
    ".L_tl_alloc_tail_commit:
    cmpq 24(%r9), %r10
    ja .L_tl_alloc_tail_fail
    movq %rdx, %rcx
    jmp tl_alloc
"))

;; `tl_alloc_zeroed(bytes)`: the backend fuses an allocation and its zero fill
;; into this one entry. Off the shared fast path it keeps the byte count on its
;; own stack, which also keeps both nested entries at the ABI stack alignment,
;; calls `tl_alloc` and `tl_array_zero` (with its virgin-arena skip), and returns
;; the buffer in %rax. It does not enter `tl_alloc`'s slow labels, whose frames
;; belong to `tl_alloc`'s own unwind anchors.
(define (compiler-backend-runtime-windows-alloc-zeroed-functions
  [profile : bool]) : String
  (str_cat.str-cat
    "    .globl tl_alloc_zeroed
"
    (runtime_common.compiler-backend-runtime-alloc-zeroed-function
      (& (compiler-backend-current-arena-load "%r8"))
      (& (compiler-backend-runtime-usable-end-offset))
      (& "%rcx")
      true
      profile
      (& ".L_tl_alloc_zeroed_slow")
      (& ".L_tl_alloc_zeroed_slow")
      (& ".L_tl_alloc_zeroed_slow")
      ".L_tl_alloc_zeroed_slow:
    movq %rdx, %rcx
    pushq %rcx
    call tl_alloc
    movq (%rsp), %rdx
    movq %rax, (%rsp)
    movq %rax, %rcx
    call tl_array_zero
    popq %rax
    ret
")))

(define (compiler-backend-runtime-windows-render
  [closed : bool]
  [enabled : bool]
  [id : x64_template.CompilerX64ExecutableTemplateId]
  [text : String]) : String
  (if enabled
    (let
      [body : String
        (x64_catalog.compiler-x64-template-render-assembly id (WindowsX64) text)]
      (if closed
        (match id
          [(or (WindowsRuntimeMemcpy) (WindowsRuntimeArrayZero)
               (WindowsRuntimeArena) (WindowsRuntimeAlloc))
            (runtime_prune.optional-bundle body)]
          [(or (WindowsRuntimeMemchr) (WindowsRuntimeMemFill8)
               (WindowsRuntimeTlciImage) (WindowsRuntimeThread))
            (runtime_prune.optional-fragment body)]
          [_ body])
        body))
    ""))

(define (compiler-backend-runtime-functions
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]) : String
  (compiler-backend-runtime-functions-for-executable features false true))

(define (compiler-backend-runtime-functions-for-executable
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]
  [closed : bool]
  [freestanding : bool]) : String
  (let
    [profile : bool features.profile]
    [arena-debug : bool features.arena-debug]
    [init-null-arena : bool (and freestanding (not arena-debug))]
    [debug-text : bool
      (runtime_common.compiler-backend-runtime-arena-debug-text? arena-debug)]
    (str_cat.str-cat
      (compiler-backend-runtime-windows-render
        closed
        true
        (WindowsRuntimeMemcpy)
        (compiler-backend-runtime-memcpy-functions))
      (compiler-backend-runtime-windows-render
        closed
        true
        (WindowsRuntimeMemchr)
        (compiler-backend-runtime-memchr-functions))
      (compiler-backend-runtime-windows-render
        closed
        true
        (WindowsRuntimeArrayZero)
        (compiler-backend-runtime-array-zero-functions))
      (compiler-backend-runtime-windows-render
        closed
        true
        (WindowsRuntimeMemFill8)
        (compiler-backend-runtime-mem-fill8-functions))
      (compiler-backend-runtime-windows-render
        closed
        true
        (WindowsRuntimeTlciImage)
        (compiler-backend-runtime-tlci-entry-functions))
      (compiler-backend-runtime-windows-render
        closed
        features.tlci-macro-entry
        (WindowsRuntimeTlciMacro)
        (compiler-backend-runtime-tlci-macro-entry-functions))
      (compiler-backend-runtime-windows-render
        closed
        true
        (x64_catalog.compiler-x64-template-with-sanitizer
          (x64_catalog.compiler-x64-template-select-four
            (WindowsRuntimeArena)
            (WindowsRuntimeArenaDebug)
            (WindowsRuntimeArenaProfile)
            (WindowsRuntimeArenaProfileDebug)
            profile
            arena-debug)
          (runtime_common.compiler-backend-runtime-features-leaf? features 64))
        (if (runtime_common.compiler-backend-runtime-features-leaf? features 64)
          (sanitize.runtime-sanitize-windows-arena
            (compiler-backend-runtime-windows-arena-functions
              profile
              debug-text))
          (compiler-backend-runtime-windows-arena-functions profile debug-text)))
      (compiler-backend-runtime-windows-render
        closed
        profile
        (CommonProfile)
        (runtime_common.compiler-backend-runtime-profile-functions))
      (compiler-backend-runtime-windows-render
        closed
        features.startup-profile
        (CommonStartupProfile)
        (runtime_common.compiler-backend-runtime-startup-profile-functions true))
      (compiler-backend-runtime-windows-render
        closed
        features.alloc
        (x64_catalog.compiler-x64-template-select-four
          (WindowsRuntimeAlloc)
          (WindowsRuntimeAllocDebug)
          (WindowsRuntimeAllocProfile)
          (WindowsRuntimeAllocProfileDebug)
          profile
          arena-debug)
        (str_cat.str-cat
          (compiler-backend-runtime-windows-alloc-functions-base
            profile
            debug-text)
          (compiler-backend-runtime-windows-aligned-alloc-functions-base
            profile
            debug-text)
          (compiler-backend-runtime-windows-alloc-zeroed-functions profile)
          (compiler-backend-runtime-windows-alloc-tail-functions profile)))
      (compiler-backend-runtime-windows-render
        closed
        (and
          features.alloc
          (runtime_common.compiler-backend-runtime-features-leaf? features 32))
        (WindowsRuntimeGlobalAlloc)
        (runtime_common.compiler-backend-runtime-global-alloc-functions
          (compiler-backend-current-arena-load "%r13")
          (compiler-backend-current-arena-store "%rbx")
          (compiler-backend-current-arena-store "%r13")
          false))
      (compiler-backend-runtime-windows-render
        closed
        features.region-mark
        (WindowsRuntimeRegionMark)
        (compiler-backend-runtime-region-mark-functions))
      (compiler-backend-runtime-windows-render
        closed
        features.region-reset
        (x64_catalog.compiler-x64-template-with-sanitizer
          (x64_catalog.compiler-x64-template-select-four
            (WindowsRuntimeRegionReset)
            (WindowsRuntimeRegionResetDebug)
            (WindowsRuntimeRegionResetProfile)
            (WindowsRuntimeRegionResetProfileDebug)
            profile
            arena-debug)
          (runtime_common.compiler-backend-runtime-features-leaf? features 64))
        (if (runtime_common.compiler-backend-runtime-features-leaf? features 64)
          (sanitize.runtime-sanitize-windows-reset
            (compiler-backend-runtime-windows-region-reset-functions
              profile
              debug-text))
          (compiler-backend-runtime-windows-region-reset-functions
            profile
            debug-text)))
      (compiler-backend-runtime-windows-render
        closed
        true
        (WindowsRuntimeThread)
        (compiler-backend-runtime-windows-thread-functions))
      (compiler-backend-runtime-windows-render
        closed
        features.backtrace
        (WindowsRuntimeBacktrace)
        (compiler-backend-runtime-windows-backtrace-functions))
      (if freestanding
        (compiler-backend-runtime-windows-render
          closed
          true
          (x64_catalog.compiler-x64-template-select-four
            (WindowsRuntimeLibcShim)
            (WindowsRuntimeLibcShimDebug)
            (WindowsRuntimeLibcShimStartupProfile)
            (WindowsRuntimeLibcShimStartupProfileDebug)
            features.startup-profile
            arena-debug)
          (compiler-backend-runtime-windows-libc-shim-functions
            features.startup-profile
            init-null-arena))
        (compiler-backend-runtime-windows-stack-probe)))))

(define (compiler-backend-runtime-externs
  [features : (& features runtime_common.CompilerBackendRuntimeFeatures)]) : String
  (str_cat.str-cat
    "    .extern VirtualAlloc
    .extern VirtualFree
    .extern GetLastError
    .extern ExitProcess
    .extern ConvertThreadToFiber
    .extern CreateFiberEx
    .extern SwitchToFiber
    .extern SetThreadStackGuarantee
    .extern SetUnhandledExceptionFilter
    .extern GetStdHandle
    .extern WriteFile
"
    (if features.startup-profile
      "    .extern QueryPerformanceCounter
"
      "")
    ""))