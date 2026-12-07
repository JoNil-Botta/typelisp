;; #7063 red-team control (same result in every --backend-mode): A foreach storing (cast i : u8) over an odd 3..597 range wraps every lane and leaves the tails untouched.
(define (fill [out : (&mut out (__tl_dyn-array u8))] [s : i64] [e : i64]) : unit
  (foreach ([i : i64 s e]) (set! (array-ref out i) (cast i : u8))))

(define (main) : i64
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 600)]
    [i : i64 0]
    [h : i64 0]
    (fill (&mut out) 3 597)
    (while (< i 600)
      (set! h (% (+ (* h 31) (cast (array-ref out i) : i64)) 1000003))
      (set! i (+ i 1)))
    (% h 256)))