;; #11544: a signature lifetime named like a local atomic owner is no proof for a
;; value of that lifetime either.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (f [_a : (& b (arena.Arena o))] [s : (in o String)]) : unit
  (let
    [o : arena.Arena (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length s)))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])))

(define (main) : i64
  (let
    [z (arena.make)]
    (f (& z) (in-arena z (string.append "a" "b")))
    42))