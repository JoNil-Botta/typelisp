;; #11467: a borrow of an atomic arena a live worker may rewind, shortened by a helper to the lifetime of a later arena, names that arena but is still of the first: allocating in it is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (pick2 [x : (& l arena.Arena)] [y : (& l arena.Arena)]) : (&
    l
    arena.Arena)
  x)

(define (alloc-in [a : (& arena.Arena)]) : i64
  (string.string-length (in-arena (deref a) (string.append "x" "y"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [other (arena.make)]
    [r (pick2 (& owner) (& other))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (alloc-in r)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))