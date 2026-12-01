(import gt)

(defstruct Lim
  (value i64))

(gt.emit)

(define (main) : i64
  (read-lim (Lim 1)))