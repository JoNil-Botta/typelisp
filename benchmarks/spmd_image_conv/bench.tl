;# benchmarks/spmd_image_conv/bench.tl - 5-tap separable 2D Gaussian blur + 3x3
;# Sobel gradient magnitude SPMD benchmark.
;#
;# Equivalent to benchmarks/spmd_image_conv/baseline.c. Runs repeated passes over
;# a 256x256 f32 image (~768 KB across three primary planes: two ping-pong
;# blur/input planes plus the Sobel magnitude output plane):
;#   1. conv-horiz: 5-tap horizontal Gaussian blur with exact dyadic weights
;#      (0.0625, 0.25, 0.375, 0.25, 0.0625) via explicit foreach SPMD.
;#   2. conv-vert: 5-tap vertical Gaussian blur with the same exact dyadic
;#      weights via explicit foreach SPMD.
;#   3. sobel-gx, sobel-gy, sobel-energy: 3x3 Sobel gradients and squared energy
;#      gx*gx + gy*gy via explicit foreach SPMD.
;#   4. sobel-sqrt: elementwise math.f32-sqrt via foreach (currently scalar
;#      sqrtss until #7009 adds vectorized float sqrt lowering).
;#   5. feedback-step: bounded contractive re-seed via explicit foreach SPMD so
;#      pixels remain finite/non-negative and passes cannot be hoisted.
;#
;# Pass count is derived from `base-passes + (io.arg-count)` (matching C `argc`)
;# to defeat whole-program constant folding while staying deterministic with no
;# CLI arguments. Every stage is pure elementwise IEEE-754 binary32 arithmetic
;# with identical parenthesization to baseline.c (which sets FP_CONTRACT OFF),
;# giving exact bit-for-bit parity across scalar, SSE2, and AVX2 builds.
(import stdlib.io)
(import stdlib.math)
(import stdlib.vector)
(import (vector.vector f32 core) as f32v)

(define img-width : i64
  256)
(define img-height : i64
  256)
(define img-pixels : i64
  65536)
(define sobel-inner-width : i64
  254)
(define base-passes : i64
  59)
(define fnv-basis : u64
  0xcbf29ce484222325)
(define fnv-prime : u64
  1099511628211)

(define (fnv-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) fnv-prime))

(define (make-plane [n : i64]) : f32v.Vec
  (let
    [v : f32v.Vec (f32v.with-capacity n)]
    [z : f32 (ann 0.0 : f32)]
    [i : i64 0]
    (while (< i n)
      (f32v.push! v z)
      (set! i (+ i 1)))
    v))

(define (init-image [img : (&mut img (Slice f32))]) : unit
  (let
    [quarter : f32 (ann 0.25 : f32)]
    [box-boost : f32 (ann 64.0 : f32)]
    [diag-boost : f32 (ann 32.0 : f32)]
    [zero : f32 (ann 0.0 : f32)]
    [y : i64 0]
    (while (< y img-height)
      (let
        [row-base : i64 (* y img-width)]
        [in-y-box : bool (and (>= y 48) (< y 208))]
        [x : i64 0]
        (while (< x img-width)
          (let
            [tex-int : i64
              (bit-and (+ (+ (* y 17) (* x 31)) (bit-and (bit-xor y x) 31)) 255)]
            [base : f32 (* (cast tex-int : f32) quarter)]
            [edge : f32
              (if (and in-y-box (>= x 48) (< x 208))
                box-boost
                zero)]
            [diag : f32
              (if (< (bit-and (+ x y) 63) 16)
                diag-boost
                zero)]
            (set! (array-ref img (+ row-base x)) (+ (+ base edge) diag)))
          (set! x (+ x 1))))
      (set! y (+ y 1)))))

(define (copy-row
  [src : (& src (Slice f32))]
  [dst : (&mut dst (Slice f32))]
  [row : i64]) : unit
  (let
    [base : i64 (* row img-width)]
    [vs : (& src (Slice f32)) (slice-view src base img-width)]
    [vd : (&mut dst (Slice f32)) (slice-mut-view dst base img-width)]
    (foreach ([x : i64 0 img-width]) (set! (array-ref vd x) (array-ref vs x)))))

