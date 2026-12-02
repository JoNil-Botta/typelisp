# Codegen hardware cycle reference

TypeLisp opt2 from compiler revision `6d3778ba6`, measured against Clang
23.1.3 on an AMD Ryzen 9 9950X pinned to logical CPU 27. The host used Linux
7.2.15-1-omarchy, glibc 2.44, Valgrind 3.25.1 and perf 7.2.11-1. Hardware
counts are the median of five whole-process user-mode samples collected at
100% scheduled coverage (0 multiplexing, 0 parity errors) using the 5+1
un-multiplexed split counter groups from `cycle-metadata.tsv`:
`cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u`.
Ratios are TypeLisp divided by Clang. The published CI Ir pins are
measured separately with Ubuntu Clang 18. Baseline SSE2 is the default
x86-64 SPMD backend mode, so the default SPMD pairs need no `--backend-mode`.
This C111 Wave 3 capture ran under moderate concurrent shared-host load
(load average ~9.6–12.7 across 32 logical CPUs), substantially quieter than
the heavily saturated C77 Wave 2 capture (`2ed7817eb`, load average ~65–100),
restoring higher single-thread IPC and lower preemption L1I/L1D noise alongside
the intervening compiler optimizations between `2ed7817eb` and `6d3778ba6`
(which reduced deterministic Cachegrind Ir and `-Os` binary sizes across prior
pairs).

In addition to the primary scalar (`clang -O2 -fno-vectorize -fno-slp-vectorize`)
and auto-vectorized (`clang -O2`) baselines, the realistic-kernel and FP-probe
tables include an opt-in, informational `--c-fma` leg compiled with
`clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast` (contracting FMA even
where `baseline.c` sets `#pragma STDC FP_CONTRACT OFF`). It exposes the combined
AVX2 auto-vectorization and FMA ceiling, enforces exit-status/stderr parity with
TypeLisp and self-parity across its Cachegrind and native runs, and stays out of
CI and `c-provenance.json`.

| Workload group | C reference | Pairs | Ir geomean | Cycle geomean |
| --- | --- | ---: | ---: | ---: |
| Realistic kernels (core 12) | Scalar Clang `-O2` | 12 | 1.080× | 1.102× |
| Realistic kernels (core 12) | Auto-vectorized Clang `-O2` | 12 | 1.089× | 1.108× |
| Realistic kernels (core 12) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 12 | 1.117× | 1.134× |
| Realistic kernels (pre-widening 18) | Scalar Clang `-O2` | 18 | 1.086× | 1.069× |
| Realistic kernels (pre-widening 18) | Auto-vectorized Clang `-O2` | 18 | 1.092× | 1.070× |
| Realistic kernels (pre-widening 18) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 18 | 1.112× | 1.093× |
| Realistic kernels (C49 widened 22) | Scalar Clang `-O2` | 22 | 1.185× | 1.106× |
| Realistic kernels (C49 widened 22) | Auto-vectorized Clang `-O2` | 22 | 1.228× | 1.132× |
| Realistic kernels (C49 widened 22) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 22 | 1.311× | 1.173× |
| Realistic kernels (C74 widened 26) | Scalar Clang `-O2` | 26 | 1.206× | 1.105× |
| Realistic kernels (C74 widened 26) | Auto-vectorized Clang `-O2` | 26 | 1.277× | 1.148× |
| Realistic kernels (C74 widened 26) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 26 | 1.387× | 1.191× |
| Realistic kernels (C77 widened 29) | Scalar Clang `-O2` | 29 | 1.254× | 1.166× |
| Realistic kernels (C77 widened 29) | Auto-vectorized Clang `-O2` | 29 | 1.332× | 1.212× |
| Realistic kernels (C77 widened 29) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 29 | 1.438× | 1.256× |
| Realistic kernels (C111 widened 33) | Scalar Clang `-O2` | 33 | 1.269× | 1.192× |
| Realistic kernels (C111 widened 33) | Auto-vectorized Clang `-O2` | 33 | 1.345× | 1.241× |
| Realistic kernels (C111 widened 33) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 33 | 1.485× | 1.272× |
| FP probes | Scalar Clang `-O2` | 2 | 1.030× | 1.006× |
| FP probes | Auto-vectorized Clang `-O2` | 2 | 1.030× | 1.005× |
| FP probes | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 2 | 1.441× | 1.241× |
| Default SSE2 SPMD | Default Clang `-O2` | 9 | 0.991× | 0.958× |
| AVX2 SPMD | Clang `-O2 -mavx2 -mno-avx512f` | 9 | 1.157× | 1.155× |

