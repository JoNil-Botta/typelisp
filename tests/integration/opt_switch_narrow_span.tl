;; #10938 & #10936: switch pass must not table untruncated narrow compares and
;; must handle overflowing i64/u64 literal spans and non-imm32 bases safely.
(define g-sw : i64
  0)

(define (match-u8 [x : i64]) : i64
  (match (cast x : u8)
    [0 1]
    [1 2]
    [2 3]
    [3 4]
    [_ 0]))

(define (match-i8 [x : i64]) : i64
  (match (cast x : i8)
    [-2 1]
    [-1 2]
    [0 3]
    [1 4]
    [_ 0]))

(define (match-u16 [x : i64]) : i64
  (match (cast x : u16)
    [0 1]
    [1 2]
    [2 3]
    [3 4]
    [_ 0]))

(define (match-i16 [x : i64]) : i64
  (match (cast x : i16)
    [-2 1]
    [-1 2]
    [0 3]
    [1 4]
    [_ 0]))

(define (match-u32 [x : i64]) : i64
  (match (cast x : u32)
    [0 1]
    [1 2]
    [2 3]
    [3 4]
    [_ 0]))

(define (match-i32 [x : i64]) : i64
  (match (cast x : i32)
    [-2 1]
    [-1 2]
    [0 3]
    [1 4]
    [_ 0]))

(define (match-i64-span-overflow [x : i64]) : i64
  (match x
    [-1 1]
    [0 2]
    [1 3]
    [9223372036854775807 4]
    [_ 0]))

(define (match-i64-full-range [x : i64]) : i64
  (let
    [min-i64 : i64 (- (- 0 9223372036854775807) 1)]
    (cond
      [(= x min-i64) 1]
      [(= x -1) 2]
      [(= x 0) 3]
      [(= x 1) 4]
      [(= x 9223372036854775807) 5]
      [else 0])))

(define (match-i64-large-base [x : i64]) : i64
  (match x
    [5000000000 1]
    [5000000001 2]
    [5000000002 3]
    [5000000003 4]
    [_ 0]))

(define (match-u64-wrap-near-zero [x : u64]) : i64
  (cond
    [(= x (cast -2 : u64)) 1]
    [(= x (cast -1 : u64)) 2]
    [(= x (cast 0 : u64)) 3]
    [(= x (cast 1 : u64)) 4]
    [else 0]))

(define (match-u64-wide-span [x : u64]) : i64
  (cond
    [(= x (cast 0 : u64)) 1]
    [(= x (cast 1 : u64)) 2]
    [(= x (cast 2 : u64)) 3]
    [(= x (cast 9223372036854775807 : u64)) 4]
    [(= x (cast -1 : u64)) 5]
    [else 0]))

(define (bittest-inside-huge-span [x : i64]) : i64
  (cond
    [(or (= x 0) (= x 1) (= x 2)) 1]
    [(= x -1) 2]
    [(= x 9223372036854775807) 3]
    [else 0]))

(defstruct BoxU8
  (v u8))

(define (match-u8-param-heavy [k : u8] [acc : i64]) : i64
  (let
    [r : i64
      (match k
        [0 1]
        [1 2]
        [2 3]
        [3 4]
        [_ 0])]
    (+ r (+ acc (+ r acc)))))

(define (match-box-u8-sroa [x : i64]) : i64
  (let
    [b : BoxU8 (BoxU8 (cast x : u8))]
    (match b.v
      [0 1]
      [1 2]
      [2 3]
      [3 4]
      [_ 0])))

(define (match-i8-to-u16 [x : i8]) : i64
  (match (cast x : u16)
    [65532 1]
    [65533 2]
    [65534 3]
    [65535 4]
    [_ 0]))

(define (match-i32-select [flag : bool]) : i64
  (let
    [v : i32
      (if flag
        (cast -1 : i32)
        (cast 0 : i32))]
    (match v
      [-2 1]
      [-1 2]
      [0 3]
      [1 4]
      [_ 0])))

(define (match-u16-select [flag : bool] [a : i64] [b : i64]) : i64
  (let
    [v : u16
      (if flag
        (cast a : u16)
        (cast b : u16))]
    (match v
      [0 1]
      [1 2]
      [2 3]
      [3 4]
      [_ 0])))

