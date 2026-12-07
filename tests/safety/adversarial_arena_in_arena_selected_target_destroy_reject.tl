;; An in-arena target chosen by a two-brand call keeps the chosen brand, so destroying it ends the value.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (pick [x : (& xa (arena.Arena r))] [y : (& ya (arena.Arena q))]) : (&
    xa
    (arena.Arena r))
  x)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a (arena.make)]
    [b (arena.make)]
    [t (in-arena (pick (& a) (& b)) (string.int->string 123456789))]
    (arena.destroy-safe! a)
    (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")
    (if (string.eq (& t) "123456789")
      42
      (string.string-length (& t)))))