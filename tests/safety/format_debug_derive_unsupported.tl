(import stdlib.debug)

(defenum Branch
  (End)
  (Next (Tuple i64 (-> i64 bool))))

(defstruct Root
  (branch Branch))

(import (stdlib.debug.derive Root) as registered)

(define (main) : i64
  0)