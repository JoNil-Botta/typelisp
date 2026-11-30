;; Rows zipped before a range that reports Done after one step: the second
;; row is never taken and its state drains it whole: 1234.
(import stdlib.iterator)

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
    [x (iterator.range 0 1)]
    (for [t row]
      (cleanup-token t)))
  (if (= cleaned 1234)
    42
    1))