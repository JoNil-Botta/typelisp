## Frontend parser and symbols (#7363)

Mark 81 declarations. Each carries an `Err` string, a boxed diagnostic or a
recovered/fatal diagnostic list, so a discard loses a parse or symbol
construction failure. The reader and lexer carriers in `src/read.tl` and
`src/lex.tl` and `ResultCompilerTargetCfg` have their own sections below;
together they complete #7363.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `compiler_parse_core` | 77 | every handwritten `Result*` declaration | Preserve parse errors. The `*Build` unit carriers report list construction errors. `ResultAstMaybeDecl` and `ResultAstMaybeExpr` combine absence with an error. `ResultAstProgramRecovery` carries diagnostics that callers must inspect before treating `Parsed` as success. |
| `compiler_symbols` | 4 | `ResultCompilerSymbols`, `ResultCompilerSymbolsDiagnostic`, `ResultCompilerRegistries`, `ResultCompilerRegistriesDiagnostic` | Preserve symbol and registry construction failures and their source-facing diagnostics. |

Exclusions:

- `AstSpmdResultClass` is an SPMD ABI classification and
  `AstExprSpanOracleResult` an observational verifier classification.
- `AstExprNodePoolPushResult` and `AstTypeNodePoolPushResult` are
  single-variant destructuring wrappers with no failure.
- `ParseAstInvalidateMetadata` classifies metadata forms, `ParseModuleLists`
  is parser state and `ModuleDeclIndex` is an index value.
- The `AstMaybe*`, `CompilerParseMaybe*` and `compiler_symbols`
  `Compiler*Maybe*` lookup and state enums report presence.
