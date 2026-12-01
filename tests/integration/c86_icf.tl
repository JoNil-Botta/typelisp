;; Identical code folding in a closed executable. `twin-a` and `twin-b` compile
;; to the same body over two structs of one layout, so the image keeps one
;; body and the other symbol becomes a label at its entry. `scale-3` and
;; `scale-5` differ in one immediate and both keep their own bodies.
(defstruct PairA
  (x i64)
  (y i64))

(defstruct PairB
  (p i64)
  (q i64))

;; Never-taken self-recursion keeps inlining from dissolving the named bodies.
(define (twin-a [v : PairA] [n : i64]) : i64
  (if (< n -999999)
    (twin-a v (+ n 1))
    (+ (* v.x 3) (+ v.y n))))

(define (twin-b [v : PairB] [n : i64]) : i64
  (if (< n -999999)
    (twin-b v (+ n 1))
    (+ (* v.p 3) (+ v.q n))))

(define (scale-3 [v : PairA] [n : i64]) : i64
  (if (< n -999999)
    (scale-3 v (+ n 1))
    (+ (* v.x 3) n)))

(define (scale-5 [v : PairA] [n : i64]) : i64
  (if (< n -999999)
    (scale-5 v (+ n 1))
    (+ (* v.x 5) n)))

(define (main) : i64
  (let
    [a : PairA (PairA 2 3)]
    [b : PairB (PairB 4 5)]
    ;; 2*3+3+1 = 10, 4*3+5+2 = 19, 2*3+3 = 9, 2*5+4 = 14
    (+ (+ (twin-a a 1) (twin-b b 2)) (+ (scale-3 a 3) (scale-5 a 4)))))