;; A with-escape result allocated through in-arena on the scratch arena is cloned out before the rewind.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t : String (with-escape s (in-arena s (string.int->string 123456789)))]
    (let
      [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
      [u2 (with-escape s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
      (if (string.eq (& t) "123456789")
        42
        (string.string-length (& t))))))