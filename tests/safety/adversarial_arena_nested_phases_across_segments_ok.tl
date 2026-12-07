;; Nested phases across segment growth rewind in order and keep values older than the inner phase.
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
    [p1 (arena.phase s)]
    [a (in-arena s (churn 100000))]
    [t (in-arena s (string.int->string 123456789))]
    [p2 (arena.phase s)]
    [b (in-arena s (churn 200000))]
    (arena.rewind-safe! p2)
    (in-arena s (churn 200000))
    (let
      [k
        (if (string.eq (& t) "123456789")
          42
          (string.string-length (& t)))]
      (arena.rewind-safe! p1)
      k)))