;; #11544: an arena bound from an enum payload has no known owner.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defenum Maybe
  (Some arena.Arena)
  (None))

(define (make) : Maybe
  (Maybe.Some (arena.make-atomic)))

(define (main) : i64
  (match (make)
    [(Maybe.None) 3]
    [(Maybe.Some s)
      (match (ti.spawn
        (lambda () : i64
          (with-escape s (string.string-length (string.append "a" "b")))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [n (string.string-length (in-arena s (string.append "ma" "in")))]
            (+ n (ti.join-value-or (ti.join w) -1)))])]))