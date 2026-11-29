# Codegen hardware cycle reference

TypeLisp opt2 from compiler revision `4524aed43`, measured against Clang
23.1.3 on an AMD Ryzen 9 9950X pinned to logical CPU 30. The host used Linux
7.2.15-1-omarchy, glibc 2.44, Valgrind 3.25.1 and perf 7.2.11-1. Hardware
counts are the median of five whole-process user-mode samples collected at
100% scheduled coverage (0 multiplexing, 0 parity errors) using the 5+1
un-multiplexed split counter groups from `cycle-metadata.tsv`:
`cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u`.
Ratios are TypeLisp divided by Clang. The published CI Ir pins are
measured separately with Ubuntu Clang 18. Baseline SSE2 is the default
x86-64 SPMD backend mode, so the default SPMD pairs need no `--backend-mode`.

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
| Realistic kernels (core 12) | Scalar Clang `-O2` | 12 | 1.089× | 1.106× |
| Realistic kernels (core 12) | Auto-vectorized Clang `-O2` | 12 | 1.099× | 1.117× |
| Realistic kernels (core 12) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 12 | 1.127× | 1.122× |
| Realistic kernels (pre-widening 18) | Scalar Clang `-O2` | 18 | 1.093× | 1.079× |
| Realistic kernels (pre-widening 18) | Auto-vectorized Clang `-O2` | 18 | 1.100× | 1.086× |
| Realistic kernels (pre-widening 18) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 18 | 1.120× | 1.094× |
| Realistic kernels (C49 widened 22) | Scalar Clang `-O2` | 22 | 1.197× | 1.123× |
| Realistic kernels (C49 widened 22) | Auto-vectorized Clang `-O2` | 22 | 1.240× | 1.156× |
| Realistic kernels (C49 widened 22) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 22 | 1.323× | 1.185× |
| Realistic kernels (C74 widened 26) | Scalar Clang `-O2` | 26 | 1.221× | 1.122× |
| Realistic kernels (C74 widened 26) | Auto-vectorized Clang `-O2` | 26 | 1.293× | 1.168× |
| Realistic kernels (C74 widened 26) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 26 | 1.404× | 1.205× |
| FP probes | Scalar Clang `-O2` | 2 | 1.030× | 1.005× |
| FP probes | Auto-vectorized Clang `-O2` | 2 | 1.030× | 1.005× |
| FP probes | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 2 | 1.441× | 1.241× |
| Default SSE2 SPMD | Default Clang `-O2` | 8 | 0.929× | 0.841× |
| AVX2 SPMD | Clang `-O2 -mavx2 -mno-avx512f` | 8 | 1.058× | 0.931× |

The core 12 are the realistic kernels that predate the second widening step;
the pre-widening 18 add `opt_bytecode_vm`, `opt_crc32`, `opt_quicksort`,
`graph_dijkstra`, `phys_nbody` and `route_http`; the C49 widened 22 add
`json_parse`, `radix_sort`, `fp_stencil_2d` and `btree_arena`; the C74 widened
26 add `compress_lz77_huff`, `crypto_chacha_sha256`, `vm_reg_interp` and
`fp_gemm_lu`. Every realistic-kernel subset geomean above is computed from the
same 26-kernel measurement run.

## Realistic kernels and FP probes

