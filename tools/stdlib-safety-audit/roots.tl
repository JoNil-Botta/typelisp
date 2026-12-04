(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64 core) as values)

(define (main) : i64
  (let
    [items (values.new)]
    [scratch (arena.make)]
    (arena.destroy-safe! scratch)
    (values.len (& items))))