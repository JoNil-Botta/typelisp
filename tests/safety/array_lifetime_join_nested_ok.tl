;; Nested tuples, arrays and lifetime-parameterized structs join at a common
;; element's shorter lifetime; a numeric literal beside a reference still takes
;; its type from the earlier element (#9089).
(defstruct Holder
  (:lifetimes h)
  (r (& h i64))
  (n i64))

(define (probe [xs : (& a (Array i64 2))] [ys : (& b (Array i64 2))]) : i64
  (let
    [z : i64 5]
    [x (& (array-ref xs 0))]
    [y (& (array-ref ys 0))]
    [tuples (array (tuple x (cast 1 : i64)) (tuple y 2) (tuple (& z) 3))]
    [arrays (array (array x x) (array y (& z)) (array (& z) y))]
    [holders (array (Holder x 10) (Holder y 20) (Holder (& z) 30))]
    [same (array x x x)]
    [single (array (& z))]
    (+
      (+
        (tuple-ref (array-ref tuples 1) 1)
        (deref (tuple-ref (array-ref tuples 2) 0)))
      (+
        (deref (array-ref (array-ref arrays 2) 0))
        (+
          (array-ref holders 2).n
          (+ (deref (array-ref same 2)) (deref (array-ref single 0))))))))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 1 0)]
    [ys : (Array i64 2) (array 2 0)]
    ;; 2 + 5 + 5 + 30 + 1 + 5 = 48.
    (probe (& xs) (& ys))))