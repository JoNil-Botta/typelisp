## Frontend target config (#7363)

Mark 1 declaration. It carries an `Err` string, so a discard loses an
invalid target string report.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_target_cfg_core` | 1 | `ResultCompilerTargetCfg` | Preserve invalid `--target` errors. |

Exclusions:

- `CompilerTargetCfg` is a target value and `CompilerTargetCfgConflict`
  classifies alias conflicts, with `None` as an ordinary outcome.

`tests/tlci/target-cfg-must-use.cases` checks a discarded and a handled
target-config result through source imports.
