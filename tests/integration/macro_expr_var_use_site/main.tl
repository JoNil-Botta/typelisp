(import lib)

(define (scale-impl [x : i64]) : i64
  (* x 6))

(define (main) : i64
  (lib.scale "scale" 7))