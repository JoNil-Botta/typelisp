# Codegen hardware cycle reference

TypeLisp opt2 from compiler revision `2ed7817eb`, measured against Clang
23.1.3 on an AMD Ryzen 9 9950X pinned to logical CPU 27. The host used Linux
7.2.15-1-omarchy, glibc 2.44, Valgrind 3.25.1 and perf 7.2.11-1. Hardware
counts are the median of five whole-process user-mode samples collected at
100% scheduled coverage (0 multiplexing, 0 parity errors) using the 5+1
un-multiplexed split counter groups from `cycle-metadata.tsv`:
`cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u`.
Ratios are TypeLisp divided by Clang. The published CI Ir pins are
measured separately with Ubuntu Clang 18. Baseline SSE2 is the default
x86-64 SPMD backend mode, so the default SPMD pairs need no `--backend-mode`.
Note that this C77 Wave 2 capture ran under sustained concurrent shared-host
SMT load (all 32 logical CPUs busy, load average ~65–100), which lowers
single-thread IPC and elevates preemption L1I/L1D misses relative to the
quiet-host C74 baseline (`4524aed43`) while deterministic Cachegrind Ir and
`-Os` sizes on all prior pairs remain unchanged.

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
| Realistic kernels (core 12) | Scalar Clang `-O2` | 12 | 1.089× | 1.146× |
| Realistic kernels (core 12) | Auto-vectorized Clang `-O2` | 12 | 1.099× | 1.166× |
| Realistic kernels (core 12) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 12 | 1.127× | 1.160× |
| Realistic kernels (pre-widening 18) | Scalar Clang `-O2` | 18 | 1.093× | 1.114× |
| Realistic kernels (pre-widening 18) | Auto-vectorized Clang `-O2` | 18 | 1.100× | 1.128× |
| Realistic kernels (pre-widening 18) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 18 | 1.120× | 1.129× |
| Realistic kernels (C49 widened 22) | Scalar Clang `-O2` | 22 | 1.197× | 1.177× |
| Realistic kernels (C49 widened 22) | Auto-vectorized Clang `-O2` | 22 | 1.240× | 1.218× |
| Realistic kernels (C49 widened 22) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 22 | 1.323× | 1.246× |
| Realistic kernels (C74 widened 26) | Scalar Clang `-O2` | 26 | 1.221× | 1.181× |
| Realistic kernels (C74 widened 26) | Auto-vectorized Clang `-O2` | 26 | 1.293× | 1.258× |
| Realistic kernels (C74 widened 26) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 26 | 1.404× | 1.294× |
| Realistic kernels (C77 widened 29) | Scalar Clang `-O2` | 29 | 1.274× | 1.241× |
| Realistic kernels (C77 widened 29) | Auto-vectorized Clang `-O2` | 29 | 1.352× | 1.329× |
| Realistic kernels (C77 widened 29) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 29 | 1.460× | 1.363× |
| FP probes | Scalar Clang `-O2` | 2 | 1.030× | 0.998× |
| FP probes | Auto-vectorized Clang `-O2` | 2 | 1.030× | 1.014× |
| FP probes | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 2 | 1.441× | 1.263× |
| Default SSE2 SPMD | Default Clang `-O2` | 9 | 0.992× | 0.974× |
| AVX2 SPMD | Clang `-O2 -mavx2 -mno-avx512f` | 9 | 1.159× | 1.118× |

The core 12 are the realistic kernels that predate the second widening step;
the pre-widening 18 add `opt_bytecode_vm`, `opt_crc32`, `opt_quicksort`,
`graph_dijkstra`, `phys_nbody` and `route_http`; the C49 widened 22 add
`json_parse`, `radix_sort`, `fp_stencil_2d` and `btree_arena`; the C74 widened
26 add `compress_lz77_huff`, `crypto_chacha_sha256`, `vm_reg_interp` and
`fp_gemm_lu`; the C77 widened 29 add `ray_bvh_trace`, `regex_pikevm` and
`proto_wire_codec`. Every realistic-kernel subset geomean above is computed
from the same 29-kernel measurement run. On the 8-pair SPMD baseline
(excluding Wave 2 `spmd_image_conv`), Default SSE2 SPMD is 0.929× Ir /
0.870× cycles and AVX2 SPMD is 1.058× Ir / 0.983× cycles.

