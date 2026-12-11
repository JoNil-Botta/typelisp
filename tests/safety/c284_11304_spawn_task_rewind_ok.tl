;; #11304 accept: a spawn task may call a with-escape helper on an atomic arena no other worker uses.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (rewind-it [a : arena.Arena]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (rewind-it owner)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (if (= (ti.join-value-or (ti.join w) -1) 4)
          42
          2)])))