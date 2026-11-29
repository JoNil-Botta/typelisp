(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [token : Token (array (Token 1) (Token 2))]
    (cleanup-token token)
    (while true
      (return cleaned)))
  cleaned)