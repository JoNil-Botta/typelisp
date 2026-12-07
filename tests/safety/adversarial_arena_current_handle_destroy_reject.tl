;; A handle read with arena.current inside in-arena is not an owner and cannot be destroyed.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t : (in s String) (in-arena s (string.int->string 123456789))]
    [c : arena.Arena (in-arena s (arena.current))]
    (arena.destroy-safe! c)
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))