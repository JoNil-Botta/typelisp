(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (run) : unit
  (for [token : Token (array (Token 1) (Token 2))]
    (while true
      (break))
    (cleanup-token token)
    (continue))
  (for [last : Token (array (Token 3))]
    (cleanup-token last)
    (break)))

(define (main) : i64
  (run)
  cleaned)