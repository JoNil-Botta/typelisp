;; shadow_globals imported first.
(import shadow_globals)
(import shadow_extern)

(define (main) : i64
  (if (= shadow_globals.data-check 3)
    (shadow_extern.extern-value)
    1))