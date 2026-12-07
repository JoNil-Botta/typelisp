;; #7063 red-team controls: widening a u16 zero-extends before a compare (no sign bit appears).
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : u16]) : i64
  (if (< (cast x : u32) 200)
    1
    0))

(define (c2 [x : u16]) : i64
  (if (> (cast x : i64) 65000)
    1
    0))

(define (c3 [x : u16]) : i64
  (if (= (cast x : u16) 65535)
    1
    0))

(define (c4 [x : u16]) : i64
  (if (>= (cast x : i32) 32768)
    1
    0))

(define (c5 [x : u16]) : i64
  (if (< (cast x : u64) 128)
    1
    0))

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
    [w1 : (Array i64 23) (array 1 1 0 1 1 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)]
    [w2 : (Array i64 23) (array 0 0 1 0 0 0 0 1 1 0 0 0 1 0 0 0 0 0 0 0 1 0 1)]
    [w3 : (Array i64 23) (array 0 0 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)]
    [w4 : (Array i64 23) (array 0 0 1 0 0 0 0 1 1 0 0 0 1 0 1 1 1 0 1 0 1 0 1)]
    [w5 : (Array i64 23) (array 1 1 0 1 1 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)]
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
        (set! i (+ i 1))))
    st))