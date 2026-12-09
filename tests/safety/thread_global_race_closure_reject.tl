;; Closure passed to a callee inside a spawned task mutates a global without synchronization.
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define g : i64
  0)

(define (apply [f : (-> i64)]) : i64
  (f))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (apply
        (lambda () : i64
          (set! g 5)
          g))))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))