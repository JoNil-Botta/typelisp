;; shadow_globals imported first.
(import shadow_globals)
(import shadow_funs)
(import shadow_macro)

(define (main) : i64
  (cond
    [(!= (shadow_globals.lane 1) 1000) 1]
    [(!= (shadow_funs.spmd-lane) 42) 2]
    [(!= (shadow_macro.macro-lanes) 119) 3]
    [else 42]))