;; Two files import the prebuilt `(vector.vector i64)` instance and expand its
;; macros; the second import reuses the first one's expansion.
(import helper)

;; lint-allow: unused-import (it puts the instance in the prebuilt interface)
(import stdlib.random)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [values : iv.Vec (helper.start)]
    (iv.push! values 2)
    (+ (iv.get (& values) 0 0) (iv.get (& values) 1 0))))