The core 12 are the realistic kernels that predate the second widening step;
the pre-widening 18 add `opt_bytecode_vm`, `opt_crc32`, `opt_quicksort`,
`graph_dijkstra`, `phys_nbody` and `route_http`; the C49 widened 22 add
`json_parse`, `radix_sort`, `fp_stencil_2d` and `btree_arena`; the C74 widened
26 add `compress_lz77_huff`, `crypto_chacha_sha256`, `vm_reg_interp` and
`fp_gemm_lu`; the C77 widened 29 add `ray_bvh_trace`, `regex_pikevm` and
`proto_wire_codec`; the C111 widened 33 add `olap_filter_agg`, `fp_spmv_cg`,
`search_bitboard_ab` and `sim_des_events`. Every realistic-kernel subset
geomean above is computed from the same 33-kernel measurement run. On the
8-pair SPMD baseline (excluding `spmd_image_conv`), Default SSE2 SPMD is
0.928× Ir / 0.836× cycles and AVX2 SPMD is 1.058× Ir /
0.912× cycles.

## Realistic kernels and FP probes

The leading `Ir ratio`, `Clang cycles` and `Cycle ratio` columns use scalar
`clang -O2 -fno-vectorize -fno-slp-vectorize`; `(auto)` compares the same
TypeLisp binary against auto-vectorized `clang -O2`; `(FMA)` compares it
against informational `clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast`.

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 1.238× | 181,425,536 | 161,768,124 | 1.122× | 1.247× | 1.097× | 1.250× | 1.121× |
| `gvn_table` | 1.004× | 200,499,660 | 169,846,402 | 1.180× | 1.004× | 1.176× | 1.004× | 1.173× |
| `intern_table` | 1.180× | 144,430,667 | 136,019,264 | 1.062× | 1.179× | 1.127× | 1.198× | 1.130× |
| `lex_source` | 0.833× | 183,514,011 | 182,246,963 | 1.007× | 0.833× | 0.964× | 0.833× | 0.988× |
| `liveness_scan` | 0.712× | 139,191,135 | 119,976,767 | 1.160× | 0.778× | 1.340× | 0.961× | 1.713× |
| `peephole_lines` | 0.840× | 114,866,995 | 100,438,522 | 1.144× | 0.840× | 1.140× | 0.847× | 1.155× |
| `read_sexpr` | 1.024× | 229,113,738 | 236,568,246 | 0.968× | 1.024× | 0.962× | 1.028× | 0.783× |
| `callgraph_scc` | 1.314× | 162,341,082 | 136,348,251 | 1.191× | 1.314× | 1.186× | 1.314× | 1.144× |
| `ssa_construct` | 1.332× | 188,522,809 | 174,544,745 | 1.080× | 1.350× | 1.107× | 1.356× | 1.116× |
| `sccp_lattice` | 1.262× | 204,943,662 | 176,778,849 | 1.159× | 1.262× | 1.022× | 1.282× | 1.158× |
| `regalloc_greedy` | 1.348× | 203,320,433 | 180,744,745 | 1.125× | 1.397× | 1.171× | 1.441× | 1.190× |
| `asm_render` | 1.128× | 322,084,755 | 307,649,908 | 1.047× | 1.086× | 1.056× | 1.092× | 1.128× |
| `opt_bytecode_vm` | 1.039× | 153,144,201 | 151,761,476 | 1.009× | 1.039× | 0.991× | 1.039× | 1.013× |
| `opt_crc32` | 0.804× | 484,392,532 | 484,795,240 | 0.999× | 0.804× | 0.999× | 0.804× | 1.000× |
| `opt_quicksort` | 1.036× | 602,586,099 | 564,942,560 | 1.067× | 1.036× | 1.063× | 1.036× | 1.056× |
| `graph_dijkstra` | 1.308× | 354,315,429 | 354,130,186 | 1.001× | 1.308× | 1.022× | 1.314× | 0.978× |
| `phys_nbody` | 1.160× | 164,068,267 | 161,558,641 | 1.016× | 1.160× | 1.018× | 1.185× | 1.028× |
| `route_http` | 1.330× | 88,152,927 | 92,696,205 | 0.951× | 1.330× | 0.901× | 1.330× | 1.018× |
| `json_parse` | 1.972× | 87,178,879 | 51,454,993 | 1.694× | 1.972× | 1.724× | 1.972× | 1.696× |
| `radix_sort` | 1.558× | 81,068,455 | 76,716,050 | 1.057× | 1.794× | 1.156× | 1.932× | 1.189× |
| `fp_stencil_2d` | 1.701× | 78,181,413 | 56,968,097 | 1.372× | 2.906× | 2.012× | 8.105× | 2.945× |
| `btree_arena` | 1.843× | 169,914,702 | 150,112,310 | 1.132× | 1.841× | 1.133× | 1.842× | 1.138× |
| `compress_lz77_huff` | 1.248× | 168,412,075 | 159,018,657 | 1.059× | 1.247× | 1.044× | 1.248× | 1.036× |
| `crypto_chacha_sha256` | 1.323× | 66,167,057 | 50,206,030 | 1.318× | 1.341× | 1.397× | 1.329× | 1.358× |
| `vm_reg_interp` | 1.610× | 54,248,286 | 57,936,931 | 0.936× | 1.610× | 0.946× | 1.610× | 0.946× |
| `fp_gemm_lu` | 1.159× | 52,301,634 | 47,109,669 | 1.110× | 2.343× | 1.702× | 4.792× | 2.106× |
| `ray_bvh_trace` | 1.624× | 196,410,082 | 94,228,335 | 2.084× | 1.778× | 2.178× | 2.004× | 2.203× |
| `regex_pikevm` | 2.035× | 125,968,094 | 58,061,394 | 2.170× | 1.940× | 2.051× | 1.874× | 2.206× |
| `proto_wire_codec` | 1.660× | 114,244,119 | 79,998,534 | 1.428× | 2.010× | 1.636× | 2.049× | 1.624× |
| `olap_filter_agg` | 1.125× | 200,824,068 | 188,676,424 | 1.064× | 1.109× | 1.058× | 1.242× | 1.060× |
| `fp_spmv_cg` | 1.525× | 97,006,170 | 47,729,185 | 2.032× | 1.688× | 2.262× | 2.073× | 1.791× |
| `search_bitboard_ab` | 1.255× | 98,412,085 | 67,086,342 | 1.467× | 1.422× | 1.641× | 2.605× | 1.694× |
| `sim_des_events` | 1.688× | 229,533,740 | 190,273,669 | 1.206× | 1.667× | 1.212× | 1.822× | 1.188× |

