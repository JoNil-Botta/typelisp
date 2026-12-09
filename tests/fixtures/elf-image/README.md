# Final ELF images for the independent image validator

Data fixtures for src/linker_elf_image_validate_tests.tl; tests never load or
execute them. Each is a complete ELF64/LSB/x86-64 final image that the
validator must accept under the policy named in the test.

- gcc-pie.in: `gcc -O2 -fPIE -pie -Wl,--build-id=sha1 pie.c` (ET_DYN PIE,
  lazy binding, RELRO, needs libc.so.6 through /lib64/ld-linux-x86-64.so.2).
- gcc-pie-now.in: the same with `-Wl,-z,now` (every PLT slot under RELRO).
- gcc-static.in: `gcc -O2 -static -nostdlib -fno-pic -no-pie
  -fno-asynchronous-unwind-tables -Wl,--build-id=sha1 static.c` (ET_EXEC,
  no interpreter, data and BSS).
- typelisp-static.in: `typelisp build --no-prebuilt-stdlib` of
  `(define (main) : i64 42)` through TypeLisp's own static ELF linker.

pie.c:

```c
#include <stdio.h>
int counter = 3;
int main(int argc, char **argv) { counter += argc; printf("%s %d\n", argv[0], counter); return 0; }
```

static.c:

```c
volatile long data_value = 7;
volatile long bss_value;
void _start(void) {
    bss_value = data_value + 1;
    __asm__ volatile("mov $60, %%eax\n xor %%edi, %%edi\n syscall" ::: "rax", "rdi", "memory");
    for (;;) {}
}
```

The shared-object case reuses tests/fixtures/elf-dso/gcc-both.in.

Producers: gcc (GCC) 16.2.1 20260810, GNU ld (GNU Binutils) 2.47, glibc
2.44, TypeLisp stage0 of main@c9b23fdb97.

767bf4217bd679d3c3b7f6dab25a60c182949ada41008d08b00ca5e92eede2de  gcc-pie.in
e898b7ba30f44e4a1d310382cdb9543507c146c709a07f222009512ca0c568a6  gcc-pie-now.in
90dba3ec614468f4505e2268af6115136f3b63bf974cfeafefeca2ebcab9e70b  gcc-static.in
dcdd44c4ec53228312fc1d354b1741a2f4bcb8db1e140c349d5e263b9eb7a3ec  typelisp-static.in
