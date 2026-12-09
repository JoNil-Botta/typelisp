# Linux x86-64 Static ELF Linker Benchmark Suite

Standalone benchmark suite for evaluating TypeLisp's internal Linux x86-64
static ELF linker (`typelisp-static-elf-v1`, implemented in
`src/linker_elf_static*.tl`) against installed host linkers (`ld.bfd`,
`ld.lld` single-threaded and multi-threaded, `ld.gold` single-threaded and
multi-threaded).

## Components

- `tools/linker-bench/driver.tl` — standalone GNU-compatible static linker
  driver wrapping `src/linker_elf_static*`. Accepts `-static`, `-e _tl_start`,
  `--gc-sections`, `-z start-stop-gc`, `-z noexecstack`, `-S`/`--strip-debug`,
  `--build-id=sha256`, `-o <out>`, `@response.rsp`, and ordered `.o`/`.a`
  inputs, failing closed on any unknown or unsupported flag. Normal mode calls
  `linker.link` for one object and an optional archive, or uses multi-input graph assembly
  with zero instrumentation overhead. `--phase-profile` emits a per-phase
  monotonic millisecond TSV to stderr (`io_read_objs`, `elf_parse_objs`,
  `graph_consume_objs`, `io_read_archives`, `extract_archives`, `gc_select`,
  `layout_plan`, `tables_build`, `emit_and_patch`, `verify_structure`,
  `build_id_write`, `render_total`, `publish_write`,
  `total`).
- `tools/linker-bench/gen.tl` — pure TypeLisp deterministic ELF64 x86-64 `.o`
  and indexed GNU `.a` generator. Emits freestanding x86-64 executables that
  initialize TLS via `mmap` + `arch_prctl`, execute cross-object, archive, and
  COMDAT calls exercising `R_X86_64_PC32`, `R_X86_64_PLT32`, `R_X86_64_64`,
  `R_X86_64_32`, `R_X86_64_32S`, and `R_X86_64_TPOFF32` relocations, validate
  the live `tl_abort_sites` span (`__start_tl_abort_sites` /
  `__stop_tl_abort_sites`), print `ok <16-hex>\n` via `write`, and exit `42`.
- `scripts/benchmark-linker.sh` — POSIX `sh` benchmark harness implementing
  wild/mold linker benchmarking methodology.

## Methodology & Invariants

- **Disk-backed filesystem required:** Refuses `tmpfs` and `ramfs` output
  directories by default (override only with `--allow-tmpfs`) so filesystem
  page-cache, open/create, and writeback costs are not masked.
- **Fresh output file per run:** Removes the output executable before every
  warmup, timed, and perf invocation by default. This avoids in-place
  overwrite VFS skew across linkers and honors `typelisp-static-elf-v1`'s
  `O_CREAT|O_EXCL` publication contract.
- **Explicit cache mode:** Defaults to `--cache-mode warm` with interleaved
  warmup rounds. `--cache-mode cold-drop` drops Linux page cache before every
  timed run and fails closed if `/proc/sys/vm/drop_caches` cannot be written.
- **Interleaved round-robin sampling:** Rotates linker legs across warmup and
  timed rounds to average out thermal and CPU frequency drift. Wall time is
  measured with `date +%s%N` nanosecond wall-clock timestamps (`CLOCK_REALTIME`)
  alongside GNU `time` (`user`, `sys`, peak RSS) and summarized with median,
  min, max, mean, and sample standard deviation.
- **Un-multiplexed hardware counters:** When enabled and supported, runs a
  separate 6-event `perf stat` pass via `scripts/lib-benchmark-cycles.sh`
  (`cycles:u`, `instructions:u`, `branches:u`, `branch-misses:u`,
  `L1-dcache-load-misses:u`, `L1-icache-load-misses:u`) requiring 100% counter
  scheduling coverage, never nested with GNU `time`.
- **Mandatory execution parity:** Every linked executable is executed outside
  the timer and checked byte-for-byte against `expected.stdout` and
  `expected.exit` (and empty stderr). Any mismatch fails closed.
- **Apples-to-apples debug & build-id accounting:**
  - `typelisp-static-elf-v1` keeps runtime backtrace and x86-64 unwind records
    for live code. It preserves one compiler DWARF compilation unit by
    default and strips non-allocated debug sections with `-S`. Each
    supported link writes and verifies a SHA-256 GNU build-id note.
  - On `synth_debug_large`, the harness runs both `strip-debug` (`-S` on all
    linkers) and `full-dwarf` (host linkers). The synthetic DWARF payload is
    outside the TypeLisp compiler profile.
  - On `stage0_debug_hydrated`, the harness checks and times the full compiler
    link. Use a sysroot with a matching `compiler-backtrace` configuration to
    measure archive extraction. The staged workload records whether it used
    an archive.
  - `--build-id-sensitivity` isolates GNU build-id hashing overhead across
    supported styles (`none` and `sha1` across `ld.bfd`/`ld.lld`/`ld.gold`,
    plus `fast` on `ld.lld`, alongside `typelisp-static-elf-v1`'s built-in
    `sha256+verify`).
  - `ld.gold` does not accept `-z start-stop-gc`; the harness omits that flag
    for `ld.gold` and records linker configurations in `metadata.tsv`.

