;; #9262: borrowing an enum-wrapped atomic arena to spawn a dropped thread
;; handle must reject `destroy-safe!` when moved out in a later match.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defenum MaybeArena
  (:lifetimes r)
  (Wrap (arena.Arena r))
  (None))

(define (main) : i64
  (let
    [m (MaybeArena.Wrap (arena.make-atomic))]
    (match (& m)
      [(MaybeArena.Wrap owner-ref)
        (let
          [text (in-arena owner-ref (string.append "owned" "-text"))]
          (match (ti.spawn
            (lambda () : i64
              (string-length text)))
            [(ti.I64SpawnOk _) unit]
            [(ti.I64SpawnErr _) unit]))]
      [(MaybeArena.None) unit])
    (match m
      [(MaybeArena.Wrap owner)
        (arena.destroy-safe! owner)
        42]
      [(MaybeArena.None) 0])))
