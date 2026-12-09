;; #10717: moving a whole-only struct out whole from a temporary Box or Tuple
;; and discharging it via its cleanup function runs its hook cleanly.
(define cleaned : i64
  0)

(define (record [digit : i64]) : unit
  (set! cleaned (+ (* 10 cleaned) digit)))

(define (free-cell [cell : (Box i64)]) : unit
  (record (deref cell)))

(defstruct Res
  (:cleanup cleanup-res)
  (cell (Box i64) (:cleanup free-cell)))

(define (mk-box) : (Box Res)
  (box (Res (box 4))))

(define (mk-tup) : (Tuple Res i64)
  (tuple (Res (box 2)) 0))

(define (main) : i64
  (let
    [r1 (deref (mk-box))]
    [r2 (tuple-ref (mk-tup) 0)]
    (cleanup-res r1)
    (cleanup-res r2))
  cleaned)