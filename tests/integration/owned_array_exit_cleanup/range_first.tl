;; A range that runs out first leaves the second array item to its state: 12.
;; Each cleanup hook appends its digit, so `cleaned` records the order.
(import stdlib.iterator)

(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [x (iterator.range 0 1)]
    [t (array (Token 1) (Token 2))]
    (cleanup-token t))
  cleaned)