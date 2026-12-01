;; #10326: storing through `x.slot` writes a path `shared` still borrows.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [shared (& (deref x))]
    (set! (deref x.slot) 7)
    (deref shared.slot)))

(define (main) : i64
  0)