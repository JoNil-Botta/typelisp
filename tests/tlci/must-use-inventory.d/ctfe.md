## CTFE (#7591)

Mark 25 declarations in `src/compiler_ctfe.tl`. The name inventory lives in
`compiler-ctfe-check-must-use-inventory!` in
[`src/compiler_ctfe_tests.tl`](../../../src/compiler_ctfe_tests.tl). The CTFE
self-test parses the production source and requires an explicit mark or
exclude decision for every handwritten enum. It checks each decision and
rejects missing or duplicate declarations and unlisted marked structs.

| Role | Count | Rationale |
| --- | ---: | --- |
| Evaluation | 3 | Preserve diagnostics and carry forward the value, syntax pools or remaining fuel where applicable. |
| Quote and construction | 16 | Preserve the first construction diagnostic and any syntax or fuel carried by success. `CtfeBuilt` carries authored errors across both the interpreted evaluator and native callbacks. |
| Reflection lookup | 3 | Preserve lookup failures, including invalid indices. |
| Argument validation | 3 | Preserve validation diagnostics and carry forward remaining fuel. |

`ResultCtfeQuoteArms` and `ResultCtfeQuoteArmsBuild` were removed in
`09290b21f`. Pattern quotation adds three live carriers, and evaluation,
construction and argument validation add four more since the issue's
20-declaration census.

Exclude `CtfePatternMatch` because both outcomes describe a normal match
attempt. Exclude the observation enums `CtfeMaybeSyntaxPools`,
`CtfeMaybeLayoutInfo`, `CtfeMaybeFieldName`, `CtfeMaybeReflectInfo`,
`CtfeMaybeValue`, `CtfeMaybeModuleValueType`, `CtfeMaybeNamed`,
`CtfeMaybeNameId`, `CtfeMaybeLifetimeSyntaxName` and
`CtfeResolvedModuleValue` because they report presence or shape.
`CtfeLayoutField`, `CtfeLayoutInfo`, `CtfeReflectField`, `CtfeReflectVariant`,
`CtfeReflectInfo` and `CtfeReflectCleanup` describe layout or reflection
metadata. `CompilerCtfeValue` and `CtfeSyntaxLeaf` represent values and syntax
kinds. The `result_ctfe_i64_arg` family is generated.
