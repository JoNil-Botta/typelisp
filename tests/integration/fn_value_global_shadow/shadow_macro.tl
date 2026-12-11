;; A macro's helper is its definition module's, not the expanding module's.
(import shadow_funs)

(define (lane [x : i64]) : i64
  (* x 77))

(define (fill-lanes [out : (&mut out (__tl_dyn-array i64))]) : unit
  (foreach
    ([i : i64 0 8])
    (set! (array-ref out i) (+ (shadow_funs.macro-lane i) (lane i)))))

;; 42 from shadow_funs, 77 from this module.
(define (macro-lanes) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill-lanes (&mut out))
    (array-ref out 1)))