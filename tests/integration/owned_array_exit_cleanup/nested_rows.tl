;; Breaking after the first row drains the unvisited rows whole, in index
;; order: 123456.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [row
    (array
      (array (Token 1) (Token 2))
      (array (Token 3) (Token 4))
      (array (Token 5) (Token 6)))]
    (for [t row]
      (cleanup-token t))
    (break))
  (if (= cleaned 123456)
    42
    1))