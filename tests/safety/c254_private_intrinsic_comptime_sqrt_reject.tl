;; #11186: CTFE comptime rejects direct compiler-private float sqrt in user code.
(define (main) : i64
  (cast (comptime (__tl_float_sqrt 4.0)) : i64))