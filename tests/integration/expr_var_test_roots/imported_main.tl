;; #7920: an imported module uses its own macro whose literal expr-var names
;; name its helpers; the test harness keeps them.
(import stdlib.io)
(import lib)

(test
  lib-answer-works
  (if (= (lib.answer) 42)
    unit
    (io.panic "lib mismatch")))

(define (main) : i64
  (lib.answer))