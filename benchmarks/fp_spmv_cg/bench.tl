;# benchmarks/fp_spmv_cg/bench.tl - 3D 7-point CSR SpMV + Conjugate Gradient.
;#
;# Equivalent to benchmarks/fp_spmv_cg/baseline.c. Builds a symmetric positive
;# definite (SPD) 7-point 3D anisotropic diffusion matrix on an `nx x ny x nz`
;# grid in canonical sorted-column CSR format (`row_ptr`, `col_idx`, `val`) and
;# solves `A * x = b` over `rounds` coupled right-hand sides using unpreconditioned
;# Conjugate Gradient (`spmv`, `dot`, `axpy`, `xpby`). Each round verifies
;# `max_i |(A * x)_i - b_i| < 1e-9` via an explicit CSR SpMV, folds the iteration
;# count and exact IEEE-754 binary64 bit patterns of `x` into a wrapping 64-bit
;# FNV-1a checksum, and couples `x` into the next round's right-hand side `b`.
(import stdlib.io)
(import stdlib.math)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector f64 core) as f64vec)
(import (vector.vector i32 core) as i32vec)

(define cg-hash-basis : u64
  0xcbf29ce484222325)
(define cg-hash-prime : u64
  1099511628211)
(define cg-max-iters : i64
  160)
(define cg-tol-sq : f64
  1.0e-22)
(define cg-res-limit : f64
  1.0e-9)

(define (cg-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) cg-hash-prime))

(define (cg-abs [x : f64]) : f64
  (if (< x 0.0)
    (neg x)
    x))

