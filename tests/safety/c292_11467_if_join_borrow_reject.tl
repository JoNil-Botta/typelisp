;; #11467: an `if` joining borrows of an atomic arena a live worker may rewind and of a later arena has the later one's lifetime but may be the first: allocating in it is rejected.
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
    [len (string.string-length "abc")]
    [owner (arena.make-atomic)]
    [other (arena.make)]
    [r
      (if (< len 0)
        (pick (& other))
        (pick (& owner)))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (alloc-in r)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))