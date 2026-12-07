;; A phase must not be rewound while its arena is the in-arena target.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    (in-arena
      a
      (let
        [t : String (string.int->string 12345)]
        (arena.rewind-safe! p)
        (string.string-length (& t))))))