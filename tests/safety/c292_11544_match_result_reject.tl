;; #11544: an arena chosen by a match has no known owner.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (mk) : arena.Arena
  (arena.make-atomic))

(define (pick [c : i64]) : i64
  (let
    [s
      (match c
        [1 (mk)]
        [_ (mk)])]
    (match (ti.spawn
      (lambda () : i64
        (with-escape s (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (string.string-length (in-arena s (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))

(define (main) : i64
  (pick 1))