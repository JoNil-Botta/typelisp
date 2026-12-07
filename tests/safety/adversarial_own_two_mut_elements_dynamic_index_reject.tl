;; Two &mut element borrows with a dynamic index may alias.
(define (swap [a : (&mut i64)] [b : (&mut i64)]) : unit
  (let
    [t : i64 (deref a)]
    (set! (deref a) (deref b))
    (set! (deref b) t)))

(define (main) : i64
  (let
    [xs : (Array i64 3) (array 1 2 3)]
    [i : i64 1]
    (swap (&mut (array-ref xs i)) (&mut (array-ref xs 1)))
    (array-ref xs 1)))