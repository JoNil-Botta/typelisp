;; #11304: defdispatch with a variant reaching with-escape must reject while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (fast-rewind [a : arena.Arena]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

(define (plain-read [_a : arena.Arena]) : i64
  1)

(defdispatch choose-work (avx2 fast-rewind) (scalar plain-read))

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
          [n (choose-work owner)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))