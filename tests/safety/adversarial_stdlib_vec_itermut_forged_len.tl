;; #7063 adversarial stdlib: mutable vector iteration over a forged len traps before writing.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 1)
    (set! v.len 100)
    (let
      [it (ivec.iterator-mut (&mut v))]
      (while true
        (match (ivec.next-mut (&mut it))
          [(ivec.IterMutNext.Item x) (set! (deref x) 7)]
          [(ivec.IterMutNext.Done) (break)])))
    42))