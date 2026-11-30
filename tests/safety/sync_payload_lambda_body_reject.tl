(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)
(import (sync.mutex String) as cell)

;; The proof belongs to the named body: a lambda body cannot carry it.
(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [store
      (lambda () : bool
        (cell.create-initial-ok? (in-arena owner (string.append "a" "b"))))]
    (if (store)
      42
      1)))