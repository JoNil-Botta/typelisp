;; #11464: building a lambda inside `unsafe` does not make its later body
;; unsafe, so the lambda's read of the global is a read like any other.
(define counts : (Array i64 4)
  (array 5 0 0 0))

(define (mk) : (-> i64)
  (unsafe
    (lambda () : i64
      (array-ref counts 0))))

(define (bump [m : (&mut i64)]) : unit
  (set! (deref m) (+ ((mk)) 1)))

(define (main) : i64
  (bump (&mut (array-ref counts 0)))
  (array-ref counts 0))