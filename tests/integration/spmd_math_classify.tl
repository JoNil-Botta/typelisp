;; `stdlib.math` classification inside `foreach` (#8348, #7009 stage 1).
;; Each predicate first matches an independent reference built from the IEEE
;; bits over every oracle input (signed zeros, subnormals, binade edges,
;; infinities, quiet and signaling NaNs of both signs, the bit sweep). Then
;; its SPMD form must agree with the scalar call lane for lane, over partial
;; tails and masked lanes that must stay untouched.
(import stdlib.math)
(import spmd_math_oracle as oracle)

;: Reference class of binary64 bits: 0 zero, 1 subnormal, 2 normal,
;: 3 infinity, 4 NaN.
(define (class64 [x : f64]) : i64
  (let
    [bits : u64 (math.f64-to-bits x)]
    [exponent : u64 (bit-and (shr bits 52) (cast 0x7ff : u64))]
    [fraction : u64 (bit-and bits 0x000fffffffffffff)]
    (cond
      [(= exponent (cast 0x7ff : u64))
        (if (= fraction (cast 0 : u64))
          3
          4)]
      [(!= exponent (cast 0 : u64)) 2]
      [(= fraction (cast 0 : u64)) 0]
      [else 1])))

;: Reference class of binary32 bits, numbered like `class64`.
(define (class32 [x : f32]) : i64
  (let
    [bits : u32 (math.f32-to-bits x)]
    [exponent : u32 (bit-and (shr bits 23) (cast 0xff : u32))]
    [fraction : u32 (bit-and bits (cast 0x007fffff : u32))]
    (cond
      [(= exponent (cast 0xff : u32))
        (if (= fraction (cast 0 : u32))
          3
          4)]
      [(!= exponent (cast 0 : u32)) 2]
      [(= fraction (cast 0 : u32)) 0]
      [else 1])))

(define (sign64? [x : f64]) : bool
  (>= (math.f64-to-bits x) 0x8000000000000000))

(define (sign32? [x : f32]) : bool
  (>= (math.f32-to-bits x) (cast 0x80000000 : u32)))

;: Index of the first scalar binary64 predicate disagreeing with the
;: reference over `xs` plus one, or 0.
(define (scalar64-errors [xs : (& xs (__tl_dyn-array f64))]) : i64
  (let
    [i : i64 0]
    (while (< i (length xs))
      (let
        [x : f64 (array-ref xs i)]
        [class : i64 (class64 x)]
        [sign? : bool (sign64? x)]
        [ordered? : bool (< class 4)]
        (when
          (not
            (and
              (= (math.f64-sign-bit? x) sign?)
              (= (math.f64-finite? x) (< class 3))
              (= (math.f64-infinite? x) (= class 3))
              (= (math.f64-nan? x) (= class 4))
              (= (math.f64-normal? x) (= class 2))
              (= (math.f64-subnormal? x) (= class 1))
              (= (math.f64-signed-zero? x) (= class 0))
              (= (math.f64-negative-zero? x) (and (= class 0) sign?))
              (= (math.f64-positive-zero? x) (and (= class 0) (not sign?)))
              (= (math.f64-zero? x) (= class 0))
              (= (math.f64-negative? x) (and ordered? sign? (> class 0)))
              (= (math.f64-positive? x) (and ordered? (not sign?) (> class 0)))))
          (return (+ i 1))))
      (+= i 1))
    0))

;: Binary32 `scalar64-errors`.
(define (scalar32-errors [xs : (& xs (__tl_dyn-array f32))]) : i64
  (let
    [i : i64 0]
    (while (< i (length xs))
      (let
        [x : f32 (array-ref xs i)]
        [class : i64 (class32 x)]
        [sign? : bool (sign32? x)]
        (when
          (not
            (and
              (= (math.f32-sign-bit? x) sign?)
              (= (math.f32-finite? x) (< class 3))
              (= (math.f32-infinite? x) (= class 3))
              (= (math.f32-nan? x) (= class 4))
              (= (math.f32-normal? x) (= class 2))
              (= (math.f32-subnormal? x) (= class 1))
              (= (math.f32-signed-zero? x) (= class 0))
              (= (math.f32-negative-zero? x) (and (= class 0) sign?))
              (= (math.f32-positive-zero? x) (and (= class 0) (not sign?)))))
          (return (+ i 1))))
      (+= i 1))
    0))

(oracle.unary-fill sign-bit64 f64 bool math.f64-sign-bit?)

(oracle.unary-fill finite64 f64 bool math.f64-finite?)

(oracle.unary-fill infinite64 f64 bool math.f64-infinite?)

(oracle.unary-fill nan64 f64 bool math.f64-nan?)

(oracle.unary-fill normal64 f64 bool math.f64-normal?)

(oracle.unary-fill subnormal64 f64 bool math.f64-subnormal?)

(oracle.unary-fill signed-zero64 f64 bool math.f64-signed-zero?)

(oracle.unary-fill negative-zero64 f64 bool math.f64-negative-zero?)

(oracle.unary-fill positive-zero64 f64 bool math.f64-positive-zero?)

(oracle.unary-fill zero64 f64 bool math.f64-zero?)

(oracle.unary-fill negative64 f64 bool math.f64-negative?)

(oracle.unary-fill positive64 f64 bool math.f64-positive?)

(oracle.unary-fill sign-bit32 f32 bool math.f32-sign-bit?)

(oracle.unary-fill finite32 f32 bool math.f32-finite?)

(oracle.unary-fill infinite32 f32 bool math.f32-infinite?)

(oracle.unary-fill nan32 f32 bool math.f32-nan?)

(oracle.unary-fill normal32 f32 bool math.f32-normal?)

(oracle.unary-fill subnormal32 f32 bool math.f32-subnormal?)

(oracle.unary-fill signed-zero32 f32 bool math.f32-signed-zero?)

(oracle.unary-fill negative-zero32 f32 bool math.f32-negative-zero?)

(oracle.unary-fill positive-zero32 f32 bool math.f32-positive-zero?)

(define (main) : i64
  (let
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 (oracle.f64-input-count))]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 (oracle.f32-input-count))]
    (oracle.f64-inputs! (&mut xs64))
    (oracle.f32-inputs! (&mut xs32))
    (when (not (oracle.poison-unused? (& xs64) (& xs32))) (return 1))
    (when (!= (scalar64-errors (& xs64)) 0) (return 2))
    (when (!= (scalar32-errors (& xs32)) 0) (return 3))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) sign-bit64 math.f64-sign-bit?))
      (return 10))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) finite64 math.f64-finite?))
      (return 11))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) infinite64 math.f64-infinite?))
      (return 12))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) nan64 math.f64-nan?))
      (return 13))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) normal64 math.f64-normal?))
      (return 14))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) subnormal64 math.f64-subnormal?))
      (return 15))
    (when
      (not
        (oracle.f64-predicate-ok? (& xs64) signed-zero64 math.f64-signed-zero?))
      (return 16))
    (when
      (not
        (oracle.f64-predicate-ok?
          (& xs64)
          negative-zero64
          math.f64-negative-zero?))
      (return 17))
    (when
      (not
        (oracle.f64-predicate-ok?
          (& xs64)
          positive-zero64
          math.f64-positive-zero?))
      (return 18))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) zero64 math.f64-zero?))
      (return 19))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) negative64 math.f64-negative?))
      (return 20))
    (when
      (not (oracle.f64-predicate-ok? (& xs64) positive64 math.f64-positive?))
      (return 21))
    (when
      (not (oracle.f32-predicate-ok? (& xs32) sign-bit32 math.f32-sign-bit?))
      (return 30))
    (when
      (not (oracle.f32-predicate-ok? (& xs32) finite32 math.f32-finite?))
      (return 31))
    (when
      (not (oracle.f32-predicate-ok? (& xs32) infinite32 math.f32-infinite?))
      (return 32))
    (when
      (not (oracle.f32-predicate-ok? (& xs32) nan32 math.f32-nan?))
      (return 33))
    (when
      (not (oracle.f32-predicate-ok? (& xs32) normal32 math.f32-normal?))
      (return 34))
    (when
      (not (oracle.f32-predicate-ok? (& xs32) subnormal32 math.f32-subnormal?))
      (return 35))
    (when
      (not
        (oracle.f32-predicate-ok? (& xs32) signed-zero32 math.f32-signed-zero?))
      (return 36))
    (when
      (not
        (oracle.f32-predicate-ok?
          (& xs32)
          negative-zero32
          math.f32-negative-zero?))
      (return 37))
    (when
      (not
        (oracle.f32-predicate-ok?
          (& xs32)
          positive-zero32
          math.f32-positive-zero?))
      (return 38))
    42))