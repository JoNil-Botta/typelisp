;; `stdlib.math` floor, ceil, trunc and round inside `foreach` (#8352). The
;; boundary values below are checked against fixed expected bits in scalar
;; code and in a `foreach`; then every lane over the shared oracle inputs,
;; partial tails and masked lanes must match the scalar call bit for bit,
;; including the sign of zero and NaN payloads.
(import stdlib.math)
(import spmd_math_oracle as oracle)

(oracle.unary-fill floor64 f64 f64 math.f64-floor)

(oracle.unary-fill ceil64 f64 f64 math.f64-ceil)

(oracle.unary-fill trunc64 f64 f64 math.f64-trunc)

(oracle.unary-fill round64 f64 f64 math.f64-round)

(oracle.unary-fill floor32 f32 f32 math.f32-floor)

(oracle.unary-fill ceil32 f32 f32 math.f32-ceil)

(oracle.unary-fill trunc32 f32 f32 math.f32-trunc)

(oracle.unary-fill round32 f32 f32 math.f32-round)

;: Binary64 input bits with the floor, ceil, trunc and round result bits.
(defstruct Golden64
  (input u64)
  (floor u64)
  (ceil u64)
  (trunc u64)
  (round u64))

;: Binary32 `Golden64`.
(defstruct Golden32
  (input u32)
  (floor u32)
  (ceil u32)
  (trunc u32)
  (round u32))

(define golden64 : (Array Golden64 25)
  (array
    ;; +0
    (Golden64
      0x0000000000000000
      0x0000000000000000
      0x0000000000000000
      0x0000000000000000
      0x0000000000000000)
    ;; -0
    (Golden64
      0x8000000000000000
      0x8000000000000000
      0x8000000000000000
      0x8000000000000000
      0x8000000000000000)
    ;; 0.5
    (Golden64
      0x3fe0000000000000
      0x0000000000000000
      0x3ff0000000000000
      0x0000000000000000
      0x3ff0000000000000)
    ;; -0.5
    (Golden64
      0xbfe0000000000000
      0xbff0000000000000
      0x8000000000000000
      0x8000000000000000
      0xbff0000000000000)
    ;; 1.5
    (Golden64
      0x3ff8000000000000
      0x3ff0000000000000
      0x4000000000000000
      0x3ff0000000000000
      0x4000000000000000)
    ;; -1.5
    (Golden64
      0xbff8000000000000
      0xc000000000000000
      0xbff0000000000000
      0xbff0000000000000
      0xc000000000000000)
    ;; 2.5
    (Golden64
      0x4004000000000000
      0x4000000000000000
      0x4008000000000000
      0x4000000000000000
      0x4008000000000000)
    ;; -2.5
    (Golden64
      0xc004000000000000
      0xc008000000000000
      0xc000000000000000
      0xc000000000000000
      0xc008000000000000)
    ;; 0.49999999999999994
    (Golden64
      0x3fdfffffffffffff
      0x0000000000000000
      0x3ff0000000000000
      0x0000000000000000
      0x0000000000000000)
    ;; -0.49999999999999994
    (Golden64
      0xbfdfffffffffffff
      0xbff0000000000000
      0x8000000000000000
      0x8000000000000000
      0x8000000000000000)
    ;; 2^52 - 0.5
    (Golden64
      0x432fffffffffffff
      0x432ffffffffffffe
      0x4330000000000000
      0x432ffffffffffffe
      0x4330000000000000)
    ;; -(2^52 - 0.5)
    (Golden64
      0xc32fffffffffffff
      0xc330000000000000
      0xc32ffffffffffffe
      0xc32ffffffffffffe
      0xc330000000000000)
    ;; 2^52
    (Golden64
      0x4330000000000000
      0x4330000000000000
      0x4330000000000000
      0x4330000000000000
      0x4330000000000000)
    ;; 2^52 + 1
    (Golden64
      0x4330000000000001
      0x4330000000000001
      0x4330000000000001
      0x4330000000000001
      0x4330000000000001)
    ;; largest finite
    (Golden64
      0x7fefffffffffffff
      0x7fefffffffffffff
      0x7fefffffffffffff
      0x7fefffffffffffff
      0x7fefffffffffffff)
    (Golden64
      0xffefffffffffffff
      0xffefffffffffffff
      0xffefffffffffffff
      0xffefffffffffffff
      0xffefffffffffffff)
    ;; smallest subnormal
    (Golden64
      0x0000000000000001
      0x0000000000000000
      0x3ff0000000000000
      0x0000000000000000
      0x0000000000000000)
    (Golden64
      0x8000000000000001
      0xbff0000000000000
      0x8000000000000000
      0x8000000000000000
      0x8000000000000000)
    ;; -0.3
    (Golden64
      0xbfd3333333333333
      0xbff0000000000000
      0x8000000000000000
      0x8000000000000000
      0x8000000000000000)
    ;; -0.7
    (Golden64
      0xbfe6666666666666
      0xbff0000000000000
      0x8000000000000000
      0x8000000000000000
      0xbff0000000000000)
    ;; -(1 - 2^-53)
    (Golden64
      0xbfefffffffffffff
      0xbff0000000000000
      0x8000000000000000
      0x8000000000000000
      0xbff0000000000000)
    ;; -inf
    (Golden64
      0xfff0000000000000
      0xfff0000000000000
      0xfff0000000000000
      0xfff0000000000000
      0xfff0000000000000)
    ;; signaling NaN
    (Golden64
      0x7ff4000000000000
      0x7ff4000000000000
      0x7ff4000000000000
      0x7ff4000000000000
      0x7ff4000000000000)
    ;; quiet NaN
    (Golden64
      0xfffc000000000001
      0xfffc000000000001
      0xfffc000000000001
      0xfffc000000000001
      0xfffc000000000001)
    ;; -(2^52 + 1)
    (Golden64
      0xc330000000000001
      0xc330000000000001
      0xc330000000000001
      0xc330000000000001
      0xc330000000000001)))
(define golden32 : (Array Golden32 24)
  (array
    ;; +0
    (Golden32
      (cast 0x00000000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x00000000 : u32))
    ;; -0
    (Golden32
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32))
    ;; 0.5
    (Golden32
      (cast 0x3f000000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x3f800000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x3f800000 : u32))
    ;; -0.5
    (Golden32
      (cast 0xbf000000 : u32)
      (cast 0xbf800000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0xbf800000 : u32))
    ;; 1.5
    (Golden32
      (cast 0x3fc00000 : u32)
      (cast 0x3f800000 : u32)
      (cast 0x40000000 : u32)
      (cast 0x3f800000 : u32)
      (cast 0x40000000 : u32))
    ;; -1.5
    (Golden32
      (cast 0xbfc00000 : u32)
      (cast 0xc0000000 : u32)
      (cast 0xbf800000 : u32)
      (cast 0xbf800000 : u32)
      (cast 0xc0000000 : u32))
    ;; 2.5
    (Golden32
      (cast 0x40200000 : u32)
      (cast 0x40000000 : u32)
      (cast 0x40400000 : u32)
      (cast 0x40000000 : u32)
      (cast 0x40400000 : u32))
    ;; -2.5
    (Golden32
      (cast 0xc0200000 : u32)
      (cast 0xc0400000 : u32)
      (cast 0xc0000000 : u32)
      (cast 0xc0000000 : u32)
      (cast 0xc0400000 : u32))
    ;; 0.49999997
    (Golden32
      (cast 0x3effffff : u32)
      (cast 0x00000000 : u32)
      (cast 0x3f800000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x00000000 : u32))
    ;; 2^23 - 0.5
    (Golden32
      (cast 0x4affffff : u32)
      (cast 0x4afffffe : u32)
      (cast 0x4b000000 : u32)
      (cast 0x4afffffe : u32)
      (cast 0x4b000000 : u32))
    ;; -(2^23 - 0.5)
    (Golden32
      (cast 0xcaffffff : u32)
      (cast 0xcb000000 : u32)
      (cast 0xcafffffe : u32)
      (cast 0xcafffffe : u32)
      (cast 0xcb000000 : u32))
    ;; 2^23
    (Golden32
      (cast 0x4b000000 : u32)
      (cast 0x4b000000 : u32)
      (cast 0x4b000000 : u32)
      (cast 0x4b000000 : u32)
      (cast 0x4b000000 : u32))
    ;; 2^23 + 1
    (Golden32
      (cast 0x4b000001 : u32)
      (cast 0x4b000001 : u32)
      (cast 0x4b000001 : u32)
      (cast 0x4b000001 : u32)
      (cast 0x4b000001 : u32))
    ;; largest finite
    (Golden32
      (cast 0x7f7fffff : u32)
      (cast 0x7f7fffff : u32)
      (cast 0x7f7fffff : u32)
      (cast 0x7f7fffff : u32)
      (cast 0x7f7fffff : u32))
    (Golden32
      (cast 0xff7fffff : u32)
      (cast 0xff7fffff : u32)
      (cast 0xff7fffff : u32)
      (cast 0xff7fffff : u32)
      (cast 0xff7fffff : u32))
    ;; smallest subnormal
    (Golden32
      (cast 0x00000001 : u32)
      (cast 0x00000000 : u32)
      (cast 0x3f800000 : u32)
      (cast 0x00000000 : u32)
      (cast 0x00000000 : u32))
    (Golden32
      (cast 0x80000001 : u32)
      (cast 0xbf800000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32))
    ;; -0.3
    (Golden32
      (cast 0xbe99999a : u32)
      (cast 0xbf800000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32))
    ;; -0.7
    (Golden32
      (cast 0xbf333333 : u32)
      (cast 0xbf800000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0xbf800000 : u32))
    ;; -(1 - 2^-24)
    (Golden32
      (cast 0xbf7fffff : u32)
      (cast 0xbf800000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0xbf800000 : u32))
    ;; -inf
    (Golden32
      (cast 0xff800000 : u32)
      (cast 0xff800000 : u32)
      (cast 0xff800000 : u32)
      (cast 0xff800000 : u32)
      (cast 0xff800000 : u32))
    ;; signaling NaN
    (Golden32
      (cast 0x7fa00000 : u32)
      (cast 0x7fa00000 : u32)
      (cast 0x7fa00000 : u32)
      (cast 0x7fa00000 : u32)
      (cast 0x7fa00000 : u32))
    ;; quiet NaN
    (Golden32
      (cast 0xffe00001 : u32)
      (cast 0xffe00001 : u32)
      (cast 0xffe00001 : u32)
      (cast 0xffe00001 : u32)
      (cast 0xffe00001 : u32))
    ;; -0.49999997
    (Golden32
      (cast 0xbeffffff : u32)
      (cast 0xbf800000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32)
      (cast 0x80000000 : u32))))

