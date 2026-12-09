;; #10717: moving a part out of a temporary whole-only struct before an early
;; return still rejects with E0211.
(define (free-cell [cell : (Box i64)]) : unit
  unit)

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk) : Res
  (Res (box 1)))

(define (probe [flag : bool]) : i64
  (if flag
    (begin
      (let
        [a (mk).cell]
        (free-cell a))
      (return 1))
    0))

(define (main) : i64
  (probe true))