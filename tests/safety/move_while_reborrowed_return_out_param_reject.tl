;; #10291: returning the parameter moves it while the reborrow stored through
;; `out` is still held by the caller, who would get two exclusive references.
(define (exercise [x : (&mut r i64)] [out : (&mut (&mut r i64))]) : (&mut r i64)
  (set! (deref out) (&mut (deref x)))
  x)

(define (main) : i64
  0)