;: Result bits of `row` in `column`: 1 floor, 2 ceil, 3 trunc, 4 round.
(define (golden64-want [row : Golden64] [column : i64]) : u64
  (match column
    [1 row.floor]
    [2 row.ceil]
    [3 row.trunc]
    [_ row.round]))

;: Binary32 `golden64-want`.
(define (golden32-want [row : Golden32] [column : i64]) : u32
  (match column
    [1 row.floor]
    [2 row.ceil]
    [3 row.trunc]
    [_ row.round]))

;: Index of the first binary64 golden row whose scalar or `fill` result in
;: `column` differs, plus one, or 0.
(define (golden64-errors
  [fill
    : (->
      (& a (__tl_dyn-array f64))
      (&mut o (__tl_dyn-array f64))
      i64
      i64
      i64
      unit)]
  [f : (-> f64 f64)]
  [column : i64]) : i64
  (let
    [rows : i64 (array-length golden64)]
    [xs : (__tl_dyn-array f64) (__tl_make-array f64 rows)]
    [out : (__tl_dyn-array f64) (__tl_make-array f64 rows)]
    [i : i64 0]
    (while (< i rows)
      (set! (array-ref xs i) (math.f64-from-bits (array-ref golden64 i).input))
      (+= i 1))
    (fill (& xs) (&mut out) rows 0 0)
    (set! i 0)
    (while (< i rows)
      (let
        [want : u64 (golden64-want (array-ref golden64 i) column)]
        (when
          (or
            (!= (math.f64-to-bits (f (array-ref xs i))) want)
            (!= (math.f64-to-bits (array-ref out i)) want))
          (return (+ i 1))))
      (+= i 1))
    0))

