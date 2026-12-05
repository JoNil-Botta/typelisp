;: Doubling a full Copy vector past the largest representable capacity traps
;: before allocation or mutation. Unit items reach the boundary without
;: a huge allocation.
(import stdlib.vector)
(import (vector.vector unit core) as mvec)

(define (main) : i64
  (let
    [v : mvec.Vec (mvec.with-capacity 4611686018427387904)]
    (set! v.len 4611686018427387904)
    (mvec.push-ref! (&mut v) unit)
    (mvec.len (& v))))