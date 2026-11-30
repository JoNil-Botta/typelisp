;; Zip stops when the first array runs out; the second array cleans its
;; third item: 13245.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [t (array (Token 1) (Token 2))]
    [u (array (Token 3) (Token 4) (Token 5))]
    (cleanup-token t)
    (cleanup-token u))
  (if (= cleaned 13245)
    42
    1))