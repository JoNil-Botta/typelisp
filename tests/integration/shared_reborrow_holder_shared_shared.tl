;; #10300: shared reborrows of the holder and of its inner referent coexist.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (peek [h : (& a (Holder r))]) : i64
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (& (deref x.slot))]
    [shared (& (deref x))]
    [outer (& x)]
    (+ (deref inner) (- (peek x) (deref shared.slot)) (- (peek outer) 38))))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 40]
    (wrap (&mut value))))