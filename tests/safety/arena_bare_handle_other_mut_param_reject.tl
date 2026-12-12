;; A handle from one mutable parameter cannot be stored into another (#11558).
(import stdlib.arena)

(defstruct Holder
  (a arena.Arena)
  (n i64))

(define (cross-mut [dst : (&mut r Holder)] [src : (&mut r Holder)]) : unit
  (set! dst.a src.a))

(define (main) : i64
  0)