;; Two equal-length owned arrays: 1324.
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
    [u (array (Token 3) (Token 4))]
    (cleanup-token t)
    (cleanup-token u))
  (if (= cleaned 1324)
    42
    1))