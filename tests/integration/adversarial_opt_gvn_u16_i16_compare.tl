;; #7063 red-team control: A u16 and an i16 narrowing of the same i32 compare by their own extensions.
(define (f [x : i32]) : i64
  (let
    [a : i64 (cast (cast x : u16) : i64)]
    [b : i64 (cast (cast x : i16) : i64)]
    (if (= a b)
      1
      (if (< b a)
        2
        3))))

(define (main) : i64
  (let
    [v : (Array i32 3) (array 40000 5 -1)]
    (+
      (f (array-ref v 0))
      (* 10 (f (array-ref v 1)))
      (* 100 (f (array-ref v 2))))))