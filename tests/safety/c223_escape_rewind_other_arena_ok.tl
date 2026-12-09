;; #10930 positive control: rewinding an unrelated arena inside with-escape succeeds.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [o (arena.make)]
    [p (arena.phase o)]
    [t : String
      (with-escape
        s
        (let
          [x (string.int->string 123456789)]
          (arena.rewind-safe! p)
          x))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))