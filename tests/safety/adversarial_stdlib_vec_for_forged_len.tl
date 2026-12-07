;; #7063 adversarial stdlib: for over a core vector (slots/len struct) with a forged len traps.
(import stdlib.vector)
(import (vector.vector i64) as ivec)
(import (vector.vector i64 core) as cvec)

(define (main) : i64
  (let
    [v : cvec.Vec (cvec.new)]
    [s : i64 0]
    (cvec.push! v 1)
    (set! v.len 100)
    (for [x (& v)]
      (set! s (+ s (deref x))))
    s))