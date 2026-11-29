(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.mutex String) as cell)

;; The tail is a fresh allocation, but the early return hands back `text`,
;; whose storage is in the default arena.
(define (launder [text : String]) : String
  (let
    [n : i64 (string.string-length (& text))]
    (if (> n 0)
      (return text)
      unit)
    (string.int->string n)))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (string.append "default" "-arena")]
    (if (cell.create-initial-ok? (in-arena owner (launder text)))
      42
      1)))