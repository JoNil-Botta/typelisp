;; A value allocated through in-arena inside with-arena is read before the region ends.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [n : i64
      (in-arena
        s
        (with-arena
          r
          (let
            [t (in-arena s (string.int->string 123456789))]
            (string.string-length (& t)))))]
    (+ n 33)))