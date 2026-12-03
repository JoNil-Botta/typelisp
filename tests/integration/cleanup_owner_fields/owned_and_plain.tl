;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A cleanup struct cleans its `(:owned)` owners in reverse declaration order
;; and may hold a plain array that carries no cleanup.
(defstruct Holder
  (:cleanup cleanup-holder)
  (first Token (:owned))
  (counts (Array i64 2))
  (second Token (:owned)))

(define (main) : i64
  (let
    [h (Holder (Token 1) (array 5 6) (Token 2))]
    (cleanup-holder h))
  cleaned)