;; #7063 red-team control: u32 division and remainder by constants near 2^31 and 2^32.
(define (f [x : u32]) : i64
  (+
    (cast (/ x (cast 7 : u32)) : i64)
    (cast (% x (cast 641 : u32)) : i64)
    (cast (/ x (cast 2147483649 : u32)) : i64)))

(define (main) : i64
  (let
    [v : (Array u32 3) (array 4294967295 2147483649 6)]
    [s : i64 0]
    [i : i64 0]
    (while (< i 3)
      (set! s (+ s (f (array-ref v i))))
      (set! i (+ i 1)))
    (% s 256)))