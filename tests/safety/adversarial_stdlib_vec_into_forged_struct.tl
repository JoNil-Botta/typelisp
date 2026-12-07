;; #7063 adversarial stdlib: a forged IntoIter len/index yields Done instead of reading spare slots.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 1)
    (let
      [it (ivec.into-iterator v)]
      (set! it.len 1000)
      (set! it.index 3)
      (match (ivec.into-next (&mut it))
        [(ivec.IntoNext.Item x) x]
        [(ivec.IntoNext.Done) 42]))))