;; A with-scratch body may store an in-arena value of another arena; the scratch end does not touch it.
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
    [t (in-arena s (string.append "in" "it"))]
    (with-scratch (set! t (in-arena s (string.int->string 123456789))) 0)
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))