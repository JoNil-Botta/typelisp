;; #11544: the reverse direction: the spawner would rewind an untracked arena a worker allocates in.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Own
  (a arena.Arena))

(define (main) : i64
  (let
    [s (Own (arena.make-atomic))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length (in-arena s.a (string.append "wo" "rk")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (with-escape s.a (string.string-length (string.append "a" "b")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))