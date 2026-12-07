;; A value returned as (in owner T) by a callee ends with the caller's phase.
(import stdlib.arena)
(import stdlib.string)

(define (mk [level : (arena.Arena owner)]) : (in owner String)
  (in-arena level (string.int->string 42424)))

(define (main) : i64
  (let
    [a (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    [t (mk a)]
    (arena.rewind-safe! p)
    (string.string-length (& t))))