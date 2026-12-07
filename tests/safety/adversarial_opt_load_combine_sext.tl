;; #7063 red-team control: Combining four i8 loads into a u32 sign-extends each byte; u8 loads zero-extend.
(define (word [a : (& (Array i8 8))] [k : i64]) : u32
  (bit-or
    (cast (array-ref a k) : u32)
    (shl (cast (array-ref a (+ k 1)) : u32) 8)
    (shl (cast (array-ref a (+ k 2)) : u32) 16)
    (shl (cast (array-ref a (+ k 3)) : u32) 24)))

(define (wordu [a : (& (Array u8 8))] [k : i64]) : u32
  (bit-or
    (cast (array-ref a k) : u32)
    (shl (cast (array-ref a (+ k 1)) : u32) 8)
    (shl (cast (array-ref a (+ k 2)) : u32) 16)
    (shl (cast (array-ref a (+ k 3)) : u32) 24)))

(define (main) : i64
  (let
    [a : (Array i8 8) (array -1 2 -128 4 5 -6 7 8)]
    [b : (Array u8 8) (array 255 2 128 4 5 250 7 8)]
    (if (and
      (= (word (& a) 0) 4294967295)
      (= (word (& a) 4) 4294965765)
      (= (wordu (& b) 0) 75498239)
      (= (wordu (& b) 3) 133825796))
      42
      1)))