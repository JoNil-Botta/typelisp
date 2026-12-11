;; #11304: transitive helper chain and mutual recursion reaching with-escape must reject while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (leaf-rewind [a : (arena.Arena r)]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

(define (ping [n : i64] [a : (arena.Arena r)]) : i64
  (if (<= n 0)
    (leaf-rewind a)
    (pong (- n 1) a)))

(define (pong [n : i64] [a : (arena.Arena r)]) : i64
  (if (<= n 0)
    0
    (ping (- n 1) a)))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (ping 2 owner)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))