;; stdlib.thread instantiates `(vector.vector i64)` in the prebuilt stdlib
;; interface; the user's import of that instance must expand its macros.
;; lint-allow: unused-import (it puts the instance in the prebuilt interface)
(import stdlib.thread)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [values : iv.Vec (iv.new)]
    (iv.push! values 42)
    (iv.get (& values) 0 0)))