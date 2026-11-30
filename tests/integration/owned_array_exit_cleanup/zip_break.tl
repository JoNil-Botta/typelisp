;; `break` from a zip drains both arrays, the later one first: 14 then 56,
;; then 23: 145623.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [t (array (Token 1) (Token 2) (Token 3))]
    [u (array (Token 4) (Token 5) (Token 6))]
    (cleanup-token t)
    (cleanup-token u)
    (break))
  (if (= cleaned 145623)
    42
    1))