;; Compile-time f32 values are binary32 values, exactly as at runtime: an f32
;; literal, binding or assignment rounds to binary32, f32 arithmetic rounds
;; each result, and float -> integer casts truncate toward zero before the
;; target range applies (#10942). Each comptime fold is compared with the same
;; operation on runtime globals (integer folds are compared as i64); main
;; returns the mask of mismatches.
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
    (+
      (if (= c-mul (* ga ga))
        0
        1)
      (if (= c-widen (cast ga : f64))
        0
        2)
      (if (= c-let (cast ga : f64))
        0
        4)
      (if (= c-set (cast ga : f64))
        0
        8)
      (if (= c-mixed (+ ga gd))
        0
        16)
      (if (= c-f32-i32 (cast (cast gb : i32) : i64))
        0
        32)
      (if (= c-f32-i64 (cast gc : i64))
        0
        64)
      (if (= c-f32-u8 (cast (cast ge : u8) : i64))
        0
        128)
      (if (= c-f64-i32-low (cast (cast gn : i32) : i64))
        0
        256)
      (if (= c-f64-i32-high (cast (cast gp : i32) : i64))
        0
        512)
      (if (= c-f64-u32 (cast (cast gq : u32) : i64))
        0
        1024))))