The leading `Ir ratio`, `Clang cycles` and `Cycle ratio` columns use scalar
`clang -O2 -fno-vectorize -fno-slp-vectorize`; `(auto)` compares the same
TypeLisp binary against auto-vectorized `clang -O2`; `(FMA)` compares it
against informational `clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast`.

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 1.233× | 168,374,974 | 158,384,906 | 1.063× | 1.243× | 1.053× | 1.246× | 1.042× |
| `gvn_table` | 1.040× | 207,086,254 | 162,204,138 | 1.277× | 1.040× | 1.273× | 1.040× | 1.275× |
| `intern_table` | 1.181× | 134,550,918 | 125,100,691 | 1.076× | 1.180× | 1.073× | 1.199× | 1.077× |
| `lex_source` | 0.838× | 186,710,644 | 185,250,383 | 1.008× | 0.838× | 1.003× | 0.838× | 1.008× |
| `liveness_scan` | 0.708× | 127,017,906 | 120,523,879 | 1.054× | 0.775× | 1.184× | 0.957× | 1.422× |
| `peephole_lines` | 0.849× | 107,427,749 | 103,167,530 | 1.041× | 0.849× | 1.073× | 0.856× | 1.077× |
| `read_sexpr` | 1.050× | 225,022,727 | 235,413,053 | 0.956× | 1.050× | 0.952× | 1.055× | 0.776× |
| `callgraph_scc` | 1.311× | 163,146,628 | 133,128,754 | 1.225× | 1.311× | 1.212× | 1.311× | 1.211× |
| `ssa_construct` | 1.366× | 188,180,661 | 169,855,607 | 1.108× | 1.384× | 1.119× | 1.391× | 1.137× |
| `sccp_lattice` | 1.270× | 203,856,530 | 168,147,828 | 1.212× | 1.271× | 1.196× | 1.291× | 1.205× |
| `regalloc_greedy` | 1.355× | 205,015,235 | 179,584,417 | 1.142× | 1.404× | 1.197× | 1.449× | 1.217× |
| `asm_render` | 1.131× | 321,399,589 | 277,884,556 | 1.157× | 1.088× | 1.112× | 1.094× | 1.148× |
| `opt_bytecode_vm` | 1.039× | 152,213,105 | 152,330,181 | 0.999× | 1.039× | 1.007× | 1.039× | 1.008× |
| `opt_crc32` | 0.805× | 484,488,722 | 484,826,498 | 0.999× | 0.805× | 0.999× | 0.805× | 1.000× |
| `opt_quicksort` | 1.008× | 586,335,237 | 567,462,047 | 1.033× | 1.008× | 1.020× | 1.008× | 1.023× |
| `graph_dijkstra` | 1.319× | 352,530,872 | 342,576,000 | 1.029× | 1.320× | 1.041× | 1.325× | 1.029× |
| `phys_nbody` | 1.191× | 167,734,373 | 161,401,852 | 1.039× | 1.191× | 1.040× | 1.216× | 1.052× |
| `route_http` | 1.344× | 98,327,872 | 92,445,790 | 1.064× | 1.344× | 1.063× | 1.344× | 1.141× |
| `json_parse` | 2.002× | 88,543,547 | 49,009,771 | 1.807× | 2.002× | 1.827× | 2.002× | 1.825× |
| `radix_sort` | 1.605× | 86,092,199 | 76,669,185 | 1.123× | 1.848× | 1.229× | 1.991× | 1.257× |
| `fp_stencil_2d` | 1.701× | 78,236,527 | 56,327,826 | 1.389× | 2.906× | 2.074× | 8.107× | 3.134× |
| `btree_arena` | 1.913× | 173,216,541 | 148,552,275 | 1.166× | 1.911× | 1.164× | 1.912× | 1.160× |
| `compress_lz77_huff` | 1.255× | 167,459,629 | 159,112,102 | 1.052× | 1.253× | 0.994× | 1.254× | 1.042× |
| `crypto_chacha_sha256` | 1.472× | 71,283,124 | 50,191,401 | 1.420× | 1.492× | 1.507× | 1.479× | 1.482× |
| `vm_reg_interp` | 1.610× | 53,387,362 | 57,386,092 | 0.930× | 1.610× | 0.929× | 1.610× | 0.929× |
| `fp_gemm_lu` | 1.159× | 52,009,630 | 46,425,007 | 1.120× | 2.343× | 1.700× | 4.792× | 2.110× |

### FP probes

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `fp_taylor_exp` | 0.979× | 76,791,307 | 76,758,730 | 1.000× | 0.979× | 1.000× | 1.150× | 1.003× |
| `fp_mixed_recurrence` | 1.083× | 134,108,419 | 132,937,602 | 1.009× | 1.083× | 1.009× | 1.805× | 1.535× |

### Hardware-counter diagnosis (vs scalar Clang `-O2`)

Deltas are `TypeLisp - Scalar Clang` from median whole-process user-mode
counters (`IPC = median_instructions / median_cycles`). Negative miss deltas
favor TypeLisp; positive IPC deltas favor TypeLisp.

