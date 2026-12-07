;; A closure capturing a phase value must not outlive the rewind.
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [a : arena.Arena (arena.make)]
    [p : arena.ArenaPhase (arena.phase a)]
    [t : String (in-arena a (string.int->string 12345))]
    [f : (-> i64)
      (lambda () : i64
        (string.string-length (& t)))]
    (arena.rewind-safe! p)
    (f)))