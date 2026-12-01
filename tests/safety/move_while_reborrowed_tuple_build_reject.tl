;; #10291: building a tuple moves the parameter into it next to the live
;; reborrow of its referent.
(define (exercise [x : (&mut r i64)]) : (Tuple (&mut r i64) (&mut r i64))
  (let
    [inner (&mut (deref x))]
    (tuple x inner)))

(define (main) : i64
  0)