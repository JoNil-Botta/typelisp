;; #10705: a whole-only struct inside a boxed struct discharged part by part:
;; moving the inner struct's every part out still skips its hook.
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

(defstruct Pair
  (:cleanup cleanup-pair)
  (r Res (:owned))
  (u Token (:owned)))

(define (main) : i64
  (let
    [bx (box (Pair (Res (box 1)) (Token 2)))]
    [a (deref bx).r.cell]
    [u (deref bx).u]
    (free-cell a)
    (cleanup-token u))
  cleaned)