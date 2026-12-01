# Linux x86-64 static ELF linker benchmark report

Initial baseline of TypeLisp's internal Linux x86-64 static ELF linker
(`typelisp-static-elf-v1`, `src/linker_elf_static*.tl` driven via
`tools/linker-bench/driver.tl`) compared against installed host linkers on
commit `9dfac7492e4f3be23fbfdd946243b464c7357a91` (`9dfac7492`, including
#10298).

## Host and methodology

- **Commit & compiler:** `9dfac7492e4f3be23fbfdd946243b464c7357a91`, using the
  converged fixpoint compiler (`target/bootstrap-fixpoint/stage3`, built via
  `scripts/ci-verify.sh --gates bootstrap-compiler`) and its matching `9dfac7492`
  prebuilt stdlib sysroot (`stdlib.tli` + `libstdlib.a`). The published
  `stage0-latest` binary at capture time (`2143f279b`,
  `stage0-20261201-003206-r46528051710`) predated #10294 (`879234098`, which
  added `fs.try-file-metadata-no-follow` to `stdlib/fs.tl`), so the converged
  `9dfac7492` compiler was required to hydrate `stage0_*_hydrated` cleanly. Both
  `tools/linker-bench/driver.tl` and `tools/linker-bench/gen.tl` were compiled
  at `--opt-level 2`.
- **Host:** AMD Ryzen 9 9950X 16-Core Processor (16C/32T), Linux
  `7.2.15-1-omarchy`, glibc `2.44`, `perf 7.2.11-1`, GNU Time `1.9`.
- **Storage & filesystem:** Physical disk-backed `btrfs` volume
  (`target/exp/c95-baseline/`; `tmpfs`/`ramfs` refused by default).
- **Shared-host load:** Measured on a shared machine under sustained concurrent
  SMT load (`uptime` load average `46.97, 39.56, 34.79` at start;
  `29.88, 35.85, 34.85` at end across 32 logical CPUs). Concurrent load widens
  wall-clock variance and penalizes multi-threaded host linkers (`ld.lld-mt`,
  `ld.gold-mt`) whose worker pools contend with busy host cores, while hardware
  user-mode instruction counts remain deterministic.
- **Installed linkers:**
  - `typelisp-static-elf-v1` (compiled `tools/linker-bench/driver.tl` at
    `--opt-level 2`, single-threaded, built-in SHA-256 build-id + self-verify)
  - `ld.bfd`: `GNU ld (GNU Binutils) 2.47`
  - `ld.lld-1t` / `ld.lld-mt`: `LLD 23.1.3 (compatible with GNU linkers)`
  - `ld.gold-1t` / `ld.gold-mt`: `GNU gold (GNU Binutils 2.47) 1.16` (invoked
    without `-z start-stop-gc`, which `ld.gold` does not accept)
  - `mold` and `wild` are **not installed** on this host and were not installed
    or fabricated.
