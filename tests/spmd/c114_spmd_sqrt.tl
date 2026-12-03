;; A `foreach` sqrt of a varying value runs as packed sqrt lanes (#7009). Each
;; lane must match scalar `sqrtss`/`sqrtsd` bit for bit, including signed zero,
;; infinities, NaN payloads, denormals and negative inputs, and a length that
;; is not a multiple of any gang width exercises the tail lanes.
(import stdlib.math)

(define (sqrt32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-sqrt (array-ref xs i)))))

(define (sqrt64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-sqrt (array-ref xs i)))))

(define (hypot32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [ys : (& ys (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (let
        [x : f32 (array-ref xs i)]
        [y : f32 (array-ref ys i)]
        (math.f32-sqrt (+ (* x x) (* y y)))))))

(define (special32 [i : i64]) : f32
  (match (% i 16)
    [0 (ann 0.0 : f32)]
    [1 (ann -0.0 : f32)]
    [2 (math.f32-positive-infinity)]
    [3 (- (ann 0.0 : f32) (math.f32-positive-infinity))]
    [4 (math.f32-quiet-nan)]
    [5 (math.f32-from-bits (cast 0x7fa12345 : u32))]
    [6 (math.f32-from-bits (cast 0xffc00001 : u32))]
    [7 (math.f32-from-bits (cast 1 : u32))]
    [8 (math.f32-from-bits (cast 0x007fffff : u32))]
    [9 (math.f32-from-bits (cast 0x80000001 : u32))]
    [10 (ann -1.0 : f32)]
    [11 (ann 2.0 : f32)]
    [12 (math.f32-from-bits (cast 0x7f7fffff : u32))]
    [13 (math.f32-from-bits (cast 0x00800000 : u32))]
    [14 (ann 0.3 : f32)]
    [_ (cast (* i 7919) : f32)]))

(define (special64 [i : i64]) : f64
  (match (% i 16)
    [0 0.0]
    [1 -0.0]
    [2 (math.f64-positive-infinity)]
    [3 (- 0.0 (math.f64-positive-infinity))]
    [4 (math.f64-quiet-nan)]
    [5 (math.f64-from-bits (cast 0x7ff4000000012345 : u64))]
    [6 (math.f64-from-bits (cast 0xfff8000000000001 : u64))]
    [7 (math.f64-from-bits (cast 1 : u64))]
    [8 (math.f64-from-bits (cast 0x000fffffffffffff : u64))]
    [9 (math.f64-from-bits (cast 0x8000000000000001 : u64))]
    [10 -1.0]
    [11 2.0]
    [12 (math.f64-from-bits (cast 0x7fefffffffffffff : u64))]
    [13 (math.f64-from-bits (cast 0x0010000000000000 : u64))]
    [14 0.3]
    [_ (cast (* i 7919) : f64)]))

(define (main) : i64
  (let
    [n : i64 37]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [ys32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [out32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [hyp32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [out64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [i : i64 0]
    (while (< i n)
      (set! (array-ref xs32 i) (special32 i))
      (set! (array-ref ys32 i) (special32 (+ i 5)))
      (set! (array-ref xs64 i) (special64 i))
      (+= i 1))
    (sqrt32-map (& xs32) (&mut out32) n)
    (sqrt64-map (& xs64) (&mut out64) n)
    (hypot32-map (& xs32) (& ys32) (&mut hyp32) n)
    (set! i 0)
    (while (< i n)
      (let
        [x : f32 (array-ref xs32 i)]
        [y : f32 (array-ref ys32 i)]
        (when
          (!=
            (math.f32-to-bits (array-ref out32 i))
            (math.f32-to-bits (math.f32-sqrt x)))
          (return 1))
        (when
          (!=
            (math.f64-to-bits (array-ref out64 i))
            (math.f64-to-bits (math.f64-sqrt (array-ref xs64 i))))
          (return 2))
        (when
          (!=
            (math.f32-to-bits (array-ref hyp32 i))
            (math.f32-to-bits (math.f32-sqrt (+ (* x x) (* y y)))))
          (return 3)))
      (+= i 1))
    42))