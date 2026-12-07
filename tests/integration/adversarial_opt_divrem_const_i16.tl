;; #7063 red-team controls: signed i16 division and remainder by constant divisors
;; (negative and power-of-two included) truncate toward zero.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i16]) : i64
  (cast (/ x 4) : i64))

(define (c2 [x : i16]) : i64
  (cast (% x 4) : i64))

(define (c3 [x : i16]) : i64
  (cast (/ x -8) : i64))

(define (c4 [x : i16]) : i64
  (cast (% x -8) : i64))

(define (c5 [x : i16]) : i64
  (cast (/ x 10) : i64))

(define (c6 [x : i16]) : i64
  (cast (% x 10) : i64))

(define (c7 [x : i16]) : i64
  (cast (/ x 255) : i64))

(define (c8 [x : i16]) : i64
  (cast (% x 255) : i64))

(define (c9 [x : i16]) : i64
  (cast (/ x -256) : i64))

(define (c10 [x : i16]) : i64
  (cast (% x -256) : i64))

(define (c11 [x : i16]) : i64
  (cast (/ x 1000) : i64))

(define (c12 [x : i16]) : i64
  (cast (% x 1000) : i64))

(define (main) : i64
  (let
    [vals : (Array i16 23)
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
        -32768
        -8464
        -3855
        1000
        -1000
        200
        -56
        300
        -256)]
    [w1 : (Array i64 23)
      (array
        0
        0
        0
        0
        1
        31
        32
        -32
        -32
        63
        64
        64
        -63
        8191
        -8192
        -2116
        -963
        250
        -250
        50
        -14
        75
        -64)]
    [w2 : (Array i64 23)
      (array 0 1 -1 2 3 3 0 0 -1 3 0 1 -3 3 0 0 -3 0 0 0 0 0 0)]
    [w3 : (Array i64 23)
      (array
        0
        0
        0
        0
        0
        -15
        -16
        16
        16
        -31
        -32
        -32
        31
        -4095
        4096
        1058
        481
        -125
        125
        -25
        7
        -37
        32)]
    [w4 : (Array i64 23)
      (array 0 1 -1 2 7 7 0 0 -1 7 0 1 -7 7 0 0 -7 0 0 0 0 4 0)]
    [w5 : (Array i64 23)
      (array
        0
        0
        0
        0
        0
        12
        12
        -12
        -12
        25
        25
        25
        -25
        3276
        -3276
        -846
        -385
        100
        -100
        20
        -5
        30
        -25)]
    [w6 : (Array i64 23)
      (array 0 1 -1 2 7 7 8 -8 -9 5 6 7 -5 7 -8 -4 -5 0 0 0 -6 0 -6)]
    [w7 : (Array i64 23)
      (array 0 0 0 0 0 0 0 0 0 1 1 1 -1 128 -128 -33 -15 3 -3 0 0 1 -1)]
    [w8 : (Array i64 23)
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
        0
        1
        2
        0
        127
        -128
        -49
        -30
        235
        -235
        200
        -56
        45
        -1)]
    [w9 : (Array i64 23)
      (array 0 0 0 0 0 0 0 0 0 0 -1 -1 0 -127 128 33 15 -3 3 0 0 -1 1)]
    [w10 : (Array i64 23)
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
        0
        1
        -255
        255
        0
        -16
        -15
        232
        -232
        200
        -56
        44
        0)]
    [w11 : (Array i64 23)
      (array 0 0 0 0 0 0 0 0 0 0 0 0 0 32 -32 -8 -3 1 -1 0 0 0 0)]
    [w12 : (Array i64 23)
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
        767
        -768
        -464
        -855
        0
        0
        200
        -56
        300
        -256)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 23)
      (let
        [x : i16 (array-ref vals i)]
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
        (set! i (+ i 1))))
    st))