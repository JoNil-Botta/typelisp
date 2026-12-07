;; A with-arena inside in-arena rewinds only to its own mark; earlier values of that arena survive.
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [k : (in s String) (in-arena s (string.int->string 123456789))]
    [n : i64
      (in-arena s (with-arena r (string.string-length (string.append "x" "y"))))]
    [u : (in s String)
      (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& k) "123456789")
      (+ 40 n)
      1)))