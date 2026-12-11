;; #11544: an atomic arena is never rewound by `with-escape`, so a worker's one
;; keeps what another thread allocates: the worker names the arena through a helper result.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import stdlib.time)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)

(define (pick [_a : arena.Arena] [b : arena.Arena]) : arena.Arena
  b)

(define (alloc-check [a : arena.Arena]) : i64
  (let
    [_ (time.sleep-ms 20)]
    [t (in-arena a (string.append "main" "-alloc"))]
    [_ (time.sleep-ms 80)]
    (if (string.eq t "main-alloc")
      42
      102)))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [o (arena.make-atomic)]
      (match (ti.spawn
        (lambda () : i64
          (let
            [k (arena.make)]
            [t : arena.Arena o]
            (with-escape
              (pick k t)
              (let
                [_ (time.sleep-ms 60)]
                2)))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [r (alloc-check o)]
            [_ (ti.join w)]
            r)]))))