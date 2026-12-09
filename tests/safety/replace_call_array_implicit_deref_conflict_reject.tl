;; #9051: implicit-deref replace! through a &mut-returning call still rejects
;; an overlapping live shared borrow of the array.
(define (locate [value : (&mut value (Array i64 2))]) : (&mut
    value
    (Array i64 2))
  value)

(define (main) : i64
  (let
    [value : (Array i64 2) (array 41 9)]
    [r (& (array-ref value 0))]
    [old (replace! (array-ref (locate (&mut value)) 0) 42)]
    (+ old (deref r))))