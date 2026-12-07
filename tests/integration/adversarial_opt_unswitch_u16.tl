;; #7063 red-team control: A loop-invariant u16 test unswitched out of a loop keeps unsigned ordering and u16 wrap.
(define (f [a : (& (Array u16 6))] [m : u16]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i 6)
      (if (> m (cast 32768 : u16))
        (set! s (+ s (cast (+ (array-ref a i) m) : i64)))
        (set! s (- s (cast (array-ref a i) : i64))))
      (set! i (+ i 1)))
    s))

(define (main) : i64
  (let
    [a : (Array u16 6) (array 1 30000 65535 2 40000 7)]
    (% (+ (f (& a) (cast 40000 : u16)) (f (& a) (cast 3 : u16))) 256)))