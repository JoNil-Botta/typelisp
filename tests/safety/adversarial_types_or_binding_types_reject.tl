;; Or-pattern alternatives must bind a name at the same type.
(defenum E
  (A i64)
  (B u8))

(define (f [e : E]) : i64
  (match e
    [(or (A x) (B x)) 1]))

(define (main) : i64
  (f (A 1)))