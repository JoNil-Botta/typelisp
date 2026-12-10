;; Packed f32/f64 Add/Mul IEEE LHS NaN payload preservation across Scalar,
;; SSE2, AVX2, and AVX-512 at O0/O1/O2:
;; - LHS load + splat RHS (must not fold to `reg op mem` in VEX/EVEX)
;; - splat LHS + RHS load (must not swap to `addr op reg` in SSE2)
;; - array LHS + array RHS
;; - reg-reg with live LHS and dying RHS (exercises `dst == rhs` in SSE2)
(import stdlib.math)

(define (lhs-load-add-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : f32]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ (array-ref a i) b))))

(define (lhs-load-mul-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : f32]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (* (array-ref a i) b))))

(define (rhs-load-add-f32
  [a : f32]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ a (array-ref b i)))))

(define (rhs-load-mul-f32
  [a : f32]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (* a (array-ref b i)))))

(define (pair-add-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref a i) (array-ref b i)))))

(define (pair-mul-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (* (array-ref a i) (array-ref b i)))))

;; Live-LHS / dying-RHS reg-reg shape: `x` stays live across both ops and is
;; stored to `keep`, while `y` dies at the binop (inducing `dst == rhs`).
(define (live-lhs-add-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [keep : (&mut keep (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (begin
      (set!
        (array-ref out i)
        (+ (array-ref a i) (+ (array-ref b i) (ann 0.0 : f32))))
      (set! (array-ref keep i) (array-ref a i)))))

(define (live-lhs-mul-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [keep : (&mut keep (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (begin
      (set!
        (array-ref out i)
        (* (array-ref a i) (* (array-ref b i) (ann 1.0 : f32))))
      (set! (array-ref keep i) (array-ref a i)))))

(define (lhs-load-add-f64
  [a : (& a (__tl_dyn-array f64))]
  [b : f64]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ (array-ref a i) b))))

(define (lhs-load-mul-f64
  [a : (& a (__tl_dyn-array f64))]
  [b : f64]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (* (array-ref a i) b))))

(define (rhs-load-add-f64
  [a : f64]
  [b : (& b (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ a (array-ref b i)))))

(define (rhs-load-mul-f64
  [a : f64]
  [b : (& b (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (* a (array-ref b i)))))

(define (pair-add-f64
  [a : (& a (__tl_dyn-array f64))]
  [b : (& b (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (+ (array-ref a i) (array-ref b i)))))

(define (pair-mul-f64
  [a : (& a (__tl_dyn-array f64))]
  [b : (& b (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (* (array-ref a i) (array-ref b i)))))

(define (live-lhs-add-f64
  [a : (& a (__tl_dyn-array f64))]
  [b : (& b (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [keep : (&mut keep (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (begin
      (set! (array-ref out i) (+ (array-ref a i) (+ (array-ref b i) 0.0)))
      (set! (array-ref keep i) (array-ref a i)))))

(define (live-lhs-mul-f64
  [a : (& a (__tl_dyn-array f64))]
  [b : (& b (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [keep : (&mut keep (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (begin
      (set! (array-ref out i) (* (array-ref a i) (* (array-ref b i) 1.0)))
      (set! (array-ref keep i) (array-ref a i)))))

;; Non-NaN constant + NaN (and NaN + non-NaN constant, and const * (a - b)):
;; provably non-NaN constant operands allow bit-exact commuting while preserving
;; the NaN operand's exact payload identically across Scalar/SSE2/AVX2/AVX-512.
(define (const-lhs-mul-f32
  [a : (& a (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [w : f32 (ann 0.0625 : f32)]
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (* w (array-ref a i))))))

(define (const-rhs-add-f32
  [a : (& a (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [w : f32 (ann 0.25 : f32)]
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ (array-ref a i) w)))))

(define (const-lhs-scale-diff-f32
  [a : (& a (__tl_dyn-array f32))]
  [b : (& b (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [two : f32 (ann 2.0 : f32)]
    (foreach
      ([i : i64 0 n])
      (set! (array-ref out i) (* two (- (array-ref a i) (array-ref b i)))))))

(define (const-lhs-add-f64
  [a : (& a (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ 1.5 (array-ref a i)))))

(define (const-rhs-mul-f64
  [a : (& a (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (* (array-ref a i) 2.5))))

;; Address-taken scalar local initialized to a non-NaN literal and then mutated
;; to a NaN through `&mut`: must NOT be treated as provably non-NaN across
;; Mov + AddrOf + &mut write + Splat + packed float Add/Mul.
(define (write-f32-if! [dst : (&mut f32)] [val : f32] [flag : i64]) : unit
  (when (!= flag 0) (set! (deref dst) val)))

(define (write-f64-if! [dst : (&mut f64)] [val : f64] [flag : i64]) : unit
  (when (!= flag 0) (set! (deref dst) val)))

(define (addr-taken-rhs-add-f32
  [a : (& a (__tl_dyn-array f32))]
  [nan-val : f32]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [x : f32 (ann 1.0 : f32)]
    (write-f32-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ (array-ref a i) x)))))

(define (addr-taken-rhs-mul-f32
  [a : (& a (__tl_dyn-array f32))]
  [nan-val : f32]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [x : f32 (ann 1.0 : f32)]
    (write-f32-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (* (array-ref a i) x)))))

(define (addr-taken-lhs-add-f32
  [b : (& b (__tl_dyn-array f32))]
  [nan-val : f32]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [x : f32 (ann 1.0 : f32)]
    (write-f32-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ x (array-ref b i))))))

(define (addr-taken-lhs-mul-f32
  [b : (& b (__tl_dyn-array f32))]
  [nan-val : f32]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [x : f32 (ann 1.0 : f32)]
    (write-f32-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (* x (array-ref b i))))))

(define (addr-taken-rhs-add-f64
  [a : (& a (__tl_dyn-array f64))]
  [nan-val : f64]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (let
    [x : f64 1.0]
    (write-f64-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ (array-ref a i) x)))))

(define (addr-taken-rhs-mul-f64
  [a : (& a (__tl_dyn-array f64))]
  [nan-val : f64]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (let
    [x : f64 1.0]
    (write-f64-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (* (array-ref a i) x)))))

(define (addr-taken-lhs-add-f64
  [b : (& b (__tl_dyn-array f64))]
  [nan-val : f64]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (let
    [x : f64 1.0]
    (write-f64-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (+ x (array-ref b i))))))

(define (addr-taken-lhs-mul-f64
  [b : (& b (__tl_dyn-array f64))]
  [nan-val : f64]
  [flag : i64]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (let
    [x : f64 1.0]
    (write-f64-if! (&mut x) nan-val flag)
    (foreach ([i : i64 0 n]) (set! (array-ref out i) (* x (array-ref b i))))))

(define (check-f32-bits-array
  [got : (& got (__tl_dyn-array f32))]
  [want : (& want (__tl_dyn-array u32))]
  [n : i64]) : bool
  (let
    [i : i64 0]
    (while (< i n)
      (when
        (!= (math.f32-to-bits (array-ref got i)) (array-ref want i))
        (return false))
      (+= i 1))
    true))

(define (check-f32-bits-const
  [got : (& got (__tl_dyn-array f32))]
  [want : u32]
  [n : i64]) : bool
  (let
    [i : i64 0]
    (while (< i n)
      (when (!= (math.f32-to-bits (array-ref got i)) want) (return false))
      (+= i 1))
    true))

(define (check-f64-bits-array
  [got : (& got (__tl_dyn-array f64))]
  [want : (& want (__tl_dyn-array u64))]
  [n : i64]) : bool
  (let
    [i : i64 0]
    (while (< i n)
      (when
        (!= (math.f64-to-bits (array-ref got i)) (array-ref want i))
        (return false))
      (+= i 1))
    true))

(define (check-f64-bits-const
  [got : (& got (__tl_dyn-array f64))]
  [want : u64]
  [n : i64]) : bool
  (let
    [i : i64 0]
    (while (< i n)
      (when (!= (math.f64-to-bits (array-ref got i)) want) (return false))
      (+= i 1))
    true))

(define (verify-len [n : i64]) : i64
  (let
    [a32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [b32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [out32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [keep32 : (__tl_dyn-array f32) (__tl_make-array f32 n)]
    [a32-bits : (__tl_dyn-array u32) (__tl_make-array u32 n)]
    [b32-bits : (__tl_dyn-array u32) (__tl_make-array u32 n)]
    [a64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [b64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [out64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [keep64 : (__tl_dyn-array f64) (__tl_make-array f64 n)]
    [a64-bits : (__tl_dyn-array u64) (__tl_make-array u64 n)]
    [b64-bits : (__tl_dyn-array u64) (__tl_make-array u64 n)]
    [q32-a-bits : u32 (cast 0x7fc01234 : u32)]
    [q32-b-bits : u32 (cast 0x7fc05678 : u32)]
    [q32-a : f32 (math.f32-from-bits q32-a-bits)]
    [q32-b : f32 (math.f32-from-bits q32-b-bits)]
    [q64-a-bits : u64 0x7ff8000000001234]
    [q64-b-bits : u64 0x7ff8000000005678]
    [q64-a : f64 (math.f64-from-bits q64-a-bits)]
    [q64-b : f64 (math.f64-from-bits q64-b-bits)]
    [i : i64 0]
    (while (< i n)
      (let
        [ab32 : u32 (bit-or (cast 0x7fc01000 : u32) (cast (+ i 1) : u32))]
        [bb32 : u32 (bit-or (cast 0x7fc02000 : u32) (cast (+ i 1) : u32))]
        [ab64 : u64 (bit-or 0x7ff8000000001000 (cast (+ i 1) : u64))]
        [bb64 : u64 (bit-or 0x7ff8000000002000 (cast (+ i 1) : u64))]
        (set! (array-ref a32-bits i) ab32)
        (set! (array-ref b32-bits i) bb32)
        (set! (array-ref a32 i) (math.f32-from-bits ab32))
        (set! (array-ref b32 i) (math.f32-from-bits bb32))
        (set! (array-ref a64-bits i) ab64)
        (set! (array-ref b64-bits i) bb64)
        (set! (array-ref a64 i) (math.f64-from-bits ab64))
        (set! (array-ref b64 i) (math.f64-from-bits bb64)))
      (+= i 1))
    ;; f32 checks (both A op B and B op A)
    (lhs-load-add-f32 (& a32) q32-b (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 1))
    (lhs-load-add-f32 (& b32) q32-a (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& b32-bits) n) (return 2))
    (lhs-load-mul-f32 (& a32) q32-b (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 3))
    (lhs-load-mul-f32 (& b32) q32-a (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& b32-bits) n) (return 4))
    (rhs-load-add-f32 q32-a (& b32) (&mut out32) n)
    (unless (check-f32-bits-const (& out32) q32-a-bits n) (return 5))
    (rhs-load-add-f32 q32-b (& a32) (&mut out32) n)
    (unless (check-f32-bits-const (& out32) q32-b-bits n) (return 6))
    (rhs-load-mul-f32 q32-a (& b32) (&mut out32) n)
    (unless (check-f32-bits-const (& out32) q32-a-bits n) (return 7))
    (rhs-load-mul-f32 q32-b (& a32) (&mut out32) n)
    (unless (check-f32-bits-const (& out32) q32-b-bits n) (return 8))
    (pair-add-f32 (& a32) (& b32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 9))
    (pair-add-f32 (& b32) (& a32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& b32-bits) n) (return 10))
    (pair-mul-f32 (& a32) (& b32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 11))
    (pair-mul-f32 (& b32) (& a32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& b32-bits) n) (return 12))
    (live-lhs-add-f32 (& a32) (& b32) (&mut out32) (&mut keep32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 13))
    (unless (check-f32-bits-array (& keep32) (& a32-bits) n) (return 14))
    (live-lhs-mul-f32 (& a32) (& b32) (&mut out32) (&mut keep32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 15))
    (unless (check-f32-bits-array (& keep32) (& a32-bits) n) (return 16))
    ;; f64 checks (both A op B and B op A)
    (lhs-load-add-f64 (& a64) q64-b (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 17))
    (lhs-load-add-f64 (& b64) q64-a (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& b64-bits) n) (return 18))
    (lhs-load-mul-f64 (& a64) q64-b (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 19))
    (lhs-load-mul-f64 (& b64) q64-a (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& b64-bits) n) (return 20))
    (rhs-load-add-f64 q64-a (& b64) (&mut out64) n)
    (unless (check-f64-bits-const (& out64) q64-a-bits n) (return 21))
    (rhs-load-add-f64 q64-b (& a64) (&mut out64) n)
    (unless (check-f64-bits-const (& out64) q64-b-bits n) (return 22))
    (rhs-load-mul-f64 q64-a (& b64) (&mut out64) n)
    (unless (check-f64-bits-const (& out64) q64-a-bits n) (return 23))
    (rhs-load-mul-f64 q64-b (& a64) (&mut out64) n)
    (unless (check-f64-bits-const (& out64) q64-b-bits n) (return 24))
    (pair-add-f64 (& a64) (& b64) (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 25))
    (pair-add-f64 (& b64) (& a64) (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& b64-bits) n) (return 26))
    (pair-mul-f64 (& a64) (& b64) (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 27))
    (pair-mul-f64 (& b64) (& a64) (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& b64-bits) n) (return 28))
    (live-lhs-add-f64 (& a64) (& b64) (&mut out64) (&mut keep64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 29))
    (unless (check-f64-bits-array (& keep64) (& a64-bits) n) (return 30))
    (live-lhs-mul-f64 (& a64) (& b64) (&mut out64) (&mut keep64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 31))
    (unless (check-f64-bits-array (& keep64) (& a64-bits) n) (return 32))
    ;; Non-NaN constant + NaN preserves exact NaN payload identically across modes
    (const-lhs-mul-f32 (& a32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 33))
    (const-rhs-add-f32 (& b32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& b32-bits) n) (return 34))
    (const-lhs-scale-diff-f32 (& a32) (& b32) (&mut out32) n)
    (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 35))
    (const-lhs-add-f64 (& a64) (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 36))
    (const-rhs-mul-f64 (& b64) (&mut out64) n)
    (unless (check-f64-bits-array (& out64) (& b64-bits) n) (return 37))
    ;; Address-taken scalar local mutated via &mut to NaN must preserve LHS NaN
    (let
      [flag : i64 (+ n 1)]
      (addr-taken-rhs-add-f32 (& a32) q32-b flag (&mut out32) n)
      (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 38))
      (addr-taken-rhs-mul-f32 (& a32) q32-b flag (&mut out32) n)
      (unless (check-f32-bits-array (& out32) (& a32-bits) n) (return 39))
      (addr-taken-lhs-add-f32 (& b32) q32-a flag (&mut out32) n)
      (unless (check-f32-bits-const (& out32) q32-a-bits n) (return 40))
      (addr-taken-lhs-mul-f32 (& b32) q32-a flag (&mut out32) n)
      (unless (check-f32-bits-const (& out32) q32-a-bits n) (return 41))
      (addr-taken-rhs-add-f64 (& a64) q64-b flag (&mut out64) n)
      (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 42))
      (addr-taken-rhs-mul-f64 (& a64) q64-b flag (&mut out64) n)
      (unless (check-f64-bits-array (& out64) (& a64-bits) n) (return 43))
      (addr-taken-lhs-add-f64 (& b64) q64-a flag (&mut out64) n)
      (unless (check-f64-bits-const (& out64) q64-a-bits n) (return 44))
      (addr-taken-lhs-mul-f64 (& b64) q64-a flag (&mut out64) n)
      (unless (check-f64-bits-const (& out64) q64-a-bits n) (return 45)))
    0))

(define (main) : i64
  (let
    [lens : (Array i64 13) (array 0 1 2 3 4 5 7 8 9 15 16 17 23)]
    [k : i64 0]
    (while (< k 13)
      (let
        [rc : i64 (verify-len (array-ref lens k))]
        (when (!= rc 0) (return rc)))
      (+= k 1))
    42))