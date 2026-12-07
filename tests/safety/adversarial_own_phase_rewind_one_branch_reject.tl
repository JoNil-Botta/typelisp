;; A rewind on one branch ends the phase's values after the join.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    [t : String (in-arena a (string.int->string 12345))]
    [c : bool (> (string.string-length (& t)) 3)]
    (if c
      (arena.rewind-safe! p)
      unit)
    (string.string-length (& t))))