;; #10919: a spmd-reduce sum across five more live dyn-arrays. The reduce's
;; remainder loop branches on a rematerialised constant, which used to
;; materialise it into %rax and clobber a live value (exit 65 instead of 66 in
;; AVX2 at O1). Returns 66 in every --backend-mode.
(define (main) : i64
  (let
    [xs : (__tl_dyn-array i64) (__tl_make-array i64 11)]
    [a : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [b : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [c : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [d : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    [e : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    (foreach ([i : i64 0 11]) (set! (array-ref xs i) (+ i 1)))
    (+
      (spmd-reduce sum ([i : i64 0 11]) 0 (array-ref xs i))
      (array-ref a 1)
      (array-ref b 1)
      (array-ref c 1)
      (array-ref d 1)
      (array-ref e 1))))