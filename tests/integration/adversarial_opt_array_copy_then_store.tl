;; #7063 red-team control: A fixed-array copy keeps its elements after the original is stored to.
(define (main) : i64
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [b : (Array i64 4) a]
    (set! (array-ref a 0) 9)
    (+ (array-ref b 0) (* 10 (array-ref a 0)))))