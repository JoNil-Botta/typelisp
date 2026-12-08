;; `stdlib.math` f64-min, f64-max and f64-clamp inside `foreach` (#8351).
;; These follow TypeLisp's ordered comparison, so the operand order decides
;; which NaN or which signed zero comes back; they are not IEEE fmin/fmax.
;; Every lane must match the scalar call bit for bit over all ordered pairs
;; and triples of the special values, the shared oracle inputs with partners,
;; varying and uniform bounds (reversed and equal included), nested calls,
;; partial tails and masked lanes.
(import stdlib.math)
(import spmd_math_oracle as oracle)

;; +-0, +-inf, quiet and signaling NaNs of both signs, +-1, +-largest finite
;; and +-smallest subnormal.
(define special-bits : (Array u64 14)
  (array
    0x0000000000000000
    0x8000000000000000
    0x7ff0000000000000
    0xfff0000000000000
    0x7ff8000000000000
    0xfff800000000dead
    0x7ff4000000000001
    0xfff0000000000001
    0x3ff0000000000000
    0xbff0000000000000
    0x7fefffffffffffff
    0xffefffffffffffff
    0x0000000000000001
    0x8000000000000001))

(define (special [i : i64]) : f64
  (math.f64-from-bits (array-ref special-bits i)))

(define (clamp-unit [x : f64]) : f64
  (math.f64-clamp x -1.0 1.0))

(define (clamp-reversed [x : f64]) : f64
  (math.f64-clamp x 1.0 -1.0))

(define (clamp-equal [x : f64]) : f64
  (math.f64-clamp x 0.5 0.5))

(define (clamp-zeros [x : f64]) : f64
  (math.f64-clamp x 0.0 -0.0))

(define (clamp-infinite [x : f64]) : f64
  (math.f64-clamp x (math.f64-negative-infinity) (math.f64-positive-infinity)))

(define (min-negative-zero [x : f64]) : f64
  (math.f64-min x -0.0))

(define (max-zero [x : f64]) : f64
  (math.f64-max 0.0 x))

;; A uniform value between varying bounds.
(define (clamp-half [a : f64] [b : f64]) : f64
  (math.f64-clamp 0.5 a b))

(define (max-of-min [x : f64] [y : f64]) : f64
  (math.f64-max (math.f64-min x y) -1.0))

(define (min-of-max [x : f64] [y : f64]) : f64
  (math.f64-min (math.f64-max x -0.0) y))

(oracle.binary-fill min64 f64 f64 f64 math.f64-min)

(oracle.binary-fill max64 f64 f64 f64 math.f64-max)

(oracle.ternary-fill clamp64 math.f64-clamp)

(oracle.unary-fill clamp-unit-fill f64 f64 clamp-unit)

(oracle.unary-fill clamp-reversed-fill f64 f64 clamp-reversed)

(oracle.unary-fill clamp-equal-fill f64 f64 clamp-equal)

(oracle.unary-fill clamp-zeros-fill f64 f64 clamp-zeros)

(oracle.unary-fill clamp-infinite-fill f64 f64 clamp-infinite)

(oracle.unary-fill min-negative-zero-fill f64 f64 min-negative-zero)

(oracle.unary-fill max-zero-fill f64 f64 max-zero)

(oracle.binary-fill clamp-half-fill f64 f64 f64 clamp-half)

(oracle.binary-fill max-of-min-fill f64 f64 f64 max-of-min)

(oracle.binary-fill min-of-max-fill f64 f64 f64 min-of-max)

;: True when every binary operation agrees over `xs` and `ys`.
(define (binary-ok?
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]) : bool
  (let
    [exact : oracle.Match (oracle.Match.Exact)]
    (and
      (oracle.f64-binary-ok? xs ys min64 math.f64-min exact)
      (oracle.f64-binary-ok? xs ys max64 math.f64-max exact)
      (oracle.f64-binary-ok? xs ys clamp-half-fill clamp-half exact)
      (oracle.f64-binary-ok? xs ys max-of-min-fill max-of-min exact)
      (oracle.f64-binary-ok? xs ys min-of-max-fill min-of-max exact))))

;: True when every unary operation agrees over `xs`.
(define (unary-ok? [xs : (& xs (__tl_dyn-array f64))]) : bool
  (let
    [exact : oracle.Match (oracle.Match.Exact)]
    (and
      (oracle.f64-unary-ok? xs clamp-unit-fill clamp-unit exact)
      (oracle.f64-unary-ok? xs clamp-reversed-fill clamp-reversed exact)
      (oracle.f64-unary-ok? xs clamp-equal-fill clamp-equal exact)
      (oracle.f64-unary-ok? xs clamp-zeros-fill clamp-zeros exact)
      (oracle.f64-unary-ok? xs clamp-infinite-fill clamp-infinite exact)
      (oracle.f64-unary-ok? xs min-negative-zero-fill min-negative-zero exact)
      (oracle.f64-unary-ok? xs max-zero-fill max-zero exact))))

(define (main) : i64
  (let
    [n : i64 (array-length special-bits)]
    [pair-xs : (__tl_dyn-array f64) (__tl_make-array f64 (* n n))]
    [pair-ys : (__tl_dyn-array f64) (__tl_make-array f64 (* n n))]
    [triple-xs : (__tl_dyn-array f64) (__tl_make-array f64 (* n (* n n)))]
    [triple-ys : (__tl_dyn-array f64) (__tl_make-array f64 (* n (* n n)))]
    [triple-zs : (__tl_dyn-array f64) (__tl_make-array f64 (* n (* n n)))]
    [count : i64 (oracle.f64-input-count)]
    [xs : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [ys : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [zs : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 0)]
    [exact : oracle.Match (oracle.Match.Exact)]
    [i : i64 0]
    (while (< i (* n (* n n)))
      (when
        (< i (* n n))
        (set! (array-ref pair-xs i) (special (/ i n)))
        (set! (array-ref pair-ys i) (special (% i n))))
      (set! (array-ref triple-xs i) (special (/ i (* n n))))
      (set! (array-ref triple-ys i) (special (% (/ i n) n)))
      (set! (array-ref triple-zs i) (special (% i n)))
      (+= i 1))
    (oracle.f64-inputs! (&mut xs))
    (oracle.f64-partners! (& xs) (&mut ys))
    (oracle.f64-partners! (& ys) (&mut zs))
    (when (not (oracle.poison-unused? (& xs) (& xs32))) (return 1))
    (when (not (binary-ok? (& pair-xs) (& pair-ys))) (return 10))
    (when (not (binary-ok? (& xs) (& ys))) (return 11))
    (when
      (not
        (oracle.f64-ternary-ok?
          (& triple-xs)
          (& triple-ys)
          (& triple-zs)
          clamp64
          math.f64-clamp
          exact))
      (return 20))
    (when
      (not
        (oracle.f64-ternary-ok?
          (& xs)
          (& ys)
          (& zs)
          clamp64
          math.f64-clamp
          exact))
      (return 21))
    (when (not (unary-ok? (& pair-xs))) (return 30))
    (when (not (unary-ok? (& xs))) (return 31))
    42))