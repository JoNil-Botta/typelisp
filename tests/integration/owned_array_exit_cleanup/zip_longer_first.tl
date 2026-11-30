;; Zip stops when the shorter second array runs out; the first array keeps
;; its third item, which its state cleans at the loop end: 14253.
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
    [u (array (Token 4) (Token 5))]
    (cleanup-token t)
    (cleanup-token u))
  (if (= cleaned 14253)
    42
    1))