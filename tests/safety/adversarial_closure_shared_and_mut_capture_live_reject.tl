;; A `&mut` capture is taken while a `&` capture of the same owner is still called.
(define (main) : i64
  (let
    [values : (Array i64 1) (array 0)]
    [sh : (& values (Array i64 1)) (& values)]
    [rd : (-> i64)
      (lambda () : i64
        (array-ref sh 0))]
    [ex : (&mut values (Array i64 1)) (&mut values)]
    [bump : (-> unit)
      (lambda () : unit
        (set! (array-ref ex 0) 42))]
    (bump)
    (rd)))