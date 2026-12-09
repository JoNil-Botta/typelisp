;; `set!` on a cleanup-owning vector checks the public `len` against its
;; slots and liveness map before writing, so a forged huge length traps
;; (#10945).
(import stdlib.vector)
(import (vector.vector String) as svec)

(define (main) : i64
  (let
    [v : svec.Vec (svec.new)]
    (svec.push! v "a")
    (set! v.len 9223372036854775807)
    (svec.set! v 5 "b")
    0))