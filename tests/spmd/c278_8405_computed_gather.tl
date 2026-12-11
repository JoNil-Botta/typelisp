;; Computed varying-i64 gathers (#8405): direct maps and inlined same-program
;; helpers gathering from dynamic buffers, Slices, and global/local/referenced
;; fixed arrays across i32/u32/i64/u64/f32/f64 lanes. Exercises arithmetic,
;; bitwise/shift/cast bit-extraction, and narrow-integer cast index expressions
;; over empty, sub-gang, full, multi-gang, and partial-tail ranges with
;; out-of-range inactive tail indexes that must neither trap nor load.
(import stdlib.math)

(define global-i64 : (Array i64 32)
  (array
    100
    107
    114
    121
    128
    135
    142
    149
    156
    163
    170
    177
    184
    191
    198
    205
    212
    219
    226
    233
    240
    247
    254
    261
    268
    275
    282
    289
    296
    303
    310
    317))
(define global-u64 : (Array u64 32)
  (array
    18446744073709551615
    10
    20
    30
    40
    50
    60
    70
    80
    90
    100
    110
    120
    130
    140
    150
    160
    170
    180
    190
    200
    210
    220
    230
    240
    250
    260
    270
    280
    290
    300
    9223372036854775808))
(define global-i32 : (Array i32 32)
  (array
    (cast -16 : i32)
    (cast -15 : i32)
    (cast -14 : i32)
    (cast -13 : i32)
    (cast -12 : i32)
    (cast -11 : i32)
    (cast -10 : i32)
    (cast -9 : i32)
    (cast -8 : i32)
    (cast -7 : i32)
    (cast -6 : i32)
    (cast -5 : i32)
    (cast -4 : i32)
    (cast -3 : i32)
    (cast -2 : i32)
    (cast -1 : i32)
    (cast 10 : i32)
    (cast 20 : i32)
    (cast 30 : i32)
    (cast 40 : i32)
    (cast 50 : i32)
    (cast 60 : i32)
    (cast 70 : i32)
    (cast 80 : i32)
    (cast 90 : i32)
    (cast 100 : i32)
    (cast 110 : i32)
    (cast 120 : i32)
    (cast 130 : i32)
    (cast 140 : i32)
    (cast 150 : i32)
    (cast 2147483647 : i32)))
(define global-f64 : (Array f64 32)
  (array
    0.25
    0.5
    0.75
    1.0
    1.25
    1.5
    1.75
    2.0
    2.25
    2.5
    2.75
    3.0
    3.25
    3.5
    3.75
    4.0
    -0.25
    -0.5
    -0.75
    -1.0
    -1.25
    -1.5
    -1.75
    -2.0
    -2.25
    -2.5
    -2.75
    -3.0
    -3.25
    -3.5
    -3.75
    -4.0))

;; Inlined same-program helpers.
(define (helper-affine-i64 [k : i64]) : i64
  (array-ref global-i64 (+ (* k 2) 1)))

(define (helper-bits-f64 [x : f64]) : f64
  (let
    [bits : u64 (math.f64-to-bits x)]
    [idx : i64
      (cast (bit-and (shr bits (cast 45 : u64)) (cast 31 : u64)) : i64)]
    (array-ref global-f64 idx)))

(define (helper-bits-f32-slice [tbl : (& tbl (Slice f32))] [x : f32]) : f32
  (let
    [bits : u32 (math.f32-to-bits x)]
    [idx : i64
      (cast (bit-and (shr bits (cast 16 : u32)) (cast 31 : u32)) : i64)]
    (array-ref tbl idx)))

(define (helper-slice-u32 [tbl : (& tbl (Slice u32))] [k : i64]) : u32
  (array-ref tbl (+ (* k 2) 1)))

(define (helper-buf-u64 [tbl : (& tbl (__tl_dyn-array u64))] [k : i64]) : u64
  (array-ref tbl (+ (* k 2) 1)))

;; Direct maps across all 6 lane types and every gather source kind.
(define (map-buf-i64
  [src : (& src (__tl_dyn-array i64))]
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array i64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (array-ref src (+ (* (array-ref ks i) 2) 1)))))

(define (map-slice-u64
  [src : (& src (Slice u64))]
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array u64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (array-ref src (+ (* (array-ref ks i) 2) 1)))))

(define (map-global-i32
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array i32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (array-ref global-i32 (+ (* (array-ref ks i) 2) 1)))))