- **wild/mold measurement invariants:**
  - Non-tmpfs physical disk (`btrfs`).
  - Fresh output file per run: the output executable is removed before every
    warmup, timed, and perf invocation, eliminating in-place VFS overwrite skew
    and honoring `typelisp-static-elf-v1`'s `O_CREAT|O_EXCL` publication
    contract.
  - Explicit `--cache-mode warm` with `2` interleaved warmup rounds and `7`
    interleaved round-robin timed runs per `(workload, variant, linker)` leg
    (`date +%s%N` wall time paired with GNU `time` `user`/`sys`/peak RSS).
  - Mandatory execution parity outside the timer: every linked binary was
    executed and checked byte-for-byte against `expected.stdout`, empty stderr,
    and `expected.exit` (`42` on synthetic workloads, `0` on `--version` for
    hydrated compiler workloads); **0 parity failures**.
  - Separate un-multiplexed 6-counter `perf stat` pass (`--perf --perf-runs 3`,
    never nested with GNU `time`) using the `5+1` split
    `cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u;L1-icache-load-misses:u`:
    all **720/720** measured counter samples (40 active legs × 3 runs × 6
    events) achieved **100.00% scheduled coverage (0 multiplexing)**.
  - Honest debug and build-id accounting: host linkers default to
    `--build-id=none` while `typelisp-static-elf-v1` always emits and verifies a
    SHA-256 build-id (`--build-id-sensitivity` isolates that delta). On
    `synth_debug_large`, both `strip-debug` (`-S` on host linkers, matching
    `typelisp-static-elf-v1`'s non-allocatable section stripping) and
    `full-dwarf` (unstripped host linkers; `typelisp-static-elf-v1` recorded as
    `unsupported`) are measured. On `stage0_debug_hydrated`,
    `typelisp-static-elf-v1` is verified to fail closed on
    `tl_backtrace_map_data` and recorded as `unsupported`.

## Headline summary (`typelisp-static-elf-v1` vs host linkers)

Across the 5 supported `(workload, variant)` legs, `typelisp-static-elf-v1` is
**3.95× slower** (geomean wall) than `ld.lld-1t` (**1.87× slower** than
`ld.bfd`), retires **5.03× more user cycles** and **11.71× more user
instructions** than `ld.lld-1t`, and consumes **2.00× higher peak RSS** than
`ld.lld-1t` (**4.89×** `ld.bfd`). Ratios are `typelisp-static-elf-v1` divided by
the reference linker (`> 1.00×` favors the reference linker).

| Workload [variant] | TL wall (ms) | `ld.lld-1t` (ms) | `ld.bfd` (ms) | Wall vs `lld-1t` | Wall vs `bfd` | TL RSS (MiB) | RSS vs `lld-1t` | RSS vs `bfd` | Cycles vs `lld-1t` | Insns vs `lld-1t` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `stage0_opt1_hydrated` [default] | 344.2 | 69.9 | 124.9 | 4.93× | 2.76× | 208.5 | 1.81× | 4.59× | 8.68× | 20.96× |
| `stage0_opt2_hydrated` [default] | 180.7 | 51.2 | 85.1 | 3.53× | 2.12× | 154.5 | 1.68× | 4.78× | 7.88× | 12.93× |
| `synth_release_medium` [default] | 152.9 | 48.4 | 84.9 | 3.16× | 1.80× | 106.8 | 1.41× | 3.75× | 4.07× | 9.65× |
| `synth_release_large` [default] | 578.1 | 119.4 | 413.0 | 4.84× | 1.40× | 427.5 | 2.68× | 4.29× | 4.21× | 12.76× |
| `synth_debug_large` [strip-debug] | 279.2 | 77.6 | 178.1 | 3.60× | 1.57× | 420.5 | 2.79× | 7.93× | 2.75× | 6.59× |
| **Geomean (5 supported legs)** | — | — | — | **3.95×** | **1.87×** | — | **2.00×** | **4.89×** | **5.03×** | **11.71×** |

Two additional legs are tracked for host-linker DWARF/debug reference where
`typelisp-static-elf-v1` is explicitly `unsupported`:
`stage0_debug_hydrated` (`unsupported ELF section: tl_backtrace_map_data`) and
`synth_debug_large [full-dwarf]` (`strips non-allocatable debug sections`).

## Workload inventory

Exact counts from `workloads.tsv`. On `stage0_opt1_hydrated` and
`stage0_opt2_hydrated`, inputs are `main.o` (`27.64 MiB` and `16.30 MiB`) plus
the `9dfac7492` prebuilt `libstdlib.a` (`2.78 MiB`, 85 members);
`stage0_debug_hydrated` (`--opt-level 1 --debug`) emits a single `46.50 MiB`
object with no archive dependency.

| Workload | `.o` | `.a` | Ar members (live) | Total input bytes | Input MiB | `dwarf_bytes` | `dwarf_pct` | `symbols` | `relocs` | `dwarf_relocs` | `comdat_groups` | `tls_vars` | `abort_sites` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `stage0_opt1_hydrated` | 1 | 1 | 85 (n/a) | 31,893,594 | 30.42 | 0 | 0.0% | 34,089 | 234,962 | 0 | n/a | n/a | n/a |
| `stage0_opt2_hydrated` | 1 | 1 | 85 (n/a) | 20,003,066 | 19.08 | 0 | 0.0% | 33,292 | 212,164 | 0 | n/a | n/a | n/a |
| `stage0_debug_hydrated` | 1 | 0 | 0 (n/a) | 48,763,816 | 46.50 | 7,725,882 | 15.8% | 35,700 | 411,150 | 28,530 | n/a | n/a | n/a |
| `synth_release_medium` | 128 | 2 | 256 (192) | 13,972,500 | 13.33 | 0 | 0.0% | 36,875 | 150,028 | 0 | 1,024 | 128 | 320 |
| `synth_release_large` | 512 | 4 | 1,024 (768) | 55,972,320 | 53.38 | 0 | 0.0% | 147,635 | 600,244 | 0 | 4,096 | 256 | 1,280 |
| `synth_debug_large` | 256 | 2 | 512 (384) | 80,352,972 | 76.63 | 62,945,280 | 78.3% | 64,531 | 856,852 | 612,096 | 2,048 | 256 | 640 |

## Wall time, CPU time, peak RSS, and output size

All rows come from `summary.tsv` (`warmup=2`, `runs=7`, `--cache-mode warm`,
output removed before each run, 100% execution parity). Ratios are
`linker median_wall_ms / reference median_wall_ms` (`< 1.00×` is faster than
the reference; `> 1.00×` is slower). Peak RSS is `median_rss_kib / 1024`;
output size is `output_bytes / 1,048,576`.

### `stage0_opt1_hydrated` [default]

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | 344.2 | 302.8 | 358.5 | 17.5 | 240 / 70 | 208.5 | 21.70 | 4.93× | 2.76× |
| `ld.bfd` | 124.9 | 99.9 | 155.2 | 19.0 | 80 / 20 | 45.4 | 21.70 | 1.79× | 1.00× |
| `ld.lld-1t` | 69.9 | 41.5 | 72.5 | 14.8 | 20 / 10 | 114.9 | 21.69 | 1.00× | 0.56× |
| `ld.lld-mt` | 79.2 | 50.1 | 97.3 | 16.3 | 20 / 30 | 114.2 | 21.69 | 1.13× | 0.63× |
| `ld.gold-1t` | 104.8 | 99.8 | 114.9 | 4.8 | 60 / 20 | 77.4 | 21.75 | 1.50× | 0.84× |
| `ld.gold-mt` | 98.8 | 71.2 | 104.6 | 13.4 | 60 / 30 | 77.9 | 21.75 | 1.41× | 0.79× |

### `stage0_opt2_hydrated` [default]

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | 180.7 | 161.8 | 200.3 | 13.4 | 130 / 40 | 154.5 | 11.14 | 3.53× | 2.12× |
| `ld.bfd` | 85.1 | 75.3 | 98.3 | 7.7 | 50 / 20 | 32.3 | 11.13 | 1.66× | 1.00× |
| `ld.lld-1t` | 51.2 | 39.3 | 56.0 | 5.5 | 20 / 10 | 91.9 | 11.12 | 1.00× | 0.60× |
| `ld.lld-mt` | 50.1 | 45.1 | 57.3 | 3.7 | 20 / 20 | 91.2 | 11.12 | 0.98× | 0.59× |
| `ld.gold-1t` | 127.5 | 72.4 | 148.7 | 24.2 | 40 / 30 | 51.8 | 11.19 | 2.49× | 1.50× |
| `ld.gold-mt` | 64.1 | 63.0 | 69.2 | 2.5 | 50 / 20 | 52.7 | 11.19 | 1.25× | 0.75× |

### `stage0_debug_hydrated` [default]

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | `unsupported` | — | — | — | — | — | — | — | — |
| `ld.bfd` | 179.2 | 163.9 | 194.0 | 9.5 | 110 / 30 | 44.2 | 36.19 | 2.08× | 1.00× |
| `ld.lld-1t` | 86.1 | 60.5 | 456.6 | 144.7 | 30 / 20 | 151.2 | 36.18 | 1.00× | 0.48× |
| `ld.lld-mt` | 71.0 | 64.2 | 104.6 | 16.9 | 30 / 50 | 151.7 | 36.18 | 0.83× | 0.40× |
| `ld.gold-1t` | 147.1 | 112.9 | 592.8 | 172.1 | 80 / 30 | 109.6 | 36.29 | 1.71× | 0.82× |
| `ld.gold-mt` | 131.6 | 103.8 | 416.9 | 110.9 | 80 / 40 | 109.5 | 36.29 | 1.53× | 0.73× |

*Note:* `typelisp-static-elf-v1` fails closed with `unsupported ELF section: tl_backtrace_map_data`.

### `synth_release_medium` [default]

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | 152.9 | 117.9 | 181.0 | 24.3 | 70 / 30 | 106.8 | 6.67 | 3.16× | 1.80× |
| `ld.bfd` | 84.9 | 74.8 | 94.0 | 6.7 | 40 / 20 | 28.4 | 6.69 | 1.75× | 1.00× |
| `ld.lld-1t` | 48.4 | 35.9 | 57.2 | 7.5 | 20 / 10 | 75.9 | 6.67 | 1.00× | 0.57× |
| `ld.lld-mt` | 53.8 | 36.9 | 95.4 | 25.3 | 20 / 10 | 74.8 | 6.67 | 1.11× | 0.63× |
| `ld.gold-1t` | 59.0 | 42.3 | 95.2 | 17.3 | 30 / 10 | 43.7 | 6.67 | 1.22× | 0.70× |
| `ld.gold-mt` | 200.6 | 75.8 | 239.1 | 64.7 | 40 / 40 | 46.1 | 6.67 | 4.15× | 2.36× |

### `synth_release_large` [default]

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | 578.1 | 507.6 | 799.9 | 97.6 | 310 / 160 | 427.5 | 26.70 | 4.84× | 1.40× |
| `ld.bfd` | 413.0 | 341.1 | 471.5 | 47.5 | 230 / 90 | 99.7 | 26.74 | 3.46× | 1.00× |
| `ld.lld-1t` | 119.4 | 112.5 | 255.3 | 51.6 | 70 / 30 | 159.2 | 26.70 | 1.00× | 0.29× |
| `ld.lld-mt` | 134.1 | 100.9 | 174.5 | 26.5 | 70 / 50 | 158.1 | 26.70 | 1.12× | 0.32× |
| `ld.gold-1t` | 209.2 | 193.7 | 301.8 | 39.9 | 130 / 40 | 152.0 | 26.70 | 1.75× | 0.51× |
| `ld.gold-mt` | 480.4 | 344.9 | 635.8 | 110.1 | 180 / 170 | 164.2 | 26.70 | 4.02× | 1.16× |

### `synth_debug_large` [strip-debug]

Host linkers receive `-S` (`--strip-debug`) for an apples-to-apples comparison
with `typelisp-static-elf-v1`'s non-allocatable section stripping.

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | 279.2 | 243.3 | 362.2 | 46.2 | 110 / 130 | 420.5 | 5.87 | 3.60× | 1.57× |
| `ld.bfd` | 178.1 | 148.1 | 238.9 | 33.6 | 90 / 50 | 53.1 | 5.90 | 2.29× | 1.00× |
| `ld.lld-1t` | 77.6 | 70.3 | 250.4 | 65.8 | 40 / 20 | 150.8 | 5.87 | 1.00× | 0.44× |
| `ld.lld-mt` | 82.1 | 56.4 | 98.1 | 16.5 | 40 / 20 | 149.7 | 5.87 | 1.06× | 0.46× |
| `ld.gold-1t` | 98.2 | 84.4 | 110.2 | 9.3 | 50 / 20 | 112.7 | 5.87 | 1.27× | 0.55× |
| `ld.gold-mt` | 233.9 | 175.2 | 271.1 | 34.2 | 70 / 80 | 117.9 | 5.87 | 3.01× | 1.31× |

### `synth_debug_large` [full-dwarf]

Unstripped DWARF output (host linkers omit `-S`).

| Linker | Median (ms) | Min (ms) | Max (ms) | Stddev (ms) | User / Sys (ms) | Peak RSS (MiB) | Output (MiB) | vs `ld.lld-1t` | vs `ld.bfd` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `typelisp-static-elf-v1` | `unsupported` | — | — | — | — | — | — | — | — |
| `ld.bfd` | 400.2 | 363.9 | 687.8 | 115.7 | 200 / 90 | 76.4 | 39.25 | 2.89× | 1.00× |
| `ld.lld-1t` | 138.4 | 106.4 | 263.3 | 63.3 | 70 / 30 | 187.7 | 39.23 | 1.00× | 0.35× |
| `ld.lld-mt` | 143.3 | 107.8 | 180.5 | 29.1 | 90 / 60 | 188.3 | 39.23 | 1.04× | 0.36× |
| `ld.gold-1t` | 233.9 | 181.9 | 944.5 | 268.3 | 140 / 40 | 187.5 | 39.23 | 1.69× | 0.58× |
| `ld.gold-mt` | 517.6 | 320.9 | 805.8 | 168.4 | 170 / 140 | 196.3 | 39.23 | 3.74× | 1.29× |

*Note:* `typelisp-static-elf-v1` strips non-allocatable debug sections (see `strip-debug` variant above). On the multi-object synthetic workloads under load average `30–47`, `ld.gold-mt` shows heavy thread-pool contention (`180/170` user/sys ms on `synth_release_large`, `2.3×` slower than `ld.gold-1t`), while `ld.lld-1t` and `ld.lld-mt` remain within ~12%.

## 6-counter un-multiplexed `perf stat` measurements

Medians of 3 runs per counter group from `perf-summary.tsv`. Every single one of
the 720 raw counter observations across all 40 measured legs ran at **100.00%
scheduled coverage** (0 multiplexed rows, 0 `<not counted>` rows) via the `5+1`
split (`cycles:u,instructions:u,branches:u,branch-misses:u,L1-dcache-load-misses:u`
plus `L1-icache-load-misses:u`).

| Workload [variant] | Linker | Cycles | Instructions | IPC | Branch miss % | L1D misses | L1I misses |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `stage0_opt1_hydrated` [default] | `typelisp-static-elf-v1` | 1,201,235,907 | 3,207,467,025 | 2.67 | 0.74% | 10,076,928 | 279,841 |
| `stage0_opt1_hydrated` [default] | `ld.bfd` | 468,319,787 | 506,435,992 | 1.08 | 1.47% | 5,885,000 | 534,284 |
| `stage0_opt1_hydrated` [default] | `ld.lld-1t` | 138,445,837 | 152,997,324 | 1.11 | 1.35% | 2,698,413 | 84,158 |
| `stage0_opt1_hydrated` [default] | `ld.lld-mt` | 153,790,883 | 153,529,879 | 1.00 | 1.40% | 2,753,846 | 149,443 |
| `stage0_opt1_hydrated` [default] | `ld.gold-1t` | 310,200,995 | 333,505,744 | 1.08 | 0.99% | 3,598,148 | 272,933 |
| `stage0_opt1_hydrated` [default] | `ld.gold-mt` | 324,725,515 | 339,036,079 | 1.04 | 0.97% | 3,401,281 | 357,391 |
| `stage0_opt2_hydrated` [default] | `typelisp-static-elf-v1` | 693,396,972 | 1,841,154,673 | 2.66 | 0.83% | 7,447,033 | 80,403 |
| `stage0_opt2_hydrated` [default] | `ld.bfd` | 288,592,248 | 441,111,992 | 1.53 | 1.43% | 4,549,497 | 238,717 |
| `stage0_opt2_hydrated` [default] | `ld.lld-1t` | 88,041,117 | 142,381,531 | 1.62 | 1.36% | 2,002,229 | 64,694 |
| `stage0_opt2_hydrated` [default] | `ld.lld-mt` | 108,883,714 | 142,912,494 | 1.31 | 1.42% | 2,143,464 | 118,910 |
| `stage0_opt2_hydrated` [default] | `ld.gold-1t` | 215,970,991 | 280,539,315 | 1.30 | 1.04% | 2,707,290 | 125,187 |
| `stage0_opt2_hydrated` [default] | `ld.gold-mt` | 180,276,522 | 284,329,476 | 1.58 | 1.03% | 2,600,034 | 192,846 |
| `stage0_debug_hydrated` [default] | `ld.bfd` | 551,944,501 | 690,084,751 | 1.25 | 1.01% | 6,611,974 | 423,606 |
| `stage0_debug_hydrated` [default] | `ld.lld-1t` | 176,463,948 | 214,780,593 | 1.22 | 0.87% | 3,387,187 | 93,941 |
| `stage0_debug_hydrated` [default] | `ld.lld-mt` | 180,060,181 | 215,109,278 | 1.19 | 0.90% | 3,439,156 | 152,611 |
| `stage0_debug_hydrated` [default] | `ld.gold-1t` | 307,228,331 | 422,575,801 | 1.38 | 0.71% | 3,911,834 | 288,173 |
| `stage0_debug_hydrated` [default] | `ld.gold-mt` | 358,006,306 | 423,018,501 | 1.18 | 0.73% | 4,098,205 | 304,474 |
| `synth_release_medium` [default] | `typelisp-static-elf-v1` | 386,836,660 | 1,006,028,929 | 2.60 | 0.33% | 4,675,405 | 194,885 |
| `synth_release_medium` [default] | `ld.bfd` | 249,518,809 | 249,998,656 | 1.00 | 1.10% | 4,526,435 | 564,032 |
| `synth_release_medium` [default] | `ld.lld-1t` | 94,978,826 | 104,255,874 | 1.10 | 1.11% | 1,382,912 | 124,757 |
| `synth_release_medium` [default] | `ld.lld-mt` | 111,424,863 | 104,851,353 | 0.94 | 1.15% | 1,455,458 | 167,765 |
| `synth_release_medium` [default] | `ld.gold-1t` | 151,654,004 | 175,610,146 | 1.16 | 0.69% | 1,925,028 | 237,808 |
| `synth_release_medium` [default] | `ld.gold-mt` | 194,389,087 | 178,992,671 | 0.92 | 0.90% | 2,188,096 | 353,616 |
| `synth_release_large` [default] | `typelisp-static-elf-v1` | 1,659,331,922 | 4,079,358,250 | 2.46 | 0.30% | 19,763,716 | 792,016 |
| `synth_release_large` [default] | `ld.bfd` | 1,201,619,484 | 993,548,586 | 0.83 | 0.99% | 17,598,346 | 2,090,911 |
| `synth_release_large` [default] | `ld.lld-1t` | 394,012,579 | 319,707,846 | 0.81 | 0.62% | 5,197,020 | 329,050 |
| `synth_release_large` [default] | `ld.lld-mt` | 428,751,472 | 320,518,164 | 0.75 | 0.68% | 5,299,622 | 417,727 |
| `synth_release_large` [default] | `ld.gold-1t` | 707,406,464 | 681,778,994 | 0.96 | 0.57% | 7,667,873 | 817,324 |
| `synth_release_large` [default] | `ld.gold-mt` | 843,605,057 | 692,774,216 | 0.82 | 0.76% | 8,536,617 | 1,211,480 |
| `synth_debug_large` [strip-debug] | `typelisp-static-elf-v1` | 646,077,535 | 1,219,716,253 | 1.89 | 0.42% | 14,051,020 | 302,160 |
| `synth_debug_large` [strip-debug] | `ld.bfd` | 491,786,405 | 536,888,656 | 1.09 | 0.80% | 8,777,972 | 1,153,709 |
| `synth_debug_large` [strip-debug] | `ld.lld-1t` | 234,790,645 | 185,163,156 | 0.79 | 0.78% | 2,490,813 | 220,362 |
| `synth_debug_large` [strip-debug] | `ld.lld-mt` | 213,798,513 | 186,380,259 | 0.87 | 0.81% | 2,515,167 | 266,679 |
| `synth_debug_large` [strip-debug] | `ld.gold-1t` | 271,992,641 | 304,291,664 | 1.12 | 0.68% | 3,375,155 | 433,016 |
| `synth_debug_large` [strip-debug] | `ld.gold-mt` | 365,838,425 | 311,044,529 | 0.85 | 0.96% | 3,890,528 | 614,340 |
| `synth_debug_large` [full-dwarf] | `ld.bfd` | 1,046,587,144 | 1,111,109,406 | 1.06 | 1.55% | 18,712,484 | 1,382,500 |
| `synth_debug_large` [full-dwarf] | `ld.lld-1t` | 353,506,640 | 378,143,457 | 1.07 | 0.80% | 5,644,375 | 244,542 |
| `synth_debug_large` [full-dwarf] | `ld.lld-mt` | 494,965,941 | 468,288,929 | 0.95 | 0.97% | 6,759,973 | 331,652 |
| `synth_debug_large` [full-dwarf] | `ld.gold-1t` | 749,046,096 | 680,382,986 | 0.91 | 0.61% | 8,484,631 | 452,002 |
| `synth_debug_large` [full-dwarf] | `ld.gold-mt` | 829,452,442 | 692,003,176 | 0.83 | 0.75% | 8,918,776 | 943,725 |

**Counter signature:** `typelisp-static-elf-v1` retires **6.6×–21.0× more
instructions** than `ld.lld-1t` at **1.89–2.67 IPC** (vs `0.75–1.62` across host
linkers; `0.79–1.62` on `ld.lld-1t`) and **0.30–0.83% branch-miss rate** — a
classic signature of branchless scalar software SHA-256 inflating instruction
volume alongside **3.4×–5.6× more L1D misses** than `ld.lld-1t` from repeated
string-table hashing and oversized intermediate structs.

## Build-id sensitivity (`--build-id-sensitivity`)

Median wall time (`ms`, 3 runs per leg) and peak RSS (`MiB`) across supported
GNU build-id styles from `build-id-sensitivity.tsv`. `typelisp-static-elf-v1`
only supports its built-in `sha256+verify` mode; `ld.bfd 2.47` and `ld.gold 1.16`
reject `--build-id=sha256` and lack `fast`; `ld.lld 23.1.3` supports `none`,
`sha1`, and `fast` (xxHash/BLAKE3-class).

| Workload [variant] | Linker | `none` | `sha1` | `fast` | `sha256` |
| --- | --- | ---: | ---: | ---: | ---: |
| `stage0_opt1_hydrated` [default] | `typelisp-static-elf-v1` | `unsupported` | `unsupported` | `unsupported` | 333.1 ms (208.5 MiB) |
| `stage0_opt1_hydrated` [default] | `ld.bfd` | 174.2 ms (45.3 MiB) | 163.9 ms (49.8 MiB) | `unsupported` | `unsupported` |
| `stage0_opt1_hydrated` [default] | `ld.lld-1t` | 59.7 ms (115.0 MiB) | 57.5 ms (115.1 MiB) | 110.4 ms (115.0 MiB) | `unsupported` |
| `stage0_opt1_hydrated` [default] | `ld.lld-mt` | 56.2 ms (114.6 MiB) | 53.9 ms (114.8 MiB) | 64.8 ms (114.3 MiB) | `unsupported` |
| `stage0_opt1_hydrated` [default] | `ld.gold-1t` | 89.3 ms (77.5 MiB) | 119.1 ms (77.4 MiB) | `unsupported` | `unsupported` |
| `stage0_opt1_hydrated` [default] | `ld.gold-mt` | 114.6 ms (77.5 MiB) | 160.9 ms (77.4 MiB) | `unsupported` | `unsupported` |
| `stage0_opt2_hydrated` [default] | `typelisp-static-elf-v1` | `unsupported` | `unsupported` | `unsupported` | 168.9 ms (154.0 MiB) |
| `stage0_opt2_hydrated` [default] | `ld.bfd` | 67.8 ms (32.4 MiB) | 67.8 ms (35.6 MiB) | `unsupported` | `unsupported` |
| `stage0_opt2_hydrated` [default] | `ld.lld-1t` | 31.3 ms (91.8 MiB) | 30.2 ms (91.9 MiB) | 30.7 ms (91.7 MiB) | `unsupported` |
| `stage0_opt2_hydrated` [default] | `ld.lld-mt` | 36.9 ms (90.2 MiB) | 35.0 ms (90.5 MiB) | 32.6 ms (90.4 MiB) | `unsupported` |
| `stage0_opt2_hydrated` [default] | `ld.gold-1t` | 48.2 ms (52.6 MiB) | 58.1 ms (52.7 MiB) | `unsupported` | `unsupported` |
| `stage0_opt2_hydrated` [default] | `ld.gold-mt` | 45.9 ms (52.5 MiB) | 67.0 ms (52.1 MiB) | `unsupported` | `unsupported` |
| `stage0_debug_hydrated` [default] | `ld.bfd` | 166.2 ms (44.3 MiB) | 147.6 ms (48.5 MiB) | `unsupported` | `unsupported` |
| `stage0_debug_hydrated` [default] | `ld.lld-1t` | 60.2 ms (151.2 MiB) | 57.2 ms (151.4 MiB) | 53.8 ms (151.2 MiB) | `unsupported` |
| `stage0_debug_hydrated` [default] | `ld.lld-mt` | 62.2 ms (151.8 MiB) | 67.3 ms (151.6 MiB) | 104.7 ms (151.8 MiB) | `unsupported` |
| `stage0_debug_hydrated` [default] | `ld.gold-1t` | 88.0 ms (109.2 MiB) | 126.9 ms (109.8 MiB) | `unsupported` | `unsupported` |
| `stage0_debug_hydrated` [default] | `ld.gold-mt` | 101.6 ms (109.4 MiB) | 137.1 ms (109.4 MiB) | `unsupported` | `unsupported` |
| `synth_release_medium` [default] | `typelisp-static-elf-v1` | `unsupported` | `unsupported` | `unsupported` | 121.6 ms (106.8 MiB) |
| `synth_release_medium` [default] | `ld.bfd` | 115.3 ms (28.3 MiB) | 95.5 ms (31.1 MiB) | `unsupported` | `unsupported` |
| `synth_release_medium` [default] | `ld.lld-1t` | 39.8 ms (75.9 MiB) | 48.2 ms (75.9 MiB) | 40.6 ms (75.9 MiB) | `unsupported` |
| `synth_release_medium` [default] | `ld.lld-mt` | 43.6 ms (74.7 MiB) | 69.7 ms (75.1 MiB) | 52.1 ms (75.5 MiB) | `unsupported` |
| `synth_release_medium` [default] | `ld.gold-1t` | 66.0 ms (43.6 MiB) | 66.2 ms (44.1 MiB) | `unsupported` | `unsupported` |
| `synth_release_medium` [default] | `ld.gold-mt` | 163.2 ms (45.3 MiB) | 153.5 ms (45.3 MiB) | `unsupported` | `unsupported` |
| `synth_release_large` [default] | `typelisp-static-elf-v1` | `unsupported` | `unsupported` | `unsupported` | 562.2 ms (427.2 MiB) |
| `synth_release_large` [default] | `ld.bfd` | 346.3 ms (99.6 MiB) | 357.6 ms (109.4 MiB) | `unsupported` | `unsupported` |
| `synth_release_large` [default] | `ld.lld-1t` | 110.4 ms (159.2 MiB) | 121.4 ms (159.2 MiB) | 118.4 ms (159.2 MiB) | `unsupported` |
| `synth_release_large` [default] | `ld.lld-mt` | 137.0 ms (158.4 MiB) | 102.4 ms (158.7 MiB) | 110.4 ms (158.9 MiB) | `unsupported` |
| `synth_release_large` [default] | `ld.gold-1t` | 193.0 ms (151.8 MiB) | 215.5 ms (151.9 MiB) | `unsupported` | `unsupported` |
| `synth_release_large` [default] | `ld.gold-mt` | 441.8 ms (161.4 MiB) | 395.9 ms (162.7 MiB) | `unsupported` | `unsupported` |
| `synth_debug_large` [strip-debug] | `typelisp-static-elf-v1` | `unsupported` | `unsupported` | `unsupported` | 324.6 ms (420.2 MiB) |
| `synth_debug_large` [strip-debug] | `ld.bfd` | 188.2 ms (52.9 MiB) | 200.7 ms (53.8 MiB) | `unsupported` | `unsupported` |
| `synth_debug_large` [strip-debug] | `ld.lld-1t` | 81.6 ms (146.6 MiB) | 77.4 ms (146.3 MiB) | 120.7 ms (146.5 MiB) | `unsupported` |
| `synth_debug_large` [strip-debug] | `ld.lld-mt` | 97.3 ms (145.8 MiB) | 110.8 ms (146.1 MiB) | 110.7 ms (146.3 MiB) | `unsupported` |
| `synth_debug_large` [strip-debug] | `ld.gold-1t` | 81.1 ms (108.0 MiB) | 109.2 ms (108.0 MiB) | `unsupported` | `unsupported` |
| `synth_debug_large` [strip-debug] | `ld.gold-mt` | 302.2 ms (113.2 MiB) | 241.3 ms (113.5 MiB) | `unsupported` | `unsupported` |
| `synth_debug_large` [full-dwarf] | `ld.bfd` | 333.5 ms (76.3 MiB) | 378.3 ms (92.2 MiB) | `unsupported` | `unsupported` |
| `synth_debug_large` [full-dwarf] | `ld.lld-1t` | 131.9 ms (187.3 MiB) | 127.6 ms (187.8 MiB) | 136.5 ms (187.6 MiB) | `unsupported` |
| `synth_debug_large` [full-dwarf] | `ld.lld-mt` | 126.5 ms (188.8 MiB) | 111.2 ms (189.1 MiB) | 135.3 ms (188.8 MiB) | `unsupported` |
| `synth_debug_large` [full-dwarf] | `ld.gold-1t` | 248.5 ms (187.1 MiB) | 288.4 ms (186.3 MiB) | `unsupported` | `unsupported` |
| `synth_debug_large` [full-dwarf] | `ld.gold-mt` | 309.6 ms (195.8 MiB) | 416.9 ms (197.1 MiB) | `unsupported` | `unsupported` |

*Takeaway:* Enabling `--build-id=sha1` adds minimal overhead on `ld.lld-1t`
(within ~0–11 ms across all outputs up to 39.2 MiB) and +0.2–39.9 ms on
`ld.gold-1t` (+9.9–39.9 ms outside `synth_release_medium`). For `ld.lld-1t`
`--build-id=fast`, two 3-run rows saw transient shared-host load spikes
(`stage0_opt1_hydrated` `59.7→110.4 ms` and `synth_debug_large [strip-debug]`
`81.6→120.7 ms`), while the other five rows stayed within `-6.4` to `+8.0 ms`.
By contrast, `typelisp-static-elf-v1`'s mandatory double scalar SHA-256 pass
alone costs **117.9 ms** on `stage0_opt1_hydrated` and **171.2 ms** on
`synth_release_large` — exceeding `ld.lld-1t`'s entire link time on both
workloads.

## `typelisp-static-elf-v1` phase profile (`--phase-profile`)

Single-run monotonic millisecond breakdown from `phase-profile.tsv`
(`render_total` is the sum of `gc_select` through `build_id_verify`; `total`
exceeds the sum of listed top-level phases by 1.7–9.8 ms due to uninstrumented
work inside `link-profiled`: `byte_buf.to-array` on `.o` inputs at
`tools/linker-bench/driver.tl:432`, per-input `fs.file-size-status` at
`driver.tl:405`, and init/magic-check loop overhead at `driver.tl:399-429`).

| Phase | `stage0_opt1_hydrated` | `stage0_opt2_hydrated` | `synth_release_medium` | `synth_release_large` | `synth_debug_large` [strip-debug] |
| --- | ---: | ---: | ---: | ---: | ---: |
| `io_read_objs` | 9.7 ms (3.3%) | 4.4 ms (2.9%) | 2.1 ms (1.8%) | 9.2 ms (1.8%) | 12.1 ms (4.6%) |
| `elf_parse_objs` | 26.7 ms (9.1%) | 17.3 ms (11.4%) | 5.9 ms (5.0%) | 26.2 ms (5.1%) | 25.5 ms (9.7%) |
| `graph_consume_objs` | 29.0 ms (9.9%) | 17.3 ms (11.4%) | 8.6 ms (7.4%) | 44.0 ms (8.6%) | 13.6 ms (5.2%) |
| `io_read_archives` | 0.9 ms (0.3%) | 0.9 ms (0.6%) | 4.0 ms (3.4%) | 12.4 ms (2.4%) | 23.7 ms (9.0%) |
| `extract_archives` | 16.1 ms (5.5%) | 11.4 ms (7.5%) | 31.0 ms (26.5%) | 125.9 ms (24.7%) | **109.7 ms (41.8%)** |
| `gc_select` | 22.2 ms (7.6%) | 12.0 ms (7.9%) | 3.8 ms (3.3%) | 36.9 ms (7.2%) | 8.2 ms (3.1%) |
| `layout_plan` | 0.2 ms (0.1%) | 0.1 ms (0.1%) | 0.1 ms (0.1%) | 3.6 ms (0.7%) | 0.6 ms (0.2%) |
| `tables_build` | 16.5 ms (5.6%) | 10.6 ms (7.0%) | 2.1 ms (1.8%) | 15.6 ms (3.1%) | 4.1 ms (1.6%) |
| `emit_and_patch` | 41.4 ms (14.1%) | 18.2 ms (12.0%) | 12.3 ms (10.5%) | 48.2 ms (9.5%) | 16.9 ms (6.4%) |
| `verify_structure` | 0.1 ms (0.0%) | 0.1 ms (0.1%) | 0.1 ms (0.1%) | 0.3 ms (0.1%) | 0.1 ms (0.0%) |
| `build_id_write` | **53.8 ms (18.3%)** | **26.6 ms (17.5%)** | **20.4 ms (17.4%)** | **81.4 ms (16.0%)** | 17.3 ms (6.6%) |
| `build_id_verify` | **64.1 ms (21.8%)** | **25.9 ms (17.1%)** | **22.7 ms (19.4%)** | **89.7 ms (17.6%)** | 19.3 ms (7.4%) |
| *`render_total` (subtotal)* | *198.4 ms (67.5%)* | *93.6 ms (61.6%)* | *61.5 ms (52.6%)* | *275.8 ms (54.1%)* | *66.5 ms (25.3%)* |
| `publish_write` | 3.3 ms (1.1%) | 2.1 ms (1.4%) | 2.2 ms (1.9%) | 9.2 ms (1.8%) | 1.4 ms (0.5%) |
| **`total`** | **293.7 ms (100.0%)** | **151.9 ms (100.0%)** | **117.0 ms (100.0%)** | **509.4 ms (100.0%)** | **262.3 ms (100.0%)** |

Notice the dramatic regime shift between real single-object `stage0` workloads
and scaled multi-object / DWARF-heavy workloads:

- On `stage0_opt1_hydrated` and `stage0_opt2_hydrated`, `render_total`
  dominates (**61.6–67.5%**), led by `build_id_write` + `build_id_verify`
  (**34.6–40.1%**).
- On `synth_release_large` (512 `.o` + 4 `.a`), `build_id` remains #1
  (**33.6%**), while archive extraction (`extract_archives` +
  `io_read_archives`) surges to **27.1%**.
- On `synth_debug_large [strip-debug]` (78.3% DWARF, 612,096 `.rela.debug_*`,
  only `5.87 MiB` output), `extract_archives` + `io_read_archives` (**50.9%**)
  and `elf_parse_objs` + `io_read_objs` (**14.3%**) overtake `render_total`
  (**25.3%**) because `typelisp-static-elf-v1` copies every byte of DWARF input
  multiple times and parses all 612K discarded `.rela.debug_*` records.

## Top 5 ranked bottlenecks

Symbol-level cycle shares below come from unthrottled 5×-aggregated
`perf record -e cycles:u -F 9999` captures on `9dfac7492` (`0` lost samples
across all 4 workloads: `13K` samples on `stage0_opt1_hydrated`, `8K` on
`stage0_opt2_hydrated`, `18K` on `synth_release_large`, `8K` on
`synth_debug_large [strip-debug]`). An out-of-band 512-member / 1,024-COMDAT
control run (outside `## Reproduction`) separately confirmed that
`typelisp-static-elf-v1`'s startup, COMDAT deduplication, and archive min-heap
beat all three host linkers at small scale (`6.0 ms` vs `9.7–13.1 ms`),
showing the gap above is per-byte, per-symbol, and per-relocation scaling.

### 1. Double full-image scalar software SHA-256 build-id

- **Measured cost:**
  - **User cycles:** **49.7%** on `stage0_opt1_hydrated` (`block_rounds!` 33.29%
    + `expand_schedule!` 15.64% + `update_from_pointer!` 0.74%), **41.0%** on
    `stage0_opt2_hydrated` (28.37% + 12.07% + 0.51%), **52.1%** on
    `synth_release_large` (34.86% + 16.54% + 0.67%), and **29.8%** on
    `synth_debug_large` (19.18% + 9.99% + 0.60%).
  - **Wall time (`--phase-profile`):** `117.9 ms` (**40.1%**) on
    `stage0_opt1_hydrated`, `52.5 ms` (**34.6%**) on `stage0_opt2_hydrated`,
    `171.2 ms` (**33.6%**) on `synth_release_large`, `36.6 ms` (**14.0%**) on
    `synth_debug_large`.
- **Root cause (`file:line`):**
  - `src/linker_elf_static_image.tl:254-276,328-329` — `render!` calls
    `write-build-id!` to hash the full output image, writes the 32-byte digest,
    and then immediately calls `build_id.verify-content` on line 329.
  - `src/linker_elf_static_build_id.tl:183-224` — `verify-content` invokes
    `content-digest`, hashing the entire output image a **second time** in the
    production path.
  - `stdlib/crypto_sha256.tl:301-422` — pure scalar software SHA-256
    (`expand-schedule!`, `block-rounds!`, `compress-block-pointer!`) runs ~11
    cycles/byte per pass (~22 cycles/byte across both passes).
- **Comparison (`ld.lld` / `mold` / `wild`):** `ld.bfd`, `ld.lld`, and `ld.gold`
  omit build-id by default and never self-rehash their output; `ld.lld`
  `--build-id=fast` uses parallel xxHash/chunked hashing, while `mold` and
  `wild` hash fixed chunks in parallel (BLAKE3 / xxHash / SHA-1) during output
  emission.

### 2. Repeated `String -> i64` HashMap lookups in `graph.winner` and `graph.global`

- **Measured cost:**
  - **User cycles:** **24.0%** on `stage0_opt1_hydrated` (`find_index` 21.37% +
    `hash_key` 1.35% + `winner` 0.78% + `grow!` 0.24% + `probe` 0.21%; 24.9%
    including `select!`), **27.8%** on `stage0_opt2_hydrated` (24.76% + 1.34% +
    0.89% + 0.38% + `get_borrowed` 0.26% + `probe` 0.20%; 28.8% including
    `select!`), **14.9%** on `synth_release_large` (`find_index` 12.18% +
    `probe` 0.92% + `winner` 0.62% + `grow!` 0.44% + `get_borrowed` 0.40% +
    `hash_key` 0.32%; 17.7% including `select!` + `schedule!`), and **14.4%** on
    `synth_debug_large` (17.4% including `select!` + `schedule!` +
    `add-symbol!`).
  - **Cache & RSS impact:** Re-hashing ~76-byte mangled TypeLisp symbol strings
    hundreds of thousands of times (once per global relocation in `select!`,
    again in `patch!`, and again in `tables.symbol!`) drives L1D misses to
    `10.08M` vs `ld.lld-1t`'s `2.70M` on `stage0_opt1_hydrated` and `19.76M` vs
    `5.20M` on `synth_release_large`, while duplicated `string.copy` keys retain
    ~8–12 MiB in `g.globals` on `stage0` (more on `synth_release_large`'s 147.6K
    symbols).
- **Root cause (`file:line`):**
  - `src/linker_static_graph.tl:78-79,95-151,174-185` — `winner` calls
    `global` (`names.get-borrowed`) on every global symbol reference instead of
    reading a cached integer winner index; `add-symbol!` probes `g.globals`
    twice and allocates a fresh `string.copy` on every insert.
  - `src/linker_elf_static_image.tl:27` — `patch!` invokes `graph.winner` for
    every live relocation.
  - `src/linker_elf_static_tables.tl:46` — `symbol!` invokes `graph.winner` for
    every global symbol.
  - `src/linker_elf_static_input.tl:176,380-388,511-524` — `span-name` copies
    every symbol name from `.strtab`, and `schedule!`/`extract!` repeatedly
    probe and `string.copy`-update `q.heads` and `g.globals`.
- **Comparison (`ld.lld` / `mold` / `wild`):** All three intern each global
  symbol name once (borrowing `.strtab` slices with zero string copies) and bind
  each input symbol slot directly to a `Symbol*` / dense `SymbolId`; GC,
  relocation application, and `.symtab` emission perform O(1) indexed loads with
  zero hash-table lookups.

### 3. Monotonic bump-arena retention, multi-copy I/O, bloated `ElfObject` intermediates, and un-skipped `.rela.debug_*` parsing

- **Measured cost:**
  - **Peak RSS (dominant RSS bottleneck across all workloads):** `208.5 MiB` vs
    `ld.bfd` `45.4 MiB` (**4.59×**) on `stage0_opt1_hydrated`; `154.5 MiB` vs
    `32.3 MiB` (**4.78×**) on `stage0_opt2_hydrated`; `427.5 MiB` vs `99.7 MiB`
    (**4.29×**) on `synth_release_large`; and **`420.5 MiB` vs `53.1 MiB`
    (`7.93×`!)** on `synth_debug_large [strip-debug]` despite producing only a
    `5.87 MiB` executable.
  - **Kernel `sys` time & sampled cycles (dominant non-SHA-256 bottleneck on
    scaled DWARF):** `sys` time reaches **130 ms** on `synth_debug_large`
    (exceeding its `110 ms` `user` time!) and **160 ms** on
    `synth_release_large` (`70 ms` / `40 ms` on `stage0_opt1`/`opt2`). In
    `perf record`, `read_relocations` + `word` + `read_sections` +
    `preflight`/`section_at`/`sort_ranges!` + `tl_memcpy` + vector
    `copy_range!` + `tl_alloc*` + `map_index!`/`extract!` + kernel page-fault
    skid `[k]` consume **~31.8%** of sampled cycles on `synth_debug_large`
    (`read_relocations` alone jumps to **7.84%**, `tl_memcpy` **6.20%**, `[k]`
    fault skid **10.60%**), **~10.7%** on `synth_release_large`, **~6.6%** on
    `stage0_opt1_hydrated`, and **~8.9%** on `stage0_opt2_hydrated`. In
    `--phase-profile`, `extract_archives` + `io_read_archives` + `elf_parse_objs`
    + `io_read_objs` reach **65.2%** (`171.0 ms`) of total wall time on
    `synth_debug_large`.
- **Root cause (`file:line`):**
  - `src/linker_elf_static.tl:54-68` & `tools/linker-bench/driver.tl:349-360,413-436`
    — `io.try-read-file` + `byte_buf.to-array` duplicates every `.o` (2× retained
    permanently in the monotonic bump arena, no `with-arena` rewind); `.a` files
    are read into `ByteBuf` and copied via `byte_buf.to-string`, then every
    extracted member is copied twice more via `byte_buf.to-array
    (byte_buf.from-bytes-range ...)` at `src/linker_elf_static_input.tl:536-541`.
  - `src/linker_elf_static_input.tl:124-138` — eagerly allocates and copies
    every allocated section's payload into `LinkSection.bytes` *before* GC,
    retaining discarded COMDAT and unreferenced payloads permanently.
  - `src/linker_elf_object_reader.tl:137-300,1504-1752` — materializes full
    intermediate arrays of oversized structs (`ElfSection` ~296 B, `ElfSymbol`
    ~192 B [8× raw 24 B `Elf64_Sym`], `ElfRelocation` ~176 B [7.3× raw 24 B
    `Elf64_Rela`]) and abandons them in the bump arena after `consume!`.
  - `src/linker_elf_object_reader.tl:1694-1752` vs
    `src/linker_elf_static_input.tl:276-281` — `read-relocations` unconditionally
    parses **every `SHT_RELA` section**, including all **612,096 `.rela.debug_*`
    entries** in `synth_debug_large` (`~102.7 MiB` of abandoned `ElfRelocation`
    structs!), even though `consume!` immediately discards every relocation
    whose target section has `class == 0`.
  - `src/linker_static_graph.tl:67-72` & `src/linker_elf_static_tables.tl:82-85`
    — unreserved vectors/buffers start at tiny default capacities (16 B for
    `ByteBufBuilder`) and double repeatedly, stranding half-size backing arrays
    in the bump arena (`LinkEdge::copy_range!`, `LinkSymbol::copy_range!`,
    `LinkSection::copy_range!`).
- **Comparison (`ld.lld` / `mold` / `wild`):** `ld.lld`, `mold`, and `wild`
  `mmap` inputs read-only, read raw 24-byte `Elf64_Sym`/`Elf64_Rela` slices in
  place without intermediate struct arrays, skip non-allocatable `.rela.debug_*`
  sections entirely under `-S`, and copy only live section payloads once directly
  into an `mmap`'d output file.

### 4. Byte-by-byte bounds-checked section and `.strtab` copy loops

- **Measured cost:**
  - **User cycles:** **10.1%** on `stage0_opt1_hydrated` (`consume!` 4.95% +
    `push-string-bytes!` 2.69% + `render!` 2.22% + `byte-buf-builder-push`
    0.26%), **10.9%** on `stage0_opt2_hydrated` (`consume!` 4.78% +
    `push-string-bytes!` 3.09% + `render!` 1.91% + `byte-buf-builder-*` 1.12%),
    **8.4%** on `synth_release_large` (`consume!` 4.77% + `render!` 2.97% +
    `byte-buf-builder-push` 0.45% + `push-string-bytes!` 0.24%), and **9.2%** on
    `synth_debug_large` (`consume!` 5.86% + `render!` 2.21% + `check-range`
    0.48% + `byte-buf-builder-push` 0.44% + `push-string-bytes!` 0.22%).
- **Root cause (`file:line`):**
  - `stdlib/byte_buf_core.tl:60-75` — `byte-buf-builder-copy-array-range-into`
    loops 1 byte per iteration with per-byte `array-ref` bounds checks instead
    of calling `string.str-copy-bytes-into` (`tl_memcpy`, already used in
    `stdlib/byte_buf.tl:269-287`). It is inlined into both pre-GC payload copies
    (`src/linker_elf_static_input.tl:125`) and output emission
    (`src/linker_elf_static_image.tl:308`, `src/linker_elf_static_tables.tl:186-203`).
  - `src/compiler_object_layout.tl:55-64` (via `src/linker_elf_static_tables.tl:30`)
    — `compiler-object-layout-push-string-bytes!` calls `byte-buf-builder-push`
    one byte at a time (each checking capacity) to serialize ~2.3 MiB of
    `.strtab` on `stage0`.
- **Comparison (`ld.lld` / `mold` / `wild`):** Vectorized `memcpy` once per live
  section and single-reservation bulk string writes (or direct `.strtab` slice
  reuse).

### 5. Per-relocation `patch!` overlap bitmap, byte-wise `set-u32!`, and per-byte `name-span!` budget checks

- **Measured cost:**
  - **User cycles:** **5.1%** on `stage0_opt1_hydrated` (`patch!` 1.97% +
    `set-u32!` 0.25% + `read_symbols` 2.34% + `require!` 0.50%), **6.6%** on
    `stage0_opt2_hydrated` (`patch!` 2.75% + `set-u32!` 0.22% + `read_symbols`
    2.86% + `require!` 0.74%), **5.7%** on `synth_release_large` (`patch!` 3.32%
    + `set-u32!` 0.29% + `read-u32` 0.20% + `read_symbols` 1.48% + `require!`
    0.39%), and **6.2%** on `synth_debug_large` (`patch!` 3.60% + `read_symbols`
    1.55% + `require!` 0.71% + `read-u32` 0.30%).
  - **RSS impact:** `written` overlap bitmap allocates `output_data_end / 8`
    bytes (`~2.7 MiB` on `stage0_opt1_hydrated`, `~1.3 MiB` on
    `stage0_opt2_hydrated`, `~3.3 MiB` on `synth_release_large`).
- **Root cause (`file:line`):**
  - `src/linker_elf_static_image.tl:43-51,298-299` — allocates an output-sized
    `written` bitset and runs a 4–8 iteration per-byte signed `/ 8` and `% 8`
    bit-test/set loop for every single relocation (`600K` relocs on
    `synth_release_large`).
  - `stdlib/byte_le.tl:78-83,106-107` — `set-u32!` and `read-u32` decompose into
    two `set-u16!`/`read-u16` byte-wise calls rather than a single unaligned
    32-bit store/load (unlike `set-u64!` at `stdlib/byte_le.tl:89-99`).
  - `src/linker_elf_object_reader.tl:1060-1064` &
    `src/linker_ar_dialect_reader.tl:377-379` — `name-span!` and `symbol-end!`
    invoke `charge!` (and check `check.ok`) on every individual byte of `.strtab`
    and the archive symbol index (~2.3M calls on `stage0`).
- **Comparison (`ld.lld` / `mold` / `wild`):** No output-sized relocation
  overlap bitmap (relocations are offset-sorted per section or checked via a
  scalar `prev_end` watermark); single unaligned `write32le`/`write64le`;
  word/SIMD `memchr` scan for NUL terminators with one accounting charge per
  string.

## Follow-up optimization roadmap

| Priority | Target change | Affected bottlenecks | Projected impact |
| --- | --- | --- | --- |
| **P0** | Remove `build_id.verify-content` from `render!` (retain in oracle/verification tests); add SHA-NI or parallel/chunked fast build-id option | #1 | **-17% to -22%** wall immediately (verify removal); **-33% to -50%** cycles with fast/HW build-id |
| **P1** | Resolve `LinkSymbol.winner: i32` once after archive extraction (zero HashMap lookups in `select!`, `patch!`, `tables.symbol!`); single-probe insert + borrowed `.strtab` slices | #2 | **-15% to -28%** user cycles, major L1D miss drop (`~2×`), `-10+ MiB` RSS |
| **P2** | Skip `SHT_RELA` sections targeting non-allocatable sections in `read-relocations` (or pass alloc-only mode from static linker); `mmap` inputs read-only + per-object `with-arena` rewind + lazy `(input_id, off, size)` payloads + pre-sized `Graph`/`Tables` | #3 | **-60% to -80%** peak RSS (`~427 → ~80–120 MiB` on large synth; `~208 → ~50–65 MiB` on `stage0_opt1`), cuts `synth_debug_large` parse/sys cost by **>50%** |
| **P3** | Switch `byte-buf-builder-copy-array-range-into` and `compiler-object-layout-push-string-bytes!` to `string.str-copy-bytes-into` (`tl_memcpy`) with single `reserve` | #4 | **-8% to -11%** user cycles (and eliminates double payload copy combined with P2) |
| **P4** | Replace `written` bitmap with per-section monotonic `prev_end` check (sorting only unsorted RELA runs); make `read-u32`/`set-u32!` single unaligned `u32` load/store; bulk `memchr` + single `charge!` in `name-span!`/`symbol-end!` | #5 | **-5% to -7%** user cycles, removes `1.3–3.3 MiB` bitmap allocation |
| **P5** | Support `tl_backtrace_map_data` section class and optional debug-section passthrough | `stage0_debug_hydrated`, `full-dwarf` | Lifts `unsupported` status on `--debug` builds |

## Reproduction

```sh
# 1. Build the converged compiler and matching prebuilt stdlib sysroot
scripts/ci-verify.sh --gates bootstrap-compiler

# 2. Run the full Linux x86-64 static ELF linker benchmark suite on physical disk
env -u BASH_ENV scripts/run-memory-bounded.sh \
  --limit-mib 8192 --timeout-seconds 3600 \
  --report target/exp/c95-baseline-mem.txt -- \
  env -u BASH_ENV scripts/benchmark-linker.sh \
    --workloads all --warmup 2 --runs 7 \
    --perf --perf-runs 3 \
    --phase-profile --build-id-sensitivity \
    --out target/exp/c95-baseline \
    target/bootstrap-fixpoint/stage3

# 3. Optional: capture unthrottled symbol-level perf profiles on staged workloads
DRIVER=target/exp/c95-baseline/tools/driver
STAGE=target/exp/c95-baseline/stage
for w in synth_release_large synth_debug_large stage0_opt1_hydrated stage0_opt2_hydrated; do
  strip_flag=""
  [ "$w" = synth_debug_large ] && strip_flag="-S"
  perf record -e cycles:u -F 9999 -o "target/exp/c95-baseline/$w.perf.data" -- \
    sh -c 'for i in 1 2 3 4 5; do rm -f "$1"; "$2" -static -e _tl_start --gc-sections -z start-stop-gc $3 "@$4" -o "$1" || exit 1; done; rm -f "$1"' \
    _ "target/exp/c95-baseline/$w.prof.bin" "$DRIVER" "$strip_flag" "$STAGE/$w/inputs.rsp"
  perf report -i "target/exp/c95-baseline/$w.perf.data" --stdio --no-children --percent-limit 0.2 --sort=dso,symbol
done
```
