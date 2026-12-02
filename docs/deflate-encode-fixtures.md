# DEFLATE encoder fixtures and measurements

## Golden members

The [native encoder test](../tests/integration/stdlib_deflate_encode.tl) checks
exact bytes against these independent derivations.

- Stored and fixed examples for empty input and `hello` come from zlib 1.3.2,
  using `compressobj(0, DEFLATED, -15)` for stored and
  `compressobj(6, DEFLATED, -15, 8, Z_FIXED)` for fixed. Use `15` instead of
  `-15` for zlib framing and append `flush()` to the compressed bytes.
- The empty dynamic block has BFINAL 1, BTYPE 2, HLIT 257, HDIST 1 and
  HCLEN 18. Code-length symbols 1 and 18 have one-bit canonical codes 0 and
  1. The width sequence encodes 138 zeros, 118 zeros, then widths 1 and 1
  for EOB and distance 0. EOB writes a zero bit. The single-`A` fixture uses
  the same code-length alphabet with a width of 1 after the first 65 zeros,
  then 138 and 52 zeros, then widths 1 and 1. It ends with literal code 0
  and EOB code 1. The independent RFC bit packing gives
  `05c081000000000090ff6b00` and `05c08100000000009036ff5308` respectively.
- With preset `abc`, the raw fixed member `032200` writes only length
  symbol 257, distance symbol 2 and EOB. This match reads three bytes
  from distance three. The zlib member starts with `7820` and dictionary
  Adler-32 `024d0127`. Its trailer is also `024d0127` because the payload
  is `abc`. zlib 1.3.2 independently accepts both members with that dictionary.

The native tests also check repeated and incompressible multiblock data, the
maximum length and distance across a block boundary, overlong preset
dictionaries, every input split for short zlib members with one-byte output,
raw chunk sizes down to one byte, length-limited dynamic trees, exact budget
exhaustion and cancellation. The optional [interop probe](../tests/fixtures/deflate-encode/probe.tl)
can emit either format for an independent decoder. A local fixed-seed
differential run compared 900 members with zlib 1.3.2, including both formats,
all modes, varied block and window sizes, empty and overlong presets, repeated
data and random data. It also checked that zlib preserved a trailing
`TAIL` suffix. The checked-in test uses only TypeLisp.

## Local performance measurements

Measurements use the [repository performance protocol](../perf/README.md#what-the-checker-measures)
with whole-process opt2 binaries, matching stdout and exit status, two
identical Cachegrind instruction counts per row, and five nonmultiplexed
hardware runs per counter group. The Linux x86-64 host had a Ryzen 9 9950X
and Valgrind 3.25.1. The locally bootstrapped compiler was built from
`caa6aae93` with the encoder sources in the worktree.

Each input is 1 MiB. Source is the first MiB of the concatenation of
`src/compiler_*.tl` in bytewise filename order at that commit. Repetitive
input cycles the bytes 0 through 28. Noise uses seed 1 and outputs the
high byte of each update `seed = (1664525 * seed + 1013904223) mod 2^32`.
Block size and window are both 32768. Throughput is uncompressed MiB per
median native wall second. RSS is median peak process RSS from GNU time and
includes the input and owned output buffers. Results include file reading
and writing and describe this one-shot workload.

| Input | Mode | Compressed bytes | Output/input | Cachegrind Ir | Median cycles | MiB/s | Peak RSS (KiB) |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Source | Stored | 1048741 | 100.016% | 125063146 | 37869936 | 98.1 | 4096 |
| Source | Fixed | 233782 | 22.295% | 253472266 | 90128037 | 45.6 | 1536 |
| Source | Dynamic | 203110 | 19.370% | 266806678 | 98533112 | 41.0 | 1536 |
| Repetitive | Stored | 1048741 | 100.016% | 125063146 | 38406744 | 105.3 | 4096 |
| Repetitive | Fixed | 8261 | 0.788% | 146819894 | 39037792 | 95.2 | 1280 |
| Repetitive | Dynamic | 3099 | 0.296% | 147539113 | 39503903 | 105.1 | 1280 |
| Noise | Stored | 1048741 | 100.016% | 125063139 | 37931974 | 85.9 | 4096 |
| Noise | Fixed | 1105720 | 105.450% | 550482013 | 242954932 | 17.2 | 4352 |
| Noise | Dynamic | 1050343 | 100.169% | 564019496 | 223874578 | 18.4 | 4352 |

On source input, dynamic uses about 13% fewer compressed bytes than fixed and
has a larger workspace and instruction count. On noise, the search dominates
the compressed modes' cost and stored gives the smallest output. Streaming
uses the workspace bounds in the [encoder API](deflate.md#encoder-budgets)
plus the caller's buffers.

To reproduce, build the probe with the fresh compiler. Format 0 is raw and
format 1 is zlib. Mode 0 is stored, 1 fixed and 2 dynamic. The last optional
argument names a dictionary file.

```sh
dir=target/exp/deflate-encode
mkdir -p "$dir"
target/bootstrap-fixpoint/stage3 build tests/fixtures/deflate-encode/probe.tl \
  --stdlib-root stdlib --opt-level 2 -o "$dir/probe"
"$dir/probe" 0 2 32768 32768 "$dir/source" > "$dir/source.deflate"
valgrind --tool=cachegrind --cache-sim=no --branch-sim=no \
  --cachegrind-out-file="$dir/source.cg" \
  "$dir/probe" 0 2 32768 32768 "$dir/source" > "$dir/source.cg.deflate"
cmp "$dir/source.deflate" "$dir/source.cg.deflate"
perf stat -x, -e '{cycles:u,instructions:u}' -o "$dir/source.cycles" -- \
  "$dir/probe" 0 2 32768 32768 "$dir/source" > "$dir/source.hw.deflate"
cmp "$dir/source.deflate" "$dir/source.hw.deflate"
```

Record five separate runs for each of the groups `cycles:u,instructions:u`,
`branches:u,branch-misses:u` and
`L1-dcache-load-misses:u,L1-icache-load-misses:u`. Require 100% scheduled
coverage and check each run's output against the native reference.
