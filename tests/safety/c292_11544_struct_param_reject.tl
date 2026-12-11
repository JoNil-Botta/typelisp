;; #11544: a struct parameter holding an arena cannot cross to a worker.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Own
  (a arena.Arena))

(define (run [s : Own]) : i64
  (match (ti.spawn
    (lambda () : i64
      (with-escape s.a (string.string-length (string.append "a" "b")))))
    [(ti.I64SpawnErr _) 1]
    [(ti.I64SpawnOk w)
      (let
        [n (string.string-length (in-arena s.a (string.append "ma" "in")))]
        (+ n (ti.join-value-or (ti.join w) -1)))]))

(define (main) : i64
  (run (Own (arena.make-atomic))))