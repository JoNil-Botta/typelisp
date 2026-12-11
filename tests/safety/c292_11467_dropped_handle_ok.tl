;; #11467: a worker's `with-escape` on a captured atomic arena keeps it: meanwhile
;; the spawner allocates in the arena after dropping the handle.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [owner (arena.make-atomic)]
      [k : i64
        (match (ti.spawn
          (lambda () : i64
            (with-escape
              owner
              (let
                [_ (time.sleep-ms 60)]
                (string.string-length (string.append "a" "b"))))))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk w) 0])]
      [_ (time.sleep-ms 20)]
      [t2 (in-arena owner (string.append "main" "-alloc"))]
      (let
        [_ (time.sleep-ms 80)]
        (if (and (= k 0) (string.eq t2 "main-alloc"))
          42
          102)))))