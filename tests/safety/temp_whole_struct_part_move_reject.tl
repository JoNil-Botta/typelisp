;; #10717: moving a part out of a temporary whole-only struct skips its
;; cleanup hook.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(define (free-cell [cell : (Box i64)]) : unit
  (record (deref cell)))

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk) : Res
  (Res (box 1)))

(define (main) : i64
  (let
    [a (mk).cell]
    (free-cell a))
  cleaned)