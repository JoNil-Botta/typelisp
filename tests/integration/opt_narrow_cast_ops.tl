;; #10917 & #10918: optimizer must preserve narrowing cast truncation across
;; fold, copy-prop, SCCP, and cvp_range for all integer widths (i8..u64).
(define g-val : i64
  0)

(define (eq-u8 [x : i64]) : i64
  (if (= (cast x : u8) (cast 1 : u8))
    1
    0))

(define (lt-u8 [x : i64]) : i64
  (if (< (cast x : u8) (cast 3 : u8))
    1
    0))

(define (eq-i8 [x : i64]) : i64
  (if (= (cast x : i8) (cast -128 : i8))
    1
    0))

(define (lt-i8 [x : i64]) : i64
  (if (< (cast x : i8) (cast 0 : i8))
    1
    0))

(define (eq-u16 [x : i64]) : i64
  (if (= (cast x : u16) (cast 1 : u16))
    1
    0))

(define (lt-u16 [x : i64]) : i64
  (if (< (cast x : u16) (cast 3 : u16))
    1
    0))

(define (eq-i16 [x : i64]) : i64
  (if (= (cast x : i16) (cast -32768 : i16))
    1
    0))

(define (lt-i16 [x : i64]) : i64
  (if (< (cast x : i16) (cast 0 : i16))
    1
    0))

(define (eq-u32 [x : i64]) : i64
  (if (= (cast x : u32) (cast 1 : u32))
    1
    0))

(define (lt-u32 [x : i64]) : i64
  (if (< (cast x : u32) (cast 3 : u32))
    1
    0))

(define (eq-i32 [x : i64]) : i64
  (if (= (cast x : i32) (cast -2147483648 : i32))
    1
    0))

(define (lt-i32 [x : i64]) : i64
  (if (< (cast x : i32) (cast 0 : i32))
    1
    0))

(define (keep-wide-after-narrow-eq [x : i64]) : i64
  (if (= (cast x : u8) (cast 44 : u8))
    x
    0))

(define (narrow-arith-loop) : i64
  (let
    [acc : i64 0]
    [i : i64 257]
    (while (< i 261)
      (let
        [q8 : u8 (/ (cast (+ i 20) : u8) (cast i : u8))]
        [r8 : i8 (% (cast (+ i 20) : i8) (cast i : i8))]
        [s16 : u16 (shr (cast (+ i 65536) : u16) (cast 1 : u16))]
        [a8 : u8 (bit-and (cast i : u8) (cast 7 : u8))]
        (set!
          acc
          (+
            acc
            (+
              (+ (cast q8 : i64) (cast r8 : i64))
              (+ (cast s16 : i64) (cast a8 : i64))))))
      (set! i (+ i 1)))
    acc))

(define (test-10917-loops) : i64
  (let
    [s-u8 : i64 0]
    [s-u8-lt : i64 0]
    [s-i8 : i64 0]
    [s-i8-lt : i64 0]
    [s-u16 : i64 0]
    [s-u16-lt : i64 0]
    [s-i16 : i64 0]
    [s-i16-lt : i64 0]
    [s-u32 : i64 0]
    [s-u32-lt : i64 0]
    [s-i32 : i64 0]
    [s-i32-lt : i64 0]
    [i : i64 0]
    (while (< i 10)
      (set! s-u8 (+ s-u8 (eq-u8 (+ 250 i))))
      (set! s-u8-lt (+ s-u8-lt (lt-u8 (+ 250 i))))
      (set! s-i8 (+ s-i8 (eq-i8 (+ 125 i))))
      (set! s-i8-lt (+ s-i8-lt (lt-i8 (+ 125 i))))
      (set! s-u16 (+ s-u16 (eq-u16 (+ 65530 i))))
      (set! s-u16-lt (+ s-u16-lt (lt-u16 (+ 65530 i))))
      (set! s-i16 (+ s-i16 (eq-i16 (+ 32765 i))))
      (set! s-i16-lt (+ s-i16-lt (lt-i16 (+ 32765 i))))
      (set! s-u32 (+ s-u32 (eq-u32 (+ 4294967290 i))))
      (set! s-u32-lt (+ s-u32-lt (lt-u32 (+ 4294967290 i))))
      (set! s-i32 (+ s-i32 (eq-i32 (+ 2147483645 i))))
      (set! s-i32-lt (+ s-i32-lt (lt-i32 (+ 2147483645 i))))
      (set! i (+ i 1)))
    (cond
      [(!= s-u8 1) 1]
      [(!= s-u8-lt 3) 2]
      [(!= s-i8 1) 3]
      [(!= s-i8-lt 7) 4]
      [(!= s-u16 1) 5]
      [(!= s-u16-lt 3) 6]
      [(!= s-i16 1) 7]
      [(!= s-i16-lt 7) 8]
      [(!= s-u32 1) 9]
      [(!= s-u32-lt 3) 10]
      [(!= s-i32 1) 11]
      [(!= s-i32-lt 7) 12]
      [else 0])))

