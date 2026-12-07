;; A reference to a phase value held in a tuple ends with the rewind.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    [t : String (in-arena a (string.int->string 12345))]
    [pair (tuple 1 (& t))]
    (arena.rewind-safe! p)
    (string.string-length (tuple-ref pair 1))))