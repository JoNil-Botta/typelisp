# AMD64 /NODEFAULTLIB console fixture. The loader runs the callback for
# process and thread attach before either entry reads its per-thread copy.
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
.bss
.p2align 2
result:
    .space 4
.text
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
    incl initial@SECREL32(%rax)
done:
    addq $40, %rsp
    retq
.seh_endproc
.text
.seh_proc worker
worker:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    call tls_address
    cmpl $0, zero@SECREL32(%rax)
    jne bad_thread
    cmpl $18, initial@SECREL32(%rax)
    jne bad_thread
    movl $51, initial@SECREL32(%rax)
    movl $42, %eax
    jmp exit_thread
bad_thread:
    movl $1, %eax
exit_thread:
    movl %eax, result(%rip)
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
    subq $56, %rsp
    .seh_stackalloc 56
    .seh_endprologue
    call tls_address
    cmpl $18, initial@SECREL32(%rax)
    jne bad
    movl $97, initial@SECREL32(%rax)
    xorl %ecx, %ecx
    xorl %edx, %edx
    leaq worker(%rip), %r8
    xorl %r9d, %r9d
    movq $0, 32(%rsp)
    movq $0, 40(%rsp)
    call CreateThread
    testq %rax, %rax
    je bad
    movq %rax, %rcx
    movl $30000, %edx
    call WaitForSingleObject
    testl %eax, %eax
    jne bad
    cmpl $42, result(%rip)
    jne bad
    call tls_address
    cmpl $97, initial@SECREL32(%rax)
    jne bad
    movl $42, %ecx
    jmp finish
bad:
    movl $1, %ecx
finish:
    call ExitProcess
    int3
.seh_endproc
