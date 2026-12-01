;; An owned array zipped before an equal-length range: 12.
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
    [x (iterator.range 0 2)]
    (cleanup-token t))
  cleaned)