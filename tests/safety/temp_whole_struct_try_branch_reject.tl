;; #10717: moving a part out of a temporary whole-only struct before a try
;; exit still rejects with E0211.
(define (free-cell [cell : (Box i64)]) : unit
  unit)

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(defenum FlagRes
  (Ok i64)
  (Err i64))

(define (mk) : Res
  (Res (box 1)))

(define (check-flag [flag : bool]) : FlagRes
  (if flag
    (Err 1)
    (Ok 0)))

(define (probe [flag : bool]) : FlagRes
  (let
    [a (mk).cell]
    (free-cell a)
    (let
      [v (try (check-flag flag))]
      (Ok v))))

(define (main) : i64
  0)