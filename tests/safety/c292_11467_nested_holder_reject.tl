;; #11467: a struct borrowing a struct that holds a borrow of an atomic arena a live worker may rewind names only the inner struct, but reaches that arena: allocating through it is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes l)
  (a (& l arena.Arena)))

(defstruct Outer
  (:lifetimes l)
  (h (& l (Holder l))))

(define (alloc-via [h : (& (Holder l))]) : i64
  (string.string-length (in-arena (deref h.a) (string.append "x" "y"))))

(define (alloc-outer [o : (& (Outer l))]) : i64
  (alloc-via o.h))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [h (Holder (& owner))]
    [o (Outer (& h))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (alloc-outer (& o))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))