### FP probes

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `fp_taylor_exp` | 0.979× | 76,863,421 | 76,858,519 | 1.000× | 0.979× | 1.000× | 1.150× | 1.001× |
| `fp_mixed_recurrence` | 1.083× | 134,202,834 | 132,548,695 | 1.012× | 1.083× | 1.009× | 1.805× | 1.539× |

### Hardware-counter diagnosis (vs scalar Clang `-O2`)

Deltas are `TypeLisp - Scalar Clang` from median whole-process user-mode
counters (`IPC = median_instructions / median_cycles`). Negative miss deltas
favor TypeLisp; positive IPC deltas favor TypeLisp.

| Benchmark | TL IPC | Clang IPC | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 3.01 | 2.68 | +0.33 | +32,448 | +108,661 | +7,295 |
| `gvn_table` | 3.24 | 3.71 | -0.47 | +166,193 | +73,439 | +3,968 |
| `intern_table` | 2.50 | 2.24 | +0.26 | -139,352 | -584,703 | -3,321 |
| `lex_source` | 2.44 | 2.96 | -0.52 | -26,876 | +154,565 | +307 |
| `liveness_scan` | 2.68 | 2.62 | +0.07 | +23,917 | +295,881 | -2,061 |
| `peephole_lines` | 3.55 | 4.88 | -1.34 | +206,883 | +87,409 | +3,583 |
| `read_sexpr` | 2.96 | 2.80 | +0.16 | -96,347 | +149,868 | -146,001 |
| `callgraph_scc` | 2.83 | 2.50 | +0.33 | -23,649 | -157,592 | +1,633 |
| `ssa_construct` | 3.16 | 2.54 | +0.61 | -86,118 | -51,120 | +43,773 |
| `sccp_lattice` | 2.55 | 2.34 | +0.21 | +255,132 | +86,768 | +4,998 |
| `regalloc_greedy` | 2.75 | 2.29 | +0.46 | -119,429 | +110,309 | +1,333 |
| `asm_render` | 2.15 | 2.00 | +0.15 | -58,036 | +40,402 | -31,787 |
| `opt_bytecode_vm` | 4.86 | 4.72 | +0.14 | -2,482 | -1,523 | -1,598 |
| `opt_crc32` | 0.67 | 0.83 | -0.16 | -62,245 | -1,180 | -3,485 |
| `opt_quicksort` | 0.68 | 0.70 | -0.02 | +1,014,967 | -691 | -861 |
| `graph_dijkstra` | 1.31 | 0.99 | +0.33 | -155,691 | -404,416 | -19,347 |
| `phys_nbody` | 2.06 | 1.80 | +0.26 | +28,999 | -1,337 | -1,514 |
| `route_http` | 3.84 | 2.75 | +1.08 | +20,848 | +51,289 | +1,364 |
| `json_parse` | 5.29 | 4.54 | +0.75 | +58,919 | -9,256 | -1,993 |
| `radix_sort` | 5.91 | 4.01 | +1.90 | -2,328 | +43,295 | -951 |
| `fp_stencil_2d` | 5.88 | 4.74 | +1.13 | -2,368 | +16,623 | -2,521 |
| `btree_arena` | 1.61 | 0.99 | +0.62 | -95,683 | -213,172 | -970 |
| `compress_lz77_huff` | 2.13 | 1.80 | +0.32 | -95,076 | +37,300 | -1,353 |
| `crypto_chacha_sha256` | 4.93 | 4.94 | -0.01 | -2,559 | -643 | -1,557 |
| `vm_reg_interp` | 7.14 | 4.15 | +2.98 | -2,947 | -455 | -1,412 |
| `fp_gemm_lu` | 6.73 | 6.38 | +0.35 | +74,692 | +113,870 | -1,162 |
| `ray_bvh_trace` | 2.39 | 3.13 | -0.74 | +1,064,415 | +5,867 | -298 |
| `regex_pikevm` | 4.40 | 4.69 | -0.29 | +63,396 | -147 | -86 |
| `proto_wire_codec` | 4.01 | 3.45 | +0.56 | +133,272 | +3,998 | -1,251 |
| `olap_filter_agg` | 1.40 | 1.32 | +0.08 | +286,499 | +596,782 | +12,198 |
| `fp_spmv_cg` | 4.01 | 5.32 | -1.30 | +115,724 | +19,290 | -337 |
| `search_bitboard_ab` | 3.22 | 3.77 | -0.54 | +505,922 | +28,071 | -2,051 |
| `sim_des_events` | 1.87 | 1.34 | +0.53 | +158,329 | -29,489 | +1,898 |
| `fp_taylor_exp` | 1.20 | 1.22 | -0.03 | -2,319 | -1,355 | -2,650 |
| `fp_mixed_recurrence` | 1.21 | 1.13 | +0.08 | -2,419 | -1,347 | -1,425 |

