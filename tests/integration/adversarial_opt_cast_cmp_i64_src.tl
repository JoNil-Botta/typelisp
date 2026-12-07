;; #7063 red-team controls: a narrowing cast of a i64 feeding a compare against
;; a constant truncates (and sign- or zero-extends) at every optimization level.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i64]) : i64
  (if (= (cast x : i8) -1)
    1
    0))

(define (c2 [x : i64]) : i64
  (if (< (cast x : i8) 0)
    1
    0))

(define (c3 [x : i64]) : i64
  (if (>= (cast x : i8) 127)
    1
    0))

(define (c4 [x : i64]) : i64
  (if (!= (cast x : i8) 127)
    1
    0))

(define (c5 [x : i64]) : i64
  (if (= (cast x : u8) 255)
    1
    0))

(define (c6 [x : i64]) : i64
  (if (< (cast x : u8) 44)
    1
    0))

(define (c7 [x : i64]) : i64
  (if (>= (cast x : u8) 127)
    1
    0))

(define (c8 [x : i64]) : i64
  (if (!= (cast x : u8) 255)
    1
    0))

(define (c9 [x : i64]) : i64
  (if (= (cast x : i16) -1)
    1
    0))

(define (c10 [x : i64]) : i64
  (if (< (cast x : i16) 0)
    1
    0))

(define (c11 [x : i64]) : i64
  (if (>= (cast x : i16) 127)
    1
    0))

(define (c12 [x : i64]) : i64
  (if (!= (cast x : i16) 32767)
    1
    0))

(define (c13 [x : i64]) : i64
  (if (= (cast x : u16) 65535)
    1
    0))

(define (c14 [x : i64]) : i64
  (if (< (cast x : u16) 44)
    1
    0))

(define (c15 [x : i64]) : i64
  (if (>= (cast x : u16) 127)
    1
    0))

(define (c16 [x : i64]) : i64
  (if (!= (cast x : u16) 65535)
    1
    0))

(define (c17 [x : i64]) : i64
  (if (= (cast x : u32) 4294967295)
    1
    0))

(define (c18 [x : i64]) : i64
  (if (< (cast x : u32) 44)
    1
    0))

(define (c19 [x : i64]) : i64
  (if (>= (cast x : u32) 127)
    1
    0))

(define (c20 [x : i64]) : i64
  (if (!= (cast x : u32) 4294967295)
    1
    0))

(define (c21 [x : i64]) : i64
  (if (= (cast x : i32) -1)
    1
    0))

(define (c22 [x : i64]) : i64
  (if (< (cast x : i32) 0)
    1
    0))

(define (c23 [x : i64]) : i64
  (if (>= (cast x : i32) 127)
    1
    0))

(define (c24 [x : i64]) : i64
  (if (!= (cast x : i32) 2147483647)
    1
    0))