(define (map-ref-f64-bits
  [src : (& src (Array f64 32))]
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (array-ref
        src
        (cast
          (bit-and
            (shr (math.f64-to-bits (array-ref xs i)) (cast 45 : u64))
            (cast 31 : u64))
          : i64)))))

(define (map-ref-f32-bits
  [src : (& src (Array f32 32))]
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (array-ref
        src
        (cast
          (bit-and
            (shr (math.f32-to-bits (array-ref xs i)) (cast 16 : u32))
            (cast 31 : u32))
          : i64)))))

(define (map-cast-i32-index
  [src : (& src (__tl_dyn-array i32))]
  [ix32 : (& ix32 (__tl_dyn-array i32))]
  [out : (&mut out (__tl_dyn-array i32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (array-ref src (cast (array-ref ix32 i) : i64)))))

(define (map-cast-u32-to-f64
  [src : (& src (Slice f64))]
  [ixu32 : (& ixu32 (__tl_dyn-array u32))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (array-ref src (cast (array-ref ixu32 i) : i64)))))

(define (map-helper-i64
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array i64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (helper-affine-i64 (array-ref ks i)))))

(define (map-helper-f64
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (helper-bits-f64 (array-ref xs i)))))

(define (map-helper-f32
  [src : (& src (Slice f32))]
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (helper-bits-f32-slice src (array-ref xs i)))))

(define (map-helper-slice-u32
  [src : (& src (Slice u32))]
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array u32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (helper-slice-u32 src (array-ref ks i)))))

(define (map-helper-buf-u64
  [src : (& src (__tl_dyn-array u64))]
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array u64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (helper-buf-u64 src (array-ref ks i)))))

(define (map-helper-buf-u64-borrow
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array u64))]
  [n : i64]) : unit
  (let
    [local-buf : (__tl_dyn-array u64) (__tl_make-array u64 32)]
    [k : i64 0]
    (while (< k 32)
      (set! (array-ref local-buf k) (array-ref global-u64 k))
      (+= k 1))
    (foreach
      ([i : i64 0 n])
      (set!
        (array-ref out i)
        (let
          [alias (& local-buf)]
          (array-ref alias (+ (* (array-ref ks i) 2) 1)))))))

