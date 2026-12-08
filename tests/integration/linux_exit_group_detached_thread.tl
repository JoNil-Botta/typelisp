(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (let
        [s : i64 0]
        (for [k (iterator.range 0 300000000)]
          (set! s (+ s 1)))
        (+ 10 (- s s)))))
    [(ti.I64SpawnOk _w) 42]
    [(ti.I64SpawnErr _) 1]))