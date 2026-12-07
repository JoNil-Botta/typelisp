;; #7063 red-team controls: signed i32 division and remainder by constant divisors
;; (negative and power-of-two included) truncate toward zero.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i32]) : i64
  (cast (/ x 8) : i64))

(define (c2 [x : i32]) : i64
  (cast (% x 8) : i64))

(define (c3 [x : i32]) : i64
  (cast (/ x -16) : i64))

(define (c4 [x : i32]) : i64
  (cast (% x -16) : i64))

(define (c5 [x : i32]) : i64
  (cast (/ x 641) : i64))

(define (c6 [x : i32]) : i64
  (cast (% x 641) : i64))

(define (c7 [x : i32]) : i64
  (cast (/ x 65536) : i64))

(define (c8 [x : i32]) : i64
  (cast (% x 65536) : i64))

(define (c9 [x : i32]) : i64
  (cast (/ x -1000) : i64))

(define (c10 [x : i32]) : i64
  (cast (% x -1000) : i64))

(define (c11 [x : i32]) : i64
  (cast (/ x 2147483647) : i64))

(define (c12 [x : i32]) : i64
  (cast (% x 2147483647) : i64))

(define (main) : i64
  (let
    [vals : (Array i32 31)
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
        -2147483648
        -1698898192
        -252645135
        1000
        -1000
        200
        -56
        300
        65280
        -2147483647)]
    [w1 : (Array i64 31)
      (array
        0
        0
        0
        0
        0
        15
        16
        -16
        -16
        31
        32
        32
        -31
        4095
        4096
        -4096
        -4096
        8191
        8192
        8192
        268435455
        -268435456
        -212362274
        -31580641
        125
        -125
        25
        -7
        37
        8160
        -268435455)]
    [w2 : (Array i64 31)
      (array
        0
        1
        -1
        2
        7
        7
        0
        0
        -1
        7
        0
        1
        -7
        7
        0
        0
        -1
        7
        0
        1
        7
        0
        0
        -7
        0
        0
        0
        0
        4
        0
        -7)]
    [w3 : (Array i64 31)
      (array
        0
        0
        0
        0
        0
        -7
        -8
        8
        8
        -15
        -16
        -16
        15
        -2047
        -2048
        2048
        2048
        -4095
        -4096
        -4096
        -134217727
        134217728
        106181137
        15790320
        -62
        62
        -12
        3
        -18
        -4080
        134217727)]
    [w4 : (Array i64 31)
      (array
        0
        1
        -1
        2
        7
        15
        0
        0
        -1
        15
        0
        1
        -15
        15
        0
        0
        -1
        15
        0
        1
        15
        0
        0
        -15
        8
        -8
        8
        -8
        12
        0
        -15)]
    [w5 : (Array i64 31)
      (array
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
        51
        51
        -51
        -51
        102
        102
        102
        3350208
        -3350208
        -2650387
        -394142
        1
        -1
        0
        0
        0
        101
        -3350208)]
    [w6 : (Array i64 31)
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
        76
        77
        -77
        -78
        153
        154
        155
        319
        -320
        -125
        -113
        359
        -359
        200
        -56
        300
        539
        -319)]
    [w7 : (Array i64 31)
      (array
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
        32767
        -32768
        -25923
        -3855
        0
        0
        0
        0
        0
        0
        -32767)]
    [w8 : (Array i64 31)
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
        0
        1
        65535
        0
        -8464
        -3855
        1000
        -1000
        200
        -56
        300
        65280
        -65535)]
    [w9 : (Array i64 31)
      (array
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
        -32
        -32
        32
        32
        -65
        -65
        -65
        -2147483
        2147483
        1698898
        252645
        -1
        1
        0
        0
        0
        -65
        2147483)]
    [w10 : (Array i64 31)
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
        768
        -768
        -769
        535
        536
        537
        647
        -648
        -192
        -135
        0
        0
        200
        -56
        300
        280
        -647)]
    [w11 : (Array i64 31)
      (array 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1 -1 0 0 0 0 0 0 0 0 -1)]
    [w12 : (Array i64 31)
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
        0
        -1
        -1698898192
        -252645135
        1000
        -1000
        200
        -56
        300
        65280
        0)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 31)
      (let
        [x : i32 (array-ref vals i)]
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