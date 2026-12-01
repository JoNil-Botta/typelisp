;; #10300: a struct holding a shared reborrow of `*x` reads the referent
;; behind `x.slot`, which `inner` still reborrows exclusively.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct View
  (:lifetimes a r)
  (holder (& a (Holder r))))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [view (View (& (deref x)))]
    (set! (deref inner) 7)
    (deref view.holder.slot)))

(define (main) : i64
  0)