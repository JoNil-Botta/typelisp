;; #7063 red-team controls: unsigned u8 division and remainder by constants.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : u8]) : i64
  (cast (/ x 2) : i64))

(define (c2 [x : u8]) : i64
  (cast (% x 2) : i64))

(define (c3 [x : u8]) : i64
  (cast (/ x 3) : i64))

(define (c4 [x : u8]) : i64
  (cast (% x 3) : i64))

(define (c5 [x : u8]) : i64
  (cast (/ x 16) : i64))

(define (c6 [x : u8]) : i64
  (cast (% x 16) : i64))

(define (c7 [x : u8]) : i64
  (cast (/ x 255) : i64))

(define (c8 [x : u8]) : i64
  (cast (% x 255) : i64))

(define (main) : i64
  (let
    [vals : (Array u8 13) (array 0 1 255 2 7 127 128 240 241 232 24 200 44)]
    [w1 : (Array i64 13) (array 0 0 127 1 3 63 64 120 120 116 12 100 22)]
    [w2 : (Array i64 13) (array 0 1 1 0 1 1 0 0 1 0 0 0 0)]
    [w3 : (Array i64 13) (array 0 0 85 0 2 42 42 80 80 77 8 66 14)]
    [w4 : (Array i64 13) (array 0 1 0 2 1 1 2 0 1 1 0 2 2)]
    [w5 : (Array i64 13) (array 0 0 15 0 0 7 8 15 15 14 1 12 2)]
    [w6 : (Array i64 13) (array 0 1 15 2 7 15 0 0 1 8 8 8 12)]
    [w7 : (Array i64 13) (array 0 0 1 0 0 0 0 0 0 0 0 0 0)]
    [w8 : (Array i64 13) (array 0 1 0 2 7 127 128 240 241 232 24 200 44)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 13)
      (let
        [x : u8 (array-ref vals i)]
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