## Workloads

| Workload | Source | Shape |
|---|---|---|
| `synth_smoke` | `gen.tl smoke` | 8 `.o`, 1 `.a` (8 members / 6 live), COMDAT, TLS, `tl_abort_sites` |
| `synth_release_medium` | `gen.tl release_medium` | 128 `.o`, 2 `.a` (256 members / 192 live), ~37k syms, ~150k relocs |
| `synth_release_large` | `gen.tl release_large` | 512 `.o`, 4 `.a` (1024 members / 768 live), ~148k syms, ~600k relocs (~53 MiB) |
| `synth_debug_large` | `gen.tl debug_large` | 256 `.o`, 2 `.a` (512 members / 384 live) + >60% uncompressed DWARF + `.rela.debug_*` |
| `stage0_opt1_hydrated` | `src/main.tl` (`--opt-level 1`) + `libstdlib.a` | Real hydrated compiler object |
| `stage0_opt2_hydrated` | `src/main.tl` (`--opt-level 2`) + `libstdlib.a` | Real hydrated compiler object |
| `stage0_debug_hydrated` | `src/main.tl` (`--opt-level 1 --debug`) + `libstdlib.a` | Real debug compiler object with its DWARF and unwind records |

## Usage

```sh
# Fast CI smoke test (no PMU or ld.lld/ld.gold required)
scripts/benchmark-linker.sh --self-test

# Default full suite (writes under target/exp/linker-bench/)
scripts/benchmark-linker.sh --phase-profile --build-id-sensitivity

# Targeted synthetic workloads without perf
scripts/benchmark-linker.sh --workloads synth_release_medium,synth_debug_large \
  --runs 5 --warmup 1 --no-perf --phase-profile --out target/exp/linker-bench-quick
```

## Explaining a link

The driver can say why it linked what it did. `--link-explain <file>` writes a
human explanation and `--link-trace <file>` a machine trace; give either or
both (also as `--flag=<file>`). They take no `-r` or `--phase-profile`.

```sh
driver -static -e _tl_start --gc-sections -o out @inputs.rsp \
  --link-explain out.explain.txt --link-trace out.trace.ndjson
```

Both are views of one decision ledger (`src/linker_explain.tl`) that the
resolver, archive search and section GC fill as each decision commits:

- archive members: `loaded`, `already-loaded`, `already-satisfied` (the
  symbol was defined by then), `not-defined` (the member only declares the
  common symbol);
- symbols: `overrides`/`kept` (strong over weak or common),
  `common-merged`, `duplicate`, `comdat-loser`, `group-loser`, `builtin`,
  `unresolved`; and `limit/capacity` when a link limit stopped the link;
- every section's GC outcome (`live`, `retained`, `unreached`, `discarded`,
  `folded`) with its root, edge or discard reason, and for a live section the
  section that first reached it.

The trace (`src/linker_explain_trace.tl`) is `link-trace-v1` NDJSON: one
object per line, each with a dense `seq`. A `header` (schema, target,
limits) comes first, then `input`, `decision` (commit order) and `section`
(input order) records, then a `counters` record and a `status` record
(`success`, or `failed` with the failure class). Subjects are input and
section indexes, archive basenames and member ordinals, never paths or
addresses, so repeated links write identical bytes; a link limit met in an
archive names the archive by its basename. Strings are JSON-escaped, and a
byte that is not part of valid UTF-8 is written as `\u00XX` (its value in
lowercase hex), so every line is valid JSON.

The header and body together are at most 1,048,576 records and 256 MiB. Past
a limit the rest are counted in a `truncated` record (`observed`, `omitted`);
the counters and status are still written. A trace limit fails an otherwise
successful link with `link trace limit: N records omitted`, where N equals
the trace's `omitted`, and the output is not published. The explanation
shows at most 1024 rows per part and reports how many it omitted. Only a
requested trace is encoded. Both files are written on success and on
failure, each through a sibling `<file>.<pid>.partial` moved into place, so
concurrent links that share an explanation or trace path never share a
staging file; the last one to finish leaves its whole file.

The counters (one per decision kind) are kept on every link, traced or not;
only the per-decision rows and names are kept just while explaining. Without
these flags the driver takes its normal path, so benchmark rows are
unaffected.

## Outputs

Under `--out` (default `target/exp/linker-bench/`):

- `metadata.tsv` — host CPU, kernel, filesystem type, cache mode, linker versions
- `workloads.tsv` — per-workload input byte, DWARF, symbol, and relocation counts
- `runs.tsv` — raw per-run wall/user/sys/RSS and output size measurements
- `summary.tsv` — aggregated median/min/max/mean/stddev wall time, RSS, ratios, and unsupported rows
- `perf-runs.tsv` and `perf-summary.tsv` — 6-event un-multiplexed `perf stat` counts (when enabled)
- `phase-profile.tsv` — `typelisp-static-elf-v1` per-phase breakdown (with `--phase-profile`)
- `build-id-sensitivity.tsv` — build-id style sensitivity table (with `--build-id-sensitivity`)
- `summary.md` — combined Markdown summary of all tables
