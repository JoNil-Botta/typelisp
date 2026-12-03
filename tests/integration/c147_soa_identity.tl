;; A second `(soa.soa Point)` import names the same generated module: values
;; cross between the root and provider aliases in both directions.
(import stdlib.soa)
(import c147_soa_identity_defs as defs)
(import (soa.soa defs.Point) as root_soa)

(define (main) : i64
  (let
    [points : root_soa.Soa (root_soa.new)]
    [made : root_soa.Soa (defs.make-points 4)]
    (root_soa.push! points (defs.Point 1.0 2.0 (cast 30 : u32)))
    (root_soa.push! points (defs.Point 3.0 4.0 (cast 6 : u32)))
    ;; 30 + 6 from the root-built value, 0 + 1 + 2 + 3 from the provider's.
    (+
      (defs.kind-sum (& points))
      (root_soa.len (& made))
      (defs.kind-sum (& made))
      -4)))