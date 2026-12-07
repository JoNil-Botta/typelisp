;; A closure that grows a captured &mut vector, called inside with-escape, would leave it in the scratch arena.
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
    [v (ivec.new)]
    [rv (&mut v)]
    [f : (-> unit)
      (lambda () : unit
        (for [i (iterator.range 0 20)]
          (ivec.push-ref! rv (+ i 1))))]
    (with-escape
      s
      (begin
        (f)
        0))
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