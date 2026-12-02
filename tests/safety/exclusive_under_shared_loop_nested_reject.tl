;; #10326: a store through `**x` in a loop whose next iteration still reads
;; `shared`, a borrow of `*x`.
(define (exercise [x : (&mut a (&mut b i64))]) : i64
  (let
    [shared (& (deref x))]
    [i : i64 0]
    [acc : i64 0]
    (while (< i 2)
      (set! acc (deref (deref shared)))
      (set! (deref (deref x)) i)
      (set! i (+ i 1)))
    acc))

(define (main) : i64
  0)