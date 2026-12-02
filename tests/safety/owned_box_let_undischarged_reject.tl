;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A box holding an owner is itself an owner: its `let` must discharge it.
(define (main) : i64
  (let
    [boxed (box (Token 1))]
    0))