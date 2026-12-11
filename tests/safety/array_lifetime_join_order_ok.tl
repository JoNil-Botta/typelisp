;; Each element of a joined array literal runs once, in source order (#9089).
(define (bump [log : (&mut l i64)] [digit : i64] [r : (& a i64)]) : (& a i64)
  (set! (deref log) (+ (* (deref log) 10) digit))
  r)

(define (probe [xs : (& a (Array i64 2))] [ys : (& b (Array i64 2))]) : i64
  (let
    [log : i64 0]
    [z : i64 3]
    [refs
      (array
        (bump (&mut log) 1 (& (array-ref xs 0)))
        (bump (&mut log) 2 (& (array-ref ys 0)))
        (bump (&mut log) 3 (& z)))]
    (if (= log 123)
      (+
        (deref (array-ref refs 0))
        (+ (deref (array-ref refs 1)) (deref (array-ref refs 2))))
      0)))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 30 0)]
    [ys : (Array i64 2) (array 9 0)]
    (probe (& xs) (& ys))))