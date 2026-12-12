;; #11544: `with-escape` still rewinds an ordinary arena, keeps an atomic one, and
;; `arena.rewind-safe!` rewinds both kinds.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)
(extern (tl_region_mark) : i64)

(define (at [a : arena.Arena]) : i64
  (in-arena a (tl_region_mark)))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [a (arena.make-atomic)]
      [o (arena.make)]
      (in-arena a (string.append "x" "y"))
      (in-arena o (string.append "x" "y"))
      (let
        [a0 (at a)]
        [o0 (at o)]
        [_ (with-escape o (string.string-length (string.append "aaaa" "bbbb")))]
        [o1 (at o)]
        [_ (with-escape a (string.string-length (string.append "aaaa" "bbbb")))]
        [a1 (at a)]
        [ph (arena.phase a)]
        [t (in-arena a (string.append "cccc" "dddd"))]
        [n (string.string-length (& t))]
        [a2 (at a)]
        (arena.rewind-safe! ph)
        (if (and (= o0 o1) (> a1 a0) (> a2 a1) (= (at a) a1) (= n 8))
          42
          102)))))