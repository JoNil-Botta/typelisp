;; #11544: an atomic arena is never rewound by `with-escape`, so a worker's one
;; keeps what the caller of the function that made the arena allocates.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import stdlib.time)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)

(define (slow-rewind [a : arena.Arena]) : i64
  (with-escape
    a
    (let
      [_ (time.sleep-ms 60)]
      2)))

(define (alloc-check [a : arena.Arena]) : i64
  (let
    [_ (time.sleep-ms 20)]
    [t (in-arena a (string.append "main" "-alloc"))]
    [_ (time.sleep-ms 80)]
    (if (string.eq t "main-alloc")
      42
      102)))

(define (f) : arena.Arena
  (let
    [o (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (slow-rewind o)))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])
    o))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (alloc-check (f))))