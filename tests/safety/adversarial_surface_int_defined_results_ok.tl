;; Wrapping, shifts, division and signed/unsigned compares have defined results.
(define gu8 : u8
  0)
(define gi8 : i8
  0)
(define gu32 : u32
  0)
(define gi32 : i32
  0)
(define gu64 : u64
  0)
(define gi64 : i64
  0)

(define (check [ok : bool] [code : i64] [acc : i64]) : i64
  (if (and ok (= acc 0))
    0
    (if (= acc 0)
      code
      acc)))

(define (main) : i64
  (set! gu8 (cast 255 : u8))
  (set! gi8 (cast -128 : i8))
  (set! gu32 (cast 4294967295 : u32))
  (set! gi32 (cast 2147483647 : i32))
  (set! gu64 (cast -1 : u64))
  (set! gi64 -7)
  (let
    [r : i64 0]
    (set! r (check (= (shr gu8 (cast 1 : u8)) (cast 127 : u8)) 1 r))
    (set! r (check (= (shr gi8 (cast 1 : i8)) (cast -64 : i8)) 2 r))
    (set! r (check (= (shr gu32 (cast 31 : u32)) (cast 1 : u32)) 3 r))
    (set! r (check (= (shl gu8 (cast 7 : u8)) (cast 128 : u8)) 4 r))
    (set! r (check (= (/ gi64 4) -1) 5 r))
    (set! r (check (= (% gi64 4) -3) 6 r))
    (set! r (check (= (/ gi64 2) -3) 7 r))
    (set! r (check (= (% gi64 -2) -1) 8 r))
    (set!
      r
      (check (= (/ gu64 (cast 3 : u64)) (cast 6148914691236517205 : u64)) 9 r))
    (set! r (check (= (% gu64 (cast 10 : u64)) (cast 5 : u64)) 10 r))
    (set! r (check (= (/ gu32 (cast 7 : u32)) (cast 613566756 : u32)) 11 r))
    (set! r (check (> gu64 (cast 1 : u64)) 12 r))
    (set! r (check (< (+ gu32 (cast 1 : u32)) gu32) 13 r))
    (set! r (check (= (cast (+ gi32 (cast 1 : i32)) : i64) -2147483648) 14 r))
    (set!
      r
      (check (= (* (cast 65536 : i32) (cast 65536 : i32)) (cast 0 : i32)) 15 r))
    (set!
      r
      (check (= (neg (+ gi32 (cast 1 : i32))) (+ gi32 (cast 1 : i32))) 16 r))
    (set! r (check (= (+ gu8 (cast 1 : u8)) (cast 0 : u8)) 17 r))
    (set! r (check (= (neg gi8) gi8) 18 r))
    (set!
      r
      (check (< (cast (shl (cast 1 : u64) (cast 63 : u64)) : i64) 0) 19 r))
    (set! r (check (= (cast gu32 : i64) 4294967295) 20 r))
    (set! r (check (= (- (cast 2 : u32) (cast 3 : u32)) gu32) 21 r))
    (set!
      r
      (check
        (= (+ 9223372036854775807 (- 0 gi64) -6) -9223372036854775808)
        22
        r))
    r))