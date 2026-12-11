;; #8348: SPMD math completeness — packed float-bit classification, unmasked
;; and masked abs/copy-sign, masked and partial-tail sqrt with inactive-lane
;; sanitization (AVX2) and EVEX zero-masking (AVX-512), once-only evaluation
;; for math.abs/math.sqrt macros, guard-page inactive-lane load+sqrt safety,
;; and bit-exact IEEE-754 goldens across scalar, SSE2, AVX2, and AVX-512.
(import stdlib.math)

(cfg linux (extern (tl_alloc [bytes : u64]) : u64))

;; --- Packed f64 classification kernels (bool output arrays) ---
(define (classify-f64-nan-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-nan? (array-ref xs i)))))

(define (classify-f64-finite-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-finite? (array-ref xs i)))))

(define (classify-f64-infinite-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-infinite? (array-ref xs i)))))

(define (classify-f64-normal-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-normal? (array-ref xs i)))))

(define (classify-f64-subnormal-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-subnormal? (array-ref xs i)))))

(define (classify-f64-negzero-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-negative-zero? (array-ref xs i)))))

(define (classify-f64-signbit-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-sign-bit? (array-ref xs i)))))

(define (classify-f64-signedzero-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-signed-zero? (array-ref xs i)))))

(define (classify-f64-poszero-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f64-positive-zero? (array-ref xs i)))))

(define (classify-f64-direct-bitexpr-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (=
        (bit-and (math.f64-to-bits (array-ref xs i)) 0x7ff0000000000000)
        (cast 0 : u64)))))

;; --- Packed f32 classification kernels (bool output arrays) ---
(define (classify-f32-nan-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-nan? (array-ref xs i)))))

(define (classify-f32-finite-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-finite? (array-ref xs i)))))

(define (classify-f32-infinite-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-infinite? (array-ref xs i)))))

(define (classify-f32-normal-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-normal? (array-ref xs i)))))

(define (classify-f32-subnormal-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-subnormal? (array-ref xs i)))))

(define (classify-f32-negzero-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-negative-zero? (array-ref xs i)))))

(define (classify-f32-signbit-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array bool))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.f32-sign-bit? (array-ref xs i)))))

;; --- Unmasked and masked abs / copy-sign ---
(define (unmasked-abs-copysign-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set!
      (array-ref out i)
      (math.f64-copy-sign (math.f64-abs (array-ref xs i)) (array-ref ys i)))))

