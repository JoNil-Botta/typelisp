;; #11544: a nested struct holding an arena handle cannot cross to a worker.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Own
  (a arena.Arena))

(defstruct Outer
  (own Own)
  (n i64))

(define (main) : i64
  (let
    [s (Outer (Own (arena.make-atomic)) 1)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape s.own.a (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n
            (string.string-length (in-arena s.own.a (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))