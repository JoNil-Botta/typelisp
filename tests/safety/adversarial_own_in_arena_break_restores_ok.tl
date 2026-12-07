;; break out of in-arena restores the enclosing allocation target.
(extern (tl_arena_poison_enable) : unit)

(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a (arena.make)]
    [i : i64 0]
    (while (< i 1)
      (in-arena a (set! i 1) (break)))
    (let
      [t : String (string.int->string 123456789)]
      (arena.destroy-safe! a)
      (let
        [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
        (if (string.eq (& t) "123456789")
          42
          7)))))