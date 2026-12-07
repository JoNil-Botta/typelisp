;; #7063 red-team controls: unsigned u16 division and remainder by constants.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : u16]) : i64
  (cast (/ x 7) : i64))

(define (c2 [x : u16]) : i64
  (cast (% x 7) : i64))

(define (c3 [x : u16]) : i64
  (cast (/ x 256) : i64))

(define (c4 [x : u16]) : i64
  (cast (% x 256) : i64))

(define (c5 [x : u16]) : i64
  (cast (/ x 1000) : i64))

(define (c6 [x : u16]) : i64
  (cast (% x 1000) : i64))

(define (c7 [x : u16]) : i64
  (cast (/ x 65535) : i64))

(define (c8 [x : u16]) : i64
  (cast (% x 65535) : i64))

(define (main) : i64
  (let
    [vals : (Array u16 23)
      (array
        0
        1
        65535
        2
        7
        127
        128
        65408
        65407
        255
        256
        257
        65281
        32767
        32768
        57072
        61681
        1000
        64536
        200
        65480
        300
        65280)]
    [w1 : (Array i64 23)
      (array
        0
        0
        9362
        0
        1
        18
        18
        9344
        9343
        36
        36
        36
        9325
        4681
        4681
        8153
        8811
        142
        9219
        28
        9354
        42
        9325)]
    [w2 : (Array i64 23) (array 0 1 1 2 0 1 2 0 6 3 4 5 6 0 1 1 4 6 3 4 2 6 5)]
    [w3 : (Array i64 23)
      (array
        0
        0
        255
        0
        0
        0
        0
        255
        255
        0
        1
        1
        255
        127
        128
        222
        240
        3
        252
        0
        255
        1
        255)]
    [w4 : (Array i64 23)
      (array
        0
        1
        255
        2
        7
        127
        128
        128
        127
        255
        0
        1
        1
        255
        0
        240
        241
        232
        24
        200
        200
        44
        0)]
    [w5 : (Array i64 23)
      (array 0 0 65 0 0 0 0 65 65 0 0 0 65 32 32 57 61 1 64 0 65 0 65)]
    [w6 : (Array i64 23)
      (array
        0
        1
        535
        2
        7
        127
        128
        408
        407
        255
        256
        257
        281
        767
        768
        72
        681
        0
        536
        200
        480
        300
        280)]
    [w7 : (Array i64 23) (array 0 0 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)]
    [w8 : (Array i64 23)
      (array
        0
        1
        0
        2
        7
        127
        128
        65408
        65407
        255
        256
        257
        65281
        32767
        32768
        57072
        61681
        1000
        64536
        200
        65480
        300
        65280)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 23)
      (let
        [x : u16 (array-ref vals i)]
        (set! st (chk 1 (c1 x) (array-ref w1 i) st))
        (set! st (chk 2 (c2 x) (array-ref w2 i) st))
        (set! st (chk 3 (c3 x) (array-ref w3 i) st))
        (set! st (chk 4 (c4 x) (array-ref w4 i) st))
        (set! st (chk 5 (c5 x) (array-ref w5 i) st))
        (set! st (chk 6 (c6 x) (array-ref w6 i) st))
        (set! st (chk 7 (c7 x) (array-ref w7 i) st))
        (set! st (chk 8 (c8 x) (array-ref w8 i) st))
        (set! i (+ i 1))))
    st))