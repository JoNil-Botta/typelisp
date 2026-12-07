;; #7063 red-team control (same result in every --backend-mode): spmd-reduce max and sum stay exact with four more dyn-arrays live across them.
(define (main) : i64
  (let
    [xs : (__tl_dyn-array i32) (__tl_make-array i32 17)]
    [a : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [b : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [c : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [d : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    (foreach
      ([i : i64 0 17])
      (set! (array-ref xs i) (cast (- (* i 13) 100) : i32)))
    (set! (array-ref a 1) 2)
    (set! (array-ref b 1) 3)
    (set! (array-ref c 1) 4)
    (set! (array-ref d 1) 5)
    (+
      (spmd-reduce max ([i : i64 0 17]) -1000 (cast (array-ref xs i) : i64))
      (spmd-reduce sum ([i : i64 1 16]) 0 (cast (array-ref xs i) : i64))
      (array-ref a 1)
      (array-ref b 1)
      (array-ref c 1)
      (array-ref d 1))))