(define (cg-zero-f64-vec [n : i64]) : f64vec.Vec
  (let
    [v : f64vec.Vec (f64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (f64vec.push! v 0.0)
      (set! i (+ i 1)))
    v))

(define (cg-zero-i32-vec [n : i64]) : i32vec.Vec
  (let
    [v : i32vec.Vec (i32vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i32vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (cg-edge-x [ix : i64] [iy : i64] [iz : i64]) : f64
  (+ 0.5 (* 0.0625 (cast (% (+ (* ix 3) (* iy 5) (* iz 7)) 8) : f64))))

(define (cg-edge-y [ix : i64] [iy : i64] [iz : i64]) : f64
  (+ 0.5 (* 0.0625 (cast (% (+ (* ix 7) (* iy 3) (* iz 5)) 8) : f64))))

(define (cg-edge-z [ix : i64] [iy : i64] [iz : i64]) : f64
  (+ 0.5 (* 0.0625 (cast (% (+ (* ix 5) (* iy 7) (* iz 3)) 8) : f64))))

(define (cg-mass [ix : i64] [iy : i64] [iz : i64]) : f64
  (+ 0.75 (* 0.0625 (cast (% (+ ix (* iy 3) (* iz 5)) 8) : f64))))

(define (cg-build-csr
  [nx : i64]
  [ny : i64]
  [nz : i64]
  [row-ptr : (&mut row-ptr (Slice i32))]
  [col-idx : (&mut col-idx (Slice i32))]
  [val : (&mut val (Slice f64))]) : unit
  (let
    [plane : i64 (* nx ny)]
    [n : i64 (* plane nz)]
    [expected-nnz : i64 (- (* 7 n) (* 2 (+ plane (* ny nz) (* nz nx))))]
    [nnz : i64 0]
    [iz : i64 0]
    (while (< iz nz)
      (let
        [iy : i64 0]
        (while (< iy ny)
          (let
            [ix : i64 0]
            (while (< ix nx)
              (let
                [row : i64 (+ (* iz plane) (* iy nx) ix)]
                [diag : f64 (cg-mass ix iy iz)]
                [diag-slot : i64 0]
                (set! (array-ref row-ptr row) (cast nnz : i32))
                (when
                  (> iz 0)
                  (let
                    [w : f64 (cg-edge-z ix iy (- iz 1))]
                    (set! (array-ref col-idx nnz) (cast (- row plane) : i32))
                    (set! (array-ref val nnz) (neg w))
                    (set! diag (+ diag w))
                    (set! nnz (+ nnz 1))))
                (when
                  (> iy 0)
                  (let
                    [w : f64 (cg-edge-y ix (- iy 1) iz)]
                    (set! (array-ref col-idx nnz) (cast (- row nx) : i32))
                    (set! (array-ref val nnz) (neg w))
                    (set! diag (+ diag w))
                    (set! nnz (+ nnz 1))))
                (when
                  (> ix 0)
                  (let
                    [w : f64 (cg-edge-x (- ix 1) iy iz)]
                    (set! (array-ref col-idx nnz) (cast (- row 1) : i32))
                    (set! (array-ref val nnz) (neg w))
                    (set! diag (+ diag w))
                    (set! nnz (+ nnz 1))))
                (set! diag-slot nnz)
                (set! (array-ref col-idx nnz) (cast row : i32))
                (set! (array-ref val nnz) 0.0)
                (set! nnz (+ nnz 1))
                (when
                  (< (+ ix 1) nx)
                  (let
                    [w : f64 (cg-edge-x ix iy iz)]
                    (set! (array-ref col-idx nnz) (cast (+ row 1) : i32))
                    (set! (array-ref val nnz) (neg w))
                    (set! diag (+ diag w))
                    (set! nnz (+ nnz 1))))
                (when
                  (< (+ iy 1) ny)
                  (let
                    [w : f64 (cg-edge-y ix iy iz)]
                    (set! (array-ref col-idx nnz) (cast (+ row nx) : i32))
                    (set! (array-ref val nnz) (neg w))
                    (set! diag (+ diag w))
                    (set! nnz (+ nnz 1))))
                (when
                  (< (+ iz 1) nz)
                  (let
                    [w : f64 (cg-edge-z ix iy iz)]
                    (set! (array-ref col-idx nnz) (cast (+ row plane) : i32))
                    (set! (array-ref val nnz) (neg w))
                    (set! diag (+ diag w))
                    (set! nnz (+ nnz 1))))
                (set! (array-ref val diag-slot) diag))
              (set! ix (+ ix 1))))
          (set! iy (+ iy 1))))
      (set! iz (+ iz 1)))
    (set! (array-ref row-ptr n) (cast nnz : i32))
    (when (!= nnz expected-nnz) (io.panic "fp_spmv_cg: csr nnz mismatch"))))

(define (cg-init-rhs [rhs : (&mut rhs (Slice f64))] [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set!
        (array-ref rhs i)
        (* (cast (- (% (+ (* i 19) 37) 101) 50) : f64) 0.025))
      (set! i (+ i 1)))))

(define (cg-spmv
  [row-ptr : (& row-ptr (Slice i32))]
  [col-idx : (& col-idx (Slice i32))]
  [val : (& val (Slice f64))]
  [x : (& x (Slice f64))]
  [y : (&mut y (Slice f64))]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (let
        [start : i64 (cast (array-ref row-ptr i) : i64)]
        [end : i64 (cast (array-ref row-ptr (+ i 1)) : i64)]
        [sum : f64 0.0]
        [k : i64 start]
        (while (< k end)
          (set!
            sum
            (+
              sum
              (*
                (array-ref val k)
                (array-ref x (cast (array-ref col-idx k) : i64)))))
          (set! k (+ k 1)))
        (set! (array-ref y i) sum))
      (set! i (+ i 1)))))

(define (cg-dot [a : (& a (Slice f64))] [b : (& b (Slice f64))] [n : i64]) : f64
  (let
    [sum : f64 0.0]
    [i : i64 0]
    (while (< i n)
      (set! sum (+ sum (* (array-ref a i) (array-ref b i))))
      (set! i (+ i 1)))
    sum))

(define (cg-axpy
  [y : (&mut y (Slice f64))]
  [x : (& x (Slice f64))]
  [alpha : f64]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref y i) (+ (array-ref y i) (* alpha (array-ref x i))))
      (set! i (+ i 1)))))

(define (cg-xpby
  [p : (&mut p (Slice f64))]
  [r : (& r (Slice f64))]
  [beta : f64]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref p i) (+ (array-ref r i) (* beta (array-ref p i))))
      (set! i (+ i 1)))))

(define (cg-solve
  [row-ptr : (& row-ptr (Slice i32))]
  [col-idx : (& col-idx (Slice i32))]
  [val : (& val (Slice f64))]
  [rhs : (& rhs (Slice f64))]
  [x : (&mut x (Slice f64))]
  [r : (&mut r (Slice f64))]
  [p : (&mut p (Slice f64))]
  [ap : (&mut ap (Slice f64))]
  [n : i64]) : i64
  (let
    [i : i64 0]
    (while (< i n)
      (let
        [bi : f64 (array-ref rhs i)]
        (set! (array-ref x i) 0.0)
        (set! (array-ref r i) bi)
        (set! (array-ref p i) bi))
      (set! i (+ i 1)))
    (let
      [rs-old : f64 (cg-dot (slice-view r 0 n) (slice-view r 0 n) n)]
      [iters : i64 0]
      (when (< rs-old cg-tol-sq) (return 0))
      (while (< iters cg-max-iters)
        (cg-spmv row-ptr col-idx val (slice-view p 0 n) ap n)
        (let
          [p-ap : f64 (cg-dot (slice-view p 0 n) (slice-view ap 0 n) n)]
          (when
            (not (> p-ap 0.0))
            (io.panic "fp_spmv_cg: non-positive curvature"))
          (let
            [alpha : f64 (/ rs-old p-ap)]
            (cg-axpy x (slice-view p 0 n) alpha n)
            (cg-axpy r (slice-view ap 0 n) (neg alpha) n)
            (let
              [rs-new : f64 (cg-dot (slice-view r 0 n) (slice-view r 0 n) n)]
              (set! iters (+ iters 1))
              (when (< rs-new cg-tol-sq) (break))
              (let
                [beta : f64 (/ rs-new rs-old)]
                (cg-xpby p (slice-view r 0 n) beta n)
                (set! rs-old rs-new))))))
      iters)))

