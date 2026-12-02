;; #10326: the first argument's exclusive reborrow of the referent behind
;; `x.slot` is activated while the second argument still borrows `*x`.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (g3 [p : (&mut a i64)] [h : (& b (Holder r))]) : i64
  (set! (deref p) 7)
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (g3 (&mut (deref x.slot)) x))

(define (main) : i64
  0)