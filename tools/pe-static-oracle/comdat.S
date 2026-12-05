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
archive_value_end:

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
unused_end:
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
choose_end:

#ifdef CODEVIEW
/* The same checksum slots name different files in the two physical objects.
   The member's unreferenced and duplicate owners must not reach the image. */
.section .debug$S,"dr"
.long 4
.long 0xf3
.long strings_end - strings
strings:
.byte 0
source:
#ifdef ARCHIVE_MEMBER
.asciz "archive.tl"
#else
.asciz "primary.tl"
#endif
second:
.asciz "second.tl"
strings_end:
.p2align 2
.long 0xf4, 16
.long source - strings, 0
.long second - strings, 0

.macro lines owner, end, number, columns
.long 0xf2
.if \columns
.long 60
.else
.long 52
.endif
.secrel32 \owner
.secidx \owner
.short \columns
.long \end - \owner
/* Adjacent file blocks and equal PCs exercise range formation. */
.if \columns
.long 0, 1, 24
.else
.long 0, 1, 20
.endif
.long 0, \number
.if \columns
.short 4, 0
.endif
.if \columns
.long 8, 1, 24
.else
.long 8, 1, 20
.endif
.long 0, \number + 0x81000001
.if \columns
.short 8, 12
.endif
.endm

lines choose, choose_end, ANSWER, 0
#ifdef ARCHIVE_MEMBER
lines archive_value, archive_value_end, 42, 1
lines unused, unused_end, 99, 0
#endif
#endif
