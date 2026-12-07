;; Adversarial CTFE differential (#7063, #7863): a CTFE while loop matches the runtime loop.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< i 1000)
      (set! acc (+ acc (bit-xor i 7)))
      (set! i (+ i 1)))
    (comptime.expr-int acc)))

(define gn : i64
  1000)

(define (main) : i64
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< i gn)
      (set! acc (+ acc (bit-xor i 7)))
      (set! i (+ i 1)))
    (if (and (= acc (comptime-value)) (= acc 499500))
      42
      1)))