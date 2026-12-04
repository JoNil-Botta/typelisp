;; The same SPMD kernel over generated SoA field views and over a hand-written
;; struct of Slice views. Both loops must receive the same contiguous plan.
(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as point_soa)

(defstruct ManualPoints
  (:lifetimes m)
  (x (&mut m (Slice f32)))
  (y (&mut m (Slice f32)))
  (kind (&mut m (Slice u32))))

;; y := x + y through the generated views.
(define (scale-generated! [points : (&mut p point_soa.Soa)]) : unit
  (let
    [fields : (point_soa.ViewsMut p) (point_soa.views-mut points)]
    [xs fields.x]
    [ys fields.y]
    [count : i64 (length xs)]
    (foreach
      ([i : i64 0 count])
      (set! (array-ref ys i) (+ (array-ref xs i) (array-ref ys i))))))

;; y := x + y through the generated view struct.
(define (scale-views! [fields : (point_soa.ViewsMut m)]) : unit
  (let
    [xs fields.x]
    [ys fields.y]
    [count : i64 (length xs)]
    (foreach
      ([i : i64 0 count])
      (set! (array-ref ys i) (+ (array-ref xs i) (array-ref ys i))))))

;; y := x + y through hand-written views.
(define (scale-manual! [fields : (ManualPoints m)]) : unit
  (let
    [xs fields.x]
    [ys fields.y]
    [count : i64 (length xs)]
    (foreach
      ([i : i64 0 count])
      (set! (array-ref ys i) (+ (array-ref xs i) (array-ref ys i))))))

(define (main) : i64
  (let
    [points : point_soa.Soa (point_soa.new)]
    [xs : (Array f32 37) (make-array f32 37)]
    [ys : (Array f32 37) (make-array f32 37)]
    [kinds : (Array u32 37) (make-array u32 37)]
    [index : i64 0]
    [same : bool true]
    (while (< index 37)
      (point_soa.push! points (Point (cast index : f32) 0.0 (cast index : u32)))
      (set! (array-ref xs index) (cast index : f32))
      (set! index (+ index 1)))
    (scale-generated! (&mut points))
    (scale-views! (point_soa.views-mut (&mut points)))
    ;; Two passes over hand-written views match the two generated passes.
    (scale-manual!
      (ManualPoints
        (slice-mut-view xs 0 37)
        (slice-mut-view ys 0 37)
        (slice-mut-view kinds 0 37)))
    (scale-manual!
      (ManualPoints
        (slice-mut-view xs 0 37)
        (slice-mut-view ys 0 37)
        (slice-mut-view kinds 0 37)))
    (set! index 0)
    (while (< index 37)
      (unless
        (= (point_soa.get (& points) index).y (array-ref ys index))
        (set! same false))
      (set! index (+ index 1)))
    ;; Both passes add x to y, which started at zero.
    (if (and same (= (point_soa.get (& points) 36).y 72.0))
      42
      1)))