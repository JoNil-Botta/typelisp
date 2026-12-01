;; #10300: a shared reborrow of the holder after the last use of an exclusive
;; reborrow of its inner referent.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (peek [h : (& a (Holder r))]) : i64
  (deref h.slot))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [inner (&mut (deref x.slot))]
    (set! (deref inner) 41)
    (let
      [shared (& (deref x))]
      (+ (peek x) (- (deref shared.slot) 41) 1))))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 40]
    (wrap (&mut value))))