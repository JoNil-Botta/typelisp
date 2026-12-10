# AMD64 /NODEFAULTLIB unwind fixture. Windows walks and dispatches through
# the image's exception directory alone:
#
#   _tl_start or the TLS callback -> outer (EHANDLER) -> framed (push,
#   ALLOC_LARGE, SAVE_NONVOL, SAVE_XMM128, SET_FPREG) -> c_frame (clang-cl
#   /O2 /GS) -> middle (hand-written chained record) -> deepest
#
# In mode 0 `deepest` captures the stack with RtlCaptureStackBackTrace and
# checks every return address. In mode 1 it executes ud2; the dispatcher
# unwinds to `outer`, whose handler resumes after the fault. The TLS
# callback runs mode 1 during process attach; the entry runs both.
#
# Exit 42 is success. Otherwise:
#   1       the TLS callback's dispatch never returned to it
#   2       the TLS callback did not run
#   20      fewer than six frames captured
#   21..26  frame 0..5 is not the expected return address
#   30      the handler did not resume after the fault
#   other   the TLS callback's result
.section .tls$B,"dw"
    .long 0
.section .CRT$XLB,"dr"
    .quad on_attach
.bss
.p2align 2
mode:
    .space 4
handled:
    .space 4
attach_result:
    .space 4
.data
.p2align 3
.globl __security_cookie
__security_cookie:
    .quad 0x2b992ddfa232
.text

.seh_proc on_attach
on_attach:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    cmpl $1, %edx
    jne attach_done
    movl $1, mode(%rip)
    movl $1, attach_result(%rip)
    call outer
    movl %eax, attach_result(%rip)
attach_done:
    addq $40, %rsp
    retq
.seh_endproc

# /GS check for c_frame. A leaf: it needs no unwind row.
.globl __security_check_cookie
__security_check_cookie:
    cmpq __security_cookie(%rip), %rcx
    jne cookie_bad
    retq
cookie_bad:
    int3

# The language handler of `outer`, a leaf. It resumes the ud2 fault
# (STATUS_ILLEGAL_INSTRUCTION) at `resume` and searches on otherwise.
handler:
    cmpl $0xc000001d, (%rcx)
    jne handler_search
    leaq resume(%rip), %rax
    movq %rax, 0xf8(%r8)
    movl $1, handled(%rip)
    xorl %eax, %eax
    retq
handler_search:
    movl $1, %eax
    retq

.seh_proc outer
outer:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    call framed
ret_outer:
    # A return address on an epilog would hide the handler: Windows reports
    # no handler for a frame whose PC is in its epilog. MSVC pads the same way.
    nop
    addq $40, %rsp
    retq
    .seh_handler handler, @except
.seh_endproc

.seh_proc framed
framed:
    pushq %rbp
    .seh_pushreg %rbp
    subq $1040, %rsp
    .seh_stackalloc 1040
    movq %rsi, 1024(%rsp)
    .seh_savereg %rsi, 1024
    movaps %xmm6, 1008(%rsp)
    .seh_savexmm %xmm6, 1008
    movq %rsp, %rbp
    .seh_setframe %rbp, 0
    .seh_endprologue
    movl $0x5151, %esi
    leaq middle(%rip), %rcx
    call c_frame
ret_framed:
    movaps 1008(%rsp), %xmm6
    movq 1024(%rsp), %rsi
    addq $1040, %rsp
    popq %rbp
    retq
.seh_endproc

# A primary record covers the prolog; the body's record chains to it.
middle:
    pushq %rbx
    subq $32, %rsp
middle_body:
    movl $0x5252, %ebx
    call deepest
ret_middle:
    nop
    addq $32, %rsp
    popq %rbx
    retq
middle_end:

.seh_proc deepest
deepest:
    subq $104, %rsp
    .seh_stackalloc 104
    .seh_endprologue
    cmpl $0, mode(%rip)
    jne fault
    xorl %ecx, %ecx
    movl $8, %edx
    leaq 32(%rsp), %r8
    xorl %r9d, %r9d
    call RtlCaptureStackBackTrace
after_capture:
    movl $20, %ecx
    cmpl $6, %eax
    jb deepest_done
    movl $21, %ecx
    leaq after_capture(%rip), %rax
    cmpq %rax, 32(%rsp)
    jne deepest_done
    movl $22, %ecx
    leaq ret_middle(%rip), %rax
    cmpq %rax, 40(%rsp)
    jne deepest_done
    # c_frame's return address lies within its first KiB.
    movl $23, %ecx
    movq 48(%rsp), %rax
    leaq c_frame(%rip), %rdx
    subq %rdx, %rax
    cmpq $1024, %rax
    jae deepest_done
    movl $24, %ecx
    leaq ret_framed(%rip), %rax
    cmpq %rax, 56(%rsp)
    jne deepest_done
    movl $25, %ecx
    leaq ret_outer(%rip), %rax
    cmpq %rax, 64(%rsp)
    jne deepest_done
    movl $26, %ecx
    leaq ret_start(%rip), %rax
    cmpq %rax, 72(%rsp)
    jne deepest_done
    movl $42, %ecx
    jmp deepest_done
fault:
    ud2
resume:
    movl $30, %ecx
    cmpl $1, handled(%rip)
    jne deepest_done
    movl $0, handled(%rip)
    movl $42, %ecx
deepest_done:
    movl %ecx, %eax
    addq $104, %rsp
    retq
.seh_endproc

.globl _tl_start
.seh_proc _tl_start
_tl_start:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    movl $2, %ecx
    cmpl $0, attach_result(%rip)
    je finish
    movl attach_result(%rip), %ecx
    cmpl $42, %ecx
    jne finish
    movl $0, mode(%rip)
    call outer
ret_start:
    movl %eax, %ecx
    cmpl $42, %eax
    jne finish
    movl $1, mode(%rip)
    call outer
    movl %eax, %ecx
finish:
    call ExitProcess
    int3
.seh_endproc

.section .xdata,"dr"
.p2align 2
# push %rbx (1 byte), then sub $32, %rsp (4 bytes).
middle_primary:
    .byte 1, 5, 2, 0
    .byte 5, 0x32, 1, 0x30
# UNW_FLAG_CHAININFO, no codes of its own.
middle_chained:
    .byte 0x21, 0, 0, 0
    .rva middle, middle_body, middle_primary
.section .pdata,"dr"
    .rva middle, middle_body, middle_primary
    .rva middle_body, middle_end, middle_chained
