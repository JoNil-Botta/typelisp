(import stdlib.iterator)

(defstruct Triple
  (x i64)
  (y i64)
  (z i64))

(defstruct Pair
  (x i64)
  (y i64))

(define (add-triple [base : Triple] [offset : i64]) : i64
  (+ base.x offset))

(define (add-pair [base : Pair] [offset : i64]) : i64
  (+ base.y offset))

(define (main) : i64
  (let
    [triple : Triple (Triple 10 20 30)]
    [pair : Pair (Pair 40 50)]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 11)]
    (foreach
      ([i : i64 0 11])
      (set! (array-ref out i) (+ (add-triple triple i) (add-pair pair i))))
    (for [i (iterator.range 0 11)]
      (when
        (!= (array-ref out i) (+ (add-triple triple i) (add-pair pair i)))
        (return 1)))
    (if (and (= (array-ref out 0) 60) (= (array-ref out 10) 80))
      42
      2)))