| Benchmark | TL IPC | Clang IPC | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 3.23 | 2.74 | +0.49 | +30,489 | -8,623 | +2,791 |
| `gvn_table` | 3.25 | 3.89 | -0.64 | +168,318 | +97,395 | -395 |
| `intern_table` | 2.68 | 2.43 | +0.25 | -108,787 | -243,642 | -1,597 |
| `lex_source` | 2.41 | 2.91 | -0.50 | -8,232 | +156,842 | +590 |
| `liveness_scan` | 2.93 | 2.60 | +0.32 | +19,808 | -1,959,963 | -10,647 |
| `peephole_lines` | 3.83 | 4.75 | -0.92 | +135,009 | +87,663 | -52 |
| `read_sexpr` | 3.09 | 2.81 | +0.27 | -47,375 | +147,849 | -115,007 |
| `callgraph_scc` | 2.81 | 2.56 | +0.25 | -3,378 | -153,398 | +806 |
| `ssa_construct` | 3.25 | 2.62 | +0.63 | -71,935 | -57,977 | +18,609 |
| `sccp_lattice` | 2.58 | 2.46 | +0.12 | +256,588 | +136,316 | -920 |
| `regalloc_greedy` | 2.74 | 2.31 | +0.43 | -153,660 | +95,600 | -764 |
| `asm_render` | 2.15 | 2.21 | -0.06 | -42,232 | +24,495 | +34,316 |
| `opt_bytecode_vm` | 4.89 | 4.70 | +0.19 | -2,647 | -1,402 | -1,540 |
| `opt_crc32` | 0.67 | 0.83 | -0.16 | -62,440 | -1,308 | -4,543 |
| `opt_quicksort` | 0.68 | 0.69 | -0.02 | +831,263 | -1,673 | -895 |
| `graph_dijkstra` | 1.33 | 1.02 | +0.31 | +3,629 | -330,903 | -1,332 |
| `phys_nbody` | 2.07 | 1.81 | +0.26 | +28,402 | -1,255 | -1,480 |
| `route_http` | 3.47 | 2.76 | +0.71 | +28,553 | +51,244 | +578 |
| `json_parse` | 5.28 | 4.77 | +0.52 | +58,566 | -8,722 | -1,145 |
| `radix_sort` | 5.73 | 4.01 | +1.72 | -2,410 | +29,145 | -802 |
| `fp_stencil_2d` | 5.87 | 4.80 | +1.08 | -2,515 | +37,418 | -831 |
| `btree_arena` | 1.64 | 1.00 | +0.64 | -94,605 | -74,917 | -196 |
| `compress_lz77_huff` | 2.15 | 1.80 | +0.35 | -105,451 | +17,620 | -2,659 |
| `crypto_chacha_sha256` | 5.10 | 4.94 | +0.16 | -2,639 | -1,045 | -1,186 |
| `vm_reg_interp` | 7.25 | 4.19 | +3.06 | -4,550 | +1,100 | -1,493 |
| `fp_gemm_lu` | 6.76 | 6.48 | +0.29 | +78,474 | +94,290 | -1,461 |
| `fp_taylor_exp` | 1.20 | 1.23 | -0.03 | -2,369 | -1,362 | -1,533 |
| `fp_mixed_recurrence` | 1.21 | 1.13 | +0.08 | -2,411 | -1,404 | -1,521 |

## Wave 1 gap ranking and counter diagnosis

Ranked by scalar cycle ratio across the four new C74 Wave 1 pairs:

