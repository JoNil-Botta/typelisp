;; #11467: a borrow of an atomic arena a live worker may rewind, returned unbranded by a helper, still names that arena: allocating in it through `deref` is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (pick [a : (& arena.Arena)]) : (& arena.Arena)
  a)

(define (alloc-in [a : (& arena.Arena)]) : i64
  (string.string-length (in-arena (deref a) (string.append "x" "y"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [r (pick (& owner))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n
            (string.string-length (in-arena (deref r) (string.append "x" "y")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))