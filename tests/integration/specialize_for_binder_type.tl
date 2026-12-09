;; An owned `for` binder's type is type syntax: specialization substitutes a
;; comptime type parameter there with its binding instead of rejecting it as
;; a runtime use (#8783). Value parameters keep the value substitution only
;; in an array length, and a primitive type name stays primitive.
(import stdlib.vector)
(import (vector.vector i64) as i64v)

(defstruct Point
  (x i64)
  (y i64))

(define (typed-sum [comptime T : type]) : i64
  (let
    [items : (Array i64 2) (array 10 20)]
    [total : i64 0]
    (for [x : T items]
      (set! total (+ total (cast x : i64))))
    total))

(define (concrete-sum) : i64
  (let
    [items : (Array i64 2) (array 10 20)]
    [total : i64 0]
    (for [x : i64 items]
      (set! total (+ total x)))
    total))

(define (nested-rows [comptime T : type] [comptime n : i64]) : i64
  (let
    [items : (Array (Array i64 3) 2) (array (array 1 2 3) (array 4 5 6))]
    [total : i64 0]
    (for [row : (Array T n) items]
      (for [item : T row]
        (set! total (+ total (cast item : i64)))))
    total))

(define (struct-elements [comptime T : type]) : i64
  (let
    [items : (Array Point 2) (array (Point 1 2) (Point 3 4))]
    [total : i64 0]
    (for [p : T items]
      (set! total (+ total (* p.x p.y))))
    total))

(define (vector-elements [comptime T : type]) : i64
  (let
    [first : i64v.Vec (i64v.new)]
    [second : i64v.Vec (i64v.new)]
    (i64v.push! first 5)
    (i64v.push! second 6)
    (i64v.push! second 7)
    (let
      [items (array first second)]
      [total : i64 0]
      (for [v : T items]
        (set! total (+ total (i64v.len (& v)))))
      total)))

(define (forwarded [comptime T : type]) : i64
  (+ (typed-sum (type T)) (struct-elements (type Point))))

(define (value-name [comptime i64 : i64]) : i64
  (let
    [items : (Array i64 2) (array 10 20)]
    [total : i64 0]
    (for [item : i64 items]
      (set! total (+ total item)))
    (+ total i64)))

(define (main) : i64
  (if (and
    (= (typed-sum (type i64)) 30)
    (= (concrete-sum) 30)
    (= (nested-rows (type i64) 3) 21)
    (= (struct-elements (type Point)) 14)
    (= (vector-elements (type i64v.Vec)) 3)
    (= (forwarded (type i64)) 44)
    (= (value-name 3) 33))
    42
    1))