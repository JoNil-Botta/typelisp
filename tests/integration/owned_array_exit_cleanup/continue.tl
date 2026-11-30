;; `continue` stays in the loop: every item is visited and cleaned once: 123.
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
    (let
      [digit : i64 t.digit]
      (cleanup-token t)
      (when (= digit 2) (continue))))
  cleaned)