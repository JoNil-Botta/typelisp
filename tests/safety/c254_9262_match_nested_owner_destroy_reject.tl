;; #9262: nested match pattern destructuring a branded atomic arena must still
;; register the atomic owner and reject destroy-safe! with an unjoined handle.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defenum MaybeArena
  (:lifetimes r)
  (Wrap (arena.Arena r))
  (Empty))

(define (main) : i64
  (match (MaybeArena.Wrap (arena.make-atomic))
    [(MaybeArena.Wrap owner)
      (let
        [text (in-arena owner (string.append "owned" "-text"))]
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnOk _) unit]
          [(ti.I64SpawnErr _) unit])
        (arena.destroy-safe! owner)
        42)]
    [(MaybeArena.Empty) 0]))