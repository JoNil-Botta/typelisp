;; A closure may not rewind a captured arena phase.
(import stdlib.arena)

(define (main) : i64
  (let
    [owner (arena.make)]
    [keep (in-arena owner (box (ann 42 : i64)))]
    [ph (arena.phase owner)]
    [f : (-> unit)
      (lambda () : unit
        (arena.rewind-safe! ph))]
    (f)
    (deref keep)))