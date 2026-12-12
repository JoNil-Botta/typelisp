;; #11544: an arena chosen by an if has no known owner.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (pick [c : bool]) : i64
  (let
    [s : arena.Arena
      (if c
        (arena.make-atomic)
        (arena.make-atomic))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape s (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (string.string-length (in-arena s (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))

(define (main) : i64
  (pick true))