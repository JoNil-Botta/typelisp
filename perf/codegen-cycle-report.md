# Codegen hardware cycle reference

TypeLisp opt2 from compiler revision `2198e345ca` (the exact pre-`#1/#2/#7`
Self-Compile Codegen Wave 1 baseline with all four Wave 4 pairs landed),
measured against Clang 23.1.5 on an AMD Ryzen 9 9950X pinned to logical CPU 27.
The host used Linux 7.3.6-11-omarchy, glibc 2.44, Valgrind 3.25.1 and perf
7.3.7-1. Hardware counts are the median of five whole-process user-mode samples
collected at 100% scheduled coverage (0 multiplexing, 0 parity errors) using the
single 6-counter un-multiplexed group from `cycle-metadata.tsv`:
`cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u,L1-icache-load-misses:u`.
Ratios are TypeLisp divided by Clang. The published CI Ir pins are measured
separately with Ubuntu Clang 18. Baseline SSE2 is the default x86-64 SPMD
backend mode, so the default SPMD pairs need no `--backend-mode`. This C191
Wave 4 capture ran under light concurrent shared-host load (1-minute load
average ~3.7–6.4 across 32 logical CPUs during the hardware cycle runs, and
~5.0–8.5 during the `-Os` size sweep), quieter than the C111 Wave 3 capture
(`6d3778ba6`, load average ~9.6–12.7), alongside the intervening compiler
optimizations between `6d3778ba6` and `2198e345ca` (which lowered the C111
33-kernel scalar geomean from 1.269× Ir / 1.192× cycles to 1.101× Ir / 1.066×
cycles, cut AVX2 `spmd_image_conv` from 7.661× to 1.371× cycles, and reduced
`-Os` user `.text` from 1.724× to 1.619× on the 67-pair set).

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
| Realistic kernels (core 12) | Scalar Clang `-O2` | 12 | 1.058× | 1.085× |
| Realistic kernels (core 12) | Auto-vectorized Clang `-O2` | 12 | 1.067× | 1.098× |
| Realistic kernels (core 12) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 12 | 1.094× | 1.098× |
| Realistic kernels (pre-widening 18) | Scalar Clang `-O2` | 18 | 1.064× | 1.053× |
| Realistic kernels (pre-widening 18) | Auto-vectorized Clang `-O2` | 18 | 1.070× | 1.062× |
| Realistic kernels (pre-widening 18) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 18 | 1.090× | 1.067× |
| Realistic kernels (C49 widened 22) | Scalar Clang `-O2` | 22 | 1.086× | 1.058× |
| Realistic kernels (C49 widened 22) | Auto-vectorized Clang `-O2` | 22 | 1.125× | 1.090× |
| Realistic kernels (C49 widened 22) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 22 | 1.201× | 1.113× |
| Realistic kernels (C74 widened 26) | Scalar Clang `-O2` | 26 | 1.081× | 1.046× |
| Realistic kernels (C74 widened 26) | Auto-vectorized Clang `-O2` | 26 | 1.145× | 1.095× |
| Realistic kernels (C74 widened 26) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 26 | 1.243× | 1.123× |
| Realistic kernels (C77 widened 29) | Scalar Clang `-O2` | 29 | 1.089× | 1.057× |
| Realistic kernels (C77 widened 29) | Auto-vectorized Clang `-O2` | 29 | 1.156× | 1.105× |
| Realistic kernels (C77 widened 29) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 29 | 1.248× | 1.135× |
| Realistic kernels (C111 widened 33) | Scalar Clang `-O2` | 33 | 1.101× | 1.066× |
| Realistic kernels (C111 widened 33) | Auto-vectorized Clang `-O2` | 33 | 1.167× | 1.116× |
| Realistic kernels (C111 widened 33) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 33 | 1.288× | 1.137× |
| Realistic kernels (C191 widened 37) | Scalar Clang `-O2` | 37 | 1.146× | 1.110× |
| Realistic kernels (C191 widened 37) | Auto-vectorized Clang `-O2` | 37 | 1.222× | 1.166× |
| Realistic kernels (C191 widened 37) | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 37 | 1.339× | 1.186× |
| FP probes | Scalar Clang `-O2` | 2 | 1.030× | 1.006× |
| FP probes | Auto-vectorized Clang `-O2` | 2 | 1.030× | 1.006× |
| FP probes | AVX2+FMA Clang `-O2 -mavx2 -mfma` (informational) | 2 | 1.441× | 1.231× |
| Default SSE2 SPMD | Default Clang `-O2` | 9 | 0.968× | 0.905× |
| AVX2 SPMD | Clang `-O2 -mavx2 -mno-avx512f` | 9 | 1.115× | 0.957× |

