;; #11464: the deliberate `unsafe` exemption. A read the callee makes only
;; inside `unsafe` is its author's responsibility (as for the spawn check and
;; for raw-pointer writes), so it is accepted while a `&mut` of the global is
;; live.
(define counts : (Array i64 4)
  (array 5 0 0 0))

(define (rd) : i64
  (unsafe
    (ptr-read (ptr-addr-of (array-ref counts 0)))))

(define (bump [m : (&mut i64)]) : unit
  (set! (deref m) (+ (rd) 1)))

(define (main) : i64
  (bump (&mut (array-ref counts 0)))
  (array-ref counts 0))