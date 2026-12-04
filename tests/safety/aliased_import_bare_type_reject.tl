;; An aliased generated import never makes its types visible bare (#10634):
;; only `sv.Vec` names the String instance.
(import stdlib.vector)
(import (vector.vector String) as sv)

(define (main) : i64
  (let
    [w : Vec (sv.new)]
    (sv.len (& w))))