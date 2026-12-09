;; Spoofing a `stdlib.*` module name must not exempt user globals from spawn race checks.
(module stdlib.evil)

(import stdlib.thread)
(import (thread.handle i64) as ti)

(define g : i64
  0)

(define (bump) : i64
  (set! g (+ g 1))
  g)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (bump)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))