;; #7063 red-team control: A u16 down-counter that wraps below zero exits on the wrapped value.
(define (f [start : u16]) : i64
  (let
    [x : u16 start]
    [n : i64 0]
    (while (> x (cast 10 : u16))
      (set! x (- x (cast 3000 : u16)))
      (set! n (+ n 1)))
    (+ n (* 100 (cast x : i64)))))

(define (main) : i64
  (% (f (cast 65000 : u16)) 256))