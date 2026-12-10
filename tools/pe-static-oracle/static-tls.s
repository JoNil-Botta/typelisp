# AMD64 /NODEFAULTLIB console fixture. Both callbacks must run in order
# before the process entry and before each worker reads its own TLS copy.
#
# Exit 42 is success. Each failure has its own exit code:
#   2       `initial` is not 20 at the entry (3, 4, 5: a callback marker,
#           see attach_failure)
#   6       `zero` is not 0 at the entry
#   7, 8    the entry's `initial` or `zero` changed across the join
#   10      CreateThread failed
#   11, 12  WaitForSingleObject timed out or failed
#   20+10w  worker w saw a non-zero `zero` at its start
#   21+10w  worker w's `initial` is not 21 (22, 23, 24: a callback marker)
#   25+10w, 26+10w  worker w's `initial` or `zero` changed across its join
.section .tls$B,"dw"
.p2align 4
initial:
    .long 17
.section .tls$Z,"bw"
zero:
    .space 4
.ifdef archive_tls
# The entry object already supplied this slot. Its losing relocations must
# stay dead even though another slot in this member is a callback root.
.section .CRT$XLC,"dr",discard,competing_slot
.globl competing_slot
competing_slot: .quad missing_losing_callback
.section .CRT$XLB,"dr",discard,attach_slot
.globl attach_slot
attach_slot:
.else
.section .CRT$XLB,"dr"
.endif
    .quad on_attach
.section .CRT$XLD,"dr"
    .quad finish_attach
.bss
.p2align 2
worker_results:
    .space 8
.text
# Private helper. Leave the callback's reason in %edx intact.
tls_address:
    movq %gs:0x58, %rax
    movl _tls_index(%rip), %ecx
    movq (%rax,%rcx,8), %rax
    retq

# Private leaf. Map an unexpected `initial` in %ecx to an exit code: %edx
# for an unrecognised value, %edx+1 for on_attach's `initial` marker (-1),
# %edx+2 for finish_attach's (-2) and %edx+3 for on_attach's `zero` (-3).
attach_failure:
    movl %edx, %eax
    cmpl $-3, %ecx
    jl attach_failure_done
    cmpl $-1, %ecx
    jg attach_failure_done
    subl %ecx, %eax
attach_failure_done:
    retq
.ifdef archive_tls
.section .text$attach,"xr",discard,on_attach
.globl on_attach
.endif
.seh_proc on_attach
on_attach:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    cmpl $1, %edx
    je attach
    cmpl $2, %edx
    jne done
attach:
    call tls_address
    cmpl $17, initial@SECREL32(%rax)
    jne bad_attach
    cmpl $0, zero@SECREL32(%rax)
    jne bad_attach_zero
    leal 17(%rdx), %ecx
    movl %ecx, initial@SECREL32(%rax)
    jmp done
bad_attach_zero:
    movl $-3, initial@SECREL32(%rax)
    jmp done
bad_attach:
    movl $-1, initial@SECREL32(%rax)
done:
    addq $40, %rsp
    retq
.seh_endproc
.text
.seh_proc finish_attach
finish_attach:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    cmpl $1, %edx
    je finish_attach_check
    cmpl $2, %edx
    jne finish_attach_done
finish_attach_check:
    call tls_address
    leal 17(%rdx), %ecx
    cmpl %ecx, initial@SECREL32(%rax)
    jne finish_attach_bad
    addl $2, initial@SECREL32(%rax)
    jmp finish_attach_done
# Keep on_attach's marker.
finish_attach_bad:
    cmpl $0, initial@SECREL32(%rax)
    jl finish_attach_done
    movl $-2, initial@SECREL32(%rax)
finish_attach_done:
    addq $40, %rsp
    retq
.seh_endproc

# Give each worker its own result slot, read only after the join.
.seh_proc spawn_and_join
spawn_and_join:
    subq $56, %rsp
    .seh_stackalloc 56
    .seh_endprologue
    movl %ecx, 48(%rsp)
    movl %ecx, %r9d
    xorl %ecx, %ecx
    xorl %edx, %edx
    leaq worker(%rip), %r8
    movq $0, 32(%rsp)
    movq $0, 40(%rsp)
    call CreateThread
    testq %rax, %rax
    je create_failed
    movq %rax, %rcx
    movl $30000, %edx
    call WaitForSingleObject
    testl %eax, %eax
    je joined
    cmpl $0x102, %eax
    jne wait_failed
    movl $11, %eax
    jmp join_done
