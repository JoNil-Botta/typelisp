;; shadow_globals imported first.
(import shadow_globals)
(import shadow_funs)

(define (main) : i64
  (if (= shadow_globals.directory 7)
    (shadow_funs.fn-value)
    1))