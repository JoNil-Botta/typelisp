;; #11467: a worker's `with-escape` on a captured atomic arena keeps it: meanwhile
;; the spawner allocates in the arena.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (rewind-it [a : arena.Arena]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [owner (arena.make-atomic)]
      (match (ti.spawn
        (lambda () : i64
          (with-escape
            owner
            (let
              [_ (time.sleep-ms 60)]
              (string.string-length (string.append "a" "b"))))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [_ (time.sleep-ms 20)]
            [t2 (in-arena owner (string.append "main" "-alloc"))]
            (let
              [j (ti.join-value-or (ti.join w) -1)]
              (if (and (= j 2) (string.eq t2 "main-alloc"))
                42
                102)))]))))