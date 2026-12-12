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

(define (fill-masked
  [out : (&mut out (__tl_dyn-array i64))]
  [lane : (-> i64 i64)]) : unit
  (foreach
    ([i : i64 0 8])
    (if (< i 5)
      (set! (array-ref out i) (h.private-lane i))
      (set! (array-ref out i) 0)))
  (set! (array-ref out 7) (lane 1)))

(define (run) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill (&mut out) 5)
    ;; Five definition-site results of 42 plus 77 and 5 from the caller.
    (when (!= (array-ref out 1) 292) (return 1))
    (fill-masked (&mut out) lane)
    (if (and (= (array-ref out 1) 42) (= (array-ref out 7) 77))
      42
      2)))