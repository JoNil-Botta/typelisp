(define calls : i64
  0)

(define (release-cell [_cell : (Box i64)]) : unit
  (set! calls (+ calls 1)))

(defstruct Owner
  (:cleanup cleanup-owner)
  (cell (Box i64) (:cleanup release-cell)))

(define (boxed-owner) : (Box Owner)
  (box (Owner (box 0))))

(define (main) : i64
  (release-cell (deref (boxed-owner)).cell)
  calls)