;; #11467: a worker that rewinds an arena it does not name (a struct field) through a helper, while it holds a value of a later atomic arena, may rewind any unbranded one: allocating in the struct's is rejected.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Own
  (a arena.Arena))

(define (alloc-own [h : (& Own)]) : i64
  (string.string-length (in-arena h.a (string.append "x" "y"))))

(define (rewind-own [h : (& Own)]) : i64
  (with-escape h.a (string.string-length (string.append "a" "b"))))

(define (main) : i64
  (let
    [s (Own (arena.make-atomic))]
    [later (arena.make-atomic)]
    [x (in-arena later (string.append "a" "b"))]
    (match (ti.spawn
      (lambda () : i64
        (+ (string.string-length x) (rewind-own (& s)))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (alloc-own (& s))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))