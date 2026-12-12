(import decoy)
(import loop)

(define (main) : i64
  (if (= (decoy.lane 1) 77)
    (loop.run)
    2))