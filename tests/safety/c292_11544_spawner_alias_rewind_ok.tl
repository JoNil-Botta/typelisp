;; #11544: `with-escape` on a bare alias of an atomic arena keeps what a worker
;; allocates in it meanwhile.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [owner (arena.make-atomic)]
      (match (ti.spawn
        (lambda () : i64
          (let
            [_ (time.sleep-ms 20)]
            [own (in-arena owner (string.append "work" "er"))]
            [_ (time.sleep-ms 60)]
            (if (string.eq own "worker")
              10
              100))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [c : arena.Arena owner]
            [n
              (with-escape
                c
                (let
                  [_ (time.sleep-ms 40)]
                  (string.string-length (string.append "a" "b"))))]
            (if (= (+ n (ti.join-value-or (ti.join w) -1)) 12)
              42
              102))]))))