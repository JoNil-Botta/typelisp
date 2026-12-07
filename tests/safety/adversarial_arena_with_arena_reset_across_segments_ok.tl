;; A with-arena inside in-arena that grows segments resets without touching earlier values.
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
    [n (in-arena s (with-arena r (churn 200000)))]
    [m (in-arena s (churn 200000))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))