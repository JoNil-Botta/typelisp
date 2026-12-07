;; Repeated with-escape across arena segment growth keeps earlier values of that arena.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.iterator)

(extern (tl_arena_poison_enable) : unit)

(define (churn [n : i64]) : i64
  (let
    [acc : i64 0]
    (for [i (iterator.range 0 n)]
      (set!
        acc
        (+
          acc
          (string.string-length
            (string.append
              "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"
              (string.int->string i))))))
    acc))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (in-arena s (string.int->string 123456789))]
    [n (with-escape s (churn 200000))]
    [m (with-escape s (churn 200000))]
    (in-arena s (churn 1000))
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))