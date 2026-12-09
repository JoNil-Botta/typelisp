;; #11194: an entry-module top-level `define` never shadows an imported
;; module's import alias, while same-module and local `let` shadowing still
;; work.
(import imported_module_alias_not_shadowed_by_entry_dep as dep)
(import stdlib.time as local-alias)

(defstruct SameModuleBox
  (monotonic-ms i64))

(define clock : i64
  7)
(define local-alias : SameModuleBox
  (SameModuleBox 15))

(define (main) : i64
  (unless (dep.monotonic-ok?) (return 1))
  (+ (+ clock (dep.local-let-shadow)) local-alias.monotonic-ms))