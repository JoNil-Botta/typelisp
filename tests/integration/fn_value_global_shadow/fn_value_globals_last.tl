;; shadow_globals imported last.
(import shadow_funs)
(import shadow_globals)

(define (main) : i64
  (if (= shadow_globals.directory 7)
    (shadow_funs.fn-value)
    1))