;; #7063 adversarial stdlib: safe code cannot forge an ArenaMark.
(import stdlib.arena)

(define (main) : i64
  (let
    [a (arena.make)]
    (arena.rewind-safe! (arena.ArenaPhase a (arena.ArenaMark 0)))
    42))