## Realistic kernels and FP probes

The leading `Ir ratio`, `Clang cycles` and `Cycle ratio` columns use scalar
`clang -O2 -fno-vectorize -fno-slp-vectorize`; `(auto)` compares the same
TypeLisp binary against auto-vectorized `clang -O2`; `(FMA)` compares it
against informational `clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast`.

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 1.233× | 245,934,438 | 220,788,231 | 1.114× | 1.243× | 1.130× | 1.246× | 1.102× |
| `gvn_table` | 1.040× | 362,811,678 | 281,748,110 | 1.288× | 1.040× | 1.298× | 1.040× | 1.276× |
| `intern_table` | 1.181× | 190,043,464 | 167,492,539 | 1.135× | 1.180× | 1.089× | 1.199× | 1.140× |
| `lex_source` | 0.838× | 262,411,154 | 250,881,206 | 1.046× | 0.838× | 1.068× | 0.838× | 1.044× |
| `liveness_scan` | 0.708× | 220,672,317 | 198,700,351 | 1.111× | 0.775× | 1.230× | 0.957× | 1.463× |
| `peephole_lines` | 0.849× | 174,372,612 | 155,712,370 | 1.120× | 0.849× | 1.132× | 0.856× | 1.140× |
| `read_sexpr` | 1.050× | 302,065,777 | 302,978,877 | 0.997× | 1.050× | 1.019× | 1.055× | 0.872× |
| `callgraph_scc` | 1.311× | 255,959,949 | 201,660,693 | 1.269× | 1.311× | 1.266× | 1.311× | 1.180× |
| `ssa_construct` | 1.366× | 262,418,285 | 232,668,065 | 1.128× | 1.384× | 1.170× | 1.391× | 1.148× |
| `sccp_lattice` | 1.270× | 309,416,396 | 243,098,819 | 1.273× | 1.271× | 1.228× | 1.291× | 1.249× |
| `regalloc_greedy` | 1.355× | 293,175,915 | 250,286,797 | 1.171× | 1.404× | 1.241× | 1.449× | 1.250× |
| `asm_render` | 1.131× | 489,639,431 | 427,916,800 | 1.144× | 1.088× | 1.160× | 1.094× | 1.160× |
| `opt_bytecode_vm` | 1.039× | 239,225,772 | 226,282,881 | 1.057× | 1.039× | 1.050× | 1.039× | 1.049× |
| `opt_crc32` | 0.805× | 497,443,646 | 503,195,298 | 0.989× | 0.805× | 0.990× | 0.805× | 1.007× |
| `opt_quicksort` | 1.008× | 686,697,096 | 635,693,261 | 1.080× | 1.008× | 1.075× | 1.008× | 1.066× |
| `graph_dijkstra` | 1.319× | 435,775,064 | 444,726,572 | 0.980× | 1.320× | 1.043× | 1.325× | 0.988× |
| `phys_nbody` | 1.191× | 209,032,092 | 212,941,860 | 0.982× | 1.191× | 0.986× | 1.216× | 0.989× |
| `route_http` | 1.344× | 169,051,179 | 135,925,356 | 1.244× | 1.344× | 1.201× | 1.344× | 1.344× |
| `json_parse` | 2.002× | 157,383,284 | 79,983,501 | 1.968× | 2.002× | 1.986× | 2.002× | 1.953× |
| `radix_sort` | 1.605× | 129,014,108 | 105,735,817 | 1.220× | 1.848× | 1.382× | 1.991× | 1.432× |
| `fp_stencil_2d` | 1.701× | 124,986,478 | 70,769,820 | 1.766× | 2.906× | 2.737× | 8.107× | 4.158× |
| `btree_arena` | 1.913× | 214,356,807 | 173,834,305 | 1.233× | 1.911× | 1.170× | 1.912× | 1.222× |
| `compress_lz77_huff` | 1.255× | 206,326,756 | 192,114,212 | 1.074× | 1.253× | 1.069× | 1.254× | 1.060× |
| `crypto_chacha_sha256` | 1.472× | 97,474,011 | 63,473,990 | 1.536× | 1.492× | 1.598× | 1.479× | 1.591× |
| `vm_reg_interp` | 1.610× | 94,774,347 | 72,603,688 | 1.305× | 1.610× | 1.312× | 1.610× | 1.321× |
| `fp_gemm_lu` | 1.159× | 87,078,323 | 90,166,706 | 0.966× | 2.343× | 2.286× | 4.792× | 2.887× |
| `ray_bvh_trace` | 1.673× | 277,718,096 | 130,193,002 | 2.133× | 1.832× | 2.580× | 2.064× | 2.672× |
| `regex_pikevm` | 2.042× | 172,843,702 | 84,794,005 | 2.038× | 1.946× | 1.979× | 1.880× | 2.010× |
| `proto_wire_codec` | 1.816× | 173,299,596 | 108,320,256 | 1.600× | 2.199× | 1.906× | 2.242× | 1.823× |