## Wave 3 gap ranking and counter diagnosis

Ranked by primary scalar cycle ratio across the four new C111 Wave 3
realistic-kernel pairs (against scalar Clang `-O2`):

1. `fp_spmv_cg` — 2.032× scalar / 2.262× auto / 1.791× FMA cycles (1.525× / 1.688× / 2.073× Ir). Largest Wave 3 gap, #3 scalar cycle gap across all 33 realistic kernels (behind `regex_pikevm` and `ray_bvh_trace`), new #1 auto-vectorized cycle gap across all 33 realistic kernels, and #5 FMA cycle gap. L1D misses (8.63M vs 8.61M, +19,290) and L1I misses (8,659 vs 8,996, -337) are flat across compilers, ruling out cache pressure; instead, TypeLisp retires 2.53× as many dynamic branches (79.25M vs 31.30M) and incurs +115,724 extra branch misses (128,517 vs 12,793, 10.05×), cutting IPC by -1.30 (4.01 vs 5.32 scalar; -1.33 vs auto's 5.34) on top of the +52.5% scalar Ir surplus from bounds-checked CSR/vector indexing (and auto Clang widens the gap further by vectorizing the dense `dot`/`axpy`/`xpby` loops). Notably, informational `--c-fma` runs slower than `clang -O2` auto on this kernel (54,151,961 vs 42,878,761 cycles, IPC 3.44 vs 5.34 despite 2.073× Ir) because serial scalar `vfmadd231sd` contraction lengthens the loop-carried reduction dependency on the 7-nnz-per-row CSR SpMV inner sum.
2. `search_bitboard_ab` — 1.467× scalar / 1.641× auto / 1.694× FMA cycles (1.255× / 1.422× / 2.605× Ir). #5 scalar cycle gap across all 33 realistic kernels (#7 auto, #8 FMA). TypeLisp retires 3.13× as many dynamic branches as scalar Clang (25.27M vs 8.08M) and suffers +505,922 extra branch misses (1,077,853 vs 571,931, 1.88× — the #3 branch-miss penalty in the 33-kernel suite behind `ray_bvh_trace` and `opt_quicksort`), pulling IPC down by -0.54 (3.22 vs 3.77 scalar; -0.50 vs auto's 3.72) alongside modest L1D growth (+28,071) and lower L1I misses (-2,051). Auto-vectorized and AVX2/FMA Clang widen the cycle gap to 1.641× and 1.694×, with `-mavx2` lowering portable SWAR popcount/De Bruijn tzcnt and multi-direction bitboard shifts into hardware `popcnt`/`tzcnt` and AVX2 vector bit ops (2.605× FMA Ir).
3. `sim_des_events` — 1.206× scalar / 1.212× auto / 1.188× FMA cycles (1.688× / 1.667× / 1.822× Ir). #9 scalar cycle gap (#11 auto, #13 FMA) despite ranking #5 in scalar Ir ratio (1.688×) and emitting 1.977× `-Os` user `.text`. Higher TypeLisp IPC (1.87 vs 1.34, +0.53) absorbs most of the +68.8% Ir surplus down to 1.206× cycles because both compilers are latency-bound by irregular event-dispatch and binary-heap branch mispredictions (4,758,190 vs 4,599,861, +158,329 / 1.03×) and arena memory latency (L1D misses slightly favor TypeLisp at -29,489; L1I misses +1,898). Dynamic branches are 1.55× scalar Clang (59.62M vs 38.47M), reflecting bounds checks and 10-variant `Event` dispatch overhead largely masked behind misprediction stalls.
4. `olap_filter_agg` — 1.064× scalar / 1.058× auto / 1.060× FMA cycles (1.125× / 1.109× / 1.242× Ir). #21 scalar cycle gap (#22 auto, #23 FMA), staying within 6.4% of Clang across all three C legs despite 2.630× `-Os` user `.text` (1.463× stripped). Both compilers are pinned to low IPC (1.40 vs 1.32, +0.08) by data-dependent filter/hash-probe mispredictions (4,598,333 vs 4,311,834, +286,499 / 1.07×) and SoA column/hash-table L1D misses (9.21M vs 8.61M, +596,782 — the largest L1D miss delta in the 33-kernel suite). Even with 1.91× dynamic branches (76.72M vs 40.12M) and +12,198 L1I misses, the modest +12.5% scalar Ir overhead hides mostly behind shared memory and misprediction stalls.

