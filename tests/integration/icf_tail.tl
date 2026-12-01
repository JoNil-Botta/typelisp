;; These aggregate-return wrappers lower to leaves with a blank before the tail jump.
(defenum Result
  (Number i64 i64 i64)
  (Empty))

(define (up [x : i64] [y : i64]) : Result
  (if (< x 0)
    (up (+ x 1) y)
    (Number (+ x 1) y x)))

(define (down [x : i64] [y : i64]) : Result
  (if (< x 0)
    (down (+ x 1) y)
    (Number (- x 1) y x)))

(define (forward-up [x : i64] [y : i64])
  (:cold) : Result
  (up x y))

(define (forward-down [x : i64] [y : i64])
  (:cold) : Result
  (down x y))

(define (also-up [x : i64] [y : i64])
  (:cold) : Result
  (up x y))

(define (selected-up [x : i64] [y : i64])
  (:cold) : Result
  (up x y))

(define selected : (-> i64 i64 Result)
  selected-up)

(define (get [r : Result]) : i64
  (match r
    [(Number n _ _) n]
    [(Empty) 0]))

(define (main) : i64
  (+
    (- (get (forward-up 11 4)) (get (forward-down 11 4)))
    (- (get (also-up 11 4)) (get (selected 11 4)))))