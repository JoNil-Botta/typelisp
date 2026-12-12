(import helpers as h)

(define (lane [x : i64]) : i64
  (* x 77))

(define (large [x : i64]) : i64
  (* x 79))

(define (fill [out : (&mut out (__tl_dyn-array i64))] [bias : i64]) : unit
  (foreach
    ([i : i64 0 8])
    (set!
      (array-ref out i)
      (+
        (h.nested i)
        (h.read-bias i)
        (h.via-alias i)
        (h.retained i)
        (h.at i)
        (lane i)
        bias))))

(define (run) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill (&mut out) 5)
    ;; Five definition-site results of 42 plus 77 and 5 from the caller.
    (if (= (array-ref out 1) 292)
      42
      1)))