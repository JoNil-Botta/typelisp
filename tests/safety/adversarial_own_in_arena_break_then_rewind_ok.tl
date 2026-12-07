;; After break out of in-arena, default allocations survive its rewind.
(extern (tl_arena_poison_enable) : unit)

(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    [i : i64 0]
    (while (< i 1)
      (in-arena a (set! i 1) (break)))
    (let
      [t : String (string.int->string 123456789)]
      (arena.rewind-safe! p)
      (let
        [u : String
          (in-arena a (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
        (if (string.eq (& t) "123456789")
          42
          7)))))