(define (main) : i64
  ;; Direct #10938 global pattern.
  (set! g-sw (+ g-sw 258))
  (let
    [direct-u8 : i64
      (match (cast g-sw : u8)
        [0 1]
        [1 2]
        [2 3]
        [3 4]
        [_ 0])]
    (when (!= direct-u8 3) (return 1)))
  ;; Narrow match matrix (i8/u8/i16/u16/i32/u32) with untruncated wide inputs.
  (let
    [v : (Array i64 6) (array 258 254 65538 65534 4294967298 4294967294)]
    (when (!= (match-u8 (array-ref v 0)) 3) (return 2))
    (when (!= (match-i8 (array-ref v 1)) 1) (return 3))
    (when (!= (match-u16 (array-ref v 2)) 3) (return 4))
    (when (!= (match-i16 (array-ref v 3)) 1) (return 5))
    (when (!= (match-u32 (array-ref v 4)) 3) (return 6))
    (when (!= (match-i32 (array-ref v 5)) 1) (return 7)))
  ;; #10936 overflowing i64 spans and large bases.
  (let
    [min-i64 : i64 (- (- 0 9223372036854775807) 1)]
    [xs : (Array i64 6) (array -1 0 1 9223372036854775807 min-i64 5)]
    (when (!= (match-i64-span-overflow (array-ref xs 0)) 1) (return 8))
    (when (!= (match-i64-span-overflow (array-ref xs 1)) 2) (return 9))
    (when (!= (match-i64-span-overflow (array-ref xs 2)) 3) (return 10))
    (when (!= (match-i64-span-overflow (array-ref xs 3)) 4) (return 11))
    (when (!= (match-i64-span-overflow (array-ref xs 4)) 0) (return 12))
    (when (!= (match-i64-span-overflow (array-ref xs 5)) 0) (return 13))
    (when (!= (match-i64-full-range (array-ref xs 4)) 1) (return 14))
    (when (!= (match-i64-full-range (array-ref xs 0)) 2) (return 15))
    (when (!= (match-i64-full-range (array-ref xs 1)) 3) (return 16))
    (when (!= (match-i64-full-range (array-ref xs 2)) 4) (return 17))
    (when (!= (match-i64-full-range (array-ref xs 3)) 5) (return 18))
    (when (!= (match-i64-full-range (array-ref xs 5)) 0) (return 19))
    (when (!= (bittest-inside-huge-span (array-ref xs 2)) 1) (return 20))
    (when (!= (bittest-inside-huge-span (array-ref xs 0)) 2) (return 21))
    (when (!= (bittest-inside-huge-span (array-ref xs 3)) 3) (return 22))
    (when (!= (bittest-inside-huge-span (array-ref xs 5)) 0) (return 23)))
  (let
    [big : (Array i64 3) (array 5000000000 5000000002 5000000009)]
    (when (!= (match-i64-large-base (array-ref big 0)) 1) (return 24))
    (when (!= (match-i64-large-base (array-ref big 1)) 3) (return 25))
    (when (!= (match-i64-large-base (array-ref big 2)) 0) (return 26)))
  ;; u64 wrap-around and wide-span edge cases.
  (let
    [us : (Array u64 6)
      (array
        (cast -2 : u64)
        (cast -1 : u64)
        (cast 0 : u64)
        (cast 1 : u64)
        (cast 9223372036854775807 : u64)
        (cast 99 : u64))]
    (when (!= (match-u64-wrap-near-zero (array-ref us 0)) 1) (return 27))
    (when (!= (match-u64-wrap-near-zero (array-ref us 1)) 2) (return 28))
    (when (!= (match-u64-wrap-near-zero (array-ref us 2)) 3) (return 29))
    (when (!= (match-u64-wrap-near-zero (array-ref us 3)) 4) (return 30))
    (when (!= (match-u64-wrap-near-zero (array-ref us 5)) 0) (return 31))
    (when (!= (match-u64-wide-span (array-ref us 2)) 1) (return 32))
    (when (!= (match-u64-wide-span (array-ref us 3)) 2) (return 33))
    (when (!= (match-u64-wide-span (array-ref us 4)) 4) (return 34))
    (when (!= (match-u64-wide-span (array-ref us 1)) 5) (return 35))
    (when (!= (match-u64-wide-span (array-ref us 5)) 0) (return 36)))
  ;; SROA-passed BoxU8 switch, i8->u16 widening cast switch, and i32/u16 Select switch.
  (let
    [xs : (Array i64 4) (array 258 65538 65539 1)]
    [s : BoxU8 (BoxU8 (cast (array-ref xs 0) : u8))]
    [flags : (Array bool 2) (array true false)]
    [i8s : (Array i8 2) (array (cast -1 : i8) (cast -3 : i8))]
    ;; match-u8-param-heavy(2, 5) => 2*3 + 2*5 = 16
    (when (!= (match-u8-param-heavy s.v 5) 16) (return 37))
    (when (!= (match-box-u8-sroa (array-ref xs 0)) 3) (return 38))
    (when (!= (match-i8-to-u16 (array-ref i8s 0)) 4) (return 39))
    (when (!= (match-i8-to-u16 (array-ref i8s 1)) 2) (return 40))
    (when (!= (match-i32-select (array-ref flags 0)) 2) (return 41))
    (when (!= (match-i32-select (array-ref flags 1)) 3) (return 43))
    (when
      (!=
        (match-u16-select (array-ref flags 0) (array-ref xs 1) (array-ref xs 2))
        3)
      (return 44))
    (when
      (!=
        (match-u16-select (array-ref flags 1) (array-ref xs 1) (array-ref xs 2))
        4)
      (return 45)))
  42)