# Application workflow corpus

Small, useful TypeLisp projects driven end to end through the public CLI, the
way a user works on them (#7772). Feature tests stay authoritative for each
behavior; this corpus shows that the behaviors compose on real projects, on
Linux and Windows.

## Layout

- `<app>/`: a project with its own `typelisp.pkg`. A root `typelisp test`
  skips it, because it is a separate package. Fixed inputs live in `data/`
  and exact expected outputs in `expected/`.
- `<app>.cases`: its workflows, in the transcript format of
  `scripts/verify-codegen-cases.sh` (documented at the top of that script).
  Each case is one scenario.
- `scenarios.tsv`: every scenario, the app it belongs to, the hosts where it
  must pass, the workflows it chains, and the gates that own those behaviors
  individually.

| App | What it is | Workflows |
| --- | --- | --- |
| `samplegate` | Subtracts the batch mean from signed sensor readings and clamps values below the mean to zero. | Local C pointer-plus-length provider, package `build` and `run --` at opt levels 0, 1 and 2, SSE2 full gangs and multi-lane masked tails checked against a scalar reference |
| `csvstat` | Summarizes the columns of a CSV file from a path or stdin. It reports malformed input as `PATH:LINE:COL: error: ...`. | check, fmt, lint, inline tests, doctests, docs site, build, file, stdin and CRLF input, `run --`, bad-input diagnostics and exit codes, no-op rebuild, clean, byte-identical rebuild from clean, edit and rebuild, type-error recovery, paths with spaces, build interrupted while holding the package lock before compilation, no process surviving an interrupted `run` |
| `dimmer` | Converts a sequence of lighting cue digits to 8-bit PWM duty cycles. The app computes the limit at comptime and stores the converted values in a generated vector. The local `levels` static library supplies the scalar conversion. | check, fmt, lint, inline test, package doctest and docs site, build and run from outside the package with a spaced manifest path, empty and boundary input, input diagnostics, no-op build, missing dependency recovery, dependency edit and repair |

## Running

```sh
TYPELISP_BIN=target/dev/typelisp scripts/verify-app-corpus.sh
```

The gate `stage2-app-workflow-corpus` runs the same command with the
bootstrapped compiler on both hosts.

The runner:

- checks that `scenarios.tsv` and the case files name the same scenarios,
  each exactly once;
- runs each scenario declared for the host in its own directory outside the
  checkout, with no `TYPELISP_STDLIB_ROOT`, under a 1 GiB process-tree cap;
- requires exactly one pass per scenario.

It writes to `target/app-corpus/`:

- `results.tsv`: one row per scenario with its status, wall time and peak
  memory;
- `identity.tsv`: the compiler, its `--version`, the corpus commit, the host
  target and the toolchain;
- a `.log` with the replay command, an `.io/` directory with captured stdout
  and stderr, and a `.memory` report for each scenario. The case and project
  fixtures supply the replay inputs.

A failing scenario keeps its work directory and prints the command that
replays it. To replay one scenario by hand:

```sh
TYPELISP_BIN=target/dev/typelisp sh scripts/verify-codegen-cases.sh \
    --only csvstat-build-run tests/apps/csvstat.cases
```

### Interruption

`csvstat-interrupted-build` and `csvstat-leaked-child` source
`scripts/app-corpus-interrupt.sh`. It runs a workflow under the process-tree containment of
`scripts/run-memory-bounded.sh` and lets the 5-second containment timeout
end the whole tree. The workflow's stdout and stderr go to one pipe, so the
pipe closes only after every process of the tree has exited. The helper
fails if the pipe stays open after the wrapper returns. Each scenario first
checks the helper against a deliberately leaked `sleep`.

The build is interrupted while holding the package lock, before compilation: it
pauses at a fixed point (`TYPELISP_PACKAGE_LOCK_TEST_PAUSE=after-admission`,
reached in milliseconds), so the timeout always interrupts it there and the
outcome does not depend on timing. The scenario then requires that the previous
executable and every other file under `target/` are unchanged, and that a
following `build` and `run --` print the edited output. For `run --`, a feeder
writes more than a pipe buffer to the app's stdin and keeps stdin open. Its
marker shows that the app child was alive and reading when the tree ended.

### samplegate

Run `samplegate` with up to 64 canonical signed 16-bit decimal readings. It
prints the batch mean rounded toward zero (zero for an empty batch), then
prints one nonnegative deviation per reading in input order. The scenario
copies the existing `benchmarks/c_abi_slice_ptr_len/baseline.c` provider into
the project and compiles it with `cc` on Linux or `clang` targeting x86-64
MSVC on Windows. The package links that local object and calls its sum function
with the address and length of the readings.

The app copies the readings into `i32` lanes, so its `foreach` kernel runs
four-lane SSE2 gangs. It then recomputes every deviation with a plain scalar
loop. Output slots past the batch are prefilled with a sentinel no lane can
produce and must keep it, so a masked-off tail lane that still stores is caught.
If any of the 64 slots differs, the app prints both values to stderr and exits
`3`.
The scenario builds the package once at each of `--opt-level 0`, `1` and `2`
and runs the same three batches against fixed stdout oracles. The scenario
compiles the C provider once.

The fixed stdout oracles come from scalar arithmetic. Four readings
`-7 9 2 -4` fill one gang and give a baseline of `0`. Seven readings
`-11 0 -7 -1 3 -20 15` sum to `-21`, giving a baseline of `-3`. The last
three readings form a three-lane tail with the fourth lane masked off. In that
tail, `3` and `15` exceed the baseline and `-20` does not. Both the full gang
and the tail exercise both outcomes of the per-lane store predicate.

SSE2 is the declared backend mode. The `avx2` mode needs an AVX2 host, and the
corpus runners do not guarantee one.

### CI artifacts

The `CI lane linux-1` and `CI lane windows-2` jobs publish
`app-corpus-<lane>-r<run-id>-a<attempt>` for 90 days. Start with `gate.tsv` for
the gate's exit status and elapsed time, `gate.log` for its diagnostics, and
`<scenario>.log` for the replay command. A started gate can publish partial evidence
after a lane failure. An `unfinished` gate or missing scenario rows indicate
incomplete execution. A gate that never started produces no corpus artifact.

The archive includes the available identity, results, scenario logs and memory
reports, captured streams (`<scenario>.io/step*.stdout` and
`<scenario>.io/step*.stderr`), and failure snapshots
(`<scenario>.work/`). Snapshots retain the synthetic project and transcript
files and omit build trees, hidden files and symlinks. To replay, use the
corpus commit in `identity.tsv` and substitute the matching local compiler
path in the logged command. The checked-in case recreates the project and
repeats any input edits.

### Release smoke

Run the same corpus with a permanent published stage0 release. The example
uses [`stage0-20261201-165318-r46685730469`][stage0], built from
`c7caac03e8b86ef5d5a4b340d8693df3ae140991`. The fetch script verifies the
published `SHA256SUMS`, including the sysroot. Check the pinned compiler digest before
running.

Keep `compiler.sha256`, `corpus/identity.tsv` and `corpus/results.tsv` under
`target/release-smoke/`. The identity records the compiler version,
corpus commit, host and toolchain. This pin passed all 12 scenarios across
csvstat, dimmer and samplegate on Linux x86-64 with GNU Binutils 2.47.
Hosted PR verification uses the branch-built compiler.

[stage0]: https://github.com/JoNil-Botta/typelisp/releases/tag/stage0-20261201-165318-r46685730469

```sh
(
    set -e
    scripts/fetch-stage0.sh stage0-20261201-165318-r46685730469 target/release-smoke
    case "$(uname -s)" in
        Linux*)
            compiler=target/release-smoke/typelisp
            digest=4b8f339d77e596591d634935bd5ee04b74064b9fa733776d166149645f63fe2f
            ;;
        MINGW*|MSYS*|CYGWIN*)
            compiler=target/release-smoke/typelisp.exe
            digest=cf806d7020c0e1fbd809b0b7747a73772ecf0e64b6afa1bcba349ea88c743893
            ;;
        *) exit 1 ;;
    esac
    printf '%s  %s\n' "$digest" "$compiler" > target/release-smoke/compiler.sha256
    sha256sum -c target/release-smoke/compiler.sha256
    TYPELISP_BIN="$compiler" APP_CORPUS_OUT=target/release-smoke/corpus scripts/verify-app-corpus.sh
)
```

### csvstat editor and diagnostics

- `csvstat-editor-quickfix` drives one LSP session over a copy of the app.
  It opens the saved source, then a full-text `didChange` misspells a
  `column-line` call. The case checks the E0201 publication for document
  version 2 and its quick fix. A second `didChange` sends the repaired text,
  which must republish empty diagnostics and pass `tl/check` in the same
  session. The case checks the order of every publication and reply. The
  repaired file's hierarchical `documentSymbol` outline must list the
  `Column` struct with its six fields first, then the nine functions and the
  test in source order, with `column-line` holding its parameter.
  `prepareRename` on the `column-line` definition must return its name
  range. The case applies the returned quick fix to the misspelled text and
  requires the saved source's bytes, then calls `explain E0201` and saves
  the fix. CLI `check`, a cold `build`, and the repaired executable's stdin
  run then verify the expected summary. The transcript adapter
  `scripts/csvstat-editor-transcript.sh` uses the public-tool corpus framer.
- `csvstat-macro-diagnostic` covers #8477 with a bad operand in an existing
  `cond` arm. It checks the quoted user source, primary operand location and
  macro invocation location, then checks the restored app.
- `csvstat-backtrace` introduces a zero divisor in `csv.parse-int`. Public
  `run --backtrace` must exit 135, print the app fault and a symbolized
  `csv.tl` frame, and produce empty stdout. The same command with the
  restored source and input must print the exact expected summary.
- `csvstat-test-doc` covers #7034 by comparing separately computed columns
  with equal contents, different names and different totals using
  `eq-column`. The package test count includes this inline test.

The feature owners are listed per scenario in `scenarios.tsv`. To replay the
csvstat cases with the bootstrapped compiler:

```sh
TYPELISP_BIN=target/bootstrap-fixpoint/stage3 sh scripts/verify-codegen-cases.sh \
    --only 'csvstat-*' tests/apps/csvstat.cases
```

Use `stage3.exe` on Windows. Two gaps remain in the editor and diagnostic
workflows:

- The editor case stops at `prepareRename`. Under a package root,
  `references` and `rename` return only the declaration, so renaming
  `column-line` would leave its call unchanged and the build would fail.
  [#10565](https://github.com/JoNil-Botta/typelisp/issues/10565)
- The macro diagnostic case checks an operand in a `cond` arm body. An
  integer `cond` predicate fails with E0206, but its primary location is in
  `stdlib/core_macros.tl`. The expansion frame points to the user's `cond`
  invocation. [#10389](https://github.com/JoNil-Botta/typelisp/issues/10389)

## Extending the corpus

A feature owner adds a scenario when the feature lands:

1. Add a case to the app's `.cases` file. Start it from a fresh copy of the
   project:

   ```
   sh cp -R "{{root}}/tests/apps/<app>" "{{dir}}/<app>"
   sh rm -rf "{{dir}}/<app>/target"
   cwd <app>
   ```

   Then check public outputs, exit statuses and artifacts, not only that a
   command succeeded. Compare full outputs against files in `expected/` with
   `same`.
2. Two limits of the runner apply. It resolves redirections in its own
   directory, so give them absolute `{{dir}}` paths. It does not keep
   pipelines intact, so write input to a file with `sh` first.
3. Add the row to `scenarios.tsv`. A scenario that cannot run on a host is
   declared for the other host only; nothing is skipped at run time.
4. If the scenario exposes a compiler or tool defect, file the defect and fix
   it on its own. A scenario never passes by expecting the wrong output.

A new app is a new `<app>/` project, `<app>.cases` file and set of rows. Keep
each app a small, understandable example with fixed correctness oracles.

For `dimmer`, remove both the executable's and the library's `target/`
directories from a copied project before testing. Keep the `levels` package
mainless and dependency-free. The executable owns the generated collection
and uses the scalar library through its package import. Extend this project
when dependency runtime and stdlib composition are supported (#8533, #8534).

## Workload identities

Each app and its inputs, at a given corpus commit, is a fixed workload
(`apps/<app>`). The performance scorecard (#7851) can compile and run these
workloads, and `results.tsv` supplies their first wall-time and peak-memory
observations for each scenario.
