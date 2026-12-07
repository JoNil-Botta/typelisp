;; with-scratch deep-clones string payloads of an enum.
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

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [m : Msg
      (with-scratch
        (Two (string.int->string 123456789) (string.append "ab" "cd")))]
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
    (match m
      [(Two x y)
        (if (and (string.eq (& x) "123456789") (string.eq (& y) "abcd"))
          42
          7)]
      [_ 3])))