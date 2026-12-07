;; Rewinding an outer phase inside with-scratch does not affect the scratch clone-out.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [p (arena.phase s)]
    [t : String
      (with-scratch (arena.rewind-safe! p) (string.int->string 123456789))]
    [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))