(import wrapper as helper)

(define (eq [_left : String] [_right : String]) : bool
  false)

(define (fill [out : (&mut out (__tl_dyn-array i64))]) : unit
  (foreach ([i : i64 0 8]) (set! (array-ref out i) (helper.body i))))

(define (main) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (when (!= (helper.body 1) 42) (return 1))
    (fill (&mut out))
    (array-ref out 1)))