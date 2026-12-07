;; Literal payload arms fall through, in order, to a binding arm.
(defenum E
  (V i64 i64)
  (W))

(define (f [e : E]) : i64
  (match e
    [(V 0 b) b]
    [(V a 0) a]
    [(V a b) (+ a b)]
    [W 0]))

(define (main) : i64
  (+ (+ (f (V 0 2)) (f (V 3 0))) (f (V 2 2))))