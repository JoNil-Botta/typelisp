;; A spawned task cannot capture a tuple with a default-arena String.
(import stdlib.arena)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.string)

(define (finish [w : ti.Handle]) : i64
  (match (ti.join w)
    [(ti.I64JoinOk v) v]
    [(ti.I64JoinErr _) 2]))

(define (main) : i64
  (let
    [t : (Tuple String i64) (tuple (string.int->string 1234567890) 32)]
    (match (ti.spawn
      (lambda () : i64
        (+ (tuple-ref t 1) (string.string-length (tuple-ref t 0)))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w) (finish w)])))