Top widened gaps overall (33 realistic kernels and 9 SPMD pairs) separate into three counter signatures:

- **Instruction-count / frontend throughput** (cycle gap tracking Ir, or higher IPC absorbing a large Ir surplus): `regex_pikevm` (2.170× scalar, 2.035× Ir, -0.29 IPC, +63,396 branch misses — #1 scalar cycle and Ir ratio), `json_parse` (1.694× scalar / 1.724× auto, 1.972× Ir, +0.75 IPC, +58,919 branch misses), `proto_wire_codec` (1.428× scalar on 1.660× Ir, +0.56 IPC, +133,272 branch misses), `fp_stencil_2d` (1.372× scalar on 1.701× Ir, +1.13 IPC, -2,368 branch misses), `crypto_chacha_sha256` (1.318× scalar, 1.323× Ir, -0.01 IPC, -2,559 branch misses), `sim_des_events` (1.206× scalar on 1.688× Ir, +0.53 IPC, -29,489 L1D), `btree_arena` (1.132× scalar on 1.843× Ir, +0.62 IPC, -95,683 branch misses, -213,172 L1D) and `vm_reg_interp` (0.936× scalar despite 1.610× Ir, +2.98 IPC at 7.14 vs 4.15).
- **Branch-miss, IPC and cache-miss bottlenecks**: `ray_bvh_trace` (2.084× scalar on 1.624× Ir; -0.74 IPC, +1,064,415 branch misses — largest branch-miss penalty in the suite), `fp_spmv_cg` (2.032× scalar on 1.525× Ir; -1.30 IPC, 2.53× dynamic branches, +115,724 branch misses, flat L1D), `search_bitboard_ab` (1.467× scalar on 1.255× Ir; -0.54 IPC, 3.13× dynamic branches, +505,922 branch misses), `gvn_table` (1.180× scalar on only 1.004× Ir; -0.47 IPC, +166,193 branch misses, +73,439 L1D), `sccp_lattice` (1.159× scalar, +255,132 branch misses, +86,768 L1D), `peephole_lines` (1.144× scalar despite 0.840× Ir; -1.34 IPC — worst IPC delta in the suite — +206,883 branch misses, +87,409 L1D) and `olap_filter_agg` (1.064× scalar, +286,499 branch misses, +596,782 L1D — largest L1D delta).
- **Auto-vectorization, AVX2+FMA ceiling and SPMD codegen gaps**: `spmd_image_conv` (2.844× SSE2 on 1.675× Ir, -1.98 IPC, 2.03× branches / 7.661× AVX2 on 2.378× Ir, -2.13 IPC at 0.96 vs 3.09, 5.05× AVX2 branches — TypeLisp AVX2 takes 76.02M cycles vs 43.67M in SSE2 on flat branch/L1D misses, pointing to microcoded `vmaskmovps` masked-tail loads/stores on 254-pixel rows plus vector loop/boundary overhead), `fp_stencil_2d` (1.372× scalar to 2.012× auto and 2.945× FMA, 8.105× FMA Ir), `fp_spmv_cg` (2.032× to 2.262× auto, 1.688× auto Ir), `ray_bvh_trace` (2.084× to 2.178× auto and 2.203× FMA), `fp_gemm_lu` (1.110× scalar to 1.702× auto and 2.106× FMA, 4.792× FMA Ir), `liveness_scan` (1.160× to 1.340× auto and 1.713× FMA), `search_bitboard_ab` (1.467× to 1.641× auto and 1.694× FMA, 2.605× FMA Ir), `proto_wire_codec` (1.428× to 1.636× auto, 2.010× auto Ir), `radix_sort` (1.057× to 1.156× auto and 1.189× FMA, 1.932× FMA Ir), the `fp_mixed_recurrence` probe (1.012× scalar / 1.009× auto to 1.539× FMA, 1.805× FMA Ir), and on the remaining AVX2 SPMD pairs `spmd_short_tail` (1.115×, -0.42 IPC), `spmd_foreach_2d` (1.069×, 1.158× Ir, +12.18M L1D), `spmd_zip` (1.056×, -0.39 IPC) and `spmd_mask` (1.016×, 1.097× Ir, +7.86M L1D).

## Nine default SSE2 SPMD pairs

The reference is default `clang -O2`; TypeLisp runs the default SSE2 backend
mode with no `--backend-mode` flag. Counter deltas are `TypeLisp - Clang`.
The 9-pair geomean is 0.991× Ir / 0.958× cycles
(0.928× Ir / 0.836× cycles on the 8-pair baseline excluding `spmd_image_conv`).

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.979× | 695,738,384 | 785,118,462 | 0.886× | +0.45 | -322,369 | +737,143 | -22,975 |
| `spmd_zip` | 0.940× | 1,869,014,151 | 1,871,017,176 | 0.999× | -0.34 | -310,835 | -104,934 | -1,879 |
| `spmd_reduce` | 0.794× | 404,255,473 | 1,208,076,139 | 0.335× | +1.93 | -329,926 | -36,989 | -10,506 |
| `spmd_scan` | 0.788× | 1,240,751,320 | 1,238,230,986 | 1.002× | -0.74 | -18,485 | -38,102,659 | -16,342 |
| `spmd_shuffle` | 0.969× | 395,670,965 | 466,180,876 | 0.849× | +0.70 | -12,285 | +6,750,033 | -27,720 |
| `spmd_short_tail` | 1.007× | 567,984,109 | 632,945,129 | 0.897× | +0.54 | -1,001,905 | -648 | -1,116 |
| `spmd_mask` | 0.981× | 1,202,617,848 | 1,200,634,063 | 1.002× | -0.12 | -11,194 | +15,975,347 | +3,872 |
| `spmd_foreach_2d` | 1.002× | 369,989,366 | 352,223,825 | 1.050× | -0.21 | +125,568 | +5,796,536 | -1,456 |
| `spmd_image_conv` | 1.675× | 43,673,842 | 15,355,083 | 2.844× | -1.98 | -325 | +12,600 | +2,264 |

## Nine AVX2 SPMD pairs

The reference is `clang -O2 -mavx2 -mno-avx512f`; TypeLisp runs `--backend-mode avx2`.
Counter deltas are `TypeLisp - Clang`.
The 9-pair geomean is 1.157× Ir / 1.155× cycles
(1.058× Ir / 0.912× cycles on the 8-pair baseline excluding `spmd_image_conv`).

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.904× | 619,062,515 | 619,999,388 | 0.998× | -0.18 | -310,907 | +453,691 | -15,767 |
| `spmd_zip` | 0.979× | 849,702,129 | 804,336,534 | 1.056× | -0.39 | -1,578 | +462,458 | -1,034 |
| `spmd_reduce` | 1.200× | 174,226,219 | 319,138,097 | 0.546× | +3.20 | +5,670 | -32,937 | -420 |
| `spmd_scan` | 1.004× | 850,909,873 | 1,235,298,262 | 0.689× | +1.59 | -18,336 | -23,897,469 | -419 |
| `spmd_shuffle` | 1.186× | 379,254,524 | 380,450,048 | 0.997× | +0.42 | -6,053 | -773,257 | -4,929 |
| `spmd_short_tail` | 0.976× | 314,321,431 | 281,854,994 | 1.115× | -0.42 | -2,514 | -8,517 | -1,252 |
| `spmd_mask` | 1.097× | 317,439,201 | 312,569,122 | 1.016× | +0.45 | -2,167 | +7,859,077 | -1,035 |
| `spmd_foreach_2d` | 1.158× | 212,541,049 | 198,755,768 | 1.069× | +0.23 | -2,378 | +12,179,685 | -1,803 |
| `spmd_image_conv` | 2.378× | 76,016,315 | 9,922,730 | 7.661× | -2.13 | -370 | +11,957 | +1,928 |

## Object size at `-Os`

Geomeans of the per-pair TypeLisp over `clang -Os` ratios computed from
`target/size-vs-clang/results.tsv` (67 pairs, 0 skipped). Stripped is whole
file bytes, `.text` includes the runtime and toolchain sections, and user
`.text` drops them.

| Pair set | Stripped | `.text` | User `.text` |
| --- | ---: | ---: | ---: |
| Pre-widening 51 pairs | 0.845× | 4.787× | 1.629× |
| C49 widened 55 pairs | 0.857× | 4.739× | 1.654× |
| C74 widened 59 pairs | 0.881× | 4.630× | 1.683× |
| C77 widened 63 pairs | 0.908× | 4.492× | 1.712× |
| C111 widened 67 pairs | 0.926× | 4.354× | 1.724× |

## Reproduction

Build the compiler with `scripts/ci-verify.sh --gates bootstrap-compiler`.
Choose a logical CPU that is free of other benchmark work.

```sh
compiler=target/bootstrap-fixpoint/stage2
cpu=27
kernels=$(. scripts/lib-benchmark.sh && benchmark_ci_case_csv "$PWD" realistic-kernel)
taskset -c "$cpu" scripts/measure-instruction-counts.sh \
    --benchmarks-only --cases "$kernels,fp_taylor_exp,fp_mixed_recurrence" \
    --c-scalar --c-fma --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c111-kernels "$compiler"
spmd=spmd_map,spmd_zip,spmd_reduce,spmd_scan
spmd="$spmd,spmd_shuffle,spmd_short_tail,spmd_mask,spmd_foreach_2d,spmd_image_conv"
taskset -c "$cpu" scripts/measure-instruction-counts.sh \
    --benchmarks-only --cases "$spmd" --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c111-spmd-sse2 "$compiler"
taskset -c "$cpu" scripts/measure-spmd-mode-instruction-counts.sh \
    --modes avx2 --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c111-spmd-avx2 "$compiler"
scripts/benchmark-size-vs-clang.sh --opt-level s "$compiler"
```
