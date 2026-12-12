;; #11544: a worker's `with-escape` on a struct field holding a captured atomic
;; arena keeps what the spawner allocates in it meanwhile.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(defstruct Own
  (a arena.Arena))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [owner (arena.make-atomic)]
      (match (ti.spawn
        (lambda () : i64
          (let
            [c (Own owner)]
            (with-escape
              c.a
              (let
                [_ (time.sleep-ms 60)]
                (string.string-length (string.append "a" "b")))))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [n
              (let
                [_ (time.sleep-ms 20)]
                [t (in-arena owner (string.append "main" "-alloc"))]
                [_ (time.sleep-ms 80)]
                [n : i64
                  (if (string.eq t "main-alloc")
                    10
                    100)]
                n)]
            (if (= (+ n (ti.join-value-or (ti.join w) -1)) 12)
              42
              102))]))))