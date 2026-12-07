;; #7063 red-team control: A store to a[j] between two loads of a[i] is seen when i = j.
(define (f [a : (&mut (Array i64 4))] [i : i64] [j : i64]) : i64
  (let
    [x : i64 (array-ref a i)]
    (set! (array-ref a j) 100)
    (+ x (array-ref a i))))

(define (main) : i64
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    (+ (f (&mut a) 1 1) (f (&mut a) 2 3))))