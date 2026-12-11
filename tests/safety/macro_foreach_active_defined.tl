;: #11395: macro expansions around and inside a valid foreach / foreach-active
;: keep compiling and running; the SPMD scope check sees through them.
(defmacro (id [e : Expr]) : Expr
  e)

(define (main) : i64
  (let
    [idx : (Array i64 6) (array 1 1 1 0 0 2)]
    [counts : (Array i64 3) (make-array i64 3)]
    [order : i64 0]
    (begin
      (id
        (foreach
          ([i : i64 0 6])
          (id
            (foreach-active
              [lane : i64]
              (let
                [bucket : i64 (lane-value (array-ref idx i))]
                (set! (array-ref counts bucket) (+ (array-ref counts bucket) 1))
                (set! order (+ (* order 10) (lane-value i))))))))
      (if (and
        (= (array-ref counts 0) 2)
        (= (array-ref counts 1) 3)
        (= (array-ref counts 2) 1)
        (= order 12345))
        42
        1))))