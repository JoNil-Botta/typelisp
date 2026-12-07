;; #7063 red-team control: A load of a[k] in a loop that stores to a[i] is not hoisted.
(define (f [a : (&mut (Array i64 8))] [k : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i 8)
      (set! s (+ s (array-ref a k)))
      (set! (array-ref a i) (+ (array-ref a i) 1))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (let
    [a : (Array i64 8) (make-array i64 8)]
    (f (&mut a) 3)))