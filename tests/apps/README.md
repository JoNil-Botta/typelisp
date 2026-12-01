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
| `csvstat` | Summarizes the columns of a CSV file from a path or stdin. It reports malformed input as `PATH:LINE:COL: error: ...`. | check, fmt, lint, inline tests, doctests, docs site, build, file, stdin and CRLF input, `run --`, bad-input diagnostics and exit codes, no-op rebuild, clean, byte-identical rebuild from clean, edit and rebuild, type-error recovery, paths with spaces |
| `dimmer` | Converts a sequence of lighting cue digits to 8-bit PWM duty cycles. The app computes the limit at comptime and stores the converted values in a generated vector. The local `levels` static library supplies the scalar conversion. | check, fmt, lint, inline test, package doctest and docs site, build and run from outside the package with a spaced manifest path, empty and boundary input, input diagnostics, no-op build, dependency edit and repair |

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

### Release smoke

The same corpus runs against a published compiler. `identity.tsv` then
records that compiler's version next to the corpus commit:

```sh
scripts/fetch-stage0.sh stage0-latest target/release-smoke
TYPELISP_BIN=target/release-smoke/typelisp scripts/verify-app-corpus.sh
```

### csvstat editor and diagnostics

- `csvstat-editor-quickfix` opens a copy of the app with a misspelled
  `column-line` call. The case checks the E0201 publication and calls
  `explain E0201`. Its transcript adapter uses the public-tool corpus framer,
  verifies the returned edit targets the open file and version, and applies
  the returned range and text. The saved source must match the original
  bytes. A fresh LSP session must publish empty diagnostics and pass
  `tl/check`. CLI `check`, a cold `build`, and the repaired executable's
  stdin run then verify that the saved edit produces the expected summary.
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

Use `stage3.exe` on Windows. The recheck opens a fresh session because Linux
replays with published stage0 `c7caac03e8b8` and bootstrapped
`ea05f7086891` produced E0201 for generated `push-ref!` bindings when
`didChange` replaced the typo with the repaired source in the open session.

The Linux corpus run with bootstrapped `ea05f7086891` and GNU Binutils 2.47
passed all 11 csvstat cases. The editor, macro diagnostic and backtrace
cases took 1100, 430 and 2010 ms in the corpus runner. All four scenarios
are scheduled on Windows too. Native Windows results are pending. A
Windows-target debug build on the Linux host reached `lld-link`, which
reported missing `kernel32.lib` and `ntdll.lib`. Record the host, compiler and
per-scenario times from `identity.tsv` and `results.tsv` for each native run.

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
