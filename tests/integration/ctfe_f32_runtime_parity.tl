;; Compile-time f32 values are binary32 values, exactly as at runtime: an f32
;; literal, binding or assignment rounds to binary32, f32 arithmetic rounds
;; each result, and float -> integer casts truncate toward zero before the
;; target range applies (#10942). A literal under an f32 context (annotation,
;; typed binding, f32 peer operand, if/let tail, or the f32 slot a comptime
;; form fills) is f32 at every operation. Each comptime fold is compared with the same
;; operation on runtime globals (integer folds are compared as i64); main
;; returns the number of the first mismatching check, or 0.
(define ga : f32
  (ann 0.1 : f32))
(define gb : f32
  (ann 3.7 : f32))
(define gc : f32
  (ann -2.75 : f32))
(define gd : f32
  (ann 0.2 : f32))
(define ge : f32
  (ann -0.75 : f32))
(define gn : f64
  -2147483648.5)
(define gp : f64
  2147483647.9)
(define gq : f64
  -0.5)
(define gx : f32
  1.00000001)
(define gone : f32
  1.0)
(define gz : f32
  0.0)

(define (main) : i64
  (let
    [c-mul : f32 (comptime (* (ann 0.1 : f32) (ann 0.1 : f32)))]
    [c-widen : f64 (comptime (cast (ann 0.1 : f32) : f64))]
    [c-let : f64
      (comptime
        (let
          [x : f32 0.1]
          (cast x : f64)))]
    [c-set : f64
      (comptime
        (let
          [x : f32 0.0]
          (begin
            (set! x 0.1)
            (cast x : f64))))]
    [c-mixed : f32 (comptime (+ (ann 0.1 : f32) 0.2))]
    [c-f32-i32 : i64 (comptime (cast (ann 3.7 : f32) : i32))]
    [c-f32-i64 : i64 (comptime (cast (ann -2.75 : f32) : i64))]
    [c-f32-u8 : i64 (comptime (cast (ann -0.75 : f32) : u8))]
    [c-f64-i32-low : i64 (comptime (cast -2147483648.5 : i32))]
    [c-f64-i32-high : i64 (comptime (cast 2147483647.9 : i32))]
    [c-f64-u32 : i64 (comptime (cast -0.5 : u32))]
    [r-diff : f32 (- gx gone)]
    [c-diff : f32 (comptime (ann (- 1.00000001 1.0) : f32))]
    [c-let-diff : f32
      (comptime
        (let
          [y : f32 (- 1.00000001 1.0)]
          y))]
    [c-peer : f32 (comptime (+ (ann 0.0 : f32) (- 1.00000001 1.0)))]
    [c-if-tail : f32
      (comptime
        (ann
          (if true
            (- 1.00000001 1.0)
            0.5)
          : f32))]
    [c-direct : f32 (comptime (- 1.00000001 1.0))]
    [c-left-peer : f32 (comptime (+ (- 1.00000001 1.0) (ann 0.0 : f32)))]
    [r-left-peer : f32 (+ (- 1.00000001 1.0) gz)]
    [c-if-left : f32
      (comptime
        (+
          (if true
            (- 1.00000001 1.0)
            0.5)
          (ann 0.0 : f32)))]
    [r-if-left : f32
      (+
        (if true
          (- 1.00000001 1.0)
          0.5)
        gz)]
    [c-if-sum : f32
      (comptime
        (+
          (if true
            0.5
            0.25)
          (ann 0.25 : f32)))]
    [r-if-sum : f32
      (+
        (if true
          0.5
          0.25)
        gz)]
    [c-let-tail : f32
      (comptime
        (ann
          (let
            [_k 2]
            (- 1.00000001 1.0))
          : f32))]
    (cond
      [(!= c-mul (* ga ga)) 1]
      [(!= c-widen (cast ga : f64)) 2]
      [(!= c-let (cast ga : f64)) 3]
      [(!= c-set (cast ga : f64)) 4]
      [(!= c-mixed (+ ga gd)) 5]
      [(!= c-f32-i32 (cast (cast gb : i32) : i64)) 6]
      [(!= c-f32-i64 (cast gc : i64)) 7]
      [(!= c-f32-u8 (cast (cast ge : u8) : i64)) 8]
      [(!= c-f64-i32-low (cast (cast gn : i32) : i64)) 9]
      [(!= c-f64-i32-high (cast (cast gp : i32) : i64)) 10]
      [(!= c-f64-u32 (cast (cast gq : u32) : i64)) 11]
      [(!= c-diff r-diff) 12]
      [(!= c-let-diff r-diff) 13]
      [(!= c-peer r-diff) 14]
      [(!= c-if-tail r-diff) 15]
      [(!= c-let-tail r-diff) 16]
      [(!= c-direct r-diff) 17]
      [(!= c-left-peer r-left-peer) 18]
      [(!= c-if-left r-if-left) 19]
      [(!= c-if-sum (+ r-if-sum (ann 0.25 : f32))) 20]
      [else 0])))