;; #10326: reborrowing the referent behind `x.slot` exclusively needs unique
;; access to `*x`, which `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [shared (& (deref x))]
    [inner (&mut (deref x.slot))]
    (set! (deref inner) 7)
    (deref shared.slot)))

(define (main) : i64
  0)