(define (test-10918-double-casts) : i64
  (set! g-val 257)
  (when (!= (cast (cast g-val : u8) : i64) 1) (return 21))
  (when (!= (cast (cast g-val : i8) : i64) 1) (return 22))
  (set! g-val 384)
  (when (!= (cast (cast g-val : i8) : i64) -128) (return 23))
  (when (!= (cast (cast g-val : u8) : i64) 128) (return 24))
  (set! g-val 65537)
  (when (!= (cast (cast g-val : u16) : i64) 1) (return 25))
  (when (!= (cast (cast g-val : i16) : i64) 1) (return 26))
  (when (not (< (cast (cast g-val : u16) : i64) 2)) (return 27))
  (set! g-val 98304)
  (when (!= (cast (cast g-val : i16) : i64) -32768) (return 28))
  (when (!= (cast (cast g-val : u16) : i64) 32768) (return 29))
  (set! g-val 4294967297)
  (when (!= (cast (cast g-val : u32) : i64) 1) (return 30))
  (when (!= (cast (cast g-val : i32) : i64) 1) (return 31))
  (set! g-val 6442450944)
  (when (!= (cast (cast g-val : i32) : i64) -2147483648) (return 32))
  (when (!= (cast (cast g-val : u32) : i64) 2147483648) (return 33))
  (set! g-val -1)
  (when (!= (cast (cast g-val : u64) : i64) -1) (return 34))
  (when (!= (cast (cast g-val : u8) : u64) (cast 255 : u64)) (return 35))
  (when (!= (cast (cast g-val : u16) : u64) (cast 65535 : u64)) (return 36))
  (when
    (!= (cast (cast g-val : u32) : u64) (cast 4294967295 : u64))
    (return 37))
  0)

(define (narrow-select-cvp [x : i64] [y : i64] [flag : bool]) : i64
  (if (and (>= x 256) (<= x 260) (>= y 257) (<= y 261))
    (let
      [sel : u8
        (if flag
          (cast x : u8)
          (cast y : u8))]
      (if (= sel (cast 1 : u8))
        1
        0))
    -1))

(define (sink-u16 [v : u16]) : i64
  (cast v : i64))

(define (global-copy-narrow-mov [flag : bool]) : i64
  (let
    [wide : i64 65537]
    [narrow : u16 (cast wide : u16)]
    [sum : u16 (+ narrow (cast 1 : u16))]
    [joined : u16
      (if flag
        narrow
        (cast 2 : u16))]
    (+ (+ (cast sum : i64) (sink-u16 narrow)) (cast joined : i64))))

(define (main) : i64
  (let
    [r1 : i64 (test-10917-loops)]
    (when (!= r1 0) (return r1)))
  (let
    [r2 : i64 (test-10918-double-casts)]
    (when (!= r2 0) (return r2)))
  ;; Wide variable must not be refined to 44 after comparing `(cast x : u8) == 44`.
  (let
    [v : (Array i64 2) (array 44 300)]
    (when (!= (keep-wide-after-narrow-eq (array-ref v 1)) 300) (return 38))
    (when (!= (keep-wide-after-narrow-eq (array-ref v 0)) 44) (return 39)))
  ;; Narrow div/mod/shr/bit-and on truncated values:
  ;; i=257 (u8=1):  q=21, r=0, s16=128, a8=1 => 150
  ;; i=258 (u8=2):  q=11, r=0, s16=129, a8=2 => 142
  ;; i=259 (u8=3):  q=7,  r=2, s16=129, a8=3 => 141
  ;; i=260 (u8=4):  q=6,  r=0, s16=130, a8=4 => 140
  ;; total = 573
  (when (!= (narrow-arith-loop) 573) (return 40))
  (let
    [xs : (Array i64 2) (array 257 258)]
    [flags : (Array bool 2) (array true false)]
    (when
      (!=
        (narrow-select-cvp
          (array-ref xs 0)
          (array-ref xs 1)
          (array-ref flags 0))
        1)
      (return 41))
    (when (!= (global-copy-narrow-mov (array-ref flags 0)) 4) (return 43))
    (when (!= (global-copy-narrow-mov (array-ref flags 1)) 5) (return 44)))
  42)