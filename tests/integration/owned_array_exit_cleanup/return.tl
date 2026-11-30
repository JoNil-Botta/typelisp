;; `return` from the body drains the unvisited items 2 and 3: 123.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (run) : i64
  (for [t (array (Token 1) (Token 2) (Token 3))]
    (cleanup-token t)
    (when (= cleaned 1) (return 7)))
  9)

(define (main) : i64
  (if (= (run) 7)
    cleaned
    0))