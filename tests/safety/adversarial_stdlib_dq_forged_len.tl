;; #7063 adversarial stdlib: a deque with a forged len past capacity traps on push.
(import stdlib.queue)
(import (queue.deque i64) as dq)

(define (main) : i64
  (let
    [q : dq.Deque (dq.new)]
    (dq.push-back! q 1)
    (set! q.len 1000)
    (dq.push-back! q 2)
    42))