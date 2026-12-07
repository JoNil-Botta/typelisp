;; #7063 red-team control (same result in every --backend-mode): An i32 spmd-reduce sum wraps and is exact for every start offset (all tail shapes).
(define (red [xs : (& xs (__tl_dyn-array i32))] [s : i64] [e : i64]) : i32
  (spmd-reduce sum ([i : i64 s e]) (cast 0 : i32) (array-ref xs i)))

(define (main) : i64
  (let
    [xs : (__tl_dyn-array i32) (__tl_make-array i32 77)]
    [i : i64 0]
    [h : i64 0]
    (while (< i 77)
      (set! (array-ref xs i) (cast (* i 100000000) : i32))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i 77)
      (set! h (+ (* h 3) (cast (red (& xs) i 77) : i64)))
      (set! i (+ i 1)))
    (+ 42 (% h 256))))