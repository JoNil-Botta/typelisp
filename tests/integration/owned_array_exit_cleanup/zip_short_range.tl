;; The range reports Done before the second item is taken from the array;
;; the array state cleans it once: 12.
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
  (for [t (array (Token 1) (Token 2))]
    [x (iterator.range 0 1)]
    (cleanup-token t))
  cleaned)