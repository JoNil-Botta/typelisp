(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as point_soa)

(define (main) : i64
  (let
    [points : point_soa.Soa (point_soa.new)]
    (point_soa.push! points (Point 1.0 2.0 (cast 3 : u32)))
    (cast (point_soa.get (& points) 1).kind : i64)))