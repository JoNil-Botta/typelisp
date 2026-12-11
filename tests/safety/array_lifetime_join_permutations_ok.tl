;; Two unrelated caller lifetimes both outlive a local: the local's reference
;; type is the common target in every order, also when it comes last (#9089).
(define (sum3 [refs : (& r (Array (& s i64) 3))]) : i64
  (+
    (deref (array-ref (deref refs) 0))
    (+ (deref (array-ref (deref refs) 1)) (deref (array-ref (deref refs) 2)))))

(define (probe [xs : (& a (Array i64 2))] [ys : (& b (Array i64 2))]) : i64
  (let
    [z : i64 4]
    [x (& (array-ref xs 0))]
    [y (& (array-ref ys 0))]
    [xyz (array x y (& z))]
    [xzy (array x (& z) y)]
    [yxz (array y x (& z))]
    [yzx (array y (& z) x)]
    [zxy (array (& z) x y)]
    [zyx (array (& z) y x)]
    (+
      (sum3 (& xyz))
      (+
        (* 2 (sum3 (& xzy)))
        (+
          (* 4 (sum3 (& yxz)))
          (+
            (* 8 (sum3 (& yzx)))
            (+ (* 16 (sum3 (& zxy))) (* 32 (sum3 (& zyx))))))))))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 9)]
    [ys : (Array i64 2) (array 2 9)]
    ;; 7 * (1 + 2 + 4 + 8 + 16 + 32) = 441; 441 - 400 = 41.
    (- (probe (& xs) (& ys)) 400)))