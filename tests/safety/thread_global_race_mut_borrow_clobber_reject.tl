;; #10967 variant 4: a task spawned before a `&mut` borrow of a global would overwrite it.
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define g : i64
  1)

(define (clobber) : i64
  (set! g 99)
  0)

(define (hold [r : (&mut r i64)] [h : ti.Handle]) : i64
  (set! (deref r) 7)
  (ti.join-value-or (ti.join h) 0)
  (deref r))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (clobber)))
    [(ti.I64SpawnOk h) (hold (&mut g) h)]
    [(ti.I64SpawnErr _) 1]))