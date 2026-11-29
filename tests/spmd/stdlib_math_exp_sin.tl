(import stdlib.math)

(define (wrapped-exp [x : f64]) : f64
  (math.f64-exp x))

(define (wrapped-sin [x : f64]) : f64
  (math.f64-sin x))

(define (fill
  [xs : (& xs (Array f64 13))]
  [exps : (&mut exps (Array f64 13))]
  [sins : (&mut sins (Array f64 13))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (if (= (bit-and i 1) 0)
      (begin
        (set! (array-ref exps i) (math.f64-exp (array-ref xs i)))
        (set! (array-ref sins i) (wrapped-sin (array-ref xs i))))
      (begin
        (set! (array-ref exps i) (wrapped-exp (array-ref xs i)))
        (set! (array-ref sins i) (math.f64-sin (array-ref xs i)))))))

(define (main) : i64
  (let
    [xs : (Array f64 13)
      (array
        -0.0
        0.0
        0.1
        -0.25
        1.0
        -3.5
        15.0
        -2.0
        700.0
        -740.0
        -1.0e30
        3.14
        -0.5)]
    [exps : (Array f64 13) (make-array f64 13)]
    [sins : (Array f64 13) (make-array f64 13)]
    [sizes : (Array i64 7) (array 0 1 3 4 7 8 13)]
    [j : i64 0]
    (while (< j 7)
      (let
        [n : i64 (array-ref sizes j)]
        [i : i64 0]
        (while (< i 13)
          (set! (array-ref exps i) 99.0)
          (set! (array-ref sins i) 99.0)
          (+= i 1))
        (fill (& xs) (&mut exps) (&mut sins) n)
        (set! i 0)
        (while (< i 13)
          (let
            [x : f64 (array-ref xs i)]
            [want-exp : f64
              (if (< i n)
                (math.f64-exp x)
                99.0)]
            [want-sin : f64
              (if (< i n)
                (math.f64-sin x)
                99.0)]
            (when
              (or
                (!=
                  (math.f64-to-bits (array-ref exps i))
                  (math.f64-to-bits want-exp))
                (!=
                  (math.f64-to-bits (array-ref sins i))
                  (math.f64-to-bits want-sin)))
              (return (+ 1 i))))
          (+= i 1)))
      (+= j 1))
    42))