(define (masked-abs-copysign-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [ys : (& ys (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (let
      [x : f64 (array-ref xs i)]
      [y : f64 (array-ref ys i)]
      (set!
        (array-ref out i)
        (if (math.f64-sign-bit? y)
          (math.f64-copy-sign x y)
          (math.f64-abs x))))))

(define (masked-abs-copysign-f32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [ys : (& ys (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (let
      [x : f32 (array-ref xs i)]
      [y : f32 (array-ref ys i)]
      (set!
        (array-ref out i)
        (if (math.f32-sign-bit? y)
          (math.f32-copy-sign x y)
          (math.f32-abs x))))))

;; --- Unmasked, partial-tail, and masked sqrt (including computed sqrt(x - 1.0)) ---
(define (tail-sqrt-minus-one-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.sqrt (- (array-ref xs i) 1.0)))))

(define (tail-sqrt-minus-one-f32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (math.sqrt (- (array-ref xs i) (ann 1.0 : f32))))))

(define (masked-sqrt-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (let
      [x : f64 (array-ref xs i)]
      (set!
        (array-ref out i)
        (if (and (math.f64-finite? x) (>= x 0.0))
          (math.f64-sqrt x)
          0.0)))))

(define (masked-sqrt-f32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (let
      [x : f32 (array-ref xs i)]
      (set!
        (array-ref out i)
        (if (and (math.f32-finite? x) (>= x (ann 0.0 : f32)))
          (math.f32-sqrt x)
          (ann 0.0 : f32))))))

(define (masked-sqrt-minus-one-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (let
      [x : f64 (array-ref xs i)]
      (set!
        (array-ref out i)
        (if (and (math.f64-finite? x) (>= x 1.0))
          (math.sqrt (- x 1.0))
          -2.0)))))

;; Masked branches whose condition is only a lane compare: nothing in the
;; condition emits `pand`/`vpand`, so the shape cases pin the active-mask
;; sanitization in front of the packed sqrt. Inactive lanes see `0.0 - 1.0`.
(define (lane-masked-sqrt-minus-one-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]
  [limit : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (if (< i limit)
      (set! (array-ref out i) (math.sqrt (- (array-ref xs i) 1.0)))
      unit)))

(define (lane-masked-sqrt-minus-one-f32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]
  [limit : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (if (< i limit)
      (set! (array-ref out i) (math.sqrt (- (array-ref xs i) (ann 1.0 : f32))))
      unit)))

(define (macro-abs-f64-map
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (math.abs (array-ref xs i)))))

(define (macro-abs-f32-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (math.abs (array-ref xs i)))))

;; --- Once-only macro evaluation checks ---
(define (test-macro-once-only) : bool
  (let
    [calls64 : i64 0]
    [calls32 : i64 0]
    [a64 : f64
      (math.abs
        (begin
          (+= calls64 1)
          -9.5))]
    [s64 : f64
      (math.sqrt
        (begin
          (+= calls64 1)
          81.0))]
    [a32 : f32
      (math.abs
        (begin
          (+= calls32 1)
          (ann -4.25 : f32)))]
    [s32 : f32
      (math.sqrt
        (begin
          (+= calls32 1)
          (ann 25.0 : f32)))]
    (and
      (= calls64 2)
      (= calls32 2)
      (= (math.f64-to-bits a64) (math.f64-to-bits 9.5))
      (= (math.f64-to-bits s64) (math.f64-to-bits 9.0))
      (= (math.f32-to-bits a32) (math.f32-to-bits (ann 4.25 : f32)))
      (= (math.f32-to-bits s32) (math.f32-to-bits (ann 5.0 : f32))))))

;; --- Shared deterministic special-value + PRNG bit-pattern generators ---
(define (prng-next [state : u64]) : u64
  (let
    [x : u64 (bit-xor state (shr state (cast 12 : u64)))]
    [y : u64 (bit-xor x (shl x (cast 25 : u64)))]
    (bit-xor y (shr y (cast 27 : u64)))))

(define (corpus-f64-bits [i : i64]) : u64
  (cond
    [(= i 0) (cast 0x0000000000000000 : u64)]
    [(= i 1) (cast 0x8000000000000000 : u64)]
    [(= i 2) (cast 0x0000000000000001 : u64)]
    [(= i 3) (cast 0x000fffffffffffff : u64)]
    [(= i 4) (cast 0x8000000000000001 : u64)]
    [(= i 5) (cast 0x800fffffffffffff : u64)]
    [(= i 6) (cast 0x0010000000000000 : u64)]
    [(= i 7) (cast 0x3ff0000000000000 : u64)]
    [(= i 8) (cast 0x4000000000000000 : u64)]
    [(= i 9) (cast 0x4008000000000000 : u64)]
    [(= i 10) (cast 0x4024000000000000 : u64)]
    [(= i 11) (cast 0x3fb999999999999a : u64)]
    [(= i 12) (cast 0x7fefffffffffffff : u64)]
    [(= i 13) (cast 0xbff0000000000000 : u64)]
    [(= i 14) (cast 0xc024000000000000 : u64)]
    [(= i 15) (cast 0x7ff0000000000000 : u64)]
    [(= i 16) (cast 0xfff0000000000000 : u64)]
    [(= i 17) (cast 0x7ff8000000000000 : u64)]
    [(= i 18) (cast 0x7ff8000000001234 : u64)]
    [(= i 19) (cast 0xfff800000000cafe : u64)]
    ;; Signaling NaNs (both signs) to test inactive-lane suppression.
    [(= i 20) (cast 0x7ff0000000000001 : u64)]
    [(= i 21) (cast 0xfff4000000005678 : u64)]
    [else
      (let
        [s : u64 (prng-next (+ (cast 0x9e3779b97f4a7c15 : u64) (cast i : u64)))]
        (prng-next s))]))

(define (corpus-f32-bits [i : i64]) : u32
  (cond
    [(= i 0) (cast 0x00000000 : u32)]
    [(= i 1) (cast 0x80000000 : u32)]
    [(= i 2) (cast 0x00000001 : u32)]
    [(= i 3) (cast 0x007fffff : u32)]
    [(= i 4) (cast 0x80000001 : u32)]
    [(= i 5) (cast 0x807fffff : u32)]
    [(= i 6) (cast 0x00800000 : u32)]
    [(= i 7) (cast 0x3f800000 : u32)]
    [(= i 8) (cast 0x40000000 : u32)]
    [(= i 9) (cast 0x40400000 : u32)]
    [(= i 10) (cast 0x41200000 : u32)]
    [(= i 11) (cast 0x3dcccccd : u32)]
    [(= i 12) (cast 0x7f7fffff : u32)]
    [(= i 13) (cast 0xbf800000 : u32)]
    [(= i 14) (cast 0xc1200000 : u32)]
    [(= i 15) (cast 0x7f800000 : u32)]
    [(= i 16) (cast 0xff800000 : u32)]
    [(= i 17) (cast 0x7fc00000 : u32)]
    [(= i 18) (cast 0x7fc01234 : u32)]
    [(= i 19) (cast 0xffc0cafe : u32)]
    ;; Signaling NaNs (both signs).
    [(= i 20) (cast 0x7f800001 : u32)]
    [(= i 21) (cast 0xffa05678 : u32)]
    [else
      (let
        [s : u64 (prng-next (+ (cast 0xd1b54a32d192ed03 : u64) (cast i : u64)))]
        (cast (bit-and s (cast 0xffffffff : u64)) : u32))]))

;; --- Bit-exact IEEE-754 sqrt goldens (binary64 and binary32) ---
(define (test-sqrt-goldens) : bool
  (let
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 9)]
    [want64 : (__tl_dyn-array u64) (__tl_make-array u64 9)]
    [out64 : (__tl_dyn-array f64) (__tl_make-array f64 9)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 9)]
    [want32 : (__tl_dyn-array u32) (__tl_make-array u32 9)]
    [out32 : (__tl_dyn-array f32) (__tl_make-array f32 9)]
    ;; Positive inputs + signed zero + subnormals + max finite + +inf
    (set! (array-ref xs64 0) 0.0)
    (set! (array-ref want64 0) (cast 0x0000000000000000 : u64))
    (set! (array-ref xs64 1) -0.0)
    (set! (array-ref want64 1) (cast 0x8000000000000000 : u64))
    (set! (array-ref xs64 2) 2.0)
    (set! (array-ref want64 2) (cast 0x3ff6a09e667f3bcd : u64))
    (set! (array-ref xs64 3) 3.0)
    (set! (array-ref want64 3) (cast 0x3ffbb67ae8584caa : u64))
    (set! (array-ref xs64 4) 10.0)
    (set! (array-ref want64 4) (cast 0x40094c583ada5b53 : u64))
    (set! (array-ref xs64 5) (math.f64-from-bits (cast 1 : u64)))
    (set! (array-ref want64 5) (cast 0x1e60000000000000 : u64))
    (set!
      (array-ref xs64 6)
      (math.f64-from-bits (cast 0x000fffffffffffff : u64)))
    (set! (array-ref want64 6) (cast 0x1fffffffffffffff : u64))
    (set!
      (array-ref xs64 7)
      (math.f64-from-bits (cast 0x7fefffffffffffff : u64)))
    (set! (array-ref want64 7) (cast 0x5fefffffffffffff : u64))
    (set! (array-ref xs64 8) (math.f64-positive-infinity))
    (set! (array-ref want64 8) (cast 0x7ff0000000000000 : u64))
    (set! (array-ref xs32 0) (ann 0.0 : f32))
    (set! (array-ref want32 0) (cast 0x00000000 : u32))
    (set! (array-ref xs32 1) (ann -0.0 : f32))
    (set! (array-ref want32 1) (cast 0x80000000 : u32))
    (set! (array-ref xs32 2) (ann 2.0 : f32))
    (set! (array-ref want32 2) (cast 0x3fb504f3 : u32))
    (set! (array-ref xs32 3) (ann 3.0 : f32))
    (set! (array-ref want32 3) (cast 0x3fddb3d7 : u32))
    (set! (array-ref xs32 4) (ann 10.0 : f32))
    (set! (array-ref want32 4) (cast 0x404a62c2 : u32))
    (set! (array-ref xs32 5) (math.f32-from-bits (cast 1 : u32)))
    (set! (array-ref want32 5) (cast 0x1a3504f3 : u32))
    (set! (array-ref xs32 6) (math.f32-from-bits (cast 0x007fffff : u32)))
    (set! (array-ref want32 6) (cast 0x1fffffff : u32))
    (set! (array-ref xs32 7) (math.f32-from-bits (cast 0x7f7fffff : u32)))
    (set! (array-ref want32 7) (cast 0x5f7fffff : u32))
    (set! (array-ref xs32 8) (math.f32-positive-infinity))
    (set! (array-ref want32 8) (cast 0x7f800000 : u32))
    (foreach
      ([i : i64 0 9])
      (set! (array-ref out64 i) (math.sqrt (array-ref xs64 i))))
    (foreach
      ([i : i64 0 9])
      (set! (array-ref out32 i) (math.sqrt (array-ref xs32 i))))
    (let
      [i : i64 0]
      (while (< i 9)
        (when
          (!= (math.f64-to-bits (array-ref out64 i)) (array-ref want64 i))
          (return false))
        (when
          (!= (math.f32-to-bits (array-ref out32 i)) (array-ref want32 i))
          (return false))
        (+= i 1)))
    true))

