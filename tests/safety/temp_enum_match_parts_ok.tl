;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(defenum Pair
  (:cleanup cleanup-pair)
  (Both Token (:owned) Token (:owned)))

(define (main) : i64
  (match (Pair.Both (Token 1) (Token 2))
    [(Pair.Both x y)
      (cleanup-token y)
      (cleanup-token x)])
  cleaned)