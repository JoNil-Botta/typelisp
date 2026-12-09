;; Wide integer literals in SPMD foreach bodies (arithmetic, typed let, masked
;; if) and spmd-reduce init/value must survive post-typecheck classification.
(define (main) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (foreach ([i : i64 0 8]) (set! (array-ref out i) (+ i 3000000000)))
    (unless (= (array-ref out 0) 3000000000) (return 1))
    (unless (= (array-ref out 7) 3000000007) (return 2))
    (foreach
      ([i : i64 0 8])
      (let
        [x : i64 3000000000]
        [y : i64 (+ 3000000000 1)]
        (set! (array-ref out i) (+ i (+ x y)))))
    (unless (= (array-ref out 2) 6000000003) (return 3))
    (foreach
      ([i : i64 0 8])
      (if (< i 4)
        (set! (array-ref out i) 3000000000)
        unit))
    (unless (= (array-ref out 3) 3000000000) (return 4))
    (unless (= (array-ref out 4) 6000000005) (return 5))
    (let
      [sum1 : i64 (spmd-reduce sum ([i : i64 0 8]) 3000000000 i)]
      [sum2 : i64 (spmd-reduce sum ([i : i64 0 8]) 3000000000 (+ i 3000000000))]
      [sum3 : i64 (spmd-reduce sum ([i : i64 3000000000 3000000008]) 0 i)]
      (unless (= sum1 3000000028) (return 6))
      (unless (= sum2 27000000028) (return 7))
      (unless (= sum3 24000000028) (return 8))
      42)))