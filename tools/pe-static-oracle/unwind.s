# AMD64 /NODEFAULTLIB unwind fixture. Windows walks and dispatches through
# the image's exception directory alone:
#
#   _tl_start or the TLS callback -> outer (EHANDLER) -> framed (push,
#   ALLOC_LARGE, SAVE_NONVOL, SAVE_XMM128, SET_FPREG) -> c_frame (clang-cl
#   /O2 /GS) -> middle (hand-written chained record) -> deepest
#
# In mode 0 `deepest` captures the stack with RtlCaptureStackBackTrace and
# checks every return address. In mode 1 it executes ud2; the dispatcher
# unwinds to `outer`, whose handler resumes after the fault. In mode 2 it
# single-steps its own epilog, so each trap dispatches from inside it and
# `outer`'s handler sees it. The TLS callback runs mode 1 during process
# attach; the entry runs all three, then `epilogs` calls RtlVirtualUnwind at
# epilog addresses on copies of the frames.
#
# Exit 42 is success. Otherwise:
#   1       the TLS callback's dispatch never returned to it
#   2       the TLS callback did not run
#   20      fewer than six frames captured
#   21..26  frame 0..5 is not the expected return address
#   30      the handler did not resume after the fault
#   31      the epilog did not trap three times
#   32..34  trap 1..3 is not at the next epilog instruction
#   50..52  RtlVirtualUnwind at deepest's add, pop or ret is wrong
#   53      RtlVirtualUnwind before outer's epilog lost its handler
#   54      RtlVirtualUnwind in outer's epilog is wrong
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
step_count:
    .space 4
.p2align 3
step_ips:
    .space 24
.p2align 4
ctx:
    .space 1232
.data
.p2align 4
# A copy of the frames `epilogs` unwinds: outer's return address at 40, and
# deepest's saved rbx at 96 and return address at 104.
frame:
    .space 40
    .quad 0x4444
    .space 48
    .quad 0x6363
    .quad 0x7777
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
# (STATUS_ILLEGAL_INSTRUCTION) at `resume`, records each STATUS_SINGLE_STEP
# trap and keeps stepping until deepest's ret, and searches on otherwise.
handler:
    cmpl $0x80000004, (%rcx)
    je handler_step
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
handler_step:
    movq 0xf8(%r8), %rax
    movl step_count(%rip), %edx
    cmpl $3, %edx
    jae handler_stop
    leaq step_ips(%rip), %r10
    movq %rax, (%r10,%rdx,8)
    incl step_count(%rip)
    orl $0x100, 0x44(%r8)
    leaq deepest_ret(%rip), %r10
    cmpq %r10, %rax
    jne handler_continue
handler_stop:
    andl $-0x101, 0x44(%r8)
handler_continue:
    xorl %eax, %eax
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
outer_epilog:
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
    pushq %rbx
    .seh_pushreg %rbx
    subq $96, %rsp
    .seh_stackalloc 96
    .seh_endprologue
    movl $0x5353, %ebx
    cmpl $1, mode(%rip)
    je fault
    ja step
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
    jmp deepest_done
step:
    # The trap comes after the instruction following popfq.
    movl $42, %ecx
    pushfq
    orl $0x100, (%rsp)
    popfq
deepest_done:
    movl %ecx, %eax
deepest_epilog:
    addq $96, %rsp
deepest_pop:
    popq %rbx
deepest_ret:
    retq
.seh_endproc

# Unwinds `ctx` once from rip %rcx and rsp %rdx, with rbx 0x1234. Returns
# the frame's exception handler; ctx.Rip is 0 if no function covers %rcx.
.seh_proc unwind_at
unwind_at:
    subq $88, %rsp
    .seh_stackalloc 88
    .seh_endprologue
    movq %rcx, ctx+0xf8(%rip)
    movq %rdx, ctx+0x98(%rip)
    movq $0x1234, ctx+0x90(%rip)
    leaq 64(%rsp), %rdx
    xorl %r8d, %r8d
    call RtlLookupFunctionEntry
    testq %rax, %rax
    jne unwind_found
    movq %rax, ctx+0xf8(%rip)
    jmp unwind_done
unwind_found:
    movl $1, %ecx
    movq 64(%rsp), %rdx
    movq ctx+0xf8(%rip), %r8
    movq %rax, %r9
    leaq ctx(%rip), %rax
    movq %rax, 32(%rsp)
    leaq 72(%rsp), %rax
    movq %rax, 40(%rsp)
    leaq 80(%rsp), %rax
    movq %rax, 48(%rsp)
    movq $0, 56(%rsp)
    call RtlVirtualUnwind
unwind_done:
    addq $88, %rsp
    retq
.seh_endproc

# Windows emulates an epilog forward instead of reversing the prolog codes,
# and a frame inside its epilog has no handler.
.macro deepest_case code, ip, sp, rbx
    leaq \ip(%rip), %rcx
    leaq frame+\sp(%rip), %rdx
    call unwind_at
    movl $\code, %ecx
    cmpq $0x7777, ctx+0xf8(%rip)
    jne epilogs_done
    leaq frame+112(%rip), %rax
    cmpq %rax, ctx+0x98(%rip)
    jne epilogs_done
    cmpq $\rbx, ctx+0x90(%rip)
    jne epilogs_done
.endm

.seh_proc epilogs
epilogs:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    deepest_case 50, deepest_epilog, 0, 0x6363
    deepest_case 51, deepest_pop, 96, 0x6363
    deepest_case 52, deepest_ret, 104, 0x1234
    leaq ret_outer(%rip), %rcx
    leaq frame(%rip), %rdx
    call unwind_at
    movl $53, %ecx
    leaq handler(%rip), %rdx
    cmpq %rdx, %rax
    jne epilogs_done
    leaq outer_epilog(%rip), %rcx
    leaq frame(%rip), %rdx
    call unwind_at
    movl $54, %ecx
    testq %rax, %rax
    jne epilogs_done
    cmpq $0x4444, ctx+0xf8(%rip)
    jne epilogs_done
    leaq frame+48(%rip), %rax
    cmpq %rax, ctx+0x98(%rip)
    jne epilogs_done
    movl $42, %ecx
epilogs_done:
    movl %ecx, %eax
    addq $40, %rsp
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
    cmpl $42, %eax
    jne finish
    movl $2, mode(%rip)
    call outer
    movl %eax, %ecx
    cmpl $42, %eax
    jne finish
    movl $31, %ecx
    cmpl $3, step_count(%rip)
    jne finish
    movl $32, %ecx
    leaq deepest_epilog(%rip), %rax
    cmpq %rax, step_ips(%rip)
    jne finish
    movl $33, %ecx
    leaq deepest_pop(%rip), %rax
    cmpq %rax, step_ips+8(%rip)
    jne finish
    movl $34, %ecx
    leaq deepest_ret(%rip), %rax
    cmpq %rax, step_ips+16(%rip)
    jne finish
    call epilogs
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
