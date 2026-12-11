;: A one-expression body whose only non-scalar form is a scoped arena: the
;: boxed value allocated in it escapes the arena.
(define (leak [n : i64]) : (Box i64)
  (with-arena phase (box n)))

(define (main) : i64
  (deref (leak 42)))