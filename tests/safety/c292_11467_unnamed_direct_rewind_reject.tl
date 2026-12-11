;; #11467: a worker that rewinds both a later atomic arena and one it does not name (a struct field) may rewind any unbranded one: allocating in the struct's is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Own
  (a arena.Arena))

(define (alloc-own [h : (& Own)]) : i64
  (string.string-length (in-arena h.a (string.append "x" "y"))))

(define (main) : i64
  (let
    [s (Own (arena.make-atomic))]
    [later (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (+
          (with-escape later (string.string-length (string.append "a" "b")))
          (with-escape s.a (string.string-length (string.append "a" "b"))))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (alloc-own (& s))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))