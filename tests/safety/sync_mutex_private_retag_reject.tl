(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.mutex String) as cell)

(define (identity-text [text : String]) : String
  text)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (string.append "default" "-arena")]
    (if (cell.create-initial-ok? (in-arena owner (identity-text text)))
      42
      1)))