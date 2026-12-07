;; A local `&mut`-capturing closure may be called repeatedly.
(define (main) : i64
  (let
    [values : (Array i64 1) (array 0)]
    [ex : (&mut values (Array i64 1)) (&mut values)]
    [bump : (-> unit)
      (lambda () : unit
        (set! (array-ref ex 0) (+ (array-ref ex 0) 21)))]
    (bump)
    (bump)
    (array-ref values 0)))