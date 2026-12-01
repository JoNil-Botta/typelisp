;; #10326: reborrowing the referent behind `x.h.slot` exclusively needs
;; unique access to `*x`, which `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Outer
  (:lifetimes a r)
  (h (&mut a (Holder r))))

(define (exercise [x : (&mut a (Outer b r))]) : i64
  (let
    [shared (& (deref x))]
    [inner (&mut (deref x.h.slot))]
    (set! (deref inner) 7)
    (deref shared.h.slot)))

(define (main) : i64
  0)