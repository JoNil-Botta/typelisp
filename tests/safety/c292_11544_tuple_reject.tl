;; #11544: a tuple holding an arena handle cannot cross to a worker.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [s : (Tuple arena.Arena i64) (tuple (arena.make-atomic) 1)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape
          (tuple-ref s 0)
          (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n
            (string.string-length
              (in-arena (tuple-ref s 0) (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))