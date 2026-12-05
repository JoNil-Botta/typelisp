;; #10705: a tuple pattern that takes every part of a whole-only struct.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(defstruct Token
  (:cleanup cleanup-token)
  (digit i64 (:cleanup record)))

(define (free-cell [cell : (Box i64)]) : unit
  (record (deref cell)))

;; `free-cell` does more than forward, so `Res` is discharged only whole
;; (SPEC 4.7.1), and its one field can move out.
(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (main) : i64
  (let
    [tp (tuple (Res (box 1)) (Token 2))]
    (match tp
      [(tuple (Res cell) u)
        (free-cell cell)
        (cleanup-token u)]))
  cleaned)