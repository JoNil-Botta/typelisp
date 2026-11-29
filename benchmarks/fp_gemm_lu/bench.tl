;# benchmarks/fp_gemm_lu/bench.tl - Blocked f64 GEMM + partial-pivoting LU solve.
;#
;# Equivalent to benchmarks/fp_gemm_lu/baseline.c. Allocates `n x n` `f64`
;# matrices `A`, `B`, `C`, `LU` and `n`-element vectors `b`, `y`, `x`, `piv`.
;# Each round computes a tile-16 blocked `C += A * B`, shifts `C` into a
;# row-permuted strictly diagonally dominant linear system and copies it into
;# `LU`, runs in-place partial-pivoting LU factorization `P * C = L * U` and
;# forward/backward triangular solve `L * y = P * b`, `U * x = y`, asserts
;# `max_i |(C * x)_i - b_i| < 1e-9`, folds exact IEEE-754 binary64 bit patterns
;# of `x` and `diag(C)` into a wrapping 64-bit FNV-1a checksum, and couples `x`
;# into the next round.
(import stdlib.io)
(import stdlib.math)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector f64 core) as f64vec)
(import (vector.vector i64 core) as i64vec)

(define fg-hash-basis : u64
  0xcbf29ce484222325)
(define fg-hash-prime : u64
  1099511628211)
(define fg-tile : i64
  16)

(define (fg-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) fg-hash-prime))

(define (fg-abs [x : f64]) : f64
  (if (< x 0.0)
    (neg x)
    x))

