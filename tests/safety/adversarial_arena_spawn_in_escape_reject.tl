;; A thread spawned inside with-escape would keep its closure storage in the scratch arena.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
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
    [k : String (string.int->string 123456789)]
    [w0
      (with-escape
        s
        (thread.spawn-string
          (lambda () : String
            (begin
              (churn 100000)
              k))))]
    (with-escape s (churn 1000))
    (match w0
      [(ThreadStringSpawnErr _) 1]
      [(ThreadStringSpawnOk w)
        (match (thread.join-string w)
          [(ThreadStringJoinOk t)
            (if (string.eq (& t) "123456789")
              42
              (string.string-length (& t)))]
          [(ThreadStringJoinErr _) 2])])))