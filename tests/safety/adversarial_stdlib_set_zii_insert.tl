;; #7063 adversarial stdlib: a zero-capacity set with a negative forged len grows on insert.
(import stdlib.set)
(import (set.set i64) as iset)
(import (set.set String) as sset)

(define (main) : i64
  (let
    [ss : (Array iset.Set 1) (make-array iset.Set 1)]
    (set! (array-ref ss 0).len -1)
    (iset.insert! (array-ref ss 0) 5)
    (if (iset.contains? (& (array-ref ss 0)) 5)
      42
      1)))