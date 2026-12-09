;; #10923: with-escape on the active in-arena target clones out safely without rewinding the result.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s : arena.Arena (arena.make)]
    [t : String (in-arena s (with-escape s (string.int->string 123456789)))]
    [u : String (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    [w : String (in-arena s (string.append "abcdefghijklmnop" "qrstuvwxyz"))]
    (if (and
      (string.eq (& t) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ")
      (string.eq (& w) "abcdefghijklmnopqrstuvwxyz"))
      42
      (string.string-length (& t)))))