1. `crypto_chacha_sha256` — 1.420× scalar / 1.507× auto / 1.482× FMA cycles (1.472× / 1.492× / 1.479× Ir). Largest Wave 1 scalar gap (#2 scalar gap across all 26 kernels). Branch misses (-2,639), L1D misses (-1,045) and L1I misses (-1,186) are all negligible and lower than Clang, while IPC is slightly higher (5.10 vs 4.94, +0.16). The cycle gap tracks the +47.2% Ir surplus directly, indicating instruction-count, register-pressure/spill and frontend-throughput overhead in the 16-word ARX and SHA-256 rounds.
2. `fp_gemm_lu` — 1.120× scalar / 1.700× auto / 2.110× FMA cycles (1.159× / 2.343× / 4.792× Ir). Largest Wave 1 auto-vectorized and FMA gap (#3 auto and #2 FMA across all 26 kernels). Against scalar Clang the gap is modest (6.76 vs 6.48 IPC, +0.29, +78,474 branch misses, +94,290 L1D misses on 1.159× Ir); the jump to 1.700× auto and 2.110× FMA is dominated by Clang's SIMD auto-vectorization and FMA contraction ceiling on the blocked GEMM and LU updates.
3. `compress_lz77_huff` — 1.052× scalar / 0.994× auto / 1.042× FMA cycles (1.255× / 1.253× / 1.254× Ir). Both binaries are bound by unpredictable match-finder branches (2,494,351 vs 2,599,802, -105,451) and hash-chain L1D misses (2,937,643 vs 2,920,023, +17,620); higher TypeLisp IPC (2.15 vs 1.80, +0.35) absorbs most of the +25.5% Ir surplus inside those miss latencies.
4. `vm_reg_interp` — 0.930× scalar / 0.929× auto / 0.929× FMA cycles (1.610× Ir across all three C legs). Faster than Clang in cycles despite +61.0% Ir: branch misses (-4,550), L1D misses (+1,100) and L1I misses (-1,493) match Clang, while TypeLisp retires at 7.25 IPC vs Clang's 4.19 IPC (+3.06), showing that Clang's dispatch/ALU path is latency-bound while TypeLisp's extra instructions execute off the critical path.

Top widened gaps overall (26 realistic kernels) separate into three counter signatures:

- **Instruction-count / frontend throughput** (high IPC, flat or favorable misses): `json_parse` (1.807× scalar / 1.827× auto, 2.002× Ir, +0.52 IPC, +58,566 branch misses, -8,722 L1D), `crypto_chacha_sha256` (1.420× scalar, 1.472× Ir), `fp_stencil_2d` (1.389× scalar, 1.701× Ir, +1.08 IPC), `callgraph_scc` (1.225× scalar, 1.311× Ir, -153,398 L1D), `btree_arena` (1.166× scalar on 1.913× Ir, +0.64 IPC, -94,605 branch misses, -74,917 L1D) and `radix_sort` (1.123× scalar on 1.605× Ir, +1.72 IPC).
- **IPC, dependency, branch-miss and cache-miss bottlenecks**: `gvn_table` (1.277× scalar on only 1.040× Ir; -0.64 IPC, +168,318 branch misses, +97,395 L1D), `sccp_lattice` (1.212× scalar, +256,588 branch misses, +136,316 L1D), `asm_render` (1.157× scalar, -0.06 IPC, +34,316 L1I misses — largest L1I penalty in the suite) and `peephole_lines` (1.041× scalar despite 0.849× Ir; -0.92 IPC, +135,009 branch misses, +87,663 L1D).
- **Auto-vectorization and AVX2+FMA ceiling**: `fp_stencil_2d` (1.389× scalar to 2.074× auto and 3.134× FMA, 8.107× FMA Ir), `fp_gemm_lu` (1.120× to 1.700× and 2.110×, 4.792× FMA Ir), `liveness_scan` (1.054× to 1.184× and 1.422× as Clang vectorizes the bitset loop), `radix_sort` (1.123× to 1.229× and 1.257×) and the `fp_mixed_recurrence` probe (1.009× scalar/auto to 1.535× FMA, 1.805× FMA Ir).

## Eight default SSE2 SPMD pairs

The reference is default `clang -O2`; TypeLisp runs the default SSE2 backend
mode with no `--backend-mode` flag. Counter deltas are `TypeLisp - Clang`.

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.979× | 697,884,878 | 761,303,576 | 0.917× | +0.30 | -12,233 | +341,267 | -36,043 |
| `spmd_zip` | 0.940× | 1,869,006,549 | 1,866,475,862 | 1.001× | -0.35 | -310,383 | -250,046 | -632 |
| `spmd_reduce` | 0.794× | 404,210,096 | 1,208,080,730 | 0.335× | +1.93 | -329,741 | -31,509 | -9,947 |
| `spmd_scan` | 0.788× | 1,242,429,044 | 1,236,846,770 | 1.005× | -0.75 | -19,542 | -34,347,124 | -18,937 |
| `spmd_shuffle` | 0.969× | 396,837,908 | 466,024,585 | 0.852× | +0.68 | -2,829 | +6,374,345 | -25,669 |
| `spmd_short_tail` | 1.007× | 567,932,594 | 633,138,681 | 0.897× | +0.54 | -1,002,001 | -1,115 | -1,160 |
| `spmd_mask` | 0.981× | 1,202,572,155 | 1,200,693,530 | 1.002× | -0.12 | -11,367 | +16,071,088 | -8,898 |
| `spmd_foreach_2d` | 1.004× | 369,816,782 | 349,449,570 | 1.058× | -0.23 | +122,600 | +6,805,664 | -1,631 |

## Eight AVX2 SPMD pairs

The reference is `clang -O2 -mavx2 -mno-avx512f`; TypeLisp runs `--backend-mode avx2`.
Counter deltas are `TypeLisp - Clang`.

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.904× | 654,999,457 | 620,039,839 | 1.056× | -0.27 | -311,077 | +439,877 | -9,114 |
| `spmd_zip` | 0.979× | 843,462,946 | 802,057,362 | 1.052× | -0.37 | -301,237 | -455,206 | -1,203 |
| `spmd_reduce` | 1.200× | 174,411,294 | 319,082,978 | 0.547× | +3.19 | -2,292 | -68,805 | -7,826 |
| `spmd_scan` | 1.004× | 934,714,401 | 1,236,884,548 | 0.756× | +1.14 | -9,460 | -22,081,874 | -7,331 |
| `spmd_shuffle` | 1.186× | 380,650,546 | 380,198,834 | 1.001× | +0.41 | -12,375 | -976,876 | -7,914 |
| `spmd_short_tail` | 0.976× | 314,428,455 | 281,792,220 | 1.116× | -0.42 | -2,365 | -5,158 | -1,154 |
| `spmd_mask` | 1.097× | 317,893,600 | 313,331,410 | 1.015× | +0.46 | -11,507 | +7,419,859 | -1,791 |
| `spmd_foreach_2d` | 1.163× | 215,669,567 | 198,897,284 | 1.084× | +0.20 | -2,244 | +14,095,657 | -1,623 |

## Object size at `-Os`

Geomeans of the per-pair TypeLisp over `clang -Os` ratios computed from
`target/size-vs-clang/results.tsv` (59 pairs, 0 skipped). Stripped is whole
file bytes, `.text` includes the runtime and toolchain sections, and user
`.text` drops them.

| Pair set | Stripped | `.text` | User `.text` |
| --- | ---: | ---: | ---: |
| Pre-widening 51 pairs | 0.872× | 4.725× | 1.677× |
| C49 widened 55 pairs | 0.885× | 4.678× | 1.705× |
| C74 widened 59 pairs | 0.913× | 4.576× | 1.739× |

## Reproduction

Build the compiler with `scripts/ci-verify.sh --gates bootstrap-compiler`.
Choose a logical CPU that is free of other benchmark work.

```sh
compiler=target/bootstrap-fixpoint/stage2
cpu=30
kernels=$(. scripts/lib-benchmark.sh && benchmark_ci_case_csv "$PWD" realistic-kernel)
taskset -c "$cpu" scripts/measure-instruction-counts.sh \
    --benchmarks-only --cases "$kernels,fp_taylor_exp,fp_mixed_recurrence" \
    --c-scalar --c-fma --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c74-kernels "$compiler"
spmd=spmd_map,spmd_zip,spmd_reduce,spmd_scan
spmd="$spmd,spmd_shuffle,spmd_short_tail,spmd_mask,spmd_foreach_2d"
taskset -c "$cpu" scripts/measure-instruction-counts.sh \
    --benchmarks-only --cases "$spmd" --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c74-spmd-sse2 "$compiler"
taskset -c "$cpu" scripts/measure-spmd-mode-instruction-counts.sh \
    --modes avx2 --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c74-spmd-avx2 "$compiler"
scripts/benchmark-size-vs-clang.sh --opt-level s "$compiler"
```
