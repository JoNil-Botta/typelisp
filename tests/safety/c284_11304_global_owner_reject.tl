;; #11304: 0-arg helper rewinding a global atomic arena cannot be called while a worker using it is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define g-owner
  (arena.make-atomic))

(define (rewind-global) : i64
  (with-escape g-owner (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (let
    [text (in-arena g-owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (rewind-global)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))