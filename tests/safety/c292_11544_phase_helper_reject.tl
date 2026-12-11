;; #11544: a phase of an atomic arena taken before a spawn cannot be rewound in
;; the worker through a helper.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (rewind-it [p : arena.ArenaPhase]) : unit
  (arena.rewind-safe! p))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [ph (arena.phase owner)]
    (match (ti.spawn
      (lambda () : i64
        (begin
          (rewind-it ph)
          2)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t (in-arena owner (string.append "main" "-alloc"))]
          (+ (string.string-length t) (ti.join-value-or (ti.join w) -1)))])))