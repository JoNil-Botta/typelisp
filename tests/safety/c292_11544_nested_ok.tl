;; #11544: `with-escape` nested in itself on one atomic arena, left by its end or
;; by `return`, keeps every result.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)

(define (step [o : arena.Arena] [i : i64]) : i64
  (let
    [keep (in-arena o (string.append "keep" (string.int->string i)))]
    [r
      (with-escape
        o
        (let
          [outer (string.append "out" (string.int->string i))]
          [inner
            (with-escape o (string.append "in" (string.int->string (* i 3))))]
          [inner2 (with-escape o (string.append (& inner) (& outer)))]
          (string.append (& outer) (& inner2))))]
    [want
      (str_cat.str-cat
        "out"
        (string.int->string i)
        "in"
        (string.int->string (* i 3))
        "out"
        (string.int->string i))]
    (if (and
      (string.string=? (& r) (& want))
      (string.string=? (& keep) (string.append "keep" (string.int->string i))))
      0
      1)))

(define (early [o : arena.Arena] [i : i64]) : String
  (with-escape
    o
    (let
      [a (string.append "e" (string.int->string i))]
      (if (= (% i 2) 0)
        (return "even")
        (string.append (& a) "!")))))

(define (check-early [o : arena.Arena] [i : i64]) : i64
  (if (string.string=?
    (early o i)
    (if (= (% i 2) 0)
      "even"
      (str_cat.str-cat "e" (string.int->string i) "!")))
    0
    1))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [o (arena.make-atomic)]
      [bad : i64 0]
      [i : i64 0]
      (while (< i 400)
        (set! bad (+ bad (step o i)))
        (set! bad (+ bad (check-early o i)))
        (set! i (+ i 1)))
      (arena.destroy-safe! o)
      (if (= bad 0)
        42
        102))))