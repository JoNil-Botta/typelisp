(import stdlib.sync)
(import (sync.mutex String) as text)

(define (main) : i64
  (if (text.create-initial-ok? "static bytes")
    42
    1))