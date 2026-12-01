;; #10326: a store through the `&mut` field of `**x` writes a path
;; through `*x`, which `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (&mut b (Holder r)))]) : i64
  (let
    [shared (& (deref x))]
    (set! (deref (deref x).slot) 7)
    (deref (deref shared).slot)))

(define (main) : i64
  0)