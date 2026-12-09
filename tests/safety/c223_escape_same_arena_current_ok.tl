;; #10923: with-escape on an arena.current handle aliasing the active in-arena target succeeds.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [c : arena.Arena (in-arena s (arena.current))]
    [t (in-arena s (with-escape c (string.int->string 123456789)))]
    [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (and
      (string.eq (& t) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      (string.string-length (& t)))))