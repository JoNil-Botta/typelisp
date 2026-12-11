;; #11467: a worker's `with-escape` on a captured atomic arena keeps it: meanwhile
;; a second worker allocates in the arena.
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
            [n : i64
              (match (ti.spawn
                (lambda () : i64
                  (let
                    [_ (time.sleep-ms 20)]
                    [t (in-arena owner (string.append "main" "-alloc"))]
                    [_ (time.sleep-ms 80)]
                    [n : i64
                      (if (string.eq t "main-alloc")
                        10
                        100)]
                    n)))
                [(ti.I64SpawnErr _) 0]
                [(ti.I64SpawnOk w2) (ti.join-value-or (ti.join w2) -1)])]
            (if (= (+ n (ti.join-value-or (ti.join w) -1)) 12)
              42
              102))]))))