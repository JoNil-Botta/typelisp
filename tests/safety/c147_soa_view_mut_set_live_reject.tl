(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as point_soa)

(define (main) : i64
  (let
    [points : point_soa.Soa (point_soa.new)]
    [xs (point_soa.x-view-mut (&mut points))]
    (point_soa.set! points 0 (Point 1.0 2.0 (cast 3 : u32)))
    (length xs)))