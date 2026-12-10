;; #11186: SPMD foreach rejects direct compiler-private float intrinsics in user code.
(define (main) : i64
  (let
    [acc : f64 0.0]
    (foreach ([_i : i64 0 4]) (set! acc (__tl_float_sqrt 4.0)))
    (cast acc : i64)))