(define (fg-min [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (fg-zero-f64-vec [n : i64]) : f64vec.Vec
  (let
    [v : f64vec.Vec (f64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (f64vec.push! v 0.0)
      (set! i (+ i 1)))
    v))

(define (fg-zero-i64-vec [n : i64]) : i64vec.Vec
  (let
    [v : i64vec.Vec (i64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (fg-init
  [a : (&mut a (Slice f64))]
  [b-mat : (&mut b-mat (Slice f64))]
  [rhs : (&mut rhs (Slice f64))]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (let
        [row : i64 (* i n)]
        [j : i64 0]
        (set!
          (array-ref rhs i)
          (* (cast (- (% (+ (* i 17) 29) 81) 40) : f64) 0.025))
        (while (< j n)
          (set!
            (array-ref a (+ row j))
            (* (cast (- (% (+ (* i 31) (* j 13) 7) 101) 50) : f64) 0.005))
          (set!
            (array-ref b-mat (+ row j))
            (* (cast (- (% (+ (* i 19) (* j 23) 11) 97) 48) : f64) 0.005))
          (set! j (+ j 1))))
      (set! i (+ i 1)))))

(define (fg-gemm-blocked
  [a : (& a (Slice f64))]
  [b-mat : (& b-mat (Slice f64))]
  [c : (&mut c (Slice f64))]
  [n : i64]) : unit
  (let
    [total : i64 (* n n)]
    [idx : i64 0]
    (while (< idx total)
      (set! (array-ref c idx) 0.0)
      (set! idx (+ idx 1)))
    (let
      [ii : i64 0]
      (while (< ii n)
        (let
          [i-end : i64 (fg-min (+ ii fg-tile) n)]
          [kk : i64 0]
          (while (< kk n)
            (let
              [k-end : i64 (fg-min (+ kk fg-tile) n)]
              [jj : i64 0]
              (while (< jj n)
                (let
                  [j-end : i64 (fg-min (+ jj fg-tile) n)]
                  [i : i64 ii]
                  (while (< i i-end)
                    (let
                      [row-i : i64 (* i n)]
                      [k : i64 kk]
                      (while (< k k-end)
                        (let
                          [aik : f64 (array-ref a (+ row-i k))]
                          [row-k : i64 (* k n)]
                          [j : i64 jj]
                          (while (< j j-end)
                            (let
                              [cj : i64 (+ row-i j)]
                              (set!
                                (array-ref c cj)
                                (+
                                  (array-ref c cj)
                                  (* aik (array-ref b-mat (+ row-k j))))))
                            (set! j (+ j 1))))
                        (set! k (+ k 1))))
                    (set! i (+ i 1))))
                (set! jj (+ jj fg-tile))))
            (set! kk (+ kk fg-tile))))
        (set! ii (+ ii fg-tile))))))

;; Make `c` strictly diagonally dominant, permute row pairs `(2*p, 2*p+1)` for
;; `p < n/4` so partial pivoting exercises real swaps, and copy `c` into `lu`.
(define (fg-prepare-system
  [c : (&mut c (Slice f64))]
  [lu : (&mut lu (Slice f64))]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (let
        [row : i64 (* i n)]
        [row-sum : f64 0.0]
        [j : i64 0]
        (while (< j n)
          (when
            (!= j i)
            (set! row-sum (+ row-sum (fg-abs (array-ref c (+ row j))))))
          (set! j (+ j 1)))
        (set!
          (array-ref c (+ row i))
          (+ (+ row-sum 4.0) (* 0.125 (array-ref c (+ row i))))))
      (set! i (+ i 1)))
    (let
      [pairs : i64 (/ n 4)]
      [p : i64 0]
      (while (< p pairs)
        (let
          [r0 : i64 (* (* p 2) n)]
          [r1 : i64 (+ r0 n)]
          [j : i64 0]
          (while (< j n)
            (let
              [tmp : f64 (array-ref c (+ r0 j))]
              (set! (array-ref c (+ r0 j)) (array-ref c (+ r1 j)))
              (set! (array-ref c (+ r1 j)) tmp))
            (set! j (+ j 1))))
        (set! p (+ p 1))))
    (let
      [total : i64 (* n n)]
      [idx : i64 0]
      (while (< idx total)
        (set! (array-ref lu idx) (array-ref c idx))
        (set! idx (+ idx 1))))))

(define (fg-lu-factor
  [lu : (&mut lu (Slice f64))]
  [piv : (&mut piv (Slice i64))]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref piv i) i)
      (set! i (+ i 1)))
    (let
      [k : i64 0]
      (while (< k n)
        (let
          [piv-row : i64 k]
          [max-val : f64 (fg-abs (array-ref lu (+ (* k n) k)))]
          [r : i64 (+ k 1)]
          (while (< r n)
            (let
              [cand : f64 (fg-abs (array-ref lu (+ (* r n) k)))]
              (when (> cand max-val) (set! max-val cand) (set! piv-row r)))
            (set! r (+ r 1)))
          (when (< max-val 1.0e-12) (io.panic "fp_gemm_lu: singular pivot"))
          (when
            (!= piv-row k)
            (let
              [tmp-p : i64 (array-ref piv k)]
              [row-k : i64 (* k n)]
              [row-p : i64 (* piv-row n)]
              [col : i64 0]
              (set! (array-ref piv k) (array-ref piv piv-row))
              (set! (array-ref piv piv-row) tmp-p)
              (while (< col n)
                (let
                  [tmp-v : f64 (array-ref lu (+ row-k col))]
                  (set!
                    (array-ref lu (+ row-k col))
                    (array-ref lu (+ row-p col)))
                  (set! (array-ref lu (+ row-p col)) tmp-v))
                (set! col (+ col 1)))))
          (let
            [row-k : i64 (* k n)]
            [diag : f64 (array-ref lu (+ row-k k))]
            [ir : i64 (+ k 1)]
            (while (< ir n)
              (let
                [row-i : i64 (* ir n)]
                [factor : f64 (/ (array-ref lu (+ row-i k)) diag)]
                [j : i64 (+ k 1)]
                (set! (array-ref lu (+ row-i k)) factor)
                (while (< j n)
                  (let
                    [ij : i64 (+ row-i j)]
                    (set!
                      (array-ref lu ij)
                      (-
                        (array-ref lu ij)
                        (* factor (array-ref lu (+ row-k j))))))
                  (set! j (+ j 1))))
              (set! ir (+ ir 1)))))
        (set! k (+ k 1))))))

(define (fg-lu-solve
  [lu : (& lu (Slice f64))]
  [piv : (& piv (Slice i64))]
  [rhs : (& rhs (Slice f64))]
  [y : (&mut y (Slice f64))]
  [x : (&mut x (Slice f64))]
  [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (let
        [row-i : i64 (* i n)]
        [sum : f64 (array-ref rhs (array-ref piv i))]
        [j : i64 0]
        (while (< j i)
          (set! sum (- sum (* (array-ref lu (+ row-i j)) (array-ref y j))))
          (set! j (+ j 1)))
        (set! (array-ref y i) sum))
      (set! i (+ i 1)))
    (set! i (- n 1))
    (while (>= i 0)
      (let
        [row-i : i64 (* i n)]
        [sum : f64 (array-ref y i)]
        [j : i64 (+ i 1)]
        (while (< j n)
          (set! sum (- sum (* (array-ref lu (+ row-i j)) (array-ref x j))))
          (set! j (+ j 1)))
        (set! (array-ref x i) (/ sum (array-ref lu (+ row-i i)))))
      (set! i (- i 1)))))

(define (fg-check-and-feedback
  [a : (&mut a (Slice f64))]
  [b-mat : (&mut b-mat (Slice f64))]
  [c : (& c (Slice f64))]
  [rhs : (&mut rhs (Slice f64))]
  [x : (& x (Slice f64))]
  [n : i64]
  [round : i64]
  [acc : u64]) : u64
  (let
    [max-res : f64 0.0]
    [i : i64 0]
    (while (< i n)
      (let
        [row-i : i64 (* i n)]
        [sum : f64 0.0]
        [j : i64 0]
        (while (< j n)
          (set! sum (+ sum (* (array-ref c (+ row-i j)) (array-ref x j))))
          (set! j (+ j 1)))
        (let
          [res : f64 (fg-abs (- sum (array-ref rhs i)))]
          (when (not (<= res max-res)) (set! max-res res))))
      (set! i (+ i 1)))
    (when
      (not (< max-res 1.0e-9))
      (io.panic "fp_gemm_lu: residual exceeded 1e-9"))
    (let
      [h : u64 acc]
      [k : i64 0]
      (while (< k n)
        (let
          [xk : f64 (array-ref x k)]
          [x-next : f64 (array-ref x (% (+ k 1) n))]
          [col : i64 (% (+ k round) n)]
          [a-idx : i64 (+ (* k n) col)]
          [b-idx : i64 (+ (* col n) k)]
          [bias : f64 (* (cast (- (% (+ k round) 17) 8) : f64) 0.01)]
          (set! h (fg-mix h (math.f64-to-bits xk)))
          (set! h (fg-mix h (math.f64-to-bits (array-ref c (+ (* k n) k)))))
          (set!
            (array-ref rhs k)
            (+ (+ (* 0.5 (array-ref rhs k)) (* 0.5 x-next)) bias))
          (set!
            (array-ref a a-idx)
            (+ (* 0.5 (array-ref a a-idx)) (* 0.125 xk)))
          (set!
            (array-ref b-mat b-idx)
            (- (* 0.5 (array-ref b-mat b-idx)) (* 0.125 xk))))
        (set! k (+ k 1)))
      h)))

(define (fg-bench [n : i64] [rounds : i64]) : u64
  (let
    [total : i64 (* n n)]
    [a : f64vec.Vec (fg-zero-f64-vec total)]
    [b-mat : f64vec.Vec (fg-zero-f64-vec total)]
    [c : f64vec.Vec (fg-zero-f64-vec total)]
    [lu : f64vec.Vec (fg-zero-f64-vec total)]
    [rhs : f64vec.Vec (fg-zero-f64-vec n)]
    [y : f64vec.Vec (fg-zero-f64-vec n)]
    [x : f64vec.Vec (fg-zero-f64-vec n)]
    [piv : i64vec.Vec (fg-zero-i64-vec n)]
    [acc : u64 fg-hash-basis]
    [round : i64 0]
    (fg-init
      (f64vec.view-mut (&mut a))
      (f64vec.view-mut (&mut b-mat))
      (f64vec.view-mut (&mut rhs))
      n)
    (while (< round rounds)
      (fg-gemm-blocked
        (f64vec.view (& a))
        (f64vec.view (& b-mat))
        (f64vec.view-mut (&mut c))
        n)
      (fg-prepare-system
        (f64vec.view-mut (&mut c))
        (f64vec.view-mut (&mut lu))
        n)
      (fg-lu-factor (f64vec.view-mut (&mut lu)) (i64vec.view-mut (&mut piv)) n)
      (fg-lu-solve
        (f64vec.view (& lu))
        (i64vec.view (& piv))
        (f64vec.view (& rhs))
        (f64vec.view-mut (&mut y))
        (f64vec.view-mut (&mut x))
        n)
      (set!
        acc
        (fg-check-and-feedback
          (f64vec.view-mut (&mut a))
          (f64vec.view-mut (&mut b-mat))
          (f64vec.view (& c))
          (f64vec.view-mut (&mut rhs))
          (f64vec.view (& x))
          n
          round
          acc))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [n : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (fg-bench n rounds))
    0))