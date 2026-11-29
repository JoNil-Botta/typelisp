(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ digit cleaned)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [x (array 1)]
    [token (array (Token 10) (Token 20))]
    (cleanup-token token))
  cleaned)