### FP probes

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `fp_taylor_exp` | 0.979× | 82,184,572 | 83,847,319 | 0.980× | 0.979× | 1.016× | 1.150× | 1.048× |
| `fp_mixed_recurrence` | 1.083× | 135,668,837 | 133,616,224 | 1.015× | 1.083× | 1.012× | 1.805× | 1.521× |

### Hardware-counter diagnosis (vs scalar Clang `-O2`)

Deltas are `TypeLisp - Scalar Clang` from median whole-process user-mode
counters (`IPC = median_instructions / median_cycles`). Negative miss deltas
favor TypeLisp; positive IPC deltas favor TypeLisp.

| Benchmark | TL IPC | Clang IPC | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 2.21 | 1.97 | +0.25 | +12,936 | -104,540 | +169,431 |
| `gvn_table` | 1.85 | 2.24 | -0.38 | +108,888 | +649,543 | +103,051 |
| `intern_table` | 1.90 | 1.82 | +0.08 | -93,151 | -75,733 | +22,508 |
| `lex_source` | 1.72 | 2.15 | -0.43 | -22,425 | +192,949 | -2,086 |
| `liveness_scan` | 1.69 | 1.58 | +0.11 | +31,278 | +153,548 | +22,640 |
| `peephole_lines` | 2.36 | 3.15 | -0.79 | +78,411 | +22,002 | +107,830 |
| `read_sexpr` | 2.30 | 2.19 | +0.11 | -53,248 | +58,637 | -107,409 |
| `callgraph_scc` | 1.79 | 1.69 | +0.10 | +274,324 | +78,264 | +736 |
| `ssa_construct` | 2.33 | 1.91 | +0.42 | -45,104 | +239,494 | +109,292 |
| `sccp_lattice` | 1.70 | 1.70 | 0.00 | +242,691 | +279,263 | +166,421 |
| `regalloc_greedy` | 1.92 | 1.66 | +0.26 | -147,031 | +557,033 | +78,096 |
| `asm_render` | 1.41 | 1.44 | -0.02 | -92,510 | +49,439 | -34,694 |
| `opt_bytecode_vm` | 3.11 | 3.16 | -0.05 | -100 | -1,347 | -600 |
| `opt_crc32` | 0.65 | 0.80 | -0.15 | -61,089 | -21,636 | +80,389 |
| `opt_quicksort` | 0.58 | 0.62 | -0.04 | +838,612 | +6,689 | +3,644 |
| `graph_dijkstra` | 1.08 | 0.79 | +0.29 | -20,228 | -506,561 | -9,914 |
| `phys_nbody` | 1.66 | 1.37 | +0.29 | +25,113 | -3,430 | +2,715 |
| `route_http` | 2.02 | 1.88 | +0.14 | +63,165 | +141,866 | +31,464 |
| `json_parse` | 2.97 | 2.92 | +0.05 | +57,745 | +32,794 | +29,430 |
| `radix_sort` | 3.82 | 2.91 | +0.92 | -2,238 | -121,849 | -1,071 |
| `fp_stencil_2d` | 3.68 | 3.82 | -0.14 | -2,559 | -26,582 | +1,195 |
| `btree_arena` | 1.33 | 0.86 | +0.47 | -93,902 | -74,438 | +96 |
| `compress_lz77_huff` | 1.74 | 1.49 | +0.25 | -92,629 | +40,835 | +6,021 |
| `crypto_chacha_sha256` | 3.73 | 3.91 | -0.18 | -7,299 | -137 | +172 |
| `vm_reg_interp` | 4.08 | 3.31 | +0.77 | -2,941 | +2,224 | -1,091 |
| `fp_gemm_lu` | 4.04 | 3.33 | +0.71 | +87,563 | +265,728 | -489 |
| `ray_bvh_trace` | 1.74 | 2.26 | -0.52 | +1,112,501 | -27,700 | +50,600 |
| `regex_pikevm` | 3.22 | 3.21 | +0.01 | +52,292 | +24,335 | +89,838 |
| `proto_wire_codec` | 2.89 | 2.55 | +0.34 | +210,454 | +21,047 | +108,830 |
| `fp_taylor_exp` | 1.12 | 1.12 | 0.00 | -2,364 | -1,808 | -1,814 |
| `fp_mixed_recurrence` | 1.20 | 1.12 | +0.07 | -2,471 | -1,760 | -1,752 |

