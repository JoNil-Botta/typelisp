;; #10326: storing through `***x` writes the path through `**x`, which
;; `shared` still borrows.
(define (exercise [x : (&mut a (&mut b (&mut c i64)))]) : i64
  (let
    [shared (& (deref (deref x)))]
    (set! (deref (deref (deref x))) 7)
    (deref (deref shared))))

(define (main) : i64
  0)