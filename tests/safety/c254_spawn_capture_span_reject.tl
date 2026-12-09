;; #11155: E0217 spawn-capture errors point at the offending spawn call, not an
;; earlier enclosing statement or let.
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [acc : i64 0]
    (set! acc 1)
    (let
      [bad : String (string.int->string 5)]
      (match (ti.spawn
        (lambda () : i64
          (string-length bad)))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (ti.join w)
          0]))
    acc))