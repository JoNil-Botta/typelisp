;; A bare Arena field is not a destroyable owner place.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes owner)
  (arena (arena.Arena owner)))

(defstruct BareHolder
  (arena arena.Arena))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [h (BareHolder (arena.make))]
    [t : String (in-arena h.arena (string.int->string 123456789))]
    (arena.destroy-safe! h.arena)
    (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))