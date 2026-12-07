;; #7063 adversarial stdlib: a hand-built vector Iter with a forged len traps on the first spare slot.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 1)
    (let
      [it : (ivec.Iter v) (ivec.Iter (& v.slots) 1000 0)]
      [s : i64 0]
      (while true
        (match (ivec.next (&mut it))
          [(ivec.IterNext.Item x) (set! s (+ s (deref x)))]
          [(ivec.IterNext.Done) (break)]))
      s)))