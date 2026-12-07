;; `true` and `false` payload literals together cover a bool payload.
(defenum E
  (V bool)
  (W))

(define (f [e : E]) : i64
  (match e
    [(V true) 1]
    [(V false) 2]
    [W 0]))

(define (main) : i64
  (+ (f (V true)) (f (V false))))