;; Caller local `global-f64` shadows module global `global-f64`; helper must not
;; inline and capture caller's local array.
(define (map-helper-f64-shadowed-global
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (let
    [global-f64 : (Array f64 32) (make-array f64 32)]
    [k : i64 0]
    (while (< k 32)
      (set! (array-ref global-f64 k) (+ 100.0 (cast k : f64)))
      (+= k 1))
    (foreach
      ([i : i64 0 n])
      (set!
        (array-ref out i)
        (+ (array-ref global-f64 0) (helper-bits-f64 (array-ref xs i)))))))

(define (map-helper-f64-inner-shadowed-global
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (let
      [global-f64 : f64 50.0]
      (set! (array-ref out i) (+ global-f64 (helper-bits-f64 (array-ref xs i)))))))

;; `let`-binding shadowing `foreach` loop index `i` must gather at shadowed `i`
;; for direct `(array-ref tbl1 i)`, `(array-ref tbl2 (+ i 0))`,
;; `(array-ref tbl1 (+ i (array-ref off (program-index))))`, and nested
;; `(array-ref tbl1 (array-ref idx-tbl i))`, then restore outer `i` after `let`.
(define (map-shadowed-loop-index
  [tbl1 : (& tbl1 (__tl_dyn-array i64))]
  [tbl2 : (& tbl2 (__tl_dyn-array i64))]
  [idx-tbl : (& idx-tbl (__tl_dyn-array i64))]
  [ks : (& ks (__tl_dyn-array i64))]
  [off : (& off (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array i64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (+
        (let
          [i : i64 (+ (* (array-ref ks i) 2) 1)]
          (+
            (+ (array-ref tbl1 i) (array-ref tbl2 (+ i 0)))
            (+
              (array-ref tbl1 (+ i (array-ref off (program-index))))
              (array-ref tbl1 (array-ref idx-tbl i)))))
        (array-ref tbl2 i)))))

;; Local fixed array gather + inactive tail OOB protection with bit patterns
;; that produce index >= 16 (out of bounds for 16-entry table) in inactive lanes.
(define (check-local-u32-and-short-f64 [n : i64] [cap : i64]) : bool
  (let
    [local-u32 : (Array u32 32) (make-array u32 32)]
    [short-f64 : (Array f64 16) (make-array f64 16)]
    [ks : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [xs : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [got-u32 : (__tl_dyn-array u32) (__tl_make-array u32 cap)]
    [got-f64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [sentinel-u32 : u32 (cast 0xdeadbeef : u32)]
    [sentinel-f64 : f64 999.5]
    [k : i64 0]
    (while (< k 32)
      (set! (array-ref local-u32 k) (cast (+ (* k 13) 7) : u32))
      (+= k 1))
    (set! k 0)
    (while (< k 16)
      (set! (array-ref short-f64 k) (array-ref global-f64 k))
      (+= k 1))
    (set! k 0)
    (while (< k cap)
      (set!
        (array-ref ks k)
        (if (< k n)
          (% (+ (* k 5) 2) 15)
          (if (= (% k 2) 0)
            10000
            -10000)))
      ;; Active lanes have bits[45..51] in 0..15; inactive tail lanes have 127
      ;; (far past short-f64's length 16) so evaluating them would trap.
      (set!
        (array-ref xs k)
        (if (< k n)
          (math.f64-from-bits
            (shl (cast (% (+ (* k 3) 1) 16) : u64) (cast 45 : u64)))
          (math.f64-from-bits (shl (cast 127 : u64) (cast 45 : u64)))))
      (set! (array-ref got-u32 k) sentinel-u32)
      (set! (array-ref got-f64 k) sentinel-f64)
      (+= k 1))
    (foreach
      ([i : i64 0 n])
      (set!
        (array-ref got-u32 i)
        (array-ref local-u32 (+ (* (array-ref ks i) 2) 1))))
    (foreach
      ([i : i64 0 n])
      (set!
        (array-ref got-f64 i)
        (array-ref
          short-f64
          (cast
            (bit-and
              (shr (math.f64-to-bits (array-ref xs i)) (cast 45 : u64))
              (cast 127 : u64))
            : i64))))
    (set! k 0)
    (while (< k cap)
      (if (< k n)
        (let
          [want-u32 : u32 (array-ref local-u32 (+ (* (array-ref ks k) 2) 1))]
          [want-f64 : f64
            (array-ref
              short-f64
              (cast
                (bit-and
                  (shr (math.f64-to-bits (array-ref xs k)) (cast 45 : u64))
                  (cast 127 : u64))
                : i64))]
          (when
            (or
              (!= (array-ref got-u32 k) want-u32)
              (!=
                (math.f64-to-bits (array-ref got-f64 k))
                (math.f64-to-bits want-f64)))
            (return false)))
        (when
          (or
            (!= (array-ref got-u32 k) sentinel-u32)
            (!=
              (math.f64-to-bits (array-ref got-f64 k))
              (math.f64-to-bits sentinel-f64)))
          (return false)))
      (+= k 1))
    true))

(define (main) : i64
  (let
    [cap : i64 25]
    [sizes : (Array i64 13) (array 0 1 2 3 4 5 7 8 9 15 16 17 21)]
    [buf-i64 : (__tl_dyn-array i64) (__tl_make-array i64 32)]
    [buf-i64-alt : (__tl_dyn-array i64) (__tl_make-array i64 32)]
    [idx-tbl : (__tl_dyn-array i64) (__tl_make-array i64 32)]
    [zero-off : (__tl_dyn-array i64) (__tl_make-array i64 32)]
    [buf-u64 : (__tl_dyn-array u64) (__tl_make-array u64 32)]
    [buf-i32 : (__tl_dyn-array i32) (__tl_make-array i32 32)]
    [buf-u32 : (__tl_dyn-array u32) (__tl_make-array u32 32)]
    [buf-f64 : (__tl_dyn-array f64) (__tl_make-array f64 32)]
    [buf-f32 : (__tl_dyn-array f32) (__tl_make-array f32 32)]
    [arr-f32 : (Array f32 32) (make-array f32 32)]
    [ks : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [ix32 : (__tl_dyn-array i32) (__tl_make-array i32 cap)]
    [ixu32 : (__tl_dyn-array u32) (__tl_make-array u32 cap)]
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [out-i64 : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [out-u64 : (__tl_dyn-array u64) (__tl_make-array u64 cap)]
    [out-i32 : (__tl_dyn-array i32) (__tl_make-array i32 cap)]
    [out-u32 : (__tl_dyn-array u32) (__tl_make-array u32 cap)]
    [out-f64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [out-f32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [k : i64 0]
    [si : i64 0]
    (while (< k 32)
      (set! (array-ref buf-i64 k) (array-ref global-i64 k))
      (set! (array-ref buf-i64-alt k) (+ 500 (* k 11)))
      (set! (array-ref idx-tbl k) (- 31 k))
      (set! (array-ref zero-off k) 0)
      (set! (array-ref buf-u64 k) (array-ref global-u64 k))
      (set! (array-ref buf-i32 k) (array-ref global-i32 k))
      (set! (array-ref buf-u32 k) (cast (+ (* k 19) 3) : u32))
      (set! (array-ref buf-f64 k) (array-ref global-f64 k))
      (set! (array-ref buf-f32 k) (cast (array-ref global-f64 k) : f32))
      (set! (array-ref arr-f32 k) (cast (array-ref global-f64 k) : f32))
      (+= k 1))
    (while (< si (array-length sizes))
      (let
        [n : i64 (array-ref sizes si)]
        [slice-u64 : (& buf-u64 (Slice u64)) (slice-view buf-u64 0 32)]
        [slice-u32 : (& buf-u32 (Slice u32)) (slice-view buf-u32 0 32)]
        [slice-f64 : (& buf-f64 (Slice f64)) (slice-view buf-f64 0 32)]
        [slice-f32 : (& buf-f32 (Slice f32)) (slice-view buf-f32 0 32)]
        (set! k 0)
        (while (< k cap)
          ;; Active lanes stay in 0..15 (so 2*k+1 in 1..31); inactive tail lanes
          ;; hold out-of-range values to prove they neither trap nor load.
          (set!
            (array-ref ks k)
            (if (< k n)
              (% (+ (* k 7) 3) 15)
              (if (= (% k 2) 0)
                5000
                -5000)))
          (set!
            (array-ref ix32 k)
            (if (< k n)
              (cast (% (+ (* k 5) 1) 32) : i32)
              (cast -999 : i32)))
          (set!
            (array-ref ixu32 k)
            (if (< k n)
              (cast (% (+ (* k 11) 2) 32) : u32)
              (cast 9999 : u32)))
          (set!
            (array-ref xs64 k)
            (math.f64-from-bits
              (shl (cast (% (+ (* k 9) 4) 32) : u64) (cast 45 : u64))))
          (set!
            (array-ref xs32 k)
            (math.f32-from-bits
              (shl (cast (% (+ (* k 13) 5) 32) : u32) (cast 16 : u32))))
          (set! (array-ref out-i64 k) -777)
          (set! (array-ref out-u64 k) (cast 777 : u64))
          (set! (array-ref out-i32 k) (cast -77 : i32))
          (set! (array-ref out-u32 k) (cast 77 : u32))
          (set! (array-ref out-f64 k) -77.5)
          (set! (array-ref out-f32 k) (ann -77.5 : f32))
          (+= k 1))
        (map-buf-i64 (& buf-i64) (& ks) (&mut out-i64) n)
        (map-slice-u64 slice-u64 (& ks) (&mut out-u64) n)
        (map-global-i32 (& ks) (&mut out-i32) n)
        (map-ref-f64-bits (& global-f64) (& xs64) (&mut out-f64) n)
        (map-ref-f32-bits (& arr-f32) (& xs32) (&mut out-f32) n)
        (set! k 0)
        (while (< k cap)
          (if (< k n)
            (let
              [idx : i64 (+ (* (array-ref ks k) 2) 1)]
              [idx64 : i64
                (cast
                  (bit-and
                    (shr (math.f64-to-bits (array-ref xs64 k)) (cast 45 : u64))
                    (cast 31 : u64))
                  : i64)]
              [idx32 : i64
                (cast
                  (bit-and
                    (shr (math.f32-to-bits (array-ref xs32 k)) (cast 16 : u32))
                    (cast 31 : u32))
                  : i64)]
              (when
                (!= (array-ref out-i64 k) (array-ref buf-i64 idx))
                (return 1))
              (when
                (!= (array-ref out-u64 k) (array-ref buf-u64 idx))
                (return 2))
              (when
                (!= (array-ref out-i32 k) (array-ref global-i32 idx))
                (return 3))
              (when
                (!=
                  (math.f64-to-bits (array-ref out-f64 k))
                  (math.f64-to-bits (array-ref global-f64 idx64)))
                (return 4))
              (when
                (!=
                  (math.f32-to-bits (array-ref out-f32 k))
                  (math.f32-to-bits (array-ref arr-f32 idx32)))
                (return 5)))
            (begin
              (when (!= (array-ref out-i64 k) -777) (return 6))
              (when (!= (array-ref out-u64 k) (cast 777 : u64)) (return 7))
              (when (!= (array-ref out-i32 k) (cast -77 : i32)) (return 8))))
          (+= k 1))
        ;; Cast index maps (i32 -> i64 and u32 -> i64) + inlined helpers.
        (map-cast-i32-index (& buf-i32) (& ix32) (&mut out-i32) n)
        (map-cast-u32-to-f64 slice-f64 (& ixu32) (&mut out-f64) n)
        (set! k 0)
        (while (< k n)
          (when
            (!=
              (array-ref out-i32 k)
              (array-ref buf-i32 (cast (array-ref ix32 k) : i64)))
            (return 9))
          (when
            (!=
              (math.f64-to-bits (array-ref out-f64 k))
              (math.f64-to-bits
                (array-ref buf-f64 (cast (array-ref ixu32 k) : i64))))
            (return 10))
          (+= k 1))
        (map-helper-i64 (& ks) (&mut out-i64) n)
        (map-helper-f64 (& xs64) (&mut out-f64) n)
        (map-helper-f32 slice-f32 (& xs32) (&mut out-f32) n)
        (map-helper-slice-u32 slice-u32 (& ks) (&mut out-u32) n)
        (map-helper-buf-u64 (& buf-u64) (& ks) (&mut out-u64) n)
        (set! k 0)
        (while (< k n)
          (when
            (!= (array-ref out-i64 k) (helper-affine-i64 (array-ref ks k)))
            (return 11))
          (when
            (!=
              (math.f64-to-bits (array-ref out-f64 k))
              (math.f64-to-bits (helper-bits-f64 (array-ref xs64 k))))
            (return 12))
          (when
            (!=
              (math.f32-to-bits (array-ref out-f32 k))
              (math.f32-to-bits
                (helper-bits-f32-slice slice-f32 (array-ref xs32 k))))
            (return 13))
          (when
            (!=
              (array-ref out-u32 k)
              (helper-slice-u32 slice-u32 (array-ref ks k)))
            (return 14))
          (when
            (!=
              (array-ref out-u64 k)
              (helper-buf-u64 (& buf-u64) (array-ref ks k)))
            (return 15))
          (+= k 1))
        (unless (check-local-u32-and-short-f64 n cap) (return 16))
        (map-helper-buf-u64-borrow (& ks) (&mut out-u64) n)
        (map-helper-f64-shadowed-global (& xs64) (&mut out-f64) n)
        (map-shadowed-loop-index
          (& buf-i64)
          (& buf-i64-alt)
          (& idx-tbl)
          (& ks)
          (& zero-off)
          (&mut out-i64)
          n)
        (set! k 0)
        (while (< k n)
          (when
            (!=
              (array-ref out-u64 k)
              (helper-buf-u64 (& buf-u64) (array-ref ks k)))
            (return 17))
          (when
            (!=
              (math.f64-to-bits (array-ref out-f64 k))
              (math.f64-to-bits (+ 100.0 (helper-bits-f64 (array-ref xs64 k)))))
            (return 18))
          (let
            [si-k : i64 (+ (* (array-ref ks k) 2) 1)]
            [want-i64 : i64
              (+
                (+
                  (+ (array-ref buf-i64 si-k) (array-ref buf-i64-alt si-k))
                  (+
                    (array-ref buf-i64 si-k)
                    (array-ref buf-i64 (array-ref idx-tbl si-k))))
                (array-ref buf-i64-alt k))]
            (when (!= (array-ref out-i64 k) want-i64) (return 19)))
          (+= k 1))
        (map-helper-f64-inner-shadowed-global (& xs64) (&mut out-f64) n)
        (set! k 0)
        (while (< k n)
          (when
            (!=
              (math.f64-to-bits (array-ref out-f64 k))
              (math.f64-to-bits (+ 50.0 (helper-bits-f64 (array-ref xs64 k)))))
            (return 20))
          (+= k 1)))
      (+= si 1))
    42))