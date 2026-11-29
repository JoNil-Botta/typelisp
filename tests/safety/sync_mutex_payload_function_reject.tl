(import stdlib.sync)
(import (sync.mutex String) as text)

(define (use-predicate [predicate : (-> String bool)]) : bool
  (predicate "literal"))

(define (main) : i64
  (if (use-predicate text.create-initial-ok?)
    1
    0))