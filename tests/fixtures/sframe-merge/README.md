# GNU SFrame v3 merge fixtures

Inputs and goldens for `scripts/verify-sframe-merge.sh` (#7471).

The `.c.in` and `.s.in` sources are original test input for TypeLisp. The
`.o.in` files are relocatable x86-64 ELF objects produced from them with
GCC 16.2.1 (20260810) and GNU binutils 2.47; they let the oracle link real
SFrame v3 input on hosts whose assembler emits an older SFrame version.

```sh
CC='gcc -O1 -fno-pic -fno-stack-protector -fno-omit-frame-pointer -ffunction-sections -Wa,--gsframe=yes'
$CC -c -x c main.c.in -o main.o
gcc -O1 -fno-pic -fno-stack-protector -ffunction-sections -S -x c flex.c.in -o flex.gcc.s
{ printf '\t.cfi_sections .sframe\n'; cat flex.gcc.s; } > flex.s
as --64 -o flex.o flex.s
as --64 -o frames.o frames.s.in
as --64 -o comdat.o comdat.s.in
$CC -c -x c lib.c.in -o lib-use.o
$CC -DUNUSED_MEMBER -c -x c lib.c.in -o lib-unused.o
```

Each `X.o` is checked in as `X.o.in`. With the same tools the rebuild is
byte-identical:

```
18e90d45459392da56e1f3166edf10d69c27b11280b672184609332e4b229c19  comdat.o.in
594a8bc2ea18f20544d2cedb2320a6b7d02c968076d31dda0399887e306565fd  flex.o.in
2978a511bcf83848da5374e1094bd43b60b87348b71e51e19daf47687f86f004  frames.o.in
0c106520acd69228404a50dd44cb37acd4856576bf09fddb4fcc9ea31c9764d3  lib-unused.o.in
1fe08e5bb1f47470f2f481f80f8751acdb66018dc2c44a928c0574ff41a016f8  lib-use.o.in
8981aa27f39820c19ba755e1141f716c4695689361c533e3b7587db54ef4dc37  main.o.in
```

The link is `main.o flex.o frames.o comdat.o lib.a`, where
`lib.a` is `ar crs lib.a lib-use.o lib-unused.o`.

- `gnu.rows.expected` is the projection of `readelf --sframe` of
  `ld -static -e _tl_start --gc-sections` (GNU ld 2.47) over that link:
  descriptors named by their function symbol, row PCs relative to it,
  sorted with `LC_ALL=C`. The oracle requires the TypeLisp link to project
  to the same rows whenever GNU binutils 2.47 is available.
- `ours-sframe.expected` is the hexadecimal `.sframe` section of the
  TypeLisp link of the checked-in objects, a byte-exact regression golden.

The `stage2-sframe-merge-oracle` gate links only the checked-in objects. With
GCC and GNU binutils 2.47 installed, the full oracle also rebuilds the objects
from source and compares against GNU ld; it fails if those tools are missing:

```sh
TYPELISP_BIN=<compiler> sh scripts/verify-sframe-merge.sh --rebuild
```

To regenerate, rebuild the objects with the commands above, run `--rebuild`,
review the difference it reports, and copy `target/exp/sframe-merge/gnu.rows`
to `gnu.rows.expected` and `target/exp/sframe-merge/ours.sframe.hex` to
`ours-sframe.expected`.