;; --- Guard-page inactive-lane float load + sqrt safety (Linux mmap/munmap) ---
(cfg
  linux
  (define (write-i64! [addr : i64] [value : i64]) : unit
    (unsafe
      (ptr-write! (int->ptr (cast addr : u64) : (MutPtr i64)) value))))

(cfg
  linux
  (define (write-f64! [addr : i64] [value : f64]) : unit
    (unsafe
      (ptr-write! (int->ptr (cast addr : u64) : (MutPtr f64)) value))))

(cfg
  linux
  (define (read-f64 [addr : i64]) : f64
    (unsafe
      (ptr-read (int->ptr (cast addr : u64) : (Ptr f64))))))

(cfg
  linux
  (define (array-f64-from-raw [data : i64] [len : i64]) : (__tl_dyn-array f64)
    (let
      [descriptor : i64 (cast (tl_alloc (cast 16 : u64)) : i64)]
      (write-i64! descriptor data)
      (write-i64! (+ descriptor 8) len)
      (unsafe
        (ptr-read
          (int->ptr (cast descriptor : u64) : (Ptr (__tl_dyn-array f64))))))))

(cfg
  linux
  (define (guard-masked-sqrt-copy
    [source : (& source (__tl_dyn-array f64))]
    [destination : (&mut destination (__tl_dyn-array f64))]
    [limit : i64]) : unit
    (foreach
      ([i : i64 0 8])
      (if (< i limit)
        (set!
          (array-ref destination i)
          (math.f64-sqrt (- (array-ref source i) 1.0)))
        unit))))

