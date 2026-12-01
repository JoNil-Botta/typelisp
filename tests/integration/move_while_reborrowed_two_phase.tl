;; #10291 accepted twin: a call argument reborrows the parameter instead of
;; moving it, so an argument may still read a shared reborrow of the referent
;; (two-phase), and the result may be returned.
(define (add-to [p : (&mut q i64)] [n : i64]) : (&mut q i64)
  (set! (deref p) (+ (deref p) n))
  p)

(define (exercise [x : (&mut r i64)]) : (&mut r i64)
  (let
    [inner (& (deref x))]
    [back (add-to x (deref inner))]
    back))

(define (wrap [x : (&mut r i64)]) : i64
  (deref (exercise x)))

(define (main) : i64
  (let
    [value : i64 21]
    (wrap (&mut value))))