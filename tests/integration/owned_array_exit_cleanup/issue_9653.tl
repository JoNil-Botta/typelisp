;; #9653: `break` leaves `Token 10` unvisited; the loop state cleans it.
(define cleaned : i64
  0)

(define (record [value : i64]) : unit
  (set! cleaned (+ cleaned value)))

(defstruct Token
  (:cleanup cleanup-token)
  (value i64 (:cleanup record)))

(define (main) : i64
  (for [token : Token (array (Token 1) (Token 10))]
    (cleanup-token token)
    (break))
  cleaned)