(cfg
  linux
  (define (test-guard-page-sqrt [active : i64]) : bool
    (let
      [source-map : i64
        (unsafe
          (syscall 9 0 8192 3 34 -1 0))]
      [destination-map : i64
        (unsafe
          (syscall 9 0 8192 3 34 -1 0))]
      (if (or (< source-map 0) (< destination-map 0))
        false
        (let
          [source-data : i64 (+ source-map (- 4096 (* active 8)))]
          [destination-data : i64 (+ destination-map (- 4096 (* active 8)))]
          [s-guard : i64
            (unsafe
              (syscall 11 (+ source-map 4096) 4096))]
          [d-guard : i64
            (unsafe
              (syscall 11 (+ destination-map 4096) 4096))]
          (if (or (!= s-guard 0) (!= d-guard 0))
            false
            (let
              [src-tail : (__tl_dyn-array f64)
                (array-f64-from-raw source-data active)]
              [dst-tail : (__tl_dyn-array f64)
                (array-f64-from-raw destination-data active)]
              [src-masked : (__tl_dyn-array f64)
                (array-f64-from-raw source-data 8)]
              [dst-masked : (__tl_dyn-array f64)
                (array-f64-from-raw destination-data 8)]
              [i : i64 0]
              [ok : bool true]
              ;; Test 1: predicated direct-map tail `sqrt(x - 1.0)` ending at guard page.
              (while (< i active)
                (write-f64!
                  (+ source-data (* i 8))
                  (cast (+ 1 (* (+ i 2) (+ i 2))) : f64))
                (write-f64! (+ destination-data (* i 8)) -99.0)
                (+= i 1))
              (tail-sqrt-minus-one-f64-map (& src-tail) (&mut dst-tail) active)
              (set! i 0)
              (while (< i active)
                (when
                  (!=
                    (math.f64-to-bits (read-f64 (+ destination-data (* i 8))))
                    (math.f64-to-bits (cast (+ i 2) : f64)))
                  (set! ok false))
                (+= i 1))
              ;; Test 2: masked `if (< i active)` load + `sqrt(x - 1.0)` ending at guard page.
              (set! i 0)
              (while (< i active)
                (write-f64! (+ destination-data (* i 8)) -99.0)
                (+= i 1))
              (guard-masked-sqrt-copy (& src-masked) (&mut dst-masked) active)
              (set! i 0)
              (while (< i active)
                (when
                  (!=
                    (math.f64-to-bits (read-f64 (+ destination-data (* i 8))))
                    (math.f64-to-bits (cast (+ i 2) : f64)))
                  (set! ok false))
                (+= i 1))
              (let
                [s-free : i64
                  (unsafe
                    (syscall 11 source-map 4096))]
                [d-free : i64
                  (unsafe
                    (syscall 11 destination-map 4096))]
                (and ok (= s-free 0) (= d-free 0))))))))))

