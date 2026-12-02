;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A binder of a matched temporary tuple owns its slot: `y` is never discharged.
(define (main) : i64
  (match (tuple (Token 1) (Token 2))
    [(tuple x y) (cleanup-token x)])
  cleaned)