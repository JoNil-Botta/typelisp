;; #11544: two threads inside `with-escape` on one atomic arena keep their own
;; results over many iterations.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(extern (tl_arena_poison_enable) : unit)

(define (work [o : arena.Arena] [tag : String]) : i64
  (let
    [bad : i64 0]
    [i : i64 0]
    (while (< i 50000)
      (let
        [n (string.int->string i)]
        [r
          (with-escape
            o
            (let
              [a (string.append (& tag) (& n))]
              [b (string.append (& a) "-in")]
              (string.append (& a) (& b))))]
        [k (in-arena o (string.append (& tag) "-keep"))]
        (unless
          (string.string=?
            (& r)
            (str_cat.str-cat
              (string.copy (& tag))
              (string.copy (& n))
              (string.copy (& tag))
              (string.copy (& n))
              "-in"))
          (set! bad (+ bad 1)))
        (unless
          (string.string=? (& k) (string.append (& tag) "-keep"))
          (set! bad (+ bad 1))))
      (set! i (+ i 1)))
    bad))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [o (arena.make-atomic)]
      (match (ti.spawn
        (lambda () : i64
          (work o "worker")))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [a (work o "spawner")]
            [b (ti.join-value-or (ti.join w) -1)]
            (arena.destroy-safe! o)
            (if (= (+ a b) 0)
              42
              102))]))))