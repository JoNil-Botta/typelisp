;; Integer literal payload arms never cover an i64 payload.
(defenum E
  (V i64)
  (W))

(define (f [e : E]) : i64
  (match e
    [(V 0) 1]
    [(V 1) 2]
    [W 3]))

(define (main) : i64
  (f (V 5)))