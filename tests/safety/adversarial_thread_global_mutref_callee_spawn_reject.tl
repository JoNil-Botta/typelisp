;; A callee holding &mut of a global may not spawn a task that writes it.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define counter : i64
  0)

(define (hold [r : (&mut r i64)]) : i64
  (let
    [w
      (ok
        (ti.spawn
          (lambda () : i64
            (set! counter 100)
            0)))]
    (set! (deref r) 1)
    (j w)
    (deref r)))

(define (main) : i64
  (+ 41 (hold (&mut counter))))