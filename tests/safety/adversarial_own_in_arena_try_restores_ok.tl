;; try out of in-arena restores the enclosing allocation target.
(extern (tl_arena_poison_enable) : unit)

(import stdlib.arena)
(import stdlib.string)

(defenum Res
  (OkR i64)
  (ErrR i64))

(define (bad) : Res
  (ErrR 1))

(define (f [a : (& arena.Arena)]) : Res
  (in-arena (deref a) (OkR (try (bad)))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a (arena.make)]
    (f (& a))
    (let
      [t : String (string.int->string 123456789)]
      (arena.destroy-safe! a)
      (let
        [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
        (if (string.eq (& t) "123456789")
          42
          7)))))