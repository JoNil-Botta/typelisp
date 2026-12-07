;; Values allocated before the phase survive its rewind.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a : arena.Arena (arena.make)]
    [kept : String (in-arena a (string.int->string 1234))]
    [p : arena.ArenaPhase (arena.phase a)]
    [t : String (in-arena a (string.int->string 12345))]
    [n : i64 (string.string-length (& t))]
    (arena.rewind-safe! p)
    (+ n (string.string-length (& kept)))))