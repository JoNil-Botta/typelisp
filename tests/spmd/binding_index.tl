;; A masked map must splat the helper's global i. The second map has a
;; hygienic index and a spliced caller parameter with the same spelling.
(import binding_index_helper as helper)

(defmacro (map-offset [out : Expr] [offset : Expr]) : Expr
  `(foreach
    ([i : i64 0 11])
    (if (< i 9)
      (set! (array-ref ,out i) (+ i ,offset))
      (set! (array-ref ,out i) 0))))

(define (fill [out : (&mut out (__tl_dyn-array i64))]) : unit
  (foreach
    ([i : i64 0 11])
    (if (< i 9)
      (set! (array-ref out i) (helper.with-index i))
      (set! (array-ref out i) 0))))

(define (shift [out : (&mut out (__tl_dyn-array i64))] [i : i64]) : unit
  (map-offset out i))

(define (main) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 11)]
    (fill (&mut out))
    (when (!= (array-ref out 1) 42) (return 1))
    (when (!= (array-ref out 8) 49) (return 2))
    (shift (&mut out) 34)
    (when (!= (array-ref out 1) 35) (return 3))
    (when (!= (array-ref out 10) 0) (return 4))
    (array-ref out 8)))