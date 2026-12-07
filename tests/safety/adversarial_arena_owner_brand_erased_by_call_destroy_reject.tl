;; An owner whose brand was erased through a bare-Arena call is no longer a destroyable owner place.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes owner)
  (arena (arena.Arena owner)))

(define (erase [o : arena.Arena]) : arena.Arena
  o)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [t (in-arena s (string.int->string 123456789))]
    [s2 : arena.Arena (erase s)]
    (arena.destroy-safe! s2)
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))