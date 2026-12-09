;; #10946: rounding a set capacity above 2^62 aborts on size overflow instead of looping.
(import stdlib.set)
(import (set.set i64) as iset)

(define (main) : i64
  (let
    [s : iset.Set (iset.with-capacity (+ (shl 1 62) 1))]
    (iset.len (& s))))