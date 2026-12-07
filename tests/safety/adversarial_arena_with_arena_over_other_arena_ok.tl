;; A with-arena over one arena does not rewind a second arena allocated into inside it.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [o (arena.make)]
    [t : (in s String)
      (in-arena o (with-arena r (in-arena s (string.int->string 123456789))))]
    [u : (in s String)
      (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))