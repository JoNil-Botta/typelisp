;; A vector made before a phase but grown after it would lose its slots at the rewind.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.iterator)
(import (vector.vector i64) as ivec)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [v (in-arena s (ivec.new))]
    [p (arena.phase s)]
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