;; #11544: a signature lifetime named like a local atomic owner is no proof that the
;; arena of that lifetime is atomic.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (f [a : (arena.Arena o)]) : unit
  (let
    [o : arena.Arena (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length (in-arena a (string.append "a" "b")))))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])))

(define (main) : i64
  (let
    [z (arena.make)]
    (f z)
    42))