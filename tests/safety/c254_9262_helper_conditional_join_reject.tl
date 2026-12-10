;; #9262 helper: helper that only joins conditionally does not prove release.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (maybe-join [h : ti.Handle] [flag : bool]) : i64
  (if flag
    (ti.join-value-or (ti.join h) -1)
    0))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [_ (maybe-join w false)]
          (arena.destroy-safe! owner)
          42)])))