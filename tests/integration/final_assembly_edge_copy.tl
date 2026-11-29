(define (opaque-value [x : i64]) : i64
  (if (< x 0)
    0
    (+ x 10)))

(define (choose [x : i64]) : i64
  (let
    [result : i64
      (let
        [first : i64 (opaque-value x)]
        (if (!= first 0)
          first
          (opaque-value 0)))]
    (if (!= result 0)
      result
      1)))

(define (main) : i64
  (+ (choose -1) (choose 22)))