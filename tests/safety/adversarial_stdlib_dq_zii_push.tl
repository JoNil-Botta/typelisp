;; #7063 adversarial stdlib: a zero-initialised deque grows on push-back and push-front.
(import stdlib.queue)
(import (queue.deque i64) as dq)

(define (main) : i64
  (let
    [qs : (Array dq.Deque 1) (make-array dq.Deque 1)]
    (dq.push-back-ref! (&mut (array-ref qs 0)) 42)
    (dq.push-front-ref! (&mut (array-ref qs 0)) 1)
    (dq.get (& (array-ref qs 0)) 1 0)))