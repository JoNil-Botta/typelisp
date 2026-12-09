;; stdlib.random instantiates `(vector.vector i64)` inside the prebuilt stdlib
;; interface, whose generated macros carry no body. Importing the same instance
;; here must still expand its macros (#10633).
;; lint-allow: unused-import (it puts the instance in the prebuilt interface)
(import stdlib.random)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [values : iv.Vec (iv.new)]
    (iv.push! values 40)
    (iv.push! values 2)
    (+ (iv.get (& values) 0 0) (iv.get (& values) 1 0))))