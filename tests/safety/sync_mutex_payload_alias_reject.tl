(import stdlib.sync)
(import (sync.mutex String) as text)
(import stdlib.string)

(define (main) : i64
  (if (text.create-initial-ok? (string.append "default" "-arena"))
    1
    0))