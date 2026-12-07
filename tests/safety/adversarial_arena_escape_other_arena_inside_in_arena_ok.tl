;; with-escape of another arena inside in-arena clones the result into the in-arena target.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t2 (arena.make)]
    [t : (in s String)
      (in-arena s (with-escape t2 (string.int->string 123456789)))]
    [u : String
      (with-escape t2 (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))