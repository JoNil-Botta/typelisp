;; Copying a closure that holds a `&mut` would create two callable aliases.
(define (main) : i64
  (let
    [values : (Array i64 1) (array 0)]
    [ex : (&mut values (Array i64 1)) (&mut values)]
    [bump : (-> unit)
      (lambda () : unit
        (set! (array-ref ex 0) (+ (array-ref ex 0) 21)))]
    [g : (-> unit) bump]
    (bump)
    (g)
    (array-ref values 0)))