(define (zero-row [dst : (&mut dst (Slice f32))] [row : i64]) : unit
  (let
    [z : f32 (ann 0.0 : f32)]
    [base : i64 (* row img-width)]
    [vd : (&mut dst (Slice f32)) (slice-mut-view dst base img-width)]
    (foreach ([x : i64 0 img-width]) (set! (array-ref vd x) z))))

(define (conv-horiz [src : (& src (Slice f32))] [dst : (&mut dst (Slice f32))]) : unit
  (let
    [w0 : f32 (ann 0.0625 : f32)]
    [w1 : f32 (ann 0.25 : f32)]
    [w2 : f32 (ann 0.375 : f32)]
    [len : i64 (- img-width 4)]
    [y : i64 0]
    (while (< y img-height)
      (let
        [base : i64 (* y img-width)]
        (set! (array-ref dst base) (array-ref src base))
        (set! (array-ref dst (+ base 1)) (array-ref src (+ base 1)))
        (set!
          (array-ref dst (+ base (- img-width 2)))
          (array-ref src (+ base (- img-width 2))))
        (set!
          (array-ref dst (+ base (- img-width 1)))
          (array-ref src (+ base (- img-width 1))))
        (let
          [v0 : (& src (Slice f32)) (slice-view src base len)]
          [v1 : (& src (Slice f32)) (slice-view src (+ base 1) len)]
          [v2 : (& src (Slice f32)) (slice-view src (+ base 2) len)]
          [v3 : (& src (Slice f32)) (slice-view src (+ base 3) len)]
          [v4 : (& src (Slice f32)) (slice-view src (+ base 4) len)]
          [vd : (&mut dst (Slice f32)) (slice-mut-view dst (+ base 2) len)]
          (foreach
            ([x : i64 0 len])
            (set!
              (array-ref vd x)
              (+
                (+
                  (+ (* w0 (array-ref v0 x)) (* w1 (array-ref v1 x)))
                  (* w2 (array-ref v2 x)))
                (+ (* w1 (array-ref v3 x)) (* w0 (array-ref v4 x))))))))
      (set! y (+ y 1)))))

(define (conv-vert [src : (& src (Slice f32))] [dst : (&mut dst (Slice f32))]) : unit
  (let
    [w0 : f32 (ann 0.0625 : f32)]
    [w1 : f32 (ann 0.25 : f32)]
    [w2 : f32 (ann 0.375 : f32)]
    [y-limit : i64 (- img-height 2)]
    [y : i64 2]
    (copy-row src dst 0)
    (copy-row src dst 1)
    (while (< y y-limit)
      (let
        [r0 : i64 (* (- y 2) img-width)]
        [r1 : i64 (* (- y 1) img-width)]
        [r2 : i64 (* y img-width)]
        [r3 : i64 (* (+ y 1) img-width)]
        [r4 : i64 (* (+ y 2) img-width)]
        [v0 : (& src (Slice f32)) (slice-view src r0 img-width)]
        [v1 : (& src (Slice f32)) (slice-view src r1 img-width)]
        [v2 : (& src (Slice f32)) (slice-view src r2 img-width)]
        [v3 : (& src (Slice f32)) (slice-view src r3 img-width)]
        [v4 : (& src (Slice f32)) (slice-view src r4 img-width)]
        [vd : (&mut dst (Slice f32)) (slice-mut-view dst r2 img-width)]
        (foreach
          ([x : i64 0 img-width])
          (set!
            (array-ref vd x)
            (+
              (+
                (+ (* w0 (array-ref v0 x)) (* w1 (array-ref v1 x)))
                (* w2 (array-ref v2 x)))
              (+ (* w1 (array-ref v3 x)) (* w0 (array-ref v4 x)))))))
      (set! y (+ y 1)))
    (copy-row src dst (- img-height 2))
    (copy-row src dst (- img-height 1))))

