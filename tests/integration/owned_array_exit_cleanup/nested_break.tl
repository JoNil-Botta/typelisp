;; An inner `break` leaves only the inner loop: each row drains its second
;; item: 1234.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [row (array (array (Token 1) (Token 2)) (array (Token 3) (Token 4)))]
    (for [t row]
      (cleanup-token t)
      (break)))
  (if (= cleaned 1234)
    42
    1))