The core 12 are the realistic kernels that predate the second widening step;
the pre-widening 18 add `opt_bytecode_vm`, `opt_crc32`, `opt_quicksort`,
`graph_dijkstra`, `phys_nbody` and `route_http`; the C49 widened 22 add
`json_parse`, `radix_sort`, `fp_stencil_2d` and `btree_arena`; the C74 widened
26 add `compress_lz77_huff`, `crypto_chacha_sha256`, `vm_reg_interp` and
`fp_gemm_lu`; the C77 widened 29 add `ray_bvh_trace`, `regex_pikevm` and
`proto_wire_codec`; the C111 widened 33 add `olap_filter_agg`, `fp_spmv_cg`,
`search_bitboard_ab` and `sim_des_events`; the C191 widened 37 add
`large_multimod_ir`, `ast_pool_typecheck`, `ownership_worklist_dfa` and
`asm_stream_rewrite`. Every realistic-kernel subset geomean above is computed
from the same 37-kernel measurement run. On the 8-pair SPMD baseline (excluding
`spmd_image_conv`), Default SSE2 SPMD is 0.928× Ir / 0.839× cycles and AVX2
SPMD is 1.056× Ir / 0.915× cycles.

## Realistic kernels and FP probes

The leading `Ir ratio`, `Clang cycles` and `Cycle ratio` columns use scalar
`clang -O2 -fno-vectorize -fno-slp-vectorize`; `(auto)` compares the same
TypeLisp binary against auto-vectorized `clang -O2`; `(FMA)` compares it
against informational `clang -O2 -mavx2 -mfma -mno-avx512f -ffp-contract=fast`.

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 1.224× | 166,088,067 | 157,646,217 | 1.054× | 1.233× | 1.041× | 1.236× | 1.034× |
| `gvn_table` | 0.995× | 190,960,717 | 161,075,306 | 1.186× | 0.995× | 1.175× | 0.995× | 1.171× |
| `intern_table` | 1.185× | 130,868,937 | 124,033,737 | 1.055× | 1.184× | 1.052× | 1.203× | 1.056× |
| `lex_source` | 0.749× | 166,335,459 | 185,407,141 | 0.897× | 0.749× | 0.899× | 0.749× | 0.900× |
| `liveness_scan` | 0.701× | 114,941,396 | 101,591,922 | 1.131× | 0.766× | 1.279× | 0.947× | 1.518× |
| `peephole_lines` | 0.829× | 108,326,622 | 102,643,976 | 1.055× | 0.829× | 1.070× | 0.836× | 1.088× |
| `read_sexpr` | 1.023× | 230,855,365 | 237,313,733 | 0.973× | 1.024× | 0.971× | 1.028× | 0.798× |
| `callgraph_scc` | 1.263× | 158,773,549 | 129,242,297 | 1.228× | 1.263× | 1.226× | 1.263× | 1.198× |
| `ssa_construct` | 1.313× | 185,415,758 | 168,517,412 | 1.100× | 1.331× | 1.108× | 1.337× | 1.121× |
| `sccp_lattice` | 1.242× | 200,724,718 | 169,171,196 | 1.187× | 1.242× | 1.171× | 1.262× | 1.179× |
| `regalloc_greedy` | 1.332× | 199,127,720 | 179,579,357 | 1.109× | 1.381× | 1.163× | 1.425× | 1.182× |
| `asm_render` | 1.115× | 301,405,749 | 277,530,089 | 1.086× | 1.073× | 1.086× | 1.079× | 1.078× |
| `opt_bytecode_vm` | 1.039× | 152,379,911 | 150,942,865 | 1.010× | 1.039× | 1.010× | 1.039× | 1.010× |
| `opt_crc32` | 0.802× | 484,104,564 | 484,724,840 | 0.999× | 0.802× | 0.999× | 0.802× | 1.000× |
| `opt_quicksort` | 1.035× | 570,745,704 | 549,352,167 | 1.039× | 1.035× | 1.040× | 1.035× | 1.041× |
| `graph_dijkstra` | 1.277× | 354,207,841 | 341,540,234 | 1.037× | 1.278× | 1.042× | 1.283× | 1.038× |
| `phys_nbody` | 1.117× | 166,783,607 | 161,246,188 | 1.034× | 1.117× | 1.034× | 1.141× | 1.045× |
| `route_http` | 1.263× | 79,190,243 | 92,729,416 | 0.854× | 1.263× | 0.854× | 1.263× | 0.918× |
| `json_parse` | 1.319× | 61,189,413 | 48,580,487 | 1.260× | 1.319× | 1.256× | 1.319× | 1.248× |
| `radix_sort` | 1.122× | 75,363,651 | 76,352,580 | 0.987× | 1.292× | 1.081× | 1.391× | 1.109× |
| `fp_stencil_2d` | 1.019× | 57,169,280 | 56,287,271 | 1.016× | 1.741× | 1.521× | 4.855× | 2.225× |
| `btree_arena` | 1.333× | 158,060,671 | 146,802,292 | 1.077× | 1.332× | 1.079× | 1.333× | 1.076× |
| `compress_lz77_huff` | 1.164× | 166,130,290 | 158,223,233 | 1.050× | 1.163× | 1.043× | 1.164× | 1.037× |
| `crypto_chacha_sha256` | 1.170× | 56,692,045 | 50,029,578 | 1.133× | 1.186× | 1.199× | 1.175× | 1.179× |
| `vm_reg_interp` | 1.070× | 45,186,198 | 57,232,028 | 0.790× | 1.070× | 0.790× | 1.070× | 0.790× |
| `fp_gemm_lu` | 0.841× | 49,147,718 | 49,010,720 | 1.003× | 1.700× | 1.609× | 3.477× | 1.998× |
| `ray_bvh_trace` | 1.233× | 117,115,700 | 94,237,164 | 1.243× | 1.350× | 1.296× | 1.521× | 1.313× |
| `regex_pikevm` | 1.175× | 69,805,221 | 58,060,857 | 1.202× | 1.119× | 1.131× | 1.082× | 1.233× |
| `proto_wire_codec` | 1.079× | 82,507,059 | 79,764,047 | 1.034× | 1.306× | 1.187× | 1.331× | 1.175× |
| `olap_filter_agg` | 1.096× | 198,654,500 | 187,138,534 | 1.062× | 1.081× | 1.061× | 1.210× | 1.059× |
| `fp_spmv_cg` | 1.139× | 55,875,149 | 47,467,641 | 1.177× | 1.262× | 1.305× | 1.549× | 1.038× |
| `search_bitboard_ab` | 1.152× | 76,064,053 | 66,229,214 | 1.148× | 1.304× | 1.287× | 2.389× | 1.396× |
| `sim_des_events` | 1.411× | 213,012,725 | 188,422,333 | 1.131× | 1.393× | 1.131× | 1.523× | 1.145× |
| `large_multimod_ir` | 1.526× | 115,291,661 | 66,842,659 | 1.725× | 1.528× | 1.730× | 1.539× | 1.742× |
| `ast_pool_typecheck` | 1.362× | 184,472,414 | 151,685,935 | 1.216× | 1.366× | 1.245× | 1.472× | 1.272× |
| `ownership_worklist_dfa` | 1.650× | 126,547,859 | 84,279,715 | 1.502× | 2.592× | 1.972× | 2.762× | 1.962× |
| `asm_stream_rewrite` | 1.883× | 145,977,358 | 78,552,510 | 1.858× | 1.883× | 1.855× | 1.870× | 1.873× |

