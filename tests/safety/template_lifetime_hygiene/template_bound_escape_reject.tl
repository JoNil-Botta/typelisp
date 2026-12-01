;; A lifetime the template binds itself stays tied to the template's local, so
;; the borrow still cannot escape the expansion (#9722).
(import lm)

(define (main) : i64
  (deref (lm.escape-local 42)))