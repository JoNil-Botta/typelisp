;; #10326: exclusive accesses through `x.slot` in a loop after the last use
;; of a shared borrow of `*x`, and a shared read redeclared each iteration.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (gm [p : (&mut a i64)] [v : i64]) : i64
  (set! (deref p) v)
  v)

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [first (& (deref x))]
    [i : i64 (deref first.slot)]
    (while (< i 3)
      (let
        [shared (& (deref x))]
        [seen (deref shared.slot)]
        (set! (deref x.slot) (+ seen 10))
        (let
          [inner (&mut (deref x.slot))]
          (set! (deref inner) (+ (deref inner) 1)))
        (set!
          i
          (+
            i
            (- (gm (&mut (deref x.slot)) (+ (deref x.slot) 3)) (deref x.slot)))))
      (set! i (+ i 1)))
    (deref x.slot)))

(define (wrap [p : (&mut r i64)]) : i64
  (let
    [h : (Holder r) (Holder p)]
    (exercise (&mut h))))

(define (main) : i64
  (let
    [value : i64 0]
    (wrap (&mut value))))