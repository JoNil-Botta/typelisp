;; #11544: assigning a tracked atomic owner another arena would keep its proof.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [s : arena.Arena (arena.make-atomic)]
    (begin
      (set! s (arena.current))
      (match (ti.spawn
        (lambda () : i64
          (with-escape s (string.string-length (string.append "a" "b")))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [n (string.string-length (string.append "ma" "in"))]
            (+ n (ti.join-value-or (ti.join w) -1)))]))))