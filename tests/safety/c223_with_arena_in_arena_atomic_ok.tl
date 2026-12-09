;; #10928: with-arena inside (in-arena atomic_s ...) does not rewind the shared atomic arena.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make-atomic)]
    [t0 (in-arena s (string.int->string 123456789))]
    (match (ti.spawn
      (lambda () : i64
        (if (string.eq (& t0) "123456789")
          9
          0)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t1
            (in-arena
              s
              (with-arena r (in-arena s (string.append "atom:" "ok"))))]
          [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
          (match (ti.join w)
            [(ti.I64JoinOk n)
              (if (and
                (= n 9)
                (string.eq (& t1) "atom:ok")
                (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
                42
                2)]
            [_ 3]))])))