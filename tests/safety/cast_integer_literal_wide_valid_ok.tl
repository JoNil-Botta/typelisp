;; #10912: valid wide integer literal casts remain accepted and exact.
(define (tail-wide-i64) : i64
  (cast 3000000000 : i64))

(define (tail-wide-hex) : i64
  (cast 0x100000000 : i64))

(define (tail-wide-u64) : u64
  (cast 18446744073709551615 : u64))

(define (tail-min-i64) : i64
  (cast -9223372036854775808 : i64))

(define (boxed-wide-i64) : (Box i64)
  (box 3000000000))

(define (boxed-wide-arr) : (Box (Array i64 1))
  (box (array 3000000000)))

(define (main) : i64
  (unless (= (tail-wide-i64) 3000000000) (return 1))
  (unless (= (tail-wide-hex) 4294967296) (return 2))
  (unless (= (tail-wide-u64) (ann 18446744073709551615 : u64)) (return 3))
  (unless (= (tail-min-i64) -9223372036854775808) (return 4))
  (unless (= (cast 3000000000 : i64) 3000000000) (return 5))
  (unless (= (cast 0x100000000 : i64) 4294967296) (return 6))
  (unless (= (cast 18446744073709551615 : i64) -1) (return 7))
  (unless (= (cast 300 : u8) (ann 44 : u8)) (return 8))
  (let
    [b (boxed-wide-i64)]
    [ba (boxed-wide-arr)]
    (unless (= (deref b) 3000000000) (return 9))
    (unless (= (array-ref (deref ba) 0) 3000000000) (return 10))
    42))