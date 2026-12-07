;; A with-escape body may read an in-arena value of its scratch arena before the rewind.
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
    [n : i64
      (with-escape
        s
        (let
          [x (in-arena s (string.int->string 123456789))]
          (string.string-length (& x))))]
    (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))
    (+ n 33)))