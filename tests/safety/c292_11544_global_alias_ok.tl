;; #11544: an atomic arena is never rewound by `with-escape`, so a worker's one
;; keeps what the spawner allocates through an alias in a global.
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

(define g : arena.Arena
  (arena.make))

(define (stash [a : arena.Arena]) : unit
  ;; unsafe: intentionally aliases the atomic arena in a global for #11544 (#11558).
  (set!
    g
    (unsafe
      (arena.from-raw-handle (arena.raw-handle a)))))

(define (use-g) : i64
  (alloc-check g))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [o (arena.make-atomic)]
      (stash o)
      (match (ti.spawn
        (lambda () : i64
          (slow-rewind o)))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [r (use-g)]
            [_ (ti.join w)]
            r)]))))