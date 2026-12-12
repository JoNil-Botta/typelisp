;; A qualified import cannot make a same-named helper into an atomic extern.
(import stdlib.atomic)

(define (bump [x : i64]) : i64
  (+ x 1))

(define (atomic-i64-load [x : i64]) : i64
  (let
    [f : (-> i64 i64) bump]
    (f x)))

(define (fill [out : (&mut out (__tl_dyn-array i64))] [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (atomic-i64-load i))))