(define (sobel-gx
  [src : (& src (Slice f32))]
  [gx : (&mut gx (Slice f32))]
  [row : i64]) : unit
  (let
    [two : f32 (ann 2.0 : f32)]
    [r0 : i64 (* (- row 1) img-width)]
    [r1 : i64 (* row img-width)]
    [r2 : i64 (* (+ row 1) img-width)]
    [tl : (& src (Slice f32)) (slice-view src r0 sobel-inner-width)]
    [tr : (& src (Slice f32)) (slice-view src (+ r0 2) sobel-inner-width)]
    [ml : (& src (Slice f32)) (slice-view src r1 sobel-inner-width)]
    [mr : (& src (Slice f32)) (slice-view src (+ r1 2) sobel-inner-width)]
    [bl : (& src (Slice f32)) (slice-view src r2 sobel-inner-width)]
    [br : (& src (Slice f32)) (slice-view src (+ r2 2) sobel-inner-width)]
    (foreach
      ([x : i64 0 sobel-inner-width])
      (set!
        (array-ref gx x)
        (+
          (+
            (- (array-ref tr x) (array-ref tl x))
            (* two (- (array-ref mr x) (array-ref ml x))))
          (- (array-ref br x) (array-ref bl x)))))))

(define (sobel-gy
  [src : (& src (Slice f32))]
  [gy : (&mut gy (Slice f32))]
  [row : i64]) : unit
  (let
    [two : f32 (ann 2.0 : f32)]
    [r0 : i64 (* (- row 1) img-width)]
    [r2 : i64 (* (+ row 1) img-width)]
    [tl : (& src (Slice f32)) (slice-view src r0 sobel-inner-width)]
    [tc : (& src (Slice f32)) (slice-view src (+ r0 1) sobel-inner-width)]
    [tr : (& src (Slice f32)) (slice-view src (+ r0 2) sobel-inner-width)]
    [bl : (& src (Slice f32)) (slice-view src r2 sobel-inner-width)]
    [bc : (& src (Slice f32)) (slice-view src (+ r2 1) sobel-inner-width)]
    [br : (& src (Slice f32)) (slice-view src (+ r2 2) sobel-inner-width)]
    (foreach
      ([x : i64 0 sobel-inner-width])
      (set!
        (array-ref gy x)
        (+
          (+
            (- (array-ref bl x) (array-ref tl x))
            (* two (- (array-ref bc x) (array-ref tc x))))
          (- (array-ref br x) (array-ref tr x)))))))

(define (sobel-energy
  [gx : (& gx (Slice f32))]
  [gy : (& gy (Slice f32))]
  [energy : (&mut energy (Slice f32))]) : unit
  (foreach
    ([x : i64 0 sobel-inner-width])
    (set!
      (array-ref energy x)
      (+
        (* (array-ref gx x) (array-ref gx x))
        (* (array-ref gy x) (array-ref gy x))))))

(define (sobel-sqrt
  [energy : (& energy (Slice f32))]
  [out : (&mut out (Slice f32))]
  [row : i64]) : unit
  (let
    [vd : (&mut out (Slice f32))
      (slice-mut-view out (+ (* row img-width) 1) sobel-inner-width)]
    (foreach
      ([x : i64 0 sobel-inner-width])
      (set! (array-ref vd x) (math.f32-sqrt (array-ref energy x))))))