(define (main) : i64
  (let
    [vals : (Array i64 38)
      (array
        0
        1
        -1
        2
        7
        127
        128
        -128
        -129
        255
        256
        257
        -255
        32767
        32768
        -32768
        -32769
        65535
        65536
        65537
        2147483647
        2147483648
        -2147483648
        -2147483649
        4294967295
        4294967296
        4294967297
        9223372036854775807
        -9223372036854775808
        1311768467463790320
        -1085102592571150095
        1000
        -1000
        200
        -56
        300
        65280
        2147483649)]
    [w1 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        0
        0
        1
        0
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w2 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        1
        1
        0
        1
        0
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        1
        1
        1
        0
        1
        1
        0
        0
        0)]
    [w3 : (Array i64 38)
      (array
        0
        0
        0
        0
        0
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w4 : (Array i64 38)
      (array
        1
        1
        1
        1
        1
        0
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [w5 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        0
        0
        1
        0
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w6 : (Array i64 38)
      (array
        1
        1
        0
        1
        1
        0
        0
        0
        0
        0
        1
        1
        1
        0
        1
        1
        0
        0
        1
        1
        0
        1
        1
        0
        0
        1
        1
        0
        1
        0
        0
        0
        1
        0
        0
        0
        1
        1)]
    [w7 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        1
        1
        1
        1
        1
        0
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        1
        1
        1
        0
        1
        1
        0
        0
        0)]
    [w8 : (Array i64 38)
      (array
        1
        1
        0
        1
        1
        1
        1
        1
        1
        0
        1
        1
        1
        0
        1
        1
        0
        0
        1
        1
        0
        1
        1
        0
        0
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [w9 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w10 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        1
        1
        0
        0
        0
        1
        0
        1
        1
        0
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        1
        1
        0
        1
        0
        1
        0
        1
        0)]
    [w11 : (Array i64 38)
      (array
        0
        0
        0
        0
        0
        1
        1
        0
        0
        1
        1
        1
        0
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        0
        1
        0
        1
        0
        0)]
    [w12 : (Array i64 38)
      (array
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        0
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [w13 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w14 : (Array i64 38)
      (array
        1
        1
        0
        1
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        1
        0
        1
        1
        0
        0
        1
        1
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        1)]
    [w15 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        0
        0
        1
        0
        0
        1
        1
        0
        0
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        0)]
    [w16 : (Array i64 38)
      (array
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        0
        1
        1
        0
        1
        1
        0
        0
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [w17 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w18 : (Array i64 38)
      (array
        1
        1
        0
        1
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        1
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w19 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        0
        0
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [w20 : (Array i64 38)
      (array
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        0
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [w21 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        0
        0
        0)]
    [w22 : (Array i64 38)
      (array
        0
        0
        1
        0
        0
        0
        0
        1
        1
        0
        0
        0
        1
        0
        0
        1
        1
        0
        0
        0
        0
        1
        1
        0
        1
        0
        0
        1
        0
        1
        1
        0
        1
        0
        1
        0
        0
        1)]
    [w23 : (Array i64 38)
      (array
        0
        0
        0
        0
        0
        1
        1
        0
        0
        1
        1
        1
        0
        1
        1
        0
        0
        1
        1
        1
        1
        0
        0
        1
        0
        0
        0
        0
        0
        0
        0
        1
        0
        1
        0
        1
        1
        0)]
    [w24 : (Array i64 38)
      (array
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        0
        1
        1
        0
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1
        1)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 38)
      (let
        [x : i64 (array-ref vals i)]
        (set! st (chk 1 (c1 x) (array-ref w1 i) st))
        (set! st (chk 2 (c2 x) (array-ref w2 i) st))
        (set! st (chk 3 (c3 x) (array-ref w3 i) st))
        (set! st (chk 4 (c4 x) (array-ref w4 i) st))
        (set! st (chk 5 (c5 x) (array-ref w5 i) st))
        (set! st (chk 6 (c6 x) (array-ref w6 i) st))
        (set! st (chk 7 (c7 x) (array-ref w7 i) st))
        (set! st (chk 8 (c8 x) (array-ref w8 i) st))
        (set! st (chk 9 (c9 x) (array-ref w9 i) st))
        (set! st (chk 10 (c10 x) (array-ref w10 i) st))
        (set! st (chk 11 (c11 x) (array-ref w11 i) st))
        (set! st (chk 12 (c12 x) (array-ref w12 i) st))
        (set! st (chk 13 (c13 x) (array-ref w13 i) st))
        (set! st (chk 14 (c14 x) (array-ref w14 i) st))
        (set! st (chk 15 (c15 x) (array-ref w15 i) st))
        (set! st (chk 16 (c16 x) (array-ref w16 i) st))
        (set! st (chk 17 (c17 x) (array-ref w17 i) st))
        (set! st (chk 18 (c18 x) (array-ref w18 i) st))
        (set! st (chk 19 (c19 x) (array-ref w19 i) st))
        (set! st (chk 20 (c20 x) (array-ref w20 i) st))
        (set! st (chk 21 (c21 x) (array-ref w21 i) st))
        (set! st (chk 22 (c22 x) (array-ref w22 i) st))
        (set! st (chk 23 (c23 x) (array-ref w23 i) st))
        (set! st (chk 24 (c24 x) (array-ref w24 i) st))
        (set! i (+ i 1))))
    st))