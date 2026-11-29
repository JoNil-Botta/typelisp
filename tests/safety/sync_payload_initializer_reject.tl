(import stdlib.string)
(import stdlib.sync)
(import (sync.mutex String) as cell)

;; A module initializer has no checked body to carry the owner proof.
(define stored : bool
  (cell.create-initial-ok? (string.append "default" "-arena")))

(define (main) : i64
  (if stored
    42
    1))