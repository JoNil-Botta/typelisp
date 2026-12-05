;; #10705: a whole-only let owner emptied part by part, then given its part
;; back and cleaned whole: 1, then 3 (exit 13).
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
    [r (Res (box 1))]
    [a r.cell]
    (free-cell a)
    (set! r.cell (box 3))
    (cleanup-res r))
  cleaned)