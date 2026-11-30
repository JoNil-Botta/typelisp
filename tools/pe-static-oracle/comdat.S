/* The extracted member has a competing COMDAT and an unreferenced one.
   Their associative unwind records must follow their owners. */
#ifdef ARCHIVE_MEMBER
.comm shared_slot,32
.text
.globl archive_value
archive_value:
    leaq shared_slot(%rip), %rax
    testq $31, %rax
    jne misaligned
    movl $35, 24(%rax)
    movl 24(%rax), %eax
    ret
misaligned:
    xorl %eax, %eax
    ret

.section .text$unused,"xr",discard,unused
.globl unused
.seh_proc unused
unused:
    subq $24, %rsp
    .seh_stackalloc 24
    .seh_endprologue
    nop
    addq $24, %rsp
    ret
.seh_endproc
#define ALLOCATION 32
#define ANSWER 99
#else
.bss
.byte 0
.comm shared_slot,8
.text
.globl _tl_start
.seh_proc _tl_start
_tl_start:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    call choose
    movl %eax, shared_slot(%rip)
    call archive_value
    addl shared_slot(%rip), %eax
    addq $40, %rsp
    ret
.seh_endproc
#define ALLOCATION 8
#define ANSWER 7
#endif

.section .text$choose,"xr",discard,choose
.globl choose
.seh_proc choose
choose:
    subq $ ALLOCATION, %rsp
    .seh_stackalloc ALLOCATION
    .seh_endprologue
    movl $ ANSWER, %eax
    addq $ ALLOCATION, %rsp
    ret
.seh_endproc
