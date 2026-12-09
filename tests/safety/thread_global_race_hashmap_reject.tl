;; #10967 variant 3: spawned tasks insert into a global HashMap without synchronization.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as m64)
(import (thread.handle i64) as ti)

(define gm : m64.Map
  (m64.new))

(define (fill [offset : i64]) : i64
  (for [i (iterator.range 0 50)]
    (m64.insert-ref! (&mut gm) (+ offset i) i))
  0)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (fill 0)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) (io.panic "spawn")]))