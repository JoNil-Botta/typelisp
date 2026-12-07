;; #7063 red-team control: A search loop with a flag exit on an i32 array finds i32 min and reports a miss.
(define (find [a : (& (Array i32 8))] [t : i32]) : i64
  (let
    [i : i64 0]
    [found : i64 -1]
    (while (and (< i 8) (< found 0))
      (when (= (array-ref a i) t) (set! found i))
      (set! i (+ i 1)))
    (+ found (* i 10))))

(define (main) : i64
  (let
    [a : (Array i32 8) (array 5 -1 7 2147483647 -2147483648 0 9 1)]
    (+ (find (& a) -2147483648) (find (& a) 42))))