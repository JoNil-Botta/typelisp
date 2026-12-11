;; #11467: passing a struct that holds a borrow of an atomic arena a live worker may rewind to an allocating helper is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes l)
  (a (& l arena.Arena)))

(define (alloc-via [h : (& (Holder l))]) : i64
  (string.string-length (in-arena (deref h.a) (string.append "x" "y"))))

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
          [n (alloc-via (& h))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))