## Wave 2 gap ranking and counter diagnosis

Ranked by primary cycle ratio across the four new C77 Wave 2 pairs (three
realistic kernels against scalar Clang `-O2`, plus `spmd_image_conv` against
default SSE2 and AVX2 Clang):

1. `spmd_image_conv` — 2.416× SSE2 / 3.129× AVX2 cycles (1.676× SSE2 / 2.391× AVX2 Ir). Largest Wave 2 gap overall and the single largest gap in both SPMD tables by a wide margin, pulling the 9-pair SSE2 geomean from 0.870× to 0.974× cycles (0.929× to 0.992× Ir) and pushing the 9-pair AVX2 geomean over parity from 0.983× to 1.118× cycles (1.058× to 1.159× Ir). Branch misses (+824 SSE2, -372 AVX2) and L1D misses (+45,073 on ~2.26M SSE2; +43,906 on ~2.27M AVX2) are flat across compilers, while IPC drops sharply (-0.99 SSE2: 2.24 vs 3.23; -0.60 AVX2: 1.95 vs 2.56) and dynamic branches remain 2.04× higher in SSE2 (7.47M vs 3.66M) and 5.08× higher in AVX2 (6.56M vs 1.29M), alongside +17,981 SSE2 / +41,654 AVX2 L1I misses. Clang gains 1.91× moving from SSE2 to AVX2 (22.9M to 12.0M cycles) whereas TypeLisp gains only 1.48× (55.4M to 37.5M), pointing to vector loop, boundary-check and shuffle overhead in the 5-tap separable `f32` blur and 3x3 Sobel kernels.
2. `ray_bvh_trace` — 2.133× scalar / 2.580× auto / 2.672× FMA cycles (1.673× / 1.832× / 2.064× Ir). Largest Wave 2 realistic-kernel gap and the new #1 scalar cycle gap across all 29 realistic kernels (#2 auto, #3 FMA). TypeLisp retires 4.17× as many dynamic branches as scalar Clang (104.56M vs 25.10M) and suffers +1,112,501 branch misses (1,771,131 vs 658,630 — 2.69× Clang and the largest branch-miss penalty in the entire 29-kernel suite), depressing IPC by -0.52 (1.74 vs 2.26 scalar; -0.76 vs auto's 2.50) even though L1D misses are slightly lower (-27,700). Auto-vectorized and FMA Clang widen the gap further to 2.580× and 2.672× via branchless `minss`/`maxss` slab tests, SIMD/FMA dot and cross products, and tighter ray-triangle loops.
3. `regex_pikevm` — 2.038× scalar / 1.979× auto / 2.010× FMA cycles (2.042× / 1.946× / 1.880× Ir). New #2 scalar cycle gap and #1 scalar Ir ratio across all 29 realistic kernels (#5 auto, #4 FMA). IPC matches scalar Clang (3.22 vs 3.21, +0.01) and branch misses (+52,292) and L1D misses (+24,335) are modest relative to 172.8M cycles, while L1I misses rise by +89,838 (99,828 vs 9,990, tracking 2.046× larger `-Os` user `.text`). The cycle gap mirrors the 2.042× Ir surplus almost 1:1, pointing to instruction-count and frontend-throughput overhead in NFA bytecode dispatch and sparse-set deduplication.
4. `proto_wire_codec` — 1.600× scalar / 1.906× auto / 1.823× FMA cycles (1.816× / 2.199× / 2.242× Ir). #5 scalar cycle gap across all 29 realistic kernels (#6 auto, #6 FMA). Higher TypeLisp IPC (2.89 vs 2.55, +0.34) absorbs part of the +81.6% scalar Ir surplus down to 1.600× cycles, though TypeLisp also incurs +210,454 branch misses (904,153 vs 693,699) and +108,830 L1I misses (132,885 vs 24,055) on nearly flat L1D misses (+21,047). Auto-vectorized Clang widens the gap to 1.906× cycles (2.199× Ir) by vectorizing packed repeated-field and bulk byte-buffer loops.

