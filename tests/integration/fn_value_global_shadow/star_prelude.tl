(import prelude_names.*)

(define (fill [out : (&mut out (__tl_dyn-array i64))]) : unit
  (foreach ([i : i64 0 8]) (set! (array-ref out i) (ptr-arg i))))

(define (main) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill (&mut out))
    (cond
      [(!= (call-it os-write) 42) 1]
      [(!= (os-write 41) 42) 2]
      [(!= (array-ref out 1) 42) 3]
      [else 42])))