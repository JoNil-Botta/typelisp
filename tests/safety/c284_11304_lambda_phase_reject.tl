;; #11304: a lambda rewinding an atomic arena phase while a worker may still use the arena fails closed; the worker's handle is not a local of the lambda body.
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
          [s (in-arena owner (string.append "worker" "-text"))]
          (string.string-length s))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [f
            (lambda () : i64
              (let
                [ph (arena.phase owner)]
                [junk (in-arena owner (string.append "main" "-junk"))]
                (arena.rewind-safe! ph)
                0))]
          [n : i64 (f)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))