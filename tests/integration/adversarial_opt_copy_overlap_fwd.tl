;; #7063 red-team control: A forward element copy a[i+1] = a[i] propagates (it is not a memmove).
(define (main) : i64
  (let
    [a : (Array i64 10) (array 1 2 3 4 5 6 7 8 9 10)]
    [i : i64 0]
    [s : i64 0]
    (while (< i 9)
      (set! (array-ref a (+ i 1)) (array-ref a i))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i 10)
      (set! s (+ (* s 3) (array-ref a i)))
      (set! i (+ i 1)))
    (% s 256)))