(define (sobel-pass
  [src : (& src (Slice f32))]
  [out : (&mut out (Slice f32))]
  [gx : (&mut gx f32v.Vec)]
  [gy : (&mut gy f32v.Vec)]
  [energy : (&mut energy f32v.Vec)]) : unit
  (let
    [zero : f32 (ann 0.0 : f32)]
    [y-limit : i64 (- img-height 1)]
    [y : i64 1]
    (zero-row out 0)
    (while (< y y-limit)
      (let
        [row-base : i64 (* y img-width)]
        (set! (array-ref out row-base) zero)
        (set! (array-ref out (+ row-base (- img-width 1))) zero)
        (sobel-gx src (f32v.view-mut gx) y)
        (sobel-gy src (f32v.view-mut gy) y)
        (sobel-energy (f32v.view gx) (f32v.view gy) (f32v.view-mut energy))
        (sobel-sqrt (f32v.view energy) out y))
      (set! y (+ y 1)))
    (zero-row out (- img-height 1))))

(define (feedback-step
  [blur : (& blur (Slice f32))]
  [mag : (& mag (Slice f32))]
  [next : (&mut next (Slice f32))]
  [bias : f32]) : unit
  (let
    [half : f32 (ann 0.5 : f32)]
    [scale : f32 (ann 0.0625 : f32)]
    (foreach
      ([i : i64 0 img-pixels])
      (set!
        (array-ref next i)
        (+ (+ (* half (array-ref blur i)) (* scale (array-ref mag i))) bias)))))

(define (run-pass
  [in-buf : (&mut in-buf f32v.Vec)]
  [scratch : (&mut scratch f32v.Vec)]
  [out : (&mut out f32v.Vec)]
  [gx : (&mut gx f32v.Vec)]
  [gy : (&mut gy f32v.Vec)]
  [energy : (&mut energy f32v.Vec)]
  [pass-idx : i64]
  [has-next : bool]) : unit
  (conv-horiz (f32v.view in-buf) (f32v.view-mut scratch))
  (conv-vert (f32v.view scratch) (f32v.view-mut in-buf))
  (sobel-pass (f32v.view in-buf) (f32v.view-mut out) gx gy energy)
  (when
    has-next
    (let
      [bias : f32
        (* (cast (+ (bit-and pass-idx 7) 1) : f32) (ann 0.0625 : f32))]
      (feedback-step
        (f32v.view in-buf)
        (f32v.view out)
        (f32v.view-mut scratch)
        bias))))

(define (hash-and-verify [out : (& out (Slice f32))]) : u64
  (let
    [zero : f32 (ann 0.0 : f32)]
    [h : u64 fnv-basis]
    [i : i64 0]
    (while (< i img-pixels)
      (let
        [v : f32 (array-ref out i)]
        (when
          (or (not (math.f32-finite? v)) (< v zero))
          (io.panic "spmd_image_conv: non-finite or negative Sobel output"))
        (set! h (fnv-mix h (cast (math.f32-to-bits v) : u64))))
      (set! i (+ i 1)))
    h))

(define (main) : i64
  (let
    [plane-a : f32v.Vec (make-plane img-pixels)]
    [plane-b : f32v.Vec (make-plane img-pixels)]
    [plane-out : f32v.Vec (make-plane img-pixels)]
    [gx-buf : f32v.Vec (make-plane sobel-inner-width)]
    [gy-buf : f32v.Vec (make-plane sobel-inner-width)]
    [energy-buf : f32v.Vec (make-plane sobel-inner-width)]
    [passes : i64 (+ base-passes (io.arg-count))]
    [p : i64 0]
    (init-image (f32v.view-mut (&mut plane-a)))
    (while (< p passes)
      (let
        [has-next : bool (< (+ p 1) passes)]
        (if (= (bit-and p 1) 0)
          (run-pass
            (&mut plane-a)
            (&mut plane-b)
            (&mut plane-out)
            (&mut gx-buf)
            (&mut gy-buf)
            (&mut energy-buf)
            p
            has-next)
          (run-pass
            (&mut plane-b)
            (&mut plane-a)
            (&mut plane-out)
            (&mut gx-buf)
            (&mut gy-buf)
            (&mut energy-buf)
            p
            has-next)))
      (set! p (+ p 1)))
    (let
      [hash : u64 (hash-and-verify (f32v.view (& plane-out)))]
      (io.println "{}" hash)
      (cast (bit-and hash 127) : i64))))