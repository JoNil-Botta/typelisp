;; A phase value pushed into an outer vector must not outlive the rewind.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (main) : i64
  (let
    [v : svec.Vec (svec.new)]
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    (svec.push-ref! (&mut v) (in-arena a (string.int->string 12345)))
    (arena.rewind-safe! p)
    (svec.len (& v))))