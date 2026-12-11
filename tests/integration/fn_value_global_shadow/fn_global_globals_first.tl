;; shadow_globals imported first.
(import shadow_globals)
(import shadow_funs)

(define (main) : i64
  (cond
    [(!= (shadow_funs.call-global) 42) 1]
    [(!= (shadow_funs.pass-global) 42) 2]
    [(!= (shadow_funs.set-global) 42) 3]
    [(!= (shadow_globals.handler 1) 1000) 4]
    [(!= (shadow_funs.slot-global) 42) 5]
    [else 42]))