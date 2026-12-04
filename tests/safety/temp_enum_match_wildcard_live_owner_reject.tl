;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defenum Two
  (:cleanup cleanup-two)
  (L Token (:owned))
  (R Token (:owned))
  (N))

(define (main) : i64
  (match (Two.R (Token 2))
    [(Two.L x) (cleanup-token x)]
    [_ unit])
  cleaned)