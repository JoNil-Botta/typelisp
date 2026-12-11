;; #11544: an arena copied out of a reference parameter has no known owner.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (run [r : (& arena.Arena)]) : i64
  (let
    [s (deref r)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape s (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n
            (string.string-length
              (in-arena (deref r) (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))

(define (main) : i64
  (let
    [o (arena.make-atomic)]
    (run (& o))))