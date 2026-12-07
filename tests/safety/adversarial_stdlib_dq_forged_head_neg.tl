;; #7063 adversarial stdlib: a deque with a forged negative head traps on get.
(import stdlib.queue)
(import (queue.deque i64) as dq)

(define (main) : i64
  (let
    [q : dq.Deque (dq.new)]
    (dq.push-back! q 1)
    (set! q.head -9223372036854775807)
    (dq.get (& q) 0 42)))