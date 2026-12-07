;; #7063 red-team controls: a match on sparse literals of a narrowing cast compares the
;; truncated value.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i64]) : i64
  (match (cast x : i8)
    [1 10]
    [-1 11]
    [127 12]
    [44 13]
    [_ 0]))

(define (c2 [x : i64]) : i64
  (match (cast x : u8)
    [1 10]
    [255 11]
    [44 12]
    [_ 0]))

(define (c3 [x : i64]) : i64
  (match (cast x : i16)
    [1 10]
    [-1 11]
    [32767 12]
    [44 13]
    [_ 0]))

(define (c4 [x : i64]) : i64
  (match (cast x : u16)
    [1 10]
    [65535 11]
    [44 12]
    [_ 0]))

(define (c5 [x : i64]) : i64
  (match (cast x : i32)
    [1 10]
    [-1 11]
    [2147483647 12]
    [44 13]
    [_ 0]))

(define (c6 [x : i64]) : i64
  (match (cast x : u32)
    [1 10]
    [4294967295 11]
    [44 12]
    [_ 0]))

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
        10
        11
        0
        0
        12
        0
        0
        12
        11
        0
        10
        10
        11
        0
        0
        11
        11
        0
        10
        11
        0
        0
        11
        11
        0
        10
        11
        0
        0
        0
        0
        0
        0
        0
        13
        0
        10)]
    [w2 : (Array i64 38)
      (array
        0
        10
        11
        0
        0
        0
        0
        0
        0
        11
        0
        10
        10
        11
        0
        0
        11
        11
        0
        10
        11
        0
        0
        11
        11
        0
        10
        11
        0
        0
        0
        0
        0
        0
        0
        12
        0
        10)]
    [w3 : (Array i64 38)
      (array
        0
        10
        11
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
        12
        0
        0
        12
        11
        0
        10
        11
        0
        0
        11
        11
        0
        10
        11
        0
        0
        0
        0
        0
        0
        0
        0
        0
        10)]
    [w4 : (Array i64 38)
      (array
        0
        10
        11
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
        11
        0
        10
        11
        0
        0
        11
        11
        0
        10
        11
        0
        0
        0
        0
        0
        0
        0
        0
        0
        10)]
    [w5 : (Array i64 38)
      (array
        0
        10
        11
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
        12
        0
        0
        12
        11
        0
        10
        11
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
        0
        10
        11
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
        11
        0
        10
        11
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
        (set! i (+ i 1))))
    st))