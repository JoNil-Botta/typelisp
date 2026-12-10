;: #11395: a macro whose quasiquote template emits foreach-active and lane-value
;: is checked at its expansion site, not falsely rejected at defmacro.
(defmacro (with-active [b : Expr]) : Expr
  `(foreach-active [lane : i64] ,b))

(defmacro (read-lane [e : Expr]) : Expr
  `(lane-value ,e))

(define (main) : i64
  (let
    [idx : (Array i64 6) (array 1 1 1 0 0 2)]
    [counts : (Array i64 3) (make-array i64 3)]
    [order : i64 0]
    (begin
      (foreach
        ([i : i64 0 6])
        (with-active
          (let
            [bucket : i64 (read-lane (array-ref idx i))]
            (set! (array-ref counts bucket) (+ (array-ref counts bucket) 1))
            (set! order (+ (* order 10) (read-lane i))))))
      (if (and
        (= (array-ref counts 0) 2)
        (= (array-ref counts 1) 3)
        (= (array-ref counts 2) 1)
        (= order 12345))
        42
        1))))