;; #10788: a Copy aggregate whose leaves are all scalars allocates nothing in
;; the active arena, at any size: it is built in the caller's frame. Built or
;; returned by a call inside `with-arena`, it passes by value, leaves the arena
;; and stores into an outer place exactly as a two-word value does.
(defstruct Pair
  (first i64)
  (second i64))

(defstruct Triple
  (a i64)
  (b i64)
  (c i64))

(defstruct Nested
  (inner Triple)
  (extra (Tuple i64 i64)))

(defenum Shape
  (Empty)
  (Box Triple))

(define (make-pair [n : i64]) : Pair
  (Pair n 1))

(define (make-triple [n : i64]) : Triple
  (Triple 1 2 n))

(define (make-nested) : Nested
  (Nested (Triple 1 2 3) (tuple 4 5)))

(define (pair-second [p : Pair]) : i64
  p.second)

(define (triple-c [t : Triple]) : i64
  t.c)

(define (nested-sum [n : Nested]) : i64
  (+ n.inner.c (tuple-ref n.extra 1)))

(define (shape-c [s : Shape]) : i64
  (match s
    [Shape.Empty 1]
    [(Shape.Box t) t.c]))

(define (by-value) : i64
  (with-arena
    scratch
    (+
      (pair-second (make-pair 7))
      (pair-second (Pair 2 1))
      (triple-c (make-triple 3))
      (triple-c (Triple 1 2 3))
      (nested-sum (make-nested))
      (shape-c (Shape.Box (Triple 1 2 3)))
      (shape-c Shape.Empty)
      (shape-c (Shape.Empty)))))

(define (escapes) : i64
  (let
    [out : Triple (with-arena scratch (make-triple 5))]
    [built : Triple (with-arena scratch (Triple 0 0 6))]
    [stored : Triple (Triple 0 0 0)]
    [empty : Shape (with-arena scratch Shape.Empty)]
    [empty-call : Shape (with-arena scratch (Shape.Empty))]
    (with-arena scratch (set! stored (make-triple 7)))
    (+ out.c built.c stored.c (shape-c empty) (shape-c empty-call))))

(define (main) : i64
  ;; 1 + 1 + 3 + 3 + 8 + 3 + 1 + 1 = 21; 5 + 6 + 7 + 1 + 1 = 20; 21 + 20 + 1 = 42.
  (+ (by-value) (escapes) 1))