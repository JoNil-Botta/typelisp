(import stdlib.soa)

(defstruct Point
  (x f32)
  (y f32)
  (kind u32))

(import (soa.soa Point) as point_soa)

(define (point [i : i64]) : Point
  (Point (cast i : f32) (cast (* i 2) : f32) (cast (+ i 100) : u32)))

(define (same? [left : Point] [right : Point]) : bool
  (and (= left.x right.x) (= left.y right.y) (= left.kind right.kind)))

;; Every logical record keeps its field association.
(define (records-match? [points : (& points point_soa.Soa)] [count : i64]) : bool
  (let
    [ok : bool (= (point_soa.len points) count)]
    [index : i64 0]
    (while (< index count)
      (unless
        (same? (point_soa.get points index) (point index))
        (set! ok false))
      (set! index (+ index 1)))
    ok))

;; Field views are contiguous, live-prefix-sized, and alias the record data.
(define (views-match? [points : (& points point_soa.Soa)]) : bool
  (let
    [xs (point_soa.x-view points)]
    [ys (point_soa.y-view points)]
    [kinds (point_soa.kind-view points)]
    [count : i64 (point_soa.len points)]
    [ok : bool
      (and (= (length xs) count) (= (length ys) count) (= (length kinds) count))]
    [index : i64 0]
    (while (< index count)
      (let
        [expected : Point (point_soa.get points index)]
        (unless
          (and
            (= (array-ref xs index) expected.x)
            (= (array-ref ys index) expected.y)
            (= (array-ref kinds index) expected.kind))
          (set! ok false)))
      (set! index (+ index 1)))
    ok))

(define (round-trip [count : i64]) : bool
  (let
    [records : (Array Point 37) (make-array Point 37)]
    [copy : (Array Point 37) (make-array Point 37)]
    [index : i64 0]
    [points : point_soa.Soa (point_soa.with-capacity 0)]
    (while (< index count)
      (set! (array-ref records index) (point index))
      (set! index (+ index 1)))
    (point_soa.extend-from-slice! points (slice-view records 0 count))
    (point_soa.copy-to-slice! (& points) (slice-mut-view copy 0 count))
    (set! index 0)
    (let
      [ok : bool (records-match? (& points) count)]
      (while (< index count)
        (unless (same? (array-ref copy index) (point index)) (set! ok false))
        (set! index (+ index 1)))
      (and ok (views-match? (& points))))))

(define (main) : i64
  (let
    [points : point_soa.Soa (point_soa.new)]
    [index : i64 0]
    [score : i64 0]
    (when
      (and (= (point_soa.len (& points)) 0) (views-match? (& points)))
      (+= score 1))
    ;; Grow past the initial capacity of four.
    (while (< index 10)
      (point_soa.push! points (point index))
      (set! index (+ index 1)))
    (when (records-match? (& points) 10) (+= score 1))
    (when (views-match? (& points)) (+= score 1))
    (point_soa.set! points 3 (Point 7.5 8.5 (cast 9 : u32)))
    (when
      (same? (point_soa.get (& points) 3) (Point 7.5 8.5 (cast 9 : u32)))
      (+= score 1))
    (when (same? (point_soa.get (& points) 4) (point 4)) (+= score 1))
    ;; Mutation through a field view is visible to record reads.
    (let
      [ys (point_soa.y-view-mut (&mut points))]
      (set! (array-ref ys 5) 42.0))
    (when (= (point_soa.get (& points) 5).y 42.0) (+= score 1))
    (when (views-match? (& points)) (+= score 1))
    (when (round-trip 0) (+= score 1))
    (when (round-trip 1) (+= score 1))
    (when (round-trip 37) (+= score 1))
    (+ score 32)))