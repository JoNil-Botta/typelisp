;; #7063 red-team control: An index (cast (cast i : u8) : i64) stays within 0..255 for any i.
(define (f [a : (& (Array i64 256))] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! s (+ s (array-ref a (cast (cast i : u8) : i64))))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (let
    [a : (Array i64 256) (make-array i64 256)]
    [i : i64 0]
    (while (< i 256)
      (set! (array-ref a i) i)
      (set! i (+ i 1)))
    (% (f (& a) 600) 251)))