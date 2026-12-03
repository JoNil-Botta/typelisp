;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (take [_t : Token]) : unit
  unit)

;; The contents moved out of a box owner carry its obligation into the
;; parameter, which must discharge it.
(define (main) : i64
  (let
    [b (box (Token 1))]
    (take (deref b)))
  cleaned)