(import left as peer)
(import initialized)

(define (main) : i64
  (+ (* 10 (peer.value)) initialized.answer))