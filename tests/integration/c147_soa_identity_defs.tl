;; Provider half of the generated SoA identity fixture: it instantiates
;; `(soa.soa Point)` under its own alias.
(module c147_soa_identity_defs)

(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as defs_soa)

(define (kind-sum [points : (& p defs_soa.Soa)]) : i64
  (let
    [kinds (defs_soa.kind-view points)]
    [total : i64 0]
    [index : i64 0]
    (while (< index (length kinds))
      (+= total (cast (array-ref kinds index) : i64))
      (set! index (+ index 1)))
    total))

(define (make-points [count : i64]) : defs_soa.Soa
  (let
    [points : defs_soa.Soa (defs_soa.with-capacity count)]
    [index : i64 0]
    (while (< index count)
      (defs_soa.push! points (Point 0.0 0.0 (cast index : u32)))
      (set! index (+ index 1)))
    points))