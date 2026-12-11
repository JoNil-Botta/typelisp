;; #11544: an untracked local assigned a new atomic arena stays untracked.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (mk) : arena.Arena
  (arena.make-atomic))

(define (main) : i64
  (let
    [s (mk)]
    (begin
      (set! s (arena.make-atomic))
      (match (ti.spawn
        (lambda () : i64
          (with-escape s (string.string-length (string.append "a" "b")))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [n (string.string-length (in-arena s (string.append "ma" "in")))]
            (+ n (ti.join-value-or (ti.join w) -1)))]))))