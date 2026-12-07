;; #7063 red-team controls: signed i8 division and remainder by constant divisors
;; (negative and power-of-two included) truncate toward zero.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i8]) : i64
  (cast (/ x 2) : i64))

(define (c2 [x : i8]) : i64
  (cast (% x 2) : i64))

(define (c3 [x : i8]) : i64
  (cast (/ x -2) : i64))

(define (c4 [x : i8]) : i64
  (cast (% x -2) : i64))

(define (c5 [x : i8]) : i64
  (cast (/ x 3) : i64))

(define (c6 [x : i8]) : i64
  (cast (% x 3) : i64))

(define (c7 [x : i8]) : i64
  (cast (/ x -4) : i64))

(define (c8 [x : i8]) : i64
  (cast (% x -4) : i64))

(define (c9 [x : i8]) : i64
  (cast (/ x 7) : i64))

(define (c10 [x : i8]) : i64
  (cast (% x 7) : i64))

(define (c11 [x : i8]) : i64
  (cast (/ x -128) : i64))

(define (c12 [x : i8]) : i64
  (cast (% x -128) : i64))

(define (main) : i64
  (let
    [vals : (Array i8 13) (array 0 1 -1 2 7 127 -128 -16 -15 -24 24 -56 44)]
    [w1 : (Array i64 13) (array 0 0 0 1 3 63 -64 -8 -7 -12 12 -28 22)]
    [w2 : (Array i64 13) (array 0 1 -1 0 1 1 0 0 -1 0 0 0 0)]
    [w3 : (Array i64 13) (array 0 0 0 -1 -3 -63 64 8 7 12 -12 28 -22)]
    [w4 : (Array i64 13) (array 0 1 -1 0 1 1 0 0 -1 0 0 0 0)]
    [w5 : (Array i64 13) (array 0 0 0 0 2 42 -42 -5 -5 -8 8 -18 14)]
    [w6 : (Array i64 13) (array 0 1 -1 2 1 1 -2 -1 0 0 0 -2 2)]
    [w7 : (Array i64 13) (array 0 0 0 0 -1 -31 32 4 3 6 -6 14 -11)]
    [w8 : (Array i64 13) (array 0 1 -1 2 3 3 0 0 -3 0 0 0 0)]
    [w9 : (Array i64 13) (array 0 0 0 0 1 18 -18 -2 -2 -3 3 -8 6)]
    [w10 : (Array i64 13) (array 0 1 -1 2 0 1 -2 -2 -1 -3 3 0 2)]
    [w11 : (Array i64 13) (array 0 0 0 0 0 0 1 0 0 0 0 0 0)]
    [w12 : (Array i64 13) (array 0 1 -1 2 7 127 0 -16 -15 -24 24 -56 44)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 13)
      (let
        [x : i8 (array-ref vals i)]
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