;; #7063 red-team control: Folds of u32 shr/shl and a u32 -> i32 -> i64 cast compared to constants keep the widths.
(define g : u32
  0)

(define (main) : i64
  (set! g (cast 4294967295 : u32))
  (let
    [a : i64
      (if (= (cast (shr g (cast 28 : u32)) : i8) 15)
        1
        0)]
    [b : i64
      (if (< (cast (cast g : i32) : i64) 0)
        2
        0)]
    [c : i64
      (if (= (cast (shl g (cast 4 : u32)) : u64) 4294967280)
        4
        0)]
    (+ a b c)))