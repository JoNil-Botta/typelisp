;; #11467: accept: a struct holding a borrow of another atomic arena drops its brand, but that arena was made before the one a live worker may rewind, whose borrows cannot have its lifetime.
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
    [other (arena.make-atomic)]
    [owner (arena.make-atomic)]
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