;: Binary32 `golden64-errors`.
(define (golden32-errors
  [fill
    : (->
      (& a (__tl_dyn-array f32))
      (&mut o (__tl_dyn-array f32))
      i64
      i64
      i64
      unit)]
  [f : (-> f32 f32)]
  [column : i64]) : i64
  (let
    [rows : i64 (array-length golden32)]
    [xs : (__tl_dyn-array f32) (__tl_make-array f32 rows)]
    [out : (__tl_dyn-array f32) (__tl_make-array f32 rows)]
    [i : i64 0]
    (while (< i rows)
      (set! (array-ref xs i) (math.f32-from-bits (array-ref golden32 i).input))
      (+= i 1))
    (fill (& xs) (&mut out) rows 0 0)
    (set! i 0)
    (while (< i rows)
      (let
        [want : u32 (golden32-want (array-ref golden32 i) column)]
        (when
          (or
            (!= (math.f32-to-bits (f (array-ref xs i))) want)
            (!= (math.f32-to-bits (array-ref out i)) want))
          (return (+ i 1))))
      (+= i 1))
    0))

(define (main) : i64
  (let
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 (oracle.f64-input-count))]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 (oracle.f32-input-count))]
    [exact : oracle.Match (oracle.Match.Exact)]
    (oracle.f64-inputs! (&mut xs64))
    (oracle.f32-inputs! (&mut xs32))
    (when (not (oracle.poison-unused? (& xs64) (& xs32))) (return 1))
    (when (!= (golden64-errors floor64 math.f64-floor 1) 0) (return 2))
    (when (!= (golden64-errors ceil64 math.f64-ceil 2) 0) (return 3))
    (when (!= (golden64-errors trunc64 math.f64-trunc 3) 0) (return 4))
    (when (!= (golden64-errors round64 math.f64-round 4) 0) (return 5))
    (when (!= (golden32-errors floor32 math.f32-floor 1) 0) (return 6))
    (when (!= (golden32-errors ceil32 math.f32-ceil 2) 0) (return 7))
    (when (!= (golden32-errors trunc32 math.f32-trunc 3) 0) (return 8))
    (when (!= (golden32-errors round32 math.f32-round 4) 0) (return 9))
    (when
      (not (oracle.f64-unary-ok? (& xs64) floor64 math.f64-floor exact))
      (return 10))
    (when
      (not (oracle.f64-unary-ok? (& xs64) ceil64 math.f64-ceil exact))
      (return 11))
    (when
      (not (oracle.f64-unary-ok? (& xs64) trunc64 math.f64-trunc exact))
      (return 12))
    (when
      (not (oracle.f64-unary-ok? (& xs64) round64 math.f64-round exact))
      (return 13))
    (when
      (not (oracle.f32-unary-ok? (& xs32) floor32 math.f32-floor exact))
      (return 20))
    (when
      (not (oracle.f32-unary-ok? (& xs32) ceil32 math.f32-ceil exact))
      (return 21))
    (when
      (not (oracle.f32-unary-ok? (& xs32) trunc32 math.f32-trunc exact))
      (return 22))
    (when
      (not (oracle.f32-unary-ok? (& xs32) round32 math.f32-round exact))
      (return 23))
    42))