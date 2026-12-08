.text
.globl _tl_start
.seh_proc _tl_start
_tl_start:
    subq $40, %rsp
    .seh_stackalloc 40
    .seh_endprologue
    call lib_answer
    movl %eax, %ecx
    call ExitProcess
    int3
.seh_endproc
