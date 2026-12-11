;; #11544: an array of arena handles cannot cross to a worker.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (mk) : arena.Arena
  (arena.make-atomic))

(define (main) : i64
  (let
    [s (array (mk) (mk))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape
          (array-ref s 0)
          (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n
            (string.string-length
              (in-arena (array-ref s 0) (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))