Top widened gaps overall (29 realistic kernels and 9 SPMD pairs) separate into three counter signatures:

- **Instruction-count / frontend throughput** (high or matched IPC, cycle gap tracking Ir): `regex_pikevm` (2.038× scalar, 2.042× Ir, +0.01 IPC, +89,838 L1I), `json_parse` (1.968× scalar / 1.986× auto, 2.002× Ir, +0.05 IPC, +57,745 branch misses), `fp_stencil_2d` (1.766× scalar, 1.701× Ir, -2,559 branch misses, -26,582 L1D), `proto_wire_codec` (1.600× scalar on 1.816× Ir, +0.34 IPC, +210,454 branch misses, +108,830 L1I), `crypto_chacha_sha256` (1.536× scalar, 1.472× Ir, -7,299 branch misses, -137 L1D), `vm_reg_interp` (1.305× scalar on 1.610× Ir, +0.77 IPC; was 0.930× at 7.25 IPC on quiet host) and `btree_arena` (1.233× scalar on 1.913× Ir, +0.47 IPC, -93,902 branch misses, -74,438 L1D).
- **Branch-miss, IPC and cache-miss bottlenecks**: `ray_bvh_trace` (2.133× scalar on 1.673× Ir; -0.52 IPC, +1,112,501 branch misses — largest branch-miss penalty in the suite), `gvn_table` (1.288× scalar on only 1.040× Ir; -0.38 IPC, +108,888 branch misses, +649,543 L1D), `sccp_lattice` (1.273× scalar, +242,691 branch misses, +279,263 L1D, +166,421 L1I), `callgraph_scc` (1.269× scalar, 1.311× Ir, +274,324 branch misses) and `peephole_lines` (1.120× scalar despite 0.849× Ir; -0.79 IPC, +78,411 branch misses).
- **Auto-vectorization, AVX2+FMA ceiling and SPMD codegen gaps**: `fp_stencil_2d` (1.766× scalar to 2.737× auto and 4.158× FMA, 8.107× FMA Ir), `spmd_image_conv` (2.416× SSE2 on 1.676× Ir / 3.129× AVX2 on 2.391× Ir, -0.99/-0.60 IPC, 5.08× AVX2 dynamic branches), `fp_gemm_lu` (0.966× scalar to 2.286× auto and 2.887× FMA, 4.792× FMA Ir), `ray_bvh_trace` (2.133× to 2.580× auto and 2.672× FMA), `proto_wire_codec` (1.600× to 1.906× auto, 2.199× auto Ir), `liveness_scan` (1.111× to 1.230× auto and 1.463× FMA), `radix_sort` (1.220× to 1.382× auto and 1.432× FMA), the `fp_mixed_recurrence` probe (1.015× scalar / 1.012× auto to 1.521× FMA, 1.805× FMA Ir), and on the remaining AVX2 SPMD pairs `spmd_mask` (1.204×, +11.2M L1D misses), `spmd_foreach_2d` (1.156×, 1.163× Ir, +5.8M L1D) and `spmd_short_tail` (1.113×, -0.34 IPC).

## Nine default SSE2 SPMD pairs

