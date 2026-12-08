;; #7063 red-team control: Bit-length loops over u8, u32 and u64 count the top bit.
(define (bl8 [x : u8]) : i64
  (let
    [v : u8 x]
    [c : i64 0]
    (while (!= v (cast 0 : u8))
      (set! v (shr v (cast 1 : u8)))
      (set! c (+ c 1)))
    c))

(define (bl32 [x : u32]) : i64
  (let
    [v : u32 x]
    [c : i64 0]
    (while (> v (cast 0 : u32))
      (set! v (shr v (cast 1 : u32)))
      (set! c (+ c 1)))
    c))

(define (bl64 [x : u64]) : i64
  (let
    [v : u64 x]
    [c : i64 0]
    (while (!= v (cast 0 : u64))
      (set! v (shr v (cast 1 : u64)))
      (set! c (+ c 1)))
    c))

(define (main) : i64
  (+
    (bl8 (cast 255 : u8))
    (bl8 (cast 1 : u8))
    (bl32 (cast 2147483648 : u32))
    (bl32 (cast 0 : u32))
    (bl64 (cast -1 : u64))
    (bl64 (cast 4611686018427387904 : u64))))