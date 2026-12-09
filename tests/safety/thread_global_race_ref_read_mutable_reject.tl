;; #10967 variant 5: a spawned task reads/borrows a mutable global written by the parent.
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define g : i64
  0)

(define (peek [r : (& r i64)]) : i64
  (deref r))

(define (reader) : i64
  (peek (& g)))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (reader)))
    [(ti.I64SpawnOk h)
      (set! g 42)
      (ti.join-value-or (ti.join h) 0)]
    [(ti.I64SpawnErr _) 1]))