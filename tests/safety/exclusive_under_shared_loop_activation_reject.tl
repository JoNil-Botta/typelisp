;; #10326: a two-phase argument through `x.slot` activated in a loop whose
;; next iteration still reads `shared`.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (gm [p : (&mut a i64)] [v : i64]) : i64
  (set! (deref p) v)
  v)

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [shared (& (deref x))]
    [i : i64 0]
    [acc : i64 0]
    (while (< i 2)
      (set! acc (deref shared.slot))
      (set! acc (gm (&mut (deref x.slot)) i))
      (set! i (+ i 1)))
    acc))

(define (main) : i64
  0)