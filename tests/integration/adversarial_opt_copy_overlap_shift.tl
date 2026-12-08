;; #7063 red-team control: Overlapping u8 copies by two in both directions keep their loop-order semantics.
(define (shift [a : (&mut (Array u8 12))] [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref a i) (array-ref a (+ i 2)))
      (set! i (+ i 1)))))

(define (shiftup [a : (&mut (Array u8 12))] [n : i64]) : unit
  (let
    [i : i64 0]
    (while (< i n)
      (set! (array-ref a (+ i 2)) (array-ref a i))
      (set! i (+ i 1)))))

(define (main) : i64
  (let
    [a : (Array u8 12) (array 1 2 3 4 5 6 7 8 9 10 11 12)]
    [b : (Array u8 12) (array 1 2 3 4 5 6 7 8 9 10 11 12)]
    [i : i64 0]
    [s : i64 0]
    (shift (&mut a) 10)
    (shiftup (&mut b) 10)
    (while (< i 12)
      (set!
        s
        (+
          (* s 7)
          (cast (array-ref a i) : i64)
          (* 13 (cast (array-ref b i) : i64))))
      (set! i (+ i 1)))
    (% s 251)))