### FP probes

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | Ir ratio (auto) | Cycle ratio (auto) | Ir ratio (FMA) | Cycle ratio (FMA) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `fp_taylor_exp` | 0.979× | 76,775,689 | 76,636,643 | 1.002× | 0.979× | 1.001× | 1.150× | 1.002× |
| `fp_mixed_recurrence` | 1.083× | 134,059,401 | 132,636,137 | 1.011× | 1.083× | 1.011× | 1.805× | 1.512× |

### Hardware-counter diagnosis (vs scalar Clang `-O2`)

Deltas are `TypeLisp - Scalar Clang` from median whole-process user-mode
counters (`IPC = median_instructions / median_cycles`). Negative miss deltas
favor TypeLisp; positive IPC deltas favor TypeLisp.

| Benchmark | TL IPC | Clang IPC | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `cfg_domloops` | 3.25 | 2.75 | +0.50 | +57,120 | +3,761 | -1,428 |
| `gvn_table` | 3.37 | 3.91 | -0.54 | +175,695 | +139,019 | -1,073 |
| `intern_table` | 2.77 | 2.46 | +0.31 | -138,508 | -44,026 | -1,834 |
| `lex_source` | 2.42 | 2.91 | -0.49 | +31,393 | +255,722 | -1,096 |
| `liveness_scan` | 3.20 | 3.09 | +0.11 | +16,410 | +313,342 | -6,661 |
| `peephole_lines` | 3.72 | 4.78 | -1.06 | +187,914 | +126,763 | +444 |
| `read_sexpr` | 2.94 | 2.79 | +0.14 | -112,241 | +172,591 | -303,397 |
| `callgraph_scc` | 2.78 | 2.64 | +0.15 | +80,329 | -97,066 | -4,728 |
| `ssa_construct` | 3.17 | 2.64 | +0.53 | -73,518 | -35,994 | +64,700 |
| `sccp_lattice` | 2.56 | 2.45 | +0.12 | +263,659 | +221,675 | -8,005 |
| `regalloc_greedy` | 2.78 | 2.31 | +0.47 | -160,160 | +118,894 | -375 |
| `asm_render` | 2.27 | 2.21 | +0.05 | -70,102 | +47,584 | -2,644 |
| `opt_bytecode_vm` | 4.88 | 4.74 | +0.14 | -2,419 | -2,498 | -1,476 |
| `opt_crc32` | 0.66 | 0.83 | -0.16 | -62,566 | +2,992 | -6,950 |
| `opt_quicksort` | 0.71 | 0.72 | -0.00 | +827,454 | -1,186 | -710 |
| `graph_dijkstra` | 1.28 | 1.02 | +0.26 | -31,974 | -341,884 | -2,411 |
| `phys_nbody` | 1.95 | 1.81 | +0.14 | +71,405 | -2,218 | -1,470 |
| `route_http` | 4.05 | 2.75 | +1.30 | -9,904 | +132,690 | +1,203 |
| `json_parse` | 5.04 | 4.81 | +0.23 | +66,039 | -1,985 | -1,495 |
| `radix_sort` | 4.57 | 4.03 | +0.55 | -2,426 | +15,360 | -1,006 |
| `fp_stencil_2d` | 4.81 | 4.80 | +0.01 | -2,031 | +40,535 | -444 |
| `btree_arena` | 1.26 | 1.01 | +0.24 | -48,734 | +137,644 | -930 |
| `compress_lz77_huff` | 2.01 | 1.81 | +0.20 | -91,790 | +56,259 | -1,758 |
| `crypto_chacha_sha256` | 5.11 | 4.96 | +0.16 | -2,603 | -2,547 | -1,523 |
| `vm_reg_interp` | 5.69 | 4.20 | +1.49 | -2,796 | -2,630 | -1,649 |
| `fp_gemm_lu` | 5.19 | 6.13 | -0.94 | -33,217 | +19,123 | -1,566 |
| `ray_bvh_trace` | 3.11 | 3.13 | -0.02 | -38,799 | -3,176 | -1,258 |
| `regex_pikevm` | 4.59 | 4.69 | -0.11 | +17,393 | -2,018 | -1,554 |
| `proto_wire_codec` | 3.56 | 3.46 | +0.09 | -103,622 | +2,872 | -289 |
| `olap_filter_agg` | 1.38 | 1.33 | +0.04 | +286,581 | +497,893 | +8,074 |
| `fp_spmv_cg` | 5.21 | 5.35 | -0.14 | +26,316 | +2,865 | -1,054 |
| `search_bitboard_ab` | 3.82 | 3.81 | +0.01 | +203,753 | +21,038 | -1,229 |
| `sim_des_events` | 1.68 | 1.35 | +0.33 | +119,826 | -31,682 | +706 |
| `large_multimod_ir` | 3.14 | 3.52 | -0.39 | +427,300 | +142,665 | -64,734 |
| `ast_pool_typecheck` | 1.71 | 1.62 | +0.09 | +9,457 | +5,068,720 | -952,506 |
| `ownership_worklist_dfa` | 3.00 | 2.78 | +0.23 | +28,435 | +255,476 | -257 |
| `asm_stream_rewrite` | 3.22 | 2.92 | +0.29 | +399,471 | +504,925 | +88,719 |
| `fp_taylor_exp` | 1.20 | 1.23 | -0.03 | -2,305 | -2,353 | -1,517 |
| `fp_mixed_recurrence` | 1.21 | 1.13 | +0.08 | -2,348 | -2,413 | -1,546 |

