;; #11467: the unbranded field of a struct holding a borrow of an atomic arena a live worker may rewind names that arena: passing it to an allocating helper is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes l)
  (a (& l arena.Arena)))

(define (alloc-in [a : (& arena.Arena)]) : i64
  (string.string-length (in-arena (deref a) (string.append "x" "y"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [h (Holder (& owner))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (alloc-in h.a)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))