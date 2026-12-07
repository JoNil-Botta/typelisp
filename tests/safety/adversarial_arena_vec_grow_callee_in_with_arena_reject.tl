;; A callee that grows a &mut vector, called inside with-arena, would leave it pointing into the region.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.iterator)
(import (vector.vector i64) as ivec)
(import (vector.vector String) as svec)

(extern (tl_arena_poison_enable) : unit)

(define (fill [v : (&mut ivec.Vec)]) : unit
  (for [i (iterator.range 0 20)]
    (ivec.push-ref! v (+ i 1))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [v (ivec.new)]
    (with-arena r (fill (&mut v)))
    (let
      [u
        (string.append
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ")]
      [u2
        (string.append
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ"
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFGHIJKLMNOPQRSTUVWXYZ")]
      (if (and (= (ivec.get (& v) 0 0) 1) (= (ivec.get (& v) 19 0) 20))
        42
        (+ 100 (ivec.get (& v) 19 0))))))