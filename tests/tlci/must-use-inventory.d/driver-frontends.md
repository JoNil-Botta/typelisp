## Compiler driver and command frontends (#7457)

Mark 31 declarations in the driver, check, compile, clean, option, header,
package-fetch and test cores.
Each carries a driver diagnostic, a command configuration error or a test
outcome, so a discard would drop a diagnostic or run an incomplete command. Every existing consumer
already matches, binds, returns or passes its value, so no call site changes,
and error precedence, exit codes and advisory lists are unchanged.
`ResultCompilerDriverObject`, the mixed `Unavailable` carrier #7457 named, no
longer exists. The REPL core already marked its three carriers.

`compiler-driver-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../../src/compiler_object_must_use_tests.tl)
holds these decisions and shares the object gate's checks.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_driver_core` | 6 | `ResultCompilerDriver`, `ResultCompilerDriverBuffer`, `ResultCompilerDriverPic`, `ResultCompilerDriverLowered`, `ResultCompilerDriverEmit`, `CompilerDriverEmitted` | Preserve the driver diagnostic and the job's advisory list. `CompilerDriverEmitted` wraps an emit result with its advisories. |
| `compile_cli_core` | 6 | `ResultCompileCliBatchEntryList`, `ResultCompileCliWindowsBatchEntryList`, `ResultCompileCliWindowsBatchEntry`, `ResultCompileCliConfig`, `ResultCompileCliBatchConfig`, `CompileCliAction` | Preserve batch-plan decoding statuses and argument errors. `CompileCliAction` carries the parsed command or its `Error`. |
| `clean_cli_core` | 1 | `ResultCleanConfig` | Preserve argument errors. |
| `cli_option_core` | 1 | `ResultCliBackendMode` | Preserve an invalid `--backend` value. |
| `test_cli_core` | 9 | `ResultTestConfig`, `ResultTestBatchPaths`, `ResultTestSeed`, `ResultTestPackageTotals`, `ResultTestFileCheck`, `ResultTlTestPackageLinkInputs`, `ResultTlTestInlineCheck`, `TlTestChildOutcome`, `InlineCombinedLoad` | Preserve argument, `--batch` list and `--seed` errors, a failed link-input provider, inline typecheck diagnostics and the `--combined` load error, which is now reported before the single-file fallback. The mixed `ResultTestPackageTotals` and `ResultTestFileCheck` are marked: their `Failed`/`Err` states set the aggregate counts and the command exit status. `TlTestChildOutcome` is marked because its `InfrastructureFailed` carries the harness launch diagnostic. |
| `compiler_check_core` | 4 | `ResultCompilerCheck`, `ResultCompilerCheckWithPaths`, `ResultCompilerCheckOverlay`, `ResultCompilerCheckOverlayPackage` | Preserve the check diagnostics and advisory lists of single-file, path-carrying, overlay and package checks. |
| `check_cli_core` | 2 | `ResultSelfhostCheckConfig`, `SelfhostCheckInlineSources` | Preserve argument errors and the read diagnostic when a source becomes unavailable during inline discovery. |
| `header_cli_core` | 1 | `ResultHeaderConfig` | Preserve argument errors. |
| `package_fetch_cli_core` | 1 | `ResultFetchConfig` | Preserve argument errors. |
| `repl_cli_core` | 3 | `ReplLineResult`, `ResultReplString`, `ResultReplDeclList` | Marked earlier; listed so the gate covers the module. |

Exclusions:

- `CacheDirectory` in `cache_cli_core` reports what a cache probe observed;
  `Unavailable` is an observation, not a failure. The cache command has no
  recoverable Result carrier.
- `CliOptionMatch` reports whether an option was present.
