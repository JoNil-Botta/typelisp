;: Cyclic SCC with a passthrough branch carrying a reissued loan across the
;: backedge alongside non-holder writes; mutating `p.a[0]` while `prev` may
;: still hold an earlier trip's loan must be rejected (#9264).
(defstruct P
  (a (__tl_dyn-array i64))
  (b (__tl_dyn-array i64)))

(define (read [view : (& v i64)]) : i64
  (deref view))

(define (main) : i64
  (let
    [p : P (P (__tl_make-array i64 4) (__tl_make-array i64 1))]
    [prev : (& p i64) (& (array-ref p.b 0))]
    [i : i64 0]
    [scratch : i64 0]
    [total : i64 0]
    (while (< i 4)
      (if (= (bit-and i 1) 0)
        (set! scratch (+ scratch i 1))
        (set! (array-ref p.a 0) 7))
      (let
        [cur : (& p i64) (& (array-ref p.a i))]
        (set! total (+ total (read prev) scratch))
        (set! prev cur))
      (set! i (+ i 1)))
    total))