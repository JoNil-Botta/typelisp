;; An indirect varying call cannot borrow the shadowed helper's SPMD proof.
(import stdlib.math)

(define (my-sqrt [x : f32]) : f32
  (math.f32-sqrt x))

(define (param-shadow-map
  [my-sqrt : (-> f32 f32)]
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (foreach ([i : i64 0 n]) (set! (array-ref out i) (my-sqrt (array-ref xs i)))))