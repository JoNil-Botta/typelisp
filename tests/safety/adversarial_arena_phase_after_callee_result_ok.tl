;; A callee result allocated before a phase survives that phase's rewind.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (fill [o : (& (arena.Arena r))]) : (in r String)
  (in-arena o (string.int->string 123456789)))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (fill (& s))]
    [p (arena.phase s)]
    [x (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (arena.rewind-safe! p)
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))