;; The owner is shared-borrowed while a closure holding its `&mut` is still called later.
(define (rd [a : (& (Array i64 1))]) : i64
  (array-ref a 0))

(define (main) : i64
  (let
    [values : (Array i64 1) (array 0)]
    [ex : (&mut values (Array i64 1)) (&mut values)]
    [bump : (-> unit)
      (lambda () : unit
        (set! (array-ref ex 0) 42))]
    [k : i64 (rd (& values))]
    (bump)
    k))