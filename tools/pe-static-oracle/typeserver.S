/* A /Zi object names its compiler PDB with LF_TYPESERVER2 instead of
   embedding types. The internal linker reads no PDB and rejects it. */
.text
#ifdef LIBRARY_MEMBER
.globl ts_value
ts_value:
    movl $7, %eax
#else
.globl _tl_start
_tl_start:
#endif
    retq
.section .debug$T,"dr"
.p2align 2
.long 4
.short 38
.short 0x1515
.quad 0x0123456789abcdef
.quad 0x0fedcba987654321
.long 1
.asciz "compiler.pdb"
.byte 0xf3, 0xf2, 0xf1
