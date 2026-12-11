;; #11544: a lambda a worker calls cannot rewind an arena the worker captures.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (let
          [f
            (lambda () : unit
              (let
                [ph (arena.phase owner)]
                (arena.rewind-safe! ph)))]
          (f)
          2)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t (in-arena owner (string.append "main" "-alloc"))]
          (+ (string.string-length t) (ti.join-value-or (ti.join w) -1)))])))