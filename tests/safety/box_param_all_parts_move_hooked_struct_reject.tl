;; #10705: every part moved out of a whole-only struct in a box parameter.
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

(define (take [bx : (Box Res)]) : unit
  (free-cell (deref bx).cell))

(define (main) : i64
  (take (box (Res (box 1))))
  cleaned)