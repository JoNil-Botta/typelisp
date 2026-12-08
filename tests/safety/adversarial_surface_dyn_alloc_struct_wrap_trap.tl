;; A private struct buffer whose byte count wraps traps.
(defstruct T3
  (a i64)
  (b i64)
  (c i64))

(define g : i64
  0)

(define (main) : i64
  (set! g 768614336404564651)
  (let
    [a : (__tl_dyn-array T3) (__tl_make-array T3 g)]
    (set! (array-ref a 10) (T3 1 2 3))
    (array-ref a 10).a))