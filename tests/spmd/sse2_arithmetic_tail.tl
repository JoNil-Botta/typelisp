;; A single store over distinct inputs keeps native full gangs. Check each
;; remainder bit for bit, including both sides of the output subview. Exit 42.
(import stdlib.math)
(import stdlib.iterator)

(define (difference
  [a : (& (Slice f32))]
  [b : (& (Slice f32))]
  [c : (& (Slice f32))]
  [out : (&mut (Slice f32))]
  [start : i64]
  [end : i64]) : unit
  (foreach
    ([i : i64 start end])
    (set!
      (array-ref out i)
      (- (+ (array-ref a i) (array-ref b i)) (array-ref c i)))))

(define (product
  [a : (& (Slice f64))]
  [b : (& (Slice f64))]
  [c : (& (Slice f64))]
  [out : (&mut (Slice f64))]
  [end : i64]) : unit
  (foreach
    ([i : i64 0 end])
    (set!
      (array-ref out i)
      (* (* (array-ref a i) (array-ref b i)) (array-ref c i)))))

;; Two distinct loads plus one store pay for three arithmetic operations.
(define (pair-product
  [x : (& (Slice f32))]
  [y : (& (Slice f32))]
  [out : (&mut (Slice f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (*
        (- (array-ref x i) (array-ref y i))
        (+ (array-ref x i) (array-ref y i))))))

(define (check [start : i64] [n : i64]) : bool
  (let
    [a (make-array f32 20)]
    [b (make-array f32 20)]
    [c (make-array f32 20)]
    [out (make-array f32 20)]
    [pair (make-array f32 20)]
    [x (make-array f64 20)]
    [y (make-array f64 20)]
    [z (make-array f64 20)]
    [dst (make-array f64 20)]
    (for [i (iterator.range 0 20)]
      (set!
        (array-ref a i)
        (match (% i 5)
          [0 (math.f32-from-bits (cast 0x7fc01234 : u32))]
          [1 (ann -0.0 : f32)]
          [2 (math.f32-from-bits (cast 1 : u32))]
          [3 (math.f32-positive-infinity)]
          [_ (ann 16777216.0 : f32)]))
      (set!
        (array-ref b i)
        (if (<= (% i 5) 2)
          (ann -0.0 : f32)
          (ann 1.0 : f32)))
      (set!
        (array-ref c i)
        (if (= (% i 5) 4)
          (ann 16777216.0 : f32)
          (ann 0.0 : f32)))
      (set! (array-ref out i) (ann -7.0 : f32))
      (set!
        (array-ref x i)
        (if (= (% i 2) 0)
          -0.0
          (cast i : f64)))
      (set! (array-ref y i) 0.1)
      (set! (array-ref z i) 0.3)
      (set! (array-ref dst i) -9.0))
    (difference
      (slice-view a (cfg bad-offset -1 1) n)
      (slice-view b 1 (cfg short-input 8 (+ n 1)))
      (slice-view c 1 (cfg bad-length -1 19))
      (slice-mut-view out 2 (cfg short-output 8 n))
      (cfg bad-start -1 start)
      n)
    (product (& x) (& y) (& z) (&mut dst) n)
    (pair-product (& a) (& b) (&mut pair) n)
    (for [i (iterator.range 0 20)]
      (let
        [j (- i 1)]
        [expected : f32
          (if (and (>= i (+ start 2)) (< i (+ n 2)))
            (- (+ (array-ref a j) (array-ref b j)) (array-ref c j))
            (ann -7.0 : f32))]
        [expected64 : f64
          (if (< i n)
            (* (* (array-ref x i) (array-ref y i)) (array-ref z i))
            -9.0)]
        [expected-pair : f32
          (if (< i n)
            (*
              (- (array-ref a i) (array-ref b i))
              (+ (array-ref a i) (array-ref b i)))
            (ann 0.0 : f32))]
        (unless
          (and
            (=
              (math.f32-to-bits (array-ref pair i))
              (math.f32-to-bits expected-pair))
            (= (math.f32-to-bits (array-ref out i)) (math.f32-to-bits expected))
            (=
              (math.f64-to-bits (array-ref dst i))
              (math.f64-to-bits expected64)))
          (return false))))
    true))

(define (main) : i64
  (for [n (iterator.range 0 18)]
    (unless (and (check 0 n) (check 1 n)) (return 1)))
  42)