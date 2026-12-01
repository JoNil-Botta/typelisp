;; #10326: an exclusive reborrow of the referent behind `x.slot` in a loop
;; whose next iteration still reads `shared`.
(defstruct Holder
  (:lifetimes r)
  (slot (&mut r i64)))

(define (exercise [x : (&mut a (Holder r))]) : i64
  (let
    [shared (& (deref x))]
    [i : i64 0]
    [acc : i64 0]
    (while (< i 2)
      (set! acc (+ acc (deref shared.slot)))
      (let
        [inner (&mut (deref x.slot))]
        (set! (deref inner) i))
      (set! i (+ i 1)))
    acc))

(define (main) : i64
  0)