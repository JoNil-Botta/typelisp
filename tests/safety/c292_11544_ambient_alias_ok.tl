;; #11544: an atomic arena is never rewound by `with-escape`, so a worker's one
;; keeps what the spawner allocates inside an `in-arena` of an alias.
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

(define (put [d : (&mut arena.Arena)] [s : arena.Arena]) : unit
  ;; unsafe: intentionally aliases the atomic arena for #11544 (#11558).
  (set!
    (deref d)
    (unsafe
      (arena.from-raw-handle (arena.raw-handle s)))))

(define (mk) : arena.Arena
  (arena.make))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [o (arena.make-atomic)]
      [d (mk)]
      (put (&mut d) o)
      (in-arena
        d
        (match (ti.spawn
          (lambda () : i64
            (slow-rewind o)))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk w)
            (let
              [_ (time.sleep-ms 20)]
              [t (string.append "main" "-alloc")]
              [_ (time.sleep-ms 80)]
              [_ (ti.join w)]
              (if (string.eq t "main-alloc")
                42
                102))])))))