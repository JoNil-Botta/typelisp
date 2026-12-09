;; #10923: with-escape on (arena.current) aliasing the default root arena does not free its clone-out.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [seed : String (string.int->string 7)]
    [c : arena.Arena (arena.current)]
    [t : String (with-escape c (string.int->string 123456789))]
    [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (if (and
      (string.eq (& seed) "7")
      (string.eq (& t) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      (string.string-length (& t)))))