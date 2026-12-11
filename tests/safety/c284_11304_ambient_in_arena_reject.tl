;; #11304: helper called inside (in-arena atomic-owner ...) cannot grab (arena.current) and with-escape it while a worker is unjoined.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (sneaky) : i64
  (let
    [a (arena.current)]
    (with-arena
      other
      (with-escape a (string.string-length (string.append "xx" "yy"))))))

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
          [n (in-arena owner (sneaky))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))