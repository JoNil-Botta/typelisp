;; #11467: an arena made after the atomic arena a live worker may rewind: the lifetime of a borrow of that one can be shortened to it, so a struct holding a borrow of it is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes l)
  (a (& l arena.Arena)))

(define (alloc-via [h : (& (Holder l))]) : String
  (in-arena (deref h.a) (string.append "main" "-alloc")))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [other (arena.make)]
    [h (Holder (& other))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (alloc-via (& h))]
          [joined (ti.join-value-or (ti.join w) -1)]
          (if (and (= joined 2) (string.string=? (& t2) "main-alloc"))
            42
            2))])))