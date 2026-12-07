;; A global function hook that grows a global vector runs while its view is live.
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define gv : iv.Vec
  (iv.new))

(define (grow) : unit
  (for [i (iterator.range 0 1000)]
    (iv.push-ref! (&mut gv) i)))

(define (noop) : unit
  (begin))

(define hook : (-> unit)
  noop)

(define (first [v : (& src iv.Vec)]) : i64
  (let
    [s : (& src (Slice i64)) (iv.view v)]
    (hook)
    (array-ref s 0)))

(define (main) : i64
  (iv.push-ref! (&mut gv) 42)
  (set! hook grow)
  (first (& gv)))