;; #10705: a whole-only struct moved out of a boxed tuple whole runs its hook:
;; 1, then 2 (exit 12).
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
    [bx (box (tuple (Res (box 1)) (Token 2)))]
    [r (tuple-ref (deref bx) 0)]
    (cleanup-res r)
    (cleanup-token (tuple-ref (deref bx) 1)))
  cleaned)