;; #11304: closure capturing an atomic arena owner cannot be called while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (rewind-it [a : (arena.Arena r)]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [f
      (lambda () : i64
        (rewind-it owner))]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (f)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))