;; #10928: with-arena inside (in-arena s ...) does not rewind s or free values from nested (in-arena s ...).
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (in-arena s (with-arena r (in-arena s (string.int->string 123456789))))]
    [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (and
      (string.eq (& t) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      (string.string-length (& t)))))