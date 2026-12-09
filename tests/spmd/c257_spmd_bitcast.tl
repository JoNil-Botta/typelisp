;; Packed equal-width float<->bits bitcast lowering (#10959): `f64<->u64` and
;; `f32<->u32` (including `math.f64-abs`, `math.f32-abs`, `math.f64-copy-sign`,
;; `math.f32-copy-sign`, direct round-trips, cross-type array maps, and
;; mixed float/integer binops sharing operands). Compares bit for bit against
;; scalar reference across special IEEE-754 values and empty/sub-gang/exact/
;; multi-gang+tail lengths.
(import stdlib.math)

(define (abs64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-abs (array-ref xs i)))))

(define (abs32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-abs (array-ref xs i)))))

(define (copysign64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f64-copy-sign (array-ref xs i) (array-ref ys i)))))

(define (copysign32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [ys : (& ys (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f32-copy-sign (array-ref xs i) (array-ref ys i)))))

(define (copysign32-lit-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f32-copy-sign (array-ref xs i) (ann -1.0 : f32)))))

(define (roundtrip64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f64-from-bits
        (bit-xor (math.f64-to-bits (array-ref xs i)) 0x8000000000000000)))))

(define (roundtrip32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f32-from-bits
        (bit-xor (math.f32-to-bits (array-ref xs i)) (cast 0x80000000 : u32))))))

(define (to-bits64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array u64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-to-bits (array-ref xs i)))))

(define (from-bits64-map
  [bs : (& bs (__tl_dyn-array u64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-from-bits (array-ref bs i)))))

(define (to-bits32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array u32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-to-bits (array-ref xs i)))))

(define (from-bits32-map
  [bs : (& bs (__tl_dyn-array u32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-from-bits (array-ref bs i)))))

(define (mixed-add-cse64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f64-from-bits
        (bit-xor
          (math.f64-to-bits (+ (array-ref xs i) (array-ref ys i)))
          (+
            (math.f64-to-bits (array-ref xs i))
            (math.f64-to-bits (array-ref ys i))))))))

(define (special64 [i : i64]) : f64
  (match (% i 16)
    [0 0.0]
    [1 -0.0]
    [2 (math.f64-positive-infinity)]
    [3 (math.f64-negative-infinity)]
    [4 (math.f64-quiet-nan)]
    [5 (math.f64-from-bits (cast 0x7ff4000000012345 : u64))]
    [6 (math.f64-from-bits (cast 0xfff8000000000001 : u64))]
    [7 (math.f64-from-bits (cast 1 : u64))]
    [8 (math.f64-from-bits (cast 0x000fffffffffffff : u64))]
    [9 (math.f64-from-bits (cast 0x8000000000000001 : u64))]
    [10 -1.0]
    [11 2.5]
    [12 (math.f64-from-bits (cast 0x7fefffffffffffff : u64))]
    [13 (math.f64-from-bits (cast 0x8010000000000000 : u64))]
    [14 -0.3]
    [_ (cast (- i 17) : f64)]))

(define (special32 [i : i64]) : f32
  (match (% i 16)
    [0 (ann 0.0 : f32)]
    [1 (ann -0.0 : f32)]
    [2 (math.f32-positive-infinity)]
    [3 (math.f32-negative-infinity)]
    [4 (math.f32-quiet-nan)]
    [5 (math.f32-from-bits (cast 0x7fa12345 : u32))]
    [6 (math.f32-from-bits (cast 0xffc00001 : u32))]
    [7 (math.f32-from-bits (cast 1 : u32))]
    [8 (math.f32-from-bits (cast 0x007fffff : u32))]
    [9 (math.f32-from-bits (cast 0x80000001 : u32))]
    [10 (ann -1.0 : f32)]
    [11 (ann 2.5 : f32)]
    [12 (math.f32-from-bits (cast 0x7f7fffff : u32))]
    [13 (math.f32-from-bits (cast 0x80800000 : u32))]
    [14 (ann -0.3 : f32)]
    [_ (cast (- i 17) : f32)]))

