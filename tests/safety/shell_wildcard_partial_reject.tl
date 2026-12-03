;; Ignoring an owned payload with `_` keeps the shell obligated: moving the
;; other payload out discharges the owner only in part (#6947).
(define (record [_n : i64]) : unit
  unit)

(defstruct Token
  (:cleanup cleanup-token)
  (n i64 (:cleanup record)))

(defenum Two
  (:cleanup cleanup-two)
  (Both Token (:owned) Token (:owned)))

(define (f) : i64
  (let
    [two : Two (Two.Both (Token 1) (Token 2))]
    (match two
      [(Both first _)
        (cleanup-token first)
        0])))

(define (main) : i64
  0)