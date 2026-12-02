;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A struct without cleanup cannot hold a tuple holding an owner.
(defstruct Holder
  (item (Tuple Token i64)))

(define (main) : i64
  (let
    [h (Holder (tuple (Token 1) 2))]
    0)
  cleaned)