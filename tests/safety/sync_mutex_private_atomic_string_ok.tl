(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.mutex String) as cell)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [first : bool
      (cell.create-initial-ok? (in-arena owner (string.append "a" "b")))]
    [second : bool
      (cell.create-initial-ok? (in-arena owner (string.int->string 42)))]
    (begin
      (arena.destroy-safe! owner)
      (if (and first second)
        42
        1))))