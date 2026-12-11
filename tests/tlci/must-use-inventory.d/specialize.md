## Specialization and generated-program normalization (#7592)

Mark 15 declarations in `src/compiler_specialize.tl` at `5798129062`. Each
carries a boxed diagnostic `Err` from specialization, substitution or
generated-program normalization. Its `Ok` carries a rewritten program,
declaration list, path list, substitution, argument list or generation
registry, so a discard could pass on stale or partial program state. #7592
named 28 carriers; 13 of them no longer exist (`ResultSpecExpr`,
`ResultSpecExprList`, `ResultSpecExprListBuild`, `ResultSpecLetBindingList`,
`ResultSpecLetBindingListBuild`, `ResultSpecMatchArmList`,
`ResultSpecMatchArmListBuild`, `ResultSpecEnsure`, `ResultSpecSubExprList`,
`ResultSpecSubExprListBuild`, `ResultSpecSubLetBindingListBuild`,
`ResultSpecSubMatchArmListBuild` and `ResultGenDecls`), and no new carrier has
been added. Every existing consumer already matches, binds, returns or passes
its value, so no call site changes.

The pool adapters (`compiler-specialize-program-with-pools`,
`compiler-specialize-program-with-paths-and-pools`,
`gen-normalize-program-with-pools`) bind the result, restore the previous
ambient pool selection and reinstall the interner state on both `Ok` and
`Err`, then return the result. Owner and interner mutations stay published on
`Err`; only an `Ok` program, path list or registry becomes the next pipeline
artifact.

`compiler-specialize-check-must-use-inventory!` in
[`src/compiler_specialize_must_use_tests.tl`](../../../src/compiler_specialize_must_use_tests.tl)
parses `src/compiler_specialize.tl` and requires a row for every enum and every
marked struct; it never infers a decision from a name prefix. It fails when a
listed declaration loses or gains `(:must-use)` or disappears.

| Role | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| Specialization | 7 | `ResultSpecProgram`, `ResultSpecProgramWithPaths`, `ResultSpecDecls`, `ResultSpecDeclsWithPaths`, `ResultSpecDecl`, `ResultSpecArgs`, `ResultSpecBuild` | Preserve the first diagnostic and keep declaration/path alignment; a rewritten program or instance is used only from `Ok`. |
| Substitution | 3 | `ResultSpecSubExpr`, `ResultSpecSubLetBindingList`, `ResultSpecSubMatchArmList` | Preserve value and type substitution failures, including `with-resource` rewrites. |
| Generation | 5 | `ResultGenKey`, `ResultGenDecl`, `ResultGenProgram`, `ResultGenDeclsWithPaths`, `ResultGenProgramWithPaths` | Preserve generated-key and normalization errors and the threaded `GenRegistry`. |

Exclusions:

- `SpecMaybeTemplate`, `SpecMaybeString`, `SpecMaybeId`, `SpecMaybeDecl`,
  `SpecMaybeSourceSpan` and `GenMaybeEntry` report absence and have no error
  outcome.
- `SpecTemplate`, `SpecCallTarget`, `SpecValueBinding`, `SpecTypeBinding` and
  `SpecBinderScope` are values and bindings.
- `SpecHeldFailure` is the `held` field of `SpecSubstWalk`, never a returned
  value; the walk turns a held diagnostic into its `Err` when it ends.