## Wave 4 gap ranking and counter diagnosis

Ranked by primary scalar cycle ratio across the four new C191 Wave 4
realistic-kernel pairs (against scalar Clang `-O2`):

1. `asm_stream_rewrite` — 1.858× scalar / 1.855× auto / 1.873× FMA cycles (1.883× / 1.883× / 1.870× Ir). Largest Wave 4 gap and new #1 scalar cycle gap and #1 scalar Ir ratio across all 37 realistic kernels (#2 auto behind `ownership_worklist_dfa`, #4 FMA). Higher TypeLisp IPC (3.22 vs 2.92, +0.29) does not offset the +88.3% Ir surplus, and every hardware miss counter degrades simultaneously: 2.69× dynamic branches (123.31M vs 45.86M), +399,471 branch misses (1,066,285 vs 666,814, 1.60× — #3 in the 37-kernel suite), +504,925 L1D misses (1,229,726 vs 724,801, 1.70× — #2 in the suite), and +88,719 L1I misses (101,136 vs 12,417, 8.14× — #1 L1I miss penalty in the 37-kernel suite). The signature directly reflects cold-tail `asm-buf-reserve!` grow-guard checks across the nine append helpers, repeated `substring-bounds-check` overhead during line scanning/classification, and 240 B `RewrittenLine` (plus 80 B `ParsedLine` and 48 B `OperandDesc`) value-return `tl_memcpy` copies (18 `tl_memcpy` call sites in opt2) despite smaller `-Os` user `.text` than Clang (0.785×, 10,338 B vs 13,175 B).
2. `large_multimod_ir` — 1.725× scalar / 1.730× auto / 1.742× FMA cycles (1.526× / 1.528× / 1.539× Ir). #2 scalar cycle gap (#3 scalar Ir, #3 auto, #5 FMA) across all 37 realistic kernels. Its 19-module, six-bank IR pipeline (`281,369` pre-inline IR instructions) trips the inliner's `icache-scale = 4` large-module gate, throttling cross-function inlining across the pass banks. That produces a sharp L1I-vs-IPC split: TypeLisp takes -64,734 fewer L1I misses than scalar Clang (57,568 vs 122,302, 0.47×; `-Os` `.text` is 0.479× at 399,631 B vs 834,780 B), but pays for the un-inlined call and guard boundaries with 4.81× dynamic branches (42.45M vs 8.82M), +427,300 extra branch misses (1,125,954 vs 698,654, 1.61× — #2 branch-miss penalty in the 37-kernel suite behind `opt_quicksort`), +142,665 L1D misses (2.77M vs 2.63M, 1.05×), and -0.39 IPC (3.14 vs 3.52 scalar; -0.39 vs auto's 3.53), turning +52.6% Ir into a 1.725× cycle gap.
3. `ownership_worklist_dfa` — 1.502× scalar / 1.972× auto / 1.962× FMA cycles (1.650× / 2.592× / 2.762× Ir). #3 scalar cycle gap (#2 scalar Ir), new #1 auto-vectorized cycle gap across all 37 realistic kernels, and #3 FMA cycle gap (behind `fp_stencil_2d` and `fp_gemm_lu`). Against scalar Clang, higher IPC (3.00 vs 2.78, +0.23) absorbs part of the +65.0% Ir surplus with nearly flat branch misses (+28,435 / 1.02×) and L1I (-257), while 2.80× dynamic branches (56.21M vs 20.09M), +255,476 L1D misses (826,640 vs 571,164, 1.45× — #6 in the suite), and 1.578× `-Os` user `.text` (1.360× stripped) expose its three compiler-DFA mechanisms: outside-edge `header-phi` loops, high-rate `<64 B` `tl_alloc_zeroed` scratch allocations inside `in-arena` phases, and 18 disjoint match-arm stack scratch frames (64–256 B) in the transfer dispatcher. Auto-vectorized Clang widens the cycle ratio to 1.972× (64.16M vs 84.28M scalar cycles, 2.592× auto Ir) by vectorizing the bitset/worklist meet and zeroing loops.
4. `ast_pool_typecheck` — 1.216× scalar / 1.245× auto / 1.272× FMA cycles (1.362× / 1.366× / 1.472× Ir). #7 scalar cycle gap (#5 scalar Ir, #11 auto, #9 FMA) across all 37 realistic kernels. TypeLisp edges ahead of scalar Clang on IPC (1.71 vs 1.62, +0.09) with flat branch misses (2,007,983 vs 1,998,526, +9,457 / 1.00×) over 1.34× dynamic branches (44.70M vs 33.31M), but shows the starkest L1D-vs-L1I split in the suite: +5,068,720 extra L1D misses (6.22M vs 1.15M, 5.40× — the #1 L1D miss penalty across all 37 kernels by an order of magnitude) alongside -952,506 fewer L1I misses (677,344 vs 1,629,850, 0.42× — largest negative L1I delta in the suite; `-Os` user `.text` 0.742×). Value-passed/returned records (`TypeEnvView` 128 B, `ResolvedBinding` 64 B, `RewriteOutcome` 224 B) across the 48-arm `AstExpr` and 25-arm `AstType` recursive walkers drive heavy copy-thunk / `tl_memcpy` stack spills and un-shrink-wrapped prologues on fast zero-call leaf arms, inflating L1D traffic even while keeping `.text` more compact than Clang's inlined walkers.

