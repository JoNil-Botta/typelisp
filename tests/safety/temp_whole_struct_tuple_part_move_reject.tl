;; #10717: moving a part out of a whole-only struct inside a temporary Tuple
;; skips its cleanup hook.
(define (free-cell [cell : (Box i64)]) : unit
  unit)

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk-tup) : (Tuple Res i64)
  (tuple (Res (box 1)) 0))

(define (main) : i64
  (let
    [a (tuple-ref (mk-tup) 0).cell]
    (free-cell a))
  0)