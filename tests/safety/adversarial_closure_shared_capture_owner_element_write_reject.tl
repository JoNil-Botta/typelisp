;; An element of a shared-captured array is written before the closure is called.
(define (main) : i64
  (let
    [values : (Array i64 1) (array 42)]
    [sh : (& values (Array i64 1)) (& values)]
    [rd : (-> i64)
      (lambda () : i64
        (array-ref sh 0))]
    (set! (array-ref values 0) 7)
    (rd)))