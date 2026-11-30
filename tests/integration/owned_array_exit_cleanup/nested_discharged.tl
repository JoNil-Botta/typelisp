;; The only row is visited and drained by the inner loop: 1.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [row (array (array (Token 1)))]
    (for [t row]
      (cleanup-token t))
    (break))
  cleaned)