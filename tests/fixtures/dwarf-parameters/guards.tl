(define (constant [_unused : i64]) : i64
  0)

(define (probe [data : (Tuple u8)] [mutable : i64] [keep : u64]) : i64
  (set! mutable (+ mutable 1))
  (+ (cast (tuple-ref data 0) : i64) mutable (cast keep : i64)))

(define (main) : i64
  (let
    [base : i64 2]
    [f : (-> i64 i64)
      (lambda ([delta : i64]) : i64
        (+ base delta))]
    (+
      (constant 712345)
      (- (probe (tuple (cast 17 : u8)) (f 10) (cast 33 : u64)) 63))))