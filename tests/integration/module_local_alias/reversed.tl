(import payload)
(import left as peer)

(define (main) : i64
  (+ (* 10 (peer.value)) (payload.total)))