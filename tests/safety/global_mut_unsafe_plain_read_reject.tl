;; #11464: `unsafe` exempts only raw-pointer derivation from a global. A plain
;; read inside `unsafe` in a callee is still a read of the global, rejected
;; while a `&mut` of it is live, as the same read in the caller is.
(define counts : (Array i64 4)
  (array 5 0 0 0))

(define (rdu) : i64
  (unsafe
    (array-ref counts 0)))

(define (bump [m : (&mut i64)]) : unit
  (set! (deref m) (+ (rdu) 1)))

(define (main) : i64
  (bump (&mut (array-ref counts 0)))
  (array-ref counts 0))