(cfg
  windows
  (define (test-guard-page-sqrt [_active : i64]) : bool
    true))

(define (main) : i64
  (when (not (test-macro-once-only)) (return 1))
  (when (not (test-sqrt-goldens)) (return 2))
  (when
    (not
      (and
        (test-guard-page-sqrt 1)
        (test-guard-page-sqrt 2)
        (test-guard-page-sqrt 3)
        (test-guard-page-sqrt 5)
        (test-guard-page-sqrt 7)))
    (return 3))
  (let
    [cap : i64 37]
    [xs64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [ys64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [xs32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [ys32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [pos64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [pos32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [out-b : (__tl_dyn-array bool) (__tl_make-array bool cap)]
    [out64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [out32 : (__tl_dyn-array f32) (__tl_make-array f32 cap)]
    [sizes : (Array i64 11) (array 0 1 2 3 4 5 7 8 9 17 37)]
    [i : i64 0]
    [s-idx : i64 0]
    (while (< i cap)
      (set! (array-ref xs64 i) (math.f64-from-bits (corpus-f64-bits i)))
      (set!
        (array-ref ys64 i)
        (math.f64-from-bits (corpus-f64-bits (% (+ i 7) cap))))
      (set! (array-ref xs32 i) (math.f32-from-bits (corpus-f32-bits i)))
      (set!
        (array-ref ys32 i)
        (math.f32-from-bits (corpus-f32-bits (% (+ i 7) cap))))
      ;; Inputs >= 1.0 for tail `sqrt(x - 1.0)` so active lanes are valid while
      ;; inactive zero-filled tail lanes compute `0.0 - 1.0 = -1.0` before sanitization.
      (set! (array-ref pos64 i) (cast (+ 1 (* (+ i 1) (+ i 1))) : f64))
      (set! (array-ref pos32 i) (cast (+ 1 (* (+ i 1) (+ i 1))) : f32))
      (+= i 1))
    (while (< s-idx (array-length sizes))
      (let
        [n : i64 (array-ref sizes s-idx)]
        ;; f64 classifications
        (classify-f64-nan-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-nan? (array-ref xs64 i)))
            (return 10))
          (+= i 1))
        (classify-f64-finite-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-finite? (array-ref xs64 i)))
            (return 11))
          (+= i 1))
        (classify-f64-infinite-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-infinite? (array-ref xs64 i)))
            (return 12))
          (+= i 1))
        (classify-f64-normal-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-normal? (array-ref xs64 i)))
            (return 13))
          (+= i 1))
        (classify-f64-subnormal-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-subnormal? (array-ref xs64 i)))
            (return 14))
          (+= i 1))
        (classify-f64-negzero-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (array-ref out-b i)
              (math.f64-negative-zero? (array-ref xs64 i)))
            (return 15))
          (+= i 1))
        (classify-f64-signbit-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-sign-bit? (array-ref xs64 i)))
            (return 16))
          (+= i 1))
        (classify-f64-signedzero-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f64-signed-zero? (array-ref xs64 i)))
            (return 17))
          (+= i 1))
        (classify-f64-poszero-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (array-ref out-b i)
              (math.f64-positive-zero? (array-ref xs64 i)))
            (return 18))
          (+= i 1))
        (classify-f64-direct-bitexpr-map (& xs64) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (array-ref out-b i)
              (=
                (bit-and
                  (math.f64-to-bits (array-ref xs64 i))
                  0x7ff0000000000000)
                (cast 0 : u64)))
            (return 19))
          (+= i 1))
        ;; f32 classifications
        (classify-f32-nan-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f32-nan? (array-ref xs32 i)))
            (return 20))
          (+= i 1))
        (classify-f32-finite-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f32-finite? (array-ref xs32 i)))
            (return 21))
          (+= i 1))
        (classify-f32-infinite-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f32-infinite? (array-ref xs32 i)))
            (return 22))
          (+= i 1))
        (classify-f32-normal-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f32-normal? (array-ref xs32 i)))
            (return 23))
          (+= i 1))
        (classify-f32-subnormal-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f32-subnormal? (array-ref xs32 i)))
            (return 24))
          (+= i 1))
        (classify-f32-negzero-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (array-ref out-b i)
              (math.f32-negative-zero? (array-ref xs32 i)))
            (return 25))
          (+= i 1))
        (classify-f32-signbit-map (& xs32) (&mut out-b) n)
        (set! i 0)
        (while (< i n)
          (when
            (!= (array-ref out-b i) (math.f32-sign-bit? (array-ref xs32 i)))
            (return 26))
          (+= i 1))
        ;; Unmasked + masked abs / copy-sign (exact bit preservation incl. NaN payloads)
        (unmasked-abs-copysign-f64-map (& xs64) (& ys64) (&mut out64) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (math.f64-to-bits (array-ref out64 i))
              (math.f64-to-bits
                (math.f64-copy-sign
                  (math.f64-abs (array-ref xs64 i))
                  (array-ref ys64 i))))
            (return 30))
          (+= i 1))
        (masked-abs-copysign-f64-map (& xs64) (& ys64) (&mut out64) n)
        (set! i 0)
        (while (< i n)
          (let
            [x : f64 (array-ref xs64 i)]
            [y : f64 (array-ref ys64 i)]
            [want : f64
              (if (math.f64-sign-bit? y)
                (math.f64-copy-sign x y)
                (math.f64-abs x))]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 31)))
          (+= i 1))
        (masked-abs-copysign-f32-map (& xs32) (& ys32) (&mut out32) n)
        (set! i 0)
        (while (< i n)
          (let
            [x : f32 (array-ref xs32 i)]
            [y : f32 (array-ref ys32 i)]
            [want : f32
              (if (math.f32-sign-bit? y)
                (math.f32-copy-sign x y)
                (math.f32-abs x))]
            (when
              (!=
                (math.f32-to-bits (array-ref out32 i))
                (math.f32-to-bits want))
              (return 32)))
          (+= i 1))
        ;; Partial-tail sqrt(x - 1.0) + masked sqrt with inactive negative/sNaN inputs
        (tail-sqrt-minus-one-f64-map (& pos64) (&mut out64) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (math.f64-to-bits (array-ref out64 i))
              (math.f64-to-bits (math.f64-sqrt (- (array-ref pos64 i) 1.0))))
            (return 40))
          (+= i 1))
        (tail-sqrt-minus-one-f32-map (& pos32) (&mut out32) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (math.f32-to-bits (array-ref out32 i))
              (math.f32-to-bits
                (math.f32-sqrt (- (array-ref pos32 i) (ann 1.0 : f32)))))
            (return 41))
          (+= i 1))
        (masked-sqrt-f64-map (& xs64) (&mut out64) n)
        (set! i 0)
        (while (< i n)
          (let
            [x : f64 (array-ref xs64 i)]
            [want : f64
              (if (and (math.f64-finite? x) (>= x 0.0))
                (math.f64-sqrt x)
                0.0)]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 42)))
          (+= i 1))
        (masked-sqrt-f32-map (& xs32) (&mut out32) n)
        (set! i 0)
        (while (< i n)
          (let
            [x : f32 (array-ref xs32 i)]
            [want : f32
              (if (and (math.f32-finite? x) (>= x (ann 0.0 : f32)))
                (math.f32-sqrt x)
                (ann 0.0 : f32))]
            (when
              (!=
                (math.f32-to-bits (array-ref out32 i))
                (math.f32-to-bits want))
              (return 43)))
          (+= i 1))
        (masked-sqrt-minus-one-f64-map (& xs64) (&mut out64) n)
        (set! i 0)
        (while (< i n)
          (let
            [x : f64 (array-ref xs64 i)]
            [want : f64
              (if (and (math.f64-finite? x) (>= x 1.0))
                (math.f64-sqrt (- x 1.0))
                -2.0)]
            (when
              (!=
                (math.f64-to-bits (array-ref out64 i))
                (math.f64-to-bits want))
              (return 44)))
          (+= i 1))
        ;; Lane-compare masked sqrt(x - 1.0): active lanes written, the rest kept.
        (let
          [limit : i64 (/ (* n 2) 3)]
          (set! i 0)
          (while (< i n)
            (set! (array-ref out64 i) -2.0)
            (set! (array-ref out32 i) (ann -2.0 : f32))
            (+= i 1))
          (lane-masked-sqrt-minus-one-f64-map (& pos64) (&mut out64) n limit)
          (lane-masked-sqrt-minus-one-f32-map (& pos32) (&mut out32) n limit)
          (set! i 0)
          (while (< i n)
            (let
              [want64 : f64
                (if (< i limit)
                  (math.f64-sqrt (- (array-ref pos64 i) 1.0))
                  -2.0)]
              [want32 : f32
                (if (< i limit)
                  (math.f32-sqrt (- (array-ref pos32 i) (ann 1.0 : f32)))
                  (ann -2.0 : f32))]
              (when
                (!=
                  (math.f64-to-bits (array-ref out64 i))
                  (math.f64-to-bits want64))
                (return 47))
              (when
                (!=
                  (math.f32-to-bits (array-ref out32 i))
                  (math.f32-to-bits want32))
                (return 48)))
            (+= i 1)))
        ;; math.abs macro on finite + non-NaN lanes (and check NaN class)
        (macro-abs-f64-map (& pos64) (&mut out64) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (math.f64-to-bits (array-ref out64 i))
              (math.f64-to-bits (math.abs (array-ref pos64 i))))
            (return 45))
          (+= i 1))
        (macro-abs-f32-map (& pos32) (&mut out32) n)
        (set! i 0)
        (while (< i n)
          (when
            (!=
              (math.f32-to-bits (array-ref out32 i))
              (math.f32-to-bits (math.abs (array-ref pos32 i))))
            (return 46))
          (+= i 1)))
      (+= s-idx 1))
    42))