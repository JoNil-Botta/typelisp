# AMD64 /NODEFAULTLIB console fixture for merged Windows resources. Its own
# compiled tree (`.rsrc$01` directory, `.rsrc$02` payloads, like cvtres
# output) merges with the llvm-rc `.res` that verify-static-pe-link.sh links
# beside it; with `no_tree` defined the same two resources come from a second
# `.res` instead. Every check finds one resource through FindResourceExW and
# compares its size and, when the table gives one, its bytes with the file
# llvm-rc compiled (`.incbin`, assembled from the run directory).
#
# Exit 42 is success. Check n fails with exit n; 100 means the embedded
# manifest's UTF-8 active code page is not in effect.
.text
.globl _tl_start
_tl_start:
    pushq %rbx
    pushq %rsi
    pushq %rdi
    subq $32, %rsp
    callq *__imp_GetACP(%rip)
    movl $100, %ecx
    cmpl $65001, %eax
    jne fail
    leaq checks(%rip), %rbx
    movl $1, %esi
next:
    cmpq $0, (%rbx)
    je done
    xorl %ecx, %ecx
    movq (%rbx), %rdx
    movq 8(%rbx), %r8
    movl 16(%rbx), %r9d
    callq *__imp_FindResourceExW(%rip)
    testq %rax, %rax
    jz failed
    movq %rax, %rdi
    xorl %ecx, %ecx
    movq %rdi, %rdx
    callq *__imp_SizeofResource(%rip)
    cmpl 20(%rbx), %eax
    jne failed
    xorl %ecx, %ecx
    movq %rdi, %rdx
    callq *__imp_LoadResource(%rip)
    movq %rax, %rcx
    callq *__imp_LockResource(%rip)
    testq %rax, %rax
    jz failed
    movq 24(%rbx), %rdx
    testq %rdx, %rdx
    jz checked
    movl 20(%rbx), %ecx
compare:
    testl %ecx, %ecx
    jz checked
    movb (%rax), %r8b
    cmpb (%rdx), %r8b
    jne failed
    incq %rax
    incq %rdx
    decl %ecx
    jmp compare
checked:
    addq $32, %rbx
    incl %esi
    jmp next
done:
    movl $42, %ecx
    jmp fail
failed:
    movl %esi, %ecx
fail:
    callq *__imp_ExitProcess(%rip)
    int3

.section .rdata,"dr"
.p2align 3
# Type, name (an ID or a NUL-terminated uppercase UTF-16 name), language,
# size, and the expected bytes or 0 to check only the size.
checks:
    .quad 10, 7
    .long 1033, rcdata_end - rcdata
    .quad rcdata
    .quad 10, 7
    .long 1031, rcdata_de_end - rcdata_de
    .quad rcdata_de
    .quad custom_type, blob_name
    .long 1033, custom_end - custom
    .quad custom
    .quad custom_type, 300
    .long 1033, custom_end - custom
    .quad custom
    .quad 3, 1
    .long 1033, icon_end - icon
    .quad icon
    .quad 14, 1
    .long 1033, 20
    .quad 0
    .quad asm_type, 5
    .long 1033, asm_end - asm
    .quad asm
    .quad 24, 1
    .long 1033, manifest_end - manifest
    .quad manifest
    .quad 0
custom_type:
    .short 'C', 'U', 'S', 'T', 'O', 'M', 0
blob_name:
    .short 'B', 'L', 'O', 'B', 0
asm_type:
    .short 'A', 'S', 'M', 0
rcdata:
    .incbin "rcdata.bin"
rcdata_end:
rcdata_de:
    .incbin "rcdata-de.bin"
rcdata_de_end:
custom:
    .incbin "custom.bin"
custom_end:
icon:
    .incbin "app.ico", 22
icon_end:
asm:
    .incbin "asm.bin"
asm_end:
manifest:
    .incbin "manifest.xml"
manifest_end:

.ifndef no_tree

# Named type "ASM" before ID 24; each holds one name with language 1033.
.section .rsrc$01,"dr"
.p2align 2
tree:
    .long 0, 0
    .short 0, 0, 1, 1
    .long 0x80000000 + (asm_name - tree), 0x80000000 + (asm_names - tree)
    .long 24, 0x80000000 + (manifest_names - tree)
asm_names:
    .long 0, 0
    .short 0, 0, 0, 1
    .long 5, 0x80000000 + (asm_languages - tree)
manifest_names:
    .long 0, 0
    .short 0, 0, 0, 1
    .long 1, 0x80000000 + (manifest_languages - tree)
asm_languages:
    .long 0, 0
    .short 0, 0, 0, 1
    .long 1033, asm_entry - tree
manifest_languages:
    .long 0, 0
    .short 0, 0, 0, 1
    .long 1033, manifest_entry - tree
asm_entry:
    .rva asm_payload
    .long asm_payload_end - asm_payload, 0, 0
manifest_entry:
    .rva manifest_payload
    .long manifest_payload_end - manifest_payload, 0, 0
asm_name:
    .short 3, 'A', 'S', 'M'

.section .rsrc$02,"dr"
.p2align 3
asm_payload:
    .incbin "asm.bin"
asm_payload_end:
.p2align 3
manifest_payload:
    .incbin "manifest.xml"
manifest_payload_end:
.endif
