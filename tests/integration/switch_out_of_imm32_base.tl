(define g-u32 : u32
  0)
(define g-i64 : i64
  0)
(define g-u64 : u64
  0)

(define (match-u32 [x : u32]) : i64
  (match x
    [4294967292 1]
    [4294967293 2]
    [4294967294 3]
    [4294967295 4]
    [_ 0]))

(define (match-i64-pos [x : i64]) : i64
  (match x
    [4294967292 10]
    [4294967293 20]
    [4294967294 30]
    [4294967295 40]
    [_ 5]))

(define (match-i64-wide-pos [x : i64]) : i64
  (match x
    [5000000000 11]
    [5000000001 22]
    [5000000002 33]
    [5000000003 44]
    [_ 7]))

(define (match-i64-imm32-min [x : i64]) : i64
  (match x
    [-2147483648 1]
    [-2147483647 2]
    [-2147483646 3]
    [-2147483645 4]
    [_ 9]))

(define (match-i64-neg [x : i64]) : i64
  (match x
    [-2147483649 1]
    [-2147483648 2]
    [-2147483647 3]
    [-2147483646 4]
    [_ 8]))

(define (match-i64-min [x : i64]) : i64
  (match x
    [-9223372036854775808 1]
    [-9223372036854775807 2]
    [-9223372036854775806 3]
    [-9223372036854775805 4]
    [_ 6]))

(define (match-u64-high [x : u64]) : i64
  (match x
    [9223372036854775808 1]
    [9223372036854775809 2]
    [9223372036854775810 3]
    [9223372036854775811 4]
    [_ 5]))

(define (main) : i64
  (set! g-u32 (- g-u32 (cast 2 : u32)))
  (set! g-i64 (- (- 0 9223372036854775807) 1))
  (set! g-u64 (cast g-i64 : u64))
  (let
    [ok : bool
      (and
        (= (match-u32 g-u32) 3)
        (= (match-u32 (cast 4294967292 : u32)) 1)
        (= (match-u32 (cast 4294967295 : u32)) 4)
        (= (match-u32 (cast 4294967291 : u32)) 0)
        (= (match-u32 (cast 0 : u32)) 0)
        (= (match-i64-pos 4294967292) 10)
        (= (match-i64-pos 4294967294) 30)
        (= (match-i64-pos 0) 5)
        (= (match-i64-pos -1) 5)
        (= (match-i64-wide-pos 5000000002) 33)
        (= (match-i64-wide-pos 5000000004) 7)
        (= (match-i64-imm32-min -2147483648) 1)
        (= (match-i64-imm32-min -2147483645) 4)
        (= (match-i64-imm32-min -2147483649) 9)
        (= (match-i64-neg -2147483649) 1)
        (= (match-i64-neg -2147483646) 4)
        (= (match-i64-neg -2147483650) 8)
        (= (match-i64-neg 0) 8)
        (= (match-i64-min g-i64) 1)
        (= (match-i64-min (+ g-i64 2)) 3)
        (= (match-i64-min (+ g-i64 4)) 6)
        (= (match-i64-min 0) 6)
        (= (match-i64-min 9223372036854775807) 6)
        (= (match-u64-high g-u64) 1)
        (= (match-u64-high (+ g-u64 (cast 3 : u64))) 4)
        (= (match-u64-high (+ g-u64 (cast 4 : u64))) 5)
        (= (match-u64-high (cast 0 : u64)) 5))]
    (if ok
      42
      1)))