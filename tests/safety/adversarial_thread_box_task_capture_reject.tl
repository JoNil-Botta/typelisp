;; spawn-box-i64 rejects a default-arena Box capture.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(define (main) : i64
  (let
    [b : (Box i64) (box 42)]
    (match (thread.spawn-box-i64
      (lambda () : (Box i64)
        b))
      [(ThreadBoxI64SpawnErr _) 1]
      [(ThreadBoxI64SpawnOk w)
        (match (thread.join-box-i64 w)
          [(ThreadBoxI64JoinOk v) (deref v)]
          [(ThreadBoxI64JoinErr _) 3])])))