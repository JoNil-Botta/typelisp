;; #7063 adversarial stdlib: a zero-capacity deque with a forged len traps on the modulo.
(import stdlib.queue)
(import (queue.deque i64) as dq)

(define (main) : i64
  (let
    [qs : (Array dq.Deque 1) (make-array dq.Deque 1)]
    (set! (array-ref qs 0).len 3)
    (dq.get (& (array-ref qs 0)) 1 42)))