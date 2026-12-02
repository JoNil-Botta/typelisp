# AMD64 /NODEFAULTLIB console fixture. Both callbacks must run in order
# before the process entry and before each worker reads its own TLS copy.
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
    jne bad_attach
    leal 17(%rdx), %ecx
    movl %ecx, initial@SECREL32(%rax)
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
finish_attach_bad:
    movl $-1, initial@SECREL32(%rax)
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
    je join_failed
    movq %rax, %rcx
    movl $30000, %edx
    call WaitForSingleObject
    testl %eax, %eax
    jne join_failed
    movl 48(%rsp), %ecx
    leaq worker_results(%rip), %rdx
    movl (%rdx,%rcx,4), %eax
    jmp join_done
join_failed:
    movl $1, %eax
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
    call tls_address
    cmpl $0, zero@SECREL32(%rax)
    jne bad_thread
    cmpl $21, initial@SECREL32(%rax)
    jne bad_thread
    movl 32(%rsp), %ecx
    leal 51(%rcx), %edx
    movl %edx, initial@SECREL32(%rax)
    leal 61(%rcx), %edx
    movl %edx, zero@SECREL32(%rax)

    # Keep the initial thread and worker 0 live while worker 1 uses TLS.
    # Each waits for its child and then checks its original values.
    testl %ecx, %ecx
    jne check_worker_tls
    movl $1, %ecx
    call spawn_and_join
    cmpl $42, %eax
    jne bad_thread
check_worker_tls:
    call tls_address
    movl 32(%rsp), %ecx
    leal 51(%rcx), %edx
    cmpl %edx, initial@SECREL32(%rax)
    jne bad_thread
    leal 61(%rcx), %edx
    cmpl %edx, zero@SECREL32(%rax)
    jne bad_thread
    movl $42, %eax
    jmp exit_thread
bad_thread:
    movl $1, %eax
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
    jne bad
    cmpl $0, zero@SECREL32(%rax)
    jne bad
    movl $97, initial@SECREL32(%rax)
    movl $98, zero@SECREL32(%rax)
    xorl %ecx, %ecx
    call spawn_and_join
    cmpl $42, %eax
    jne bad
    call tls_address
    cmpl $97, initial@SECREL32(%rax)
    jne bad
    cmpl $98, zero@SECREL32(%rax)
    jne bad
    movl $42, %ecx
    jmp finish
bad:
    movl $1, %ecx
finish:
    call ExitProcess
    int3
.seh_endproc
