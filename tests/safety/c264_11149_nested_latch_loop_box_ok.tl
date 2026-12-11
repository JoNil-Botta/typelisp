;; Regression for #11149 review finding: in an outer loop with an inner loop
;; whose header could act as the outer latch, the outer iteration's Box stays
;; live (arena poisoning on) until the inner body reads it.
(extern (tl_arena_poison_enable) : unit)

(define (f [n : i64] [m : i64]) : i64
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< i n)
      (+= i 1)
      (let
        [p : (Box i64) (box (+ i 40))]
        [j : i64 0]
        (while (< j m)
          (set! (deref p) (+ (deref p) i))
          (set! acc (+ acc (deref p)))
          (+= j 1))))
    acc))

(define (main) : i64
  (tl_arena_poison_enable)
  (f 2 2))