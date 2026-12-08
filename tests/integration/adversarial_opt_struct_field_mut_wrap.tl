;; #7063 red-team control: A u8 struct field updated through `&mut` in a loop wraps and is reloaded.
(defstruct P
  (x i64)
  (y u8))

(define (f [p : (&mut P)] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! p.y (+ p.y (cast 100 : u8)))
      (set! s (+ s (cast p.y : i64) p.x))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (let
    [p : P (P 1 (cast 0 : u8))]
    (- (f (&mut p) 5) 600)))