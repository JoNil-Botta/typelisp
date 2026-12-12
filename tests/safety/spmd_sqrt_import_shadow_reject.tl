;; An indirect varying call cannot borrow the shadowed helper's SPMD proof.
(import stdlib.math)

(define (inc1 [x : f32]) : f32
  (+ x 1.0))

(define (import-shadow-map
  [xs : (& xs (__tl_dyn-array f32))]
  [out : (&mut out (__tl_dyn-array f32))]
  [n : i64]) : unit
  (let
    [f32-sqrt : (-> f32 f32) inc1]
    (foreach
      ([i : i64 0 n])
      (set! (array-ref out i) (f32-sqrt (array-ref xs i))))))