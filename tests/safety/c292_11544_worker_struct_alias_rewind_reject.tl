;; #11544: a worker rewinding a struct field that holds a captured owner may rewind that owner.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Own
  (a arena.Arena))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (let
          [c (Own owner)]
          (with-escape c.a (string.string-length (string.append "a" "b"))))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (string.string-length (in-arena owner (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))