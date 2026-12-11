## Compiler loader (#7457)

Mark all 30 `Result*` carriers in `src/compiler_load.tl`: module loading,
import and include resolution, verified embedded-stdlib parsing, package entry,
`.tli` hydration and dependency imports, the dependency catalog, surface
summaries, and package manifest, settings, target, link and dependency parsing.
Each carries a load diagnostic or a manifest error, so a discard would load an
incomplete program. Every consumer already matches, binds, returns or passes
its value, so no call site changes, and error precedence and exit codes are
unchanged.
`compiler-load-check-must-use-inventory!` in
[`src/compiler_object_must_use_tests.tl`](../../../src/compiler_object_must_use_tests.tl)
holds these decisions.

Exclude `CompilerLoadSurfaceMacroResultKind`, which classifies a macro's
result shape.

Replacing a dependency-catalog mapping for a changed artifact releases the old
mapping first. A failed release is secondary cleanup and never replaces the
load's own diagnostic: the registry keeps the first such error and
`compiler-load-session-state-dependency-catalog-release!` reports it once,
ahead of any later release failure.
