;; #7063 red-team control: Narrow u8/i8 induction variables that wrap before reaching their exit value count every trip.
(define (f [s : u8]) : i64
  (let
    [x : u8 s]
    [c : i64 0]
    (while (!= x (cast 4 : u8))
      (set! x (+ x (cast 1 : u8)))
      (set! c (+ c 1)))
    c))

(define (g [s : i8]) : i64
  (let
    [x : i8 s]
    [c : i64 0]
    (while (!= x (cast -126 : i8))
      (set! x (+ x (cast 2 : i8)))
      (set! c (+ c 1)))
    c))

(define (main) : i64
  (+ (f (cast 250 : u8)) (* 100 (g (cast 120 : i8)))))