;; Each cleanup appends its digit to `cleaned`, so the exit code shows which
;; elements were cleaned, in which order, and that each was cleaned once.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

;; A struct without cleanup cannot hold a box of an owner.
(defstruct Holder
  (item (Box Token)))

(define (main) : i64
  (let
    [b (box (Token 1))]
    (let
      [h (Holder b)]
      0))
  cleaned)