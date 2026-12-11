;; #11304: an immediately invoked lambda that calls a with-escape helper on an atomic arena cannot run while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (rewind-it [a : arena.Arena]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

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
          [n : i64
            ((lambda () : i64
                (rewind-it owner)))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))