Top widened gaps overall (37 realistic kernels and 9 SPMD pairs) separate into three counter signatures:

- **Instruction-count / frontend throughput** (cycle gap tracking Ir, or higher IPC absorbing a large Ir surplus): `asm_stream_rewrite` (1.858× scalar on 1.883× Ir, +0.29 IPC, 2.69× branches, +399,471 branch misses, +504,925 L1D, +88,719 L1I — #1 scalar cycle, scalar Ir and L1I delta), `ownership_worklist_dfa` (1.502× scalar on 1.650× Ir, +0.23 IPC, +255,476 L1D, flat branch misses), `json_parse` (1.260× scalar / 1.256× auto on 1.319× Ir, +0.23 IPC, +66,039 branch misses), `ray_bvh_trace` (1.243× scalar on 1.233× Ir, -0.02 IPC, -38,799 branch misses — down sharply from C111's 2.084× scalar / +1.06M branch misses), `callgraph_scc` (1.228× scalar on 1.263× Ir, +0.15 IPC, +80,329 branch misses, -97,066 L1D), `regex_pikevm` (1.202× scalar on 1.175× Ir, -0.11 IPC, +17,393 branch misses — down from C111's 2.170×), `sim_des_events` (1.131× scalar on 1.411× Ir, +0.33 IPC, +119,826 branch misses, -31,682 L1D), `btree_arena` (1.077× scalar on 1.333× Ir, +0.24 IPC, -48,734 branch misses, +137,644 L1D) and `vm_reg_interp` (0.790× scalar despite 1.070× Ir, +1.49 IPC at 5.69 vs 4.20).
- **Branch-miss, IPC and cache-miss bottlenecks**: `large_multimod_ir` (1.725× scalar on 1.526× Ir; -0.39 IPC, 4.81× dynamic branches, +427,300 branch misses — #2 branch-miss delta in the suite — and +142,665 L1D despite -64,734 L1I), `ast_pool_typecheck` (1.216× scalar on 1.362× Ir; +5,068,720 L1D misses — 5.40×, #1 L1D delta in the 37-kernel suite — vs -952,506 L1I), `sccp_lattice` (1.187× scalar, +263,659 branch misses, +221,675 L1D), `gvn_table` (1.186× scalar on only 0.995× Ir; -0.54 IPC, +175,695 branch misses, +139,019 L1D), `fp_spmv_cg` (1.177× scalar on 1.139× Ir; -0.14 IPC, +26,316 branch misses — improved from C111's 2.032×), `search_bitboard_ab` (1.148× scalar on 1.152× Ir; +203,753 branch misses, +21,038 L1D — down from C111's 1.467×), `liveness_scan` (1.131× scalar despite 0.701× Ir; +313,342 L1D misses), `olap_filter_agg` (1.062× scalar, +286,581 branch misses, +497,893 L1D — #3 L1D delta) and `peephole_lines` (1.055× scalar despite 0.829× Ir; -1.06 IPC — worst IPC delta in the suite — +187,914 branch misses, +126,763 L1D).
- **Auto-vectorization, AVX2+FMA ceiling and SPMD codegen gaps**: `ownership_worklist_dfa` (1.502× scalar to 1.972× auto — #1 auto cycle gap across all 37 kernels — and 1.962× FMA, 2.592× auto / 2.762× FMA Ir), `fp_stencil_2d` (1.016× scalar to 1.521× auto and 2.225× FMA — #1 FMA cycle gap — 4.855× FMA Ir), `fp_gemm_lu` (1.003× scalar to 1.609× auto and 1.998× FMA — #2 FMA cycle gap — 3.477× FMA Ir, -0.94 scalar IPC), `liveness_scan` (1.131× scalar to 1.279× auto and 1.518× FMA), `search_bitboard_ab` (1.148× scalar to 1.287× auto and 1.396× FMA, 2.389× FMA Ir), `ray_bvh_trace` (1.243× to 1.296× auto and 1.313× FMA), `fp_spmv_cg` (1.177× to 1.305× auto, 1.262× auto Ir), `proto_wire_codec` (1.034× to 1.187× auto and 1.175× FMA, 1.306× auto Ir), `radix_sort` (0.987× to 1.081× auto and 1.109× FMA, 1.391× FMA Ir), the `fp_mixed_recurrence` probe (1.011× scalar/auto to 1.512× FMA, 1.805× FMA Ir), `spmd_image_conv` (now 1.667× SSE2 on 1.363× Ir, -0.89 IPC, 1.63× branches / 1.371× AVX2 on 1.721× Ir, +0.79 IPC at 3.87 vs 3.08, 3.83× AVX2 branches — TypeLisp AVX2 dropped from 76.02M cycles in C111 to 13.62M cycles, pulling the 9-pair AVX2 SPMD geomean down to 0.957× cycles), and on the remaining AVX2 SPMD pairs `spmd_short_tail` (1.118×, -0.43 IPC), `spmd_foreach_2d` (1.091×, 1.147× Ir, +15.36M L1D), `spmd_zip` (1.061×, -0.41 IPC) and `spmd_mask` (1.014×, 1.096× Ir, +6.52M L1D).

## Nine default SSE2 SPMD pairs

The reference is default `clang -O2`; TypeLisp runs the default SSE2 backend
mode with no `--backend-mode` flag. Counter deltas are `TypeLisp - Clang`.
The 9-pair geomean is 0.968× Ir / 0.905× cycles
(0.928× Ir / 0.839× cycles on the 8-pair baseline excluding `spmd_image_conv`).

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.979× | 699,664,103 | 762,243,335 | 0.918× | +0.29 | -327,868 | +1,102,047 | -20,005 |
| `spmd_zip` | 0.940× | 1,868,608,393 | 1,865,931,302 | 1.001× | -0.36 | -310,702 | +439,130 | -468 |
| `spmd_reduce` | 0.793× | 403,531,765 | 1,207,912,896 | 0.334× | +1.93 | -330,137 | -144,338 | -7,921 |
| `spmd_scan` | 0.788× | 1,241,139,705 | 1,236,857,018 | 1.003× | -0.75 | -1,938 | -58,211,425 | +1,194 |
| `spmd_shuffle` | 0.969× | 396,504,388 | 466,007,230 | 0.851× | +0.68 | -3,654 | +5,852,192 | -28,704 |
| `spmd_short_tail` | 1.007× | 567,911,207 | 632,925,308 | 0.897× | +0.54 | -1,001,943 | -8,333 | -928 |
| `spmd_mask` | 0.981× | 1,201,254,985 | 1,200,256,994 | 1.001× | -0.12 | -11,443 | -15,794,604 | -3,995 |
| `spmd_foreach_2d` | 0.998× | 363,305,686 | 348,644,409 | 1.042× | -0.19 | +122,695 | +3,495,593 | -1,645 |
| `spmd_image_conv` | 1.363× | 25,419,650 | 15,252,444 | 1.667× | -0.89 | -307 | +6,595 | +2,490 |

## Nine AVX2 SPMD pairs

The reference is `clang -O2 -mavx2 -mno-avx512f`; TypeLisp runs `--backend-mode avx2`.
Counter deltas are `TypeLisp - Clang`.
The 9-pair geomean is 1.115× Ir / 0.957× cycles
(1.056× Ir / 0.915× cycles on the 8-pair baseline excluding `spmd_image_conv`).

| Benchmark | Ir ratio | TypeLisp cycles | Clang cycles | Cycle ratio | IPC delta | Branch miss delta | L1D miss delta | L1I miss delta |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `spmd_map` | 0.904× | 618,807,011 | 619,632,405 | 0.999× | -0.18 | -311,076 | +506,051 | -6,039 |
| `spmd_zip` | 0.978× | 843,008,155 | 794,887,989 | 1.061× | -0.41 | -301,755 | +299,029 | -697 |
| `spmd_reduce` | 1.198× | 174,275,447 | 319,061,321 | 0.546× | +3.18 | +6,536 | -24,928 | +16,644 |
| `spmd_scan` | 1.004× | 848,171,324 | 1,235,234,873 | 0.687× | +1.61 | -11,230 | -41,046,291 | -9,712 |
| `spmd_shuffle` | 1.186× | 379,209,677 | 379,763,692 | 0.999× | +0.42 | -1,140 | -721,666 | +952 |
| `spmd_short_tail` | 0.976× | 314,417,542 | 281,284,985 | 1.118× | -0.43 | -2,247 | +3,003 | -647 |
| `spmd_mask` | 1.096× | 317,287,369 | 312,908,690 | 1.014× | +0.46 | -2,213 | +6,520,330 | -1,065 |
| `spmd_foreach_2d` | 1.147× | 217,886,514 | 199,788,185 | 1.091× | +0.14 | -2,373 | +15,361,499 | -2,029 |
| `spmd_image_conv` | 1.721× | 13,616,174 | 9,932,707 | 1.371× | +0.79 | -577 | +2,386 | +320 |

## Object size at `-Os`

Geomeans of the per-pair TypeLisp over `clang -Os` ratios computed from
`target/size-vs-clang/results.tsv` (71 pairs, 0 skipped). Stripped is whole
file bytes, `.text` includes the runtime and toolchain sections, and user
`.text` drops them. For `large_multimod_ir`, Clang `-Os` user `.text`
(`834,513 B`, `0.472×` vs TypeLisp's `394,302 B`) is computed with hex
`readelf -sW` `FUNC` sizes parsed (`scripts/benchmark-size-vs-clang.sh`
currently drops `>= 100 KB` `0x...` symbol sizes; #10907).

| Pair set | Stripped | `.text` | User `.text` |
| --- | ---: | ---: | ---: |
| Pre-widening 51 pairs | 0.835× | 4.878× | 1.565× |
| C49 widened 55 pairs | 0.847× | 4.811× | 1.578× |
| C74 widened 59 pairs | 0.870× | 4.680× | 1.600× |
| C77 widened 63 pairs | 0.891× | 4.507× | 1.617× |
| C111 widened 67 pairs | 0.906× | 4.346× | 1.619× |
| C191 widened 71 pairs | 0.902× | 4.007× | 1.557× |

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
    --output target/exp/c191-kernels "$compiler"
spmd=spmd_map,spmd_zip,spmd_reduce,spmd_scan
spmd="$spmd,spmd_shuffle,spmd_short_tail,spmd_mask,spmd_foreach_2d,spmd_image_conv"
taskset -c "$cpu" scripts/measure-instruction-counts.sh \
    --benchmarks-only --cases "$spmd" --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c191-spmd-sse2 "$compiler"
taskset -c "$cpu" scripts/measure-spmd-mode-instruction-counts.sh \
    --modes avx2 --runs 1 --cycles --cycle-runs 5 \
    --output target/exp/c191-spmd-avx2 "$compiler"
scripts/benchmark-size-vs-clang.sh --opt-level s "$compiler"
```
