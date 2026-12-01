;; #10326: an owned outer holder: a store through `o.h.slot` writes a path
;; `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Outer
  (:lifetimes a r)
  (h (&mut a (Holder r))))

(define (exercise [o : (Outer b r)]) : i64
  (let
    [shared (& o)]
    (set! (deref o.h.slot) 7)
    (deref shared.h.slot)))

(define (main) : i64
  0)