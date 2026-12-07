;; #7063 red-team control: A u8 multiply of a narrowed induction variable wraps at every trip.
(define (f [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! s (+ s (cast (* (cast i : u8) (cast 3 : u8)) : i64)))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (% (f 300) 256))