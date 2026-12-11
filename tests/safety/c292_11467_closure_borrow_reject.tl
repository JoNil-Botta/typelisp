;; #11467: a closure made before the spawn that allocates through a borrow of an atomic arena a live worker may rewind cannot be called until join.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [r (& owner)]
    [f
      (lambda () : String
        (in-arena (deref r) (string.append "main" "-alloc")))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (f)]
          (+ (string.string-length t2) (ti.join-value-or (ti.join w) -1)))])))