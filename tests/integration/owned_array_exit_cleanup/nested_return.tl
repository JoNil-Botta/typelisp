;; `return` from an inner loop drains the inner state (2), then the outer
;; state (the whole second row, 3 4): 1234.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (run) : unit
  (for [row (array (array (Token 1) (Token 2)) (array (Token 3) (Token 4)))]
    (for [t row]
      (cleanup-token t)
      (when (= cleaned 1) (return unit)))))

(define (main) : i64
  (run)
  (if (= cleaned 1234)
    42
    1))