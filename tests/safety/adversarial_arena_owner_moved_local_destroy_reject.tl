;; Moving the arena owner to another local and destroying it ends the values allocated through the first name.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes owner)
  (arena (arena.Arena owner)))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (in-arena s (string.int->string 123456789))]
    [s2 s]
    (arena.destroy-safe! s2)
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))