;; Moving the arena owner into a holder field and destroying the field ends earlier allocations.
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
    [h (Holder s)]
    (arena.destroy-safe! h.arena)
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))