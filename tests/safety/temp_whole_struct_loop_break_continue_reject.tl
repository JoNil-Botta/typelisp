;; #10717: moving a part out of a temporary whole-only struct inside a loop
;; with break/continue still rejects with E0211.
(define (free-cell [cell : (Box i64)]) : unit
  unit)

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk) : Res
  (Res (box 1)))

(define (probe [n : i64]) : i64
  (let
    [i : i64 0]
    (while (< i n)
      (set! i (+ i 1))
      (let
        [a (mk).cell]
        (free-cell a))
      (if (= i 1)
        (continue)
        (break)))
    i))

(define (main) : i64
  (probe 3))