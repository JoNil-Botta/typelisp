(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as point_soa)

;; A destination one record short traps before any record is written.
(define (main) : i64
  (let
    [points : point_soa.Soa (point_soa.new)]
    [out : (Array Point 2) (make-array Point 2)]
    (point_soa.push! points (Point 1.0 2.0 (cast 3 : u32)))
    (point_soa.push! points (Point 4.0 5.0 (cast 6 : u32)))
    (point_soa.push! points (Point 7.0 8.0 (cast 9 : u32)))
    (point_soa.copy-to-slice! (& points) (&mut out))
    (cast (array-ref out 0).kind : i64)))