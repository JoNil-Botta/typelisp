;; #10928: Box, Vec, and borrowed ref from nested (in-arena s ...) survive enclosing with-arena inside (in-arena s ...).
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [v (in-arena s (svec.new))]
    [b
      (in-arena
        s
        (with-arena
          r
          (in-arena
            s
            (svec.push-ref! (&mut v) (string.int->string 123456789))
            (box (string.append "box:" "value")))))]
    [u (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    [view : (& s str) (& (deref b))]
    (if (and
      (string.eq view "box:value")
      (string.eq (& (svec.get (& v) 0 "miss")) "123456789")
      (string.eq (& u) "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
      42
      1)))