wait_failed:
    movl $12, %eax
    jmp join_done
create_failed:
    movl $10, %eax
    jmp join_done
joined:
    movl 48(%rsp), %ecx
    leaq worker_results(%rip), %rdx
    movl (%rdx,%rcx,4), %eax
join_done:
    addq $56, %rsp
    retq
.seh_endproc

.seh_proc worker
worker:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    movl %ecx, 32(%rsp)
    imull $10, %ecx, %edx
    addl $20, %edx
    movl %edx, 36(%rsp)
    call tls_address
    cmpl $0, zero@SECREL32(%rax)
    jne worker_zero_bad
    cmpl $21, initial@SECREL32(%rax)
    jne worker_initial_bad
    movl 32(%rsp), %ecx
    leal 51(%rcx), %edx
    movl %edx, initial@SECREL32(%rax)
    leal 61(%rcx), %edx
    movl %edx, zero@SECREL32(%rax)

    # Keep the initial thread and worker 0 live while worker 1 uses TLS.
    # Each waits for its child and then checks its original values. A
    # failed child's code passes through unchanged.
    testl %ecx, %ecx
    jne check_worker_tls
    movl $1, %ecx
    call spawn_and_join
    cmpl $42, %eax
    jne exit_thread
check_worker_tls:
    call tls_address
    movl 32(%rsp), %ecx
    leal 51(%rcx), %edx
    cmpl %edx, initial@SECREL32(%rax)
    jne worker_initial_lost
    leal 61(%rcx), %edx
    cmpl %edx, zero@SECREL32(%rax)
    jne worker_zero_lost
    movl $42, %eax
    jmp exit_thread
worker_zero_bad:
    movl 36(%rsp), %eax
    jmp exit_thread
worker_initial_bad:
    movl initial@SECREL32(%rax), %ecx
    movl 36(%rsp), %edx
    addl $1, %edx
    call attach_failure
    jmp exit_thread
worker_initial_lost:
    movl 36(%rsp), %eax
    addl $5, %eax
    jmp exit_thread
worker_zero_lost:
    movl 36(%rsp), %eax
    addl $6, %eax
exit_thread:
    movl 32(%rsp), %ecx
    leaq worker_results(%rip), %rdx
    movl %eax, (%rdx,%rcx,4)
    addq $40, %rsp
    retq
.seh_endproc
.ifdef archive_tls
.globl tls_entry
tls_entry:
.else
.globl _tl_start
.endif
.seh_proc _tl_start
_tl_start:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    call tls_address
    cmpl $20, initial@SECREL32(%rax)
    jne start_initial_bad
    movl $6, %ecx
    cmpl $0, zero@SECREL32(%rax)
    jne finish
    movl $97, initial@SECREL32(%rax)
    movl $98, zero@SECREL32(%rax)
    xorl %ecx, %ecx
    call spawn_and_join
    movl %eax, %ecx
    cmpl $42, %eax
    jne finish
    call tls_address
    movl $7, %ecx
    cmpl $97, initial@SECREL32(%rax)
    jne finish
    movl $8, %ecx
    cmpl $98, zero@SECREL32(%rax)
    jne finish
    movl $42, %ecx
    jmp finish
start_initial_bad:
    movl initial@SECREL32(%rax), %ecx
    movl $2, %edx
    call attach_failure
    movl %eax, %ecx
finish:
    call ExitProcess
    int3
.seh_endproc
.ifdef msvc_tls
# The MSVC tlssup convention: the image consumes this `_tls_used`. Its
# Characteristics is 0; the linker fills in the template alignment.
.section .tls,"dw"
_tls_start:
    .byte 0
.section .tls$ZZZ,"dw"
_tls_end:
    .byte 0
.section .CRT$XLA,"dr"
__xl_a:
    .quad 0
.section .CRT$XLZ,"dr"
    .quad 0
.section .rdata$T,"dr"
.p2align 3
.globl _tls_used
_tls_used:
    .quad _tls_start, _tls_end, _tls_index, __xl_a+8
    .long 0, 0
.bss
.p2align 2
.globl _tls_index
_tls_index:
    .long 0
.endif
