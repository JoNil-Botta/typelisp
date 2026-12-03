(import left as peer)
(import payload)

(define (main) : i64
  (+ (* 10 (peer.value)) (payload.total)))