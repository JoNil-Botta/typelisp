;; #7063 red-team control: A u8 and an i8 narrowing of the same value extend differently (no value numbering merge).
(define (f [x : i64]) : i64
  (+ (cast (cast x : u8) : i64) (* 1000 (cast (cast x : i8) : i64))))

(define (main) : i64
  (let
    [v : (Array i64 2) (array 200 -56)]
    (if (and (= (f (array-ref v 0)) -55800) (= (f (array-ref v 1)) -55800))
      1
      0)))