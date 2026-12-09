;; #11186: direct call to compiler-private intrinsic from user source is rejected.
(define (main) : i64
  (cast (__tl_float_sqrt 4.0) : i64))