## Unowned CLI commands (#7457)

Mark 14 declarations in the run, expand, expand-query and `.tli` command
cores. Each carries an argument error, a catalog or interface diagnostic, or
a failed expansion query, so a discard would run a command on an incomplete
configuration or drop its diagnostics. Every consumer already matches, binds,
returns or passes its value, so no call site changes, and error precedence,
exit codes and output are unchanged. The inspect, explain, config, scaffold,
event, discovery and schema cores and `compiler_diagnostic` declare no
recoverable Result carrier.
`cli-command-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../../src/compiler_object_must_use_tests.tl)
holds these decisions.
[`tests/cli/cli-command-must-use.cases`](../../cli/cli-command-must-use.cases)
lints a discard of every marked type in `compiler_expand_query` and
`tli_cli_core` in the `stage2-must-use-metadata-and-abi-codegen` gate. The
run and expand command cores import the build and loader closure, which
would more than double that gate's peak memory, so only the inventory checks
their marks.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `run_cli_core` | 1 | `ResultRunCliConfig` | Preserve argument and package errors. |
| `expand_cli_core` | 1 | `ResultSelfhostExpandConfig` | Preserve argument errors. |
| `compiler_expand_query` | 2 | `CompilerExpandQueryResult`, `CompilerExpandReport` | Preserve the `Failed`/`QueryFailed` answer and the diagnostics every answer carries. |
| `tli_cli_core` | 10 | `TliSysrootOpenCatalog`, `TliOpenNonStdlibDir`, `ResultTliCatalogOpen`, `TliExtraCatalogOpen`, `ResultTliPackageCatalogOpen`, `ResultTliSpmdCallables`, `ResultTliPackageSourceDigest`, `TliInspectSysroot`, `TliInspectBytes`, `TliSysrootDirectory` | Preserve catalog open, integrity, companion and digest diagnostics. The mixed `Inactive` and `DifferentCfg` statuses are outcomes of the same open. |

Exclusions:

- `TliBatchCatalogOutcome` and `TliBatchExtraOutcome` are stored in batch
  cache entries to replay an earlier open; they are records, not results.
- `TliSysroot` reports which sysroot a lookup observed.
- `DiagnosticExplainLookup` reports whether a code has a detailed page.
- Discarded status calls in these files are best-effort cleanup on a path
  that already failed: `scaffold-close` of a rejected Windows directory handle
  and `write-guarded` of the event-stream failure notice, whose command
  already exits 1.