(define (cg-check-and-feedback
  [row-ptr : (& row-ptr (Slice i32))]
  [col-idx : (& col-idx (Slice i32))]
  [val : (& val (Slice f64))]
  [rhs : (&mut rhs (Slice f64))]
  [x : (& x (Slice f64))]
  [ap : (&mut ap (Slice f64))]
  [n : i64]
  [round : i64]
  [iters : i64]
  [acc : u64]) : u64
  (cg-spmv row-ptr col-idx val x ap n)
  (let
    [max-res : f64 0.0]
    [i : i64 0]
    (while (< i n)
      (let
        [res : f64 (cg-abs (- (array-ref ap i) (array-ref rhs i)))]
        (when (not (<= res max-res)) (set! max-res res)))
      (set! i (+ i 1)))
    (when
      (or (<= iters 0) (> iters cg-max-iters) (not (< max-res cg-res-limit)))
      (io.panic "fp_spmv_cg: residual exceeded 1e-9"))
    (let
      [h : u64 (cg-mix acc (cast iters : u64))]
      [k : i64 0]
      (while (< k n)
        (let
          [xk : f64 (array-ref x k)]
          [x-next : f64 (array-ref x (% (+ k 1) n))]
          [bias : f64 (* (cast (- (% (+ k (* round 13)) 23) 11) : f64) 0.02)]
          (set! h (cg-mix h (math.f64-to-bits xk)))
          (set!
            (array-ref rhs k)
            (+ (+ (* 0.5 (array-ref rhs k)) (* 0.5 x-next)) bias)))
        (set! k (+ k 1)))
      h)))

(define (cg-bench [nx : i64] [ny : i64] [nz : i64] [rounds : i64]) : u64
  (let
    [plane : i64 (* nx ny)]
    [n : i64 (* plane nz)]
    [nnz : i64 (- (* 7 n) (* 2 (+ plane (* ny nz) (* nz nx))))]
    [row-ptr : i32vec.Vec (cg-zero-i32-vec (+ n 1))]
    [col-idx : i32vec.Vec (cg-zero-i32-vec nnz)]
    [val : f64vec.Vec (cg-zero-f64-vec nnz)]
    [rhs : f64vec.Vec (cg-zero-f64-vec n)]
    [x : f64vec.Vec (cg-zero-f64-vec n)]
    [r : f64vec.Vec (cg-zero-f64-vec n)]
    [p : f64vec.Vec (cg-zero-f64-vec n)]
    [ap : f64vec.Vec (cg-zero-f64-vec n)]
    [acc : u64 cg-hash-basis]
    [round : i64 0]
    (cg-build-csr
      nx
      ny
      nz
      (i32vec.view-mut (&mut row-ptr))
      (i32vec.view-mut (&mut col-idx))
      (f64vec.view-mut (&mut val)))
    (cg-init-rhs (f64vec.view-mut (&mut rhs)) n)
    (while (< round rounds)
      (let
        [iters : i64
          (cg-solve
            (i32vec.view (& row-ptr))
            (i32vec.view (& col-idx))
            (f64vec.view (& val))
            (f64vec.view (& rhs))
            (f64vec.view-mut (&mut x))
            (f64vec.view-mut (&mut r))
            (f64vec.view-mut (&mut p))
            (f64vec.view-mut (&mut ap))
            n)]
        (set!
          acc
          (cg-check-and-feedback
            (i32vec.view (& row-ptr))
            (i32vec.view (& col-idx))
            (f64vec.view (& val))
            (f64vec.view-mut (&mut rhs))
            (f64vec.view (& x))
            (f64vec.view-mut (&mut ap))
            n
            round
            iters
            acc)))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [nx : i64 (string.>int (io.arg 1))]
    [ny : i64 (string.>int (io.arg 2))]
    [nz : i64 (string.>int (io.arg 3))]
    [rounds : i64 (string.>int (io.arg 4))]
    (io.println "{}" (cg-bench nx ny nz rounds))
    0))