;; #11194: imported module using an import alias `clock` alongside local `let`
;; shadowing of the same name.
(module imported_module_alias_not_shadowed_by_entry_dep)

(import stdlib.time as clock)

(defstruct LocalClock
  (monotonic-ms i64))

(define (monotonic-ok?) : bool
  (match (clock.monotonic-ms)
    [(clock.OkTimeMs ms) (>= ms 0)]
    [(clock.ErrTimeMs _) false]))

(define (local-let-shadow) : i64
  (let
    [clock : LocalClock (LocalClock 20)]
    clock.monotonic-ms))