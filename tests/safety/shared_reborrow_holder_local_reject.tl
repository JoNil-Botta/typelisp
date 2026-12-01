;; #10300: a shared reborrow of `*x` stored in a local reads the referent
;; behind `x.slot`, which `inner` still reborrows exclusively.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [shared (& (deref x))]
    (set! (deref inner) 7)
    (deref shared.slot)))

(define (main) : i64
  0)