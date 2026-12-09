;; #10930: arena.rewind-safe! on with-escape target inside its own body must be rejected (E0212).
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [p (arena.phase s)]
    [t : String
      (with-escape
        s
        (let
          [x (string.int->string 123456789)]
          (arena.rewind-safe! p)
          (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")
          x))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))