The reference is default `clang -O2`; TypeLisp runs the default SSE2 backend
mode with no `--backend-mode` flag. Counter deltas are `TypeLisp - Clang`.
The 9-pair geomean is 0.992× Ir / 0.974× cycles
(0.929× Ir / 0.870× cycles on the 8-pair baseline excluding `spmd_image_conv`).

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.979× | 859,489,345 | 986,396,834 | 0.871× | +0.42 | -22,248 | +1,113,994 | +66,263 |
| `spmd_zip` | 0.940× | 2,782,941,114 | 2,569,726,513 | 1.083× | -0.55 | -310,234 | -2,249,652 | +1,108,893 |
| `spmd_reduce` | 0.794× | 441,466,722 | 1,211,302,658 | 0.364× | +1.65 | -329,804 | -11,461,687 | -63,962 |
| `spmd_scan` | 0.788× | 1,556,549,316 | 1,649,025,955 | 0.944× | -0.43 | -11,065 | +4,957,787 | +17,336 |
| `spmd_shuffle` | 0.969× | 636,744,807 | 634,664,918 | 1.003× | -0.13 | -11,049 | +1,044,608 | -7,034 |
| `spmd_short_tail` | 1.007× | 731,278,971 | 802,770,490 | 0.911× | +0.36 | -1,000,323 | +220,296 | +8,688 |
| `spmd_mask` | 0.981× | 1,657,350,152 | 1,610,606,309 | 1.029× | -0.21 | -9,704 | -2,245,045 | +20,821 |
| `spmd_foreach_2d` | 1.004× | 462,952,265 | 431,856,474 | 1.072× | -0.23 | +119,791 | +6,860,239 | -68,167 |
| `spmd_image_conv` | 1.676× | 55,412,938 | 22,937,083 | 2.416× | -0.99 | +824 | +45,073 | +17,981 |

## Nine AVX2 SPMD pairs

The reference is `clang -O2 -mavx2 -mno-avx512f`; TypeLisp runs `--backend-mode avx2`.
Counter deltas are `TypeLisp - Clang`.
The 9-pair geomean is 1.159× Ir / 1.118× cycles
(1.058× Ir / 0.983× cycles on the 8-pair baseline excluding `spmd_image_conv`).

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.904× | 690,741,581 | 675,910,804 | 1.022× | -0.20 | -310,649 | +607,885 | +24,356 |
| `spmd_zip` | 0.979× | 1,017,604,842 | 1,009,363,125 | 1.008× | -0.12 | -301,462 | -1,926,974 | +205,714 |
| `spmd_reduce` | 1.200× | 233,394,742 | 314,369,589 | 0.742× | +1.67 | -2,301 | -5,075,007 | -2,360 |
| `spmd_scan` | 1.004× | 1,115,016,678 | 1,459,293,252 | 0.764× | +0.93 | -11,164 | -8,938,711 | -31,028 |
| `spmd_shuffle` | 1.186× | 407,710,349 | 422,656,520 | 0.965× | +0.46 | -10,444 | -9,423,349 | -17,486 |
| `spmd_short_tail` | 0.976× | 381,429,764 | 342,749,480 | 1.113× | -0.34 | -1,819 | +39,131 | -1,043 |
| `spmd_mask` | 1.097× | 555,010,819 | 460,850,743 | 1.204× | -0.34 | -10,911 | +11,232,490 | +3,042 |
| `spmd_foreach_2d` | 1.163× | 278,182,541 | 240,561,921 | 1.156× | +0.01 | -2,916 | +5,809,955 | -24,736 |
| `spmd_image_conv` | 2.391× | 37,505,086 | 11,984,493 | 3.129× | -0.60 | -372 | +43,906 | +41,654 |

## Object size at `-Os`

Geomeans of the per-pair TypeLisp over `clang -Os` ratios computed from
`target/size-vs-clang/results.tsv` (63 pairs, 0 skipped). Stripped is whole
file bytes, `.text` includes the runtime and toolchain sections, and user
`.text` drops them.

| Pair set | Stripped | `.text` | User `.text` |
| --- | ---: | ---: | ---: |
| Pre-widening 51 pairs | 0.872× | 4.725× | 1.677× |
| C49 widened 55 pairs | 0.885× | 4.678× | 1.705× |
| C74 widened 59 pairs | 0.913× | 4.576× | 1.739× |
| C77 widened 63 pairs | 0.942× | 4.445× | 1.772× |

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
    --output target/exp/c77-kernels "$compiler"
spmd=spmd_map,spmd_zip,spmd_reduce,spmd_scan
spmd="$spmd,spmd_shuffle,spmd_short_tail,spmd_mask,spmd_foreach_2d,spmd_image_conv"
taskset -c "$cpu" scripts/measure-instruction-counts.sh \
    --benchmarks-only --cases "$spmd" --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c77-spmd-sse2 "$compiler"
taskset -c "$cpu" scripts/measure-spmd-mode-instruction-counts.sh \
    --modes avx2 --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c77-spmd-avx2 "$compiler"
scripts/benchmark-size-vs-clang.sh --opt-level s "$compiler"
```
