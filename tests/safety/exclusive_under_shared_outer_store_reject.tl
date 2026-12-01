;; #10326: the path to the referent behind `x.h.slot` runs through the
;; holder `x.h` reaches, and through `*x`, which `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Outer
  (:lifetimes a r)
  (h (&mut a (Holder r))))

(define (exercise [x : (&mut a (Outer b r))]) : i64
  (let
    [shared (& (deref x))]
    (set! (deref x.h.slot) 7)
    (deref shared.h.slot)))

(define (main) : i64
  0)