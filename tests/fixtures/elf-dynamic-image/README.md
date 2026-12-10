# Dynamic ELF image fixtures

Input for `src/linker_elf_dynamic_image_tests.tl` and
`scripts/verify-elf-dynamic-image.sh` (#11280).

`tls-lib-sframe.o.in` is a relocatable x86-64 ELF object built from
`tools/elf-static-oracle/dynamic-tls-lib.c.in` with GCC 16.2.1 (20260810)
and GNU binutils 2.47. It carries `.eh_frame`, GNU SFrame v3 `.sframe`,
`.tdata`/`.tbss` with general-dynamic, local-dynamic and initial-exec
accesses, and `.data.rel.ro`, so hosts whose assembler emits an older SFrame
version can still link it into a DSO with PT_GNU_SFRAME.

```sh
gcc -O1 -fPIC -Wa,--gsframe=yes -c -x c tools/elf-static-oracle/dynamic-tls-lib.c.in \
    -o tls-lib-sframe.o
```

With the same tools the rebuild is byte-identical:

```
ad0dd754b5421c8e1aa46c53a7223e574a59eb12b307316b62bbc3fea7d33229  tls-lib-sframe.o.in
```