(define (main) : i64
  (let
    [cap : i64 37]
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [ys64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [ys32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [out64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [out32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [bits64 : (__tl_dyn-array u64) (__tl_make-array u64 cap)]
    [bits32 : (__tl_dyn-array u32) (__tl_make-array u32 cap)]
    [sizes : (Array i64 12) (array 0 1 2 3 4 5 7 8 9 16 17 37)]
    [sentinel64 : f64 99.0]
    [sentinel32 : f32 (ann 99.0 : f32)]
    [sentinel-u64 : u64 (cast 0xdeadbeef12345678 : u64)]
    [sentinel-u32 : u32 (cast 0xdeadbeef : u32)]
    [i : i64 0]
    [si : i64 0]
    (while (< i cap)
      (set! (array-ref xs64 i) (special64 i))
      (set! (array-ref ys64 i) (special64 (+ i 3)))
      (set! (array-ref xs32 i) (special32 i))
      (set! (array-ref ys32 i) (special32 (+ i 3)))
      (+= i 1))
    (while (< si (array-length sizes))
      (let
        [n : i64 (array-ref sizes si)]
        ;; f64 abs
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out64 i) sentinel64)
          (+= i 1))
        (abs64-map (& xs64) (&mut out64) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f64
              (if (< i n)
                (math.f64-abs (array-ref xs64 i))
                sentinel64)]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 1)))
          (+= i 1))
        ;; f32 abs
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out32 i) sentinel32)
          (+= i 1))
        (abs32-map (& xs32) (&mut out32) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f32
              (if (< i n)
                (math.f32-abs (array-ref xs32 i))
                sentinel32)]
            (when
              (!=
                (math.f32-to-bits (array-ref out32 i))
                (math.f32-to-bits want))
              (return 2)))
          (+= i 1))
        ;; f64 copy-sign
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out64 i) sentinel64)
          (+= i 1))
        (copysign64-map (& xs64) (& ys64) (&mut out64) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f64
              (if (< i n)
                (math.f64-copy-sign (array-ref xs64 i) (array-ref ys64 i))
                sentinel64)]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 3)))
          (+= i 1))
        ;; f32 copy-sign (varying and literal sign)
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out32 i) sentinel32)
          (+= i 1))
        (copysign32-map (& xs32) (& ys32) (&mut out32) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f32
              (if (< i n)
                (math.f32-copy-sign (array-ref xs32 i) (array-ref ys32 i))
                sentinel32)]
            (when
              (!=
                (math.f32-to-bits (array-ref out32 i))
                (math.f32-to-bits want))
              (return 4)))
          (+= i 1))
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out32 i) sentinel32)
          (+= i 1))
        (copysign32-lit-map (& xs32) (&mut out32) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f32
              (if (< i n)
                (math.f32-copy-sign (array-ref xs32 i) (ann -1.0 : f32))
                sentinel32)]
            (when
              (!=
                (math.f32-to-bits (array-ref out32 i))
                (math.f32-to-bits want))
              (return 5)))
          (+= i 1))
        ;; direct round-trips (sign flip)
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out64 i) sentinel64)
          (+= i 1))
        (roundtrip64-map (& xs64) (&mut out64) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f64
              (if (< i n)
                (math.f64-from-bits
                  (bit-xor
                    (math.f64-to-bits (array-ref xs64 i))
                    0x8000000000000000))
                sentinel64)]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 6)))
          (+= i 1))
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out32 i) sentinel32)
          (+= i 1))
        (roundtrip32-map (& xs32) (&mut out32) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f32
              (if (< i n)
                (math.f32-from-bits
                  (bit-xor
                    (math.f32-to-bits (array-ref xs32 i))
                    (cast 0x80000000 : u32)))
                sentinel32)]
            (when
              (!=
                (math.f32-to-bits (array-ref out32 i))
                (math.f32-to-bits want))
              (return 7)))
          (+= i 1))
        ;; direct cross-type to-bits / from-bits arrays
        (set! i 0)
        (while (< i cap)
          (set! (array-ref bits64 i) sentinel-u64)
          (set! (array-ref out64 i) sentinel64)
          (set! (array-ref bits32 i) sentinel-u32)
          (set! (array-ref out32 i) sentinel32)
          (+= i 1))
        (to-bits64-map (& xs64) (&mut bits64) n)
        (from-bits64-map (& bits64) (&mut out64) n)
        (to-bits32-map (& xs32) (&mut bits32) n)
        (from-bits32-map (& bits32) (&mut out32) n)
        (set! i 0)
        (while (< i cap)
          (when
            (!=
              (array-ref bits64 i)
              (if (< i n)
                (math.f64-to-bits (array-ref xs64 i))
                sentinel-u64))
            (return 8))
          (when
            (!=
              (math.f64-to-bits (array-ref out64 i))
              (math.f64-to-bits
                (if (< i n)
                  (array-ref xs64 i)
                  sentinel64)))
            (return 9))
          (when
            (!=
              (array-ref bits32 i)
              (if (< i n)
                (math.f32-to-bits (array-ref xs32 i))
                sentinel-u32))
            (return 10))
          (when
            (!=
              (math.f32-to-bits (array-ref out32 i))
              (math.f32-to-bits
                (if (< i n)
                  (array-ref xs32 i)
                  sentinel32)))
            (return 11))
          (+= i 1))
        ;; cross-type BinOp CSE cache safety (f64 + vs u64 + on same operands)
        (set! i 0)
        (while (< i cap)
          (set! (array-ref out64 i) sentinel64)
          (+= i 1))
        (mixed-add-cse64-map (& xs64) (& ys64) (&mut out64) n)
        (set! i 0)
        (while (< i cap)
          (let
            [want : f64
              (if (< i n)
                (math.f64-from-bits
                  (bit-xor
                    (math.f64-to-bits (+ (array-ref xs64 i) (array-ref ys64 i)))
                    (+
                      (math.f64-to-bits (array-ref xs64 i))
                      (math.f64-to-bits (array-ref ys64 i)))))
                sentinel64)]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 12)))
          (+= i 1)))
      (+= si 1))
    42))