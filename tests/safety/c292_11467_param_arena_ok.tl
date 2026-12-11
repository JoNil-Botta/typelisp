;; #11467: accept: an unbranded arena parameter cannot be an atomic arena the function makes, so allocating in it while a worker may rewind that one is no conflict.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (work [scratch : (& arena.Arena)]) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (in-arena (deref scratch) (string.append "main" "-alloc"))]
          [joined (ti.join-value-or (ti.join w) -1)]
          (if (and (= joined 2) (string.string=? (& t2) "main-alloc"))
            42
            2))])))

(define (main) : i64
  (let
    [scratch (arena.make)]
    (work (& scratch))))