;; #11544: a phase of an atomic arena taken before a spawn cannot be rewound in
;; the worker through a struct.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Hold
  (p arena.ArenaPhase))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [ph (arena.phase owner)]
    (let
      [h (Hold ph)]
      (match (ti.spawn
        (lambda () : i64
          (begin
            (arena.rewind-safe! h.p)
            2)))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [t (in-arena owner (string.append "main" "-alloc"))]
            (+ (string.string-length t) (ti.join-value-or (ti.join w) -1)))]))))