;; A with-escape body may store an in-arena value of a different arena.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes owner)
  (arena (arena.Arena owner)))

(defstruct Named
  (:lifetimes owner)
  (name (in owner String)))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [o (arena.make)]
    [t (in-arena s (string.append "in" "it"))]
    (with-escape
      o
      (begin
        (set! t (in-arena s (string.int->string 123456789)))
        0))
    (with-escape o (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))