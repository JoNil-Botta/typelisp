;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A drained singleton row discharged by an inner drain is cleaned once.
(define (main) : i64
  (for [row (array (array (Token 1)))]
    (begin
      (for [token row]
        (cleanup-token token))
      (break)))
  cleaned)