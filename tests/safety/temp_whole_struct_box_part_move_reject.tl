;; #10717: moving a part out of a whole-only struct inside a temporary Box
;; skips its cleanup hook.
(define (free-cell [cell : (Box i64)]) : unit
  unit)

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk-box) : (Box Res)
  (box (Res (box 1))))

(define (main) : i64
  (let
    [a (deref (mk-box)).cell]
    (free-cell a))
  0)