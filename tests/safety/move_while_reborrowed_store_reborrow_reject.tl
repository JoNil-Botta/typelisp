;; #10291: storing `x` through `out` reborrows `*x` exclusively while `inner`
;; reborrows the referent of the `&mut` it holds.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))] [out : (&mut (&mut a (Holder r)))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    (set! (deref out) x)
    (set! (deref (deref out).slot) 1)
    (deref inner)))

(define (main) : i64
  0)