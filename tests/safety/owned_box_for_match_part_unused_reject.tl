;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; Each drained box's contents bound by a pattern must be discharged.
(define (main) : i64
  (for [boxed (array (box (Token 1)) (box (Token 2)))]
    (match boxed
      [(box t) unit]))
  cleaned)