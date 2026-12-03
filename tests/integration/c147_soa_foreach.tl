;; SPMD kernels over generated SoA field views: `foreach` reads one field and
;; writes another through `views-mut`, and `spmd-reduce` sums a field view.
(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as point_soa)

;; y := 2x + kind for every record, through disjoint field views.
(define (scale! [points : (&mut p point_soa.Soa)]) : unit
  (let
    [fields : (point_soa.ViewsMut p) (point_soa.views-mut points)]
    [xs fields.x]
    [ys fields.y]
    [kinds fields.kind]
    [count : i64 (length xs)]
    (foreach
      ([i : i64 0 count])
      (set!
        (array-ref ys i)
        (+ (* (array-ref xs i) 2.0) (cast (array-ref kinds i) : f32))))))

(define (sum-y [points : (& p point_soa.Soa)]) : f32
  (let
    [ys : (& p (Slice f32)) (point_soa.y-view points)]
    (spmd-reduce sum ([i : i64 0 (length ys)]) 0.0 (array-ref ys i))))

(define (main) : i64
  (let
    [points : point_soa.Soa (point_soa.new)]
    [index : i64 0]
    ;; 37 records leave an odd tail for every gang width.
    (while (< index 37)
      (point_soa.push!
        points
        (Point (cast index : f32) 0.0 (cast (% index 3) : u32)))
      (set! index (+ index 1)))
    (scale! (&mut points))
    ;; sum(2i) for i < 37 is 1332; sum(i mod 3) is 36.
    (if (= (sum-y (& points)) 1368.0)
      42
      (cast (sum-y (& points)) : i64))))