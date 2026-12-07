;; The owner is written directly while a closure holding its `&mut` is still called later.
(define (main) : i64
  (let
    [values : (Array i64 1) (array 0)]
    [ex : (&mut values (Array i64 1)) (&mut values)]
    [bump : (-> unit)
      (lambda () : unit
        (set! (array-ref ex 0) 42))]
    (set! (array-ref values 0) 7)
    (bump)
    (array-ref values 0)))