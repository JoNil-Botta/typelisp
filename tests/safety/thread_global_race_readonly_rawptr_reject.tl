;; Read-only global raw pointer is non-Sync and rejected when accessed by a spawned task.
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define gp : (Ptr i64)
  (unsafe
    (int->ptr (cast 0 : u64) : (Ptr i64))))

(define (peek) : i64
  (let
    [_p : (Ptr i64) gp]
    0))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (peek)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))