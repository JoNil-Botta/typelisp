;; #11464: a callee that (transitively) reads a global cannot run while a
;; `&mut` of that global is live, here held by the caller's parameter.
(define counts : (Array i64 4)
  (array 0 0 0 0))

(define (peek) : i64
  (array-ref counts 0))

(define (rd) : i64
  (peek))

(define (bump [m : (&mut i64)]) : unit
  (set! (deref m) (+ (rd) 1)))

(define (main) : i64
  (bump (&mut (array-ref counts 0)))
  (array-ref counts 0))