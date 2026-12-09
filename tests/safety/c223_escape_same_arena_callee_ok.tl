;; #10923: callee doing with-escape on the caller's active in-arena target succeeds.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (escape-through [a : (& arena.Arena)]) : String
  (with-escape (deref a) (string.int->string 123456789)))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s : arena.Arena (arena.make)]
    [t : String (in-arena s (escape-through (& s)))]
    [u : String (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (and
      (string.eq (& t) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      (string.string-length (& t)))))