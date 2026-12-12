;; Each of these maps must retain a predicated SSE2 remainder.
(import stdlib.math)

(define (guarded
  [a : (& (Slice f32))]
  [b : (& (Slice f32))]
  [c : (& (Slice f32))]
  [out : (&mut (Slice f32))]
  [other : (&mut (Slice f32))]
  [n : i64]) : unit
  ;; Too few distinct loads, even though there are three reads.
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (+ (+ (array-ref a i) (array-ref a i)) (array-ref a i))))
  ;; More arithmetic than distinct loads and stores.
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (+
        (* (- (array-ref a i) (array-ref c i)) (array-ref b i))
        (* (array-ref c i) (+ (array-ref a i) (array-ref c i))))))
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f32-sqrt (+ (+ (array-ref a i) (array-ref b i)) (array-ref c i)))))
  ;; An identity shuffle is erased from the SSE2 vector plan.
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (spmd-shuffle
        (+ (+ (array-ref a i) (array-ref b i)) (array-ref c i))
        (program-index))))
  (foreach
    ([i : i64 0 n])
    (begin
      (set!
        (array-ref out i)
        (+ (+ (array-ref a i) (array-ref b i)) (array-ref c i)))
      (set! (array-ref other i) (array-ref a i)))))

;; The row preheader has already proved all the view bounds.
(define (rows
  [a : (& (__tl_dyn-array f32))]
  [b : (& (__tl_dyn-array f32))]
  [c : (& (__tl_dyn-array f32))]
  [out : (&mut (__tl_dyn-array f32))]
  [height : i64]
  [width : i64]) : unit
  (foreach
    ([y : i64 0 height] [x : i64 0 width])
    (set!
      (array-ref out (+ (* y width) x))
      (+
        (+ (array-ref a (+ (* y width) x)) (array-ref b (+ (* y width) x)))
        (array-ref c (+ (* y width) x))))))

(define (main) : i64
  (let
    [a (make-array f32 7)]
    [out (make-array f32 7)]
    [other (make-array f32 7)]
    [src (__tl_make-array f32 14)]
    [dst (__tl_make-array f32 14)]
    (guarded (& a) (& a) (& a) (&mut out) (&mut other) 7)
    (rows (& src) (& src) (& src) (&mut dst) 2 7)
    42))