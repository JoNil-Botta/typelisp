;; Clean scalar fallback for mismatched-width float<->bits bitcasts under
;; casts, inlined helpers, and inner width-changing annotations/casts.
;; Kept separate from `c257_spmd_bitcast_fallback.tl`, which defines a
;; top-level `__tl_float_to_bits` shadow for its intrinsic-provenance test.
(import stdlib.math)

(define (helper-f64-one-bits) : u64
  (__tl_float_to_bits 1.0))

(define (helper-f32-sum-bits [x : f32]) : u32
  (__tl_float_to_bits (+ x (ann 2.0 : f32))))

(define (cast-to-bits-f64-as-u32-map
  [out : (&mut out (__tl_dyn-array u32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (cast (__tl_float_to_bits 1.0) : u32))))

(define (cast-to-bits-f32-sum-as-u64-map
  [out : (&mut out (__tl_dyn-array u64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (cast (__tl_float_to_bits (+ (ann 1.0 : f32) (ann 2.0 : f32))) : u64))))

(define (cast-helper-f64-one-as-u32-map
  [out : (&mut out (__tl_dyn-array u32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (cast (helper-f64-one-bits) : u32))))

(define (cast-helper-f32-sum-as-u64-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array u64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (cast (helper-f32-sum-bits (array-ref xs i)) : u64))))

(define (cast-from-bits-u64-as-f32-map
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (cast (__tl_float_from_bits (cast 0x3ff0000000000000 : u64)) : f32))))

(define (cast-from-bits-u32-as-f64-map
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (cast (__tl_float_from_bits (cast 0x3fc00000 : u32)) : f64))))

(define (from-bits-u32-wrap-cast-u64-map
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (__tl_float_from_bits
        (cast (+ (ann 0xffffffff : u32) (ann 1 : u32)) : u64)))))

(define (from-bits-u64-shr-cast-u32-map
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (__tl_float_from_bits
        (cast (shr (cast 0x3ff0000000000000 : u64) (cast 32 : u64)) : u32)))))

(define (from-bits-cast-to-bits-f64-as-u32-map
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (__tl_float_from_bits (cast (__tl_float_to_bits 1.0) : u32)))))

(define (from-bits-i64-shr-hi-cast-u32-map
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (__tl_float_from_bits
        (let
          [x : i64 0x100000000]
          (cast (shr x 1) : u32))))))

(define (from-bits-i64-shr32-cast-u32-map
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (__tl_float_from_bits
        (let
          [x : i64 0x3ff0000000000000]
          (cast (shr x 32) : u32))))))

(define (from-bits-shr-neg1-cast-u64-map
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (__tl_float_from_bits (cast (shr -1 1) : u64)))))

(define (from-bits-shr-neg1-cast-u32-map
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (__tl_float_from_bits (cast (shr -1 1) : u32)))))

(define (from-bits-let-u32-wrap-cast-u64-map
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (__tl_float_from_bits
        (let
          [a : u32 0xffffffff]
          [b : u32 (+ a 1)]
          (cast b : u64))))))

(define (cast-i32-shr-hi-as-u8-map
  [out : (&mut out (__tl_dyn-array u8))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (cast (shr 0x100 1) : u8))))

(define (cast-i32-shr8-as-u8-map
  [out : (&mut out (__tl_dyn-array u8))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (cast (shr 0x100 8) : u8))))

(define (main) : i64
  (let
    [n : i64 17]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [out32 : (__tl_dyn-array u32) (__tl_make-array u32 n)]
    [out64 : (__tl_dyn-array u64) (__tl_make-array u64 n)]
    [outu8 : (__tl_dyn-array u8) (__tl_make-array u8 n)]
    [outf32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [outf64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [i : i64 0]
    (while (< i n)
      (set! (array-ref xs32 i) (cast (- i 5) : f32))
      (+= i 1))
    (cast-to-bits-f64-as-u32-map (&mut out32) n)
    (set! i 0)
    (while (< i n)
      (when (!= (array-ref out32 i) (cast 0 : u32)) (return 1))
      (+= i 1))
    (cast-to-bits-f32-sum-as-u64-map (&mut out64) n)
    (set! i 0)
    (while (< i n)
      (when (!= (array-ref out64 i) (cast 0x40400000 : u64)) (return 2))
      (+= i 1))
    (cast-helper-f64-one-as-u32-map (&mut out32) n)
    (set! i 0)
    (while (< i n)
      (when (!= (array-ref out32 i) (cast 0 : u32)) (return 3))
      (+= i 1))
    (cast-helper-f32-sum-as-u64-map (& xs32) (&mut out64) n)
    (set! i 0)
    (while (< i n)
      (let
        [want : u64 (cast (helper-f32-sum-bits (array-ref xs32 i)) : u64)]
        (when (!= (array-ref out64 i) want) (return 4)))
      (+= i 1))
    (cast-from-bits-u64-as-f32-map (&mut outf32) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref outf32 i)) (cast 0x3f800000 : u32))
        (return 5))
      (+= i 1))
    (cast-from-bits-u32-as-f64-map (&mut outf64) n)
    (set! i 0)
    (while (< i n)
      (when
        (!=
          (math.f64-to-bits (array-ref outf64 i))
          (cast 0x3ff8000000000000 : u64))
        (return 6))
      (+= i 1))
    (from-bits-u32-wrap-cast-u64-map (&mut outf64) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f64-to-bits (array-ref outf64 i)) (cast 0 : u64))
        (return 7))
      (+= i 1))
    (from-bits-u64-shr-cast-u32-map (&mut outf32) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref outf32 i)) (cast 0x3ff00000 : u32))
        (return 8))
      (+= i 1))
    (from-bits-cast-to-bits-f64-as-u32-map (&mut outf32) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref outf32 i)) (cast 0 : u32))
        (return 9))
      (+= i 1))
    (from-bits-i64-shr-hi-cast-u32-map (&mut outf32) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref outf32 i)) (cast 0x80000000 : u32))
        (return 10))
      (+= i 1))
    (from-bits-i64-shr32-cast-u32-map (&mut outf32) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref outf32 i)) (cast 0x3ff00000 : u32))
        (return 11))
      (+= i 1))
    (from-bits-shr-neg1-cast-u64-map (&mut outf64) n)
    (set! i 0)
    (while (< i n)
      (when
        (!=
          (math.f64-to-bits (array-ref outf64 i))
          (cast 0xffffffffffffffff : u64))
        (return 12))
      (+= i 1))
    (from-bits-shr-neg1-cast-u32-map (&mut outf32) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref outf32 i)) (cast 0xffffffff : u32))
        (return 13))
      (+= i 1))
    (from-bits-let-u32-wrap-cast-u64-map (&mut outf64) n)
    (set! i 0)
    (while (< i n)
      (when
        (!= (math.f64-to-bits (array-ref outf64 i)) (cast 0 : u64))
        (return 14))
      (+= i 1))
    (cast-i32-shr-hi-as-u8-map (&mut outu8) n)
    (set! i 0)
    (while (< i n)
      (when (!= (array-ref outu8 i) (cast 128 : u8)) (return 15))
      (+= i 1))
    (cast-i32-shr8-as-u8-map (&mut outu8) n)
    (set! i 0)
    (while (< i n)
      (when (!= (array-ref outu8 i) (cast 1 : u8)) (return 16))
      (+= i 1))
    42))