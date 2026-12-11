;; #11544: a worker may pass a tracked owner to a worker it joins.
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
          (match (ti.spawn
            (lambda () : i64
              (with-escape s (string.string-length (string.append "a" "b")))))
            [(ti.I64SpawnErr _) 1]
            [(ti.I64SpawnOk v) (ti.join-value-or (ti.join v) -1)])))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [j (ti.join-value-or (ti.join w) -1)]
            [t (in-arena s (string.append "main" "-alloc"))]
            (if (string.string=? (& t) "main-alloc")
              (+ 40 j)
              102))]))))