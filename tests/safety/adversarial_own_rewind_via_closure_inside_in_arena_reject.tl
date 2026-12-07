;; A closure that rewinds a phase must not run inside its arena.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    [f : (-> unit)
      (lambda () : unit
        (arena.rewind-safe! p))]
    (in-arena a (f) (string.string-length (& (string.int->string 123456789))))))