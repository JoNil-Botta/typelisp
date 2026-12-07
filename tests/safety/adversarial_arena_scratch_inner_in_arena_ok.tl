;; with-scratch does not rewind an outer arena allocated into from inside its body.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t : (in s String)
      (in-arena s (with-scratch (in-arena s (string.int->string 123456789))))]
    [u : (in s String)
      (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))