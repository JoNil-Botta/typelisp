;; The replaced row is consumed, the new row is cleaned, then `break` with
;; no unvisited row: 12.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (main) : i64
  (for [row (array (array (Token 1)))]
    (for [old (replace! row (array (Token 2)))]
      (cleanup-token old))
    (for [t row]
      (cleanup-token t))
    (break))
  cleaned)