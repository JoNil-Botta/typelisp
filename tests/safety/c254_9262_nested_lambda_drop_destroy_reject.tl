;; #9262: 2-level nested lambda dropping a spawned thread handle on outer
;; atomic arena allocations must propagate through both closures to reject
;; `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [outer
      (lambda () : unit
        (let
          [inner
            (lambda () : unit
              (let
                [_
                  (ti.spawn
                    (lambda () : i64
                      (string-length text)))]
                unit))]
          (inner)))]
    (outer)
    (arena.destroy-safe! owner)
    42))