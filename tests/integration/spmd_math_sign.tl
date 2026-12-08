;; `stdlib.math` abs, copy-sign, scalbn and sqrt inside `foreach` (#8348,
;; #7009 stage 1), including the generic `math.abs` and `math.sqrt` macros and
;; uniform operands. Every lane must match the scalar call over the shared
;; oracle inputs, partial tails and masked lanes. Bit operations must keep every
;; NaN payload bit; arithmetic results (`scalbn`, `sqrt`) compare NaN by class,
;; as SPEC leaves their NaN payload open.
(import stdlib.math)
(import spmd_math_oracle as oracle)

(define (copy-sign-three64 [x : f64]) : f64
  (math.f64-copy-sign 3.0 x))

(define (copy-sign-negative64 [x : f64]) : f64
  (math.f64-copy-sign x -1.0))

(define (copy-sign-three32 [x : f32]) : f32
  (math.f32-copy-sign (ann 3.0 : f32) x))

(define (copy-sign-negative32 [x : f32]) : f32
  (math.f32-copy-sign x (ann -1.0 : f32)))

(define (scalbn-up64 [x : f64]) : f64
  (math.f64-scalbn x 3))

(define (scalbn-overflow64 [x : f64]) : f64
  (math.f64-scalbn x 2000))

(define (scalbn-subnormal64 [x : f64]) : f64
  (math.f64-scalbn x -1074))

(define (scalbn-up32 [x : f32]) : f32
  (math.f32-scalbn x 3))

(define (scalbn-subnormal32 [x : f32]) : f32
  (math.f32-scalbn x -149))

(define (abs-macro64 [x : f64]) : f64
  (math.abs x))

(define (sqrt-macro64 [x : f64]) : f64
  (math.sqrt x))

(define (sqrt-macro32 [x : f32]) : f32
  (math.sqrt x))

(oracle.unary-fill abs64 f64 f64 math.f64-abs)

(oracle.unary-fill abs32 f32 f32 math.f32-abs)

(oracle.unary-fill abs-macro64-fill f64 f64 abs-macro64)

(oracle.binary-fill copy-sign64 f64 f64 f64 math.f64-copy-sign)

(oracle.binary-fill copy-sign32 f32 f32 f32 math.f32-copy-sign)

(oracle.unary-fill copy-sign-three64-fill f64 f64 copy-sign-three64)

(oracle.unary-fill copy-sign-negative64-fill f64 f64 copy-sign-negative64)

(oracle.unary-fill copy-sign-three32-fill f32 f32 copy-sign-three32)

(oracle.unary-fill copy-sign-negative32-fill f32 f32 copy-sign-negative32)

(oracle.binary-fill scalbn64 f64 i64 f64 math.f64-scalbn)

(oracle.binary-fill scalbn32 f32 i64 f32 math.f32-scalbn)

(oracle.unary-fill scalbn-up64-fill f64 f64 scalbn-up64)

(oracle.unary-fill scalbn-overflow64-fill f64 f64 scalbn-overflow64)

(oracle.unary-fill scalbn-subnormal64-fill f64 f64 scalbn-subnormal64)

(oracle.unary-fill scalbn-up32-fill f32 f32 scalbn-up32)

(oracle.unary-fill scalbn-subnormal32-fill f32 f32 scalbn-subnormal32)

(oracle.unary-fill sqrt64 f64 f64 math.f64-sqrt)

(oracle.unary-fill sqrt32 f32 f32 math.f32-sqrt)

(oracle.unary-fill sqrt-macro64-fill f64 f64 sqrt-macro64)

(oracle.unary-fill sqrt-macro32-fill f32 f32 sqrt-macro32)

(define (main) : i64
  (let
    [count64 : i64 (oracle.f64-input-count)]
    [count32 : i64 (oracle.f32-input-count)]
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 count64)]
    [ys64 : (__tl_dyn-array f64) (__tl_make-array f64 count64)]
    [es64 : (__tl_dyn-array i64) (__tl_make-array i64 count64)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 count32)]
    [ys32 : (__tl_dyn-array f32) (__tl_make-array f32 count32)]
    [es32 : (__tl_dyn-array i64) (__tl_make-array i64 count32)]
    [exact : oracle.Match (oracle.Match.Exact)]
    [nan-class : oracle.Match (oracle.Match.NanClass)]
    (oracle.f64-inputs! (&mut xs64))
    (oracle.f32-inputs! (&mut xs32))
    (oracle.f64-partners! (& xs64) (&mut ys64))
    (oracle.f32-partners! (& xs32) (&mut ys32))
    (oracle.exponents! (&mut es64))
    (oracle.exponents! (&mut es32))
    (when (not (oracle.poison-unused? (& xs64) (& xs32))) (return 1))
    (when
      (not (oracle.f64-unary-ok? (& xs64) abs64 math.f64-abs exact))
      (return 10))
    (when
      (not (oracle.f32-unary-ok? (& xs32) abs32 math.f32-abs exact))
      (return 11))
    (when
      (not (oracle.f64-unary-ok? (& xs64) abs-macro64-fill abs-macro64 exact))
      (return 12))
    (when
      (not
        (oracle.f64-binary-ok?
          (& xs64)
          (& ys64)
          copy-sign64
          math.f64-copy-sign
          exact))
      (return 20))
    (when
      (not
        (oracle.f32-binary-ok?
          (& xs32)
          (& ys32)
          copy-sign32
          math.f32-copy-sign
          exact))
      (return 21))
    (when
      (not
        (oracle.f64-unary-ok?
          (& xs64)
          copy-sign-three64-fill
          copy-sign-three64
          exact))
      (return 22))
    (when
      (not
        (oracle.f64-unary-ok?
          (& xs64)
          copy-sign-negative64-fill
          copy-sign-negative64
          exact))
      (return 23))
    (when
      (not
        (oracle.f32-unary-ok?
          (& xs32)
          copy-sign-three32-fill
          copy-sign-three32
          exact))
      (return 24))
    (when
      (not
        (oracle.f32-unary-ok?
          (& xs32)
          copy-sign-negative32-fill
          copy-sign-negative32
          exact))
      (return 25))
    (when
      (not
        (oracle.f64-scale-ok?
          (& xs64)
          (& es64)
          scalbn64
          math.f64-scalbn
          nan-class))
      (return 30))
    (when
      (not
        (oracle.f32-scale-ok?
          (& xs32)
          (& es32)
          scalbn32
          math.f32-scalbn
          nan-class))
      (return 31))
    (when
      (not
        (oracle.f64-unary-ok? (& xs64) scalbn-up64-fill scalbn-up64 nan-class))
      (return 32))
    (when
      (not
        (oracle.f64-unary-ok?
          (& xs64)
          scalbn-overflow64-fill
          scalbn-overflow64
          nan-class))
      (return 33))
    (when
      (not
        (oracle.f64-unary-ok?
          (& xs64)
          scalbn-subnormal64-fill
          scalbn-subnormal64
          nan-class))
      (return 34))
    (when
      (not
        (oracle.f32-unary-ok? (& xs32) scalbn-up32-fill scalbn-up32 nan-class))
      (return 35))
    (when
      (not
        (oracle.f32-unary-ok?
          (& xs32)
          scalbn-subnormal32-fill
          scalbn-subnormal32
          nan-class))
      (return 36))
    (when
      (not (oracle.f64-unary-ok? (& xs64) sqrt64 math.f64-sqrt nan-class))
      (return 40))
    (when
      (not (oracle.f32-unary-ok? (& xs32) sqrt32 math.f32-sqrt nan-class))
      (return 41))
    (when
      (not
        (oracle.f64-unary-ok? (& xs64) sqrt-macro64-fill sqrt-macro64 nan-class))
      (return 44))
    (when
      (not
        (oracle.f32-unary-ok? (& xs32) sqrt-macro32-fill sqrt-macro32 nan-class))
      (return 45))
    42))