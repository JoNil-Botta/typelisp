;; shadow_globals imported last.
(import shadow_funs)
(import shadow_macro)
(import shadow_globals)

(define (main) : i64
  (cond
    [(!= (shadow_globals.lane 1) 1000) 1]
    [(!= (shadow_funs.spmd-lane) 42) 2]
    [(!= (shadow_macro.macro-lanes) 119) 3]
    [else 42]))