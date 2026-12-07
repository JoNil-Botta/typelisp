;; #7063 red-team control: A copy of an array read through `&mut` keeps its u8 elements while the loop wraps the original.
(define (f [a : (&mut (Array u8 4))]) : i64
  (let
    [b : (Array u8 4) (deref a)]
    [i : i64 0]
    (while (< i 4)
      (set! (array-ref a i) (+ (array-ref a i) (cast 250 : u8)))
      (set! i (+ i 1)))
    (+ (cast (array-ref b 1) : i64) (* 1000 (cast (array-ref a 1) : i64)))))

(define (main) : i64
  (let
    [a : (Array u8 4) (array 1 10 100 200)]
    (% (f (&mut a)) 251)))