;; #10929: (in-arena s ...) inside (with-escape s ...) stored to an outer binding must be rejected (E0205).
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (in-arena s (string.append "in" "it"))]
    (with-escape s (set! t (in-arena s (string.int->string 123456789))) 0)
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))