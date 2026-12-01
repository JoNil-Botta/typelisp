;; #10300: `(& x)` of the `&mut` binder reborrows `*x` shared, a read of the
;; referent behind `x.slot`, which `inner` still reborrows exclusively.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (peek [h : (& a (Holder r))]) : i64
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    [shared (& x)]
    (set! (deref inner) 7)
    (peek shared)))

(define (main) : i64
  0)