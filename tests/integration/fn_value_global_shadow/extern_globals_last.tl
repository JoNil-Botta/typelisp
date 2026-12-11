;; shadow_globals imported last.
(import shadow_extern)
(import shadow_globals)

(define (main) : i64
  (if (= shadow_globals.data-check 3)
    (shadow_extern.extern-value)
    1))