;; #10326: reborrowing `**x` exclusively needs unique access to `*x`, which
;; `shared` still borrows.
(define (exercise [x : (&mut a (&mut r i64))]) : i64
  (let
    [shared (& (deref x))]
    [inner (&mut (deref (deref x)))]
    (set! (deref inner) 7)
    (deref (deref shared))))

(define (main) : i64
  0)