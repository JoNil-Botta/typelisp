;; with-escape deep-clones a vector of vectors of strings.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.clone)
(import stdlib.vector)
(import (vector.vector String) as svec)

(extern (tl_arena_poison_enable) : unit)

(defstruct Pair
  (a String)
  (b String))

(defstruct Outer
  (p Pair)
  (n i64))

(defenum Msg
  (Text String)
  (Two String String)
  (Empty))

(clone.gen-clone Pair)

(clone.gen-clone Outer)

(clone.gen-clone Msg)

(import (vector.vector svec.Vec) as vvec)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [v : vvec.Vec
      (with-escape
        s
        (let
          [w (vvec.new)]
          [i (svec.new)]
          (svec.push-ref! (&mut i) (string.int->string 123456789))
          (vvec.push-ref! (&mut w) i)
          w))]
    [u
      (in-arena
        s
        (string.append
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEF"
          "QRSTUVWXYZABCDEFGHIJKLMNOPQRSTUV"))]
    [u2
      (with-escape
        s
        (string.append
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEF"
          "QRSTUVWXYZABCDEFGHIJKLMNOPQRSTUV"))]
    [u3
      (with-escape
        s
        (string.append
          "ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEF"
          "QRSTUVWXYZABCDEFGHIJKLMNOPQRSTUV"))]
    (if (= (vvec.len (& v)) 1)
      (let
        [inner (vvec.view (& v))]
        (if (string.eq (& (svec.get (& (array-ref inner 0)) 0 "")) "123456789")
          42
          7))
      3)))