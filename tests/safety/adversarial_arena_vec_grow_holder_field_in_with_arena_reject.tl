;; Growth through a &mut field of a by-value holder struct inside with-arena is still a store into the region.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.iterator)
(import (vector.vector i64) as ivec)

(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes h)
  (vec (&mut h ivec.Vec)))

(define (fill [hd : (Holder h)]) : unit
  (for [i (iterator.range 0 20)]
    (ivec.push-ref! hd.vec (+ i 1))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [v (ivec.new)]
    (with-arena r (fill (Holder (&mut v))))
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