;; #10326: exclusive accesses through `x.slot` after the last use of a
;; shared borrow of `*x`.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (g3 [p : (&mut a i64)] [v : i64]) : i64
  (set! (deref p) (+ (deref p) v))
  (deref p))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [shared (& (deref x))]
    [seen (deref shared.slot)]
    (set! (deref x.slot) (- seen 39))
    (let
      [inner (&mut (deref x.slot))]
      (set! (deref inner) (+ (deref inner) 1))
      (g3 (&mut (deref x.slot)) 40))))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 40]
    (wrap (&mut value))))