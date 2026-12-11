;; #11544: a worker rewinding an arena it made itself leaves the captured owner usable.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [s (arena.make-atomic)]
      (match (ti.spawn
        (lambda () : i64
          (let
            [z (arena.make)]
            (+
              (string.string-length (in-arena s (string.append "wo" "rk")))
              (with-escape z (string.string-length (string.append "a" "b")))))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [t (in-arena s (string.append "main" "-alloc"))]
            [j (ti.join-value-or (ti.join w) -1)]
            (if (string.string=? (& t) "main-alloc")
              (+ 36 j)
              102))]))))