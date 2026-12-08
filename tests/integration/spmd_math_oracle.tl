;; Shared SPMD-versus-scalar oracle for `stdlib.math` lane lifts (#7009).
;;
;; A test declares one `fill` function per operation with `unary-fill`,
;; `binary-fill` or `ternary-fill`: a `foreach` that applies the operation to
;; the active lanes. The `*-ok?` runners then call `fill` over
;; a schedule of partial lengths and lane masks and compare every lane:
;;
;; - an active lane must match the scalar operation under a `Match` policy:
;;   exact bits, exact bits except that any NaN matches any NaN (for
;;   arithmetic results whose NaN payload SPEC leaves open), or a sign-aware
;;   ULP distance;
;; - a lane past the length or masked off must still hold the poison bits
;;   (for bool results, the prefilled value, run once with each value).
;;
;; The inputs hold signed zeros, every subnormal power of two (so the smallest
;; and largest subnormal), both ends of every normal binade with both signs,
;; the largest finite values, infinities, quiet and signaling NaNs with
;; payloads and both signs, rounding boundaries, and a fixed xorshift sweep
;; of raw bit patterns. The NaN and match checks here use the bits only, so
;; they do not depend on the `stdlib.math` code under test.
(import stdlib.math)

;: How an SPMD result must agree with the scalar result.
(defenum Match
  (Exact)
  (NanClass)
  (Ulp i64))

;; Lengths run for each mask: empty, short tails around every gang width,
;; then (in `schedule-length`) the whole input less one and the whole input.
(define schedule-lengths : (Array i64 15)
  (array 0 1 2 3 4 5 7 8 9 15 16 17 31 32 33))

;; A lane `i` is active when `(bit-and i mask-and) = mask-equal`: all lanes,
;; even lanes, odd lanes, every eighth lane and every fourth lane.
(define mask-ands : (Array i64 5)
  (array 0 1 1 7 3))
(define mask-equals : (Array i64 5)
  (array 0 0 1 3 0))

;: Number of (length, mask) runs per operation.
(define (schedule-steps) : i64
  (* (+ (array-length schedule-lengths) 2) (array-length mask-ands)))

;: Length of schedule step `step` for an input of `count` lanes.
(define (schedule-length [step : i64] [count : i64]) : i64
  (let
    [index : i64 (% step (+ (array-length schedule-lengths) 2))]
    (cond
      [(= index (array-length schedule-lengths)) (- count 1)]
      [(> index (array-length schedule-lengths)) count]
      [else (math.i64-min (array-ref schedule-lengths index) count)])))

;: The `bit-and` operand of the mask of schedule step `step`.
(define (schedule-and [step : i64]) : i64
  (array-ref mask-ands (/ step (+ (array-length schedule-lengths) 2))))

;: The value the masked index must equal at schedule step `step`.
(define (schedule-equal [step : i64]) : i64
  (array-ref mask-equals (/ step (+ (array-length schedule-lengths) 2))))

;: True when lane `i` runs for length `n` and mask (`mask-and`, `mask-equal`).
(define (lane-active? [i : i64] [n : i64] [mask-and : i64] [mask-equal : i64]) : bool
  (and (< i n) (= (bit-and i mask-and) mask-equal)))

;: Define `(name xs out n mask-and mask-equal)`, a `foreach` that stores
;: `(f x)` into `out` for the active lanes of `xs` below `n`.
(defmacro (unary-fill [name : Expr] [in : type] [result : type] [f : Expr]) : Decls
  `(define (,name
    [xs : (& xs (__tl_dyn-array ,in))]
    [out : (&mut out (__tl_dyn-array ,result))]
    [n : i64]
    [mask-and : i64]
    [mask-equal : i64]) : unit
    (foreach
      ([i : i64 0 n])
      (when
        (= (bit-and i mask-and) mask-equal)
        (set! (array-ref out i) (,f (array-ref xs i)))))))

;: Define a two-operand `unary-fill`: `(name xs ys out n mask-and mask-equal)`.
(defmacro (binary-fill
  [name : Expr]
  [in : type]
  [second : type]
  [result : type]
  [f : Expr]) : Decls
  `(define (,name
    [xs : (& xs (__tl_dyn-array ,in))]
    [ys : (& ys (__tl_dyn-array ,second))]
    [out : (&mut out (__tl_dyn-array ,result))]
    [n : i64]
    [mask-and : i64]
    [mask-equal : i64]) : unit
    (foreach
      ([i : i64 0 n])
      (when
        (= (bit-and i mask-and) mask-equal)
        (set! (array-ref out i) (,f (array-ref xs i) (array-ref ys i)))))))

;: Define a three-operand binary64 fill:
;: `(name xs ys zs out n mask-and mask-equal)`.
(defmacro (ternary-fill [name : Expr] [f : Expr]) : Decls
  `(define (,name
    [xs : (& xs (__tl_dyn-array f64))]
    [ys : (& ys (__tl_dyn-array f64))]
    [zs : (& zs (__tl_dyn-array f64))]
    [out : (&mut out (__tl_dyn-array f64))]
    [n : i64]
    [mask-and : i64]
    [mask-equal : i64]) : unit
    (foreach
      ([i : i64 0 n])
      (when
        (= (bit-and i mask-and) mask-equal)
        (set!
          (array-ref out i)
          (,f (array-ref xs i) (array-ref ys i) (array-ref zs i)))))))

;; Binary64 special values, including the rounding boundaries.
(define f64-special-bits : (Array u64 58)
  (array
    0x0000000000000000 ; +0
    0x8000000000000000 ; -0
    0x0000000000000001 ; smallest subnormal
    0x8000000000000001
    0x000fffffffffffff ; largest subnormal
    0x800fffffffffffff
    0x0010000000000000 ; smallest normal
    0x8010000000000000
    0x7fefffffffffffff ; largest finite
    0xffefffffffffffff
    0x7ff0000000000000 ; infinities
    0xfff0000000000000
    0x7ff8000000000000 ; quiet NaNs
    0xfff8000000000000
    0x7ff800000000dead
    0xfffc000000000001
    0x7fffffffffffffff
    0x7ff0000000000001 ; signaling NaNs
    0xfff0000000000001
    0x7ff4000000000000
    0xfff7ffffffffffff
    0x3ff0000000000000 ; +-1
    0xbff0000000000000
    0x3fe0000000000000 ; +-0.5
    0xbfe0000000000000
    0x3ff8000000000000 ; +-1.5
    0xbff8000000000000
    0x4004000000000000 ; +-2.5
    0xc004000000000000
    0x3fdfffffffffffff ; +-0.49999999999999994
    0xbfdfffffffffffff
    0x3fe0000000000001 ; +-(0.5 + ulp)
    0xbfe0000000000001
    0x3fefffffffffffff ; +-(1 - 2^-53)
    0xbfefffffffffffff
    0x3fd3333333333333 ; +-0.3
    0xbfd3333333333333
    0x3fe6666666666666 ; +-0.7
    0xbfe6666666666666
    0x432fffffffffffff ; +-(2^52 - 0.5)
    0xc32fffffffffffff
    0x4330000000000000 ; +-2^52
    0xc330000000000000
    0x4330000000000001 ; +-(2^52 + 1)
    0xc330000000000001
    0x4340000000000000 ; +-2^53
    0xc340000000000000
    0x4337ffffffffffff ; 2^52 + 2^51 - 1
    0x3cb0000000000000 ; +-2^-52
    0xbcb0000000000000
    0x400921fb54442d18 ; pi
    0xc00921fb54442d18
    0x4024000000000000 ; 10
    0xc059000000000000 ; -100
    0x7fe0000000000000 ; 2^1023
    0x0008000000000000 ; 2^-1023
    0x3ff0000000000001 ; 1 + ulp
    0x4000000000000000)) ; 2

;; Binary32 special values, including the rounding boundaries.
(define f32-special-bits : (Array u32 54)
  (array
    (cast 0x00000000 : u32) ; +0
    (cast 0x80000000 : u32) ; -0
    (cast 0x00000001 : u32) ; smallest subnormal
    (cast 0x80000001 : u32)
    (cast 0x007fffff : u32) ; largest subnormal
    (cast 0x807fffff : u32)
    (cast 0x00800000 : u32) ; smallest normal
    (cast 0x80800000 : u32)
    (cast 0x7f7fffff : u32) ; largest finite
    (cast 0xff7fffff : u32)
    (cast 0x7f800000 : u32) ; infinities
    (cast 0xff800000 : u32)
    (cast 0x7fc00000 : u32) ; quiet NaNs
    (cast 0xffc00000 : u32)
    (cast 0x7fc0dead : u32)
    (cast 0xffe00001 : u32)
    (cast 0x7fffffff : u32)
    (cast 0x7f800001 : u32) ; signaling NaNs
    (cast 0xff800001 : u32)
    (cast 0x7fa00000 : u32)
    (cast 0xffbfffff : u32)
    (cast 0x3f800000 : u32) ; +-1
    (cast 0xbf800000 : u32)
    (cast 0x3f000000 : u32) ; +-0.5
    (cast 0xbf000000 : u32)
    (cast 0x3fc00000 : u32) ; +-1.5
    (cast 0xbfc00000 : u32)
    (cast 0x40200000 : u32) ; +-2.5
    (cast 0xc0200000 : u32)
    (cast 0x3effffff : u32) ; +-0.49999997
    (cast 0xbeffffff : u32)
    (cast 0x3f000001 : u32) ; +-(0.5 + ulp)
    (cast 0xbf000001 : u32)
    (cast 0x3f7fffff : u32) ; +-(1 - 2^-24)
    (cast 0xbf7fffff : u32)
    (cast 0x3e99999a : u32) ; +-0.3
    (cast 0xbe99999a : u32)
    (cast 0x3f333333 : u32) ; +-0.7
    (cast 0xbf333333 : u32)
    (cast 0x4affffff : u32) ; +-(2^23 - 0.5)
    (cast 0xcaffffff : u32)
    (cast 0x4b000000 : u32) ; +-2^23
    (cast 0xcb000000 : u32)
    (cast 0x4b000001 : u32) ; +-(2^23 + 1)
    (cast 0xcb000001 : u32)
    (cast 0x4b800000 : u32) ; +-2^24
    (cast 0xcb800000 : u32)
    (cast 0x34000000 : u32) ; +-2^-23
    (cast 0xb4000000 : u32)
    (cast 0x40490fdb : u32) ; pi
    (cast 0xc0490fdb : u32)
    (cast 0x41200000 : u32) ; 10
    (cast 0x7f000000 : u32) ; 2^127
    (cast 0x00400000 : u32))) ; 2^-127

;; Raw bit patterns from a fixed xorshift64 sequence.
(define sweep-count : i64
  509)

;: Advance the fixed xorshift64 sweep state.
(define (sweep-next [state : u64]) : u64
  (let
    [a : u64 (bit-xor state (shl state 13))]
    [b : u64 (bit-xor a (shr a 7))]
    (bit-xor b (shl b 17))))

(define sweep-seed : u64
  0x9e3779b97f4a7c15)

;: Number of binary64 special values.
(define (f64-special-count) : i64
  (array-length f64-special-bits))

;: Binary64 special value `i`.
(define (f64-special [i : i64]) : f64
  (math.f64-from-bits (array-ref f64-special-bits i)))

;: Number of binary32 special values.
(define (f32-special-count) : i64
  (array-length f32-special-bits))

;: Binary32 special value `i`.
(define (f32-special [i : i64]) : f32
  (math.f32-from-bits (array-ref f32-special-bits i)))

;: Number of binary64 oracle inputs: specials, 52 subnormal powers of two and
;: 2046 normal binades with both signs, and the sweep.
(define (f64-input-count) : i64
  (+ (f64-special-count) (* 52 2) (* 2046 4) sweep-count))

;: Number of binary32 oracle inputs, laid out like the binary64 inputs.
(define (f32-input-count) : i64
  (+ (f32-special-count) (* 23 2) (* 254 4) sweep-count))

;: Fill `xs`, of length `f64-input-count`, with the binary64 oracle inputs.
(define (f64-inputs! [xs : (&mut xs (__tl_dyn-array f64))]) : unit
  (let
    [at : i64 0]
    [i : i64 0]
    [one : u64 1]
    [sign : u64 0x8000000000000000]
    [state : u64 sweep-seed]
    (while (< i (f64-special-count))
      (set! (array-ref xs at) (f64-special i))
      (+= at 1)
      (+= i 1))
    (set! i 0)
    (while (< i 52)
      (let
        [bits : u64 (shl one i)]
        (set! (array-ref xs at) (math.f64-from-bits bits))
        (set! (array-ref xs (+ at 1)) (math.f64-from-bits (bit-or bits sign))))
      (+= at 2)
      (+= i 1))
    (set! i 1)
    (while (< i 2047)
      (let
        [low : u64 (shl (cast i : u64) 52)]
        [high : u64 (bit-or low 0x000fffffffffffff)]
        (set! (array-ref xs at) (math.f64-from-bits low))
        (set! (array-ref xs (+ at 1)) (math.f64-from-bits (bit-or low sign)))
        (set! (array-ref xs (+ at 2)) (math.f64-from-bits high))
        (set! (array-ref xs (+ at 3)) (math.f64-from-bits (bit-or high sign))))
      (+= at 4)
      (+= i 1))
    (set! i 0)
    (while (< i sweep-count)
      (set! state (sweep-next state))
      (set! (array-ref xs at) (math.f64-from-bits state))
      (+= at 1)
      (+= i 1))))

;: Fill `xs`, of length `f32-input-count`, with the binary32 oracle inputs.
(define (f32-inputs! [xs : (&mut xs (__tl_dyn-array f32))]) : unit
  (let
    [at : i64 0]
    [i : i64 0]
    [one : u32 (cast 1 : u32)]
    [sign : u32 (cast 0x80000000 : u32)]
    [state : u64 sweep-seed]
    (while (< i (f32-special-count))
      (set! (array-ref xs at) (f32-special i))
      (+= at 1)
      (+= i 1))
    (set! i 0)
    (while (< i 23)
      (let
        [bits : u32 (shl one i)]
        (set! (array-ref xs at) (math.f32-from-bits bits))
        (set! (array-ref xs (+ at 1)) (math.f32-from-bits (bit-or bits sign))))
      (+= at 2)
      (+= i 1))
    (set! i 1)
    (while (< i 255)
      (let
        [low : u32 (shl (cast i : u32) 23)]
        [high : u32 (bit-or low (cast 0x007fffff : u32))]
        (set! (array-ref xs at) (math.f32-from-bits low))
        (set! (array-ref xs (+ at 1)) (math.f32-from-bits (bit-or low sign)))
        (set! (array-ref xs (+ at 2)) (math.f32-from-bits high))
        (set! (array-ref xs (+ at 3)) (math.f32-from-bits (bit-or high sign))))
      (+= at 4)
      (+= i 1))
    (set! i 0)
    (while (< i sweep-count)
      (set! state (sweep-next state))
      (set! (array-ref xs at) (math.f32-from-bits (cast (shr state 32) : u32)))
      (+= at 1)
      (+= i 1))))

;: Fill `ys` with `xs` permuted by a fixed stride, giving mixed operand pairs.
(define (f64-partners!
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (&mut ys (__tl_dyn-array f64))]) : unit
  (let
    [count : i64 (length xs)]
    [i : i64 0]
    (while (< i count)
      (set! (array-ref ys i) (array-ref xs (% (+ (* i 7919) 13) count)))
      (+= i 1))))

;: Binary32 `f64-partners!`.
(define (f32-partners!
  [xs : (& xs (__tl_dyn-array f32))]
  [ys : (&mut ys (__tl_dyn-array f32))]) : unit
  (let
    [count : i64 (length xs)]
    [i : i64 0]
    (while (< i count)
      (set! (array-ref ys i) (array-ref xs (% (+ (* i 7919) 13) count)))
      (+= i 1))))

;; Scaling exponents around both formats' overflow, underflow and subnormal
;; edges, then a sweep of [-2200, 2200).
(define exponent-edges : (Array i64 24)
  (array
    0
    1
    -1
    2
    -2
    23
    -23
    52
    -52
    127
    -126
    -149
    1023
    -1022
    -1074
    1024
    -1075
    2000
    -2000
    2098
    -2098
    5000
    -5000
    -1080))

;: Fill `es` with scaling exponents.
(define (exponents! [es : (&mut es (__tl_dyn-array i64))]) : unit
  (let
    [i : i64 0]
    (while (< i (length es))
      (set!
        (array-ref es i)
        (if (< i (array-length exponent-edges))
          (array-ref exponent-edges i)
          (- (% (* i 389) 4400) 2200)))
      (+= i 1))))

;: Distinctive signaling-NaN bits no input or operation here produces.
(define f64-poison-bits : u64
  0x7ff4dead0000beef)
(define f32-poison-bits : u32
  (cast 0x7fa0beef : u32))

;: True when `bits` encode a binary64 NaN.
(define (f64-bits-nan? [bits : u64]) : bool
  (> (bit-and bits 0x7fffffffffffffff) (cast 0x7ff0000000000000 : u64)))

;: True when `bits` encode a binary32 NaN.
(define (f32-bits-nan? [bits : u32]) : bool
  (> (bit-and bits (cast 0x7fffffff : u32)) (cast 0x7f800000 : u32)))

;: Distance in representable values between two non-NaN binary64 bit
;: patterns. Both zeros are the same point, so crossing zero adds the two
;: magnitudes; each infinity is one past the largest finite value.
(define (f64-ulp-distance [a : u64] [b : u64]) : u64
  (let
    [magnitude : u64 0x7fffffffffffffff]
    [ma : u64 (bit-and a magnitude)]
    [mb : u64 (bit-and b magnitude)]
    (cond
      [(!= (shr a 63) (shr b 63)) (+ ma mb)]
      [(> ma mb) (- ma mb)]
      [else (- mb ma)])))

;: Binary32 `f64-ulp-distance`.
(define (f32-ulp-distance [a : u32] [b : u32]) : u64
  (let
    [magnitude : u32 (cast 0x7fffffff : u32)]
    [ma : u64 (cast (bit-and a magnitude) : u64)]
    [mb : u64 (cast (bit-and b magnitude) : u64)]
    (cond
      [(!= (shr a 31) (shr b 31)) (+ ma mb)]
      [(> ma mb) (- ma mb)]
      [else (- mb ma)])))

;: True when binary64 bits `got` agree with `want` under `policy`.
(define (f64-bits-match? [policy : Match] [want : u64] [got : u64]) : bool
  (let
    [want-nan? : bool (f64-bits-nan? want)]
    [got-nan? : bool (f64-bits-nan? got)]
    (match policy
      [(Exact) (= want got)]
      [(NanClass) (or (= want got) (and want-nan? got-nan?))]
      [(Ulp limit)
        (if (or want-nan? got-nan?)
          (and want-nan? got-nan?)
          (<= (f64-ulp-distance want got) (cast limit : u64)))])))

;: True when binary32 bits `got` agree with `want` under `policy`.
(define (f32-bits-match? [policy : Match] [want : u32] [got : u32]) : bool
  (let
    [want-nan? : bool (f32-bits-nan? want)]
    [got-nan? : bool (f32-bits-nan? got)]
    (match policy
      [(Exact) (= want got)]
      [(NanClass) (or (= want got) (and want-nan? got-nan?))]
      [(Ulp limit)
        (if (or want-nan? got-nan?)
          (and want-nan? got-nan?)
          (<= (f32-ulp-distance want got) (cast limit : u64)))])))

;: Check lane `i` of a binary64 result: an active lane against `want`, an
;: inactive one against the poison bits.
(define (f64-lane-ok?
  [active? : bool]
  [policy : Match]
  [want : f64]
  [got : f64]) : bool
  (if active?
    (f64-bits-match? policy (math.f64-to-bits want) (math.f64-to-bits got))
    (= (math.f64-to-bits got) f64-poison-bits)))

;: Binary32 `f64-lane-ok?`.
(define (f32-lane-ok?
  [active? : bool]
  [policy : Match]
  [want : f32]
  [got : f32]) : bool
  (if active?
    (f32-bits-match? policy (math.f32-to-bits want) (math.f32-to-bits got))
    (= (math.f32-to-bits got) f32-poison-bits)))

;: Set every lane of `out` to the binary64 poison bits.
(define (f64-poison! [out : (&mut out (__tl_dyn-array f64))]) : unit
  (let
    [i : i64 0]
    (while (< i (length out))
      (set! (array-ref out i) (math.f64-from-bits f64-poison-bits))
      (+= i 1))))

;: Set every lane of `out` to the binary32 poison bits.
(define (f32-poison! [out : (&mut out (__tl_dyn-array f32))]) : unit
  (let
    [i : i64 0]
    (while (< i (length out))
      (set! (array-ref out i) (math.f32-from-bits f32-poison-bits))
      (+= i 1))))

;: Set every lane of `out` to `value`.
(define (bool-fill! [out : (&mut out (__tl_dyn-array bool))] [value : bool]) : unit
  (let
    [i : i64 0]
    (while (< i (length out))
      (set! (array-ref out i) value)
      (+= i 1))))

;: Run a unary binary64 `fill` over the schedule against scalar `f`.
(define (f64-unary-ok?
  [xs : (& xs (__tl_dyn-array f64))]
  [fill
    : (->
      (& a (__tl_dyn-array f64))
      (&mut o (__tl_dyn-array f64))
      i64
      i64
      i64
      unit)]
  [f : (-> f64 f64)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f64-poison! (&mut out))
        (fill xs (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f64
              (if active?
                (f (array-ref xs i))
                0.0)]
            (when
              (not (f64-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a binary binary64 `fill` over the schedule against scalar `f`.
(define (f64-binary-ok?
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]
  [fill
    : (->
      (& a (__tl_dyn-array f64))
      (& b (__tl_dyn-array f64))
      (&mut o (__tl_dyn-array f64))
      i64
      i64
      i64
      unit)]
  [f : (-> f64 f64 f64)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f64-poison! (&mut out))
        (fill xs ys (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f64
              (if active?
                (f (array-ref xs i) (array-ref ys i))
                0.0)]
            (when
              (not (f64-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a ternary binary64 `fill` over the schedule against scalar `f`.
(define (f64-ternary-ok?
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]
  [zs : (& zs (__tl_dyn-array f64))]
  [fill
    : (->
      (& a (__tl_dyn-array f64))
      (& b (__tl_dyn-array f64))
      (& c (__tl_dyn-array f64))
      (&mut o (__tl_dyn-array f64))
      i64
      i64
      i64
      unit)]
  [f : (-> f64 f64 f64 f64)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f64-poison! (&mut out))
        (fill xs ys zs (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f64
              (if active?
                (f (array-ref xs i) (array-ref ys i) (array-ref zs i))
                0.0)]
            (when
              (not (f64-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a binary64 scaling `fill` (value, `i64` exponent) against scalar `f`.
(define (f64-scale-ok?
  [xs : (& xs (__tl_dyn-array f64))]
  [es : (& es (__tl_dyn-array i64))]
  [fill
    : (->
      (& a (__tl_dyn-array f64))
      (& b (__tl_dyn-array i64))
      (&mut o (__tl_dyn-array f64))
      i64
      i64
      i64
      unit)]
  [f : (-> f64 i64 f64)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f64) (__tl_make-array f64 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f64-poison! (&mut out))
        (fill xs es (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f64
              (if active?
                (f (array-ref xs i) (array-ref es i))
                0.0)]
            (when
              (not (f64-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a binary64 predicate `fill` against scalar `f`. Each step runs twice,
;: with `out` prefilled false and then true, so a write to an inactive lane
;: is caught whatever it stores.
(define (f64-predicate-ok?
  [xs : (& xs (__tl_dyn-array f64))]
  [fill
    : (->
      (& a (__tl_dyn-array f64))
      (&mut o (__tl_dyn-array bool))
      i64
      i64
      i64
      unit)]
  [f : (-> f64 bool)]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [step : i64 0]
    (while (< step (* 2 (schedule-steps)))
      (let
        [n : i64 (schedule-length (/ step 2) count)]
        [mask-and : i64 (schedule-and (/ step 2))]
        [mask-equal : i64 (schedule-equal (/ step 2))]
        [prefill : bool (= (% step 2) 1)]
        [i : i64 0]
        (bool-fill! (&mut out) prefill)
        (fill xs (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [want : bool
              (if (lane-active? i n mask-and mask-equal)
                (f (array-ref xs i))
                prefill)]
            (when (!= want (array-ref out i)) (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a unary binary32 `fill` over the schedule against scalar `f`.
(define (f32-unary-ok?
  [xs : (& xs (__tl_dyn-array f32))]
  [fill
    : (->
      (& a (__tl_dyn-array f32))
      (&mut o (__tl_dyn-array f32))
      i64
      i64
      i64
      unit)]
  [f : (-> f32 f32)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f32) (__tl_make-array f32 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f32-poison! (&mut out))
        (fill xs (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f32
              (if active?
                (f (array-ref xs i))
                (ann 0.0 : f32))]
            (when
              (not (f32-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a binary binary32 `fill` over the schedule against scalar `f`.
(define (f32-binary-ok?
  [xs : (& xs (__tl_dyn-array f32))]
  [ys : (& ys (__tl_dyn-array f32))]
  [fill
    : (->
      (& a (__tl_dyn-array f32))
      (& b (__tl_dyn-array f32))
      (&mut o (__tl_dyn-array f32))
      i64
      i64
      i64
      unit)]
  [f : (-> f32 f32 f32)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f32) (__tl_make-array f32 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f32-poison! (&mut out))
        (fill xs ys (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f32
              (if active?
                (f (array-ref xs i) (array-ref ys i))
                (ann 0.0 : f32))]
            (when
              (not (f32-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Run a binary32 scaling `fill` (value, `i64` exponent) against scalar `f`.
(define (f32-scale-ok?
  [xs : (& xs (__tl_dyn-array f32))]
  [es : (& es (__tl_dyn-array i64))]
  [fill
    : (->
      (& a (__tl_dyn-array f32))
      (& b (__tl_dyn-array i64))
      (&mut o (__tl_dyn-array f32))
      i64
      i64
      i64
      unit)]
  [f : (-> f32 i64 f32)]
  [policy : Match]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array f32) (__tl_make-array f32 count)]
    [step : i64 0]
    (while (< step (schedule-steps))
      (let
        [n : i64 (schedule-length step count)]
        [mask-and : i64 (schedule-and step)]
        [mask-equal : i64 (schedule-equal step)]
        [i : i64 0]
        (f32-poison! (&mut out))
        (fill xs es (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [active? : bool (lane-active? i n mask-and mask-equal)]
            [want : f32
              (if active?
                (f (array-ref xs i) (array-ref es i))
                (ann 0.0 : f32))]
            (when
              (not (f32-lane-ok? active? policy want (array-ref out i)))
              (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: Binary32 `f64-predicate-ok?`.
(define (f32-predicate-ok?
  [xs : (& xs (__tl_dyn-array f32))]
  [fill
    : (->
      (& a (__tl_dyn-array f32))
      (&mut o (__tl_dyn-array bool))
      i64
      i64
      i64
      unit)]
  [f : (-> f32 bool)]) : bool
  (let
    [count : i64 (length xs)]
    [out : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [step : i64 0]
    (while (< step (* 2 (schedule-steps)))
      (let
        [n : i64 (schedule-length (/ step 2) count)]
        [mask-and : i64 (schedule-and (/ step 2))]
        [mask-equal : i64 (schedule-equal (/ step 2))]
        [prefill : bool (= (% step 2) 1)]
        [i : i64 0]
        (bool-fill! (&mut out) prefill)
        (fill xs (&mut out) n mask-and mask-equal)
        (while (< i count)
          (let
            [want : bool
              (if (lane-active? i n mask-and mask-equal)
                (f (array-ref xs i))
                prefill)]
            (when (!= want (array-ref out i)) (return false)))
          (+= i 1)))
      (+= step 1))
    true))

;: True when no oracle input or partner carries the binary64 or binary32
;: poison bits, so an untouched lane is told apart from a written one.
(define (poison-unused?
  [xs64 : (& xs64 (__tl_dyn-array f64))]
  [xs32 : (& xs32 (__tl_dyn-array f32))]) : bool
  (let
    [i : i64 0]
    (while (< i (length xs64))
      (when
        (= (math.f64-to-bits (array-ref xs64 i)) f64-poison-bits)
        (return false))
      (+= i 1))
    (set! i 0)
    (while (< i (length xs32))
      (when
        (= (math.f32-to-bits (array-ref xs32 i)) f32-poison-bits)
        (return false))
      (+= i 1))
    true))