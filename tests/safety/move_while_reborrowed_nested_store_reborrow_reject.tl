;; #10291: storing a `(&mut a (&mut b i64))` through `out` reborrows the outer
;; referent exclusively while `inner` reborrows the inner one.
(define (exercise
  [x : (&mut a (&mut b i64))]
  [out : (&mut (&mut a (&mut b i64)))]) : i64
  (let
    [inner (&mut (deref (deref x)))]
    (set! (deref out) x)
    (deref inner)))

(define (main) : i64
  0)