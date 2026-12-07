;; Growing a default-arena vector inside in-arena of a phased arena would free its slots at the rewind.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.iterator)
(import (vector.vector i64) as ivec)
(import (vector.vector String) as svec)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [p (arena.phase s)]
    [v (ivec.new)]
    (in-arena
      s
      (for [i (iterator.range 0 20)]
        (ivec.push-ref! (&mut v) (+ i 1))))
    (arena.rewind-safe! p)
    (let
      [u
        (in-arena
          s
          (string.append
            "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"
            "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"))]
      [u2
        (in-arena
          s
          (string.append
            "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"
            "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"))]
      (if (and (= (ivec.get (& v) 0 0) 1) (= (ivec.get (& v) 19 0) 20))
        42
        (+ 100 (ivec.get (& v) 19 0))))))