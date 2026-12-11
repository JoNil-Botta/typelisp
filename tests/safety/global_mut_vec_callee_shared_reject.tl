;; #11464: a callee that borrows a global vector shared cannot run while a
;; `&mut` of that vector is live in the caller's parameter.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define gv : iv.Vec
  (iv.new))

(define (rd) : i64
  (iv.len (& gv)))

(define (push-len! [m : (&mut iv.Vec)]) : unit
  (iv.push-ref! m (rd)))

(define (main) : i64
  (iv.push-ref! (&mut gv) 1)
  (push-len! (&mut gv))
  (iv.len (& gv)))