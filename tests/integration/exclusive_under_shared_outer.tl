;; #10326: exclusive accesses through `x.h.slot` after the last use of a
;; shared borrow of `*x`.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(defstruct Outer
  (:lifetimes a r)
  (h (&mut a (Holder r))))

(define (exercise [x : (&mut a (Outer b r))]) : i64
  (let
    [shared (& (deref x))]
    [seen (deref shared.h.slot)]
    (set! (deref x.h.slot) (+ seen 40))
    (let
      [inner (&mut (deref x.h.slot))]
      (set! (deref inner) (+ (deref inner) 2)))
    (deref x.h.slot)))

(define (exercise2 [h : (&mut a (Holder r))]) : i64
  (let
    [o (Outer h)]
    (exercise (&mut o))))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise2 (&mut h))))

(define (main) : i64
  (let
    [value : i64 0]
    (wrap (&mut value))))