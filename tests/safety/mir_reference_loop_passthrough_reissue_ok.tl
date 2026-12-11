;: Same cyclic SCC + passthrough branch shape as the reject case, except `prev`
;: is overwritten from `p.b` before `p.a[0]` is mutated so the prior loan dies
;: cleanly before the write (#9264).
(defstruct P
  (a (__tl_dyn-array i64))
  (b (__tl_dyn-array i64)))

(define (read [view : (& v i64)]) : i64
  (deref view))

(define (main) : i64
  (let
    [p : P (P (__tl_make-array i64 4) (__tl_make-array i64 1))]
    [i : i64 0]
    [scratch : i64 0]
    (set! (array-ref p.b 0) 42)
    (let
      [prev : (& p i64) (& (array-ref p.b 0))]
      (while (< i 4)
        (set! prev (& (array-ref p.b 0)))
        (if (= (bit-and i 1) 0)
          (set! scratch (+ scratch i 1))
          (set! (array-ref p.a 0) 7))
        (let
          [cur : (& p i64) (& (array-ref p.a i))]
          (set! scratch (+ scratch (read cur))))
        (set! i (+ i 1)))
      (read prev))))